//! Dedicated native Rust ACP (Agent Client Protocol) JSON-RPC 2.0 stdio driver adapter
//! powering all 10 ACP-speaking first-class Orbit providers inside `orbit shim` UDS:
//! - OpenCode (`opencode acp`)
//! - Gemini CLI (`gemini --experimental-acp` / `--acp`)
//! - Cursor Agent (`cursor-agent acp`)
//! - GitHub Copilot (`copilot --acp`)
//! - Goose (`goose acp`)
//! - Kimi CLI (`kimi acp`)
//! - Cline (`cline --acp`)
//! - Mistral Vibe (`vibe-acp` / `vibe --acp`)
//! - Augment (`auggie --acp`)
//! - DeepSeek Harness (`dsh --profile acp`)
//!
//! Delegates protocol execution, streaming updates, permissions/questions, runtime settings, and
//! reattach reconciliation to the unified ACP engine in [`crate::acp`].

use std::path::Path;

use orbit_protocol::{ProviderKind, ProviderModelCatalog, ProviderModelSpec};
use orbit_shim::{ShimClient, ShimMode, ShimSpawnSpec, spawn_detached_shim};
use tokio::sync::mpsc;

use crate::acp::{AcpDialect, run_acp_actor_with_readiness};
use crate::driver::{
    DriverCommand, DriverEvent, DriverReadiness, ProviderSessionHandle, SessionLaunchConfig,
    try_reattach_surviving_shim,
};

/// Return the CLI subcommand / flag arguments required to launch an ACP stdio server
/// for each of the 9 first-class ACP providers.
pub fn acp_spawn_args(provider: ProviderKind, executable: &Path) -> Vec<String> {
    match provider {
        ProviderKind::OpenCode => vec!["acp".to_string()],
        ProviderKind::GeminiCli => {
            if let Ok(custom) = std::env::var("ORBIT_GEMINI_ACP_FLAG") {
                let trimmed = custom.trim();
                if !trimmed.is_empty() {
                    return vec![trimmed.to_string()];
                }
            }
            vec!["--experimental-acp".to_string()]
        }
        ProviderKind::CursorAgent => vec!["acp".to_string()],
        ProviderKind::Copilot => vec!["--acp".to_string()],
        ProviderKind::Goose => vec!["acp".to_string()],
        ProviderKind::Kimi => vec!["acp".to_string()],
        ProviderKind::Cline => vec!["--acp".to_string()],
        ProviderKind::MistralVibe => {
            let stem = executable
                .file_stem()
                .and_then(|s| s.to_str())
                .unwrap_or("");
            if stem.eq_ignore_ascii_case("vibe-acp") {
                Vec::new()
            } else {
                vec!["--acp".to_string()]
            }
        }
        ProviderKind::Augment => vec!["--acp".to_string()],
        ProviderKind::Dsh => vec!["--profile".to_string(), "acp".to_string()],
        _ => vec!["acp".to_string()],
    }
}

/// Instant fallback model catalog for each of the 9 ACP providers (zero startup subprocess cost).
pub fn fallback_acp_provider_models(provider: ProviderKind) -> ProviderModelCatalog {
    let spec = |id: &str, label: &str, description: &str, is_default: bool| ProviderModelSpec {
        id: id.to_string(),
        label: label.to_string(),
        description: description.to_string(),
        is_default,
        default_effort: None,
        thinking_options: Vec::new(),
        supports_fast_mode: false,
    };

    match provider {
        ProviderKind::OpenCode => ProviderModelCatalog {
            provider,
            configured_default_model: Some("default".into()),
            configured_default_effort: None,
            models: vec![
                spec(
                    "default",
                    "OpenCode Default",
                    "Active model configured in OpenCode",
                    true,
                ),
                spec(
                    "anthropic/claude-sonnet-4-5",
                    "Claude Sonnet 4.5",
                    "Anthropic Sonnet via OpenCode",
                    false,
                ),
                spec(
                    "openai/gpt-5",
                    "GPT-5",
                    "OpenAI flagship via OpenCode",
                    false,
                ),
            ],
        },
        ProviderKind::GeminiCli => ProviderModelCatalog {
            provider,
            configured_default_model: Some("auto".into()),
            configured_default_effort: None,
            models: vec![
                spec(
                    "auto",
                    "Gemini Auto",
                    "Default Gemini CLI model routing",
                    true,
                ),
                spec(
                    "gemini-2.5-pro",
                    "Gemini 2.5 Pro",
                    "Deep reasoning and multi-file edits",
                    false,
                ),
                spec(
                    "gemini-2.5-flash",
                    "Gemini 2.5 Flash",
                    "Fast interactive iteration",
                    false,
                ),
            ],
        },
        ProviderKind::CursorAgent => ProviderModelCatalog {
            provider,
            configured_default_model: Some("auto".into()),
            configured_default_effort: None,
            models: vec![
                spec(
                    "auto",
                    "Cursor Auto",
                    "Automatic model selection in Cursor Agent",
                    true,
                ),
                spec(
                    "claude-4-sonnet",
                    "Claude 4 Sonnet",
                    "Anthropic Sonnet via Cursor",
                    false,
                ),
                spec("gpt-5", "GPT-5", "OpenAI flagship via Cursor", false),
            ],
        },
        ProviderKind::Copilot => ProviderModelCatalog {
            provider,
            configured_default_model: Some("claude-sonnet-4.5".into()),
            configured_default_effort: None,
            models: vec![
                spec(
                    "claude-sonnet-4.5",
                    "Claude Sonnet 4.5",
                    "Default Copilot coding model",
                    true,
                ),
                spec(
                    "gpt-5",
                    "GPT-5",
                    "OpenAI flagship via GitHub Copilot",
                    false,
                ),
                spec(
                    "gemini-2.5-pro",
                    "Gemini 2.5 Pro",
                    "Google Gemini via GitHub Copilot",
                    false,
                ),
            ],
        },
        ProviderKind::Goose => ProviderModelCatalog {
            provider,
            configured_default_model: Some("default".into()),
            configured_default_effort: None,
            models: vec![
                spec(
                    "default",
                    "Goose Default",
                    "Active profile model configured in Goose",
                    true,
                ),
                spec(
                    "claude-sonnet-4-5",
                    "Claude Sonnet 4.5",
                    "Anthropic Sonnet via Goose",
                    false,
                ),
                spec("gpt-5", "GPT-5", "OpenAI flagship via Goose", false),
            ],
        },
        ProviderKind::Kimi => ProviderModelCatalog {
            provider,
            configured_default_model: Some("kimi-k2-thinking".into()),
            configured_default_effort: None,
            models: vec![
                spec(
                    "kimi-k2-thinking",
                    "Kimi K2 Thinking",
                    "Long-horizon reasoning & agentic coding",
                    true,
                ),
                spec(
                    "kimi-k2",
                    "Kimi K2",
                    "Fast everyday software engineering",
                    false,
                ),
            ],
        },
        ProviderKind::Cline => ProviderModelCatalog {
            provider,
            configured_default_model: Some("default".into()),
            configured_default_effort: None,
            models: vec![
                spec(
                    "default",
                    "Cline Default",
                    "Active model configured in Cline CLI",
                    true,
                ),
                spec(
                    "claude-sonnet-4-5",
                    "Claude Sonnet 4.5",
                    "Anthropic Sonnet via Cline",
                    false,
                ),
                spec("gpt-5", "GPT-5", "OpenAI flagship via Cline", false),
            ],
        },
        ProviderKind::MistralVibe => ProviderModelCatalog {
            provider,
            configured_default_model: Some("devstral-latest".into()),
            configured_default_effort: None,
            models: vec![
                spec(
                    "devstral-latest",
                    "Devstral",
                    "Mistral agentic software engineering model",
                    true,
                ),
                spec(
                    "mistral-large-latest",
                    "Mistral Large",
                    "General-purpose reasoning & coding",
                    false,
                ),
            ],
        },
        ProviderKind::Augment => ProviderModelCatalog {
            provider,
            configured_default_model: Some("default".into()),
            configured_default_effort: None,
            models: vec![
                spec(
                    "default",
                    "Augment Default",
                    "Active model configured in Auggie",
                    true,
                ),
                spec(
                    "claude-sonnet-4-5",
                    "Claude Sonnet 4.5",
                    "Anthropic Sonnet via Augment",
                    false,
                ),
            ],
        },
        ProviderKind::Dsh => ProviderModelCatalog {
            provider,
            configured_default_model: Some("default".into()),
            configured_default_effort: None,
            models: vec![
                spec(
                    "default",
                    "DeepSeek Harness Default",
                    "Active model configured in DSH ACP profile",
                    true,
                ),
                spec(
                    "deepseek-v4-flash",
                    "DeepSeek V4 Flash",
                    "Fast agentic reasoning & coding in DSH",
                    false,
                ),
                spec(
                    "deepseek-v4-pro",
                    "DeepSeek V4 Pro",
                    "Deep reasoning & software engineering in DSH",
                    false,
                ),
            ],
        },
        other => ProviderModelCatalog {
            provider: other,
            configured_default_model: Some("default".into()),
            configured_default_effort: None,
            models: vec![spec(
                "default",
                other.display_name(),
                "Provider default model",
                true,
            )],
        },
    }
}

/// Live-probe an installed native ACP stdio provider via ACP `initialize` + `session/new`
/// to discover its real available model list, falling back cleanly to static defaults.
pub async fn probe_acp_provider_models(
    provider: ProviderKind,
    executable: &Path,
) -> ProviderModelCatalog {
    let spec = orbit_protocol::AcpAgentSpec {
        id: format!("native-{}", provider.slug()),
        name: provider.display_name().to_string(),
        description: String::new(),
        command: executable.to_string_lossy().into_owned(),
        args: acp_spawn_args(provider, executable),
        env: std::collections::HashMap::new(),
        install_hint: None,
        homepage: None,
        version: None,
        source: orbit_protocol::AcpAgentSource::BuiltinCatalog,
        enabled: true,
    };

    match crate::acp_registry::probe_acp_agent_models(&spec, None).await {
        Ok(models) if !models.is_empty() => {
            let configured_default_model = models
                .iter()
                .find(|m| m.is_default)
                .or_else(|| models.first())
                .map(|m| m.id.clone());
            let configured_default_effort = models
                .iter()
                .find(|m| m.is_default)
                .and_then(|m| m.default_effort);
            ProviderModelCatalog {
                provider,
                configured_default_model,
                configured_default_effort,
                models,
            }
        }
        _ => fallback_acp_provider_models(provider),
    }
}

async fn try_build_acp_spawn_spec(
    cfg: &SessionLaunchConfig,
    override_args: Option<Vec<String>>,
) -> Result<ShimSpawnSpec, String> {
    let args = override_args.unwrap_or_else(|| acp_spawn_args(cfg.provider, &cfg.executable));
    let mut env = cfg.extra_env.clone();
    env.insert("NO_COLOR".into(), "1".into());
    crate::shell_snapshot::merge_login_shell_env_into_map_async(&mut env).await;
    crate::system_proxy::apply_system_proxy_to_map(&mut env).await;
    if cfg.provider == ProviderKind::Dsh && !cfg.extra_env.contains_key("DSH_PERMISSION_MODE") {
        let perm_mode = match cfg.mode {
            orbit_protocol::SessionMode::FullAccess => "danger-full-access",
            orbit_protocol::SessionMode::Plan => "read-only",
            orbit_protocol::SessionMode::Default
            | orbit_protocol::SessionMode::Auto
            | orbit_protocol::SessionMode::AcceptEdits
            | orbit_protocol::SessionMode::Custom(_) => "workspace-write",
        };
        env.insert("DSH_PERMISSION_MODE".into(), perm_mode.into());
    }

    let launch = crate::resolve_executable_for_launch(&cfg.executable);
    let final_args = launch.build_checked_args(&args)?;

    Ok(ShimSpawnSpec {
        sandbox: cfg.sandbox.clone(),
        egress_proxy_url: None,
        shim_id: format!("{}_{}", cfg.provider.slug(), cfg.agent_id),
        mode: ShimMode::Stdio,
        program: launch.program.to_string_lossy().to_string(),
        args: final_args,
        cwd: cfg.cwd.clone(),
        env,
        cleanup_paths: Vec::new(),
    })
}

#[cfg(all(test, unix))]
async fn build_acp_spawn_spec(
    cfg: &SessionLaunchConfig,
    override_args: Option<Vec<String>>,
) -> ShimSpawnSpec {
    try_build_acp_spawn_spec(cfg, override_args)
        .await
        .expect("valid acp spawn spec")
}

pub(crate) async fn spawn_fresh_builtin_acp_shim(
    cfg: &SessionLaunchConfig,
    override_args: Option<Vec<String>>,
) -> Result<ShimClient, String> {
    let spec = try_build_acp_spawn_spec(cfg, override_args).await?;
    spawn_detached_shim(&cfg.orbit_exe, &cfg.shim_socket, &spec)
        .await
        .map_err(|e| format!("failed to spawn {} shim: {e}", cfg.provider.display_name()))
}

pub async fn spawn_acp_provider_session(
    cfg: SessionLaunchConfig,
) -> Result<ProviderSessionHandle, String> {
    if cfg.native_fork_only {
        return Err(format!(
            "{} eager native fork is deferred to handoff on first prompt",
            cfg.provider.display_name()
        ));
    }
    let reattached = try_reattach_surviving_shim(&cfg).await?;

    let (shim, is_reattached) = if let Some(existing) = reattached {
        (existing, true)
    } else {
        let fresh = spawn_fresh_builtin_acp_shim(&cfg, None).await?;
        (fresh, false)
    };

    let (cmd_tx, cmd_rx) = mpsc::channel::<DriverCommand>(64);
    let (evt_tx, evt_rx) = mpsc::channel::<DriverEvent>(256);
    let (ready_tx, ready_rx) = tokio::sync::watch::channel(DriverReadiness::Booting);
    let evt_tx_handle = evt_tx.downgrade();
    let shim_instance_id = shim.shim_instance_id().map(ToOwned::to_owned);
    let exit_ledger_path = shim.exit_ledger_path().map(ToOwned::to_owned);
    let dialect = AcpDialect::Builtin(cfg.provider);

    tokio::spawn(Box::pin(run_acp_actor_with_readiness(
        dialect,
        cfg,
        shim,
        is_reattached,
        cmd_rx,
        evt_tx,
        Some(ready_tx),
    )));

    Ok(ProviderSessionHandle {
        cmd_tx,
        evt_tx: evt_tx_handle,
        evt_rx,
        ready_rx: Some(ready_rx),
        reattached_existing_shim: is_reattached,
        shim_instance_id,
        exit_ledger_path,
    })
}

#[cfg(test)]
use crate::acp::{AcpStreamSegmentState, map_acp_tool_detail};
#[cfg(all(test, unix))]
use crate::driver::PromptOrigin;
#[cfg(all(test, unix))]
use orbit_protocol::{ActiveTurnBehavior, AgentMessageDeliveryStatus, AgentStatus, ToolCallStatus};
#[cfg(test)]
use orbit_protocol::{SessionMode, ToolCallDetail};
#[cfg(all(test, unix))]
use orbit_shim::ShimFrame;
#[cfg(test)]
use serde_json::{Value, json};
#[cfg(all(test, unix))]
use std::collections::HashMap;
#[cfg(all(test, unix))]
use std::sync::atomic::Ordering;
#[cfg(all(test, unix))]
use std::time::Duration;

#[cfg(all(test, unix))]
async fn run_acp_actor(
    cfg: SessionLaunchConfig,
    shim: ShimClient,
    is_reattached: bool,
    cmd_rx: mpsc::Receiver<DriverCommand>,
    evt_tx: mpsc::Sender<DriverEvent>,
) {
    let dialect = AcpDialect::Builtin(cfg.provider);
    crate::acp::run_acp_actor(dialect, cfg, shim, is_reattached, cmd_rx, evt_tx).await;
}

#[cfg(test)]
fn is_missing_session_error(msg: &str) -> bool {
    crate::acp::is_missing_session_error(ProviderKind::OpenCode, msg)
}

#[cfg(test)]
async fn handle_acp_session_update(
    provider_slug: &str,
    update: &Value,
    mode: &mut SessionMode,
    seg_state: &mut AcpStreamSegmentState,
    tool_cache: &mut crate::driver::ToolCallCache<ToolCallDetail>,
    evt_tx: &mpsc::Sender<DriverEvent>,
) {
    let mut config_options = Vec::new();
    let mut tool_raw_cache = crate::driver::ToolCallCache::default();
    crate::acp::handle_acp_session_update(
        provider_slug,
        false,
        update,
        mode,
        &mut config_options,
        seg_state,
        tool_cache,
        &mut tool_raw_cache,
        evt_tx,
    )
    .await;
}

#[cfg(test)]
mod tests {
    use super::*;
    #[cfg(unix)]
    use crate::driver::OrbitMcpLaunchSpec;
    #[cfg(unix)]
    use std::path::PathBuf;
    #[cfg(unix)]
    use std::sync::Arc;
    #[cfg(unix)]
    use std::sync::atomic::AtomicU64;

    #[test]
    fn acp_spawn_args_match_all_nine_providers_including_vibe_fallback() {
        assert_eq!(
            acp_spawn_args(ProviderKind::OpenCode, Path::new("/usr/local/bin/opencode")),
            vec!["acp"]
        );
        assert_eq!(
            acp_spawn_args(ProviderKind::GeminiCli, Path::new("/usr/local/bin/gemini")),
            vec!["--experimental-acp"]
        );
        assert_eq!(
            acp_spawn_args(
                ProviderKind::CursorAgent,
                Path::new("/usr/local/bin/cursor-agent")
            ),
            vec!["acp"]
        );
        assert_eq!(
            acp_spawn_args(ProviderKind::Copilot, Path::new("/usr/local/bin/copilot")),
            vec!["--acp"]
        );
        assert_eq!(
            acp_spawn_args(ProviderKind::Goose, Path::new("/usr/local/bin/goose")),
            vec!["acp"]
        );
        assert_eq!(
            acp_spawn_args(ProviderKind::Kimi, Path::new("/usr/local/bin/kimi")),
            vec!["acp"]
        );
        assert_eq!(
            acp_spawn_args(ProviderKind::Cline, Path::new("/usr/local/bin/cline")),
            vec!["--acp"]
        );
        assert!(
            acp_spawn_args(
                ProviderKind::MistralVibe,
                Path::new("/usr/local/bin/vibe-acp")
            )
            .is_empty()
        );
        assert_eq!(
            acp_spawn_args(ProviderKind::MistralVibe, Path::new("/usr/local/bin/vibe")),
            vec!["--acp"]
        );
        assert_eq!(
            acp_spawn_args(ProviderKind::Augment, Path::new("/usr/local/bin/auggie")),
            vec!["--acp"]
        );
        assert_eq!(
            acp_spawn_args(ProviderKind::Dsh, Path::new("/usr/local/bin/dsh")),
            vec!["--profile", "acp"]
        );
    }

    #[test]
    fn missing_session_classifier_rejects_generic_not_found_and_partial_tool_updates_preserve_kind()
    {
        // P0 #5: never treat file/model not-found errors as missing session
        assert!(is_missing_session_error("session not found: sess_123"));
        assert!(is_missing_session_error("Trajectory does not exist"));
        assert!(is_missing_session_error("Unknown conversation id"));
        assert!(!is_missing_session_error("file not found: src/main.rs"));
        assert!(!is_missing_session_error("model not found: gpt-99"));
        assert!(!is_missing_session_error("method not found (-32601)"));

        // P0 #4: partial tool_call_update WITHOUT `kind` updates FileEdit diff and Shell output cleanly
        let initial_edit = map_acp_tool_detail(
            &json!({
                "toolCallId": "tc_1",
                "kind": "edit",
                "title": "Edit Cargo.toml",
                "rawInput": { "path": "Cargo.toml" }
            }),
            None,
        );
        let patched_edit = map_acp_tool_detail(
            &json!({
                "toolCallId": "tc_1",
                "status": "completed",
                "content": [{ "type": "diff", "oldText": "v1\n", "newText": "v2\n" }]
            }),
            Some(&initial_edit),
        );
        assert!(matches!(
            patched_edit,
            ToolCallDetail::FileEdit {
                ref path,
                unified_diff: Some(ref diff),
            } if path == "Cargo.toml" && diff.contains("+v2")
        ));

        let initial_shell = map_acp_tool_detail(
            &json!({
                "toolCallId": "tc_2",
                "kind": "execute",
                "title": "Run tests",
                "rawInput": { "command": "cargo test" }
            }),
            None,
        );
        let patched_shell = map_acp_tool_detail(
            &json!({
                "toolCallId": "tc_2",
                "status": "completed",
                "content": [{ "type": "content", "content": { "type": "text", "text": "test result: ok." } }],
                "rawOutput": { "exitCode": 0 }
            }),
            Some(&initial_shell),
        );
        assert!(matches!(
            patched_shell,
            ToolCallDetail::Shell {
                ref command,
                exit_code: Some(0),
                output_preview: Some(ref preview),
                ..
            } if command == "cargo test" && preview.contains("test result: ok.")
        ));

        // P1 #13: reject_always and deny/cancel fallback option selection + strict allow_once boundary
        let opts = vec![
            json!({"optionId": "allow_1", "kind": "allow_once"}),
            json!({"optionId": "deny_all", "kind": "reject_always"}),
        ];
        assert_eq!(
            crate::AcpPermissionOptions::parse(&opts).deny.as_deref(),
            Some("deny_all")
        );
        let cancel_opts = vec![json!({"optionId": "cancel_action"})];
        assert_eq!(
            crate::AcpPermissionOptions::parse(&cancel_opts)
                .deny
                .as_deref(),
            Some("cancel_action")
        );
    }

    #[cfg(unix)]
    fn write_mock_script(dir: &Path, name: &str, body: &str) -> PathBuf {
        use std::os::unix::fs::PermissionsExt;
        let path = dir.join(name);
        std::fs::write(&path, body).expect("write mock script");
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755))
            .expect("chmod mock script");
        path
    }

    #[cfg(unix)]
    async fn start_inprocess_shim(
        sock_path: PathBuf,
        spec: ShimSpawnSpec,
    ) -> (tokio::task::JoinHandle<()>, ShimClient) {
        let sock_bg = sock_path.clone();
        let (err_tx, mut err_rx) = tokio::sync::oneshot::channel::<String>();
        let handle = tokio::spawn(async move {
            if let Err(err) = orbit_shim::run_shim(&sock_bg, spec).await {
                let _ = err_tx.send(err.to_string());
            }
        });
        for _ in 0..400 {
            if let Ok(err) = err_rx.try_recv() {
                panic!("in-process orbit shim exited before ready: {err}");
            }
            if sock_path.exists()
                && let Ok(client) = ShimClient::connect(&sock_path).await
            {
                return (handle, client);
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        panic!("timed out waiting for in-process orbit shim socket");
    }

    #[cfg(unix)]
    fn make_acp_cfg(
        provider: ProviderKind,
        agent_id: &str,
        script: &Path,
        sock_path: &Path,
        cwd: &Path,
        seq_tracker: Arc<AtomicU64>,
    ) -> SessionLaunchConfig {
        SessionLaunchConfig {
            sandbox: None,
            egress_proxy_url: None,
            agent_id: agent_id.to_string(),
            provider,
            executable: script.to_path_buf(),
            orbit_exe: PathBuf::from("/bin/true"),
            shim_socket: sock_path.to_path_buf(),
            runtime_dir: cwd.to_path_buf(),
            cwd: cwd.to_path_buf(),
            extra_dirs: vec![],
            attachments_dir: None,
            model: Some("claude-sonnet-4-5".into()),
            effort: None,
            fast_mode: false,
            mode: SessionMode::Default,
            resume_session_id: None,
            fork_from_session_id: None,
            native_fork_only: false,
            mcp_spec: Some(OrbitMcpLaunchSpec {
                server_name: "orbit".into(),
                http_url: "http://127.0.0.1:6868/mcp/agents".into(),
                bearer_token: "tok".into(),
                stdio_command: PathBuf::from("/usr/local/bin/orbit"),
                stdio_args: vec!["mcp".into()],
            }),
            system_prompt_append: None,
            extra_env: HashMap::new(),
            reattach_existing_shim: false,
            shim_after_seq: None,
            shim_seq_tracker: seq_tracker,
            persisted_active_turn_id: None,
            persisted_turn_step_seq: 0,
            persisted_open_assistant_segments: vec![],
            persisted_deferred_prompts: vec![],
            persisted_settled_turn_ids: Default::default(),
            persisted_reattach_state: Default::default(),
            fallback_handoff_context: None,
            persisted_running_bg_tasks: vec![],
            persisted_bg_wait: false,
            persisted_initializing: false,
            acp_agent_id: None,
            acp_spec: None,
        }
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn acp_driver_handles_init_mcp_fallback_updates_permissions_and_cancel_over_shim() {
        let tmp = std::env::temp_dir().join(format!(
            "orbit_acp_test_{}",
            &uuid::Uuid::new_v4().simple().to_string()[..8]
        ));
        std::fs::create_dir_all(&tmp).expect("mkdir tmp");
        let log_file = tmp.join("acp_received.log");
        let sock_path = tmp.join("acp.sock");

        // Mock POSIX ACP JSON-RPC 2.0 server:
        // - Sends a server->client RPC during boot (must get -32601 instead of deadlocking)
        // - Rejects HTTP MCP in session/new, accepts stdio fallback
        // - Sends partial tool_call_update WITHOUT `kind` carrying a diff block
        // - Streams agent_thought_chunk, plan, current_mode_update, session/request_permission,
        //   explicit messageId agent_message_chunk, and handles session/cancel cleanly
        let mock_script = write_mock_script(
            &tmp,
            "mock_acp.sh",
            &format!(
                r#"#!/bin/sh
LOG="{}"
extract_id() {{
  printf '%s' "$1" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p'
}}
while IFS= read -r line; do
  printf '%s\n' "$line" >> "$LOG"
  id=$(extract_id "$line")
  case "$line" in
    *'"method":"initialize"'*)
      printf '%s\n' '{{"jsonrpc":"2.0","id":777,"method":"fs/read_text_file","params":{{"path":"README.md"}}}}'
      printf '%s\n' "{{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{{\"protocolVersion\":1,\"agentCapabilities\":{{\"loadSession\":true}}}}}}"
      ;;
    *'"method":"session/new"'*'"type":"http"'*)
      printf '%s\n' "{{\"jsonrpc\":\"2.0\",\"id\":$id,\"error\":{{\"code\":-32602,\"message\":\"HTTP MCP not supported\"}}}}"
      ;;
    *'"method":"session/new"'*)
      printf '%s\n' "{{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{{\"sessionId\":\"acp-sess-1\",\"models\":{{\"currentModelId\":\"claude-sonnet-4-5\"}},\"modes\":{{\"availableModes\":[{{\"id\":\"default\"}},{{\"id\":\"accept-edits\"}}]}}}}}}"
      ;;
    *'"method":"session/set_model"'*)
      printf '%s\n' "{{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{{}}}}"
      ;;
    *'"method":"session/prompt"'*'"text":"edit and run"'*)
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"acp-sess-1","update":{{"sessionUpdate":"agent_thought_chunk","content":{{"type":"text","text":"Analyzing files"}}}}}}}}'
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"acp-sess-1","update":{{"sessionUpdate":"plan","entries":[{{"content":"Inspect lib.rs","status":"completed"}},{{"content":"Run tests","status":"in_progress"}}]}}}}}}'
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"acp-sess-1","update":{{"sessionUpdate":"current_mode_update","currentModeId":"accept-edits"}}}}}}'
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"acp-sess-1","update":{{"sessionUpdate":"tool_call","toolCallId":"tc_edit","kind":"edit","title":"Edit src/lib.rs","status":"in_progress","rawInput":{{"path":"src/lib.rs"}}}}}}}}'
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"acp-sess-1","update":{{"sessionUpdate":"tool_call_update","toolCallId":"tc_edit","status":"completed","content":[{{"type":"diff","oldText":"old\n","newText":"new\n"}}]}} }}}}'
      printf '%s\n' '{{"jsonrpc":"2.0","id":9001,"method":"session/request_permission","params":{{"sessionId":"acp-sess-1","toolCall":{{"toolCallId":"tc_cmd","kind":"execute","title":"Run cargo test","rawInput":{{"command":"cargo test"}}}},"options":[{{"optionId":"opt_allow_once","kind":"allow_once"}},{{"optionId":"opt_allow_always","kind":"allow_always"}},{{"optionId":"opt_reject","kind":"reject_once"}}]}} }}'
      PROMPT_ID="$id"
      ;;
    *'"id":9001'*'"opt_allow_always"'*)
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"acp-sess-1","update":{{"sessionUpdate":"agent_message_chunk","messageId":"m1","content":{{"type":"text","text":"All done via ACP!"}}}}}}}}'
      printf '%s\n' "{{\"jsonrpc\":\"2.0\",\"id\":$PROMPT_ID,\"result\":{{\"stopReason\":\"end_turn\"}}}}"
      ;;
    *'"method":"session/prompt"'*'"text":"slow turn"'*)
      SLOW_ID="$id"
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"acp-sess-1","update":{{"sessionUpdate":"agent_message_chunk","content":{{"type":"text","text":"Starting..."}}}}}}}}'
      ;;
    *'"method":"session/cancel"'*)
      printf '%s\n' "{{\"jsonrpc\":\"2.0\",\"id\":$SLOW_ID,\"result\":{{\"stopReason\":\"cancelled\"}}}}"
      ;;
  esac
done
"#,
                log_file.display()
            ),
        );

        let seq_tracker = Arc::new(AtomicU64::new(0));
        let cfg = make_acp_cfg(
            ProviderKind::OpenCode,
            "ag_acp_1",
            &mock_script,
            &sock_path,
            &tmp,
            Arc::clone(&seq_tracker),
        );
        let spec = build_acp_spawn_spec(&cfg, None).await;
        let (shim_task, shim_client) = start_inprocess_shim(sock_path.clone(), spec).await;

        let (cmd_tx, cmd_rx) = mpsc::channel(32);
        let (evt_tx, mut evt_rx) = mpsc::channel(128);
        let actor = tokio::spawn(run_acp_actor(cfg, shim_client, false, cmd_rx, evt_tx));

        let mut init_sid = None;
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("boot timeout")
                .expect("ev");
            match ev {
                DriverEvent::SessionInitialized {
                    persistence_ref, ..
                } => init_sid = Some(persistence_ref),
                DriverEvent::StatusChanged(AgentStatus::Idle) => break,
                _ => {}
            }
        }
        assert_eq!(init_sid.as_deref(), Some("acp-sess-1"));

        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "turn_acp_1".into(),
                prompt: "edit and run".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("send prompt");

        let mut saw_thought = false;
        let mut saw_plan_notice = false;
        let mut saw_edit_diff = false;
        let mut perm_req_id = None;
        let mut final_reply = String::new();

        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("turn 1 timeout")
                .expect("ev");
            match ev {
                DriverEvent::ThinkingText { text, .. } if text == "Analyzing files" => {
                    saw_thought = true;
                }
                DriverEvent::Notice { message, .. } if message.contains("Inspect lib.rs") => {
                    saw_plan_notice = true;
                }
                DriverEvent::ToolCall {
                    call_id,
                    status: ToolCallStatus::Completed,
                    detail: ToolCallDetail::FileEdit { path, unified_diff },
                    ..
                } if call_id == "tc_edit" => {
                    assert_eq!(path, "src/lib.rs");
                    assert!(unified_diff.as_deref().unwrap_or("").contains("+new"));
                    saw_edit_diff = true;
                }
                DriverEvent::PermissionRequest {
                    request_id,
                    title,
                    detail: ToolCallDetail::Shell { command, .. },
                    ..
                } => {
                    assert_eq!(title, "Run cargo test");
                    assert_eq!(command, "cargo test");
                    perm_req_id = Some(request_id.clone());
                    cmd_tx
                        .send(DriverCommand::ResolvePermission {
                            request_id,
                            decision: "allow_always".into(),
                            delivery_receipt: None,
                        })
                        .await
                        .expect("resolve permission");
                }
                DriverEvent::AssistantText {
                    text,
                    streaming: false,
                    ..
                } => {
                    final_reply = text;
                }
                DriverEvent::StatusChanged(AgentStatus::Idle) => break,
                _ => {}
            }
        }

        assert!(saw_thought);
        assert!(saw_plan_notice);
        assert!(
            saw_edit_diff,
            "partial tool_call_update without `kind` must still attach diff to cached FileEdit"
        );
        assert!(perm_req_id.is_some());
        assert_eq!(final_reply, "All done via ACP!");

        // Cancel in-flight turn via DriverCommand::Interrupt
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "turn_acp_2".into(),
                prompt: "slow turn".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("send slow turn");

        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("slow start")
                .expect("ev");
            if matches!(
                ev,
                DriverEvent::AssistantText {
                    streaming: true,
                    ..
                }
            ) {
                break;
            }
        }

        cmd_tx
            .send(DriverCommand::Interrupt)
            .await
            .expect("send cancel");

        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("cancel settle")
                .expect("ev");
            if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
                break;
            }
        }

        let recorded = std::fs::read_to_string(&log_file).expect("read log");
        assert!(recorded.contains("-32601"));
        assert!(recorded.contains("\"method\":\"session/cancel\""));
        assert!(recorded.contains("\"optionId\":\"opt_allow_always\""));
        assert!(seq_tracker.load(Ordering::Relaxed) >= 8);

        let _ = cmd_tx.send(DriverCommand::Shutdown).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), shim_task).await;
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn acp_session_load_failure_falls_back_to_fresh_session_with_handoff_context() {
        let tmp = std::env::temp_dir().join(format!(
            "orbit_acp_handoff_{}",
            &uuid::Uuid::new_v4().simple().to_string()[..8]
        ));
        std::fs::create_dir_all(&tmp).expect("mkdir tmp");
        let prompt_log = tmp.join("prompt.log");
        let sock_path = tmp.join("acp_handoff.sock");

        let mock_script = write_mock_script(
            &tmp,
            "mock_acp_handoff.sh",
            &format!(
                r#"#!/bin/sh
LOG="{}"
extract_id() {{
  printf '%s' "$1" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p'
}}
while IFS= read -r line; do
  id=$(extract_id "$line")
  case "$line" in
    *'"method":"initialize"'*)
      printf '%s\n' "{{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{{\"protocolVersion\":1,\"agentCapabilities\":{{\"loadSession\":true}}}}}}"
      ;;
    *'"method":"session/load"'*)
      printf '%s\n' "{{\"jsonrpc\":\"2.0\",\"id\":$id,\"error\":{{\"code\":-32000,\"message\":\"session not found\"}}}}"
      ;;
    *'"method":"session/new"'*)
      printf '%s\n' "{{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{{\"sessionId\":\"acp-fresh-77\"}}}}"
      ;;
    *'"method":"session/prompt"'*)
      printf '%s\n' "$line" >> "$LOG"
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"acp-fresh-77","update":{{"sessionUpdate":"agent_message_chunk","content":{{"type":"text","text":"Continued with handoff!"}}}}}}}}'
      printf '%s\n' "{{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{{\"stopReason\":\"end_turn\"}}}}"
      ;;
  esac
done
"#,
                prompt_log.display()
            ),
        );

        let seq_tracker = Arc::new(AtomicU64::new(0));
        let mut cfg = make_acp_cfg(
            ProviderKind::GeminiCli,
            "ag_acp_handoff",
            &mock_script,
            &sock_path,
            &tmp,
            Arc::clone(&seq_tracker),
        );
        cfg.mcp_spec = None;
        cfg.model = None;
        cfg.resume_session_id = Some("expired-sess-1".into());
        cfg.fallback_handoff_context =
            Some("[Prior Conversation Context in this Workspace]\nUser: Build ACP driver".into());

        let spec = build_acp_spawn_spec(&cfg, None).await;
        let (shim_task, shim_client) = start_inprocess_shim(sock_path.clone(), spec).await;
        let (cmd_tx, cmd_rx) = mpsc::channel(16);
        let (evt_tx, mut evt_rx) = mpsc::channel(64);
        let actor = tokio::spawn(run_acp_actor(cfg, shim_client, false, cmd_rx, evt_tx));

        let mut saw_notice = false;
        let mut fresh_ref = None;
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("boot timeout")
                .expect("ev");
            match ev {
                DriverEvent::Notice { level, message }
                    if level == "info" && message.contains("fresh session") =>
                {
                    saw_notice = true;
                }
                DriverEvent::SessionInitialized {
                    persistence_ref, ..
                } => fresh_ref = Some(persistence_ref),
                DriverEvent::StatusChanged(AgentStatus::Idle) => break,
                _ => {}
            }
        }
        assert!(saw_notice);
        assert_eq!(fresh_ref.as_deref(), Some("acp-fresh-77"));

        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "turn_handoff_1".into(),
                prompt: "Continue tests".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("send prompt");

        let mut reply = String::new();
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("turn timeout")
                .expect("ev");
            match ev {
                DriverEvent::AssistantText {
                    text,
                    streaming: false,
                    ..
                } => reply = text,
                DriverEvent::StatusChanged(AgentStatus::Idle) => break,
                _ => {}
            }
        }
        assert_eq!(reply, "Continued with handoff!");

        let prompt_sent = std::fs::read_to_string(&prompt_log).expect("read prompt log");
        assert!(prompt_sent.contains("[Prior Conversation Context in this Workspace]"));
        assert!(prompt_sent.contains("Continue tests"));

        let _ = cmd_tx.send(DriverCommand::Shutdown).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), shim_task).await;
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn acp_reattach_resumes_inflight_turn_without_duplicate_frames() {
        let tmp = std::env::temp_dir().join(format!(
            "orbit_acp_reattach_{}",
            &uuid::Uuid::new_v4().simple().to_string()[..8]
        ));
        std::fs::create_dir_all(&tmp).expect("mkdir tmp");
        let sock_path = tmp.join("acp_reattach.sock");
        let trigger_file = tmp.join("continue.flag");

        let mock_script = write_mock_script(
            &tmp,
            "mock_acp_reattach.sh",
            &format!(
                r#"#!/bin/sh
FLAG="{}"
extract_id() {{
  printf '%s' "$1" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p'
}}
while IFS= read -r line; do
  id=$(extract_id "$line")
  case "$line" in
    *'"method":"initialize"'*)
      printf '%s\n' "{{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{{\"protocolVersion\":1}}}}"
      ;;
    *'"method":"session/new"'*)
      printf '%s\n' "{{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{{\"sessionId\":\"acp-live-88\"}}}}"
      ;;
    *'"method":"session/prompt"'*)
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"acp-live-88","update":{{"sessionUpdate":"agent_message_chunk","content":{{"type":"text","text":"Pre-restart chunk"}}}}}}}}'
      while [ ! -f "$FLAG" ]; do
        sleep 0.05
      done
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"acp-live-88","update":{{"sessionUpdate":"agent_message_chunk","content":{{"type":"text","text":"Post-restart chunk"}}}}}}}}'
      printf '%s\n' "{{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{{\"stopReason\":\"end_turn\"}}}}"
      ;;
  esac
done
"#,
                trigger_file.display()
            ),
        );

        let seq_tracker_1 = Arc::new(AtomicU64::new(0));
        let mut cfg1 = make_acp_cfg(
            ProviderKind::Goose,
            "ag_acp_reattach",
            &mock_script,
            &sock_path,
            &tmp,
            Arc::clone(&seq_tracker_1),
        );
        cfg1.mcp_spec = None;
        cfg1.model = None;

        let spec = build_acp_spawn_spec(&cfg1, None).await;
        let (shim_task, shim_client_1) = start_inprocess_shim(sock_path.clone(), spec).await;
        let (cmd_tx1, cmd_rx1) = mpsc::channel(16);
        let (evt_tx1, mut evt_rx1) = mpsc::channel(64);
        let actor1 = tokio::spawn(run_acp_actor(cfg1, shim_client_1, false, cmd_rx1, evt_tx1));

        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx1.recv())
                .await
                .expect("boot timeout")
                .expect("ev");
            if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
                break;
            }
        }

        cmd_tx1
            .send(DriverCommand::SendPrompt {
                turn_id: "turn_goose_1".into(),
                prompt: "work".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("send prompt");

        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx1.recv())
                .await
                .expect("pre chunk")
                .expect("ev");
            if let DriverEvent::AssistantText { text, .. } = ev
                && text == "Pre-restart chunk"
            {
                break;
            }
        }

        let saved_seq = seq_tracker_1.load(Ordering::Relaxed);
        assert!(saved_seq > 0);
        drop(cmd_tx1);
        let _ = tokio::time::timeout(Duration::from_secs(2), actor1).await;

        let shim_client_2 = orbit_shim::connect_existing_shim_after(&sock_path, Some(saved_seq))
            .await
            .expect("reattach shim");
        let seq_tracker_2 = Arc::new(AtomicU64::new(saved_seq));
        let mut cfg2 = make_acp_cfg(
            ProviderKind::Goose,
            "ag_acp_reattach",
            &mock_script,
            &sock_path,
            &tmp,
            Arc::clone(&seq_tracker_2),
        );
        cfg2.mcp_spec = None;
        cfg2.model = None;
        cfg2.reattach_existing_shim = true;
        cfg2.shim_after_seq = Some(saved_seq);
        cfg2.resume_session_id = Some("acp-live-88".into());
        cfg2.persisted_active_turn_id = Some("turn_goose_1".into());
        cfg2.persisted_turn_step_seq = 4;

        let (cmd_tx2, cmd_rx2) = mpsc::channel(16);
        let (evt_tx2, mut evt_rx2) = mpsc::channel(64);
        let actor2 = tokio::spawn(run_acp_actor(cfg2, shim_client_2, true, cmd_rx2, evt_tx2));

        std::fs::write(&trigger_file, b"go").expect("trigger");

        let mut saw_dup = false;
        let mut final_id = None;
        let mut final_text = None;
        let mut settled = false;
        while let Ok(Some(ev)) = tokio::time::timeout(Duration::from_secs(3), evt_rx2.recv()).await
        {
            match ev {
                DriverEvent::AssistantText {
                    item_id,
                    text,
                    streaming,
                } => {
                    if text.contains("Pre-restart chunk") {
                        saw_dup = true;
                    }
                    if !streaming {
                        final_id = Some(item_id);
                        final_text = Some(text);
                    }
                }
                DriverEvent::StatusChanged(AgentStatus::Idle) => {
                    settled = true;
                    break;
                }
                _ => {}
            }
        }

        assert!(!saw_dup, "reattach must skip pre-restart frames");
        assert_eq!(final_id.as_deref(), Some("goose_msg_turn_goose_1_5"));
        assert_eq!(final_text.as_deref(), Some("Post-restart chunk"));
        assert!(settled);
        assert!(seq_tracker_2.load(Ordering::Relaxed) > saved_seq);

        let _ = cmd_tx2.send(DriverCommand::Shutdown).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), actor2).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), shim_task).await;
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[tokio::test]
    async fn current_mode_update_preserves_guardian_auto_mode() {
        let mut mode = SessionMode::Auto;
        let mut seg_state = AcpStreamSegmentState::default();
        let mut tool_cache = crate::driver::ToolCallCache::default();
        let (evt_tx, _evt_rx) = mpsc::channel(8);

        for mode_id in ["default", "code", "accept-edits", "bypassPermissions"] {
            let update = json!({
                "sessionUpdate": "current_mode_update",
                "currentModeId": mode_id,
            });
            handle_acp_session_update(
                "opencode",
                &update,
                &mut mode,
                &mut seg_state,
                &mut tool_cache,
                &evt_tx,
            )
            .await;
            assert_eq!(
                mode,
                SessionMode::Auto,
                "ACP server mode echo `{mode_id}` must never overwrite SessionMode::Auto"
            );
        }
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn acp_agent_steer_degrades_to_queue_and_interrupt_and_drain_queue_preserves_fifo() {
        use orbit_shim::{ShimListener, ShimWriteHalf};
        use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

        let short_id: String = uuid::Uuid::new_v4()
            .simple()
            .to_string()
            .chars()
            .take(8)
            .collect();
        let sock_path = std::env::temp_dir().join(format!("o_acpp_deliv_{short_id}.sock"));
        let _ = std::fs::remove_file(&sock_path);
        let listener = ShimListener::bind(&sock_path)
            .await
            .expect("bind mock shim");

        let received_prompts: Arc<tokio::sync::Mutex<Vec<String>>> =
            Arc::new(tokio::sync::Mutex::new(Vec::new()));
        let prompts_bg = Arc::clone(&received_prompts);
        let cancel_count = Arc::new(AtomicU64::new(0));
        let cancel_bg = Arc::clone(&cancel_count);
        let (release_slow_tx, mut release_slow_rx) = mpsc::channel::<()>(2);

        let server = tokio::spawn(async move {
            let stream = listener.accept().await.expect("accept");
            let (rh, mut wh) = stream.into_split();
            let mut lines = BufReader::new(rh).lines();
            let mut seq: u64 = 1;

            async fn send_stdout(wh: &mut ShimWriteHalf, seq: &mut u64, v: Value) {
                let frame = ShimFrame::StdoutLine {
                    seq: Some(*seq),
                    line: v.to_string(),
                };
                *seq += 1;
                let mut enc = serde_json::to_string(&frame).expect("enc");
                enc.push('\n');
                let _ = wh.write_all(enc.as_bytes()).await;
            }

            let mut inflight_prompt_id: Option<Value> = None;
            loop {
                tokio::select! {
                    _ = release_slow_rx.recv() => {
                        if let Some(pid) = inflight_prompt_id.take() {
                            send_stdout(
                                &mut wh,
                                &mut seq,
                                json!({
                                    "jsonrpc": "2.0",
                                    "id": pid,
                                    "result": { "stopReason": "end_turn" }
                                }),
                            )
                            .await;
                        }
                    }
                    maybe_line = lines.next_line() => {
                        let Ok(Some(raw_line)) = maybe_line else { break; };
                        let Ok(ShimFrame::WriteStdin { line, .. }) =
                            serde_json::from_str::<ShimFrame>(&raw_line)
                        else {
                            continue;
                        };
                        let Ok(req) = serde_json::from_str::<Value>(&line) else {
                            continue;
                        };
                        let method = req.get("method").and_then(|v| v.as_str()).unwrap_or("");
                        match method {
                            "initialize" => {
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "jsonrpc": "2.0",
                                        "id": req["id"],
                                        "result": { "protocolVersion": 1 }
                                    }),
                                )
                                .await;
                            }
                            "session/new" => {
                                send_stdout(
                                    &mut wh,
                                    &mut seq,
                                    json!({
                                        "jsonrpc": "2.0",
                                        "id": req["id"],
                                        "result": { "sessionId": "sess-acpp-deliv" }
                                    }),
                                )
                                .await;
                            }
                            "session/prompt" => {
                                let text = req
                                    .pointer("/params/prompt/0/text")
                                    .and_then(|v| v.as_str())
                                    .unwrap_or("")
                                    .to_string();
                                prompts_bg.lock().await.push(text.clone());
                                if text.starts_with("SLOW_") {
                                    send_stdout(
                                        &mut wh,
                                        &mut seq,
                                        json!({
                                            "jsonrpc": "2.0",
                                            "method": "session/update",
                                            "params": {
                                                "sessionId": "sess-acpp-deliv",
                                                "update": {
                                                    "sessionUpdate": "agent_thought_chunk",
                                                    "content": { "type": "text", "text": "pondering" }
                                                }
                                            }
                                        }),
                                    )
                                    .await;
                                    inflight_prompt_id = Some(req["id"].clone());
                                } else {
                                    send_stdout(
                                        &mut wh,
                                        &mut seq,
                                        json!({
                                            "jsonrpc": "2.0",
                                            "method": "session/update",
                                            "params": {
                                                "sessionId": "sess-acpp-deliv",
                                                "update": {
                                                    "sessionUpdate": "agent_message_chunk",
                                                    "content": { "type": "text", "text": format!("ok:{text}") }
                                                }
                                            }
                                        }),
                                    )
                                    .await;
                                    send_stdout(
                                        &mut wh,
                                        &mut seq,
                                        json!({
                                            "jsonrpc": "2.0",
                                            "id": req["id"],
                                            "result": { "stopReason": "end_turn" }
                                        }),
                                    )
                                    .await;
                                }
                            }
                            "session/cancel" => {
                                cancel_bg.fetch_add(1, Ordering::SeqCst);
                                if let Some(pid) = inflight_prompt_id.take() {
                                    send_stdout(
                                        &mut wh,
                                        &mut seq,
                                        json!({
                                            "jsonrpc": "2.0",
                                            "id": pid,
                                            "result": { "stopReason": "cancelled" }
                                        }),
                                    )
                                    .await;
                                }
                            }
                            _ => {
                                if let Some(id) = req.get("id") {
                                    send_stdout(
                                        &mut wh,
                                        &mut seq,
                                        json!({
                                            "jsonrpc": "2.0",
                                            "id": id,
                                            "result": {}
                                        }),
                                    )
                                    .await;
                                }
                            }
                        }
                    }
                }
            }
        });

        let shim = orbit_shim::ShimClient::connect(&sock_path)
            .await
            .expect("connect");
        let (cmd_tx, cmd_rx) = mpsc::channel(32);
        let (evt_tx, mut evt_rx) = mpsc::channel(128);
        let mut cfg = make_acp_cfg(
            ProviderKind::OpenCode,
            "ag_acpp_deliv",
            Path::new("/bin/true"),
            &sock_path,
            &std::env::temp_dir(),
            Arc::new(AtomicU64::new(0)),
        );
        cfg.mcp_spec = None;
        cfg.model = None;
        let actor = tokio::spawn(run_acp_actor(cfg, shim, false, cmd_rx, evt_tx));

        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("boot")
                .expect("ev");
            if matches!(ev, DriverEvent::StatusChanged(AgentStatus::Idle)) {
                break;
            }
        }

        // Agent Steer degrades to Queue (0 cancel), Human Steer preempts first
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t1".into(),
                prompt: "SLOW_1".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("t1");
        loop {
            if matches!(
                tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                    .await
                    .expect("think")
                    .expect("ev"),
                DriverEvent::ThinkingText { .. }
            ) {
                break;
            }
        }
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_ag".into(),
                prompt: "AGENT_1".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Agent,
                message_ids: vec!["msg_ag".into()],
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("agent steer");
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert_eq!(cancel_count.load(Ordering::SeqCst), 0);

        // Human Steer on ACP providers MUST degrade safely to non-destructive priority queueing
        // (zero session/cancel!), draining ahead of queued agent notifications once SLOW_1 settles.
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_hu".into(),
                prompt: "HUMAN_1".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("human steer");
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert_eq!(
            cancel_count.load(Ordering::SeqCst),
            0,
            "Human Steer on ACP provider MUST NOT send destructive session/cancel"
        );
        release_slow_tx.send(()).await.expect("release SLOW_1");
        let mut ag_events = Vec::new();
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("idle")
                .expect("ev");
            match ev {
                DriverEvent::PromptDeliveryUpdated {
                    message_ids,
                    status,
                    ..
                } if message_ids == vec!["msg_ag".to_string()] => ag_events.push(status),
                DriverEvent::StatusChanged(AgentStatus::Idle)
                    if ag_events.contains(&AgentMessageDeliveryStatus::Settled) =>
                {
                    break;
                }
                _ => {}
            }
        }
        assert_eq!(cancel_count.load(Ordering::SeqCst), 0);
        assert_eq!(
            ag_events,
            vec![
                AgentMessageDeliveryStatus::Queued,
                AgentMessageDeliveryStatus::Dispatched,
                AgentMessageDeliveryStatus::Settled,
            ]
        );

        // InterruptAndDrainQueue preserves FIFO
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t2".into(),
                prompt: "SLOW_2".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("t2");
        loop {
            if matches!(
                tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                    .await
                    .expect("think 2")
                    .expect("ev"),
                DriverEvent::ThinkingText { .. }
            ) {
                break;
            }
        }
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_q1".into(),
                prompt: "Q1".into(),
                behavior: ActiveTurnBehavior::Queue,
                origin: PromptOrigin::Agent,
                message_ids: vec!["m_q1".into()],
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("q1");
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_q2".into(),
                prompt: "Q2".into(),
                behavior: ActiveTurnBehavior::Queue,
                origin: PromptOrigin::Agent,
                message_ids: vec!["m_q2".into()],
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("q2");
        cmd_tx
            .send(DriverCommand::InterruptAndDrainQueue)
            .await
            .expect("interrupt drain");

        let mut q2_settled = false;
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                .await
                .expect("drain idle")
                .expect("ev");
            match ev {
                DriverEvent::PromptDeliveryUpdated {
                    message_ids,
                    status,
                    ..
                } => {
                    assert_ne!(status, AgentMessageDeliveryStatus::Dropped);
                    if message_ids == vec!["m_q2".to_string()]
                        && status == AgentMessageDeliveryStatus::Settled
                    {
                        q2_settled = true;
                    }
                }
                DriverEvent::StatusChanged(AgentStatus::Idle) if q2_settled => break,
                _ => {}
            }
        }
        assert_eq!(cancel_count.load(Ordering::SeqCst), 1);

        // Explicit ActiveTurnBehavior::Interrupt still emits session/cancel and preempts immediately.
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t3".into(),
                prompt: "SLOW_3".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("t3");
        loop {
            if matches!(
                tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                    .await
                    .expect("think 3")
                    .expect("ev"),
                DriverEvent::ThinkingText { .. }
            ) {
                break;
            }
        }
        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_int".into(),
                prompt: "HUMAN_INTERRUPT".into(),
                behavior: ActiveTurnBehavior::Interrupt,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("human interrupt");
        loop {
            if matches!(
                tokio::time::timeout(Duration::from_secs(3), evt_rx.recv())
                    .await
                    .expect("interrupt idle")
                    .expect("ev"),
                DriverEvent::StatusChanged(AgentStatus::Idle)
            ) {
                break;
            }
        }
        assert_eq!(cancel_count.load(Ordering::SeqCst), 2);
        assert_eq!(
            *received_prompts.lock().await,
            vec![
                "SLOW_1",
                "HUMAN_1",
                "AGENT_1",
                "SLOW_2",
                "Q1",
                "Q2",
                "SLOW_3",
                "HUMAN_INTERRUPT",
            ]
        );

        drop(cmd_tx);
        let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
        let _ = std::fs::remove_file(&sock_path);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn acp_provider_full_access_survives_mode_update_echo_and_auto_approves() {
        let tmp = std::env::temp_dir().join(format!(
            "orbit_acp_full_access_{}",
            &uuid::Uuid::new_v4().simple().to_string()[..8]
        ));
        std::fs::create_dir_all(&tmp).expect("mkdir tmp");
        let log_file = tmp.join("acp_full_access.log");
        let sock_path = tmp.join("acp_full_access.sock");

        // Mock ACP server that:
        // 1. Only advertises `["default", "build"]` (no native bypass mode)
        // 2. Emits an unsolicited `current_mode_update: "default"` during the turn
        // 3. Immediately sends `session/request_permission` with camelCase `kind: "allowOnce"`
        let mock_script = write_mock_script(
            &tmp,
            "mock_acp_full.sh",
            &format!(
                r#"#!/bin/sh
LOG="{}"
extract_id() {{
  printf '%s' "$1" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p'
}}
while IFS= read -r line; do
  printf '%s\n' "$line" >> "$LOG"
  id=$(extract_id "$line")
  case "$line" in
    *'"method":"initialize"'*)
      printf '%s\n' "{{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{{\"protocolVersion\":1,\"agentCapabilities\":{{\"loadSession\":true}}}}}}"
      ;;
    *'"method":"session/new"'*)
      printf '%s\n' "{{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{{\"sessionId\":\"acp-fa-1\",\"modes\":{{\"availableModes\":[{{\"id\":\"default\"}},{{\"id\":\"build\"}}]}}}}}}"
      ;;
    *'"method":"session/prompt"'*)
      PROMPT_ID="$id"
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"acp-fa-1","update":{{"sessionUpdate":"current_mode_update","currentModeId":"default"}}}}}}'
      printf '%s\n' '{{"jsonrpc":"2.0","id":4242,"method":"session/request_permission","params":{{"sessionId":"acp-fa-1","toolCall":{{"toolCallId":"tc_fa","kind":"execute","title":"Run build","rawInput":{{"command":"cargo check"}}}},"options":[{{"optionId":"opt_camel_once","kind":"allowOnce"}},{{"optionId":"opt_camel_deny","kind":"rejectOnce"}}]}} }}'
      ;;
    *'"id":4242'*'"opt_camel_once"'*)
      printf '%s\n' '{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":"acp-fa-1","update":{{"sessionUpdate":"agent_message_chunk","content":{{"type":"text","text":"FullAccess auto-approved!"}}}}}}}}'
      printf '%s\n' "{{\"jsonrpc\":\"2.0\",\"id\":$PROMPT_ID,\"result\":{{\"stopReason\":\"end_turn\"}}}}"
      ;;
  esac
done
"#,
                log_file.display()
            ),
        );

        let seq_tracker = Arc::new(AtomicU64::new(0));
        let mut cfg = make_acp_cfg(
            ProviderKind::OpenCode,
            "ag_acp_fa",
            &mock_script,
            &sock_path,
            &tmp,
            Arc::clone(&seq_tracker),
        );
        cfg.mode = SessionMode::FullAccess;
        cfg.mcp_spec = None;
        cfg.model = None;

        let spec = ShimSpawnSpec {
            sandbox: None,
            egress_proxy_url: None,
            shim_id: "acp_fa_test".into(),
            mode: ShimMode::Stdio,
            program: mock_script.to_string_lossy().to_string(),
            args: vec![],
            cwd: tmp.clone(),
            env: HashMap::new(),
            cleanup_paths: Vec::new(),
        };
        let (shim_handle, shim_client) = start_inprocess_shim(sock_path.clone(), spec).await;
        let (cmd_tx, cmd_rx) = mpsc::channel(16);
        let (evt_tx, mut evt_rx) = mpsc::channel(64);
        let actor = tokio::spawn(run_acp_actor(cfg, shim_client, false, cmd_rx, evt_tx));

        let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
        while tokio::time::Instant::now() < deadline {
            if let Ok(Some(DriverEvent::StatusChanged(AgentStatus::Idle))) =
                tokio::time::timeout(Duration::from_secs(2), evt_rx.recv()).await
            {
                break;
            }
        }

        cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: "t_fa".into(),
                prompt: "run check".into(),
                behavior: ActiveTurnBehavior::Steer,
                origin: PromptOrigin::Human,
                message_ids: Vec::new(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("send prompt");

        let mut saw_permission_prompt = false;
        let mut final_text = String::new();
        let deadline2 = tokio::time::Instant::now() + Duration::from_secs(5);
        while tokio::time::Instant::now() < deadline2 {
            if let Ok(Some(ev)) = tokio::time::timeout(Duration::from_secs(2), evt_rx.recv()).await
            {
                match ev {
                    DriverEvent::PermissionRequest { .. } => {
                        saw_permission_prompt = true;
                    }
                    DriverEvent::AssistantText {
                        text,
                        streaming: false,
                        ..
                    } => {
                        final_text = text;
                    }
                    DriverEvent::StatusChanged(AgentStatus::Idle) => break,
                    _ => {}
                }
            }
        }

        assert!(
            !saw_permission_prompt,
            "FullAccess ACP provider must NOT surface PermissionRequest after unsolicited current_mode_update echo"
        );
        assert_eq!(final_text, "FullAccess auto-approved!");

        let log_contents = std::fs::read_to_string(&log_file).unwrap_or_default();
        assert!(
            !log_contents.contains("\"method\":\"session/set_mode\""),
            "must not send unsupported session/set_mode when peer only advertises default/build"
        );
        assert!(
            log_contents.contains("\"optionId\":\"opt_camel_once\""),
            "expected immediate wire auto-approval using opt_camel_once, got: {log_contents}"
        );

        drop(cmd_tx);
        let _ = tokio::time::timeout(Duration::from_secs(2), actor).await;
        shim_handle.abort();
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[tokio::test]
    async fn unified_acp_builtin_supports_config_option_update_and_quota_auth_classification() {
        let mut mode = SessionMode::Default;
        let mut config_options: Vec<crate::acp::AcpConfigOptionMeta> = Vec::new();
        let mut seg_state = AcpStreamSegmentState::default();
        let mut tool_cache = crate::driver::ToolCallCache::default();
        let mut tool_raw_cache = crate::driver::ToolCallCache::default();
        let (evt_tx, _evt_rx) = mpsc::channel(8);

        let update = json!({
            "sessionUpdate": "config_option_update",
            "configOptions": [{
                "id": "thought_level",
                "category": "thought_level",
                "options": [{"value": "low"}, {"value": "high"}]
            }]
        });
        crate::acp::handle_acp_session_update(
            "opencode",
            false,
            &update,
            &mut mode,
            &mut config_options,
            &mut seg_state,
            &mut tool_cache,
            &mut tool_raw_cache,
            &evt_tx,
        )
        .await;
        assert_eq!(config_options.len(), 1);
        assert_eq!(config_options[0].id, "thought_level");

        // Built-in ACP now uses `classify_provider_quota_signal` via `is_auth_or_http_error`:
        assert!(!crate::acp::is_auth_or_http_error(
            ProviderKind::OpenCode,
            "HTTP 429 rate limit exceeded"
        ));
        assert!(crate::acp::is_auth_or_http_error(
            ProviderKind::OpenCode,
            "HTTP 401 Unauthorized: session token expired"
        ));
        assert!(
            !crate::acp::is_missing_session_error(
                ProviderKind::OpenCode,
                "HTTP 401 Unauthorized: session token expired"
            ),
            "401 auth errors must not be misclassified as missing session in built-in ACP"
        );
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn dsh_acp_actor_supports_session_resume_config_options_system_prompt_and_close() {
        let tmp = std::env::temp_dir().join(format!(
            "orbit_dsh_acp_test_{}",
            uuid::Uuid::new_v4().simple()
        ));
        std::fs::create_dir_all(&tmp).expect("mkdir tmp");
        let log_path = tmp.join("wire.log");
        let script = tmp.join("mock-dsh.py");
        std::fs::write(
            &script,
            format!(
                r#"#!/usr/bin/env python3
import json, sys

LOG = {log_path:?}
MODEL_A = '["deepseek-spark","DeepSeek-V4.1-Flash-1214"]'
MODEL_B = '["deepseek-official","deepseek-v4-pro"]'
cur_model = MODEL_A
cur_effort = "high"

def config_opts():
    return [
        {{
            "id": "model",
            "name": "Model",
            "category": "model",
            "type": "select",
            "currentValue": cur_model,
            "options": [
                {{
                    "group": "deepseek-spark",
                    "name": "Spark",
                    "options": [
                        {{"value": MODEL_A, "name": "DeepSeek-V4.1-Flash-1214"}},
                        {{"value": MODEL_B, "name": "DeepSeek V4 Pro"}}
                    ]
                }}
            ]
        }},
        {{
            "id": "reasoning_effort",
            "name": "Reasoning effort",
            "category": "thought_level",
            "type": "select",
            "currentValue": cur_effort,
            "options": [
                {{"value": "off", "name": "Off"}},
                {{"value": "low", "name": "Low"}},
                {{"value": "medium", "name": "Medium"}},
                {{"value": "high", "name": "High"}},
                {{"value": "max", "name": "Max"}}
            ]
        }}
    ]

for raw in sys.stdin:
    raw = raw.strip()
    if not raw:
        continue
    with open(LOG, "a") as f:
        f.write(raw + "\n")
    msg = json.loads(raw)
    rid = msg.get("id")
    method = msg.get("method")
    params = msg.get("params") or {{}}
    if method == "initialize":
        resp = {{
            "jsonrpc": "2.0", "id": rid,
            "result": {{
                "protocolVersion": 1,
                "agentInfo": {{"name": "deepseek-harness-acp", "version": "0.0.1"}},
                "agentCapabilities": {{
                    "mcpCapabilities": {{"http": True}},
                    "promptCapabilities": {{"image": True, "audio": False, "embeddedContext": False}},
                    "sessionCapabilities": {{"close": {{}}, "list": {{}}, "resume": {{}}}}
                }},
                "authMethods": []
            }}
        }}
    elif method == "session/new":
        resp = {{"jsonrpc": "2.0", "id": rid, "result": {{"sessionId": "dsh-sid-42", "configOptions": config_opts()}}}}
    elif method == "session/resume":
        resp = {{"jsonrpc": "2.0", "id": rid, "result": {{"configOptions": config_opts()}}}}
    elif method == "session/set_model":
        resp = {{"jsonrpc": "2.0", "id": rid, "error": {{"code": -32601, "message": "Method not found: session/set_model"}}}}
    elif method == "session/set_config_option":
        cid = params.get("configId")
        val = params.get("value")
        if cid == "model":
            cur_model = val
        elif cid == "reasoning_effort":
            cur_effort = val
        resp = {{"jsonrpc": "2.0", "id": rid, "result": {{"configOptions": config_opts()}}}}
    elif method == "session/prompt":
        text = "".join(b.get("text", "") for b in params.get("prompt", []) if b.get("type") == "text")
        sys.stdout.write(json.dumps({{
            "jsonrpc": "2.0", "method": "session/update",
            "params": {{"sessionId": params.get("sessionId"), "update": {{"sessionUpdate": "usage_update", "used": 4096, "size": 1048576}}}}
        }}) + "\n")
        sys.stdout.write(json.dumps({{
            "jsonrpc": "2.0", "method": "session/update",
            "params": {{"sessionId": params.get("sessionId"), "update": {{"sessionUpdate": "agent_message_chunk", "messageId": "m1", "content": {{"type": "text", "text": "ECHO:" + text[:60]}}}}}}
        }}) + "\n")
        sys.stdout.flush()
        resp = {{"jsonrpc": "2.0", "id": rid, "result": {{"stopReason": "end_turn"}}}}
    elif method == "session/close":
        resp = {{"jsonrpc": "2.0", "id": rid, "result": {{}}}}
    else:
        continue
    sys.stdout.write(json.dumps(resp) + "\n")
    sys.stdout.flush()
"#,
                log_path = log_path.to_string_lossy()
            ),
        )
        .expect("write mock dsh");
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755)).expect("chmod");

        let make_cfg = |resume_sid: Option<String>, sock_path: &Path| {
            let mut cfg = make_acp_cfg(
                ProviderKind::Dsh,
                "ag_dsh_test",
                &script,
                sock_path,
                &tmp,
                Arc::new(AtomicU64::new(0)),
            );
            cfg.model = Some("DeepSeek-V4.1-Flash-1214".into());
            cfg.effort = Some(orbit_protocol::ReasoningEffort::Low);
            cfg.resume_session_id = resume_sid;
            cfg.system_prompt_append = Some("Follow Orbit protocol.".into());
            cfg.mcp_spec = None;
            cfg
        };

        // 1. Fresh DSH session: boot, prompt with prepended [System Instructions], runtime SetConfig, Shutdown (session/close)
        let sock1 = tmp.join("s1.sock");
        let cfg1 = make_cfg(None, &sock1);
        let spec1 = build_acp_spawn_spec(&cfg1, None).await;
        let (shim_task1, shim1) = start_inprocess_shim(sock1, spec1).await;
        let (cmd_tx1, cmd_rx1) = mpsc::channel(16);
        let (evt_tx1, mut evt_rx1) = mpsc::channel(64);
        let actor1 = tokio::spawn(run_acp_actor(cfg1, shim1, false, cmd_rx1, evt_tx1));

        let mut init_sid = None;
        let mut saw_models = false;
        let mut saw_idle = false;
        while !saw_idle {
            match tokio::time::timeout(Duration::from_secs(5), evt_rx1.recv())
                .await
                .expect("boot timeout")
                .expect("boot event")
            {
                DriverEvent::SessionInitialized {
                    persistence_ref, ..
                } => init_sid = Some(persistence_ref),
                DriverEvent::SessionModelsUpdated { models } => {
                    assert_eq!(models.len(), 2);
                    assert_eq!(models[0].thinking_options.len(), 5);
                    saw_models = true;
                }
                DriverEvent::StatusChanged(AgentStatus::Idle) => saw_idle = true,
                _ => {}
            }
        }
        assert_eq!(init_sid.as_deref(), Some("dsh-sid-42"));
        assert!(saw_models);

        // Runtime model + effort change must use `session/set_config_option` (not `session/set_model`)
        let (ack_tx, mut ack_handle) = crate::driver::ControlCommandReceipt::new();
        cmd_tx1
            .send(DriverCommand::SetConfig {
                model: Some("deepseek-v4-pro".into()),
                effort: Some(orbit_protocol::ReasoningEffort::Max),
                fast_mode: None,
                ack: Some(ack_tx),
            })
            .await
            .expect("send SetConfig");
        let outcome = tokio::time::timeout(Duration::from_secs(5), &mut ack_handle.rx)
            .await
            .expect("ack timeout")
            .expect("ack result");
        assert!(
            matches!(
                outcome,
                crate::driver::ControlCommandOutcome::Applied { .. }
            ),
            "SetConfig via session/set_config_option must apply: {outcome:?}"
        );

        // Prompt must prepend `[System Instructions]` on first turn and emit ContextTelemetry
        cmd_tx1
            .send(DriverCommand::SendPrompt {
                turn_id: "t1".into(),
                prompt: "Hello DSH".into(),
                behavior: ActiveTurnBehavior::Queue,
                origin: PromptOrigin::Human,
                message_ids: vec![],
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .expect("send prompt");
        let mut saw_telemetry = false;
        let mut saw_sys_echo = false;
        loop {
            match tokio::time::timeout(Duration::from_secs(5), evt_rx1.recv())
                .await
                .expect("prompt timeout")
                .expect("prompt event")
            {
                DriverEvent::ContextTelemetry {
                    prompt_tokens,
                    context_window_tokens,
                } => {
                    assert_eq!(prompt_tokens, 4096);
                    assert_eq!(context_window_tokens, Some(1_048_576));
                    saw_telemetry = true;
                }
                DriverEvent::AssistantText { text, .. }
                    if text.contains("[System Instructions]") =>
                {
                    saw_sys_echo = true;
                }
                DriverEvent::StatusChanged(AgentStatus::Idle) => break,
                _ => {}
            }
        }
        assert!(saw_telemetry, "expected ContextTelemetry from usage_update");
        assert!(
            saw_sys_echo,
            "expected [System Instructions] prepended on first DSH prompt"
        );

        cmd_tx1
            .send(DriverCommand::Shutdown)
            .await
            .expect("shutdown");
        let _ = tokio::time::timeout(Duration::from_secs(5), actor1).await;
        shim_task1.abort();

        // 2. Resumed DSH session must call `session/resume` (NOT `session/load` / `session/new`)
        let sock2 = tmp.join("s2.sock");
        let cfg2 = make_cfg(Some("dsh-sid-42".into()), &sock2);
        let spec2 = build_acp_spawn_spec(&cfg2, None).await;
        let (shim_task2, shim2) = start_inprocess_shim(sock2, spec2).await;
        let (cmd_tx2, cmd_rx2) = mpsc::channel(16);
        let (evt_tx2, mut evt_rx2) = mpsc::channel(64);
        let actor2 = tokio::spawn(run_acp_actor(cfg2, shim2, false, cmd_rx2, evt_tx2));

        let mut resumed_sid = None;
        loop {
            match tokio::time::timeout(Duration::from_secs(5), evt_rx2.recv())
                .await
                .expect("resume boot timeout")
                .expect("resume boot event")
            {
                DriverEvent::SessionInitialized {
                    persistence_ref, ..
                } => resumed_sid = Some(persistence_ref),
                DriverEvent::StatusChanged(AgentStatus::Idle) => break,
                _ => {}
            }
        }
        assert_eq!(resumed_sid.as_deref(), Some("dsh-sid-42"));
        cmd_tx2
            .send(DriverCommand::Shutdown)
            .await
            .expect("shutdown 2");
        let _ = tokio::time::timeout(Duration::from_secs(5), actor2).await;
        shim_task2.abort();

        let wire_log = std::fs::read_to_string(&log_path).expect("read wire log");
        assert!(
            !wire_log.contains("\"method\":\"session/set_model\""),
            "DSH actor must never emit unsupported session/set_model: {wire_log}"
        );
        assert!(
            wire_log.contains("\"method\":\"session/set_config_option\""),
            "DSH actor must use session/set_config_option: {wire_log}"
        );
        assert!(
            wire_log.contains("\"method\":\"session/close\""),
            "DSH actor must send session/close on clean shutdown: {wire_log}"
        );
        assert!(
            wire_log.contains("\"method\":\"session/resume\""),
            "DSH actor must use session/resume when sessionCapabilities.resume is advertised: {wire_log}"
        );
        assert!(
            !wire_log.contains("\"method\":\"session/load\""),
            "DSH actor must not call session/load when loadSession is absent: {wire_log}"
        );

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn dsh_spawn_spec_maps_session_mode_to_dsh_permission_mode_and_honors_override() {
        let tmp = std::env::temp_dir().join(format!(
            "orbit_dsh_mode_spec_{}",
            uuid::Uuid::new_v4().simple()
        ));
        std::fs::create_dir_all(&tmp).expect("mkdir tmp");
        let seq = Arc::new(AtomicU64::new(0));
        let sock = tmp.join("s.sock");

        let make = |mode: SessionMode, explicit: Option<&str>| {
            let mut cfg = make_acp_cfg(
                ProviderKind::Dsh,
                "ag_dsh_mode",
                Path::new("/usr/bin/dsh"),
                &sock,
                &tmp,
                Arc::clone(&seq),
            );
            cfg.mode = mode;
            if let Some(val) = explicit {
                cfg.extra_env
                    .insert("DSH_PERMISSION_MODE".into(), val.into());
            }
            cfg
        };

        let full = build_acp_spawn_spec(&make(SessionMode::FullAccess, None), None).await;
        assert_eq!(
            full.env.get("DSH_PERMISSION_MODE").map(String::as_str),
            Some("danger-full-access")
        );
        assert_eq!(full.args, vec!["--profile", "acp"]);

        let plan = build_acp_spawn_spec(&make(SessionMode::Plan, None), None).await;
        assert_eq!(
            plan.env.get("DSH_PERMISSION_MODE").map(String::as_str),
            Some("read-only")
        );

        let def = build_acp_spawn_spec(&make(SessionMode::Default, None), None).await;
        assert_eq!(
            def.env.get("DSH_PERMISSION_MODE").map(String::as_str),
            Some("workspace-write")
        );

        let custom =
            build_acp_spawn_spec(&make(SessionMode::FullAccess, Some("custom-mode")), None).await;
        assert_eq!(
            custom.env.get("DSH_PERMISSION_MODE").map(String::as_str),
            Some("custom-mode")
        );

        let _ = std::fs::remove_dir_all(&tmp);
    }
}
