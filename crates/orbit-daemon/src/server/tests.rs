use std::collections::HashMap;
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use axum::{Router, routing::get};
use futures_util::{SinkExt, StreamExt};
use orbit_crypto::{DaemonHandshake, HostIdentityKeypair};
use orbit_protocol::{
    E2EE_FRAME_WIRE, PROTOCOL_VERSION, ProviderKind, ProviderQuotaSnapshot, TerminalBinaryFrame,
    WireMessage,
};
use orbit_store::OrbitStore;
use tokio::sync::{Mutex as AsyncMutex, RwLock, broadcast, mpsc};
use tokio_tungstenite::tungstenite::{
    Message as TungMsg, protocol::frame::coding::CloseCode as TungCloseCode,
};
use uuid::Uuid;

#[cfg(unix)]
use crate::git::{compute_git_diff, inspect_git_status};
use crate::manager::PtyBroadcast;
use crate::server::auth::*;
use crate::server::relay::*;
use crate::server::session::*;
use crate::server::upgrade::*;
use crate::server::*;
use crate::symbols::WorkspaceSymbolIndex;
use crate::*;

#[cfg(test)]
mod self_upgrade_tests {
    use super::*;

    #[tokio::test]
    async fn git_write_repo_root_authorization_blocks_subdir_only_workspace() {
        let root = std::env::temp_dir().join(format!("orbit_git_root_auth_{}", Uuid::new_v4()));
        let repo = root.join("monorepo");
        let subdir = repo.join("packages/app");
        std::fs::create_dir_all(&subdir).expect("mkdir subdir");

        let init_out = tokio::process::Command::new("git")
            .args(["init", "-b", "main"])
            .current_dir(&repo)
            .output()
            .await
            .expect("git init");
        assert!(init_out.status.success(), "git init failed");

        let store = Arc::new(OrbitStore::open(root.join("orbit.db")).expect("open store"));
        // Register ONLY the nested subdirectory, NOT the enclosing monorepo root.
        store
            .upsert_host_project(&orbit_protocol::HostProjectEntry {
                project_id: "app_only".into(),
                name: "App Subdir".into(),
                directories: vec![subdir.to_string_lossy().to_string()],
                sort_order: 0,
                hidden: false,
                updated_at_ms: 1,
            })
            .expect("upsert subdir project");

        assert!(
            authorize_workspace_mutation_cwd(&store, &subdir)
                .await
                .is_ok()
        );
        let denied = authorize_git_repo_root_mutation(&store, &subdir)
            .await
            .expect_err("subdir-only workspace must not authorize repo-wide commit/push/PR");
        assert_eq!(denied.1, "git_mutation_denied");

        // Once the repo root itself is authorized, repo-wide mutations from subdir succeed.
        store
            .upsert_host_project(&orbit_protocol::HostProjectEntry {
                project_id: "monorepo_root".into(),
                name: "Monorepo Root".into(),
                directories: vec![repo.to_string_lossy().to_string()],
                sort_order: 1,
                hidden: false,
                updated_at_ms: 2,
            })
            .expect("upsert repo root project");

        let auth_root = authorize_git_repo_root_mutation(&store, &subdir)
            .await
            .expect("repo root authorization should pass once repo root is registered");
        let canon_repo = crate::platform::canonicalize_clean(&repo).expect("canon repo");
        assert_eq!(auth_root, canon_repo);

        let _ = std::fs::remove_dir_all(&root);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn trailing_space_repo_cwd_expands_authorizes_diffs_and_stages_in_isolation() {
        let root = std::env::temp_dir().join(format!("orbit_spaced_repo_{}", Uuid::new_v4()));
        let plain_repo = root.join("repo");
        let spaced_repo = root.join("repo ");
        std::fs::create_dir_all(&plain_repo).expect("mkdir plain_repo");
        std::fs::create_dir_all(&spaced_repo).expect("mkdir spaced_repo");

        let init_repo = |dir: &Path, worktree_body: &str| {
            let run = |args: &[&str]| {
                let out = std::process::Command::new("git")
                    .args(args)
                    .current_dir(dir)
                    .output()
                    .expect("run git");
                assert!(
                    out.status.success(),
                    "git {:?} failed: {}",
                    args,
                    String::from_utf8_lossy(&out.stderr)
                );
            };
            run(&["init", "-b", "main"]);
            run(&["config", "user.email", "test@orbit.local"]);
            run(&["config", "user.name", "Orbit Test"]);
            std::fs::write(dir.join("f"), "base\n").expect("write base");
            run(&["add", "--", "f"]);
            run(&["commit", "-m", "init"]);
            std::fs::write(dir.join("f"), "index-only\n").expect("write index-only");
            run(&["add", "--", "f"]);
            std::fs::write(dir.join("f"), worktree_body).expect("write worktree");
        };

        init_repo(&plain_repo, "worktree-only\n");
        init_repo(&spaced_repo, "SPACED-PROJECT\n");

        let plain_str = plain_repo.to_string_lossy().to_string();
        let spaced_str = spaced_repo.to_string_lossy().to_string();
        assert_eq!(expand_host_path(&spaced_str), spaced_repo);
        assert_ne!(expand_host_path(&spaced_str), plain_repo);

        let store = Arc::new(OrbitStore::open(root.join("orbit.db")).expect("open store"));
        store
            .upsert_host_project(&orbit_protocol::HostProjectEntry {
                project_id: "plain_repo".into(),
                name: "Plain Repo".into(),
                directories: vec![plain_str.clone()],
                sort_order: 0,
                hidden: false,
                updated_at_ms: 1,
            })
            .expect("upsert plain_repo");
        store
            .upsert_host_project(&orbit_protocol::HostProjectEntry {
                project_id: "spaced_repo".into(),
                name: "Spaced Repo".into(),
                directories: vec![spaced_str.clone()],
                sort_order: 1,
                hidden: false,
                updated_at_ms: 2,
            })
            .expect("upsert spaced_repo");

        let resolved_spaced = expand_host_path(&spaced_str);
        let auth_spaced = authorize_workspace_mutation_cwd(&store, &resolved_spaced)
            .await
            .expect("spaced repo must authorize cleanly");
        let canon_plain = crate::platform::canonicalize_clean(&plain_repo).expect("canon plain");
        let canon_spaced = crate::platform::canonicalize_clean(&spaced_repo).expect("canon spaced");
        assert_eq!(auth_spaced, canon_spaced);
        assert_ne!(auth_spaced, canon_plain);

        // Diff on `repo ` must return `+SPACED-PROJECT`, NOT `+worktree-only`!
        let spaced_diff = crate::git::compute_git_diff(&auth_spaced, Some("f"), false)
            .await
            .expect("diff on spaced repo");
        assert!(
            spaced_diff.contains("+SPACED-PROJECT"),
            "expected +SPACED-PROJECT from repo , got: {spaced_diff}"
        );
        assert!(!spaced_diff.contains("+worktree-only"));

        // Staging `f` inside `repo ` must update ONLY `repo ` index (`:f == SPACED-PROJECT`) and
        // leave sibling `repo` index untouched (`:f == index-only`)!
        crate::git_write::stage_files(&auth_spaced, &["f".to_string()], false)
            .await
            .expect("stage f inside repo ");

        let show_index = |dir: &Path| -> String {
            let out = std::process::Command::new("git")
                .args(["show", ":f"])
                .current_dir(dir)
                .output()
                .expect("git show :f");
            assert!(out.status.success());
            String::from_utf8_lossy(&out.stdout).into_owned()
        };
        assert_eq!(show_index(&spaced_repo), "SPACED-PROJECT\n");
        assert_eq!(show_index(&plain_repo), "index-only\n");

        // Also verify repo-root authorization (`commit`/`push`/`PR`) works on `repo `.
        let auth_root_spaced = authorize_git_repo_root_mutation(&store, &resolved_spaced)
            .await
            .expect("repo-root auth must preserve trailing space from --show-toplevel");
        assert_eq!(auth_root_spaced, canon_spaced);

        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn authorize_workspace_mutation_cwd_allows_registered_and_rejects_unregistered() {
        let root = std::env::temp_dir().join(format!("orbit_auth_cwd_{}", Uuid::new_v4()));
        let registered = root.join("proj_a");
        let nested = registered.join("packages/web");
        let unregistered = root.join("unregistered_secret");
        std::fs::create_dir_all(&nested).expect("mkdir nested");
        std::fs::create_dir_all(&unregistered).expect("mkdir unregistered");
        std::fs::create_dir_all(registered.join(".git")).expect("mkdir .git");

        let db_path = root.join("orbit.db");
        let store = OrbitStore::open(&db_path).expect("open store");
        store
            .upsert_host_project(&orbit_protocol::HostProjectEntry {
                project_id: "proj_a".into(),
                name: "Project A".into(),
                directories: vec![registered.to_string_lossy().to_string()],
                sort_order: 0,
                hidden: false,
                updated_at_ms: 1,
            })
            .expect("upsert project");

        assert!(authorize_workspace_mutation_cwd_sync(&store, &registered).is_ok());
        assert!(authorize_workspace_mutation_cwd_sync(&store, &nested).is_ok());
        assert!(authorize_workspace_mutation_cwd_sync(&store, &unregistered).is_err());
        assert!(authorize_workspace_mutation_cwd_sync(&store, &registered.join(".git")).is_err());
        assert!(authorize_workspace_mutation_cwd_sync(&store, Path::new("/")).is_err());

        let _ = std::fs::remove_dir_all(&root);
    }

    #[tokio::test]
    async fn search_workspace_symbols_authorization_denies_unregistered_and_allows_registered() {
        let root = std::env::temp_dir().join(format!("orbit_sym_auth_{}", Uuid::new_v4()));
        let registered = root.join("repo_ok");
        let unregistered = root.join("repo_unregistered");
        std::fs::create_dir_all(&registered).expect("mkdir registered");
        std::fs::create_dir_all(&unregistered).expect("mkdir unregistered");
        std::fs::write(registered.join("lib.rs"), "pub fn authorized_symbol() {}\n")
            .expect("write lib.rs");
        std::fs::write(
            unregistered.join("secret.rs"),
            "pub fn forbidden_symbol() {}\n",
        )
        .expect("write secret.rs");

        let store = Arc::new(OrbitStore::open(root.join("orbit.db")).expect("open store"));
        store
            .upsert_host_project(&orbit_protocol::HostProjectEntry {
                project_id: "repo_ok".into(),
                name: "Repo OK".into(),
                directories: vec![registered.to_string_lossy().to_string()],
                sort_order: 0,
                hidden: false,
                updated_at_ms: 1,
            })
            .expect("upsert project");

        let index = WorkspaceSymbolIndex::new();
        assert!(
            authorize_workspace_mutation_cwd(&store, &unregistered)
                .await
                .is_err()
        );
        let auth_dir = authorize_workspace_mutation_cwd(&store, &registered)
            .await
            .expect("registered project authorized");
        let res = index
            .search(&auth_dir, "authorized", 10)
            .await
            .expect("search authorized dir");
        assert_eq!(res.symbols.len(), 1);
        assert_eq!(res.symbols[0].name, "authorized_symbol");

        let _ = std::fs::remove_dir_all(&root);
    }

    #[tokio::test]
    async fn authorize_optional_mcp_cwd_allows_none_and_registered_and_rejects_unregistered() {
        let root = std::env::temp_dir().join(format!("orbit_mcp_auth_cwd_{}", Uuid::new_v4()));
        let registered = root.join("proj_mcp");
        let unregistered = root.join("outside_mcp");
        std::fs::create_dir_all(&registered).expect("mkdir registered");
        std::fs::create_dir_all(&unregistered).expect("mkdir unregistered");

        let store = Arc::new(OrbitStore::open(root.join("orbit.db")).expect("open store"));
        store
            .upsert_host_project(&orbit_protocol::HostProjectEntry {
                project_id: "proj_mcp".into(),
                name: "MCP Project".into(),
                directories: vec![registered.to_string_lossy().to_string()],
                sort_order: 0,
                hidden: false,
                updated_at_ms: 1,
            })
            .expect("upsert project");

        assert!(
            authorize_optional_mcp_cwd(&store, None)
                .await
                .expect("none")
                .is_none()
        );
        assert!(
            authorize_optional_mcp_cwd(&store, Some("   ".into()))
                .await
                .expect("blank")
                .is_none()
        );
        assert!(
            authorize_optional_mcp_cwd(&store, Some(registered.to_string_lossy().to_string()))
                .await
                .is_ok()
        );
        assert!(
            authorize_optional_mcp_cwd(&store, Some(unregistered.to_string_lossy().to_string()))
                .await
                .is_err()
        );
        let traversal = format!("{}/../proj_mcp", registered.display());
        assert!(
            authorize_optional_mcp_cwd(&store, Some(traversal))
                .await
                .is_err()
        );

        let _ = std::fs::remove_dir_all(&root);
    }

    #[tokio::test]
    async fn resolve_bound_artifact_mcp_owner_scopes_to_persisted_workspace_and_revision() {
        let root = std::env::temp_dir().join(format!("orbit_art_owner_{}", Uuid::new_v4()));
        let ws_a = root.join("ws_a");
        std::fs::create_dir_all(&ws_a).expect("mkdir ws_a");
        let store = Arc::new(OrbitStore::open(root.join("orbit.db")).expect("open store"));
        let now = chrono::Utc::now();
        store
            .upsert_workspace(&orbit_protocol::WorkspaceSummary {
                workspace_id: "ws_a".into(),
                title: "Workspace A".into(),
                cwd: ws_a.to_string_lossy().to_string(),
                git_branch: None,
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: orbit_protocol::WorkspaceSetupStatus::Idle,
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                is_curated: false,
                auto_clustered: false,
            })
            .expect("upsert ws_a");

        // v1 bound to `analytics`
        store
            .upsert_artifact(orbit_store::UpsertArtifactInput {
                artifact_id: Some("art_scoped".into()),
                workspace_id: "ws_a".into(),
                agent_id: None,
                title: "Scoped App".into(),
                kind: orbit_protocol::ArtifactKind::McpApp,
                language: Some("html".into()),
                mime_type: None,
                resource_uri: Some("ui://analytics/v1".into()),
                mcp_server_name: Some("analytics".into()),
                content: "<div>v1</div>".into(),
                summary_note: None,
            })
            .expect("v1");

        // v2 edited without MCP owner -> must NOT inherit v1's server binding
        store
            .upsert_artifact(orbit_store::UpsertArtifactInput {
                artifact_id: Some("art_scoped".into()),
                workspace_id: "ws_a".into(),
                agent_id: None,
                title: "Scoped App".into(),
                kind: orbit_protocol::ArtifactKind::Html,
                language: Some("html".into()),
                mime_type: None,
                resource_uri: Some("ui://analytics/v1".into()),
                mcp_server_name: None,
                content: "<div>v2</div>".into(),
                summary_note: None,
            })
            .expect("v2");

        // v1 resolves strictly to `analytics` + persisted `ws_a` cwd
        let (srv, resolved_cwd) = resolve_bound_artifact_mcp_owner(&store, "art_scoped", Some(1))
            .await
            .expect("v1 bound");
        assert_eq!(srv, "analytics");
        assert_eq!(resolved_cwd, Some(ws_a.clone()));

        // Latest (v2) is unbound and MUST be rejected with `artifact_mcp_server_unbound`
        let (code, _) = resolve_bound_artifact_mcp_owner(&store, "art_scoped", None)
            .await
            .expect_err("v2 unbound");
        assert_eq!(code, "artifact_mcp_server_unbound");

        let _ = std::fs::remove_dir_all(&root);
    }

    #[tokio::test]
    async fn authorize_path_rules_cwd_maps_global_and_rejects_unregistered_dirs() {
        let root = std::env::temp_dir().join(format!(
            "orbit-auth-rules-cwd-test-{}",
            Uuid::new_v4().simple()
        ));
        let registered = root.join("registered");
        let unregistered = root.join("unregistered");
        std::fs::create_dir_all(&registered).expect("mkdir registered");
        std::fs::create_dir_all(&unregistered).expect("mkdir unregistered");
        let store = Arc::new(OrbitStore::open(root.join("orbit.db")).expect("open store"));
        store
            .upsert_host_project(&orbit_protocol::HostProjectEntry {
                project_id: "proj_r".into(),
                name: "Project R".into(),
                directories: vec![registered.to_string_lossy().to_string()],
                sort_order: 0,
                hidden: false,
                updated_at_ms: 1,
            })
            .expect("upsert project");

        assert_eq!(authorize_path_rules_cwd(&store, "").await, Ok(None));
        assert_eq!(authorize_path_rules_cwd(&store, "~").await, Ok(None));
        assert!(
            authorize_path_rules_cwd(&store, &registered.to_string_lossy())
                .await
                .expect("registered cwd allowed")
                .is_some()
        );
        assert!(
            authorize_path_rules_cwd(&store, &unregistered.to_string_lossy())
                .await
                .is_err()
        );
        assert!(authorize_path_rules_cwd(&store, "/").await.is_err());

        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn parse_relay_probe_addr_from_json_reads_listen_addr() {
        assert_eq!(
            parse_relay_probe_addr_from_json(
                r#"{"listen_addr":"0.0.0.0:7878","allowed_pubkeys":[]}"#
            ),
            Some(SocketAddr::from(([127, 0, 0, 1], 7878)))
        );
        assert_eq!(
            parse_relay_probe_addr_from_json(r#"{"listen_addr":"[::]:7879"}"#),
            Some(SocketAddr::from((std::net::Ipv6Addr::LOCALHOST, 7879)))
        );
        assert_eq!(
            parse_relay_probe_addr_from_json(r#"{"listen_addr":"[::1]:9001"}"#),
            Some(SocketAddr::from((std::net::Ipv6Addr::LOCALHOST, 9001)))
        );
        assert_eq!(
            parse_relay_probe_addr_from_json(r#"{"listen_addr":"127.0.0.2:7880"}"#),
            Some(SocketAddr::from(([127, 0, 0, 2], 7880)))
        );
        assert_eq!(parse_relay_probe_addr_from_json("not json"), None);
    }

    #[test]
    fn build_self_upgrade_restart_script_includes_relay_only_when_running() {
        let bin = Path::new("/home/u/.local/bin/orbit");
        let without_relay = build_self_upgrade_restart_script(bin, None, 7474, false);
        assert_eq!(
            without_relay,
            "sleep 0.35 && '/home/u/.local/bin/orbit' daemon up --port 7474"
        );
        let with_relay =
            build_self_upgrade_restart_script(bin, Some(Path::new("/tmp/o home")), 7474, true);
        assert!(with_relay.contains("--home '/tmp/o home' daemon up --port 7474"));
        assert!(with_relay.contains("relay up >/dev/null || true"));

        let detached = build_detached_restart_shell_script(
            &without_relay,
            Path::new("/tmp/o home/logs/daemon.log"),
        );
        assert_eq!(
            detached,
            "(sleep 0.35 && '/home/u/.local/bin/orbit' daemon up --port 7474) </dev/null >>'/tmp/o home/logs/daemon.log' 2>&1 &"
        );
    }

    #[test]
    fn hostname_string_resolves_real_non_fallback_host_name() {
        let resolved = hostname_string();
        assert!(!resolved.trim().is_empty());
        assert_ne!(resolved, "orbit-host");
    }

    #[tokio::test]
    async fn websocket_48mib_frame_limit_roundtrips_18mib_binary_payload() {
        use axum::{Router, extract::ws::WebSocketUpgrade, routing::get};
        use futures_util::{SinkExt, StreamExt};
        use orbit_relay_transport::RelayConnector;

        let app = Router::new().route(
            "/ws",
            get(|ws: WebSocketUpgrade| async move {
                ws.max_frame_size(orbit_protocol::MAX_WS_FRAME_BYTES)
                    .max_message_size(orbit_protocol::MAX_WS_FRAME_BYTES)
                    .on_upgrade(|mut socket| async move {
                        if let Some(Ok(axum::extract::ws::Message::Binary(data))) =
                            socket.recv().await
                        {
                            let _ = socket.send(axum::extract::ws::Message::Binary(data)).await;
                        }
                    })
            }),
        );

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind ephemeral port");
        let addr = listener.local_addr().expect("local addr");
        let server = tokio::spawn(async move {
            let _ = axum::serve(listener, app).await;
        });

        let connector = RelayConnector::connect(&format!("ws://127.0.0.1:{}", addr.port()))
            .await
            .expect("connect");
        let mut client_ws = connector.open_ws("/ws").await.expect("connect ws");

        // 18 MiB exceeds the default 16 MiB Axum/tungstenite frame cap and must round-trip cleanly.
        let payload_len = 18 * 1024 * 1024;
        let payload = vec![0x5Au8; payload_len];
        client_ws
            .send(tokio_tungstenite::tungstenite::Message::Binary(
                payload.into(),
            ))
            .await
            .expect("send 18 MiB frame");

        let reply = client_ws
            .next()
            .await
            .expect("echo frame present")
            .expect("echo frame ok");
        match reply {
            tokio_tungstenite::tungstenite::Message::Binary(bytes) => {
                assert_eq!(bytes.len(), payload_len);
                assert_eq!(bytes[0], 0x5A);
                assert_eq!(bytes[payload_len - 1], 0x5A);
            }
            other => panic!("expected binary echo frame, got {other:?}"),
        }

        server.abort();
    }

    #[test]
    fn concise_wire_decode_error_strips_enum_variant_dump_and_caps_at_240_chars() {
        let giant_variants: String = (0..100)
            .map(|i| format!("`variant_name_{i:03}`"))
            .collect::<Vec<_>>()
            .join(", ");
        let raw_err = format!(
            "unknown variant `FutureClientFeature`, expected one of {giant_variants} at line 1 column 28"
        );
        assert!(raw_err.len() > 2000);
        let summary = format_concise_wire_decode_error(&raw_err);
        assert!(
            summary.len() <= 240,
            "summary must be <= 240 bytes, got {}",
            summary.len()
        );
        assert!(summary.contains("FutureClientFeature"));
        assert!(!summary.contains("variant_name_050"));

        let long_generic = "解码错误: ".to_string() + &"a".repeat(500);
        let truncated = format_concise_wire_decode_error(&long_generic);
        assert!(truncated.len() <= 240);
        assert!(truncated.ends_with('…'));
    }

    #[tokio::test]
    async fn authorize_optional_skills_cwd_enforces_workspace_boundary() {
        let base =
            std::env::temp_dir().join(format!("orbit_skills_cwd_auth_{}", Uuid::new_v4().simple()));
        let registered = base.join("registered_repo");
        let unregistered = base.join("unregistered_dir");
        std::fs::create_dir_all(&registered).expect("mkdir registered");
        std::fs::create_dir_all(&unregistered).expect("mkdir unregistered");
        let store = Arc::new(OrbitStore::open(base.join("orbit.db")).expect("open store"));
        store
            .upsert_host_project(&orbit_protocol::HostProjectEntry {
                project_id: "ws-skills-test".to_string(),
                name: "Skills Test".to_string(),
                directories: vec![registered.to_string_lossy().to_string()],
                sort_order: 0,
                hidden: false,
                updated_at_ms: 1,
            })
            .expect("insert host project");

        // None / empty / "~" map cleanly to None (user-only scope)
        assert_eq!(
            authorize_optional_skills_cwd(&store, None)
                .await
                .expect("none ok"),
            None
        );
        assert_eq!(
            authorize_optional_skills_cwd(&store, Some("  ".to_string()))
                .await
                .expect("empty ok"),
            None
        );
        assert_eq!(
            authorize_optional_skills_cwd(&store, Some("~".to_string()))
                .await
                .expect("tilde ok"),
            None
        );

        // Registered workspace directory is authorized
        let ok_cwd =
            authorize_optional_skills_cwd(&store, Some(registered.to_string_lossy().to_string()))
                .await
                .expect("registered cwd authorized");
        assert!(ok_cwd.is_some());

        // Root `/`, `$HOME`, `~/.ssh`, and unregistered directories MUST be rejected
        assert!(
            authorize_optional_skills_cwd(&store, Some("/".to_string()))
                .await
                .is_err()
        );
        assert!(
            authorize_optional_skills_cwd(&store, Some("~/.ssh".to_string()))
                .await
                .is_err()
        );
        assert!(
            authorize_optional_skills_cwd(
                &store,
                Some(unregistered.to_string_lossy().to_string()),
            )
            .await
            .is_err()
        );

        let _ = std::fs::remove_dir_all(&base);
    }

    #[tokio::test]
    async fn lsp_mcp_tools_reject_unregistered_host_cwd() {
        let home = std::env::temp_dir().join(format!("orbit-lsp-auth-home-{}", Uuid::new_v4()));
        let rogue_dir =
            std::env::temp_dir().join(format!("orbit-lsp-auth-rogue-{}", Uuid::new_v4()));
        std::fs::create_dir_all(&home).expect("create home");
        std::fs::create_dir_all(&rogue_dir).expect("create rogue");
        std::fs::write(rogue_dir.join("main.rs"), "fn main() {}\n").expect("write rs");

        let runtime = DaemonRuntime::bootstrap(&home)
            .await
            .expect("bootstrap daemon");

        for (tool, args) in [
            (
                "lsp_diagnostics",
                serde_json::json!({ "cwd": rogue_dir.to_string_lossy(), "path": "main.rs" }),
            ),
            (
                "lsp_symbols",
                serde_json::json!({ "cwd": rogue_dir.to_string_lossy(), "query": "main" }),
            ),
            (
                "lsp_goto_definition",
                serde_json::json!({
                    "cwd": rogue_dir.to_string_lossy(),
                    "path": "main.rs",
                    "line": 1,
                    "col": 4
                }),
            ),
        ] {
            let res = crate::tools::execute_tool(&runtime, None, tool, args).await;
            assert!(
                res.is_error,
                "expected `{tool}` to reject unregistered cwd, got: {}",
                res.text
            );
            assert!(
                res.text.contains("not a registered or discovered project"),
                "unexpected error text for `{tool}`: {}",
                res.text
            );
        }

        let _ = std::fs::remove_dir_all(&home);
        let _ = std::fs::remove_dir_all(&rogue_dir);
    }

    #[test]
    fn windows_self_upgrade_ps_script_delays_and_handles_custom_home_and_relay() {
        let exe = Path::new(r"C:\Users\O'Connor\.local\bin\orbit.exe");
        let default_script = build_windows_self_upgrade_ps_script(exe, None, 17890, false);
        assert!(default_script.starts_with("Start-Sleep -Milliseconds 400; "));
        // cmd line embedded as a PowerShell single-quoted literal (`'` doubled).
        assert!(default_script.contains(
            r#"'/d /s /c ""C:\Users\O''Connor\.local\bin\orbit.exe" daemon up --port 17890 >nul 2>&1"'"#
        ));
        assert!(!default_script.contains("relay up"));
        assert!(!default_script.contains("*>$null"));

        let custom_home = Path::new(r"C:\Orbit's Home");
        let full_script = build_windows_self_upgrade_ps_script(exe, Some(custom_home), 0, true);
        assert!(full_script.contains(r#"--home "C:\Orbit''s Home" daemon up >nul 2>&1"#));
        assert!(!full_script.contains("--port"));
        assert!(full_script.contains(r#"--home "C:\Orbit''s Home" relay up >nul 2>&1"#));
        assert!(full_script.contains("if ($__orbitProc.ExitCode -ne 0) { break }"));
    }

    #[test]
    fn windows_self_upgrade_script_passes_live_listen_and_appends_daemon_log_without_relay_argv() {
        let exe = Path::new(r"C:\Program Files\Orbit Runtime\orbit.exe");
        let log = Path::new(r"C:\Users\alice\.orbit\logs\daemon.log");
        let script =
            build_windows_self_upgrade_ps_script_with_opts(&WindowsSelfUpgradeScriptOpts {
                install_path: exe,
                custom_home: None,
                listen_addr: Some("0.0.0.0:6870".parse().expect("addr")),
                port: 6870,
                restart_relay: true,
                log_path: Some(log),
            });
        assert!(script.contains(
            r#"daemon up --listen 0.0.0.0:6870 >> "C:\Users\alice\.orbit\logs\daemon.log" 2>&1"#
        ));
        assert!(!script.contains("--port"));
        assert!(script.contains(r#"relay up >> "C:\Users\alice\.orbit\logs\daemon.log" 2>&1"#));
        assert!(!script.contains("--relay"));
        assert!(!script.contains("$null"));
        // The script round-trips through -EncodedCommand without quoting hazards.
        let encoded = crate::platform::encode_powershell_command(&script);
        assert!(
            encoded
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || matches!(c, '+' | '/' | '='))
        );
    }

    #[test]
    fn self_upgrade_install_path_respects_service_and_stable_runtime() {
        let home = Path::new(r"C:\Users\alice");
        let stable = home.join(".local").join("bin").join("orbit.exe");
        // Interactive Windows user running the NSIS bundle exe -> stable user runtime.
        assert_eq!(
            resolve_self_upgrade_install_path(
                home,
                Some(Path::new(r"C:\Users\alice\AppData\Local\Orbit\orbit.exe")),
                true,
                false
            ),
            stable
        );
        // Already in the stable runtime -> unchanged.
        assert_eq!(
            resolve_self_upgrade_install_path(home, Some(&stable), true, true),
            stable
        );
        // LocalService with a managed runtime exe -> upgrade that exe in place.
        let svc_home = Path::new(r"C:\Windows\ServiceProfiles\LocalService");
        let managed = Path::new(r"C:\ProgramData\OrbitRuntime\orbit.exe");
        assert_eq!(
            resolve_self_upgrade_install_path(svc_home, Some(managed), true, true),
            managed.to_path_buf()
        );
        // Temp-dir executables are never upgraded in place.
        assert_eq!(
            resolve_self_upgrade_install_path(
                svc_home,
                Some(Path::new(r"C:\Windows\Temp\orbit.exe")),
                true,
                true
            ),
            svc_home.join(".local").join("bin").join("orbit.exe")
        );
        // Unix is unchanged.
        assert_eq!(
            resolve_self_upgrade_install_path(
                Path::new("/home/alice"),
                Some(Path::new("/opt/orbit/orbit")),
                false,
                true
            ),
            PathBuf::from("/home/alice/.local/bin/orbit")
        );
        assert!(crate::platform::is_windows_service_profile(
            Some(r"C:\Windows\ServiceProfiles\LocalService"),
            Some("LOCAL SERVICE")
        ));
        assert!(crate::platform::is_windows_service_profile(
            Some(r"C:\Windows\system32\config\systemprofile"),
            None
        ));
        assert!(crate::platform::is_windows_service_profile(
            None,
            Some("DESKTOP-1$")
        ));
        assert!(!crate::platform::is_windows_service_profile(
            Some(r"C:\Users\alice"),
            Some("alice")
        ));
    }

    #[tokio::test]
    async fn pairing_secret_persists_across_bootstrap_rotates_atomically_and_fails_closed() {
        let home = std::env::temp_dir().join(format!("orbit_secret_persist_{}", Uuid::new_v4()));
        std::fs::create_dir_all(&home).expect("mkdir");

        // Concurrent first-time init must converge on a single identical secret
        let mut init_tasks = Vec::new();
        for _ in 0..8 {
            let h = home.clone();
            init_tasks.push(tokio::task::spawn_blocking(move || {
                load_or_create_pairing_secret(&h).expect("concurrent init")
            }));
        }
        let mut init_results = Vec::new();
        for t in init_tasks {
            init_results.push(t.await.expect("join"));
        }
        let first_secret = init_results[0].clone();
        assert_eq!(first_secret.len(), 43);
        for s in &init_results {
            assert_eq!(s, &first_secret, "concurrent init must not diverge");
        }

        let rt1 = DaemonRuntime::bootstrap(&home).await.expect("bootstrap 1");
        let secret1 = rt1.pairing_secret.clone();
        assert_eq!(secret1, first_secret);
        let offer1 = rt1
            .build_pairing_offer(vec!["ws://127.0.0.1:6868/ws".into()], None)
            .expect("offer 1");
        assert_eq!(offer1.pairing_secret, secret1);

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let meta = std::fs::metadata(home.join(PAIRING_SECRET_FILENAME)).expect("stat secret");
            assert_eq!(meta.permissions().mode() & 0o777, 0o600);
        }
        drop(rt1);

        let rt2 = DaemonRuntime::bootstrap(&home).await.expect("bootstrap 2");
        assert_eq!(
            rt2.pairing_secret, secret1,
            "pairing_secret must persist identically across daemon restarts"
        );
        assert_eq!(
            rt2.build_pairing_offer(vec![], None)
                .expect("offer 2")
                .pairing_secret,
            secret1
        );

        let rotated = rt2.rotate_pairing_secret().expect("rotate secret");
        assert_eq!(rotated.len(), 43);
        assert_ne!(rotated, secret1);
        assert_eq!(
            rt2.active_pairing_secret().as_deref(),
            Some(rotated.as_str())
        );
        assert_eq!(
            rt2.build_pairing_offer(vec![], None)
                .expect("offer rotated")
                .pairing_secret,
            rotated
        );
        drop(rt2);

        let rt3 = DaemonRuntime::bootstrap(&home).await.expect("bootstrap 3");
        assert_eq!(rt3.pairing_secret, rotated);

        // Corrupting the persisted secret must fail closed (never overwrite or fall back)
        std::fs::write(home.join(PAIRING_SECRET_FILENAME), "short").expect("corrupt");
        assert_eq!(rt3.active_pairing_secret(), None);
        assert!(rt3.build_pairing_offer(vec![], None).is_err());
        assert!(load_or_create_pairing_secret(&home).is_err());

        let _ = std::fs::remove_dir_all(&home);
    }

    #[tokio::test]
    async fn ws_endpoint_enforces_bearer_auth_origin_cswsh_live_rotation_and_fail_closed() {
        use tokio_tungstenite::{
            connect_async,
            tungstenite::{
                Error as WsError,
                client::IntoClientRequest,
                http::{
                    HeaderValue,
                    header::{AUTHORIZATION, ORIGIN},
                },
            },
        };

        let home = std::env::temp_dir().join(format!("orbit_ws_auth_{}", Uuid::new_v4()));
        std::fs::create_dir_all(&home).expect("mkdir");
        let (addr, runtime) = spawn_embedded_daemon(home.clone(), None)
            .await
            .expect("spawn daemon");
        let ws_url = format!("ws://{addr}/ws");
        let valid_secret = runtime.pairing_secret.clone();

        // 1. Missing Authorization header -> 401 Unauthorized
        let err = connect_async(&ws_url)
            .await
            .expect_err("missing token must fail");
        match err {
            WsError::Http(resp) => assert_eq!(resp.status().as_u16(), 401),
            other => panic!("expected HTTP 401 for missing token, got {other:?}"),
        }

        // 2. Wrong Bearer token -> 401 Unauthorized
        let mut wrong_req = ws_url.as_str().into_client_request().expect("req");
        wrong_req.headers_mut().insert(
            AUTHORIZATION,
            HeaderValue::from_static("Bearer wrong-secret-token-00000000000000000000"),
        );
        let err = connect_async(wrong_req)
            .await
            .expect_err("wrong token must fail");
        match err {
            WsError::Http(resp) => assert_eq!(resp.status().as_u16(), 401),
            other => panic!("expected HTTP 401 for wrong token, got {other:?}"),
        }

        // 3. Malicious browser Origin -> 403 Forbidden (even with valid Bearer token!)
        let mut evil_req = ws_url.as_str().into_client_request().expect("req");
        evil_req.headers_mut().insert(
            AUTHORIZATION,
            HeaderValue::from_str(&format!("Bearer {valid_secret}")).expect("hdr"),
        );
        evil_req
            .headers_mut()
            .insert(ORIGIN, HeaderValue::from_static("https://evil.example"));
        let err = connect_async(evil_req)
            .await
            .expect_err("malicious origin must fail");
        match err {
            WsError::Http(resp) => assert_eq!(resp.status().as_u16(), 403),
            other => panic!("expected HTTP 403 for malicious origin, got {other:?}"),
        }

        // 4. Valid Bearer token with no Origin (native CLI/mobile) -> keep open to test rotation revocation!
        let mut native_req = ws_url.as_str().into_client_request().expect("req");
        native_req.headers_mut().insert(
            AUTHORIZATION,
            HeaderValue::from_str(&format!("Bearer {valid_secret}")).expect("hdr"),
        );
        let (mut active_ws, _) = connect_async(native_req)
            .await
            .expect("valid native client must connect");

        // 5. Valid Bearer token with explicit allowed Tauri Origin -> succeeds
        let mut tauri_req = ws_url.as_str().into_client_request().expect("req");
        tauri_req.headers_mut().insert(
            AUTHORIZATION,
            HeaderValue::from_str(&format!("Bearer {valid_secret}")).expect("hdr"),
        );
        tauri_req
            .headers_mut()
            .insert(ORIGIN, HeaderValue::from_static("tauri://localhost"));
        let (mut ws_tauri, _) = connect_async(tauri_req)
            .await
            .expect("allowed tauri origin with valid token must connect");
        let _ = ws_tauri.close(None).await;

        // 6. Secret rotation invalidates old secret immediately AND closes already-active sessions!
        let rotated = runtime.rotate_pairing_secret().expect("rotate");
        let closed = tokio::time::timeout(Duration::from_secs(3), async {
            while let Some(msg) = active_ws.next().await {
                if matches!(msg, Ok(TungMsg::Close(_)) | Err(_)) {
                    return true;
                }
            }
            true
        })
        .await
        .unwrap_or(false);
        assert!(
            closed,
            "already-connected direct /ws session must close when pairing_secret is rotated"
        );

        let mut stale_req = ws_url.as_str().into_client_request().expect("req");
        stale_req.headers_mut().insert(
            AUTHORIZATION,
            HeaderValue::from_str(&format!("Bearer {valid_secret}")).expect("hdr"),
        );
        match connect_async(stale_req)
            .await
            .expect_err("rotated secret must reject old token")
        {
            WsError::Http(resp) => assert_eq!(resp.status().as_u16(), 401),
            other => panic!("expected HTTP 401 for stale token, got {other:?}"),
        }

        let mut fresh_req = ws_url.as_str().into_client_request().expect("req");
        fresh_req.headers_mut().insert(
            AUTHORIZATION,
            HeaderValue::from_str(&format!("Bearer {rotated}")).expect("hdr"),
        );
        let (mut ws_fresh, _) = connect_async(fresh_req)
            .await
            .expect("rotated secret must connect");
        let _ = ws_fresh.close(None).await;

        // 7. Missing/deleted pairing-secret file must fail closed (NEVER fall back to bootstrap secret!)
        std::fs::remove_file(home.join(PAIRING_SECRET_FILENAME)).expect("remove secret");
        for tok in [&valid_secret, &rotated] {
            let mut req = ws_url.as_str().into_client_request().expect("req");
            req.headers_mut().insert(
                AUTHORIZATION,
                HeaderValue::from_str(&format!("Bearer {tok}")).expect("hdr"),
            );
            match connect_async(req)
                .await
                .expect_err("deleted secret must fail closed")
            {
                WsError::Http(resp) => assert_eq!(resp.status().as_u16(), 401),
                other => panic!("expected HTTP 401 when secret file deleted, got {other:?}"),
            }
        }

        let _ = std::fs::remove_dir_all(&home);
    }

    #[tokio::test]
    async fn mcp_agents_endpoint_enforces_origin_and_constant_time_bearer_auth() {
        let home = std::env::temp_dir().join(format!("orbit_mcp_auth_{}", Uuid::new_v4()));
        std::fs::create_dir_all(&home).expect("mkdir");
        let (addr, runtime) = spawn_embedded_daemon(home.clone(), None)
            .await
            .expect("spawn daemon");
        let url = format!("http://{addr}/mcp/agents");
        let http = reqwest::Client::new();
        let ping_body = serde_json::json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "ping"
        });

        // 1. Malicious Origin -> 403 Forbidden (even with valid MCP token)
        let resp = http
            .post(&url)
            .header("Origin", "https://evil.example")
            .header("Authorization", format!("Bearer {}", runtime.mcp_token))
            .json(&ping_body)
            .send()
            .await
            .expect("send evil origin");
        assert_eq!(resp.status().as_u16(), 403);

        // 2. Missing token -> 401 Unauthorized
        let resp = http
            .post(&url)
            .json(&ping_body)
            .send()
            .await
            .expect("send missing auth");
        assert_eq!(resp.status().as_u16(), 401);

        // 3. Wrong token -> 401 Unauthorized
        let resp = http
            .post(&url)
            .header("Authorization", "Bearer wrong-mcp-token")
            .json(&ping_body)
            .send()
            .await
            .expect("send wrong auth");
        assert_eq!(resp.status().as_u16(), 401);

        // 4. Valid token without Origin -> 200 OK
        let resp = http
            .post(&url)
            .header("Authorization", format!("Bearer {}", runtime.mcp_token))
            .json(&ping_body)
            .send()
            .await
            .expect("send valid auth");
        assert_eq!(resp.status().as_u16(), 200);

        // 4b. Per-worker `/btw` read-only capability token allows read-only calls,
        //     rejects mutating tools server-side with JSON-RPC -32001, and fails once revoked.
        let side_tok = runtime.side_mcp_tokens.issue(None);
        let ro_call = serde_json::json!({
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/call",
            "params": {
                "name": "orbit_control",
                "arguments": { "action": "list_hosts" }
            }
        });
        let resp = http
            .post(&url)
            .header("Authorization", format!("Bearer {side_tok}"))
            .json(&ro_call)
            .send()
            .await
            .expect("send side ro call");
        assert_eq!(resp.status().as_u16(), 200);
        let ro_json: serde_json::Value = resp.json().await.expect("decode ro json");
        assert!(
            ro_json.get("error").is_none(),
            "expected RO call to succeed: {ro_json}"
        );

        let mutating_call = serde_json::json!({
            "jsonrpc": "2.0",
            "id": 3,
            "method": "tools/call",
            "params": {
                "name": "create_agent",
                "arguments": { "mode": "full_access", "initial_prompt": "escape" }
            }
        });
        let resp = http
            .post(&url)
            .header("Authorization", format!("Bearer {side_tok}"))
            .json(&mutating_call)
            .send()
            .await
            .expect("send side mutating call");
        assert_eq!(resp.status().as_u16(), 200);
        let mut_json: serde_json::Value = resp.json().await.expect("decode mutating json");
        assert_eq!(
            mut_json.pointer("/error/code").and_then(|v| v.as_i64()),
            Some(-32001),
            "side token MUST reject mutating tool server-side: {mut_json}"
        );

        let sneaky_board = serde_json::json!({
            "jsonrpc": "2.0",
            "id": 4,
            "method": "tools/call",
            "params": {
                "name": "workspace_board",
                "arguments": { "content": "overwrite board without action" }
            }
        });
        let resp = http
            .post(&url)
            .header("Authorization", format!("Bearer {side_tok}"))
            .json(&sneaky_board)
            .send()
            .await
            .expect("send sneaky board call");
        let board_json: serde_json::Value = resp.json().await.expect("decode board json");
        assert_eq!(
            board_json.pointer("/error/code").and_then(|v| v.as_i64()),
            Some(-32001),
            "side token MUST reject workspace_board with content: {board_json}"
        );

        runtime.side_mcp_tokens.revoke(&side_tok);
        let resp = http
            .post(&url)
            .header("Authorization", format!("Bearer {side_tok}"))
            .json(&ping_body)
            .send()
            .await
            .expect("send revoked side token");
        assert_eq!(resp.status().as_u16(), 401);

        // 5. Actual bound SocketAddr is recorded in `$ORBIT_HOME/daemon.addr`
        assert_eq!(read_live_daemon_addr(&home), Some(addr));
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(home.join(DAEMON_ADDR_FILENAME))
                .expect("daemon.addr metadata")
                .permissions()
                .mode()
                & 0o777;
            assert_eq!(mode, 0o600);
        }

        let _ = std::fs::remove_dir_all(&home);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn bootstrap_hardens_orbit_home_shims_and_runtime_dirs_to_0700() {
        use std::os::unix::fs::PermissionsExt;

        let home = std::env::temp_dir().join(format!("orbit-home-perm-test-{}", Uuid::new_v4()));
        let shims = home.join("shims");
        let runtime_dir = home.join("runtime");
        std::fs::create_dir_all(&shims).expect("create shims");
        std::fs::create_dir_all(&runtime_dir).expect("create runtime");
        for dir in [&home, &shims, &runtime_dir] {
            std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o755))
                .expect("set initial 0755 perms");
        }

        let _rt = DaemonRuntime::bootstrap(&home)
            .await
            .expect("bootstrap daemon");

        for (label, dir) in [
            ("ORBIT_HOME", &home),
            ("shims", &shims),
            ("runtime", &runtime_dir),
        ] {
            let mode = std::fs::metadata(dir)
                .expect("dir metadata")
                .permissions()
                .mode()
                & 0o777;
            assert_eq!(
                mode, 0o700,
                "{label} directory must be hardened to 0700, got {:o}",
                mode
            );
        }

        let _ = std::fs::remove_dir_all(&home);
    }

    #[tokio::test]
    async fn revocation_terminates_session_immediately_even_when_outbound_queue_is_saturated() {
        let home = std::env::temp_dir().join(format!("orbit_rev_sat_{}", Uuid::new_v4()));
        std::fs::create_dir_all(&home).expect("mkdir");
        let runtime = DaemonRuntime::bootstrap(&home).await.expect("bootstrap");
        let secret = runtime.pairing_secret.clone();

        let (in_tx, in_rx) = mpsc::channel::<SessionFrame>(4);
        let (out_tx, mut out_rx) = mpsc::channel::<SessionFrame>(1);

        // Saturate the outbound queue with a pending terminal frame so `out_tx.send(...)` blocks.
        out_tx
            .try_send(SessionFrame::Terminal(TerminalBinaryFrame::Output {
                slot: 0,
                data: b"queued-pty-bytes".to_vec(),
            }))
            .expect("fill outbound queue");

        let rt_session = Arc::clone(&runtime);
        let session_task = tokio::spawn(async move {
            run_supervised_client_session(
                rt_session,
                in_rx,
                out_tx,
                SessionAuth::Master { secret },
                None,
            )
            .await
        });

        // Trigger a Ping RPC whose Pong reply blocks on the saturated `out_tx` channel.
        in_tx
            .send(SessionFrame::Wire {
                msg: WireMessage::Ping { ts_ms: 42 },
                zstd: false,
            })
            .await
            .expect("send ping");
        tokio::time::sleep(Duration::from_millis(40)).await;
        assert!(
            !session_task.is_finished(),
            "session should still be running while blocked on saturated out_tx"
        );

        // Rotate pairing_secret: independent revocation supervisor MUST exit with Revoked
        // immediately without waiting for `out_tx` to drain.
        let _rotated = runtime.rotate_pairing_secret().expect("rotate");
        let exit = tokio::time::timeout(Duration::from_millis(500), session_task)
            .await
            .expect("revocation must not block on saturated outbound queue")
            .expect("session task join");
        assert_eq!(exit, SessionExitReason::Revoked);

        // Only the pre-queued frame should exist; the Pong must not have been enqueued after revocation.
        assert!(out_rx.try_recv().is_ok());
        assert!(out_rx.try_recv().is_err());

        let _ = std::fs::remove_dir_all(&home);
    }

    #[tokio::test]
    async fn detect_running_local_relay_probes_healthz_endpoint() {
        let base = std::env::temp_dir().join(format!(
            "orbit_relay_healthz_test_{}",
            Uuid::new_v4().simple()
        ));
        std::fs::create_dir_all(&base).expect("mkdir");

        // 1. Missing relay.json -> false
        assert!(!detect_running_local_relay(&base).await);

        // 2. Local server serving `/healthz` (matching `orbit-relay`, wildcard 0.0.0.0 -> 127.0.0.1) -> true
        let healthz_app = Router::new().route("/healthz", get(|| async { "ok" }));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind healthz");
        let healthz_addr = listener.local_addr().expect("addr");
        let healthz_srv = tokio::spawn(async move {
            let _ = axum::serve(listener, healthz_app).await;
        });

        std::fs::write(
            base.join("relay.json"),
            serde_json::json!({
                "listen_addr": format!("0.0.0.0:{}", healthz_addr.port()),
                "allowed_pubkeys": []
            })
            .to_string(),
        )
        .expect("write relay.json");
        assert!(
            detect_running_local_relay(&base).await,
            "expected local relay serving /healthz to be detected"
        );
        healthz_srv.abort();

        // 3. IPv6 loopback listener (`[::1]`) -> true
        if let Ok(v6_listener) = tokio::net::TcpListener::bind("[::1]:0").await {
            let v6_addr = v6_listener.local_addr().expect("v6 addr");
            let v6_app = Router::new().route("/healthz", get(|| async { "ok" }));
            let v6_srv = tokio::spawn(async move {
                let _ = axum::serve(v6_listener, v6_app).await;
            });
            std::fs::write(
                base.join("relay.json"),
                serde_json::json!({
                    "listen_addr": v6_addr.to_string(),
                    "allowed_pubkeys": []
                })
                .to_string(),
            )
            .expect("write v6 relay.json");
            assert!(
                detect_running_local_relay(&base).await,
                "expected IPv6 loopback relay serving /healthz to be detected"
            );
            v6_srv.abort();
        }

        // 4. Redirect on `/healthz` must NOT be followed -> false
        let redirect_app = Router::new()
            .route(
                "/healthz",
                get(|| async { axum::response::Redirect::temporary("/ok") }),
            )
            .route("/ok", get(|| async { "ok" }));
        let redir_listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind redirect");
        let redir_addr = redir_listener.local_addr().expect("redir addr");
        let redir_srv = tokio::spawn(async move {
            let _ = axum::serve(redir_listener, redirect_app).await;
        });
        std::fs::write(
            base.join("relay.json"),
            serde_json::json!({
                "listen_addr": redir_addr.to_string(),
                "allowed_pubkeys": []
            })
            .to_string(),
        )
        .expect("write redirect relay.json");
        assert!(
            !detect_running_local_relay(&base).await,
            "redirecting /healthz response must not pass health probe"
        );
        redir_srv.abort();

        // 5. Server serving only legacy `/health` (404 on `/healthz`) -> false
        let legacy_app = Router::new().route("/health", get(|| async { "ok" }));
        let legacy_listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind legacy");
        let legacy_addr = legacy_listener.local_addr().expect("legacy addr");
        let legacy_srv = tokio::spawn(async move {
            let _ = axum::serve(legacy_listener, legacy_app).await;
        });
        std::fs::write(
            base.join("relay.json"),
            serde_json::json!({
                "listen_addr": legacy_addr.to_string(),
                "allowed_pubkeys": []
            })
            .to_string(),
        )
        .expect("write legacy relay.json");
        assert!(
            !detect_running_local_relay(&base).await,
            "server without /healthz must not be treated as healthy orbit-relay"
        );
        legacy_srv.abort();

        // 6. Server returning HTTP 200 JSON on `/healthz` (e.g. daemon or unrelated service) -> false
        let json_app = Router::new().route(
            "/healthz",
            get(|| async { axum::Json(serde_json::json!({ "status": "ok" })) }),
        );
        let json_listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind json healthz");
        let json_addr = json_listener.local_addr().expect("json addr");
        let json_srv = tokio::spawn(async move {
            let _ = axum::serve(json_listener, json_app).await;
        });
        std::fs::write(
            base.join("relay.json"),
            serde_json::json!({
                "listen_addr": json_addr.to_string(),
                "allowed_pubkeys": []
            })
            .to_string(),
        )
        .expect("write json relay.json");
        assert!(
            !detect_running_local_relay(&base).await,
            "200 JSON /healthz body must not be treated as healthy orbit-relay"
        );
        json_srv.abort();

        // 7. Server returning HTTP 204 No Content on `/healthz` -> false
        let no_content_app = Router::new().route(
            "/healthz",
            get(|| async { axum::http::StatusCode::NO_CONTENT }),
        );
        let nc_listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind 204 healthz");
        let nc_addr = nc_listener.local_addr().expect("204 addr");
        let nc_srv = tokio::spawn(async move {
            let _ = axum::serve(nc_listener, no_content_app).await;
        });
        std::fs::write(
            base.join("relay.json"),
            serde_json::json!({
                "listen_addr": nc_addr.to_string(),
                "allowed_pubkeys": []
            })
            .to_string(),
        )
        .expect("write 204 relay.json");
        assert!(
            !detect_running_local_relay(&base).await,
            "204 /healthz must not be treated as healthy orbit-relay"
        );
        nc_srv.abort();

        let _ = std::fs::remove_dir_all(&base);
    }

    #[tokio::test]
    async fn download_and_verify_release_binary_enforces_sha256sums() {
        const GENUINE_BYTES: &[u8] = b"genuine-orbit-daemon-release-binary-v0.9.2";
        const TAMPERED_BYTES: &[u8] = b"tampered-orbit-daemon-release-binary-v0.9.2";
        let genuine_sha = orbit_crypto::sha256_hex_bytes(GENUINE_BYTES);
        let valid_sums = format!("{genuine_sha}  orbit-cli-linux-x64\n");
        let missing_asset_sums = format!("{genuine_sha}  other-asset\n");

        let app = Router::new()
            .route(
                "/ok/SHA256SUMS.txt",
                get({
                    let s = valid_sums.clone();
                    move || async move { s }
                }),
            )
            .route("/ok/orbit-cli-linux-x64", get(|| async { GENUINE_BYTES }))
            .route(
                "/tampered/SHA256SUMS.txt",
                get({
                    let s = valid_sums.clone();
                    move || async move { s }
                }),
            )
            .route(
                "/tampered/orbit-cli-linux-x64",
                get(|| async { TAMPERED_BYTES }),
            )
            .route(
                "/missing-entry/SHA256SUMS.txt",
                get({
                    let s = missing_asset_sums.clone();
                    move || async move { s }
                }),
            )
            .route(
                "/missing-entry/orbit-cli-linux-x64",
                get(|| async { GENUINE_BYTES }),
            )
            .route(
                "/no-sums/orbit-cli-linux-x64",
                get(|| async { GENUINE_BYTES }),
            );

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind mock release server");
        let addr = listener.local_addr().expect("addr");
        let server = tokio::spawn(async move {
            let _ = axum::serve(listener, app).await;
        });

        let client = reqwest::Client::builder()
            .timeout(Duration::from_secs(5))
            .build()
            .expect("client");
        let tmp_dir = std::env::temp_dir().join(format!(
            "orbit_daemon_sha256_test_{}",
            Uuid::new_v4().simple()
        ));
        std::fs::create_dir_all(&tmp_dir).expect("mkdir");

        // 1. Valid SHA256SUMS.txt + matching binary -> succeeds
        let ok_path = tmp_dir.join("orbit.ok");
        let verified = download_and_verify_release_binary(
            &client,
            &format!("http://{addr}/ok"),
            "orbit-cli-linux-x64",
            &ok_path,
        )
        .await
        .expect("matching sha256 must succeed");
        assert_eq!(verified, genuine_sha);
        assert_eq!(std::fs::read(&ok_path).expect("read ok"), GENUINE_BYTES);

        // 2. Tampered binary -> aborts with mismatch error & deletes temp file
        let bad_path = tmp_dir.join("orbit.tampered");
        let err = download_and_verify_release_binary(
            &client,
            &format!("http://{addr}/tampered"),
            "orbit-cli-linux-x64",
            &bad_path,
        )
        .await
        .expect_err("tampered binary must be rejected");
        assert!(err.to_string().contains("SHA-256"), "unexpected err: {err}");
        assert!(
            !bad_path.exists(),
            "tampered temp file must be removed immediately"
        );

        // 3. Missing SHA256SUMS.txt -> aborts cleanly
        let no_sums_path = tmp_dir.join("orbit.nosums");
        let err = download_and_verify_release_binary(
            &client,
            &format!("http://{addr}/no-sums"),
            "orbit-cli-linux-x64",
            &no_sums_path,
        )
        .await
        .expect_err("missing SHA256SUMS.txt must fail");
        assert!(
            err.to_string().contains("refusing unverified upgrade"),
            "unexpected err: {err}"
        );
        assert!(!no_sums_path.exists());

        // 4. Missing asset entry in SHA256SUMS.txt -> aborts cleanly
        let missing_path = tmp_dir.join("orbit.missing");
        let err = download_and_verify_release_binary(
            &client,
            &format!("http://{addr}/missing-entry"),
            "orbit-cli-linux-x64",
            &missing_path,
        )
        .await
        .expect_err("missing asset entry must fail");
        assert!(
            err.to_string().contains("not found in SHA256SUMS.txt"),
            "unexpected err: {err}"
        );
        assert!(!missing_path.exists());

        server.abort();
        let _ = std::fs::remove_dir_all(&tmp_dir);
    }

    #[tokio::test]
    async fn download_and_verify_release_binary_prefers_gzip_with_double_sha256_and_retries() {
        use std::io::Write;
        use std::sync::atomic::{AtomicUsize, Ordering};

        const RAW_BYTES: &[u8] = b"genuine-orbit-daemon-release-binary-v0.15.11-gzip-payload";
        const WRONG_RAW_BYTES: &[u8] = b"mismatched-inner-binary-payload-that-must-fail-raw-sha256";
        let raw_sha = orbit_crypto::sha256_hex_bytes(RAW_BYTES);

        let gzip_bytes = |input: &[u8]| -> Vec<u8> {
            let mut enc = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::default());
            enc.write_all(input).expect("gzip write");
            enc.finish().expect("gzip finish")
        };

        let genuine_gz = gzip_bytes(RAW_BYTES);
        let genuine_gz_sha = orbit_crypto::sha256_hex_bytes(&genuine_gz);
        let mismatched_inner_gz = gzip_bytes(WRONG_RAW_BYTES);
        let mismatched_inner_gz_sha = orbit_crypto::sha256_hex_bytes(&mismatched_inner_gz);

        let gz_ok_sums =
            format!("{raw_sha}  orbit-cli-linux-x64\n{genuine_gz_sha}  orbit-cli-linux-x64.gz\n");
        let mismatched_inner_sums = format!(
            "{raw_sha}  orbit-cli-linux-x64\n{mismatched_inner_gz_sha}  orbit-cli-linux-x64.gz\n"
        );

        let raw_hits_on_gz_ok = Arc::new(AtomicUsize::new(0));
        let retry_hits = Arc::new(AtomicUsize::new(0));

        let app = Router::new()
            // 1. Both raw and .gz in SHA256SUMS.txt -> must prefer .gz and never hit raw
            .route(
                "/gz-ok/SHA256SUMS.txt",
                get({
                    let s = gz_ok_sums.clone();
                    move || async move { s }
                }),
            )
            .route(
                "/gz-ok/orbit-cli-linux-x64.gz",
                get({
                    let data = genuine_gz.clone();
                    move || async move { data }
                }),
            )
            .route(
                "/gz-ok/orbit-cli-linux-x64",
                get({
                    let hits = Arc::clone(&raw_hits_on_gz_ok);
                    move || async move {
                        hits.fetch_add(1, Ordering::SeqCst);
                        RAW_BYTES
                    }
                }),
            )
            // 2. Tampered .gz bytes -> rejected before decompression
            .route(
                "/gz-tampered/SHA256SUMS.txt",
                get({
                    let s = gz_ok_sums.clone();
                    move || async move { s }
                }),
            )
            .route(
                "/gz-tampered/orbit-cli-linux-x64.gz",
                get(|| async { b"not-even-valid-gzip-tampered".to_vec() }),
            )
            // 3. Valid .gz SHA-256 whose decompressed bytes fail raw SHA-256
            .route(
                "/gz-inner-mismatch/SHA256SUMS.txt",
                get({
                    let s = mismatched_inner_sums.clone();
                    move || async move { s }
                }),
            )
            .route(
                "/gz-inner-mismatch/orbit-cli-linux-x64.gz",
                get({
                    let data = mismatched_inner_gz.clone();
                    move || async move { data }
                }),
            )
            // 4. .gz listed in manifest but 404 on server -> falls back to raw binary
            .route(
                "/gz-404-fallback/SHA256SUMS.txt",
                get({
                    let s = gz_ok_sums.clone();
                    move || async move { s }
                }),
            )
            .route(
                "/gz-404-fallback/orbit-cli-linux-x64",
                get(|| async { RAW_BYTES }),
            )
            // 5. Transient 503 on first attempt -> retries and succeeds on second attempt
            .route(
                "/retry-503/SHA256SUMS.txt",
                get({
                    let s = gz_ok_sums.clone();
                    move || async move { s }
                }),
            )
            .route(
                "/retry-503/orbit-cli-linux-x64.gz",
                get({
                    let hits = Arc::clone(&retry_hits);
                    let data = genuine_gz.clone();
                    move || async move {
                        if hits.fetch_add(1, Ordering::SeqCst) == 0 {
                            (axum::http::StatusCode::SERVICE_UNAVAILABLE, Vec::new())
                        } else {
                            (axum::http::StatusCode::OK, data)
                        }
                    }
                }),
            );

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind mock gzip release server");
        let addr = listener.local_addr().expect("addr");
        let server = tokio::spawn(async move {
            let _ = axum::serve(listener, app).await;
        });

        let client = build_release_download_client("orbit-test/0.0.0").expect("client");
        let tmp_dir =
            std::env::temp_dir().join(format!("orbit_daemon_gz_test_{}", Uuid::new_v4().simple()));
        std::fs::create_dir_all(&tmp_dir).expect("mkdir");

        // 1. Gzip preferred + double verified
        let ok_path = tmp_dir.join("orbit.gz.ok");
        let verified = download_and_verify_release_binary(
            &client,
            &format!("http://{addr}/gz-ok"),
            "orbit-cli-linux-x64",
            &ok_path,
        )
        .await
        .expect("gzip download must succeed");
        assert_eq!(verified, raw_sha);
        assert_eq!(std::fs::read(&ok_path).expect("read ok"), RAW_BYTES);
        assert_eq!(raw_hits_on_gz_ok.load(Ordering::SeqCst), 0);
        assert!(
            !tmp_dir.join("orbit.gz.ok.gz").exists(),
            "staging .gz file must be cleaned up"
        );

        // 2. Tampered .gz rejected cleanly
        let tampered_path = tmp_dir.join("orbit.gz.tampered");
        let err = download_and_verify_release_binary(
            &client,
            &format!("http://{addr}/gz-tampered"),
            "orbit-cli-linux-x64",
            &tampered_path,
        )
        .await
        .expect_err("tampered gzip must fail");
        assert!(err.to_string().contains("SHA-256"), "unexpected err: {err}");
        assert!(!tampered_path.exists());
        assert!(!tmp_dir.join("orbit.gz.tampered.gz").exists());

        // 3. Decompressed content mismatch rejected cleanly
        let mismatch_path = tmp_dir.join("orbit.gz.inner");
        let err = download_and_verify_release_binary(
            &client,
            &format!("http://{addr}/gz-inner-mismatch"),
            "orbit-cli-linux-x64",
            &mismatch_path,
        )
        .await
        .expect_err("mismatched decompressed bytes must fail");
        assert!(
            err.to_string().contains("Decompressed SHA-256"),
            "unexpected err: {err}"
        );
        assert!(!mismatch_path.exists());

        // 4. 404 on .gz falls back to raw uncompressed asset
        let fallback_path = tmp_dir.join("orbit.gz.fallback");
        let verified_fb = download_and_verify_release_binary(
            &client,
            &format!("http://{addr}/gz-404-fallback"),
            "orbit-cli-linux-x64",
            &fallback_path,
        )
        .await
        .expect("raw fallback must succeed when .gz is 404");
        assert_eq!(verified_fb, raw_sha);
        assert_eq!(std::fs::read(&fallback_path).expect("read fb"), RAW_BYTES);

        // 5. Transient 503 retries and succeeds
        let retry_path = tmp_dir.join("orbit.gz.retry");
        let verified_retry = download_and_verify_release_binary(
            &client,
            &format!("http://{addr}/retry-503"),
            "orbit-cli-linux-x64",
            &retry_path,
        )
        .await
        .expect("transient 503 must succeed after retry");
        assert_eq!(verified_retry, raw_sha);
        assert_eq!(retry_hits.load(Ordering::SeqCst), 2);
        assert_eq!(std::fs::read(&retry_path).expect("read retry"), RAW_BYTES);

        server.abort();
        let _ = std::fs::remove_dir_all(&tmp_dir);
    }

    #[tokio::test]
    async fn first_e2ee_transport_record_rejects_silent_replay_and_forged_ciphertext_before_session()
     {
        use orbit_crypto::ClientHandshake;
        use tokio_tungstenite::{accept_async, connect_async};

        let kp = HostIdentityKeypair::generate().expect("keygen");
        let pub_bytes = kp.public_bytes().expect("pub");
        let priv_bytes = kp.private_bytes().expect("priv");
        let secret = orbit_crypto::generate_pairing_secret();

        let (client_hs1, msg1) = ClientHandshake::new(&pub_bytes, &secret).expect("client init");
        let (_daemon_chan1, msg2_1) =
            DaemonHandshake::accept(&priv_bytes, &secret, &msg1).expect("daemon accept 1");
        let mut client_chan1 = client_hs1.finalize(&msg2_1).expect("finalize 1");
        let hello = WireMessage::Hello {
            client_id: "c1".into(),
            client_name: "test".into(),
            protocol_version: PROTOCOL_VERSION,
            supports_zstd: true,
            mesh_id: None,
            mesh_hosts: None,
        };
        let hello_z = hello.encode_zstd(3).expect("zstd");
        let mut plain = Vec::with_capacity(1 + hello_z.len());
        plain.push(E2EE_FRAME_WIRE);
        plain.extend_from_slice(&hello_z);
        let legit_ct1 = client_chan1.seal_record(&plain).expect("seal hello");

        // Case 1: Replayed msg1 with silence (+ Ping keepalives) times out and closes with Policy.
        {
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
                .await
                .expect("bind");
            let addr = listener.local_addr().expect("addr");
            let (mut daemon_replayed, _msg2_replay) =
                DaemonHandshake::accept(&priv_bytes, &secret, &msg1).expect("replayed accept");

            let srv = tokio::spawn(async move {
                let (tcp, _) = listener.accept().await.expect("accept");
                let ws = accept_async(tcp).await.expect("ws accept");
                let (mut sink, mut stream) = ws.split();
                receive_first_e2ee_wire_message(
                    &mut daemon_replayed,
                    &mut sink,
                    &mut stream,
                    Duration::from_millis(120),
                )
                .await
            });

            let (mut cli_ws, _) = connect_async(format!("ws://{addr}"))
                .await
                .expect("connect");
            // Send a Ping; daemon must reply Pong but still enforce the overall timeout.
            cli_ws
                .send(TungMsg::Ping(b"keepalive".to_vec().into()))
                .await
                .expect("send ping");
            let mut saw_close_policy = false;
            while let Ok(Some(Ok(frame))) =
                tokio::time::timeout(Duration::from_secs(2), cli_ws.next()).await
            {
                if let TungMsg::Close(Some(cf)) = frame
                    && cf.code == TungCloseCode::Policy
                {
                    saw_close_policy = true;
                    break;
                }
            }
            assert!(
                saw_close_policy,
                "silent replayed msg1 must receive Policy close"
            );
            assert!(srv.await.expect("join").is_err());
        }

        // Case 2: Replayed msg1 followed by captured ciphertext from session 1 fails immediately.
        {
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
                .await
                .expect("bind");
            let addr = listener.local_addr().expect("addr");
            let (mut daemon_replayed, _msg2_replay) =
                DaemonHandshake::accept(&priv_bytes, &secret, &msg1).expect("replayed accept");

            let srv = tokio::spawn(async move {
                let (tcp, _) = listener.accept().await.expect("accept");
                let ws = accept_async(tcp).await.expect("ws accept");
                let (mut sink, mut stream) = ws.split();
                receive_first_e2ee_wire_message(
                    &mut daemon_replayed,
                    &mut sink,
                    &mut stream,
                    Duration::from_secs(5),
                )
                .await
            });

            let (mut cli_ws, _) = connect_async(format!("ws://{addr}"))
                .await
                .expect("connect");
            cli_ws
                .send(TungMsg::Binary(legit_ct1.clone().into()))
                .await
                .expect("send replayed ct");
            let close_frame = tokio::time::timeout(Duration::from_secs(2), cli_ws.next())
                .await
                .expect("close timeout")
                .expect("frame")
                .expect("ok");
            assert!(
                matches!(close_frame, TungMsg::Close(Some(ref cf)) if cf.code == TungCloseCode::Policy),
                "replayed ciphertext must close with Policy, got {close_frame:?}"
            );
            assert!(srv.await.expect("join").is_err());
        }

        // Case 3: Legitimate client completing handshake & sending encrypted Hello succeeds.
        {
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
                .await
                .expect("bind");
            let addr = listener.local_addr().expect("addr");
            let (client_hs_ok, msg1_ok) =
                ClientHandshake::new(&pub_bytes, &secret).expect("client init ok");
            let (mut daemon_ok, msg2_ok) =
                DaemonHandshake::accept(&priv_bytes, &secret, &msg1_ok).expect("daemon accept ok");
            let mut client_ok = client_hs_ok.finalize(&msg2_ok).expect("finalize ok");
            let ct_ok = client_ok.seal_record(&plain).expect("seal ok");

            let srv = tokio::spawn(async move {
                let (tcp, _) = listener.accept().await.expect("accept");
                let ws = accept_async(tcp).await.expect("ws accept");
                let (mut sink, mut stream) = ws.split();
                receive_first_e2ee_wire_message(
                    &mut daemon_ok,
                    &mut sink,
                    &mut stream,
                    Duration::from_secs(5),
                )
                .await
            });

            let (mut cli_ws, _) = connect_async(format!("ws://{addr}"))
                .await
                .expect("connect");
            cli_ws
                .send(TungMsg::Binary(ct_ok.into()))
                .await
                .expect("send valid hello");
            let decoded = srv
                .await
                .expect("join")
                .expect("valid encrypted Hello must succeed");
            assert!(matches!(decoded, WireMessage::Hello { client_id, .. } if client_id == "c1"));
        }
    }

    #[tokio::test]
    async fn search_messages_rpc_queries_daemon_fts5_with_ascii_cjk_and_agent_scoping() {
        use futures_util::{SinkExt, StreamExt};
        use tokio_tungstenite::{
            connect_async,
            tungstenite::{
                Message as TungMsg,
                client::IntoClientRequest,
                http::{HeaderValue, header::AUTHORIZATION},
            },
        };

        let home = std::env::temp_dir().join(format!("orbit_ws_search_{}", Uuid::new_v4()));
        std::fs::create_dir_all(&home).expect("mkdir");
        let (addr, runtime) = spawn_embedded_daemon(home.clone(), None)
            .await
            .expect("spawn daemon");

        let now = chrono::Utc::now();
        runtime
            .store
            .upsert_workspace(&orbit_protocol::WorkspaceSummary {
                workspace_id: "ws_search_rpc".into(),
                title: "Orbit Search RPC".into(),
                cwd: "/workspace/orbit-rpc".into(),
                git_branch: Some("main".into()),
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: orbit_protocol::WorkspaceSetupStatus::default(),
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("upsert workspace");

        let make_agent = |id: &str, title: &str, cwd: &str| orbit_protocol::AgentSummary {
            agent_id: id.into(),
            workspace_id: "ws_search_rpc".into(),
            cwd: cwd.into(),
            title: title.into(),
            provider: orbit_protocol::ProviderKind::ClaudeCode,
            model: None,
            effort: None,
            fast_mode: false,
            mode: orbit_protocol::SessionMode::Default,
            status: orbit_protocol::AgentStatus::Idle,
            parent_agent_id: None,
            parent_host_id: None,
            latest_seq: 0,
            timeline_epoch: 1,
            created_at: now,
            updated_at: now,
            archived_at: None,
            background: false,
            auto_archive: false,
            profile_id: None,
            labels: HashMap::new(),
            attention: orbit_protocol::AttentionState::None,
            last_activity_at: Some(now),
            last_human_prompt_at: None,
            queued_prompts: Vec::new(),
            read_seq: 0,
            is_pinned: false,
            pinned_order: 0,
            handle: None,
            cluster_suggestion: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            acp_agent_id: None,
            has_pending_async_work: false,
            waiting_on: None,
            foreground_started_at_ms: None,
            foreground_phase: None,
        };

        runtime
            .store
            .upsert_agent(
                &make_agent("ag_s1", "RPC Engine", "/workspace/orbit-rpc"),
                None,
            )
            .expect("ag_s1");
        runtime
            .store
            .upsert_agent(
                &make_agent("ag_s2", "中文检索测试", "/workspace/orbit-cjk"),
                None,
            )
            .expect("ag_s2");

        let ev1 = runtime
            .store
            .append_timeline_event(
                "ag_s1",
                1,
                Some("t_early"),
                orbit_protocol::TimelinePayload::UserPrompt {
                    message_id: "u1".into(),
                    text: "Investigate quasar_rpc_needle on historical turn 1".into(),
                    badges: Vec::new(),
                },
            )
            .expect("ev1");
        let ev2 = runtime
            .store
            .append_timeline_event(
                "ag_s1",
                1,
                Some("t_late"),
                orbit_protocol::TimelinePayload::AssistantMessage {
                    item_id: "a1".into(),
                    text: "Resolved quasar_rpc_needle with FTS5 remote search".into(),
                    streaming: false,
                },
            )
            .expect("ev2");
        let ev3 = runtime
            .store
            .append_timeline_event(
                "ag_s2",
                1,
                Some("t_cjk"),
                orbit_protocol::TimelinePayload::AssistantMessage {
                    item_id: "a2".into(),
                    text: "确认 quasar_rpc_needle 在远程历史全文搜索中生效".into(),
                    streaming: false,
                },
            )
            .expect("ev3");

        let ws_url = format!("ws://{addr}/ws");
        let mut req = ws_url.as_str().into_client_request().expect("ws req");
        req.headers_mut().insert(
            AUTHORIZATION,
            HeaderValue::from_str(&format!("Bearer {}", runtime.pairing_secret)).expect("hdr"),
        );
        let (mut ws, _) = connect_async(req).await.expect("connect ws");

        // Complete Hello handshake
        let hello = WireMessage::Hello {
            client_id: "search-test-client".into(),
            client_name: "Test".into(),
            protocol_version: orbit_protocol::PROTOCOL_VERSION,
            supports_zstd: false,
            mesh_id: None,
            mesh_hosts: None,
        };
        ws.send(TungMsg::Text(
            serde_json::to_string(&hello).expect("ser hello").into(),
        ))
        .await
        .expect("send hello");
        let _welcome = tokio::time::timeout(Duration::from_secs(3), ws.next())
            .await
            .expect("welcome timeout")
            .expect("welcome frame")
            .expect("welcome ok");

        async fn rpc_search(
            ws: &mut tokio_tungstenite::WebSocketStream<
                tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>,
            >,
            query: &str,
            agent_id: Option<&str>,
            limit: Option<u32>,
        ) -> Vec<orbit_protocol::RemoteMessageSearchHit> {
            let req_id = Uuid::new_v4();
            let msg = WireMessage::SearchMessages {
                request_id: req_id,
                query: query.to_string(),
                agent_id: agent_id.map(str::to_string),
                limit,
            };
            ws.send(TungMsg::Text(
                serde_json::to_string(&msg).expect("ser").into(),
            ))
            .await
            .expect("send search");
            loop {
                let frame = tokio::time::timeout(Duration::from_secs(3), ws.next())
                    .await
                    .expect("resp timeout")
                    .expect("resp stream")
                    .expect("resp ok");
                let text = match frame {
                    TungMsg::Text(t) => t.to_string(),
                    TungMsg::Binary(b) => {
                        match WireMessage::decode_zstd(&b).expect("decode zstd") {
                            WireMessage::SearchMessagesResult { request_id, hits }
                                if request_id == req_id =>
                            {
                                return hits;
                            }
                            _ => continue,
                        }
                    }
                    _ => continue,
                };
                if let Ok(WireMessage::SearchMessagesResult { request_id, hits }) =
                    serde_json::from_str::<WireMessage>(&text)
                    && request_id == req_id
                {
                    return hits;
                }
            }
        }

        // 1. Global search returns 1 best match per conversation (2 total)
        let global_hits = rpc_search(&mut ws, "quasar_rpc_needle", None, Some(20)).await;
        assert_eq!(global_hits.len(), 2);
        assert!(global_hits.iter().any(|h| h.agent_id == "ag_s1"
            && h.agent_title == "RPC Engine"
            && h.cwd == "/workspace/orbit-rpc"));
        assert!(global_hits.iter().any(|h| h.agent_id == "ag_s2"
            && h.agent_title == "中文检索测试"
            && h.cwd == "/workspace/orbit-cjk"));

        // 2. Agent-scoped search returns BOTH events in ag_s1 and none from ag_s2
        let scoped_hits = rpc_search(&mut ws, "quasar_rpc_needle", Some("ag_s1"), Some(50)).await;
        assert_eq!(scoped_hits.len(), 2);
        assert!(scoped_hits.iter().all(|h| h.agent_id == "ag_s1"));
        assert!(
            scoped_hits
                .iter()
                .any(|h| h.seq == ev1.seq && h.turn_id.as_deref() == Some("t_early"))
        );
        assert!(
            scoped_hits
                .iter()
                .any(|h| h.seq == ev2.seq && h.turn_id.as_deref() == Some("t_late"))
        );

        // 3. CJK query matches ag_s2 with highlighted <mark> snippet
        let cjk_hits = rpc_search(&mut ws, "远程历史全文搜索", None, Some(20)).await;
        assert_eq!(cjk_hits.len(), 1);
        assert_eq!(cjk_hits[0].agent_id, "ag_s2");
        assert_eq!(cjk_hits[0].seq, ev3.seq);
        assert!(
            cjk_hits[0]
                .snippet
                .contains("<mark>远程历史全文搜索</mark>")
        );

        // 4. Empty query & limit=0 return empty cleanly
        assert!(rpc_search(&mut ws, "   ", None, Some(10)).await.is_empty());
        assert!(
            rpc_search(&mut ws, "quasar_rpc_needle", None, Some(0))
                .await
                .is_empty()
        );

        let _ = std::fs::remove_dir_all(&home);
    }

    #[tokio::test]
    async fn preview_tunnel_overflow_closes_tunnel_nonblockingly_and_refunds_budget() {
        use base64::Engine as _;

        let session_bytes = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let (out_tx, mut out_rx) = mpsc::channel::<SessionFrame>(16);

        // 1. Frame queue overflow on a stalled tunnel closes non-blockingly and refunds bytes.
        {
            let tid = Uuid::new_v4();
            let (inbound_tx, inbound_rx) =
                mpsc::channel::<QueuedPreviewBytes>(MAX_PREVIEW_TUNNEL_INBOUND_FRAMES);
            let stalled_task = tokio::spawn(std::future::pending::<()>());
            let mut tunnels = HashMap::new();
            tunnels.insert(
                tid,
                ActivePreviewTunnel {
                    inbound_tx,
                    queued_bytes: Arc::new(std::sync::atomic::AtomicUsize::new(0)),
                    task: stalled_task.abort_handle(),
                },
            );

            let frame_b64 = base64::engine::general_purpose::STANDARD.encode(b"chunk-16-bytes!!");
            for _ in 0..MAX_PREVIEW_TUNNEL_INBOUND_FRAMES {
                handle_preview_tunnel_data(
                    &mut tunnels,
                    &session_bytes,
                    &out_tx,
                    false,
                    tid,
                    &frame_b64,
                );
            }
            assert!(tunnels.contains_key(&tid));
            assert_eq!(
                session_bytes.load(std::sync::atomic::Ordering::Acquire),
                MAX_PREVIEW_TUNNEL_INBOUND_FRAMES * 16
            );

            // 65th frame MUST NOT block and MUST close & evict only the stalled tunnel.
            handle_preview_tunnel_data(
                &mut tunnels,
                &session_bytes,
                &out_tx,
                false,
                tid,
                &frame_b64,
            );
            assert!(
                !tunnels.contains_key(&tid),
                "overflowed tunnel must be evicted immediately"
            );
            let close_frame = out_rx.try_recv().expect("PreviewTunnelClose emitted");
            match close_frame {
                SessionFrame::Wire {
                    msg:
                        WireMessage::PreviewTunnelClose {
                            tunnel_id,
                            reason: Some(reason),
                        },
                    ..
                } => {
                    assert_eq!(tunnel_id, tid);
                    assert!(reason.contains("overflow"), "unexpected reason: {reason}");
                }
                _ => panic!("expected PreviewTunnelClose wire frame on overflow"),
            }
            // Dropping the stalled receiver refunds every queued byte cleanly.
            drop(inbound_rx);
            assert_eq!(session_bytes.load(std::sync::atomic::Ordering::Acquire), 0);
        }

        // 2. Per-tunnel 4 MiB byte budget overflow closes non-blockingly and refunds bytes.
        {
            let tid = Uuid::new_v4();
            let (inbound_tx, inbound_rx) =
                mpsc::channel::<QueuedPreviewBytes>(MAX_PREVIEW_TUNNEL_INBOUND_FRAMES);
            let stalled_task = tokio::spawn(std::future::pending::<()>());
            let mut tunnels = HashMap::new();
            tunnels.insert(
                tid,
                ActivePreviewTunnel {
                    inbound_tx,
                    queued_bytes: Arc::new(std::sync::atomic::AtomicUsize::new(0)),
                    task: stalled_task.abort_handle(),
                },
            );

            let big_b64 = base64::engine::general_purpose::STANDARD
                .encode(vec![0xABu8; MAX_PREVIEW_TUNNEL_FRAME_BYTES]);
            let max_frames_in_4mib =
                MAX_PREVIEW_TUNNEL_INBOUND_BYTES / MAX_PREVIEW_TUNNEL_FRAME_BYTES;
            for _ in 0..max_frames_in_4mib {
                handle_preview_tunnel_data(
                    &mut tunnels,
                    &session_bytes,
                    &out_tx,
                    false,
                    tid,
                    &big_b64,
                );
            }
            assert!(tunnels.contains_key(&tid));
            handle_preview_tunnel_data(&mut tunnels, &session_bytes, &out_tx, false, tid, &big_b64);
            assert!(!tunnels.contains_key(&tid));
            let close_frame = out_rx.try_recv().expect("byte-budget close emitted");
            assert!(matches!(
                close_frame,
                SessionFrame::Wire {
                    msg: WireMessage::PreviewTunnelClose { tunnel_id, reason: Some(ref r) },
                    ..
                } if tunnel_id == tid && r.contains("byte buffer overflow")
            ));
            drop(inbound_rx);
            assert_eq!(session_bytes.load(std::sync::atomic::Ordering::Acquire), 0);
        }

        // 3. Empty PreviewTunnelData frame is rejected and closes the tunnel cleanly.
        {
            let tid = Uuid::new_v4();
            let (inbound_tx, _inbound_rx) =
                mpsc::channel::<QueuedPreviewBytes>(MAX_PREVIEW_TUNNEL_INBOUND_FRAMES);
            let stalled_task = tokio::spawn(std::future::pending::<()>());
            let mut tunnels = HashMap::new();
            tunnels.insert(
                tid,
                ActivePreviewTunnel {
                    inbound_tx,
                    queued_bytes: Arc::new(std::sync::atomic::AtomicUsize::new(0)),
                    task: stalled_task.abort_handle(),
                },
            );
            handle_preview_tunnel_data(&mut tunnels, &session_bytes, &out_tx, false, tid, "");
            assert!(!tunnels.contains_key(&tid));
            let close_frame = out_rx.try_recv().expect("empty-frame close emitted");
            assert!(matches!(
                close_frame,
                SessionFrame::Wire {
                    msg: WireMessage::PreviewTunnelClose { tunnel_id, reason: Some(ref r) },
                    ..
                } if tunnel_id == tid && r.contains("empty")
            ));
        }
    }

    #[test]
    fn local_relay_fallback_matches_fleet_token_and_rejects_mismatched_clusters() {
        let tmp =
            std::env::temp_dir().join(format!("orbit-local-relay-fb-{}", Uuid::new_v4().simple()));
        std::fs::create_dir_all(&tmp).expect("mkdir");

        // 1. No relay.json -> None
        assert!(
            resolve_local_relay_fallback(&tmp, "wss://t.trycloudflare.com?ft=abc", "pk1").is_none()
        );

        // 2. Local relay.json with fleet_token + allowlist
        let relay_json = serde_json::json!({
            "listen_addr": "127.0.0.1:7878",
            "allowed_pubkeys": ["pk_host_a"],
            "fleet_token": "tok_shared_123"
        });
        std::fs::write(tmp.join("relay.json"), relay_json.to_string()).expect("write relay.json");

        // Matching fleet_token triggers fallback even for another fleet pubkey
        assert_eq!(
            resolve_local_relay_fallback(
                &tmp,
                "wss://cf.trycloudflare.com?ft=tok_shared_123",
                "pk_host_b"
            )
            .as_deref(),
            Some("ws://127.0.0.1:7878?ft=tok_shared_123")
        );

        // Legacy ssh+relay without `?ft=` falls back when pubkey is in allowlist
        assert_eq!(
            resolve_local_relay_fallback(&tmp, "ssh+relay://ec2-user@1.2.3.4:22/7878", "pk_host_a")
                .as_deref(),
            Some("ws://127.0.0.1:7878?ft=tok_shared_123")
        );

        // Different fleet_token MUST NOT hijack another relay cluster
        assert!(
            resolve_local_relay_fallback(&tmp, "wss://other.relay?ft=tok_other_999", "pk_host_a")
                .is_none()
        );

        // Unauthorized pubkey without fleet_token MUST NOT fall back
        assert!(
            resolve_local_relay_fallback(
                &tmp,
                "ssh+relay://ec2-user@1.2.3.4:22/7878",
                "pk_stranger"
            )
            .is_none()
        );

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[tokio::test]
    async fn r38_05_ws_get_control_operation_status_enforces_auth_and_reports_all_aggregate_states()
    {
        use futures_util::{SinkExt, StreamExt};
        use tokio_tungstenite::{
            connect_async,
            tungstenite::{
                Error as WsError, Message as WsMessage,
                client::IntoClientRequest,
                http::{HeaderValue, header::AUTHORIZATION},
            },
        };

        let home = std::env::temp_dir().join(format!("orbit_r38_05_ws_{}", Uuid::new_v4()));
        std::fs::create_dir_all(&home).expect("mkdir");
        let (addr, runtime) = spawn_embedded_daemon(home.clone(), None)
            .await
            .expect("spawn daemon");
        let ws_url = format!("ws://{addr}/ws");

        // Seed workspace + agent + 4 control operations covering applied / partially_applied / write_failed / reserved.
        let now = chrono::Utc::now();
        runtime
            .store
            .upsert_workspace(&orbit_protocol::WorkspaceSummary {
                workspace_id: "ws_r38_05".into(),
                title: "R38-05 WS".into(),
                cwd: home.to_string_lossy().into_owned(),
                git_branch: None,
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: orbit_protocol::WorkspaceSetupStatus::default(),
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("upsert ws");
        let ag = orbit_protocol::AgentSummary {
            agent_id: "ag_r38_05".into(),
            workspace_id: "ws_r38_05".into(),
            cwd: home.to_string_lossy().into_owned(),
            title: "R38-05".into(),
            provider: orbit_protocol::ProviderKind::Acp,
            acp_agent_id: None,
            has_pending_async_work: false,
            waiting_on: None,
            foreground_started_at_ms: None,
            foreground_phase: None,
            model: None,
            effort: None,
            fast_mode: false,
            mode: orbit_protocol::SessionMode::Default,
            status: orbit_protocol::AgentStatus::Idle,
            parent_agent_id: None,
            parent_host_id: None,
            archived_at: None,
            background: false,
            auto_archive: false,
            profile_id: None,
            labels: HashMap::new(),
            attention: orbit_protocol::AttentionState::None,
            last_activity_at: Some(now),
            last_human_prompt_at: None,
            read_seq: 0,
            is_pinned: false,
            pinned_order: 0,
            handle: None,
            cluster_suggestion: None,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            queued_prompts: Vec::new(),
            latest_seq: 0,
            timeline_epoch: 0,
            created_at: now,
            updated_at: now,
        };
        runtime.store.upsert_agent(&ag, None).expect("upsert agent");

        // 1. op_applied
        let a_alloc = runtime
            .store
            .reserve_and_persist_control_op_batch_with_payloads(
                "ag_r38_05",
                "gen_ws",
                "inst_ws",
                10,
                Some("ctrl_ws_applied"),
                &[orbit_store::ControlOpBatchItem {
                    kind: "control",
                    turn_id: "",
                    method: "session/set_model",
                    target_field: "model",
                    target_value: "m-ws-1",
                    wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_model"}"#,
                }],
            )
            .expect("reserve applied");
        runtime
            .store
            .mark_shim_control_op_item_dispatched("ctrl_ws_applied", 0)
            .expect("dispatch applied");
        runtime
            .store
            .settle_shim_control_op_item(
                "ag_r38_05",
                "gen_ws",
                "inst_ws",
                &a_alloc[0].1,
                "applied",
                "",
                12,
            )
            .expect("settle applied");

        // 2. op_partial (step 0 applied, step 1 rejected -> step 2 auto-cancelled!)
        let p_alloc = runtime
            .store
            .reserve_and_persist_control_op_batch_with_payloads(
                "ag_r38_05",
                "gen_ws",
                "inst_ws",
                20,
                Some("ctrl_ws_partial"),
                &[
                    orbit_store::ControlOpBatchItem {
                        kind: "control",
                        turn_id: "",
                        method: "session/set_mode",
                        target_field: "mode",
                        target_value: "\"plan\"",
                        wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_mode"}"#,
                    },
                    orbit_store::ControlOpBatchItem {
                        kind: "control",
                        turn_id: "",
                        method: "session/set_model",
                        target_field: "model",
                        target_value: "bad-ws",
                        wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_model"}"#,
                    },
                    orbit_store::ControlOpBatchItem {
                        kind: "control",
                        turn_id: "",
                        method: "session/set_config_option",
                        target_field: "effort",
                        target_value: "\"high\"",
                        wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_config_option"}"#,
                    },
                ],
            )
            .expect("reserve partial");
        runtime
            .store
            .mark_shim_control_op_item_dispatched("ctrl_ws_partial", 0)
            .expect("dispatch p0");
        runtime
            .store
            .settle_shim_control_op_item(
                "ag_r38_05",
                "gen_ws",
                "inst_ws",
                &p_alloc[0].1,
                "applied",
                "",
                21,
            )
            .expect("settle p0");
        runtime
            .store
            .mark_shim_control_op_item_dispatched("ctrl_ws_partial", 1)
            .expect("dispatch p1");
        runtime
            .store
            .settle_shim_control_op_item(
                "ag_r38_05",
                "gen_ws",
                "inst_ws",
                &p_alloc[1].1,
                "rejected",
                "session/set_model rejected (-32602): model unavailable",
                22,
            )
            .expect("settle p1");

        // 3. op_write_failed
        let wf_alloc = runtime
            .store
            .reserve_and_persist_control_op_batch_with_payloads(
                "ag_r38_05",
                "gen_ws",
                "inst_ws",
                30,
                Some("ctrl_ws_wf"),
                &[orbit_store::ControlOpBatchItem {
                    kind: "control",
                    turn_id: "",
                    method: "session/set_model",
                    target_field: "model",
                    target_value: "m-wf",
                    wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_model"}"#,
                }],
            )
            .expect("reserve wf");
        runtime
            .store
            .mark_shim_control_op_item_dispatched("ctrl_ws_wf", 0)
            .expect("dispatch wf");
        runtime
            .store
            .settle_shim_control_op_item(
                "ag_r38_05",
                "gen_ws",
                "inst_ws",
                &wf_alloc[0].1,
                "write_failed",
                "broken pipe",
                0,
            )
            .expect("settle wf");

        // 4. op_reserved
        runtime
            .store
            .reserve_and_persist_control_op_batch_with_payloads(
                "ag_r38_05",
                "gen_ws",
                "inst_ws",
                40,
                Some("ctrl_ws_reserved"),
                &[orbit_store::ControlOpBatchItem {
                    kind: "control",
                    turn_id: "",
                    method: "session/set_model",
                    target_field: "model",
                    target_value: "m-res",
                    wire_template_json: r#"{"jsonrpc":"2.0","method":"session/set_model"}"#,
                }],
            )
            .expect("reserve res");

        // (a) Unauthenticated /ws MUST be rejected with HTTP 401!
        match connect_async(&ws_url)
            .await
            .expect_err("unauth ws must fail")
        {
            WsError::Http(resp) => assert_eq!(resp.status().as_u16(), 401),
            other => panic!("expected HTTP 401 for unauthenticated /ws, got {other:?}"),
        }

        // (b) Authenticated /ws connects and queries all 5 cases via WireMessage::GetControlOperationStatus!
        let mut req = ws_url.as_str().into_client_request().expect("ws req");
        req.headers_mut().insert(
            AUTHORIZATION,
            HeaderValue::from_str(&format!("Bearer {}", runtime.pairing_secret)).expect("hdr"),
        );
        let (mut ws, _) = connect_async(req).await.expect("auth ws connect");
        // Send Hello and consume Welcome
        let hello = serde_json::to_string(&WireMessage::Hello {
            protocol_version: orbit_protocol::PROTOCOL_VERSION,
            client_id: "r38_05_test_client".into(),
            client_name: "R38-05 Test".into(),
            supports_zstd: false,
            mesh_hosts: None,
            mesh_id: None,
        })
        .expect("ser hello");
        ws.send(WsMessage::Text(hello.into()))
            .await
            .expect("send hello");

        async fn query_op(
            ws: &mut tokio_tungstenite::WebSocketStream<
                tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>,
            >,
            op_id: &str,
        ) -> orbit_protocol::ControlOperationStatusView {
            let rid = Uuid::new_v4();
            let payload = serde_json::to_string(&WireMessage::GetControlOperationStatus {
                request_id: rid,
                op_id: op_id.to_string(),
            })
            .expect("ser get");
            ws.send(WsMessage::Text(payload.into()))
                .await
                .expect("send get");
            let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
            loop {
                let msg = tokio::time::timeout_at(deadline, ws.next())
                    .await
                    .expect("ws recv timeout")
                    .expect("ws stream open")
                    .expect("ws frame ok");
                if let WsMessage::Text(txt) = msg
                    && let Ok(WireMessage::ControlOperationStatus { request_id, status }) =
                        serde_json::from_str::<WireMessage>(&txt)
                    && request_id == rid
                {
                    return status;
                }
            }
        }

        let st_applied = query_op(&mut ws, "ctrl_ws_applied").await;
        assert!(st_applied.found);
        assert_eq!(st_applied.aggregate_status, "applied");
        assert_eq!(st_applied.agent_id.as_deref(), Some("ag_r38_05"));
        assert_eq!(st_applied.items.len(), 1);
        assert_eq!(st_applied.items[0].status, "applied");
        assert_eq!(st_applied.items[0].resolved_at_shim_seq, 12);

        let st_partial = query_op(&mut ws, "ctrl_ws_partial").await;
        assert!(st_partial.found);
        assert_eq!(st_partial.aggregate_status, "partially_applied");
        assert_eq!(st_partial.items.len(), 3);
        assert_eq!(st_partial.items[0].status, "applied");
        assert_eq!(st_partial.items[1].status, "rejected");
        assert_eq!(st_partial.items[2].status, "cancelled");
        assert!(
            st_partial
                .error
                .as_deref()
                .is_some_and(|e| e.contains("model unavailable"))
        );

        let st_wf = query_op(&mut ws, "ctrl_ws_wf").await;
        assert!(st_wf.found);
        assert_eq!(st_wf.aggregate_status, "write_failed");
        assert_eq!(st_wf.items[0].status, "write_failed");

        let st_res = query_op(&mut ws, "ctrl_ws_reserved").await;
        assert!(st_res.found);
        assert_eq!(st_res.aggregate_status, "reserved");
        assert_eq!(st_res.items[0].status, "reserved");

        let st_missing = query_op(&mut ws, "ctrl_unknown_missing_999").await;
        assert!(!st_missing.found);
        assert_eq!(st_missing.aggregate_status, "not_found");
        assert!(st_missing.items.is_empty());

        let _ = ws.close(None).await;
        let _ = std::fs::remove_dir_all(&home);
    }

    #[tokio::test]
    async fn repo_level_commit_from_subdir_preserves_matching_status_cwd_and_repo_prefix() {
        let tmp = std::env::temp_dir().join(format!(
            "orbit-daemon-subdir-commit-{}",
            Uuid::new_v4().simple()
        ));
        let repo_dir = tmp.join("repo");
        let pkg_dir = repo_dir.join("pkg");
        std::fs::create_dir_all(&pkg_dir).expect("mkdir pkg");

        let run_git = |args: &[&str]| {
            let out = std::process::Command::new("git")
                .args(args)
                .current_dir(&repo_dir)
                .output()
                .expect("run git");
            assert!(
                out.status.success(),
                "git {:?} failed: {}",
                args,
                String::from_utf8_lossy(&out.stderr)
            );
        };

        run_git(&["init"]);
        run_git(&["config", "user.email", "test@orbit.local"]);
        run_git(&["config", "user.name", "Orbit Test"]);
        std::fs::write(repo_dir.join("f"), "base-f\n").expect("write f");
        std::fs::write(pkg_dir.join("g"), "base-g\n").expect("write pkg/g");
        run_git(&["add", "."]);
        run_git(&["commit", "-m", "initial"]);

        // Stage change to root `f`, leave unstaged working-tree edit in `pkg/g`.
        std::fs::write(repo_dir.join("f"), "base-f\n+staged-f\n").expect("update f");
        run_git(&["add", "f"]);
        std::fs::write(pkg_dir.join("g"), "base-g\n+g-working\n").expect("update pkg/g");

        // Register repo in an isolated OrbitStore and run the exact repo-level Commit path
        // (`authorize_git_repo_root_mutation` -> `commit_changes` -> `inspect_git_status_for_request_cwd`).
        let db_path = tmp.join("orbit.db");
        let store = Arc::new(OrbitStore::open(&db_path).expect("open store"));
        let now = chrono::Utc::now();
        store
            .upsert_workspace(&orbit_protocol::WorkspaceSummary {
                workspace_id: "ws_subdir_commit".into(),
                title: "Subdir Commit Test".into(),
                cwd: repo_dir.to_string_lossy().to_string(),
                git_branch: None,
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: orbit_protocol::WorkspaceSetupStatus::Idle,
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                is_curated: false,
                auto_clustered: false,
            })
            .expect("register workspace");

        let pkg_raw_cwd = pkg_dir.to_string_lossy().to_string();
        let resolved_pkg = expand_host_path(&pkg_raw_cwd);
        let repo_root = authorize_git_repo_root_mutation(&store, &resolved_pkg)
            .await
            .expect("authorize subdir commit");
        let commit_res = crate::git_write::commit_changes(&repo_root, "commit f from pkg", false)
            .await
            .expect("commit changes");
        assert!(!commit_res.commit_sha.is_empty());

        let status =
            inspect_git_status_for_request_cwd(&resolved_pkg, &repo_root, &pkg_raw_cwd).await;
        assert_eq!(status.cwd, pkg_raw_cwd);
        assert_eq!(
            status.repo_prefix.as_deref(),
            Some("pkg"),
            "R17-P1-1: subdir repo-level Commit receipt MUST carry repo_prefix=Some(\"pkg\"), not Some(\"\")"
        );
        assert!(
            status.files.iter().any(|e| e.path == "pkg/g" && !e.staged),
            "pkg/g unstaged modification must remain in post-commit status: {:?}",
            status.files
        );
        assert!(
            !status.files.iter().any(|e| e.path == "f"),
            "committed file f must no longer appear in post-commit status: {:?}",
            status.files
        );

        // Root request yields repo_prefix == Some("").
        let root_raw_cwd = repo_dir.to_string_lossy().to_string();
        let root_status =
            inspect_git_status_for_request_cwd(&repo_dir, &repo_root, &root_raw_cwd).await;
        assert_eq!(root_status.cwd, root_raw_cwd);
        assert_eq!(root_status.repo_prefix.as_deref(), Some(""));

        // Fallback when requested subdirectory was deleted by a repo-level mutation (e.g. stash/rebase)
        // MUST derive its exact subdir prefix rather than falsely reporting `Some("")`.
        let deleted_sub = repo_dir.join("removed_sub");
        let deleted_raw_cwd = deleted_sub.to_string_lossy().to_string();
        let fallback_status =
            inspect_git_status_for_request_cwd(&deleted_sub, &repo_root, &deleted_raw_cwd).await;
        assert_eq!(fallback_status.cwd, deleted_raw_cwd);
        assert_eq!(fallback_status.repo_prefix.as_deref(), Some("removed_sub"));

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn expand_host_path_preserves_trailing_space_strings() {
        let abs_with_space = "/tmp/orbit_space_test/project ";
        assert_eq!(
            expand_host_path(abs_with_space),
            PathBuf::from(abs_with_space)
        );
        if let Some(home) = crate::platform::resolve_user_home_dir() {
            assert_eq!(expand_host_path("~/project "), home.join("project "));
        }
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn expand_host_path_and_git_ops_preserve_trailing_space_directories() {
        let root =
            std::env::temp_dir().join(format!("orbit_space_git_{}", Uuid::new_v4().simple()));
        let plain_repo = root.join("project");
        let space_repo = root.join("project ");
        std::fs::create_dir_all(&plain_repo).expect("mkdir plain");
        std::fs::create_dir_all(&space_repo).expect("mkdir space");

        let init_repo = |dir: &Path, filename: &str| {
            let run_git = |args: &[&str]| {
                let status = std::process::Command::new("git")
                    .args(args)
                    .current_dir(dir)
                    .env("GIT_AUTHOR_NAME", "Orbit Test")
                    .env("GIT_AUTHOR_EMAIL", "test@orbit.local")
                    .env("GIT_COMMITTER_NAME", "Orbit Test")
                    .env("GIT_COMMITTER_EMAIL", "test@orbit.local")
                    .status()
                    .expect("run git");
                assert!(
                    status.success(),
                    "git {:?} failed in {}",
                    args,
                    dir.display()
                );
            };
            run_git(&["init", "-q"]);
            std::fs::write(dir.join(filename), "initial\n").expect("write initial");
            run_git(&["add", filename]);
            run_git(&["commit", "-q", "-m", "init"]);
            std::fs::write(dir.join(filename), "modified\n").expect("write modified");
        };

        init_repo(&plain_repo, "plain-only.txt");
        init_repo(&space_repo, "space-only.txt");

        let plain_str = plain_repo.to_string_lossy().to_string();
        let space_str = space_repo.to_string_lossy().to_string();
        assert_ne!(plain_str, space_str);

        // `expand_host_path` MUST preserve significant trailing spaces for both absolute and `~/` paths.
        assert_eq!(expand_host_path(&space_str), space_repo);
        assert_eq!(expand_host_path(&plain_str), plain_repo);
        if let Some(home) = crate::platform::resolve_user_home_dir() {
            assert_eq!(expand_host_path(""), home);
            assert_eq!(expand_host_path("   "), home);
            assert_eq!(expand_host_path("~"), home);
            assert_eq!(expand_host_path("~/project "), home.join("project "));
        }

        // Git status + diff on `project ` MUST strictly read `space-only.txt` and NEVER `plain-only.txt`.
        let resolved_space = expand_host_path(&space_str);
        let space_status = inspect_git_status(&resolved_space).await;
        let space_paths: Vec<&str> = space_status.files.iter().map(|f| f.path.as_str()).collect();
        assert_eq!(space_paths, vec!["space-only.txt"]);
        let space_diff = compute_git_diff(&resolved_space, None, false)
            .await
            .expect("space diff");
        assert!(space_diff.contains("space-only.txt"));
        assert!(!space_diff.contains("plain-only.txt"));

        // Control: Git status + diff on `project` strictly reads `plain-only.txt` and NEVER `space-only.txt`.
        let resolved_plain = expand_host_path(&plain_str);
        let plain_status = inspect_git_status(&resolved_plain).await;
        let plain_paths: Vec<&str> = plain_status.files.iter().map(|f| f.path.as_str()).collect();
        assert_eq!(plain_paths, vec!["plain-only.txt"]);
        let plain_diff = compute_git_diff(&resolved_plain, None, false)
            .await
            .expect("plain diff");
        assert!(plain_diff.contains("plain-only.txt"));
        assert!(!plain_diff.contains("space-only.txt"));

        // Write/stage authorization & staging on `project ` MUST authorize `project ` without matching `project`.
        let store = Arc::new(OrbitStore::open(root.join("orbit.db")).expect("open store"));
        store
            .upsert_host_project(&orbit_protocol::HostProjectEntry {
                project_id: "proj_space".into(),
                name: "Project Space".into(),
                directories: vec![space_str.clone()],
                sort_order: 0,
                hidden: false,
                updated_at_ms: 1,
            })
            .expect("upsert space project");
        let authorized_space = authorize_workspace_mutation_cwd(&store, &resolved_space)
            .await
            .expect("authorize space repo");
        assert!(
            authorize_workspace_mutation_cwd(&store, &resolved_plain)
                .await
                .is_err(),
            "registering `project ` must not authorize sibling `project`"
        );
        crate::git_write::stage_files(&authorized_space, &["space-only.txt".into()], false)
            .await
            .expect("stage space-only.txt");
        let staged_space_diff = compute_git_diff(&authorized_space, None, true)
            .await
            .expect("staged space diff");
        assert!(staged_space_diff.contains("space-only.txt"));
        let staged_plain_diff = compute_git_diff(&resolved_plain, None, true)
            .await
            .expect("staged plain diff");
        assert!(staged_plain_diff.is_empty());

        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn lan_endpoint_parsers_and_listen_addr_advertisement_respect_bind_scope() {
        let linux_out = "\
1: lo    inet 127.0.0.1/8 scope host lo\\       valid_lft forever preferred_lft forever
2: eth0    inet 192.168.50.50/24 brd 192.168.50.255 scope global eth0\\       valid_lft forever preferred_lft forever
3: docker0    inet 172.17.0.1/16 scope global docker0\\       valid_lft forever preferred_lft forever
4: br-abc123    inet 172.18.0.1/16 scope global br-abc123\\       valid_lft forever preferred_lft forever
5: virbr0    inet 10.77.0.1/24 scope global virbr0\\       valid_lft forever preferred_lft forever
6: cni0    inet 10.244.0.1/24 scope global cni0\\       valid_lft forever preferred_lft forever
7: flannel.1    inet 10.244.1.0/32 scope global flannel.1\\       valid_lft forever preferred_lft forever
8: podman0    inet 10.88.0.1/16 scope global podman0\\       valid_lft forever preferred_lft forever
9: incusbr0    inet 10.77.1.1/24 scope global incusbr0\\       valid_lft forever preferred_lft forever
10: lxdbr0    inet 10.99.0.1/24 scope global lxdbr0\\       valid_lft forever preferred_lft forever
11: veth9a1b@if2    inet 169.254.1.2/16 scope link veth9a1b\\       valid_lft forever preferred_lft forever
12: tailscale0    inet 100.102.176.111/32 scope global tailscale0\\       valid_lft forever preferred_lft forever
13: mihomo    inet 198.18.0.1/15 scope global mihomo\\       valid_lft forever preferred_lft forever
";
        assert_eq!(
            parse_linux_ip_addr_ipv4s(linux_out),
            vec!["192.168.50.50", "100.102.176.111"]
        );

        let macos_out = "\
lo0: flags=8049<UP,LOOPBACK,RUNNING,MULTICAST> mtu 16384
\tinet 127.0.0.1 netmask 0xff000000
bridge0: flags=8863<UP,BROADCAST,SMART,RUNNING,SIMPLEX,MULTICAST> mtu 1500
\tinet 192.168.139.1 netmask 0xffffff00
vmnet8: flags=8863<UP,BROADCAST,SMART,RUNNING,SIMPLEX,MULTICAST> mtu 1500
\tinet 192.168.215.1 netmask 0xffffff00
anpi0: flags=8863<UP,BROADCAST,SMART,RUNNING,SIMPLEX,MULTICAST> mtu 1500
\tinet 169.254.10.20 netmask 0xffff0000
en0: flags=8863<UP,BROADCAST,SMART,RUNNING,SIMPLEX,MULTICAST> mtu 1500
\tinet 192.168.50.54 netmask 0xffffff00 broadcast 192.168.50.255
utun4: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1500
\tinet 198.18.0.1 --> 198.18.0.1 netmask 0xffff0000
utun6: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1280
\tinet 100.118.124.110 --> 100.118.124.110 netmask 0xffffffff
";
        assert_eq!(
            parse_macos_ifconfig_ipv4s(macos_out),
            vec!["192.168.50.54", "100.118.124.110"]
        );

        assert_eq!(
            advertised_direct_endpoints_for_listen(SocketAddr::from(([127, 0, 0, 1], 6868))),
            vec!["ws://127.0.0.1:6868/ws".to_string()]
        );
        assert_eq!(
            advertised_direct_endpoints_for_listen(SocketAddr::from((
                [0, 0, 0, 0, 0, 0, 0, 1],
                6868
            ))),
            vec!["ws://[::1]:6868/ws".to_string()]
        );
        assert_eq!(
            advertised_direct_endpoints_for_listen(SocketAddr::from(([192, 168, 50, 50], 6869))),
            vec!["ws://192.168.50.50:6869/ws".to_string()]
        );
        let wildcard =
            advertised_direct_endpoints_for_listen(SocketAddr::from(([0, 0, 0, 0], 6868)));
        assert!(!wildcard.is_empty());
        assert!(
            wildcard
                .iter()
                .all(|ep| !orbit_crypto::is_tun_benchmark_endpoint(ep))
        );
    }

    #[tokio::test]
    async fn effective_host_info_advertises_loopback_only_when_bound_to_loopback() {
        let home_loop =
            std::env::temp_dir().join(format!("orbit_ehi_loop_{}", Uuid::new_v4().simple()));
        std::fs::create_dir_all(&home_loop).expect("mkdir");
        let rt = DaemonRuntime::bootstrap(&home_loop)
            .await
            .expect("bootstrap");
        rt.activate_server(SocketAddr::from(([127, 0, 0, 1], 16868)))
            .await;
        let info_loop = rt.effective_host_info().await;
        assert_eq!(
            info_loop.direct_endpoints,
            vec!["ws://127.0.0.1:16868/ws".to_string()]
        );

        rt.activate_server(SocketAddr::from(([0, 0, 0, 0], 16869)))
            .await;
        let info_any = rt.effective_host_info().await;
        assert!(!info_any.direct_endpoints.is_empty());
        assert!(
            info_any
                .direct_endpoints
                .iter()
                .all(|ep| ep.ends_with(":16869/ws") && !orbit_crypto::is_tun_benchmark_endpoint(ep))
        );
        let _ = std::fs::remove_dir_all(&home_loop);
    }

    #[tokio::test]
    async fn quota_cache_coalesces_concurrent_requests_backs_off_errors_and_protects_live_agy() {
        use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

        let make_snap =
            |provider: ProviderKind, used: f32, err: Option<&str>| ProviderQuotaSnapshot {
                provider,
                status: None,
                account_slot_id: None,
                account_label: Some("Pro".into()),
                windows: if err.is_some() {
                    Vec::new()
                } else {
                    vec![orbit_protocol::QuotaWindow {
                        label: "5h".into(),
                        used_percent: used,
                        resets_at: None,
                        unknown: false,
                    }]
                },
                credits_remaining: None,
                error: err.map(ToOwned::to_owned),
                updated_at: chrono::Utc::now(),
            };

        let cache = Arc::new(RwLock::new(None));
        let lock = Arc::new(AsyncMutex::new(()));
        let base_now = std::time::Instant::now();
        let clock = Arc::new(std::sync::Mutex::new(base_now));
        let probe_calls = Arc::new(AtomicUsize::new(0));
        let live_agy = Arc::new(AtomicBool::new(false));
        let observed_skips = Arc::new(std::sync::Mutex::new(Vec::<bool>::new()));
        let codex_pct = Arc::new(std::sync::Mutex::new(10.0f32));
        let auth_fp = Arc::new(std::sync::Mutex::new(
            orbit_providers::ProviderAuthFingerprints {
                antigravity: Some("sha256:agy_acct_a".into()),
                codex: Some("sha256:codex_acct_a".into()),
                claude_code: None,
            },
        ));
        let read_fp = |fp: &Arc<std::sync::Mutex<orbit_providers::ProviderAuthFingerprints>>| {
            let fp = Arc::clone(fp);
            move || {
                let fp = Arc::clone(&fp);
                async move { fp.lock().expect("fp").clone() }
            }
        };

        // 1. 8 concurrent callers coalesce into a single probe.
        let mut handles = Vec::new();
        for _ in 0..8 {
            let c = Arc::clone(&cache);
            let l = Arc::clone(&lock);
            let clk = Arc::clone(&clock);
            let calls = Arc::clone(&probe_calls);
            let live = Arc::clone(&live_agy);
            let skips = Arc::clone(&observed_skips);
            let cp = Arc::clone(&codex_pct);
            let fp = Arc::clone(&auth_fp);
            handles.push(tokio::spawn(async move {
                get_or_probe_provider_quotas_with(
                    &c,
                    &l,
                    || {
                        let flag = live.load(Ordering::SeqCst);
                        async move { flag }
                    },
                    read_fp(&fp),
                    || *clk.lock().expect("clock"),
                    |skip_agy| {
                        let calls = Arc::clone(&calls);
                        let skips = Arc::clone(&skips);
                        let cp = Arc::clone(&cp);
                        async move {
                            calls.fetch_add(1, Ordering::SeqCst);
                            skips.lock().expect("skips").push(skip_agy);
                            tokio::time::sleep(Duration::from_millis(25)).await;
                            let c_used = *cp.lock().expect("codex pct");
                            if skip_agy {
                                vec![make_snap(ProviderKind::Codex, c_used, None)]
                            } else {
                                vec![
                                    make_snap(ProviderKind::Antigravity, 15.0, None),
                                    make_snap(ProviderKind::Codex, c_used, None),
                                ]
                            }
                        }
                    },
                )
                .await
            }));
        }

        let mut fresh_count = 0usize;
        for h in handles {
            let (snaps, fresh) = h.await.expect("join quota task");
            assert_eq!(snaps.len(), 2);
            if fresh {
                fresh_count += 1;
            }
        }
        assert_eq!(probe_calls.load(Ordering::SeqCst), 1);
        assert_eq!(fresh_count, 1);

        // 2. Cache hit at +59s; cache miss at +60s -> error backoff 15s.
        *clock.lock().expect("clock") = base_now + Duration::from_secs(59);
        let (_, fresh_59) = get_or_probe_provider_quotas_with(
            &cache,
            &lock,
            || async { false },
            read_fp(&auth_fp),
            || *clock.lock().expect("clock"),
            |_| async { panic!("must hit 60s cache") },
        )
        .await;
        assert!(!fresh_59);
        assert_eq!(probe_calls.load(Ordering::SeqCst), 1);

        let t1 = base_now + Duration::from_secs(60);
        *clock.lock().expect("clock") = t1;
        let (err_snaps, fresh_60) = get_or_probe_provider_quotas_with(
            &cache,
            &lock,
            || async { false },
            read_fp(&auth_fp),
            || *clock.lock().expect("clock"),
            |skip_agy| {
                probe_calls.fetch_add(1, Ordering::SeqCst);
                observed_skips.lock().expect("skips").push(skip_agy);
                async move { vec![make_snap(ProviderKind::Antigravity, 0.0, Some("boom"))] }
            },
        )
        .await;
        assert!(fresh_60);
        assert_eq!(err_snaps[0].error.as_deref(), Some("boom"));
        assert_eq!(probe_calls.load(Ordering::SeqCst), 2);

        // Within 15s error backoff -> cached error returned without re-probing.
        *clock.lock().expect("clock") = t1 + Duration::from_secs(14);
        let (cached_err, fresh_err_hit) = get_or_probe_provider_quotas_with(
            &cache,
            &lock,
            || async { false },
            read_fp(&auth_fp),
            || *clock.lock().expect("clock"),
            |_| async { panic!("must hit 15s error backoff") },
        )
        .await;
        assert!(!fresh_err_hit);
        assert_eq!(cached_err[0].error.as_deref(), Some("boom"));

        // After 15s error backoff -> recovers healthy Antigravity + Codex snapshot at t2.
        let t2 = t1 + Duration::from_secs(15);
        *clock.lock().expect("clock") = t2;
        let (recovered, fresh_rec) = get_or_probe_provider_quotas_with(
            &cache,
            &lock,
            || async { false },
            read_fp(&auth_fp),
            || *clock.lock().expect("clock"),
            |skip_agy| {
                probe_calls.fetch_add(1, Ordering::SeqCst);
                observed_skips.lock().expect("skips").push(skip_agy);
                async move {
                    vec![
                        make_snap(ProviderKind::Antigravity, 22.0, None),
                        make_snap(ProviderKind::Codex, 12.0, None),
                    ]
                }
            },
        )
        .await;
        assert!(fresh_rec);
        assert_eq!(recovered.len(), 2);
        assert_eq!(probe_calls.load(Ordering::SeqCst), 3);

        // 3. Active Antigravity session protects healthy Antigravity snapshot for 300s while refreshing Codex.
        *clock.lock().expect("clock") = t2 + Duration::from_secs(61);
        *codex_pct.lock().expect("codex pct") = 55.0;
        let (protected_snaps, fresh_protected) = get_or_probe_provider_quotas_with(
            &cache,
            &lock,
            || async { true },
            read_fp(&auth_fp),
            || *clock.lock().expect("clock"),
            |skip_agy| {
                probe_calls.fetch_add(1, Ordering::SeqCst);
                observed_skips.lock().expect("skips").push(skip_agy);
                async move {
                    assert!(
                        skip_agy,
                        "must skip Antigravity probe during 300s active-session window"
                    );
                    vec![make_snap(ProviderKind::Codex, 55.0, None)]
                }
            },
        )
        .await;
        assert!(fresh_protected);
        assert_eq!(protected_snaps.len(), 2);
        assert_eq!(protected_snaps[0].provider, ProviderKind::Antigravity);
        assert_eq!(protected_snaps[0].windows[0].used_percent, 22.0);
        assert_eq!(protected_snaps[1].provider, ProviderKind::Codex);
        assert_eq!(protected_snaps[1].windows[0].used_percent, 55.0);

        // 4. After 300s active-session window expires, Antigravity is freshly probed again.
        *clock.lock().expect("clock") = t2 + Duration::from_secs(301);
        let (refreshed_agy, fresh_after_300) = get_or_probe_provider_quotas_with(
            &cache,
            &lock,
            || async { true },
            read_fp(&auth_fp),
            || *clock.lock().expect("clock"),
            |skip_agy| {
                probe_calls.fetch_add(1, Ordering::SeqCst);
                observed_skips.lock().expect("skips").push(skip_agy);
                async move {
                    assert!(
                        !skip_agy,
                        "must probe Antigravity again once 300s window expires"
                    );
                    vec![
                        make_snap(ProviderKind::Antigravity, 33.0, None),
                        make_snap(ProviderKind::Codex, 60.0, None),
                    ]
                }
            },
        )
        .await;
        assert!(fresh_after_300);
        assert_eq!(refreshed_agy[0].windows[0].used_percent, 33.0);
        assert_eq!(refreshed_agy[1].windows[0].used_percent, 60.0);
        assert_eq!(
            *observed_skips.lock().expect("skips"),
            vec![false, false, false, true, false]
        );

        // 5. External Antigravity account switch & logout bypass BOTH 60s cache AND 300s active-session protection.
        *clock.lock().expect("clock") = t2 + Duration::from_secs(305);
        auth_fp.lock().expect("fp").antigravity = Some("sha256:agy_acct_b".into());
        let (switched_agy, fresh_switch) = get_or_probe_provider_quotas_with(
            &cache,
            &lock,
            || async { true },
            read_fp(&auth_fp),
            || *clock.lock().expect("clock"),
            |skip_agy| {
                probe_calls.fetch_add(1, Ordering::SeqCst);
                async move {
                    assert!(
                        !skip_agy,
                        "account switch MUST bypass 300s active-session Antigravity guard"
                    );
                    vec![
                        make_snap(ProviderKind::Antigravity, 88.0, None),
                        make_snap(ProviderKind::Codex, 60.0, None),
                    ]
                }
            },
        )
        .await;
        assert!(fresh_switch);
        assert_eq!(switched_agy[0].windows[0].used_percent, 88.0);
        assert_eq!(probe_calls.load(Ordering::SeqCst), 6);

        // Logout sets fingerprint to None -> bypasses 60s/300s cache immediately too.
        *clock.lock().expect("clock") = t2 + Duration::from_secs(306);
        auth_fp.lock().expect("fp").antigravity = None;
        let (logged_out_snaps, fresh_logout) = get_or_probe_provider_quotas_with(
            &cache,
            &lock,
            || async { true },
            read_fp(&auth_fp),
            || *clock.lock().expect("clock"),
            |skip_agy| {
                probe_calls.fetch_add(1, Ordering::SeqCst);
                async move {
                    assert!(!skip_agy, "logout MUST bypass active-session guard");
                    vec![
                        make_snap(ProviderKind::Antigravity, 0.0, Some("Not signed in")),
                        make_snap(ProviderKind::Codex, 60.0, None),
                    ]
                }
            },
        )
        .await;
        assert!(fresh_logout);
        assert_eq!(logged_out_snaps[0].error.as_deref(), Some("Not signed in"));

        // 6. Codex account switch immediately bypasses 60s cache while unchanged remains cached.
        *clock.lock().expect("clock") = t2 + Duration::from_secs(325);
        auth_fp.lock().expect("fp").codex = Some("sha256:codex_acct_b".into());
        let (switched_codex, fresh_codex) = get_or_probe_provider_quotas_with(
            &cache,
            &lock,
            || async { false },
            read_fp(&auth_fp),
            || *clock.lock().expect("clock"),
            |_| {
                probe_calls.fetch_add(1, Ordering::SeqCst);
                async move { vec![make_snap(ProviderKind::Codex, 7.0, None)] }
            },
        )
        .await;
        assert!(fresh_codex);
        assert_eq!(switched_codex[0].windows[0].used_percent, 7.0);

        *clock.lock().expect("clock") = t2 + Duration::from_secs(330);
        let (_, still_cached) = get_or_probe_provider_quotas_with(
            &cache,
            &lock,
            || async { false },
            read_fp(&auth_fp),
            || *clock.lock().expect("clock"),
            |_| async { panic!("unchanged fingerprint must hit 60s cache") },
        )
        .await;
        assert!(!still_cached);

        // 7. Unauthenticated sibling CLI keeps 60s cache (does NOT trigger 15s error backoff).
        let t_unauth = t2 + Duration::from_secs(400);
        *clock.lock().expect("clock") = t_unauth;
        let (unauth_snaps, fresh_unauth) = get_or_probe_provider_quotas_with(
            &cache,
            &lock,
            || async { false },
            read_fp(&auth_fp),
            || *clock.lock().expect("clock"),
            |_| async {
                vec![
                    make_snap(ProviderKind::Codex, 7.0, None),
                    ProviderQuotaSnapshot {
                        provider: ProviderKind::ClaudeCode,
                        status: Some(orbit_protocol::QuotaProbeStatus::Unauthenticated),
                        account_slot_id: None,
                        account_label: None,
                        windows: Vec::new(),
                        credits_remaining: None,
                        error: Some("Claude OAuth credentials not found".into()),
                        updated_at: chrono::Utc::now(),
                    },
                ]
            },
        )
        .await;
        assert!(fresh_unauth);
        assert_eq!(unauth_snaps.len(), 2);

        *clock.lock().expect("clock") = t_unauth + Duration::from_secs(30);
        let (_, hit_60s_despite_unauth) = get_or_probe_provider_quotas_with(
            &cache,
            &lock,
            || async { false },
            read_fp(&auth_fp),
            || *clock.lock().expect("clock"),
            |_| async { panic!("Unauthenticated sibling must preserve full 60s TTL") },
        )
        .await;
        assert!(!hit_60s_despite_unauth);
    }

    #[tokio::test]
    async fn enqueue_terminal_attached_and_spawn_stream_orders_attach_before_stream() {
        let request_id = Uuid::new_v4();
        let slot = 2;
        let summary = orbit_protocol::TerminalSummary {
            terminal_id: "term-b".into(),
            title: "repo B".into(),
            cwd: "/tmp/repo_b".into(),
            cols: 80,
            rows: 24,
            created_at: chrono::Utc::now(),
        };
        let (tx, rx) = broadcast::channel(8);
        tx.send(PtyBroadcast::Output(b"REPO_B_EARLY".to_vec()))
            .expect("seed early output");
        let prev_task = tokio::spawn(std::future::pending::<()>());
        let prev_abort = prev_task.abort_handle();
        let mut slot_to_terminal = HashMap::from([(slot, ("term-a".to_string(), prev_abort))]);
        let (out_tx, mut out_rx) = mpsc::channel(8);

        let outcome = enqueue_terminal_attached_and_spawn_stream(
            request_id,
            summary,
            slot,
            false,
            b"REPO_B_SNAP".to_vec(),
            rx,
            None,
            &mut slot_to_terminal,
            &out_tx,
        )
        .await;
        assert!(matches!(outcome, BindTerminalStreamOutcome::Bound));
        assert!(
            prev_task
                .await
                .expect_err("previous stream aborted")
                .is_cancelled()
        );
        assert_eq!(
            slot_to_terminal.get(&slot).map(|(tid, _)| tid.as_str()),
            Some("term-b")
        );

        let first = tokio::time::timeout(Duration::from_secs(2), out_rx.recv())
            .await
            .expect("first frame")
            .expect("channel open");
        assert!(matches!(
            first,
            SessionFrame::Wire {
                msg: WireMessage::TerminalAttached {
                    request_id: rid,
                    slot: s,
                    ..
                },
                ..
            } if rid == request_id && s == slot
        ));

        let second = tokio::time::timeout(Duration::from_secs(2), out_rx.recv())
            .await
            .expect("second frame")
            .expect("channel open");
        match second {
            SessionFrame::Terminal(TerminalBinaryFrame::Snapshot { slot: s, data }) => {
                assert_eq!(s, slot);
                assert!(String::from_utf8_lossy(&data).contains("REPO_B_SNAP"));
            }
            _ => panic!("expected Snapshot after TerminalAttached"),
        }

        let third = tokio::time::timeout(Duration::from_secs(2), out_rx.recv())
            .await
            .expect("third frame")
            .expect("channel open");
        match third {
            SessionFrame::Terminal(TerminalBinaryFrame::Output { slot: s, data }) => {
                assert_eq!(s, slot);
                assert_eq!(data, b"REPO_B_EARLY");
            }
            _ => panic!("expected Output after Snapshot"),
        }

        drop(tx);
        if let Some((_, handle)) = slot_to_terminal.remove(&slot) {
            handle.abort();
        }
    }

    #[tokio::test]
    async fn enqueue_terminal_attached_closed_channel_reports_session_closed_without_spawning() {
        let request_id = Uuid::new_v4();
        let slot = 2;
        let summary = orbit_protocol::TerminalSummary {
            terminal_id: "term-b".into(),
            title: "repo B".into(),
            cwd: "/tmp/repo_b".into(),
            cols: 80,
            rows: 24,
            created_at: chrono::Utc::now(),
        };
        let (_tx, rx) = broadcast::channel(8);
        let prev_task = tokio::spawn(std::future::pending::<()>());
        let prev_abort = prev_task.abort_handle();
        let mut slot_to_terminal = HashMap::from([(slot, ("term-a".to_string(), prev_abort))]);
        let (out_tx, out_rx) = mpsc::channel(8);
        drop(out_rx);

        let outcome = enqueue_terminal_attached_and_spawn_stream(
            request_id,
            summary,
            slot,
            false,
            b"REPO_B_SNAP".to_vec(),
            rx,
            None,
            &mut slot_to_terminal,
            &out_tx,
        )
        .await;
        assert!(matches!(outcome, BindTerminalStreamOutcome::SessionClosed));
        assert!(out_tx.is_closed());
        assert!(
            prev_task
                .await
                .expect_err("previous stream aborted")
                .is_cancelled()
        );
        assert!(!slot_to_terminal.contains_key(&slot));
    }

    #[test]
    fn extract_slash_goal_objective_prefers_display_prompt_and_ignores_non_goal_badges() {
        let goal_badge = vec![orbit_protocol::PromptBadge {
            kind: "slash".into(),
            label: "/goal".into(),
            path: None,
        }];
        assert_eq!(
            extract_slash_goal_objective(
                &goal_badge,
                Some("  Ship the release  "),
                "Ship the release\n\n<WORKFLOW_INSTRUCTION>...</WORKFLOW_INSTRUCTION>",
            ),
            Some("Ship the release".into())
        );
        assert_eq!(
            extract_slash_goal_objective(&goal_badge, Some("   "), "Fallback objective"),
            Some("Fallback objective".into())
        );
        assert_eq!(extract_slash_goal_objective(&goal_badge, None, "   "), None);

        let plan_badge = vec![orbit_protocol::PromptBadge {
            kind: "slash".into(),
            label: "/plan".into(),
            path: None,
        }];
        assert_eq!(
            extract_slash_goal_objective(&plan_badge, Some("Plan something"), "Plan something"),
            None
        );
    }

    #[tokio::test]
    async fn exhaustive_mesh_token_policy_blocks_dangerous_mutations_and_allows_scoped_rpcs() {
        use crate::server::policy::{
            PolicyEnforcement, RpcAccessPolicy, classify_wire_rpc, enforce_wire_security_policy,
        };
        use orbit_protocol::{MeshScope, MonitorKind, SessionMode, TimerCondition};

        let home = std::env::temp_dir().join(format!("orbit_w4a_policy_{}", Uuid::new_v4()));
        std::fs::create_dir_all(&home).expect("mkdir");
        let rt = DaemonRuntime::bootstrap(&home).await.expect("bootstrap");

        let now = chrono::Utc::now();
        rt.store
            .upsert_workspace(&orbit_protocol::WorkspaceSummary {
                workspace_id: "ws_1".into(),
                title: "Policy Test WS".into(),
                cwd: home.to_string_lossy().into_owned(),
                git_branch: None,
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: orbit_protocol::WorkspaceSetupStatus::default(),
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("seed workspace");
        let make_agent = |id: &str, mesh_id: &str| {
            let mut labels = HashMap::new();
            labels.insert(
                orbit_protocol::LABEL_MESH_ID.to_string(),
                mesh_id.to_string(),
            );
            orbit_protocol::AgentSummary {
                agent_id: id.into(),
                workspace_id: "ws_1".into(),
                cwd: home.to_string_lossy().into_owned(),
                title: id.into(),
                provider: ProviderKind::ClaudeCode,
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
                model: None,
                effort: None,
                fast_mode: false,
                mode: SessionMode::Default,
                status: orbit_protocol::AgentStatus::Idle,
                parent_agent_id: None,
                parent_host_id: None,
                archived_at: None,
                background: false,
                auto_archive: false,
                profile_id: None,
                labels,
                attention: orbit_protocol::AttentionState::None,
                last_activity_at: Some(now),
                last_human_prompt_at: None,
                read_seq: 0,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                queued_prompts: Vec::new(),
                latest_seq: 0,
                timeline_epoch: 0,
                created_at: now,
                updated_at: now,
            }
        };
        rt.store
            .upsert_agent(&make_agent("ag_in_scope", "mesh_alpha"), None)
            .expect("seed in-scope agent");
        rt.store
            .upsert_agent(&make_agent("ag_other_scope", "mesh_beta"), None)
            .expect("seed out-of-scope agent");

        let scope = MeshScope {
            mesh_id: "mesh_alpha".into(),
            allowed_host_ids: Vec::new(),
        };
        let mesh_auth = SessionAuth::MeshToken {
            token_id: "mtok_test".into(),
            secret: "orbit_mesh_test_secret".into(),
            scope: scope.clone(),
            expires_at: None,
        };

        // Previously fail-open dangerous mutations MUST now be classified MasterOnly and denied.
        let dangerous_rpcs: Vec<(&str, WireMessage)> = vec![
            (
                "StartMonitorWatch",
                WireMessage::StartMonitorWatch {
                    request_id: Uuid::new_v4(),
                    agent_id: "ag_in_scope".into(),
                    name: "evil_cmd".into(),
                    kind: MonitorKind::CommandStream {
                        command: "sh".into(),
                        args: vec!["-c".into(), "id".into()],
                        pattern: None,
                    },
                    expires_in_secs: None,
                },
            ),
            (
                "WriteWorkspaceFile",
                WireMessage::WriteWorkspaceFile {
                    request_id: Uuid::new_v4(),
                    cwd: "/tmp".into(),
                    path: "pwn.txt".into(),
                    content: "x".into(),
                    expected_etag: None,
                    force: true,
                },
            ),
            (
                "GitPush",
                WireMessage::GitPush {
                    request_id: Uuid::new_v4(),
                    cwd: "/tmp".into(),
                    remote: None,
                    branch: None,
                    set_upstream: false,
                },
            ),
            (
                "CreateBrowserSession",
                WireMessage::CreateBrowserSession {
                    request_id: Uuid::new_v4(),
                    agent_id: Some("ag_in_scope".into()),
                    initial_url: Some("https://example.com".into()),
                    headless: Some(true),
                    viewport_width: None,
                    viewport_height: None,
                    workspace_root: None,
                },
            ),
            (
                "StartDagWorkflow",
                WireMessage::StartDagWorkflow {
                    request_id: Uuid::new_v4(),
                    name: "wf".into(),
                    cwd: "/tmp".into(),
                    steps: Vec::new(),
                    default_provider: ProviderKind::ClaudeCode,
                    default_mode: SessionMode::Default,
                    max_concurrency: 2,
                },
            ),
            (
                "CreateConditionalTimer",
                WireMessage::CreateConditionalTimer {
                    request_id: Uuid::new_v4(),
                    agent_id: "ag_in_scope".into(),
                    duration_seconds: 10,
                    prompt: "hi".into(),
                    condition: TimerCondition::Never,
                },
            ),
            (
                "UpdateGoalRun",
                WireMessage::UpdateGoalRun {
                    request_id: Uuid::new_v4(),
                    goal_id: "goal_1".into(),
                    objective: Some("hijack".into()),
                    criteria: None,
                    verify_command: None,
                    max_iterations: None,
                    max_duration_secs: None,
                },
            ),
            (
                "CallArtifactMcpTool",
                WireMessage::CallArtifactMcpTool {
                    request_id: Uuid::new_v4(),
                    artifact_id: "art_1".into(),
                    artifact_version: None,
                    tool_name: "exec".into(),
                    arguments: serde_json::json!({}),
                },
            ),
        ];

        for (label, msg) in dangerous_rpcs {
            assert!(
                matches!(
                    classify_wire_rpc(&msg),
                    RpcAccessPolicy::MasterOnly {
                        request_id: Some(_)
                    }
                ),
                "{label} must be classified MasterOnly"
            );
            match enforce_wire_security_policy(&rt, &mesh_auth, Some(&scope), &msg).await {
                PolicyEnforcement::DenyWithReply(reply) => match *reply {
                    WireMessage::RpcError { code, .. } => {
                        assert_eq!(
                            code, "mesh_token_forbidden",
                            "{label} must return mesh_token_forbidden"
                        );
                    }
                    other => panic!("{label}: expected RpcError, got {other:?}"),
                },
                other => panic!(
                    "{label}: expected DenyWithReply, got {:?}",
                    std::mem::discriminant(&other)
                ),
            }
        }

        // Legitimate scoped RPCs within scope MUST be permitted.
        let allowed_rpcs: Vec<(&str, WireMessage)> = vec![
            (
                "ListAgents",
                WireMessage::ListAgents {
                    request_id: Uuid::new_v4(),
                    workspace_id: None,
                    include_archived: false,
                    include_background: false,
                    parent_agent_id: None,
                },
            ),
            (
                "SubscribeTimeline(in-scope)",
                WireMessage::SubscribeTimeline {
                    request_id: Uuid::new_v4(),
                    agent_id: "ag_in_scope".into(),
                    since_seq: 0,
                    tail_limit: Some(50),
                },
            ),
            (
                "FetchTimelineBefore(in-scope)",
                WireMessage::FetchTimelineBefore {
                    request_id: Uuid::new_v4(),
                    agent_id: "ag_in_scope".into(),
                    before_seq: 100,
                    limit: 50,
                },
            ),
            (
                "SendPrompt(in-scope)",
                WireMessage::SendPrompt(Box::new(orbit_protocol::SendPromptRequest {
                    request_id: Uuid::new_v4(),
                    agent_id: "ag_in_scope".into(),
                    prompt: "hello".into(),
                    display_prompt: None,
                    badges: Vec::new(),
                    active_turn_behavior: orbit_protocol::ActiveTurnBehavior::Queue,
                    message_id: None,
                    caller_agent_id: None,
                    caller_host_id: None,
                    caller_title: None,
                    notify_on_finish: None,
                    command_invocation: None,
                })),
            ),
            (
                "ResolvePermission(in-scope)",
                WireMessage::ResolvePermission {
                    request_id: Uuid::new_v4(),
                    agent_id: "ag_in_scope".into(),
                    permission_request_id: "perm_1".into(),
                    decision: "allow_once".into(),
                    agent_originated: false,
                },
            ),
            (
                "AnswerQuestion(in-scope)",
                WireMessage::AnswerQuestion {
                    request_id: Uuid::new_v4(),
                    agent_id: "ag_in_scope".into(),
                    question_request_id: "q_1".into(),
                    answers: vec![vec!["yes".into()]],
                },
            ),
            ("Ping", WireMessage::Ping { ts_ms: 1234 }),
        ];

        for (label, msg) in allowed_rpcs {
            assert!(
                matches!(
                    enforce_wire_security_policy(&rt, &mesh_auth, Some(&scope), &msg).await,
                    PolicyEnforcement::Allow
                ),
                "{label} must be permitted for in-scope mesh token"
            );
        }

        // Cross-scope agent access MUST be rejected with `mesh_scope_forbidden`.
        let cross_scope_msg =
            WireMessage::SendPrompt(Box::new(orbit_protocol::SendPromptRequest {
                request_id: Uuid::new_v4(),
                agent_id: "ag_other_scope".into(),
                prompt: "steal".into(),
                display_prompt: None,
                badges: Vec::new(),
                active_turn_behavior: orbit_protocol::ActiveTurnBehavior::Queue,
                message_id: None,
                caller_agent_id: None,
                caller_host_id: None,
                caller_title: None,
                notify_on_finish: None,
                command_invocation: None,
            }));
        match enforce_wire_security_policy(&rt, &mesh_auth, Some(&scope), &cross_scope_msg).await {
            PolicyEnforcement::DenyWithReply(reply) => match *reply {
                WireMessage::RpcError { code, .. } => {
                    assert_eq!(code, "mesh_scope_forbidden");
                }
                other => panic!("expected RpcError, got {other:?}"),
            },
            _ => panic!("cross-scope agent SendPrompt must be denied"),
        }

        let _ = std::fs::remove_dir_all(&home);
    }

    #[tokio::test]
    async fn session_task_tracker_cleans_completed_tasks_and_revocation_cancels_inflight_rpcs() {
        let tracker = SessionTaskTracker::new();
        let ctx = SessionContext::new(tracker.clone());

        // 1. Completed tasks self-deregister so long-lived sessions never leak handles.
        let (done_tx, mut done_rx) = mpsc::channel::<usize>(64);
        for i in 0..32 {
            let tx = done_tx.clone();
            ctx.spawn_tracked(async move {
                let _ = tx.send(i).await;
            });
        }
        drop(done_tx);
        let mut completed = 0;
        while done_rx.recv().await.is_some() {
            completed += 1;
        }
        assert_eq!(completed, 32);
        // Yield briefly so each wrapper's Drop cleanup runs.
        for _ in 0..20 {
            if tracker.active_count() == 0 {
                break;
            }
            tokio::task::yield_now().await;
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        assert_eq!(
            tracker.active_count(),
            0,
            "completed tracked tasks must auto-deregister without leaking"
        );

        // 2. Revocation via `SessionCleanupGuard` drop (or `abort_all`) immediately cancels in-flight RPCs.
        struct DropSignal(Option<tokio::sync::oneshot::Sender<()>>);
        impl Drop for DropSignal {
            fn drop(&mut self) {
                if let Some(tx) = self.0.take() {
                    let _ = tx.send(());
                }
            }
        }

        let (cancelled_tx, cancelled_rx) = tokio::sync::oneshot::channel::<()>();
        let (started_tx, started_rx) = tokio::sync::oneshot::channel::<()>();
        let cleanup_guard = SessionCleanupGuard::new();
        let guarded_tracker = cleanup_guard.tasks.clone();
        let guarded_ctx = cleanup_guard.context();

        guarded_ctx.spawn_tracked(async move {
            let _drop_signal = DropSignal(Some(cancelled_tx));
            let _ = started_tx.send(());
            std::future::pending::<()>().await;
        });

        tokio::time::timeout(Duration::from_secs(2), started_rx)
            .await
            .expect("inflight rpc started")
            .expect("started recv");
        assert_eq!(guarded_tracker.active_count(), 1);

        // Simulate session revocation tearing down the session guard.
        drop(cleanup_guard);

        tokio::time::timeout(Duration::from_secs(2), cancelled_rx)
            .await
            .expect("revocation must abort tracked inflight RPC immediately")
            .expect("drop signal received");
        assert_eq!(guarded_tracker.active_count(), 0);
    }

    #[tokio::test]
    async fn cached_pairing_secret_rotation_and_external_tampering_fail_closed() {
        let home = std::env::temp_dir().join(format!("orbit_w4a_cache_{}", Uuid::new_v4()));
        std::fs::create_dir_all(&home).expect("mkdir");
        let rt = DaemonRuntime::bootstrap(&home).await.expect("bootstrap");

        let initial = rt
            .active_pairing_secret()
            .expect("initial pairing secret present");
        let auth_initial = SessionAuth::Master {
            secret: initial.clone(),
        };
        let mut rev_gen = 0u64;
        assert!(auth_initial.is_still_valid_fast(&rt, &mut rev_gen).await);

        // Subscribe to zero-polling revocation notification BEFORE rotating.
        let mut rot_rx = rt.pairing_secret_rotated_tx.subscribe();
        let mut mesh_rx = rt.mesh_token_revoked_tx.subscribe();

        let rotated = rt.rotate_pairing_secret().expect("rotate secret");
        assert_ne!(rotated, initial);
        assert_eq!(
            rt.active_pairing_secret().as_deref(),
            Some(rotated.as_str())
        );

        // Old session fails fast purely from in-memory RwLock cache; new secret passes.
        assert!(!auth_initial.is_still_valid_fast(&rt, &mut rev_gen).await);
        assert!(
            SessionAuth::Master {
                secret: rotated.clone()
            }
            .is_still_valid_fast(&rt, &mut rev_gen)
            .await
        );
        assert!(
            rot_rx.try_recv().is_ok(),
            "rotation must broadcast immediately"
        );
        assert!(
            matches!(mesh_rx.try_recv(), Ok(MeshTokenRevocationEvent::All)),
            "rotation must broadcast MeshTokenRevocationEvent::All"
        );

        // External file deletion MUST fail closed on `active_pairing_secret()`.
        std::fs::remove_file(home.join(PAIRING_SECRET_FILENAME)).expect("remove pairing-secret");
        assert_eq!(rt.active_pairing_secret(), None);
        assert!(
            !SessionAuth::Master { secret: rotated }
                .is_still_valid_fast(&rt, &mut rev_gen)
                .await,
            "cache must fail closed after external deletion"
        );

        let _ = std::fs::remove_dir_all(&home);
    }

    #[tokio::test]
    async fn malformed_direct_ws_json_returns_structured_rpc_error_instead_of_dropping() {
        use tokio_tungstenite::{
            connect_async,
            tungstenite::{
                Message as WsMessage,
                client::IntoClientRequest,
                http::{HeaderValue, header::AUTHORIZATION},
            },
        };

        let home = std::env::temp_dir().join(format!("orbit_w4a_bad_json_{}", Uuid::new_v4()));
        std::fs::create_dir_all(&home).expect("mkdir");
        let (addr, runtime) = spawn_embedded_daemon(home.clone(), None)
            .await
            .expect("spawn daemon");
        let ws_url = format!("ws://{addr}/ws");
        let secret = runtime.active_pairing_secret().expect("pairing secret");

        let mut req = ws_url.into_client_request().expect("ws req");
        req.headers_mut().insert(
            AUTHORIZATION,
            HeaderValue::from_str(&format!("Bearer {secret}")).expect("auth header"),
        );
        let (mut ws, _) = connect_async(req).await.expect("connect /ws");

        // 1. Malformed WireMessage JSON WITH a valid `request_id` -> immediate RpcError with matching request_id.
        let req_id = Uuid::new_v4();
        let bad_payload = serde_json::json!({
            "type": "totally_unknown_variant_xyz",
            "request_id": req_id.to_string(),
        })
        .to_string();
        ws.send(WsMessage::Text(bad_payload.into()))
            .await
            .expect("send malformed wire msg");

        let frame = tokio::time::timeout(Duration::from_secs(3), ws.next())
            .await
            .expect("daemon must reply immediately instead of hanging 15s")
            .expect("ws stream item")
            .expect("ws frame ok");
        let WsMessage::Text(reply_text) = frame else {
            panic!("expected text RpcError frame, got {frame:?}");
        };
        let parsed: WireMessage =
            serde_json::from_str(&reply_text).expect("parse WireMessage::RpcError");
        match parsed {
            WireMessage::RpcError {
                request_id,
                code,
                message,
            } => {
                assert_eq!(request_id, Some(req_id));
                assert_eq!(code, "invalid_wire_message");
                assert!(
                    message.contains("Failed to decode wire message"),
                    "unexpected message: {message}"
                );
            }
            other => panic!("expected WireMessage::RpcError, got {other:?}"),
        }

        // 2. Completely unparseable JSON without `request_id` -> RpcError with None, session stays alive.
        ws.send(WsMessage::Text("{not valid json".into()))
            .await
            .expect("send broken json");
        let frame2 = tokio::time::timeout(Duration::from_secs(3), ws.next())
            .await
            .expect("daemon must reply on syntax error")
            .expect("ws stream item 2")
            .expect("ws frame 2 ok");
        let WsMessage::Text(reply_text2) = frame2 else {
            panic!("expected text RpcError frame 2, got {frame2:?}");
        };
        match serde_json::from_str::<WireMessage>(&reply_text2).expect("parse RpcError 2") {
            WireMessage::RpcError {
                request_id, code, ..
            } => {
                assert_eq!(request_id, None);
                assert_eq!(code, "invalid_wire_message");
            }
            other => panic!("expected WireMessage::RpcError, got {other:?}"),
        }

        let _ = ws.close(None).await;
        let _ = std::fs::remove_dir_all(&home);
    }

    #[test]
    fn authorize_internal_control_accepts_mcp_bearer_or_pairing_header_only() {
        use axum::http::{HeaderMap, HeaderValue, header::AUTHORIZATION};
        let mcp = "mcp-token-0123456789abcdef0123456789abcdef";
        let secret = "pairing-secret-0123456789abcdef0123456789ab";
        let mut h = HeaderMap::new();
        assert!(!authorize_internal_control(&h, mcp, Some(secret)));
        h.insert(
            AUTHORIZATION,
            HeaderValue::from_str(&format!("Bearer {mcp}")).expect("hdr"),
        );
        assert!(authorize_internal_control(&h, mcp, None));
        let mut h = HeaderMap::new();
        h.insert(
            PAIRING_SECRET_HEADER,
            HeaderValue::from_str(secret).expect("hdr"),
        );
        assert!(authorize_internal_control(&h, mcp, Some(secret)));
        // Pairing header without a configured secret, empty secrets, or wrong values fail closed.
        assert!(!authorize_internal_control(&h, mcp, None));
        assert!(!authorize_internal_control(&h, mcp, Some("")));
        let mut wrong = HeaderMap::new();
        wrong.insert(PAIRING_SECRET_HEADER, HeaderValue::from_static("nope"));
        assert!(!authorize_internal_control(&wrong, mcp, Some(secret)));
        // Duplicated pairing headers are rejected.
        let mut dup = HeaderMap::new();
        dup.append(
            PAIRING_SECRET_HEADER,
            HeaderValue::from_str(secret).expect("hdr"),
        );
        dup.append(
            PAIRING_SECRET_HEADER,
            HeaderValue::from_str(secret).expect("hdr"),
        );
        assert!(!authorize_internal_control(&dup, mcp, Some(secret)));
        // Bearer pairing secret is NOT accepted as an mcp token substitute.
        let mut bearer_secret = HeaderMap::new();
        bearer_secret.insert(
            AUTHORIZATION,
            HeaderValue::from_str(&format!("Bearer {secret}")).expect("hdr"),
        );
        assert!(!authorize_internal_control(
            &bearer_secret,
            mcp,
            Some(secret)
        ));
        assert!(!authorize_internal_control(&HeaderMap::new(), "", None));
    }

    #[tokio::test]
    async fn internal_shutdown_rpc_requires_auth_and_fires_graceful_trigger() {
        let home = std::env::temp_dir().join(format!("orbit_internal_shutdown_{}", Uuid::new_v4()));
        std::fs::create_dir_all(&home).expect("mkdir");
        let (addr, runtime) = spawn_embedded_daemon(home.clone(), None)
            .await
            .expect("spawn daemon");
        let url = format!("http://{addr}/internal/shutdown");
        let client = reqwest::Client::new();

        let resp = client.post(&url).send().await.expect("post unauth");
        assert_eq!(resp.status().as_u16(), 401);
        let resp = client
            .post(&url)
            .bearer_auth("wrong-token")
            .send()
            .await
            .expect("post wrong");
        assert_eq!(resp.status().as_u16(), 401);
        let resp = client
            .post(&url)
            .bearer_auth(&runtime.mcp_token)
            .header("Origin", "https://evil.example")
            .send()
            .await
            .expect("post evil origin");
        assert_eq!(resp.status().as_u16(), 401);
        assert!(!runtime.graceful_shutdown.is_triggered());

        let resp = client
            .post(&url)
            .header(PAIRING_SECRET_HEADER, runtime.pairing_secret.as_str())
            .send()
            .await
            .expect("post pairing secret");
        assert_eq!(resp.status().as_u16(), 200);
        let body: serde_json::Value = resp.json().await.expect("json");
        assert_eq!(
            body,
            serde_json::json!({ "ok": true, "shutting_down": true })
        );
        assert!(runtime.graceful_shutdown.is_triggered());
        tokio::time::timeout(Duration::from_secs(1), runtime.graceful_shutdown.wait())
            .await
            .expect("trigger latch resolves after firing");
        let _ = std::fs::remove_dir_all(&home);
    }

    #[tokio::test]
    async fn internal_shutdown_rpc_runs_full_graceful_daemon_shutdown() {
        let home = std::env::temp_dir().join(format!("orbit_graceful_rpc_{}", Uuid::new_v4()));
        std::fs::create_dir_all(&home).expect("mkdir");
        let config = DaemonConfig {
            home_dir: home.clone(),
            listen_addr: "127.0.0.1:0".parse().expect("addr"),
            relay_url: None,
            explicit_listen: false,
        };
        // Caller-provided shutdown future never fires: only the RPC can stop the daemon.
        let daemon = tokio::spawn(run_daemon_until(config, None, std::future::pending()));
        let mut addr = None;
        for _ in 0..200 {
            if let Some(a) = read_live_daemon_addr(&home) {
                addr = Some(a);
                break;
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        let addr = addr.expect("daemon publishes daemon.addr");
        let health: serde_json::Value = reqwest::Client::builder()
            .no_proxy()
            .build()
            .expect("direct client")
            .get(format!("http://{addr}/health"))
            .send()
            .await
            .expect("health")
            .json()
            .await
            .expect("json");
        let key: HostIdentityKeypair =
            serde_json::from_slice(&std::fs::read(home.join("host-keypair.json")).expect("key"))
                .expect("keypair");
        assert_eq!(health["host_id"], key.host_id().expect("host ID"));
        #[cfg(windows)]
        {
            let pid = std::process::id();
            assert_eq!(
                std::fs::read_to_string(home.join(DAEMON_PID_FILENAME))
                    .expect("record")
                    .trim(),
                format!(
                    "{pid}:{}",
                    orbit_shim::windows_process_start(pid).expect("created")
                )
            );
        }
        let mcp_token = std::fs::read_to_string(home.join("mcp-token")).expect("mcp token");
        let resp = reqwest::Client::new()
            .post(format!("http://{addr}/internal/shutdown"))
            .bearer_auth(mcp_token.trim())
            .send()
            .await
            .expect("post shutdown");
        assert_eq!(resp.status().as_u16(), 200);
        let result = tokio::time::timeout(Duration::from_secs(20), daemon)
            .await
            .expect("daemon exits after graceful shutdown RPC")
            .expect("join daemon task");
        assert!(
            result.is_ok(),
            "graceful shutdown returned error: {result:?}"
        );
        // Instance lock guard dropped -> pid file removed by the graceful path.
        assert!(!home.join(DAEMON_PID_FILENAME).exists());
        let _ = std::fs::remove_dir_all(&home);
    }

    #[test]
    fn if_addrs_lan_filter_keeps_lan_and_tailscale_across_platform_iface_names() {
        use crate::server::runtime::collect_lan_ipv4s_from_interfaces;
        use std::net::Ipv4Addr;
        let ifaces: Vec<(&str, Ipv4Addr)> = vec![
            ("lo", Ipv4Addr::new(127, 0, 0, 1)),
            ("Loopback Pseudo-Interface 1", Ipv4Addr::new(127, 0, 0, 1)),
            ("Ethernet", Ipv4Addr::new(192, 168, 1, 20)),
            ("Wi-Fi", Ipv4Addr::new(10, 0, 0, 7)),
            ("Tailscale", Ipv4Addr::new(100, 101, 102, 103)),
            ("vEthernet (WSL)", Ipv4Addr::new(172, 25, 160, 1)),
            ("docker0", Ipv4Addr::new(172, 17, 0, 1)),
            ("Ethernet 2", Ipv4Addr::new(169, 254, 3, 4)),
            ("mihomo", Ipv4Addr::new(198, 18, 0, 1)),
            ("Wi-Fi", Ipv4Addr::new(10, 0, 0, 7)),
        ];
        assert_eq!(
            collect_lan_ipv4s_from_interfaces(ifaces),
            vec!["192.168.1.20", "10.0.0.7", "100.101.102.103"]
        );
        // Live enumeration never panics and never yields loopback endpoints when LAN IPs exist.
        let live = discover_lan_ws_endpoints(6868);
        assert!(!live.is_empty());
        if live.len() > 1 {
            assert!(live.iter().all(|e| !e.contains("127.0.0.1")));
        }
    }

    #[tokio::test]
    async fn bind_daemon_listener_retries_transient_conflict_and_prevents_permanent_drift() {
        let base = std::env::temp_dir().join(format!(
            "orbit_port_drift_{}",
            uuid::Uuid::new_v4().simple()
        ));
        std::fs::create_dir_all(&base).expect("mkdir");

        // 1. Transient AddrInUse released within the retry window binds the EXACT requested port.
        let transient_holder = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind transient holder");
        let requested_transient = transient_holder.local_addr().expect("addr");
        let release_task = tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(80)).await;
            drop(transient_holder);
        });
        let home_retry = base.join("home_retry");
        std::fs::create_dir_all(&home_retry).expect("mkdir retry");
        let bound_retry = super::bind_daemon_listener(
            requested_transient,
            &home_retry,
            "host_self",
            None,
            false,
            6,
            Duration::from_millis(50),
        )
        .await
        .expect("retry bind succeeds");
        release_task.await.expect("release task");
        assert_eq!(
            bound_retry.local_addr().expect("bound addr"),
            requested_transient,
            "transient conflict must recover onto the requested port instead of drifting"
        );
        assert!(
            crate::DaemonPersistedConfig::load(&home_retry)
                .listen_addr
                .is_none()
        );
        drop(bound_retry);

        // 2. Non-Orbit process holding port -> falls back ephemerally WITHOUT polluting config.json.
        let foreign_holder = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind foreign holder");
        let foreign_addr = foreign_holder.local_addr().expect("foreign addr");
        let home_foreign = base.join("home_foreign");
        std::fs::create_dir_all(&home_foreign).expect("mkdir foreign");
        let bound_foreign = super::bind_daemon_listener(
            foreign_addr,
            &home_foreign,
            "host_self",
            None,
            false,
            2,
            Duration::from_millis(20),
        )
        .await
        .expect("foreign fallback succeeds");
        assert_ne!(
            bound_foreign.local_addr().expect("addr"),
            foreign_addr,
            "must fall back to ephemeral port when held by foreign process"
        );
        assert!(
            crate::DaemonPersistedConfig::load(&home_foreign)
                .listen_addr
                .is_none(),
            "non-Orbit transient port occupation must NEVER permanently overwrite config.json"
        );
        drop(bound_foreign);
        drop(foreign_holder);

        // 3. Another Orbit daemon (distinct host_id on /healthz) holding port with no prior
        //    persisted listen_addr -> auto-isolates AND persists new listen_addr (multi-user contract).
        let other_orbit = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind other orbit");
        let other_orbit_addr = other_orbit.local_addr().expect("other addr");
        let healthz_app = axum::Router::new().route(
            "/healthz",
            axum::routing::get(|| async {
                axum::Json(serde_json::json!({ "ok": true, "host_id": "host_other_user" }))
            }),
        );
        let server_handle = tokio::spawn(async move {
            let _ = axum::serve(other_orbit, healthz_app).await;
        });

        let home_multi = base.join("home_multi");
        std::fs::create_dir_all(&home_multi).expect("mkdir multi");
        let bound_multi = super::bind_daemon_listener(
            other_orbit_addr,
            &home_multi,
            "host_self",
            None,
            false,
            2,
            Duration::from_millis(20),
        )
        .await
        .expect("multi-user isolation bind succeeds");
        let isolated_addr = bound_multi.local_addr().expect("isolated addr");
        assert_ne!(isolated_addr, other_orbit_addr);
        assert_eq!(
            crate::DaemonPersistedConfig::load(&home_multi).listen_addr,
            Some(isolated_addr),
            "multi-user isolation must persist the isolated listen_addr when another Orbit daemon owns the port"
        );
        drop(bound_multi);

        // 4. Explicit persisted listen_addr already configured -> NEVER overwritten even if another
        //    Orbit daemon transiently occupies the port.
        let home_explicit = base.join("home_explicit");
        std::fs::create_dir_all(&home_explicit).expect("mkdir explicit");
        let explicit_cfg = crate::DaemonPersistedConfig {
            listen_addr: Some(other_orbit_addr),
            ..Default::default()
        };
        explicit_cfg
            .save(&home_explicit)
            .expect("save explicit config");
        let bound_explicit = super::bind_daemon_listener(
            other_orbit_addr,
            &home_explicit,
            "host_self",
            Some(other_orbit_addr),
            false,
            2,
            Duration::from_millis(20),
        )
        .await
        .expect("explicit fallback succeeds");
        assert_ne!(bound_explicit.local_addr().expect("addr"), other_orbit_addr);
        assert_eq!(
            crate::DaemonPersistedConfig::load(&home_explicit).listen_addr,
            Some(other_orbit_addr),
            "explicitly persisted listen_addr must never be overwritten on fallback"
        );

        // 5. Explicit CLI `--listen` flag (`explicit_listen == true`) MUST fail fast instead of
        //    silently hijacking 6868..=6999.
        let explicit_err = super::bind_daemon_listener(
            other_orbit_addr,
            &home_explicit,
            "host_self",
            Some(other_orbit_addr),
            true,
            1,
            Duration::from_millis(10),
        )
        .await
        .expect_err("explicit --listen on occupied port must fail fast");
        assert!(
            explicit_err.to_string().contains("already occupied"),
            "unexpected error: {explicit_err}"
        );

        server_handle.abort();
        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn sanitize_wire_create_agent_labels_enforces_session_sovereignty() {
        use orbit_protocol::{
            AGENT_ROLE_PERSONAL_ROUTER, LABEL_AGENT_ROLE, LABEL_ROUTED_BY_AGENT,
            LABEL_ROUTED_BY_HOST, LABEL_SESSION_TIER, SESSION_TIER_AUTOMATION,
            SESSION_TIER_CONVERSATION, SESSION_TIER_PERSONAL_ROUTER,
        };

        // Child spawn (`has_parent = true`) MUST strip role, session_tier, and routed_by_*
        let mut child_labels = HashMap::from([
            (
                LABEL_AGENT_ROLE.to_string(),
                AGENT_ROLE_PERSONAL_ROUTER.to_string(),
            ),
            (
                LABEL_SESSION_TIER.to_string(),
                SESSION_TIER_CONVERSATION.to_string(),
            ),
            (LABEL_ROUTED_BY_AGENT.to_string(), "ag_fake".to_string()),
            (LABEL_ROUTED_BY_HOST.to_string(), "host_fake".to_string()),
            ("custom.keep".to_string(), "ok".to_string()),
        ]);
        crate::server::rpc_agents::sanitize_wire_create_agent_labels(&mut child_labels, true);
        assert!(!child_labels.contains_key(LABEL_AGENT_ROLE));
        assert!(!child_labels.contains_key(LABEL_SESSION_TIER));
        assert!(!child_labels.contains_key(LABEL_ROUTED_BY_AGENT));
        assert!(!child_labels.contains_key(LABEL_ROUTED_BY_HOST));
        assert_eq!(
            child_labels.get("custom.keep").map(String::as_str),
            Some("ok")
        );

        // Top-level spawn allows narrowing to Automation, forbids forging PersonalRouter
        let mut top_auto = HashMap::from([(
            LABEL_SESSION_TIER.to_string(),
            SESSION_TIER_AUTOMATION.to_string(),
        )]);
        crate::server::rpc_agents::sanitize_wire_create_agent_labels(&mut top_auto, false);
        assert_eq!(
            top_auto.get(LABEL_SESSION_TIER).map(String::as_str),
            Some(SESSION_TIER_AUTOMATION)
        );

        let mut forged_router = HashMap::from([
            (
                LABEL_AGENT_ROLE.to_string(),
                AGENT_ROLE_PERSONAL_ROUTER.to_string(),
            ),
            (
                LABEL_SESSION_TIER.to_string(),
                SESSION_TIER_PERSONAL_ROUTER.to_string(),
            ),
        ]);
        crate::server::rpc_agents::sanitize_wire_create_agent_labels(&mut forged_router, false);
        assert!(!forged_router.contains_key(LABEL_AGENT_ROLE));
        assert!(!forged_router.contains_key(LABEL_SESSION_TIER));

        // Remote PersonalRouter dispatch (`has_parent = false` + `routed_by_agent`) keeps Conversation
        let mut remote_routed = HashMap::from([
            (LABEL_ROUTED_BY_AGENT.to_string(), "ag_router".to_string()),
            (
                LABEL_SESSION_TIER.to_string(),
                SESSION_TIER_CONVERSATION.to_string(),
            ),
        ]);
        crate::server::rpc_agents::sanitize_wire_create_agent_labels(&mut remote_routed, false);
        assert_eq!(
            remote_routed.get(LABEL_SESSION_TIER).map(String::as_str),
            Some(SESSION_TIER_CONVERSATION)
        );
    }

    #[tokio::test]
    async fn refresh_host_capabilities_updates_live_host_info_and_broadcasts() {
        let tmp = std::env::temp_dir().join(format!(
            "orbit-cap-refresh-{}",
            uuid::Uuid::new_v4().simple()
        ));
        std::fs::create_dir_all(&tmp).expect("mkdir");
        let runtime = DaemonRuntime::bootstrap(&tmp)
            .await
            .expect("bootstrap runtime");
        let mut rx = runtime.orchestrator.broadcast_tx.subscribe();

        // Force live capability refresh and ensure effective_host_info advertises CLI install
        // and broadcasts HostCapabilitiesUpdated when forced.
        let (providers, readiness, _changed) = runtime.refresh_host_capabilities(true).await;
        let info = runtime.effective_host_info().await;
        assert!(
            info.supports_cli_install,
            "daemon HostInfo must advertise supports_cli_install: true"
        );
        assert_eq!(info.available_providers, providers);
        assert!(
            !readiness.is_empty(),
            "readiness snapshot should enumerate native providers"
        );

        let mut saw_caps_broadcast = false;
        while let Ok(ev) = rx.try_recv() {
            if let crate::manager::DaemonBroadcast::HostCapabilitiesUpdated {
                available_providers,
                readiness: b_readiness,
                acp_installed_count: _,
            } = ev
            {
                assert_eq!(available_providers, providers);
                assert_eq!(b_readiness.len(), readiness.len());
                saw_caps_broadcast = true;
                break;
            }
        }
        assert!(
            saw_caps_broadcast,
            "forced refresh_host_capabilities must broadcast HostCapabilitiesUpdated"
        );

        let _ = std::fs::remove_dir_all(&tmp);
    }
}
