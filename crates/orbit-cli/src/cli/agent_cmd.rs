//! Top-level agent commands (`ls`, `run`, `send`, `logs`, `stop`, `archive`, `unarchive`,
//! `detach`, `delete`, `mode`) and live turn streaming / interactive permission prompt loop.

use std::collections::{HashMap, VecDeque};
use std::io::{IsTerminal, Write};
use std::path::{Path, PathBuf};
use std::time::Duration;

use orbit_client_core::ClientInboundEvent;
use orbit_protocol::{
    ActiveTurnBehavior, AgentStatus, GuardianAssessment, ProviderKind, TimelinePayload,
    WireMessage, WorktreeCreateMode,
};
use serde_json::json;
use uuid::Uuid;

use crate::cli::connection::{
    OrbitClient, ensure_exact_default_mode_supported, resolve_cli_caller_context,
    resolve_cli_session_mode,
};
use crate::cli::output::{
    format_permission_summary, format_status, print_out, print_timeline_payload, summarize_tool,
    write_guardian_notice, write_ndjson_line,
};
use crate::cli::{CliMode, CliProvider};
use crate::orchestration_cli::{CliBehavior, CliEffort};

#[derive(clap::Args)]
pub struct LsArgs {
    /// Include archived agents.
    #[arg(short = 'a', long)]
    pub all: bool,
    /// Filter agents to a specific workspace ID.
    #[arg(long)]
    pub workspace: Option<String>,
    /// Filter agents to direct children of this parent agent ID.
    #[arg(long)]
    pub parent: Option<String>,
    /// Include background worker agents.
    #[arg(long)]
    pub include_background: bool,
}

pub async fn cmd_ls(
    home_dir: &Path,
    server: &str,
    via_relay: bool,
    json_mode: bool,
    args: LsArgs,
) -> anyhow::Result<()> {
    let client = OrbitClient::connect(home_dir, server, via_relay).await?;
    let req_id = Uuid::new_v4();
    let resp = client
        .rpc(
            req_id,
            WireMessage::ListAgents {
                request_id: req_id,
                workspace_id: args.workspace,
                include_archived: args.all,
                include_background: args.include_background,
                parent_agent_id: args.parent,
            },
            Duration::from_secs(10),
        )
        .await?;
    if let WireMessage::AgentsSnapshot { agents, .. } = resp {
        if json_mode {
            println!("{}", serde_json::to_string_pretty(&agents)?);
        } else if agents.is_empty() {
            println!("No agents registered on {server}.");
        } else {
            for a in agents {
                println!(
                    "{:<36} | {:<12} | {:<14} | {}",
                    a.agent_id,
                    a.provider.display_name(),
                    format_status(&a.status),
                    a.title
                );
            }
        }
    }
    Ok(())
}

#[derive(clap::Args)]
pub struct RunOptions {
    /// Coding agent provider to spawn (auto-selects an installed CLI if omitted).
    #[arg(short, long, value_enum)]
    pub provider: Option<CliProvider>,
    /// ACP registry agent ID when `--provider acp` is selected (e.g. `opencode`, `gemini-cli`, or custom ID).
    #[arg(long)]
    pub acp_agent: Option<String>,
    /// Permission mode override (inherits calling parent session's mode when `$ORBIT_AGENT_ID` or `--parent` is set; defaults to `accept-edits`).
    #[arg(short, long, value_enum)]
    pub mode: Option<CliMode>,
    /// Optional provider model ID override.
    #[arg(long)]
    pub model: Option<String>,
    /// Optional reasoning effort override.
    #[arg(long, value_enum)]
    pub effort: Option<CliEffort>,
    /// Enable Fast output mode (lower latency, higher quota usage) when supported by the model.
    #[arg(long, conflicts_with = "no_fast")]
    pub fast: bool,
    /// Explicitly disable Fast output mode (overrides a fast-enabled Agent Profile).
    #[arg(long, conflicts_with = "fast")]
    pub no_fast: bool,
    /// Apply a saved Agent Profile ID (fills provider/model/effort/mode/system prompt/MCP policy).
    #[arg(long)]
    pub profile: Option<String>,
    /// Working directory for the spawned agent (defaults to current working directory).
    #[arg(long)]
    pub cwd: Option<PathBuf>,
    /// Existing workspace ID to attach this agent to.
    #[arg(long)]
    pub workspace: Option<String>,
    /// Attach this run as a hidden Subagent of an existing parent agent ID (required for detached runners like `systemd-run`/`nohup` that strip `$ORBIT_AGENT_ID`).
    #[arg(long, conflicts_with = "conversation")]
    pub parent: Option<String>,
    /// Optional scoped mesh ID to bind this agent session to.
    #[arg(long)]
    pub mesh_id: Option<String>,
    /// Optional display title for the agent session.
    #[arg(long)]
    pub title: Option<String>,
    /// Automatically run inside an isolated git worktree branch.
    #[arg(long)]
    pub worktree: bool,
    /// Optional git branch name when `--worktree` is enabled.
    #[arg(long)]
    pub branch: Option<String>,
    /// Optional base git ref when `--worktree` is enabled.
    #[arg(long)]
    pub base_ref: Option<String>,
    /// Return immediately with the created agent_id instead of streaming stdout.
    #[arg(long)]
    pub no_wait: bool,
    /// Mark this session as a hidden background Automation worker (automatic for non-interactive headless `orbit run` without `--parent`/`$ORBIT_AGENT_ID`/`--conversation`).
    #[arg(long, conflicts_with = "conversation")]
    pub background: bool,
    /// Explicitly opt into creating a sidebar-visible top-level Conversation from a non-interactive CLI invocation (forbidden inside non-router agent sessions).
    #[arg(long, conflicts_with_all = ["background", "parent"])]
    pub conversation: bool,
    /// Soft-archive the agent automatically once its run finishes.
    #[arg(long)]
    pub auto_archive: bool,
    /// Notify parent agent automatically when the child finishes (defaults on if `$ORBIT_AGENT_ID` or `--parent` is set).
    #[arg(long)]
    pub notify_on_finish: Option<bool>,
    /// Automatically approve tool permission requests during streaming execution (forbidden for agent/parent-bound runs).
    #[arg(short = 'y', long = "auto-approve")]
    pub auto_approve: bool,
    /// Initial prompt to send to the agent.
    pub prompt: String,
}

#[derive(clap::Args)]
pub struct SendArgs {
    /// Target agent ID.
    pub agent_id: String,
    /// Follow-up prompt text.
    pub prompt: String,
    /// Delivery behavior when the agent already has an active turn (`steer`, `queue`, or `interrupt`).
    #[arg(long, value_enum)]
    pub behavior: Option<CliBehavior>,
    /// Return immediately after dispatching the prompt instead of streaming the turn.
    #[arg(long)]
    pub no_wait: bool,
    /// Notify calling parent agent when this turn finishes.
    #[arg(long)]
    pub notify_on_finish: Option<bool>,
    /// Automatically approve tool permission requests during streaming execution.
    #[arg(short = 'y', long = "auto-approve")]
    pub auto_approve: bool,
}

#[derive(clap::Args)]
pub struct ForkArgs {
    /// Source agent ID to fork from.
    pub agent_id: String,
    /// Optional timeline sequence upper bound (inclusive).
    #[arg(long = "at-seq")]
    pub at_seq: Option<u64>,
    /// Fork into a fresh isolated git worktree workspace.
    #[arg(long)]
    pub worktree: bool,
    /// Optional git branch name when forking into a worktree.
    #[arg(long)]
    pub branch: Option<String>,
    /// Optional base git ref when forking into a worktree.
    #[arg(long = "base-ref")]
    pub base_ref: Option<String>,
    /// Optional display title for the forked agent.
    #[arg(long)]
    pub title: Option<String>,
    /// Optional initial follow-up prompt on the forked branch.
    #[arg(long)]
    pub prompt: Option<String>,
    /// Explicitly attach the forked session as a Subagent of this parent agent ID.
    #[arg(long, conflicts_with = "conversation")]
    pub parent: Option<String>,
    /// Explicitly opt into creating a sidebar-visible Conversation from a non-interactive CLI fork (forbidden inside non-router agent sessions).
    #[arg(long, conflicts_with = "parent")]
    pub conversation: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct ResolvedCliRunSovereignty {
    pub parent_agent_id: Option<String>,
    pub parent_host_id: Option<String>,
    pub background: bool,
    pub forced_headless_automation: bool,
}

/// Pure Session Sovereignty policy for `orbit run`.
///
/// Enforces:
/// 1. Active agent callers cannot spoof a different `--parent` or opt into `--conversation`
///    (unless the caller is a `PersonalRouter`).
/// 2. Any agent/parent-bound run cannot pass `--auto-approve`.
/// 3. Headless non-interactive CLI invocations (`!is_interactive_tty`) without a parent or
///    explicit `--conversation` default to `background = true` (`SessionTier::Automation`) so
///    detached runners (e.g. `systemd-run`, `nohup`, `cron`) never pollute the human Sidebar.
#[allow(clippy::too_many_arguments)]
pub(crate) fn resolve_cli_run_sovereignty_pure(
    caller_agent_id: Option<&str>,
    caller_host_id: Option<&str>,
    caller_is_personal_router: bool,
    explicit_parent: Option<&str>,
    explicit_background: bool,
    explicit_conversation: bool,
    auto_approve: bool,
    is_interactive_tty: bool,
) -> anyhow::Result<ResolvedCliRunSovereignty> {
    let clean_caller = caller_agent_id.map(str::trim).filter(|s| !s.is_empty());
    let clean_parent = explicit_parent.map(str::trim).filter(|s| !s.is_empty());

    if let (Some(cid), Some(pid)) = (clean_caller, clean_parent)
        && cid != pid
    {
        anyhow::bail!(
            "caller_parent_mismatch: active Orbit agent session `{cid}` cannot spoof `--parent {pid}`; omit `--parent` or pass `--parent {cid}`"
        );
    }

    if explicit_conversation {
        if clean_parent.is_some() {
            anyhow::bail!(
                "session_sovereignty_forbidden: `--conversation` cannot be combined with `--parent`"
            );
        }
        if let Some(cid) = clean_caller
            && !caller_is_personal_router
        {
            anyhow::bail!(
                "session_sovereignty_forbidden: agent-originated `orbit run` (`{cid}`) cannot use `--conversation`; only humans and PersonalRouter may create sidebar-visible Conversations"
            );
        }
    }

    let parent_agent_id = clean_caller.or(clean_parent).map(ToOwned::to_owned);
    let parent_host_id = if clean_caller.is_some() {
        caller_host_id
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned)
    } else {
        None
    };

    if let Some(ref pid) = parent_agent_id
        && auto_approve
    {
        anyhow::bail!(
            "auto_approve_forbidden: agent/parent-bound `orbit run` (`{pid}`) cannot use `--auto-approve`; use Orbit MCP `orbit_control(action=\"respond_permission\")` so daemon ownership, ceiling, and human-only policies are enforced"
        );
    }

    let forced_headless_automation = parent_agent_id.is_none()
        && !explicit_background
        && !explicit_conversation
        && !is_interactive_tty;

    Ok(ResolvedCliRunSovereignty {
        parent_agent_id,
        parent_host_id,
        background: explicit_background || forced_headless_automation,
        forced_headless_automation,
    })
}

pub async fn cmd_run(
    home_dir: &Path,
    server: &str,
    via_relay: bool,
    json_mode: bool,
    opts: RunOptions,
) -> anyhow::Result<()> {
    let target_cwd = opts
        .cwd
        .or_else(|| std::env::current_dir().ok())
        .unwrap_or_else(|| PathBuf::from("."));
    let caller_ctx = resolve_cli_caller_context(home_dir, server);
    let is_interactive_tty = std::io::stdin().is_terminal() && std::io::stdout().is_terminal();

    // Fail fast on obvious sovereignty / auto-approve violations before connecting; if an active
    // caller explicitly passed `--conversation`, verify whether it is a PersonalRouter after connect.
    let prelim = resolve_cli_run_sovereignty_pure(
        caller_ctx.agent_id.as_deref(),
        caller_ctx.host_id.as_deref(),
        true,
        opts.parent.as_deref(),
        opts.background,
        opts.conversation,
        opts.auto_approve,
        is_interactive_tty,
    )?;

    let client = OrbitClient::connect(home_dir, server, via_relay).await?;
    let mut sub_rx = client.subscribe();

    let effective_provider = if opts.acp_agent.is_some() {
        ProviderKind::Acp
    } else if let Some(explicit) = opts.provider {
        explicit.into()
    } else {
        let mut available = client
            .welcome_host()
            .map(|h| h.available_providers.clone())
            .unwrap_or_default();
        if available.is_empty() {
            let cap_req = Uuid::new_v4();
            if let Ok(WireMessage::HostCapabilitiesUpdated {
                available_providers,
                ..
            }) = client
                .rpc(
                    cap_req,
                    WireMessage::RefreshHostCapabilities {
                        request_id: cap_req,
                        force: false,
                    },
                    Duration::from_secs(10),
                )
                .await
            {
                available = available_providers;
            }
        }
        let preferred = [
            ProviderKind::ClaudeCode,
            ProviderKind::Codex,
            ProviderKind::Antigravity,
        ];
        if let Some(chosen) = preferred
            .into_iter()
            .find(|p| available.contains(p))
            .or_else(|| available.first().copied())
        {
            chosen
        } else if opts.profile.is_some() {
            // Allow saved Agent Profile to supply provider when none was passed explicitly.
            ProviderKind::ClaudeCode
        } else {
            anyhow::bail!(
                "No coding agent CLIs are installed on this host. Install one with `orbit harness install claude_code` (or `codex`, `opencode`, `pi`), or run `orbit harness list`."
            );
        }
    };

    let caller_is_router = if let Some(ref cid) = caller_ctx.agent_id
        && opts.conversation
    {
        let req_id = Uuid::new_v4();
        let resp = client
            .rpc(
                req_id,
                WireMessage::ListAgents {
                    request_id: req_id,
                    workspace_id: None,
                    include_archived: true,
                    include_background: true,
                    parent_agent_id: None,
                },
                Duration::from_secs(5),
            )
            .await?;
        match resp {
            WireMessage::AgentsSnapshot { agents, .. } => agents
                .into_iter()
                .find(|a| a.agent_id == *cid)
                .is_some_and(|a| a.is_personal_router()),
            _ => false,
        }
    } else {
        false
    };

    let sovereignty = if opts.conversation && caller_ctx.agent_id.is_some() {
        resolve_cli_run_sovereignty_pure(
            caller_ctx.agent_id.as_deref(),
            caller_ctx.host_id.as_deref(),
            caller_is_router,
            opts.parent.as_deref(),
            opts.background,
            opts.conversation,
            opts.auto_approve,
            is_interactive_tty,
        )?
    } else {
        prelim
    };

    let effective_notify = opts
        .notify_on_finish
        .or_else(|| sovereignty.parent_agent_id.as_ref().map(|_| true));

    let effective_mode = resolve_cli_session_mode(
        &client,
        opts.mode,
        opts.profile.as_deref(),
        sovereignty.parent_agent_id.as_deref(),
    )
    .await?;
    ensure_exact_default_mode_supported(&client, &effective_mode, opts.profile.is_some(), "")?;

    let req_id = Uuid::new_v4();
    let resp = client
        .rpc(
            req_id,
            WireMessage::CreateAgent(Box::new(orbit_protocol::CreateAgentRequest {
                request_id: req_id,
                cwd: target_cwd.to_string_lossy().to_string(),
                extra_dirs: Vec::new(),
                title: opts.title,
                provider: effective_provider,
                model: opts.model,
                effort: opts.effort.map(Into::into),
                fast_mode: if opts.no_fast {
                    Some(false)
                } else if opts.fast {
                    Some(true)
                } else {
                    None
                },
                mode: effective_mode,
                initial_prompt: opts.prompt,
                initial_display_prompt: None,
                initial_badges: Vec::new(),
                worktree: opts.worktree,
                workspace_id: opts.workspace,
                parent_agent_id: sovereignty.parent_agent_id,
                parent_host_id: sovereignty.parent_host_id,
                parent_title: None,
                profile_id: opts.profile,
                background: sovereignty.background,
                auto_archive: opts.auto_archive,
                notify_on_finish: effective_notify,
                idempotency_key: None,
                base_ref: opts.base_ref,
                worktree_mode: WorktreeCreateMode::BranchOff,
                branch: opts.branch,
                handle: None,
                auto_cluster: None,
                acp_agent_id: opts.acp_agent,
                labels: HashMap::from([(
                    orbit_daemon::manager::LABEL_MODE_EXACT.to_string(),
                    "1".to_string(),
                )]),
                mesh_scope: opts
                    .mesh_id
                    .and_then(|mid| orbit_protocol::MeshScope::new(mid, Vec::<String>::new())),
                max_duration_secs: None,
                command_invocation: None,
            })),
            Duration::from_secs(45),
        )
        .await?;

    let WireMessage::AgentCreated { agent, .. } = resp else {
        anyhow::bail!("unexpected response to CreateAgent");
    };

    if opts.no_wait {
        if json_mode {
            println!("{}", serde_json::to_string_pretty(&agent)?);
        } else {
            println!(
                "Started {} session `{}` in {}",
                agent.provider.display_name(),
                agent.agent_id,
                agent.cwd
            );
        }
    } else {
        if json_mode {
            let mut stdout = std::io::stdout();
            write_ndjson_line(
                &mut stdout,
                &json!({
                    "type": "agent_created",
                    "agent": agent,
                }),
            )?;
        } else {
            println!(
                "Started {} session `{}` in {}",
                agent.provider.display_name(),
                agent.agent_id,
                agent.cwd
            );
        }
        stream_turn_to_stdout(
            &client,
            &mut sub_rx,
            &agent.agent_id,
            opts.auto_approve,
            json_mode,
        )
        .await?;
    }
    Ok(())
}

pub async fn cmd_send(ctx: &crate::cli::CliCtx, args: SendArgs) -> anyhow::Result<()> {
    let SendArgs {
        agent_id,
        prompt,
        behavior,
        no_wait,
        notify_on_finish,
        auto_approve,
    } = args;
    let home_dir = &ctx.home_dir;
    let server = ctx.server.as_str();
    let via_relay = ctx.via_relay;
    let json_mode = ctx.json;
    let caller_ctx = resolve_cli_caller_context(home_dir, server);
    let env_caller = caller_ctx.agent_id;
    if let Some(ref cid) = env_caller
        && auto_approve
    {
        anyhow::bail!(
            "auto_approve_forbidden: agent-originated `orbit send` (`$ORBIT_AGENT_ID={cid}`) cannot use `--auto-approve`; use Orbit MCP `orbit_control(action=\"respond_permission\")` so daemon ownership, ceiling, and human-only policies are enforced"
        );
    }
    let resolved_behavior = resolve_cli_send_behavior(behavior, env_caller.is_some());
    let client = OrbitClient::connect(home_dir, server, via_relay).await?;
    let mut sub_rx = client.subscribe();
    let req_id = Uuid::new_v4();
    let _ = client
        .rpc(
            req_id,
            WireMessage::SendPrompt(Box::new(orbit_protocol::SendPromptRequest {
                request_id: req_id,
                agent_id: agent_id.clone(),
                prompt,
                display_prompt: None,
                badges: Vec::new(),
                active_turn_behavior: resolved_behavior,
                message_id: None,
                caller_agent_id: env_caller,
                caller_host_id: None,
                caller_title: None,
                notify_on_finish,
                command_invocation: None,
            })),
            Duration::from_secs(35),
        )
        .await?;

    if no_wait {
        print_out(
            json_mode,
            &json!({ "ok": true, "agent_id": agent_id }),
            &format!("[✓] Dispatched prompt to `{agent_id}`"),
        )?;
    } else {
        if json_mode {
            let mut stdout = std::io::stdout();
            write_ndjson_line(
                &mut stdout,
                &json!({
                    "type": "prompt_dispatched",
                    "agent_id": agent_id,
                }),
            )?;
        }
        stream_turn_to_stdout(&client, &mut sub_rx, &agent_id, auto_approve, json_mode).await?;
    }
    Ok(())
}

pub async fn cmd_logs(
    home_dir: &Path,
    server: &str,
    via_relay: bool,
    json_mode: bool,
    agent_id: String,
) -> anyhow::Result<()> {
    let client = OrbitClient::connect(home_dir, server, via_relay).await?;
    let list_req = Uuid::new_v4();
    let tl_req = Uuid::new_v4();
    let (list_res, tl_res) = tokio::join!(
        client.rpc(
            list_req,
            WireMessage::ListAgents {
                request_id: list_req,
                workspace_id: None,
                include_archived: true,
                include_background: true,
                parent_agent_id: None,
            },
            Duration::from_secs(10),
        ),
        client.rpc(
            tl_req,
            WireMessage::SubscribeTimeline {
                request_id: tl_req,
                agent_id: agent_id.clone(),
                since_seq: 0,
                tail_limit: None,
            },
            Duration::from_secs(10),
        ),
    );
    if let Ok(WireMessage::AgentsSnapshot { agents, .. }) = list_res
        && !agents.iter().any(|a| a.agent_id == agent_id)
    {
        anyhow::bail!("agent `{agent_id}` not found");
    }
    let resp = tl_res?;
    if let WireMessage::TimelineCatchup { events, .. } = resp {
        if json_mode {
            println!("{}", serde_json::to_string_pretty(&events)?);
        } else {
            for ev in events {
                print_timeline_payload(ev.seq, &ev.payload);
            }
        }
    }
    Ok(())
}

pub enum SimpleAgentOp {
    Stop(String),
    Archive(String),
    Unarchive(String),
    Detach(String),
    Delete(String),
    Mode(String, CliMode),
}

pub async fn cmd_simple_agent_op(
    ctx: &crate::cli::CliCtx,
    op: SimpleAgentOp,
) -> anyhow::Result<()> {
    let req_id = Uuid::new_v4();
    let (agent_id, verify_exists, msg, label) = match op {
        SimpleAgentOp::Stop(id) => (
            id.clone(),
            true,
            WireMessage::InterruptTurn {
                request_id: req_id,
                agent_id: id.clone(),
                preserve_queue: false,
            },
            format!("Stopped `{id}`"),
        ),
        SimpleAgentOp::Archive(id) => (
            id.clone(),
            true,
            WireMessage::ArchiveAgent {
                request_id: req_id,
                agent_id: id.clone(),
            },
            format!("Archived `{id}`"),
        ),
        SimpleAgentOp::Unarchive(id) => (
            id.clone(),
            false,
            WireMessage::UnarchiveAgent {
                request_id: req_id,
                agent_id: id.clone(),
            },
            format!("Unarchived `{id}`"),
        ),
        SimpleAgentOp::Detach(id) => (
            id.clone(),
            false,
            WireMessage::DetachAgent {
                request_id: req_id,
                agent_id: id.clone(),
            },
            format!("Detached `{id}`"),
        ),
        SimpleAgentOp::Delete(id) => (
            id.clone(),
            true,
            WireMessage::DeleteAgent {
                request_id: req_id,
                agent_id: id.clone(),
            },
            format!("Deleted `{id}`"),
        ),
        SimpleAgentOp::Mode(id, mode) => (
            id.clone(),
            true,
            WireMessage::SetSessionMode {
                request_id: req_id,
                agent_id: id.clone(),
                mode: orbit_protocol::SessionMode::from(mode),
            },
            format!("Updated mode for `{id}`"),
        ),
    };
    cmd_agent_op(
        &ctx.home_dir,
        &ctx.server,
        ctx.via_relay,
        ctx.json,
        &agent_id,
        verify_exists,
        msg,
        req_id,
        &label,
    )
    .await
}

#[allow(clippy::too_many_arguments)]
pub async fn cmd_agent_op(
    home_dir: &Path,
    server: &str,
    via_relay: bool,
    json_mode: bool,
    agent_id: &str,
    verify_exists: bool,
    msg: WireMessage,
    req_id: Uuid,
    label: &str,
) -> anyhow::Result<()> {
    let client = OrbitClient::connect(home_dir, server, via_relay).await?;
    if verify_exists {
        let list_id = Uuid::new_v4();
        let resp = client
            .rpc(
                list_id,
                WireMessage::ListAgents {
                    request_id: list_id,
                    workspace_id: None,
                    include_archived: true,
                    include_background: true,
                    parent_agent_id: None,
                },
                Duration::from_secs(10),
            )
            .await?;
        if let WireMessage::AgentsSnapshot { agents, .. } = resp
            && !agents.iter().any(|a| a.agent_id == agent_id)
        {
            anyhow::bail!("agent `{agent_id}` not found");
        }
    }
    let _ = client.rpc(req_id, msg, Duration::from_secs(20)).await?;
    print_out(
        json_mode,
        &json!({ "ok": true, "agent_id": agent_id, "action": label }),
        &format!("[✓] {label}"),
    )?;
    Ok(())
}

// ==================== STREAMING TURN & INTERACTIVE PERMISSIONS ====================

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct AllowedPermissionChoices {
    allow: bool,
    allow_always: bool,
    deny: bool,
}

impl AllowedPermissionChoices {
    fn from_wire(allowed_decisions: &[String]) -> Self {
        Self {
            allow: allowed_decisions.iter().any(|d| d == "allow"),
            allow_always: allowed_decisions.iter().any(|d| d == "allow_always"),
            deny: allowed_decisions.iter().any(|d| d == "deny"),
        }
    }

    fn prompt_line(self) -> String {
        let mut opts = Vec::new();
        if self.allow {
            opts.push("[a] allow");
        }
        if self.allow_always {
            opts.push("[A] allow always");
        }
        if self.deny || opts.is_empty() {
            opts.push("[d] deny");
        }
        format!("  {} (default: deny): ", opts.join(" / "))
    }

    fn parse_input(self, raw: &str) -> &'static str {
        match raw.trim() {
            "a" if self.allow => "allow",
            "A" if self.allow_always => "allow_always",
            _ => "deny",
        }
    }
}

struct PendingPermission {
    request_id: String,
    summary: String,
    choices: AllowedPermissionChoices,
    guardian: Option<GuardianAssessment>,
}

struct StdinPromptReply {
    request_id: String,
    line: Option<String>,
}

type StdinWorkerChannels = (
    tokio::sync::mpsc::UnboundedSender<String>,
    tokio::sync::mpsc::UnboundedReceiver<StdinPromptReply>,
);

struct StdinLineSource {
    ask_tx: Option<tokio::sync::mpsc::UnboundedSender<String>>,
    resp_rx: Option<tokio::sync::mpsc::UnboundedReceiver<StdinPromptReply>>,
    starter: Option<Box<dyn FnOnce() -> StdinWorkerChannels + Send>>,
    in_flight: usize,
    eof: bool,
}

impl StdinLineSource {
    fn lazy_os_stdin() -> Self {
        Self {
            ask_tx: None,
            resp_rx: None,
            starter: Some(Box::new(|| {
                let (ask_tx, mut ask_rx) = tokio::sync::mpsc::unbounded_channel::<String>();
                let (resp_tx, resp_rx) = tokio::sync::mpsc::unbounded_channel::<StdinPromptReply>();
                let _ = std::thread::Builder::new()
                    .name("orbit-cli-perm-stdin".into())
                    .spawn(move || {
                        let stdin = std::io::stdin();
                        let mut locked = stdin.lock();
                        while let Some(request_id) = ask_rx.blocking_recv() {
                            let mut line = String::new();
                            match std::io::BufRead::read_line(&mut locked, &mut line) {
                                Ok(0) | Err(_) => {
                                    let _ = resp_tx.send(StdinPromptReply {
                                        request_id,
                                        line: None,
                                    });
                                    break;
                                }
                                Ok(_) => {
                                    if resp_tx
                                        .send(StdinPromptReply {
                                            request_id,
                                            line: Some(line),
                                        })
                                        .is_err()
                                    {
                                        break;
                                    }
                                }
                            }
                        }
                    });
                (ask_tx, resp_rx)
            })),
            in_flight: 0,
            eof: false,
        }
    }

    #[cfg(test)]
    fn from_channels(
        ask_tx: tokio::sync::mpsc::UnboundedSender<String>,
        resp_rx: tokio::sync::mpsc::UnboundedReceiver<StdinPromptReply>,
    ) -> Self {
        Self {
            ask_tx: Some(ask_tx),
            resp_rx: Some(resp_rx),
            starter: None,
            in_flight: 0,
            eof: false,
        }
    }

    fn request_line_for(&mut self, request_id: &str) {
        if self.resp_rx.is_none()
            && let Some(starter) = self.starter.take()
        {
            let (tx, rx) = starter();
            self.ask_tx = Some(tx);
            self.resp_rx = Some(rx);
        }
        if let Some(tx) = self.ask_tx.as_ref()
            && tx.send(request_id.to_string()).is_ok()
        {
            self.in_flight += 1;
        }
    }

    fn drain_stale_replies(&mut self) {
        if let Some(rx) = self.resp_rx.as_mut() {
            while let Ok(reply) = rx.try_recv() {
                self.in_flight = self.in_flight.saturating_sub(1);
                if reply.line.is_none() {
                    self.eof = true;
                }
            }
        }
    }

    fn has_in_flight(&self) -> bool {
        self.in_flight > 0
    }

    async fn next_reply(&mut self) -> Option<StdinPromptReply> {
        match self.resp_rx.as_mut() {
            Some(rx) => match rx.recv().await {
                Some(reply) => {
                    self.in_flight = self.in_flight.saturating_sub(1);
                    if reply.line.is_none() {
                        self.eof = true;
                    }
                    Some(reply)
                }
                None => {
                    self.in_flight = 0;
                    self.eof = true;
                    None
                }
            },
            None => std::future::pending().await,
        }
    }
}

fn display_interactive_prompt(prompt: &PendingPermission, err_writer: &mut impl Write) {
    let _ = writeln!(err_writer, "\n  [permission] {}", prompt.summary);
    write_guardian_notice(prompt.guardian.as_ref(), err_writer);
    let _ = write!(err_writer, "{}", prompt.choices.prompt_line());
    let _ = err_writer.flush();
}

async fn send_permission_resolution<F, Fut, WErr>(
    send_wire: &mut F,
    agent_id: &str,
    permission_request_id: &str,
    decision: &str,
    in_flight_resolves: &mut HashMap<Uuid, String>,
    err_writer: &mut WErr,
) -> anyhow::Result<()>
where
    F: FnMut(WireMessage) -> Fut,
    Fut: std::future::Future<Output = anyhow::Result<()>>,
    WErr: Write,
{
    let rpc_req_id = Uuid::new_v4();
    let msg = WireMessage::ResolvePermission {
        request_id: rpc_req_id,
        agent_id: agent_id.to_string(),
        permission_request_id: permission_request_id.to_string(),
        decision: decision.to_string(),
        agent_originated: false,
    };
    if let Err(e) = send_wire(msg).await {
        let _ = writeln!(
            err_writer,
            "  [permission error] failed to send resolution for `{permission_request_id}`: {e}"
        );
        let _ = err_writer.flush();
        return Err(anyhow::anyhow!(
            "failed to send permission resolution for `{permission_request_id}`: {e}"
        ));
    }
    in_flight_resolves.insert(rpc_req_id, permission_request_id.to_string());
    Ok(())
}

#[allow(clippy::too_many_arguments)]
async fn stream_turn_loop<F, Fut, WOut, WErr>(
    sub_rx: &mut tokio::sync::broadcast::Receiver<ClientInboundEvent>,
    agent_id: &str,
    auto_approve: bool,
    json_mode: bool,
    is_interactive_tty: bool,
    stdin: &mut StdinLineSource,
    send_wire: &mut F,
    out_writer: &mut WOut,
    err_writer: &mut WErr,
) -> anyhow::Result<()>
where
    F: FnMut(WireMessage) -> Fut,
    Fut: std::future::Future<Output = anyhow::Result<()>>,
    WOut: Write,
    WErr: Write,
{
    let mut saw_running = false;
    let mut terminal_seen = false;
    let mut final_status: Option<&'static str> = None;
    let mut last_error_message: Option<String> = None;
    let mut pending_ack_deadline: Option<tokio::time::Instant> = None;
    let mut pending_permissions: VecDeque<PendingPermission> = VecDeque::new();
    let mut active_prompt: Option<PendingPermission> = None;
    let mut in_flight_resolves: HashMap<Uuid, String> = HashMap::new();

    loop {
        if terminal_seen && in_flight_resolves.is_empty() {
            break;
        }
        let ack_sleep = async {
            match pending_ack_deadline {
                Some(deadline) => tokio::time::sleep_until(deadline).await,
                None => std::future::pending().await,
            }
        };
        tokio::select! {
            biased;
            recv_res = sub_rx.recv() => {
                match recv_res {
                    Ok(ClientInboundEvent::Wire(WireMessage::Ack { request_id })) => {
                        in_flight_resolves.remove(&request_id);
                    }
                    Ok(ClientInboundEvent::Wire(WireMessage::RpcError {
                        request_id: Some(req_id),
                        code,
                        message,
                    })) => {
                        if let Some(perm_id) = in_flight_resolves.remove(&req_id) {
                            let _ = writeln!(
                                err_writer,
                                "  [permission error] daemon rejected resolution for `{perm_id}`: [{code}] {message}"
                            );
                            let _ = err_writer.flush();
                            anyhow::bail!(
                                "daemon rejected permission resolution for `{perm_id}`: [{code}] {message}"
                            );
                        }
                    }
                    Ok(ClientInboundEvent::Wire(WireMessage::TimelineLive { event }))
                        if event.agent_id == agent_id && !terminal_seen =>
                    {
                        match event.payload {
                            TimelinePayload::AssistantMessage {
                                ref text,
                                streaming: false,
                                ..
                            } => {
                                if json_mode {
                                    write_ndjson_line(
                                        out_writer,
                                        &json!({
                                            "type": "assistant_message",
                                            "seq": event.seq,
                                            "agent_id": agent_id,
                                            "text": text,
                                        }),
                                    )?;
                                } else {
                                    let _ = writeln!(out_writer, "\n{text}");
                                    let _ = out_writer.flush();
                                }
                            }
                            TimelinePayload::ToolCall { status, detail, .. } => {
                                if json_mode {
                                    write_ndjson_line(
                                        out_writer,
                                        &json!({
                                            "type": "tool_call",
                                            "seq": event.seq,
                                            "agent_id": agent_id,
                                            "status": status,
                                            "summary": summarize_tool(&detail),
                                            "detail": detail,
                                        }),
                                    )?;
                                } else {
                                    let _ = writeln!(
                                        out_writer,
                                        "  [tool:{status:?}] {}",
                                        summarize_tool(&detail)
                                    );
                                    let _ = out_writer.flush();
                                }
                            }
                            TimelinePayload::PermissionRequest {
                                request_id,
                                title,
                                detail,
                                allowed_decisions,
                                guardian_assessment,
                                plan_approval,
                            } => {
                                let summary = format_permission_summary(&title, &detail);
                                let choices = AllowedPermissionChoices::from_wire(&allowed_decisions);
                                let requires_human = plan_approval.is_some()
                                    || guardian_assessment.as_ref().is_some_and(
                                        orbit_daemon::guardian::assessment_requires_human_only,
                                    );
                                if auto_approve && !requires_human {
                                    let decision = if choices.allow {
                                        let _ = writeln!(
                                            err_writer,
                                            "  [permission] {summary} -> approved (--auto-approve)"
                                        );
                                        write_guardian_notice(
                                            guardian_assessment.as_ref(),
                                            err_writer,
                                        );
                                        "allow"
                                    } else {
                                        let _ = writeln!(
                                            err_writer,
                                            "  [permission] {summary} -> denied (provider does not permit `allow`)"
                                        );
                                        write_guardian_notice(
                                            guardian_assessment.as_ref(),
                                            err_writer,
                                        );
                                        "deny"
                                    };
                                    let _ = err_writer.flush();
                                    send_permission_resolution(
                                        send_wire,
                                        agent_id,
                                        &request_id,
                                        decision,
                                        &mut in_flight_resolves,
                                        err_writer,
                                    )
                                    .await?;
                                } else if !is_interactive_tty {
                                    let _ = writeln!(err_writer, "  [permission] {summary}");
                                    write_guardian_notice(
                                        guardian_assessment.as_ref(),
                                        err_writer,
                                    );
                                    let _ = writeln!(
                                        err_writer,
                                        "  Permission denied in non-interactive mode. Pass --auto-approve (-y) to allow unattended execution."
                                    );
                                    let _ = err_writer.flush();
                                    send_permission_resolution(
                                        send_wire,
                                        agent_id,
                                        &request_id,
                                        "deny",
                                        &mut in_flight_resolves,
                                        err_writer,
                                    )
                                    .await?;
                                } else if stdin.eof {
                                    let _ = writeln!(
                                        err_writer,
                                        "  [permission] {summary} -> denied (stdin EOF)"
                                    );
                                    write_guardian_notice(
                                        guardian_assessment.as_ref(),
                                        err_writer,
                                    );
                                    let _ = err_writer.flush();
                                    send_permission_resolution(
                                        send_wire,
                                        agent_id,
                                        &request_id,
                                        "deny",
                                        &mut in_flight_resolves,
                                        err_writer,
                                    )
                                    .await?;
                                } else {
                                    let pending = PendingPermission {
                                        request_id,
                                        summary,
                                        choices,
                                        guardian: guardian_assessment,
                                    };
                                    if active_prompt.is_none() {
                                        stdin.request_line_for(&pending.request_id);
                                        display_interactive_prompt(&pending, err_writer);
                                        active_prompt = Some(pending);
                                    } else {
                                        pending_permissions.push_back(pending);
                                    }
                                }
                            }
                            TimelinePayload::PermissionResolved {
                                request_id,
                                decision,
                            } => {
                                if active_prompt
                                    .as_ref()
                                    .is_some_and(|p| p.request_id == request_id)
                                {
                                    active_prompt = None;
                                    stdin.drain_stale_replies();
                                    let _ = writeln!(
                                        err_writer,
                                        "\n  [permission] `{request_id}` resolved ({decision})"
                                    );
                                    let _ = err_writer.flush();
                                    if let Some(next) = pending_permissions.pop_front() {
                                        if stdin.eof {
                                            let _ = writeln!(
                                                err_writer,
                                                "  [permission] {} -> denied (stdin EOF)",
                                                next.summary
                                            );
                                            let _ = err_writer.flush();
                                            send_permission_resolution(
                                                send_wire,
                                                agent_id,
                                                &next.request_id,
                                                "deny",
                                                &mut in_flight_resolves,
                                                err_writer,
                                            )
                                            .await?;
                                        } else {
                                            stdin.request_line_for(&next.request_id);
                                            display_interactive_prompt(&next, err_writer);
                                            active_prompt = Some(next);
                                        }
                                    }
                                } else {
                                    pending_permissions.retain(|p| p.request_id != request_id);
                                }
                            }
                            TimelinePayload::StatusChanged { status } => {
                                if json_mode {
                                    write_ndjson_line(
                                        out_writer,
                                        &json!({
                                            "type": "status",
                                            "seq": event.seq,
                                            "agent_id": agent_id,
                                            "status": format_status(&status),
                                        }),
                                    )?;
                                }
                                match status {
                                    AgentStatus::Running { .. }
                                    | AgentStatus::AutonomousWakeup { .. }
                                    | AgentStatus::Waiting { .. } => {
                                        saw_running = true;
                                    }
                                    AgentStatus::Idle if saw_running => {
                                        terminal_seen = true;
                                        final_status = Some("idle");
                                        active_prompt = None;
                                        if !in_flight_resolves.is_empty() {
                                            pending_ack_deadline =
                                                Some(tokio::time::Instant::now() + Duration::from_secs(5));
                                        }
                                    }
                                    AgentStatus::Error { message, .. } => {
                                        if json_mode {
                                            write_ndjson_line(
                                                out_writer,
                                                &json!({
                                                    "type": "error",
                                                    "agent_id": agent_id,
                                                    "message": message,
                                                }),
                                            )?;
                                        } else {
                                            let _ = writeln!(err_writer, "\n[Agent Error] {message}");
                                            let _ = err_writer.flush();
                                        }
                                        if !message.trim().is_empty() {
                                            last_error_message = Some(message);
                                        }
                                        terminal_seen = true;
                                        final_status = Some("error");
                                        active_prompt = None;
                                        if !in_flight_resolves.is_empty() {
                                            pending_ack_deadline =
                                                Some(tokio::time::Instant::now() + Duration::from_secs(5));
                                        }
                                    }
                                    AgentStatus::Closed => {
                                        terminal_seen = true;
                                        final_status = Some("closed");
                                        active_prompt = None;
                                        if !in_flight_resolves.is_empty() {
                                            pending_ack_deadline =
                                                Some(tokio::time::Instant::now() + Duration::from_secs(5));
                                        }
                                    }
                                    _ => {}
                                }
                            }
                            TimelinePayload::Notice { level, message } => {
                                if json_mode {
                                    write_ndjson_line(
                                        out_writer,
                                        &json!({
                                            "type": "notice",
                                            "seq": event.seq,
                                            "agent_id": agent_id,
                                            "level": level,
                                            "message": message,
                                        }),
                                    )?;
                                } else if level == "error" || level == "warn" {
                                    let _ = writeln!(err_writer, "  [{level}] {message}");
                                    let _ = err_writer.flush();
                                }
                                if level == "error" && !message.trim().is_empty() {
                                    last_error_message = Some(message);
                                }
                            }
                            _ => {}
                        }
                    }
                    Ok(ClientInboundEvent::Disconnected) => {
                        anyhow::bail!("disconnected from Orbit daemon while streaming `{agent_id}`");
                    }
                    Err(tokio::sync::broadcast::error::RecvError::Lagged(skipped)) => {
                        anyhow::bail!(
                            "timeline event stream lagged by {skipped} event(s) while streaming `{agent_id}`"
                        );
                    }
                    Err(tokio::sync::broadcast::error::RecvError::Closed) => {
                        anyhow::bail!(
                            "daemon event stream closed unexpectedly while streaming `{agent_id}`"
                        );
                    }
                    _ => {}
                }
            }
            reply_opt = stdin.next_reply(), if !terminal_seen && (active_prompt.is_some() || stdin.has_in_flight()) => {
                match reply_opt {
                    Some(StdinPromptReply { request_id, line: Some(line) }) => {
                        if active_prompt
                            .as_ref()
                            .is_some_and(|p| p.request_id == request_id)
                            && let Some(prompt) = active_prompt.take()
                        {
                            let decision = prompt.choices.parse_input(&line);
                            send_permission_resolution(
                                send_wire,
                                agent_id,
                                &prompt.request_id,
                                decision,
                                &mut in_flight_resolves,
                                err_writer,
                            )
                            .await?;
                            if let Some(next) = pending_permissions.pop_front() {
                                stdin.request_line_for(&next.request_id);
                                display_interactive_prompt(&next, err_writer);
                                active_prompt = Some(next);
                            }
                        } else if let Some(ref current) = active_prompt {
                            let _ = writeln!(
                                err_writer,
                                "\n  [permission] ignored stale input for `{request_id}`; awaiting `{}`",
                                current.request_id
                            );
                            let _ = write!(err_writer, "{}", current.choices.prompt_line());
                            let _ = err_writer.flush();
                        }
                    }
                    Some(StdinPromptReply { line: None, .. }) | None => {
                        if let Some(prompt) = active_prompt.take() {
                            let _ = writeln!(err_writer);
                            let _ = err_writer.flush();
                            send_permission_resolution(
                                send_wire,
                                agent_id,
                                &prompt.request_id,
                                "deny",
                                &mut in_flight_resolves,
                                err_writer,
                            )
                            .await?;
                        }
                        while let Some(queued) = pending_permissions.pop_front() {
                            let _ = writeln!(
                                err_writer,
                                "  [permission] {} -> denied (stdin EOF)",
                                queued.summary
                            );
                            let _ = err_writer.flush();
                            send_permission_resolution(
                                send_wire,
                                agent_id,
                                &queued.request_id,
                                "deny",
                                &mut in_flight_resolves,
                                err_writer,
                            )
                            .await?;
                        }
                    }
                }
            }
            () = ack_sleep, if terminal_seen && !in_flight_resolves.is_empty() => {
                anyhow::bail!(
                    "timed out waiting for daemon acknowledgement of {} permission resolution(s)",
                    in_flight_resolves.len()
                );
            }
        }
    }
    if json_mode {
        write_ndjson_line(
            out_writer,
            &json!({
                "type": "done",
                "agent_id": agent_id,
                "status": final_status.unwrap_or("idle"),
            }),
        )?;
    }
    if final_status == Some("error") {
        let detail = last_error_message
            .unwrap_or_else(|| format!("agent `{agent_id}` terminated with error"));
        anyhow::bail!("{detail}");
    }
    Ok(())
}

async fn stream_turn_to_stdout(
    client: &OrbitClient,
    sub_rx: &mut tokio::sync::broadcast::Receiver<ClientInboundEvent>,
    agent_id: &str,
    auto_approve: bool,
    json_mode: bool,
) -> anyhow::Result<()> {
    let is_tty = std::io::stdin().is_terminal() && std::io::stderr().is_terminal();
    let mut stdin = StdinLineSource::lazy_os_stdin();
    let mut stdout = std::io::stdout();
    let mut stderr = std::io::stderr();
    let mut send_wire = |msg: WireMessage| async move { client.send_wire(msg).await };
    stream_turn_loop(
        sub_rx,
        agent_id,
        auto_approve,
        json_mode,
        is_tty,
        &mut stdin,
        &mut send_wire,
        &mut stdout,
        &mut stderr,
    )
    .await
}

pub fn resolve_cli_send_behavior(
    explicit: Option<CliBehavior>,
    has_agent_caller: bool,
) -> ActiveTurnBehavior {
    match explicit {
        Some(b) => ActiveTurnBehavior::from(b),
        None if has_agent_caller => ActiveTurnBehavior::Queue,
        None => ActiveTurnBehavior::Steer,
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use super::*;
    use orbit_protocol::{GuardianDecision, GuardianRiskLevel, TimelineEvent, ToolCallDetail};

    fn sample_shell_detail() -> ToolCallDetail {
        ToolCallDetail::Shell {
            command: "cargo test --workspace".into(),
            cwd: None,
            exit_code: None,
            output_preview: None,
        }
    }

    fn timeline_event(agent_id: &str, payload: TimelinePayload) -> ClientInboundEvent {
        ClientInboundEvent::Wire(WireMessage::TimelineLive {
            event: Box::new(TimelineEvent {
                seq: 1,
                epoch: 0,
                agent_id: agent_id.to_string(),
                turn_id: Some("t1".into()),
                timestamp: chrono::Utc::now(),
                payload,
            }),
        })
    }

    #[test]
    fn allowed_choices_enforces_strict_grammar_and_provider_advertised_options() {
        let all = AllowedPermissionChoices::from_wire(&[
            "allow".into(),
            "allow_always".into(),
            "deny".into(),
        ]);
        assert_eq!(
            all.prompt_line(),
            "  [a] allow / [A] allow always / [d] deny (default: deny): "
        );
        assert_eq!(all.parse_input("a\n"), "allow");
        assert_eq!(all.parse_input(" a \r\n"), "allow");
        assert_eq!(all.parse_input("A\n"), "allow_always");
        assert_eq!(all.parse_input("d\n"), "deny");
        assert_eq!(all.parse_input("\n"), "deny");
        assert_eq!(all.parse_input("allow\n"), "deny");
        assert_eq!(all.parse_input("always\n"), "deny");

        let codex = AllowedPermissionChoices::from_wire(&["allow".into(), "deny".into()]);
        assert_eq!(
            codex.prompt_line(),
            "  [a] allow / [d] deny (default: deny): "
        );
        assert_eq!(codex.parse_input("a\n"), "allow");
        assert_eq!(codex.parse_input("A\n"), "deny");
        assert_eq!(codex.parse_input("\n"), "deny");

        let deny_only = AllowedPermissionChoices::from_wire(&["deny".into()]);
        assert_eq!(deny_only.prompt_line(), "  [d] deny (default: deny): ");
        assert_eq!(deny_only.parse_input("a\n"), "deny");
        assert_eq!(deny_only.parse_input("A\n"), "deny");
    }

    #[tokio::test]
    async fn stream_auto_approve_respects_allowed_decisions_and_displays_guardian_reason() {
        let (tx, mut rx) = tokio::sync::broadcast::channel(16);
        let tx_for_ack = tx.clone();
        let sent = Arc::new(tokio::sync::Mutex::new(Vec::<WireMessage>::new()));
        let sent_ref = Arc::clone(&sent);
        let (ask_tx, _ask_rx) = tokio::sync::mpsc::unbounded_channel();
        let (_resp_tx, resp_rx) = tokio::sync::mpsc::unbounded_channel();
        let mut stdin = StdinLineSource::from_channels(ask_tx, resp_rx);
        let mut out = Vec::new();
        let mut err = Vec::new();

        tx.send(timeline_event(
            "ag_1",
            TimelinePayload::StatusChanged {
                status: AgentStatus::Running {
                    turn_id: "t1".into(),
                },
            },
        ))
        .expect("send running");
        tx.send(timeline_event(
            "ag_1",
            TimelinePayload::PermissionRequest {
                request_id: "perm_allow".into(),
                title: "Run tests".into(),
                detail: sample_shell_detail(),
                allowed_decisions: vec!["allow".into(), "deny".into()],
                guardian_assessment: Some(GuardianAssessment {
                    risk_level: GuardianRiskLevel::Medium,
                    decision: GuardianDecision::RequireHuman,
                    confidence: 0.8,
                    classifier_tier: "deterministic".into(),
                    reason: "writes outside repo\ncheck target".into(),
                    signals: Vec::new(),
                    latency_ms: 4,
                }),
                plan_approval: None,
            },
        ))
        .expect("send perm_allow");
        tx.send(timeline_event(
            "ag_1",
            TimelinePayload::PermissionRequest {
                request_id: "perm_deny_only".into(),
                title: "Blocked op".into(),
                detail: sample_shell_detail(),
                allowed_decisions: vec!["deny".into()],
                guardian_assessment: None,
                plan_approval: None,
            },
        ))
        .expect("send perm_deny_only");
        tx.send(timeline_event(
            "ag_1",
            TimelinePayload::StatusChanged {
                status: AgentStatus::Idle,
            },
        ))
        .expect("send idle");

        let mut send_wire = |msg: WireMessage| {
            let sent = Arc::clone(&sent_ref);
            let tx = tx_for_ack.clone();
            async move {
                if let WireMessage::ResolvePermission { request_id, .. } = &msg {
                    let _ = tx.send(ClientInboundEvent::Wire(WireMessage::Ack {
                        request_id: *request_id,
                    }));
                }
                sent.lock().await.push(msg);
                Ok(())
            }
        };
        stream_turn_loop(
            &mut rx,
            "ag_1",
            true,
            false,
            false,
            &mut stdin,
            &mut send_wire,
            &mut out,
            &mut err,
        )
        .await
        .expect("stream loop");

        let recorded = sent.lock().await;
        assert_eq!(recorded.len(), 2);
        assert!(matches!(
            &recorded[0],
            WireMessage::ResolvePermission {
                permission_request_id,
                decision,
                ..
            } if permission_request_id == "perm_allow" && decision == "allow"
        ));
        assert!(matches!(
            &recorded[1],
            WireMessage::ResolvePermission {
                permission_request_id,
                decision,
                ..
            } if permission_request_id == "perm_deny_only" && decision == "deny"
        ));

        let err_text = String::from_utf8(err).expect("utf8 err");
        assert!(err_text.contains("--auto-approve"));
        assert!(err_text.contains("writes outside repo\\ncheck target"));
        assert!(err_text.contains("provider does not permit `allow`"));
    }

    #[tokio::test]
    async fn stream_json_mode_emits_pure_ndjson_without_prose() {
        let (tx, mut rx) = tokio::sync::broadcast::channel(16);
        let (ask_tx, _ask_rx) = tokio::sync::mpsc::unbounded_channel();
        let (_resp_tx, resp_rx) = tokio::sync::mpsc::unbounded_channel();
        let mut stdin = StdinLineSource::from_channels(ask_tx, resp_rx);
        let mut out = Vec::new();
        let mut err = Vec::new();

        tx.send(timeline_event(
            "ag_1",
            TimelinePayload::StatusChanged {
                status: AgentStatus::Running {
                    turn_id: "t1".into(),
                },
            },
        ))
        .expect("send running");
        tx.send(timeline_event(
            "ag_1",
            TimelinePayload::AssistantMessage {
                item_id: "m1".into(),
                text: "Done!".into(),
                streaming: false,
            },
        ))
        .expect("send msg");
        tx.send(timeline_event(
            "ag_1",
            TimelinePayload::StatusChanged {
                status: AgentStatus::Idle,
            },
        ))
        .expect("send idle");

        let mut noop_send = |_msg: WireMessage| async { Ok(()) };
        stream_turn_loop(
            &mut rx,
            "ag_1",
            false,
            true,
            false,
            &mut stdin,
            &mut noop_send,
            &mut out,
            &mut err,
        )
        .await
        .expect("json stream loop");

        let text = String::from_utf8(out).expect("utf8 out");
        let parsed: Vec<serde_json::Value> = text
            .lines()
            .map(|l| serde_json::from_str(l).expect("every stdout line must be valid NDJSON"))
            .collect();
        assert_eq!(parsed.len(), 4);
        assert_eq!(parsed[0]["type"], "status");
        assert_eq!(parsed[1]["type"], "assistant_message");
        assert_eq!(parsed[1]["text"], "Done!");
        assert_eq!(parsed[2]["type"], "status");
        assert_eq!(parsed[3]["type"], "done");
        assert_eq!(parsed[3]["status"], "idle");
    }

    #[tokio::test]
    async fn stream_non_tty_fails_closed_and_errors_on_correlated_rpc_error_even_after_idle() {
        let (tx, mut rx) = tokio::sync::broadcast::channel(16);
        let tx_for_send = tx.clone();
        let (ask_tx, _ask_rx) = tokio::sync::mpsc::unbounded_channel();
        let (_resp_tx, resp_rx) = tokio::sync::mpsc::unbounded_channel();
        let mut stdin = StdinLineSource::from_channels(ask_tx, resp_rx);
        let mut out = Vec::new();
        let mut err = Vec::new();

        tx.send(timeline_event(
            "ag_1",
            TimelinePayload::StatusChanged {
                status: AgentStatus::Running {
                    turn_id: "t1".into(),
                },
            },
        ))
        .expect("send running");
        tx.send(timeline_event(
            "ag_1",
            TimelinePayload::PermissionRequest {
                request_id: "perm_1".into(),
                title: "Run shell".into(),
                detail: sample_shell_detail(),
                allowed_decisions: vec!["allow".into(), "deny".into()],
                guardian_assessment: None,
                plan_approval: None,
            },
        ))
        .expect("send perm");

        let mut send_wire = |msg: WireMessage| {
            let tx = tx_for_send.clone();
            async move {
                if let WireMessage::ResolvePermission {
                    request_id,
                    decision,
                    ..
                } = msg
                {
                    assert_eq!(decision, "deny");
                    let _ = tx.send(timeline_event(
                        "ag_1",
                        TimelinePayload::StatusChanged {
                            status: AgentStatus::Idle,
                        },
                    ));
                    let _ = tx.send(ClientInboundEvent::Wire(WireMessage::RpcError {
                        request_id: Some(request_id),
                        code: "resolve_permission_failed".into(),
                        message: "already resolved".into(),
                    }));
                }
                Ok(())
            }
        };

        let res = stream_turn_loop(
            &mut rx,
            "ag_1",
            false,
            false,
            false,
            &mut stdin,
            &mut send_wire,
            &mut out,
            &mut err,
        )
        .await;
        let rpc_err = res.expect_err("correlated RpcError must return Err");
        assert!(rpc_err.to_string().contains("already resolved"));

        let err_text = String::from_utf8(err).expect("utf8 err");
        assert!(err_text.contains(
            "Permission denied in non-interactive mode. Pass --auto-approve (-y) to allow unattended execution."
        ));
        assert!(err_text.contains("daemon rejected resolution for `perm_1`"));
        assert!(err_text.contains("already resolved"));
    }

    #[tokio::test]
    async fn interactive_loop_binds_stdin_to_request_id_and_never_applies_stale_input_to_next_prompt()
     {
        let (tx, mut rx) = tokio::sync::broadcast::channel(16);
        let tx_for_ack = tx.clone();
        let (ask_tx, mut ask_rx) = tokio::sync::mpsc::unbounded_channel();
        let (resp_tx, resp_rx) = tokio::sync::mpsc::unbounded_channel();
        let mut stdin = StdinLineSource::from_channels(ask_tx, resp_rx);
        let sent = Arc::new(tokio::sync::Mutex::new(Vec::<(String, String)>::new()));
        let sent_ref = Arc::clone(&sent);
        let mut out = Vec::new();
        let mut err = Vec::new();

        let driver = tokio::spawn(async move {
            let _ = tx.send(timeline_event(
                "ag_1",
                TimelinePayload::StatusChanged {
                    status: AgentStatus::Running {
                        turn_id: "t1".into(),
                    },
                },
            ));
            let _ = tx.send(timeline_event(
                "ag_1",
                TimelinePayload::PermissionRequest {
                    request_id: "perm_ext".into(),
                    title: "First".into(),
                    detail: sample_shell_detail(),
                    allowed_decisions: vec!["allow".into(), "allow_always".into(), "deny".into()],
                    guardian_assessment: None,
                    plan_approval: None,
                },
            ));
            let _ = tx.send(timeline_event(
                "ag_1",
                TimelinePayload::PermissionRequest {
                    request_id: "perm_local".into(),
                    title: "Second".into(),
                    detail: sample_shell_detail(),
                    allowed_decisions: vec!["allow".into(), "deny".into()],
                    guardian_assessment: None,
                    plan_approval: None,
                },
            ));
            assert_eq!(ask_rx.recv().await.as_deref(), Some("perm_ext"));

            let _ = tx.send(timeline_event(
                "ag_1",
                TimelinePayload::PermissionResolved {
                    request_id: "perm_ext".into(),
                    decision: "allow".into(),
                },
            ));
            assert_eq!(ask_rx.recv().await.as_deref(), Some("perm_local"));

            let _ = resp_tx.send(StdinPromptReply {
                request_id: "perm_ext".into(),
                line: Some("a\n".into()),
            });
            let _ = resp_tx.send(StdinPromptReply {
                request_id: "perm_local".into(),
                line: Some("d\n".into()),
            });
            tokio::time::sleep(Duration::from_millis(20)).await;
            let _ = tx.send(timeline_event(
                "ag_1",
                TimelinePayload::StatusChanged {
                    status: AgentStatus::Idle,
                },
            ));
        });

        let mut send_wire = |msg: WireMessage| {
            let sent = Arc::clone(&sent_ref);
            let tx = tx_for_ack.clone();
            async move {
                if let WireMessage::ResolvePermission {
                    request_id,
                    permission_request_id,
                    decision,
                    ..
                } = msg
                {
                    sent.lock().await.push((permission_request_id, decision));
                    let _ = tx.send(ClientInboundEvent::Wire(WireMessage::Ack { request_id }));
                }
                Ok(())
            }
        };

        stream_turn_loop(
            &mut rx,
            "ag_1",
            false,
            false,
            true,
            &mut stdin,
            &mut send_wire,
            &mut out,
            &mut err,
        )
        .await
        .expect("interactive loop");
        driver.await.expect("driver");

        let recorded = sent.lock().await;
        assert_eq!(
            *recorded,
            vec![("perm_local".to_string(), "deny".to_string())]
        );
        let err_text = String::from_utf8(err).expect("utf8 err");
        assert!(err_text.contains("`perm_ext` resolved (allow)"));
        assert!(err_text.contains("ignored stale input for `perm_ext`"));
        assert!(err_text.contains("[a] allow / [d] deny (default: deny): "));
    }

    #[tokio::test]
    async fn stream_errors_explicitly_on_lagged_broadcast_and_transport_failure() {
        let (tx, mut rx) = tokio::sync::broadcast::channel(1);
        let (ask_tx, _ask_rx) = tokio::sync::mpsc::unbounded_channel();
        let (_resp_tx, resp_rx) = tokio::sync::mpsc::unbounded_channel();
        let mut stdin = StdinLineSource::from_channels(ask_tx, resp_rx);
        let mut out = Vec::new();
        let mut err = Vec::new();
        let _ = tx.send(timeline_event(
            "ag_1",
            TimelinePayload::StatusChanged {
                status: AgentStatus::Idle,
            },
        ));
        let _ = tx.send(timeline_event(
            "ag_1",
            TimelinePayload::StatusChanged {
                status: AgentStatus::Idle,
            },
        ));
        let mut noop_send = |_msg: WireMessage| async { Ok(()) };
        let lag_err = stream_turn_loop(
            &mut rx,
            "ag_1",
            false,
            false,
            false,
            &mut stdin,
            &mut noop_send,
            &mut out,
            &mut err,
        )
        .await
        .expect_err("lagged stream must error");
        assert!(lag_err.to_string().contains("lagged"));

        let (tx2, mut rx2) = tokio::sync::broadcast::channel(4);
        let (ask_tx2, _ask_rx2) = tokio::sync::mpsc::unbounded_channel();
        let (_resp_tx2, resp_rx2) = tokio::sync::mpsc::unbounded_channel();
        let mut stdin2 = StdinLineSource::from_channels(ask_tx2, resp_rx2);
        let mut out2 = Vec::new();
        let mut err2 = Vec::new();
        let _ = tx2.send(timeline_event(
            "ag_1",
            TimelinePayload::PermissionRequest {
                request_id: "perm_fail".into(),
                title: "Run".into(),
                detail: sample_shell_detail(),
                allowed_decisions: vec!["allow".into(), "deny".into()],
                guardian_assessment: None,
                plan_approval: None,
            },
        ));
        let mut failing_send = |_msg: WireMessage| async { Err(anyhow::anyhow!("ws broken")) };
        let send_err = stream_turn_loop(
            &mut rx2,
            "ag_1",
            true,
            false,
            false,
            &mut stdin2,
            &mut failing_send,
            &mut out2,
            &mut err2,
        )
        .await
        .expect_err("send failure must error");
        assert!(send_err.to_string().contains("ws broken"));
        let err2_text = String::from_utf8(err2).expect("utf8 err2");
        assert!(err2_text.contains("failed to send resolution for `perm_fail`"));
    }

    #[test]
    fn resolve_cli_send_behavior_decouples_agent_and_human_defaults() {
        assert_eq!(
            resolve_cli_send_behavior(None, false),
            ActiveTurnBehavior::Steer
        );
        assert_eq!(
            resolve_cli_send_behavior(None, true),
            ActiveTurnBehavior::Queue
        );
        assert_eq!(
            resolve_cli_send_behavior(Some(CliBehavior::Steer), true),
            ActiveTurnBehavior::Steer
        );
        assert_eq!(
            resolve_cli_send_behavior(Some(CliBehavior::Interrupt), false),
            ActiveTurnBehavior::Interrupt
        );
    }

    #[test]
    fn resolve_cli_run_sovereignty_enforces_headless_automation_parent_and_router_rules() {
        // 1. Headless non-TTY script without parent or --conversation -> hidden Automation
        let headless =
            resolve_cli_run_sovereignty_pure(None, None, false, None, false, false, false, false)
                .expect("headless automation");
        assert_eq!(headless.parent_agent_id, None);
        assert!(headless.background);
        assert!(headless.forced_headless_automation);

        // 2. Interactive human TTY without parent -> top-level Conversation
        let interactive =
            resolve_cli_run_sovereignty_pure(None, None, false, None, false, false, false, true)
                .expect("interactive conversation");
        assert_eq!(interactive.parent_agent_id, None);
        assert!(!interactive.background);
        assert!(!interactive.forced_headless_automation);

        // 3. Explicit --conversation from non-agent headless script -> top-level Conversation
        let opt_in =
            resolve_cli_run_sovereignty_pure(None, None, false, None, false, true, false, false)
                .expect("explicit conversation");
        assert_eq!(opt_in.parent_agent_id, None);
        assert!(!opt_in.background);

        // 4. Detached script with --parent attaches as Subagent (not background) and blocks -y
        let with_parent = resolve_cli_run_sovereignty_pure(
            None,
            None,
            false,
            Some("ag_parent"),
            false,
            false,
            false,
            false,
        )
        .expect("explicit parent");
        assert_eq!(with_parent.parent_agent_id.as_deref(), Some("ag_parent"));
        assert!(!with_parent.background);
        let parent_auto = resolve_cli_run_sovereignty_pure(
            None,
            None,
            false,
            Some("ag_parent"),
            false,
            false,
            true,
            false,
        )
        .expect_err("parent-bound run must forbid --auto-approve");
        assert!(parent_auto.to_string().contains("auto_approve_forbidden"));

        // 5. Active non-router agent cannot spoof a different --parent or opt into --conversation
        let spoof = resolve_cli_run_sovereignty_pure(
            Some("ag_me"),
            Some("host_1"),
            false,
            Some("ag_other"),
            false,
            false,
            false,
            false,
        )
        .expect_err("must reject parent spoofing");
        assert!(spoof.to_string().contains("caller_parent_mismatch"));

        let conv_denied = resolve_cli_run_sovereignty_pure(
            Some("ag_me"),
            Some("host_1"),
            false,
            None,
            false,
            true,
            false,
            false,
        )
        .expect_err("non-router agent cannot request --conversation");
        assert!(
            conv_denied
                .to_string()
                .contains("session_sovereignty_forbidden")
        );

        // 6. PersonalRouter agent IS permitted to pass --conversation
        let router_ok = resolve_cli_run_sovereignty_pure(
            Some("ag_router"),
            Some("host_1"),
            true,
            None,
            false,
            true,
            false,
            false,
        )
        .expect("router may pass --conversation");
        assert_eq!(router_ok.parent_agent_id.as_deref(), Some("ag_router"));
        assert!(!router_ok.background);
    }
}
