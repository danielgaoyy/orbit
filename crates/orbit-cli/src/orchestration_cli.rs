//! Docker-style Orbit Orchestration CLI subcommands (`workspace`, `script`, `terminal`,
//! `schedule`, `heartbeat`, `profile`, `host`, `permit`, `config`, `skill`, plus `wait`,
//! `stop`, `inspect`, `archive`, `unarchive`, `detach`, `delete`, `mode`).

use std::io::{IsTerminal as _, Write as _};
use std::path::{Path, PathBuf};
use std::time::Duration;

use clap::{Subcommand, ValueEnum};
use orbit_client_core::ClientInboundEvent;
use orbit_client_core::export::{
    ExportAgentMeta, ExportFormat, ExportOptions, export_timeline_transcript, write_file_atomically,
};
use orbit_protocol::{
    ActiveTurnBehavior, AgentProfile, AgentStatus, ForkTarget, McpToolPolicy, MeshScope,
    ProviderKind, ReasoningEffort, ScheduleKind, ScheduleNewAgentConfig, ScheduleTarget,
    TimelinePayload, WireMessage, WorkspaceIsolation, WorktreeCreateMode, WorktreeHandoffDirection,
    WorktreeHandoffMode,
};
use serde_json::json;
use uuid::Uuid;

use crate::cli::connection::{
    OrbitClient, ensure_exact_default_mode_supported, resolve_cli_caller_context,
    resolve_cli_session_mode,
};
use crate::cli::output::{
    format_attention, format_opt_str, format_status, print_out, print_timeline_payload,
};
use crate::cli::{CliMode, CliProvider};

#[derive(Clone, Copy, ValueEnum)]
pub enum CliBehavior {
    Steer,
    Queue,
    Interrupt,
}

impl From<CliBehavior> for ActiveTurnBehavior {
    fn from(v: CliBehavior) -> Self {
        match v {
            CliBehavior::Steer => ActiveTurnBehavior::Steer,
            CliBehavior::Queue => ActiveTurnBehavior::Queue,
            CliBehavior::Interrupt => ActiveTurnBehavior::Interrupt,
        }
    }
}

#[derive(Clone, Copy, ValueEnum)]
pub enum CliEffort {
    Low,
    Medium,
    High,
    Max,
}

impl From<CliEffort> for ReasoningEffort {
    fn from(v: CliEffort) -> Self {
        match v {
            CliEffort::Low => ReasoningEffort::Low,
            CliEffort::Medium => ReasoningEffort::Medium,
            CliEffort::High => ReasoningEffort::High,
            CliEffort::Max => ReasoningEffort::Max,
        }
    }
}

#[derive(Clone, Copy, ValueEnum)]
pub enum CliWorktreeMode {
    BranchOff,
    CheckoutBranch,
    CheckoutPr,
}

impl From<CliWorktreeMode> for WorktreeCreateMode {
    fn from(v: CliWorktreeMode) -> Self {
        match v {
            CliWorktreeMode::BranchOff => WorktreeCreateMode::BranchOff,
            CliWorktreeMode::CheckoutBranch => WorktreeCreateMode::CheckoutBranch,
            CliWorktreeMode::CheckoutPr => WorktreeCreateMode::CheckoutPr,
        }
    }
}

#[derive(Clone, Copy, ValueEnum)]
pub enum CliExportFormat {
    #[value(alias = "markdown")]
    Md,
    Json,
    Html,
}

impl From<CliExportFormat> for ExportFormat {
    fn from(v: CliExportFormat) -> Self {
        match v {
            CliExportFormat::Md => ExportFormat::Markdown,
            CliExportFormat::Json => ExportFormat::Json,
            CliExportFormat::Html => ExportFormat::Html,
        }
    }
}

#[derive(clap::Args)]
pub struct WaitArgs {
    /// Agent ID to wait for.
    pub agent_id: String,
    /// Maximum seconds to wait before timing out.
    #[arg(long, default_value_t = 1800)]
    pub timeout: u64,
}

#[derive(Subcommand)]
pub enum AgentAction {
    /// Export an agent conversation transcript to Markdown, JSON, or self-contained HTML.
    Export {
        agent_id: String,
        /// Output format: `md` (default), `json`, or `html`.
        #[arg(short = 'f', long, value_enum, default_value = "md")]
        format: CliExportFormat,
        /// Exclude assistant thinking / reasoning blocks.
        #[arg(long)]
        no_thinking: bool,
        /// Exclude tool call details.
        #[arg(long)]
        no_tools: bool,
        /// Exclude timestamps from the exported transcript.
        #[arg(long)]
        no_timestamps: bool,
        /// Output file path (writes atomically; omit to write to stdout).
        #[arg(short = 'o', long = "output")]
        output: Option<PathBuf>,
    },
    /// Fork/branch an existing agent conversation in the same directory or into a new git worktree.
    Fork {
        agent_id: String,
        /// Optional timeline sequence upper bound (inclusive). Omit to fork full history.
        #[arg(long = "at-seq")]
        at_seq: Option<u64>,
        /// Create a fresh isolated git worktree workspace for the forked branch.
        #[arg(long)]
        worktree: bool,
        /// Optional git branch name when forking into a worktree.
        #[arg(long)]
        branch: Option<String>,
        /// Optional git base ref when forking into a worktree.
        #[arg(long = "base-ref")]
        base_ref: Option<String>,
        /// Optional custom title for the forked conversation.
        #[arg(long)]
        title: Option<String>,
        /// Optional initial follow-up prompt to dispatch immediately on the forked branch.
        #[arg(long)]
        prompt: Option<String>,
        /// Explicitly attach the forked session as a Subagent of this parent agent ID.
        #[arg(long, conflicts_with = "conversation")]
        parent: Option<String>,
        /// Explicitly opt into creating a sidebar-visible Conversation from a non-interactive CLI fork (forbidden inside non-router agent sessions).
        #[arg(long, conflicts_with = "parent")]
        conversation: bool,
    },
}

#[derive(Subcommand)]
pub enum WorkspaceAction {
    /// List workspaces.
    Ls {
        /// Include archived workspaces.
        #[arg(short = 'a', long)]
        all: bool,
        /// Include background-only workspaces.
        #[arg(long)]
        include_background: bool,
    },
    /// Create a local workspace or isolated git worktree.
    Create {
        /// Source repository or directory path on the target host.
        source_cwd: String,
        /// Optional display title for the workspace.
        #[arg(long)]
        title: Option<String>,
        /// Create an isolated git worktree workspace instead of attaching directly.
        #[arg(long)]
        worktree: bool,
        /// Worktree creation mode (`branch-off`, `checkout-branch`, or `checkout-pr`).
        #[arg(long, value_enum, default_value = "branch-off")]
        mode: CliWorktreeMode,
        /// Optional git branch name for the worktree.
        #[arg(long)]
        branch: Option<String>,
        /// Optional base git ref to branch off from.
        #[arg(long)]
        base_ref: Option<String>,
        /// Optional GitHub PR number when `--mode checkout-pr` is selected.
        #[arg(long)]
        pr: Option<u32>,
    },
    /// Rename a workspace.
    Rename {
        /// Workspace ID to rename.
        workspace_id: String,
        /// New display title.
        title: String,
    },
    /// Archive a workspace (tears down worktree when last active agent/workspace archives).
    Archive {
        /// Workspace ID to archive.
        workspace_id: String,
    },
    /// Unarchive a workspace.
    Unarchive {
        /// Workspace ID to restore.
        workspace_id: String,
    },
    /// Sync or move changes bidirectionally between a Git worktree and local checkout.
    Handoff {
        workspace_id: String,
        /// Transfer changes from a worktree back to the local checkout.
        #[arg(long = "to-local", conflicts_with = "to_worktree")]
        to_local: bool,
        /// Transfer local uncommitted changes into a new or existing worktree.
        #[arg(long = "to-worktree", conflicts_with = "to_local")]
        to_worktree: bool,
        /// Copy/apply changes while keeping the source working tree intact (default).
        #[arg(long, conflicts_with = "move_changes")]
        apply: bool,
        /// Apply changes and cleanly reset uncommitted source changes after verified success.
        #[arg(long = "move", conflicts_with = "apply")]
        move_changes: bool,
        /// Preview diff statistics and conflicts without modifying any files on disk.
        #[arg(long = "dry-run")]
        dry_run: bool,
        /// Optional branch name when creating a new worktree (`--to-worktree`).
        #[arg(long)]
        branch: Option<String>,
        /// Optional explicit target workspace ID.
        #[arg(long = "target-workspace-id")]
        target_workspace_id: Option<String>,
        /// Only include uncommitted working-tree changes (exclude worktree commits).
        #[arg(long = "no-commits")]
        no_commits: bool,
        /// Fall back to `git apply --3way` conflict markers when clean apply has conflicts.
        #[arg(long = "allow-three-way-conflicts")]
        allow_three_way_conflicts: bool,
    },
}

#[derive(Subcommand)]
pub enum ScriptAction {
    /// List configured scripts and services (`orbit.json` / `paseo.json`) for a workspace.
    Ls {
        /// Workspace ID to inspect.
        workspace_id: String,
    },
    /// Start a configured workspace script or dev service.
    Start {
        /// Workspace ID owning the script.
        workspace_id: String,
        /// Script or service name from `orbit.json` / `paseo.json`.
        name: String,
    },
    /// Stop a running workspace script or dev service.
    Stop {
        /// Workspace ID owning the script.
        workspace_id: String,
        /// Script or service name to stop.
        name: String,
    },
}

#[derive(Subcommand)]
pub enum TerminalAction {
    /// List active detached PTY terminals.
    Ls,
    /// Create a detached PTY terminal.
    Create {
        /// Initial working directory (defaults to current working directory).
        #[arg(long)]
        cwd: Option<String>,
        /// Optional display title for the terminal.
        #[arg(long)]
        title: Option<String>,
        /// Terminal width in columns.
        #[arg(long, default_value_t = 120)]
        cols: u16,
        /// Terminal height in rows.
        #[arg(long, default_value_t = 36)]
        rows: u16,
    },
    /// Capture rendered plain text from a detached PTY terminal.
    Capture {
        /// Terminal ID to capture.
        terminal_id: String,
        /// Maximum number of trailing lines to return.
        #[arg(long)]
        lines: Option<u32>,
    },
    /// Send text or named keys (Enter, Ctrl+C, etc.) to a PTY terminal.
    SendKeys {
        /// Terminal ID to receive input.
        terminal_id: String,
        /// Literal text to write to the terminal.
        #[arg(long)]
        text: Option<String>,
        /// Named key sequence (repeatable, e.g. `--key Enter`, `--key Ctrl+C`).
        #[arg(long = "key")]
        keys: Vec<String>,
    },
    /// Kill a detached PTY terminal.
    Kill {
        /// Terminal ID to terminate.
        terminal_id: String,
    },
}

#[derive(Subcommand)]
pub enum ScheduleAction {
    /// List Cron schedules.
    Ls {
        /// Include completed and expired schedules.
        #[arg(short = 'a', long)]
        all: bool,
    },
    /// Create a recurring Cron schedule that spawns a fresh agent run.
    Create {
        /// Human-readable schedule name.
        name: String,
        /// Standard 5-field cron expression (e.g. `0 9 * * 1-5`).
        #[arg(long)]
        cron: String,
        /// Optional IANA timezone (e.g. `America/Los_Angeles`; defaults to UTC).
        #[arg(long)]
        timezone: Option<String>,
        /// Working directory for each scheduled agent run.
        #[arg(long)]
        cwd: String,
        /// Prompt sent to each scheduled agent run.
        #[arg(long)]
        prompt: String,
        /// Coding agent provider to spawn.
        #[arg(short, long, value_enum, default_value = "claude-code")]
        provider: CliProvider,
        /// Optional provider model override.
        #[arg(long)]
        model: Option<String>,
        /// Optional saved Agent Profile ID or name.
        #[arg(long)]
        profile: Option<String>,
        /// Permission mode override (inherits calling session / host default permission mode when omitted).
        #[arg(short, long, value_enum)]
        mode: Option<CliMode>,
        /// Run each scheduled execution in a fresh isolated git worktree.
        #[arg(long)]
        worktree: bool,
        /// Keep the spawned agent unarchived after each run finishes.
        #[arg(long)]
        no_archive_on_finish: bool,
        /// Optional cap on total executions before completing automatically.
        #[arg(long)]
        max_runs: Option<u32>,
        /// Optional scoped mesh ID to bind scheduled runs to.
        #[arg(long)]
        mesh_id: Option<String>,
    },
    /// Inspect a schedule and its recent runs.
    Inspect {
        /// Schedule ID to inspect.
        schedule_id: String,
    },
    /// Update a schedule.
    Update {
        /// Schedule ID to update.
        schedule_id: String,
        /// Updated display name.
        #[arg(long)]
        name: Option<String>,
        /// Updated 5-field cron expression.
        #[arg(long)]
        cron: Option<String>,
        /// Updated IANA timezone.
        #[arg(long)]
        timezone: Option<String>,
        /// Updated prompt template.
        #[arg(long)]
        prompt: Option<String>,
        /// Updated maximum number of runs.
        #[arg(long)]
        max_runs: Option<u32>,
    },
    /// Pause an active schedule.
    Pause {
        /// Schedule ID to pause.
        schedule_id: String,
    },
    /// Resume a paused schedule.
    Resume {
        /// Schedule ID to resume.
        schedule_id: String,
    },
    /// Trigger an immediate one-off run of a schedule.
    RunOnce {
        /// Schedule ID to execute immediately.
        schedule_id: String,
    },
    /// Show recent execution logs for a schedule.
    Logs {
        /// Schedule ID to inspect.
        schedule_id: String,
        /// Maximum number of recent runs to display.
        #[arg(long, default_value_t = 20)]
        limit: u32,
    },
    /// Delete a schedule.
    Delete {
        /// Schedule ID to delete.
        schedule_id: String,
    },
}

#[derive(Subcommand)]
pub enum HeartbeatAction {
    /// List active heartbeats attached to long-lived agents.
    Ls {
        /// Include completed and expired heartbeats.
        #[arg(short = 'a', long)]
        all: bool,
    },
    /// Attach a periodic heartbeat wakeup to an existing agent.
    Create {
        /// Existing agent ID to wake periodically.
        agent_id: String,
        /// Standard 5-field cron expression for wakeup cadence.
        #[arg(long)]
        cron: String,
        /// Wakeup prompt delivered to the agent.
        #[arg(long)]
        prompt: String,
        /// Optional display name for the heartbeat.
        #[arg(long)]
        name: Option<String>,
        /// Optional cap on total wakeup runs.
        #[arg(long)]
        max_runs: Option<u32>,
    },
    /// Delete a heartbeat.
    Delete {
        /// Heartbeat schedule ID to delete.
        schedule_id: String,
    },
}

#[derive(Subcommand)]
pub enum ProfileAction {
    /// List Agent Profiles on the daemon.
    Ls,
    /// Create or update an Agent Profile.
    Create {
        /// Human-friendly profile display name.
        name: String,
        /// Coding agent provider used by this profile.
        #[arg(short, long, value_enum)]
        provider: CliProvider,
        /// Optional explicit profile ID (auto-generated if omitted).
        #[arg(long)]
        id: Option<String>,
        /// Optional default model ID for agents using this profile.
        #[arg(long)]
        model: Option<String>,
        /// Optional reasoning effort level.
        #[arg(long, value_enum)]
        effort: Option<CliEffort>,
        /// Enable Fast output mode by default for agents using this profile.
        #[arg(long)]
        fast: bool,
        /// Default permission mode for agents using this profile (inherits host default when omitted).
        #[arg(short, long, value_enum)]
        mode: Option<CliMode>,
        /// Guidance describing when orchestrators should pick this profile.
        #[arg(long, default_value = "")]
        when_to_use: String,
        /// Extra system prompt instructions appended to sessions using this profile.
        #[arg(long)]
        system_prompt: Option<String>,
        /// MCP tool name to hide and block for this profile (repeatable).
        #[arg(long = "disable-tool")]
        disabled_tools: Vec<String>,
        /// Disable Orbit MCP orchestration tools entirely for this profile.
        #[arg(long)]
        disable_mcp: bool,
    },
    /// Delete an Agent Profile.
    Delete {
        /// Profile ID to delete.
        profile_id: String,
    },
}

#[derive(Subcommand)]
pub enum HostAction {
    /// List Daemon-to-Daemon Connected Hosts registered on this daemon.
    Ls {
        /// Optional mesh ID filter.
        #[arg(long)]
        mesh_id: Option<String>,
    },
    /// Register a remote Orbit Daemon via its `orbit://pair/...` URI for cross-host orchestration.
    Add {
        /// Target host `orbit://pair/...` pairing URI.
        pairing_uri: String,
        /// Optional friendly label for the peer host.
        #[arg(long)]
        label: Option<String>,
        /// Optional mesh ID to scope this peer registration to.
        #[arg(long)]
        mesh_id: Option<String>,
    },
    /// Enable a connected host registration.
    Enable {
        /// Connected host registration ID.
        registration_id: String,
    },
    /// Disable a connected host registration.
    Disable {
        /// Connected host registration ID.
        registration_id: String,
    },
    /// Remove a connected host registration.
    Remove {
        /// Connected host registration ID.
        registration_id: String,
    },
    /// List active/revoked Scoped Mesh Tokens issued by this daemon.
    Tokens {
        /// Optional mesh ID filter.
        #[arg(long)]
        mesh_id: Option<String>,
    },
    /// Revoke Scoped Mesh Token(s) immediately by token ID, mesh ID, or peer host ID.
    RevokeToken {
        /// Specific scoped mesh token ID to revoke.
        #[arg(long)]
        token_id: Option<String>,
        /// Revoke all tokens belonging to this mesh ID.
        #[arg(long)]
        mesh_id: Option<String>,
        /// Revoke all tokens issued to this peer host ID.
        #[arg(long)]
        peer_host_id: Option<String>,
    },
}

#[derive(Subcommand)]
pub enum PermitAction {
    /// List pending permission requests across agents.
    Ls {
        /// Filter pending permissions to a specific agent ID.
        #[arg(long)]
        agent: Option<String>,
    },
    /// Approve a pending permission request.
    Allow {
        /// Agent ID awaiting permission.
        agent_id: String,
        /// Permission request ID.
        request_id: String,
        /// Approval decision (`allow` or `allow_always`).
        #[arg(long, default_value = "allow")]
        decision: String,
    },
    /// Deny a pending permission request.
    Deny {
        /// Agent ID awaiting permission.
        agent_id: String,
        /// Permission request ID.
        request_id: String,
    },
}

#[derive(Subcommand)]
pub enum ConfigAction {
    /// Show the daemon's current Orchestration configuration.
    Get,
    /// Update the daemon's Orchestration configuration.
    Set {
        /// Enable or disable automatic Orbit MCP injection into launched agents.
        #[arg(long)]
        mcp_inject: Option<bool>,
        /// Enable or disable automatic idle shim cleanup.
        #[arg(long)]
        idle_cleanup: Option<bool>,
        /// Idle cleanup timeout in seconds.
        #[arg(long)]
        idle_timeout: Option<u64>,
        /// Resume persisted agents automatically on daemon startup.
        #[arg(long)]
        resume_on_startup: Option<bool>,
        /// Keep the host awake while agents are actively running.
        #[arg(long)]
        keep_awake: Option<bool>,
        /// Maximum simultaneously active managed subagents on this host (`0` = unlimited, default 8).
        #[arg(long)]
        max_concurrent_subagents: Option<u32>,
        /// Maximum nested subagent spawn depth on this host (`0` = unlimited, default 4).
        #[arg(long)]
        max_subagent_depth: Option<u32>,
    },
}

#[derive(Subcommand)]
pub enum SkillAction {
    /// List bundled Orbit orchestration skills and their installation state.
    Ls,
    /// Install/sync selected orchestration skills (`orbit`, `orbit-handoff`, `orbit-committee`, `orbit-advisor`).
    Sync {
        /// Specific bundled skill ID(s) to sync (omit to sync all).
        #[arg(value_name = "SKILL_ID")]
        skill_ids: Vec<String>,
    },
}

async fn rpc(
    client: &OrbitClient,
    req_id: Uuid,
    msg: WireMessage,
    timeout_secs: u64,
) -> anyhow::Result<WireMessage> {
    client
        .rpc(req_id, msg, Duration::from_secs(timeout_secs))
        .await
}

pub async fn cmd_wait(
    home_dir: &Path,
    server: &str,
    via_relay: bool,
    json_mode: bool,
    agent_id: &str,
    timeout_secs: u64,
) -> anyhow::Result<()> {
    let client = OrbitClient::connect(home_dir, server, via_relay).await?;
    let mut rx = client.subscribe();

    // Check current status first
    let req_id = Uuid::new_v4();
    let resp = rpc(
        &client,
        req_id,
        WireMessage::ListAgents {
            request_id: req_id,
            workspace_id: None,
            include_archived: true,
            include_background: true,
            parent_agent_id: None,
        },
        15,
    )
    .await?;
    let mut current = if let WireMessage::AgentsSnapshot { agents, .. } = resp {
        agents
            .into_iter()
            .find(|a| a.agent_id == agent_id)
            .ok_or_else(|| anyhow::anyhow!("agent `{agent_id}` not found"))?
    } else {
        anyhow::bail!("unexpected response")
    };

    let is_terminal = |s: &AgentStatus| {
        matches!(
            s,
            AgentStatus::Error { .. }
                | AgentStatus::Closed
                | AgentStatus::AwaitingPermission { .. }
        )
    };

    let fetch_timeline_tail = |c: OrbitClient, aid: String, limit: u32| async move {
        let tl_req = Uuid::new_v4();
        match rpc(
            &c,
            tl_req,
            WireMessage::SubscribeTimeline {
                request_id: tl_req,
                agent_id: aid,
                since_seq: 0,
                tail_limit: Some(limit),
            },
            15,
        )
        .await
        {
            Ok(WireMessage::TimelineCatchup {
                events,
                has_older_history,
                ..
            }) => (events, has_older_history),
            _ => (Vec::new(), false),
        }
    };

    let has_pending_prompt = |events: &[orbit_protocol::TimelineEvent]| -> bool {
        let last_prompt_seq = events.iter().rev().find_map(|e| match &e.payload {
            TimelinePayload::UserPrompt { .. } | TimelinePayload::AgentMessage { .. } => {
                Some(e.seq)
            }
            _ => None,
        });
        let last_reply_seq = events.iter().rev().find_map(|e| match &e.payload {
            TimelinePayload::AssistantMessage {
                streaming: false, ..
            } => Some(e.seq),
            _ => None,
        });
        match (last_prompt_seq, last_reply_seq) {
            (Some(p), Some(r)) => p > r,
            (Some(_), None) => true,
            _ => false,
        }
    };

    let mut settled = if is_terminal(&current.status) {
        true
    } else if matches!(current.status, AgentStatus::Idle) {
        let (events, _) = fetch_timeline_tail(client.clone(), agent_id.to_string(), 20).await;
        !has_pending_prompt(&events)
    } else {
        false
    };

    if !settled {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(timeout_secs);
        let mut saw_running = matches!(
            current.status,
            AgentStatus::Running { .. }
                | AgentStatus::AutonomousWakeup { .. }
                | AgentStatus::Waiting { .. }
        );
        loop {
            let now = tokio::time::Instant::now();
            if now >= deadline {
                anyhow::bail!("timed out waiting for agent `{agent_id}` after {timeout_secs}s");
            }
            let wait_res = tokio::time::timeout(deadline - now, rx.recv()).await;
            match wait_res {
                Ok(Ok(ClientInboundEvent::Wire(WireMessage::AgentUpdated { agent })))
                    if agent.agent_id == agent_id =>
                {
                    current = *agent;
                    if matches!(
                        current.status,
                        AgentStatus::Running { .. }
                            | AgentStatus::AutonomousWakeup { .. }
                            | AgentStatus::Waiting { .. }
                    ) {
                        saw_running = true;
                    } else if is_terminal(&current.status) {
                        settled = true;
                        break;
                    } else if matches!(current.status, AgentStatus::Idle) {
                        if saw_running {
                            settled = true;
                            break;
                        }
                        let (events, _) =
                            fetch_timeline_tail(client.clone(), agent_id.to_string(), 20).await;
                        if !has_pending_prompt(&events) {
                            settled = true;
                            break;
                        }
                    }
                }
                Ok(Ok(ClientInboundEvent::Disconnected)) => {
                    anyhow::bail!("disconnected from Orbit Daemon while waiting");
                }
                Err(_) => {
                    anyhow::bail!("timed out waiting for agent `{agent_id}` after {timeout_secs}s");
                }
                _ => {}
            }
        }
    }
    let _ = settled;

    // Grab last assistant message from the recent tail (avoid downloading seq 0..N!)
    let (mut events, has_older) =
        fetch_timeline_tail(client.clone(), agent_id.to_string(), 20).await;
    let find_last_msg = |evs: &[orbit_protocol::TimelineEvent]| {
        evs.iter().rev().find_map(|e| {
            if let TimelinePayload::AssistantMessage { text, .. } = &e.payload {
                Some(text.clone())
            } else {
                None
            }
        })
    };
    let mut last_message = find_last_msg(&events);
    if last_message.is_none() && has_older {
        let (wider, _) = fetch_timeline_tail(client.clone(), agent_id.to_string(), 100).await;
        events = wider;
        last_message = find_last_msg(&events);
    }

    let val = json!({
        "agent": current,
        "last_message": last_message,
    });
    let human = format!(
        "{} | status: {} | title: {}\n{}",
        current.agent_id,
        format_status(&current.status),
        current.title,
        last_message.as_deref().unwrap_or("")
    );
    print_out(json_mode, &val, &human)?;
    Ok(())
}

pub async fn cmd_inspect(
    home_dir: &Path,
    server: &str,
    via_relay: bool,
    json_mode: bool,
    agent_id: &str,
) -> anyhow::Result<()> {
    let client = OrbitClient::connect(home_dir, server, via_relay).await?;
    let list_req = Uuid::new_v4();
    let perm_req = Uuid::new_v4();
    let sub_req = Uuid::new_v4();
    let tl_req = Uuid::new_v4();

    // Parallelize all 4 independent read RPCs in 1 RTT and fetch only the tail 20 timeline events!
    let (agents_res, perms_res, subagents_res, events_res) = tokio::join!(
        rpc(
            &client,
            list_req,
            WireMessage::ListAgents {
                request_id: list_req,
                workspace_id: None,
                include_archived: true,
                include_background: true,
                parent_agent_id: None,
            },
            15,
        ),
        rpc(
            &client,
            perm_req,
            WireMessage::ListPendingPermissions {
                request_id: perm_req,
                agent_id: Some(agent_id.to_string()),
            },
            10,
        ),
        rpc(
            &client,
            sub_req,
            WireMessage::ListProviderSubagents {
                request_id: sub_req,
                parent_agent_id: agent_id.to_string(),
            },
            10,
        ),
        rpc(
            &client,
            tl_req,
            WireMessage::SubscribeTimeline {
                request_id: tl_req,
                agent_id: agent_id.to_string(),
                since_seq: 0,
                tail_limit: Some(20),
            },
            15,
        ),
    );

    let agent = if let WireMessage::AgentsSnapshot { agents, .. } = agents_res? {
        agents
            .into_iter()
            .find(|a| a.agent_id == agent_id)
            .ok_or_else(|| anyhow::anyhow!("agent `{agent_id}` not found"))?
    } else {
        anyhow::bail!("unexpected response")
    };

    let perms = match perms_res {
        Ok(WireMessage::PendingPermissionsSnapshot { permissions, .. }) => permissions,
        _ => Vec::new(),
    };
    let subagents = match subagents_res {
        Ok(WireMessage::ProviderSubagentsSnapshot { subagents, .. }) => subagents,
        _ => Vec::new(),
    };
    let events = match events_res {
        Ok(WireMessage::TimelineCatchup { events, .. }) => events,
        _ => Vec::new(),
    };

    if json_mode {
        println!(
            "{}",
            serde_json::to_string_pretty(&json!({
                "agent": agent,
                "pending_permissions": perms,
                "provider_subagents": subagents,
                "recent_events": events.iter().rev().take(20).rev().collect::<Vec<_>>(),
            }))?
        );
    } else {
        println!("Agent ID   : {}", agent.agent_id);
        println!("Title      : {}", agent.title);
        println!(
            "Provider   : {} (model: {})",
            agent.provider.display_name(),
            format_opt_str(agent.model.as_deref())
        );
        println!("Status     : {}", format_status(&agent.status));
        println!("Workspace  : {} ({})", agent.workspace_id, agent.cwd);
        match (
            agent.parent_agent_id.as_deref(),
            agent.parent_host_id.as_deref(),
        ) {
            (Some(pid), Some(hid)) => println!("Parent     : {pid} (host: {hid})"),
            (Some(pid), None) => println!("Parent     : {pid}"),
            (None, _) => println!("Parent     : -"),
        }
        println!(
            "Profile    : {}",
            format_opt_str(agent.profile_id.as_deref())
        );
        println!(
            "Archived   : {}",
            agent
                .archived_at
                .map(|t| t.to_rfc3339())
                .unwrap_or_else(|| "-".to_string())
        );
        println!("Attention  : {}", format_attention(agent.attention));
        if !perms.is_empty() {
            println!("Pending Permissions: {}", perms.len());
            for p in &perms {
                println!("  - [{}] {}", p.request_id, p.title);
            }
        }
        if !subagents.is_empty() {
            println!("Provider Subagents: {}", subagents.len());
            for s in &subagents {
                println!("  - [{}] {} ({:?})", s.subagent_id, s.title, s.status);
            }
        }
        if !events.is_empty() {
            println!("\nRecent Timeline:");
            for ev in events.iter().rev().take(10).rev() {
                print_timeline_payload(ev.seq, &ev.payload);
            }
        }
    }
    Ok(())
}

pub async fn cmd_workspace(
    home_dir: &Path,
    server: &str,
    via_relay: bool,
    json_mode: bool,
    action: WorkspaceAction,
) -> anyhow::Result<()> {
    let client = OrbitClient::connect(home_dir, server, via_relay).await?;
    match action {
        WorkspaceAction::Ls {
            all,
            include_background,
        } => {
            let req_id = Uuid::new_v4();
            let resp = rpc(
                &client,
                req_id,
                WireMessage::ListWorkspaces {
                    request_id: req_id,
                    include_archived: all,
                    include_background,
                },
                15,
            )
            .await?;
            if let WireMessage::WorkspacesSnapshot { workspaces, .. } = resp {
                if json_mode {
                    println!("{}", serde_json::to_string_pretty(&workspaces)?);
                } else if workspaces.is_empty() {
                    println!("No workspaces found.");
                } else {
                    for w in workspaces {
                        println!(
                            "{:<36} | {:<8} | {:<18} | {}",
                            w.workspace_id,
                            if w.is_worktree { "worktree" } else { "local" },
                            w.git_branch.as_deref().unwrap_or("-"),
                            w.cwd
                        );
                    }
                }
            }
        }
        WorkspaceAction::Create {
            source_cwd,
            title,
            worktree,
            mode,
            branch,
            base_ref,
            pr,
        } => {
            let req_id = Uuid::new_v4();
            let isolation = if worktree || branch.is_some() || pr.is_some() {
                WorkspaceIsolation::Worktree
            } else {
                WorkspaceIsolation::Local
            };
            let resp = rpc(
                &client,
                req_id,
                WireMessage::CreateWorkspace(Box::new(orbit_protocol::CreateWorkspaceRequest {
                    request_id: req_id,
                    source_cwd,
                    title,
                    worktree_branch: branch,
                    base_ref,
                    isolation,
                    worktree_mode: mode.into(),
                    pr_number: pr,
                    parent_workspace_id: None,
                    background: false,
                    idempotency_key: None,
                    is_curated: Some(true),
                    mission_goal: None,
                    project_root: None,
                })),
                60,
            )
            .await?;
            if let WireMessage::WorkspaceCreated { workspace, .. } = resp {
                print_out(
                    json_mode,
                    &serde_json::to_value(&workspace)?,
                    &format!(
                        "[✓] Workspace `{}` -> {} (branch: {})",
                        workspace.workspace_id,
                        workspace.cwd,
                        workspace.git_branch.as_deref().unwrap_or("-")
                    ),
                )?;
            }
        }
        WorkspaceAction::Rename {
            workspace_id,
            title,
        } => {
            let req_id = Uuid::new_v4();
            rpc(
                &client,
                req_id,
                WireMessage::RenameWorkspace {
                    request_id: req_id,
                    workspace_id: workspace_id.clone(),
                    title: title.clone(),
                },
                15,
            )
            .await?;
            print_out(
                json_mode,
                &json!({ "ok": true, "workspace_id": workspace_id, "title": title }),
                &format!("[✓] Renamed `{workspace_id}` to `{title}`"),
            )?;
        }
        WorkspaceAction::Archive { workspace_id } => {
            let req_id = Uuid::new_v4();
            rpc(
                &client,
                req_id,
                WireMessage::ArchiveWorkspace {
                    request_id: req_id,
                    workspace_id: workspace_id.clone(),
                    keep_agents_unclassified: false,
                },
                60,
            )
            .await?;
            print_out(
                json_mode,
                &json!({ "ok": true, "workspace_id": workspace_id }),
                &format!("[✓] Archived workspace `{workspace_id}`"),
            )?;
        }
        WorkspaceAction::Unarchive { workspace_id } => {
            let req_id = Uuid::new_v4();
            rpc(
                &client,
                req_id,
                WireMessage::UnarchiveWorkspace {
                    request_id: req_id,
                    workspace_id: workspace_id.clone(),
                },
                15,
            )
            .await?;
            print_out(
                json_mode,
                &json!({ "ok": true, "workspace_id": workspace_id }),
                &format!("[✓] Unarchived workspace `{workspace_id}`"),
            )?;
        }
        WorkspaceAction::Handoff {
            workspace_id,
            to_local,
            to_worktree,
            apply: _,
            move_changes,
            dry_run,
            branch,
            target_workspace_id,
            no_commits,
            allow_three_way_conflicts,
        } => {
            let direction = match (to_local, to_worktree) {
                (true, false) => WorktreeHandoffDirection::WorktreeToLocal,
                (false, true) => WorktreeHandoffDirection::LocalToWorktree,
                _ => anyhow::bail!(
                    "specify exactly one direction flag: `--to-local` or `--to-worktree`"
                ),
            };
            let mode = if move_changes {
                WorktreeHandoffMode::Move
            } else {
                WorktreeHandoffMode::Apply
            };
            let include_committed =
                !no_commits && direction == WorktreeHandoffDirection::WorktreeToLocal;

            if dry_run {
                let req_id = Uuid::new_v4();
                let resp = rpc(
                    &client,
                    req_id,
                    WireMessage::PreviewWorktreeHandoff {
                        request_id: req_id,
                        workspace_id,
                        source_agent_id: None,
                        direction,
                        target_workspace_id,
                        include_committed,
                    },
                    30,
                )
                .await?;
                if let WireMessage::WorktreeHandoffPreviewResult { preview, .. } = resp {
                    if json_mode {
                        println!("{}", serde_json::to_string_pretty(&preview)?);
                    } else {
                        let src_label = preview
                            .source_branch
                            .as_deref()
                            .unwrap_or(&preview.source_cwd);
                        let tgt_label = preview
                            .target_branch
                            .as_deref()
                            .unwrap_or(&preview.target_cwd);
                        println!(
                            "Handoff Preview: {} -> {} ({} file(s), +{} / -{})",
                            src_label,
                            tgt_label,
                            preview.files.len(),
                            preview.total_insertions,
                            preview.total_deletions
                        );
                        if preview.commit_count > 0 {
                            println!("  Commits ahead: {}", preview.commit_count);
                        }
                        for f in &preview.files {
                            let marker = if f.has_conflict { " [CONFLICT]" } else { "" };
                            println!(
                                "  {:<2} {} (+{} / -{}){}",
                                f.status, f.path, f.insertions, f.deletions, marker
                            );
                        }
                        if let Some(ref w) = preview.warning {
                            println!("  Warning: {w}");
                        }
                        println!(
                            "  Status: {}",
                            if preview.can_apply_cleanly {
                                "clean"
                            } else {
                                "conflicts detected"
                            }
                        );
                    }
                }
            } else {
                let req_id = Uuid::new_v4();
                let resp = rpc(
                    &client,
                    req_id,
                    WireMessage::ExecuteWorktreeHandoff {
                        request_id: req_id,
                        workspace_id,
                        source_agent_id: None,
                        direction,
                        mode,
                        target_workspace_id,
                        include_committed,
                        branch,
                        allow_three_way_conflicts,
                    },
                    60,
                )
                .await?;
                if let WireMessage::WorktreeHandoffExecuted { outcome, .. } = resp {
                    let mut human = format!("[✓] {}", outcome.summary);
                    if let Some(ref backup) = outcome.backup_ref {
                        human.push_str(&format!("\n    Backup ref: {backup}"));
                    }
                    if let Some(ref ws) = outcome.target_workspace {
                        human.push_str(&format!(
                            "\n    Target workspace: {} ({})",
                            ws.workspace_id, ws.cwd
                        ));
                    }
                    if outcome.had_conflicts && !outcome.conflict_files.is_empty() {
                        human.push_str(&format!(
                            "\n    Conflicts: {}",
                            outcome.conflict_files.join(", ")
                        ));
                    }
                    print_out(json_mode, &serde_json::to_value(&outcome)?, &human)?;
                }
            }
        }
    }
    Ok(())
}

pub async fn cmd_script(
    home_dir: &Path,
    server: &str,
    via_relay: bool,
    json_mode: bool,
    action: ScriptAction,
) -> anyhow::Result<()> {
    let client = OrbitClient::connect(home_dir, server, via_relay).await?;
    match action {
        ScriptAction::Ls { workspace_id } => {
            let req_id = Uuid::new_v4();
            let resp = rpc(
                &client,
                req_id,
                WireMessage::ListWorkspaceScripts {
                    request_id: req_id,
                    workspace_id,
                },
                15,
            )
            .await?;
            if let WireMessage::WorkspaceScriptsSnapshot { scripts, .. } = resp {
                if json_mode {
                    println!("{}", serde_json::to_string_pretty(&scripts)?);
                } else if scripts.is_empty() {
                    println!("No scripts configured in orbit.json / paseo.json.");
                } else {
                    for s in scripts {
                        println!(
                            "{:<20} | {:<8} | {:<8} | {} {}",
                            s.name,
                            format!("{:?}", s.kind),
                            format!("{:?}", s.status),
                            s.command,
                            s.proxy_url.as_deref().unwrap_or("")
                        );
                    }
                }
            }
        }
        ScriptAction::Start { workspace_id, name } => {
            let req_id = Uuid::new_v4();
            rpc(
                &client,
                req_id,
                WireMessage::StartWorkspaceScript {
                    request_id: req_id,
                    workspace_id: workspace_id.clone(),
                    script_name: name.clone(),
                },
                20,
            )
            .await?;
            print_out(
                json_mode,
                &json!({ "ok": true, "workspace_id": workspace_id, "script": name }),
                &format!("[✓] Started script `{name}`"),
            )?;
        }
        ScriptAction::Stop { workspace_id, name } => {
            let req_id = Uuid::new_v4();
            rpc(
                &client,
                req_id,
                WireMessage::StopWorkspaceScript {
                    request_id: req_id,
                    workspace_id: workspace_id.clone(),
                    script_name: name.clone(),
                },
                20,
            )
            .await?;
            print_out(
                json_mode,
                &json!({ "ok": true, "workspace_id": workspace_id, "script": name }),
                &format!("[✓] Stopped script `{name}`"),
            )?;
        }
    }
    Ok(())
}

pub async fn cmd_terminal(
    home_dir: &Path,
    server: &str,
    via_relay: bool,
    json_mode: bool,
    action: TerminalAction,
) -> anyhow::Result<()> {
    let client = OrbitClient::connect(home_dir, server, via_relay).await?;
    match action {
        TerminalAction::Ls => {
            let req_id = Uuid::new_v4();
            let resp = rpc(
                &client,
                req_id,
                WireMessage::ListTerminals { request_id: req_id },
                15,
            )
            .await?;
            if let WireMessage::TerminalsSnapshot { terminals, .. } = resp {
                if json_mode {
                    println!("{}", serde_json::to_string_pretty(&terminals)?);
                } else if terminals.is_empty() {
                    println!("No active terminals.");
                } else {
                    for t in terminals {
                        println!("{:<36} | {:<18} | {}", t.terminal_id, t.title, t.cwd);
                    }
                }
            }
        }
        TerminalAction::Create {
            cwd,
            title,
            cols,
            rows,
        } => {
            let target_cwd = cwd.unwrap_or_else(|| {
                std::env::current_dir()
                    .map(|p| p.to_string_lossy().to_string())
                    .unwrap_or_else(|_| ".".into())
            });
            let req_id = Uuid::new_v4();
            let resp = rpc(
                &client,
                req_id,
                WireMessage::CreateTerminal {
                    request_id: req_id,
                    cwd: target_cwd,
                    title,
                    cols,
                    rows,
                    slot: None,
                },
                15,
            )
            .await?;
            if let WireMessage::TerminalAttached { terminal, .. } = resp {
                print_out(
                    json_mode,
                    &serde_json::to_value(&terminal)?,
                    &format!(
                        "[✓] Created terminal `{}` in {}",
                        terminal.terminal_id, terminal.cwd
                    ),
                )?;
            }
        }
        TerminalAction::Capture { terminal_id, lines } => {
            let req_id = Uuid::new_v4();
            let resp = rpc(
                &client,
                req_id,
                WireMessage::CaptureTerminal {
                    request_id: req_id,
                    terminal_id,
                    lines,
                },
                15,
            )
            .await?;
            if let WireMessage::TerminalCaptured { text, .. } = resp {
                print_out(json_mode, &json!({ "text": text }), &text)?;
            }
        }
        TerminalAction::SendKeys {
            terminal_id,
            text,
            keys,
        } => {
            let req_id = Uuid::new_v4();
            rpc(
                &client,
                req_id,
                WireMessage::SendTerminalKeys {
                    request_id: req_id,
                    terminal_id: terminal_id.clone(),
                    text,
                    keys,
                },
                15,
            )
            .await?;
            print_out(
                json_mode,
                &json!({ "ok": true, "terminal_id": terminal_id }),
                &format!("[✓] Sent keys to `{terminal_id}`"),
            )?;
        }
        TerminalAction::Kill { terminal_id } => {
            let req_id = Uuid::new_v4();
            rpc(
                &client,
                req_id,
                WireMessage::KillTerminal {
                    request_id: req_id,
                    terminal_id: terminal_id.clone(),
                },
                15,
            )
            .await?;
            print_out(
                json_mode,
                &json!({ "ok": true, "terminal_id": terminal_id }),
                &format!("[✓] Killed terminal `{terminal_id}`"),
            )?;
        }
    }
    Ok(())
}

pub async fn cmd_schedule(
    home_dir: &Path,
    server: &str,
    via_relay: bool,
    json_mode: bool,
    action: ScheduleAction,
) -> anyhow::Result<()> {
    let client = OrbitClient::connect(home_dir, server, via_relay).await?;
    match action {
        ScheduleAction::Ls { all } => {
            let req_id = Uuid::new_v4();
            let resp = rpc(
                &client,
                req_id,
                WireMessage::ListSchedules {
                    request_id: req_id,
                    include_completed: all,
                },
                15,
            )
            .await?;
            if let WireMessage::SchedulesSnapshot { schedules, .. } = resp {
                let items: Vec<_> = schedules
                    .into_iter()
                    .filter(|s| s.kind == ScheduleKind::Schedule)
                    .collect();
                if json_mode {
                    println!("{}", serde_json::to_string_pretty(&items)?);
                } else if items.is_empty() {
                    println!("No schedules configured.");
                } else {
                    for s in items {
                        println!(
                            "{:<14} | {:<10} | {:<16} | runs:{} | {}",
                            s.schedule_id,
                            format!("{:?}", s.status),
                            s.cron_expr,
                            s.run_count,
                            s.name
                        );
                    }
                }
            }
        }
        ScheduleAction::Create {
            name,
            cron,
            timezone,
            cwd,
            prompt,
            provider,
            model,
            profile,
            mode,
            worktree,
            no_archive_on_finish,
            max_runs,
            mesh_id,
        } => {
            let env_caller = resolve_cli_caller_context(home_dir, server).agent_id;
            let effective_mode =
                resolve_cli_session_mode(&client, mode, profile.as_deref(), env_caller.as_deref())
                    .await?;
            ensure_exact_default_mode_supported(
                &client,
                &effective_mode,
                profile.is_some(),
                "on scheduled agents",
            )?;
            let req_id = Uuid::new_v4();
            let target = ScheduleTarget::NewAgent(ScheduleNewAgentConfig {
                cwd,
                workspace_id: None,
                provider: provider.into(),
                acp_agent_id: None,
                model,
                effort: None,
                fast_mode: false,
                profile_id: profile,
                mode: effective_mode,
                mode_exact: true,
                worktree,
                base_ref: None,
                background: false,
                archive_on_finish: !no_archive_on_finish,
            });
            let resp = rpc(
                &client,
                req_id,
                WireMessage::CreateSchedule(Box::new(orbit_protocol::CreateScheduleRequest {
                    request_id: req_id,
                    name,
                    cron_expr: cron,
                    timezone,
                    prompt,
                    target,
                    max_runs,
                    expires_at: None,
                    created_by_agent: env_caller,
                    mesh_scope: mesh_id
                        .as_deref()
                        .and_then(|m| MeshScope::new(m, Vec::<String>::new())),
                })),
                15,
            )
            .await?;
            if let WireMessage::ScheduleCreated { schedule, .. } = resp {
                let next_run = schedule
                    .next_run_at
                    .map(|t| t.to_rfc3339())
                    .unwrap_or_else(|| "-".to_string());
                print_out(
                    json_mode,
                    &serde_json::to_value(&schedule)?,
                    &format!(
                        "[✓] Created schedule `{}` ({}) -> next run {next_run}",
                        schedule.schedule_id, schedule.cron_expr
                    ),
                )?;
            }
        }
        ScheduleAction::Inspect { schedule_id } => {
            let req_id = Uuid::new_v4();
            let resp = rpc(
                &client,
                req_id,
                WireMessage::ListSchedules {
                    request_id: req_id,
                    include_completed: true,
                },
                15,
            )
            .await?;
            let sched = if let WireMessage::SchedulesSnapshot { schedules, .. } = resp {
                schedules
                    .into_iter()
                    .find(|s| s.schedule_id == schedule_id)
                    .ok_or_else(|| anyhow::anyhow!("schedule `{schedule_id}` not found"))?
            } else {
                anyhow::bail!("unexpected response")
            };
            let r_req = Uuid::new_v4();
            let runs = match rpc(
                &client,
                r_req,
                WireMessage::ListScheduleRuns {
                    request_id: r_req,
                    schedule_id: schedule_id.clone(),
                    limit: Some(10),
                },
                15,
            )
            .await
            {
                Ok(WireMessage::ScheduleRunsSnapshot { runs, .. }) => runs,
                _ => Vec::new(),
            };
            print_out(
                json_mode,
                &json!({ "schedule": sched, "runs": runs }),
                &format!(
                    "{} ({}) | {:?} | cron: {} | runs: {}",
                    sched.schedule_id, sched.name, sched.status, sched.cron_expr, sched.run_count
                ),
            )?;
        }
        ScheduleAction::Update {
            schedule_id,
            name,
            cron,
            timezone,
            prompt,
            max_runs,
        } => {
            let req_id = Uuid::new_v4();
            rpc(
                &client,
                req_id,
                WireMessage::UpdateSchedule(Box::new(orbit_protocol::UpdateScheduleRequest {
                    request_id: req_id,
                    schedule_id: schedule_id.clone(),
                    name,
                    cron_expr: cron,
                    timezone,
                    prompt,
                    max_runs,
                    expires_at: None,
                    archive_on_finish: None,
                })),
                15,
            )
            .await?;
            print_out(
                json_mode,
                &json!({ "ok": true, "schedule_id": schedule_id }),
                &format!("[✓] Updated schedule `{schedule_id}`"),
            )?;
        }
        ScheduleAction::Pause { schedule_id } => {
            let req_id = Uuid::new_v4();
            rpc(
                &client,
                req_id,
                WireMessage::PauseSchedule {
                    request_id: req_id,
                    schedule_id: schedule_id.clone(),
                },
                15,
            )
            .await?;
            print_out(
                json_mode,
                &json!({ "ok": true, "schedule_id": schedule_id }),
                &format!("[✓] Paused schedule `{schedule_id}`"),
            )?;
        }
        ScheduleAction::Resume { schedule_id } => {
            let req_id = Uuid::new_v4();
            rpc(
                &client,
                req_id,
                WireMessage::ResumeSchedule {
                    request_id: req_id,
                    schedule_id: schedule_id.clone(),
                },
                15,
            )
            .await?;
            print_out(
                json_mode,
                &json!({ "ok": true, "schedule_id": schedule_id }),
                &format!("[✓] Resumed schedule `{schedule_id}`"),
            )?;
        }
        ScheduleAction::RunOnce { schedule_id } => {
            let req_id = Uuid::new_v4();
            rpc(
                &client,
                req_id,
                WireMessage::RunScheduleOnce {
                    request_id: req_id,
                    schedule_id: schedule_id.clone(),
                },
                60,
            )
            .await?;
            print_out(
                json_mode,
                &json!({ "ok": true, "schedule_id": schedule_id }),
                &format!("[✓] Triggered one-off run for `{schedule_id}`"),
            )?;
        }
        ScheduleAction::Logs { schedule_id, limit } => {
            let req_id = Uuid::new_v4();
            let resp = rpc(
                &client,
                req_id,
                WireMessage::ListScheduleRuns {
                    request_id: req_id,
                    schedule_id,
                    limit: Some(limit),
                },
                15,
            )
            .await?;
            if let WireMessage::ScheduleRunsSnapshot { runs, .. } = resp {
                if json_mode {
                    println!("{}", serde_json::to_string_pretty(&runs)?);
                } else if runs.is_empty() {
                    println!("No runs recorded yet.");
                } else {
                    for r in runs {
                        println!(
                            "{} | {:?} | agent: {} | {}",
                            r.started_at.to_rfc3339(),
                            r.status,
                            format_opt_str(r.agent_id.as_deref()),
                            r.summary.or(r.error).unwrap_or_default()
                        );
                    }
                }
            }
        }
        ScheduleAction::Delete { schedule_id } => {
            let list_id = Uuid::new_v4();
            let list_resp = rpc(
                &client,
                list_id,
                WireMessage::ListSchedules {
                    request_id: list_id,
                    include_completed: true,
                },
                15,
            )
            .await?;
            if let WireMessage::SchedulesSnapshot { schedules, .. } = list_resp
                && !schedules
                    .iter()
                    .any(|s| s.schedule_id == schedule_id && s.kind == ScheduleKind::Schedule)
            {
                anyhow::bail!("schedule `{schedule_id}` not found");
            }
            let req_id = Uuid::new_v4();
            rpc(
                &client,
                req_id,
                WireMessage::DeleteSchedule {
                    request_id: req_id,
                    schedule_id: schedule_id.clone(),
                },
                15,
            )
            .await?;
            print_out(
                json_mode,
                &json!({ "ok": true, "schedule_id": schedule_id }),
                &format!("[✓] Deleted schedule `{schedule_id}`"),
            )?;
        }
    }
    Ok(())
}

pub async fn cmd_heartbeat(
    home_dir: &Path,
    server: &str,
    via_relay: bool,
    json_mode: bool,
    action: HeartbeatAction,
) -> anyhow::Result<()> {
    let client = OrbitClient::connect(home_dir, server, via_relay).await?;
    match action {
        HeartbeatAction::Ls { all } => {
            let req_id = Uuid::new_v4();
            let resp = rpc(
                &client,
                req_id,
                WireMessage::ListSchedules {
                    request_id: req_id,
                    include_completed: all,
                },
                15,
            )
            .await?;
            if let WireMessage::SchedulesSnapshot { schedules, .. } = resp {
                let items: Vec<_> = schedules
                    .into_iter()
                    .filter(|s| s.kind == ScheduleKind::Heartbeat)
                    .collect();
                if json_mode {
                    println!("{}", serde_json::to_string_pretty(&items)?);
                } else if items.is_empty() {
                    println!("No active heartbeats.");
                } else {
                    for h in items {
                        println!(
                            "{:<14} | {:<10} | {:<16} | {}",
                            h.schedule_id,
                            format!("{:?}", h.status),
                            h.cron_expr,
                            h.name
                        );
                    }
                }
            }
        }
        HeartbeatAction::Create {
            agent_id,
            cron,
            prompt,
            name,
            max_runs,
        } => {
            let req_id = Uuid::new_v4();
            let resp = rpc(
                &client,
                req_id,
                WireMessage::CreateSchedule(Box::new(orbit_protocol::CreateScheduleRequest {
                    request_id: req_id,
                    name: name.unwrap_or_else(|| format!("Heartbeat ({agent_id})")),
                    cron_expr: cron,
                    timezone: None,
                    prompt,
                    target: ScheduleTarget::ExistingAgent { agent_id },
                    max_runs,
                    expires_at: None,
                    created_by_agent: resolve_cli_caller_context(home_dir, server).agent_id,
                    mesh_scope: None,
                })),
                15,
            )
            .await?;
            if let WireMessage::ScheduleCreated { schedule, .. } = resp {
                print_out(
                    json_mode,
                    &serde_json::to_value(&schedule)?,
                    &format!(
                        "[✓] Created heartbeat `{}` ({})",
                        schedule.schedule_id, schedule.cron_expr
                    ),
                )?;
            }
        }
        HeartbeatAction::Delete { schedule_id } => {
            let list_id = Uuid::new_v4();
            let list_resp = rpc(
                &client,
                list_id,
                WireMessage::ListSchedules {
                    request_id: list_id,
                    include_completed: true,
                },
                15,
            )
            .await?;
            if let WireMessage::SchedulesSnapshot { schedules, .. } = list_resp
                && !schedules
                    .iter()
                    .any(|s| s.schedule_id == schedule_id && s.kind == ScheduleKind::Heartbeat)
            {
                anyhow::bail!("heartbeat `{schedule_id}` not found");
            }
            let req_id = Uuid::new_v4();
            rpc(
                &client,
                req_id,
                WireMessage::DeleteSchedule {
                    request_id: req_id,
                    schedule_id: schedule_id.clone(),
                },
                15,
            )
            .await?;
            print_out(
                json_mode,
                &json!({ "ok": true, "schedule_id": schedule_id }),
                &format!("[✓] Deleted heartbeat `{schedule_id}`"),
            )?;
        }
    }
    Ok(())
}

pub async fn cmd_profile(
    home_dir: &Path,
    server: &str,
    via_relay: bool,
    json_mode: bool,
    action: ProfileAction,
) -> anyhow::Result<()> {
    let client = OrbitClient::connect(home_dir, server, via_relay).await?;
    match action {
        ProfileAction::Ls => {
            let req_id = Uuid::new_v4();
            let resp = rpc(
                &client,
                req_id,
                WireMessage::ListProfiles { request_id: req_id },
                15,
            )
            .await?;
            if let WireMessage::ProfilesSnapshot { profiles, .. } = resp {
                if json_mode {
                    println!("{}", serde_json::to_string_pretty(&profiles)?);
                } else if profiles.is_empty() {
                    println!("No agent profiles configured.");
                } else {
                    for p in profiles {
                        println!(
                            "{:<16} | {:<18} | {:<12} | model: {} | {}",
                            p.profile_id,
                            p.name,
                            p.provider.display_name(),
                            format_opt_str(p.model.as_deref()),
                            p.when_to_use
                        );
                    }
                }
            }
        }
        ProfileAction::Create {
            name,
            provider,
            id,
            model,
            effort,
            fast,
            mode,
            when_to_use,
            system_prompt,
            disabled_tools,
            disable_mcp,
        } => {
            let env_caller = resolve_cli_caller_context(home_dir, server).agent_id;
            let effective_mode =
                resolve_cli_session_mode(&client, mode, None, env_caller.as_deref()).await?;
            let now = chrono::Utc::now();
            let profile = AgentProfile {
                profile_id: id.unwrap_or_else(|| {
                    format!("prof_{}", &Uuid::new_v4().simple().to_string()[..8])
                }),
                name,
                provider: ProviderKind::from(provider),
                acp_agent_id: None,
                model,
                effort: effort.map(Into::into),
                fast_mode: fast,
                mode: effective_mode,
                when_to_use,
                system_prompt_append: system_prompt,
                mcp_policy: McpToolPolicy {
                    enabled: !disable_mcp,
                    disabled_tools,
                    ..McpToolPolicy::default()
                },
                created_at: now,
                updated_at: now,
            };
            let req_id = Uuid::new_v4();
            let resp = rpc(
                &client,
                req_id,
                WireMessage::UpsertProfile {
                    request_id: req_id,
                    profile: Box::new(profile),
                },
                15,
            )
            .await?;
            if let WireMessage::ProfileUpserted { profile, .. } = resp {
                print_out(
                    json_mode,
                    &serde_json::to_value(&profile)?,
                    &format!(
                        "[✓] Saved profile `{}` ({})",
                        profile.profile_id, profile.name
                    ),
                )?;
            }
        }
        ProfileAction::Delete { profile_id } => {
            let list_id = Uuid::new_v4();
            let list_resp = rpc(
                &client,
                list_id,
                WireMessage::ListProfiles {
                    request_id: list_id,
                },
                15,
            )
            .await?;
            if let WireMessage::ProfilesSnapshot { profiles, .. } = list_resp
                && !profiles.iter().any(|p| p.profile_id == profile_id)
            {
                anyhow::bail!("profile `{profile_id}` not found");
            }
            let req_id = Uuid::new_v4();
            rpc(
                &client,
                req_id,
                WireMessage::DeleteProfile {
                    request_id: req_id,
                    profile_id: profile_id.clone(),
                },
                15,
            )
            .await?;
            print_out(
                json_mode,
                &json!({ "ok": true, "profile_id": profile_id }),
                &format!("[✓] Deleted profile `{profile_id}`"),
            )?;
        }
    }
    Ok(())
}

pub async fn cmd_host(
    home_dir: &Path,
    server: &str,
    via_relay: bool,
    json_mode: bool,
    action: HostAction,
) -> anyhow::Result<()> {
    let client = OrbitClient::connect(home_dir, server, via_relay).await?;
    match action {
        HostAction::Ls { mesh_id } => {
            let req_id = Uuid::new_v4();
            let resp = rpc(
                &client,
                req_id,
                WireMessage::ListConnectedHosts {
                    request_id: req_id,
                    mesh_id,
                },
                15,
            )
            .await?;
            if let WireMessage::ConnectedHostsSnapshot { hosts, .. } = resp {
                if json_mode {
                    println!("{}", serde_json::to_string_pretty(&hosts)?);
                } else if hosts.is_empty() {
                    println!("No connected hosts registered.");
                } else {
                    for h in hosts {
                        println!(
                            "{:<20} | {:<16} | {:<12} | enabled:{} | host_id: {}",
                            h.registration_id,
                            h.label,
                            format!("{:?}", h.status),
                            h.enabled,
                            format_opt_str(h.host_id.as_deref())
                        );
                    }
                }
            }
        }
        HostAction::Add {
            pairing_uri,
            label,
            mesh_id,
        } => {
            let req_id = Uuid::new_v4();
            let resp = rpc(
                &client,
                req_id,
                WireMessage::AddConnectedHost {
                    request_id: req_id,
                    label,
                    pairing_uri,
                    ssh_alias: None,
                    remote_daemon_port: None,
                    mesh_id,
                    token_id: None,
                },
                15,
            )
            .await?;
            if let WireMessage::ConnectedHostAdded { host, .. } = resp {
                print_out(
                    json_mode,
                    &serde_json::to_value(&host)?,
                    &format!(
                        "[✓] Registered connected host `{}` ({})",
                        host.registration_id, host.label
                    ),
                )?;
            }
        }
        HostAction::Enable { registration_id } => {
            let req_id = Uuid::new_v4();
            rpc(
                &client,
                req_id,
                WireMessage::UpdateConnectedHost {
                    request_id: req_id,
                    registration_id: registration_id.clone(),
                    label: None,
                    enabled: Some(true),
                },
                15,
            )
            .await?;
            print_out(
                json_mode,
                &json!({ "ok": true, "registration_id": registration_id, "enabled": true }),
                &format!("[✓] Enabled connected host `{registration_id}`"),
            )?;
        }
        HostAction::Disable { registration_id } => {
            let req_id = Uuid::new_v4();
            rpc(
                &client,
                req_id,
                WireMessage::UpdateConnectedHost {
                    request_id: req_id,
                    registration_id: registration_id.clone(),
                    label: None,
                    enabled: Some(false),
                },
                15,
            )
            .await?;
            print_out(
                json_mode,
                &json!({ "ok": true, "registration_id": registration_id, "enabled": false }),
                &format!("[✓] Disabled connected host `{registration_id}`"),
            )?;
        }
        HostAction::Remove { registration_id } => {
            let req_id = Uuid::new_v4();
            rpc(
                &client,
                req_id,
                WireMessage::RemoveConnectedHost {
                    request_id: req_id,
                    registration_id: registration_id.clone(),
                },
                15,
            )
            .await?;
            print_out(
                json_mode,
                &json!({ "ok": true, "registration_id": registration_id }),
                &format!("[✓] Removed connected host `{registration_id}`"),
            )?;
        }
        HostAction::Tokens { mesh_id } => {
            let req_id = Uuid::new_v4();
            let resp = rpc(
                &client,
                req_id,
                WireMessage::ListMeshTokens {
                    request_id: req_id,
                    mesh_id,
                },
                15,
            )
            .await?;
            if let WireMessage::MeshTokensSnapshot { tokens, .. } = resp {
                if json_mode {
                    println!("{}", serde_json::to_string_pretty(&tokens)?);
                } else if tokens.is_empty() {
                    println!("No scoped mesh tokens found.");
                } else {
                    for t in tokens {
                        let state = if t.revoked_at.is_some() {
                            "revoked"
                        } else {
                            "active"
                        };
                        println!(
                            "{:<22} | mesh:{:<16} | peer:{:<16} | {} | {}",
                            t.token_id, t.mesh_id, t.peer_host_id, t.label, state
                        );
                    }
                }
            }
        }
        HostAction::RevokeToken {
            token_id,
            mesh_id,
            peer_host_id,
        } => {
            let req_id = Uuid::new_v4();
            rpc(
                &client,
                req_id,
                WireMessage::RevokeMeshToken {
                    request_id: req_id,
                    token_id: token_id.clone(),
                    mesh_id: mesh_id.clone(),
                    peer_host_id: peer_host_id.clone(),
                },
                15,
            )
            .await?;
            print_out(
                json_mode,
                &json!({
                    "ok": true,
                    "token_id": token_id,
                    "mesh_id": mesh_id,
                    "peer_host_id": peer_host_id,
                }),
                "[✓] Revoked matching scoped mesh token(s)",
            )?;
        }
    }
    Ok(())
}

pub async fn cmd_permit(
    home_dir: &Path,
    server: &str,
    via_relay: bool,
    json_mode: bool,
    action: PermitAction,
) -> anyhow::Result<()> {
    let client = OrbitClient::connect(home_dir, server, via_relay).await?;
    match action {
        PermitAction::Ls { agent } => {
            let req_id = Uuid::new_v4();
            let resp = rpc(
                &client,
                req_id,
                WireMessage::ListPendingPermissions {
                    request_id: req_id,
                    agent_id: agent,
                },
                15,
            )
            .await?;
            if let WireMessage::PendingPermissionsSnapshot { permissions, .. } = resp {
                if json_mode {
                    println!("{}", serde_json::to_string_pretty(&permissions)?);
                } else if permissions.is_empty() {
                    println!("No pending permissions.");
                } else {
                    for p in permissions {
                        println!("{} | {} | {}", p.agent_id, p.request_id, p.title);
                    }
                }
            }
        }
        PermitAction::Allow {
            agent_id,
            request_id: perm_id,
            decision,
        } => {
            let req_id = Uuid::new_v4();
            rpc(
                &client,
                req_id,
                WireMessage::ResolvePermission {
                    request_id: req_id,
                    agent_id: agent_id.clone(),
                    permission_request_id: perm_id.clone(),
                    decision: decision.clone(),
                    agent_originated: false,
                },
                15,
            )
            .await?;
            print_out(
                json_mode,
                &json!({ "ok": true, "agent_id": agent_id, "permission_request_id": perm_id, "decision": decision }),
                &format!("[✓] Resolved permission `{perm_id}` -> {decision}"),
            )?;
        }
        PermitAction::Deny {
            agent_id,
            request_id: perm_id,
        } => {
            let req_id = Uuid::new_v4();
            rpc(
                &client,
                req_id,
                WireMessage::ResolvePermission {
                    request_id: req_id,
                    agent_id: agent_id.clone(),
                    permission_request_id: perm_id.clone(),
                    decision: "deny".into(),
                    agent_originated: false,
                },
                15,
            )
            .await?;
            print_out(
                json_mode,
                &json!({ "ok": true, "agent_id": agent_id, "permission_request_id": perm_id, "decision": "deny" }),
                &format!("[✓] Denied permission `{perm_id}`"),
            )?;
        }
    }
    Ok(())
}

pub async fn cmd_config(
    home_dir: &Path,
    server: &str,
    via_relay: bool,
    json_mode: bool,
    action: ConfigAction,
) -> anyhow::Result<()> {
    let client = OrbitClient::connect(home_dir, server, via_relay).await?;
    match action {
        ConfigAction::Get => {
            let req_id = Uuid::new_v4();
            let resp = rpc(
                &client,
                req_id,
                WireMessage::GetOrchestrationConfig { request_id: req_id },
                15,
            )
            .await?;
            if let WireMessage::OrchestrationConfigSnapshot { config, .. } = resp {
                print_out(
                    json_mode,
                    &serde_json::to_value(&config)?,
                    &serde_json::to_string_pretty(&config)?,
                )?;
            }
        }
        ConfigAction::Set {
            mcp_inject,
            idle_cleanup,
            idle_timeout,
            resume_on_startup,
            keep_awake,
            max_concurrent_subagents,
            max_subagent_depth,
        } => {
            let get_id = Uuid::new_v4();
            let cur = match rpc(
                &client,
                get_id,
                WireMessage::GetOrchestrationConfig { request_id: get_id },
                15,
            )
            .await?
            {
                WireMessage::OrchestrationConfigSnapshot { config, .. } => config,
                _ => anyhow::bail!("unexpected response"),
            };
            let mut next = cur;
            if let Some(v) = mcp_inject {
                next.mcp_inject_enabled = v;
            }
            if let Some(v) = idle_cleanup {
                next.idle_cleanup_enabled = v;
            }
            if let Some(v) = idle_timeout {
                next.idle_timeout_secs = v;
            }
            if let Some(v) = resume_on_startup {
                next.resume_on_startup = v;
            }
            if let Some(v) = keep_awake {
                next.keep_awake_while_running = v;
            }
            if let Some(v) = max_concurrent_subagents {
                next.max_concurrent_subagents = v;
            }
            if let Some(v) = max_subagent_depth {
                next.max_subagent_depth = v;
            }
            let set_id = Uuid::new_v4();
            let resp = rpc(
                &client,
                set_id,
                WireMessage::UpdateOrchestrationConfig {
                    request_id: set_id,
                    config: next,
                },
                15,
            )
            .await?;
            if let WireMessage::OrchestrationConfigSnapshot { config, .. } = resp {
                print_out(
                    json_mode,
                    &serde_json::to_value(&config)?,
                    &format!(
                        "[✓] Updated orchestration config:\n{}",
                        serde_json::to_string_pretty(&config)?
                    ),
                )?;
            }
        }
    }
    Ok(())
}

pub async fn cmd_agent(
    home_dir: &Path,
    server: &str,
    via_relay: bool,
    json_mode: bool,
    action: AgentAction,
) -> anyhow::Result<()> {
    match action {
        AgentAction::Export {
            agent_id,
            format,
            no_thinking,
            no_tools,
            no_timestamps,
            output,
        } => {
            cmd_export_agent(
                home_dir,
                server,
                via_relay,
                agent_id,
                format,
                no_thinking,
                no_tools,
                no_timestamps,
                output,
            )
            .await
        }
        AgentAction::Fork {
            agent_id,
            at_seq,
            worktree,
            branch,
            base_ref,
            title,
            prompt,
            parent,
            conversation,
        } => {
            cmd_fork_agent(
                home_dir,
                server,
                via_relay,
                json_mode,
                agent_id,
                at_seq,
                worktree,
                branch,
                base_ref,
                title,
                prompt,
                parent,
                conversation,
            )
            .await
        }
    }
}

pub async fn cmd_fork_args(
    ctx: &crate::cli::CliCtx,
    args: crate::cli::agent_cmd::ForkArgs,
) -> anyhow::Result<()> {
    cmd_fork_agent(
        &ctx.home_dir,
        &ctx.server,
        ctx.via_relay,
        ctx.json,
        args.agent_id,
        args.at_seq,
        args.worktree,
        args.branch,
        args.base_ref,
        args.title,
        args.prompt,
        args.parent,
        args.conversation,
    )
    .await
}

#[allow(clippy::too_many_arguments)]
pub async fn cmd_fork_agent(
    home_dir: &Path,
    server: &str,
    via_relay: bool,
    json_mode: bool,
    source_agent_id: String,
    at_seq: Option<u64>,
    worktree: bool,
    branch: Option<String>,
    base_ref: Option<String>,
    title: Option<String>,
    initial_prompt: Option<String>,
    explicit_parent: Option<String>,
    explicit_conversation: bool,
) -> anyhow::Result<()> {
    let caller_ctx = resolve_cli_caller_context(home_dir, server);
    let clean_parent = explicit_parent
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty());
    if let (Some(cid), Some(pid)) = (caller_ctx.agent_id.as_deref(), clean_parent)
        && cid != pid
    {
        anyhow::bail!(
            "caller_parent_mismatch: active Orbit agent session `{cid}` cannot spoof `--parent {pid}` on `orbit fork`"
        );
    }
    if explicit_conversation && clean_parent.is_some() {
        anyhow::bail!(
            "session_sovereignty_forbidden: `--conversation` cannot be combined with `--parent` on `orbit fork`"
        );
    }
    let client = OrbitClient::connect(home_dir, server, via_relay).await?;
    if explicit_conversation && let Some(ref cid) = caller_ctx.agent_id {
        let check_id = Uuid::new_v4();
        let resp = rpc(
            &client,
            check_id,
            WireMessage::ListAgents {
                request_id: check_id,
                workspace_id: None,
                include_archived: true,
                include_background: true,
                parent_agent_id: None,
            },
            5,
        )
        .await?;
        let is_router = matches!(
            resp,
            WireMessage::AgentsSnapshot { agents, .. }
                if agents.iter().any(|a| a.agent_id == *cid && a.is_personal_router())
        );
        if !is_router {
            anyhow::bail!(
                "session_sovereignty_forbidden: agent-originated `orbit fork` (`{cid}`) cannot use `--conversation`; only humans and PersonalRouter may create sidebar-visible Conversations"
            );
        }
    }
    let is_interactive_tty = std::io::stdin().is_terminal() && std::io::stdout().is_terminal();
    let effective_parent = caller_ctx
        .agent_id
        .clone()
        .or_else(|| clean_parent.map(ToOwned::to_owned))
        .or_else(|| {
            (!explicit_conversation && !is_interactive_tty).then(|| source_agent_id.clone())
        });
    let effective_parent_host = if caller_ctx.agent_id.is_some() {
        caller_ctx.host_id
    } else {
        None
    };
    let req_id = Uuid::new_v4();
    let target = if worktree || branch.is_some() || base_ref.is_some() {
        ForkTarget::NewWorktree { branch, base_ref }
    } else {
        ForkTarget::SameDirectory
    };
    let resp = rpc(
        &client,
        req_id,
        WireMessage::ForkAgent(Box::new(orbit_protocol::ForkAgentRequest {
            request_id: req_id,
            source_agent_id,
            up_to_seq: at_seq,
            target,
            title,
            initial_prompt,
            parent_agent_id: effective_parent,
            parent_host_id: effective_parent_host,
        })),
        60,
    )
    .await?;
    if let WireMessage::AgentForked {
        agent, workspace, ..
    } = resp
    {
        let payload = json!({
            "agent": agent,
            "workspace": workspace,
        });
        let summary = if let Some(ref ws) = workspace
            && ws.is_worktree
        {
            format!(
                "[✓] Forked `{}` -> `{}` in worktree `{}` (branch: {})",
                agent.forked_from_agent_id.as_deref().unwrap_or("source"),
                agent.agent_id,
                ws.cwd,
                ws.git_branch.as_deref().unwrap_or("detached")
            )
        } else {
            format!(
                "[✓] Forked `{}` -> `{}` ({})",
                agent.forked_from_agent_id.as_deref().unwrap_or("source"),
                agent.agent_id,
                agent.title
            )
        };
        print_out(json_mode, &payload, &summary)?;
    } else {
        anyhow::bail!("unexpected response to fork_agent");
    }
    Ok(())
}

pub async fn cmd_skill(
    home_dir: &Path,
    server: &str,
    via_relay: bool,
    json_mode: bool,
    action: SkillAction,
) -> anyhow::Result<()> {
    let client = OrbitClient::connect(home_dir, server, via_relay).await?;
    match action {
        SkillAction::Ls => {
            let req_id = Uuid::new_v4();
            let resp = rpc(
                &client,
                req_id,
                WireMessage::ListOrchestrationSkills { request_id: req_id },
                15,
            )
            .await?;
            if let WireMessage::OrchestrationSkillsSnapshot { skills, .. } = resp {
                if json_mode {
                    println!("{}", serde_json::to_string_pretty(&skills)?);
                } else {
                    for s in skills {
                        println!(
                            "{:<16} | {:<16} | installed:{:<5} | outdated:{:<5} | {}",
                            s.id, s.slash_command, s.installed, s.outdated, s.description
                        );
                    }
                }
            }
        }
        SkillAction::Sync { skill_ids } => {
            let req_id = Uuid::new_v4();
            let resp = rpc(
                &client,
                req_id,
                WireMessage::SyncOrchestrationSkills {
                    request_id: req_id,
                    skill_ids,
                },
                15,
            )
            .await?;
            if let WireMessage::OrchestrationSkillsSnapshot { skills, .. } = resp {
                print_out(
                    json_mode,
                    &serde_json::to_value(&skills)?,
                    &format!(
                        "[✓] Synced {} installed orchestration skill(s)",
                        skills.iter().filter(|s| s.installed).count()
                    ),
                )?;
            }
        }
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
async fn cmd_export_agent(
    home_dir: &Path,
    server: &str,
    via_relay: bool,
    agent_id: String,
    format: CliExportFormat,
    no_thinking: bool,
    no_tools: bool,
    no_timestamps: bool,
    output: Option<PathBuf>,
) -> anyhow::Result<()> {
    let client = OrbitClient::connect(home_dir, server, via_relay).await?;
    let agents_req = Uuid::new_v4();
    let agents_resp = rpc(
        &client,
        agents_req,
        WireMessage::ListAgents {
            request_id: agents_req,
            workspace_id: None,
            include_archived: true,
            include_background: true,
            parent_agent_id: None,
        },
        15,
    )
    .await?;
    let agent = if let WireMessage::AgentsSnapshot { agents, .. } = agents_resp {
        agents
            .into_iter()
            .find(|a| a.agent_id == agent_id)
            .ok_or_else(|| anyhow::anyhow!("agent `{agent_id}` not found"))?
    } else {
        anyhow::bail!("unexpected response when fetching agent metadata");
    };

    let ws_title = {
        let ws_req = Uuid::new_v4();
        match rpc(
            &client,
            ws_req,
            WireMessage::ListWorkspaces {
                request_id: ws_req,
                include_archived: true,
                include_background: true,
            },
            10,
        )
        .await
        {
            Ok(WireMessage::WorkspacesSnapshot { workspaces, .. }) => workspaces
                .into_iter()
                .find(|w| w.workspace_id == agent.workspace_id)
                .map(|w| w.title),
            _ => None,
        }
    };

    let mut all_events = Vec::new();
    let mut since_seq = 0u64;
    loop {
        let tl_req = Uuid::new_v4();
        let resp = rpc(
            &client,
            tl_req,
            WireMessage::SubscribeTimeline {
                request_id: tl_req,
                agent_id: agent_id.clone(),
                since_seq,
                tail_limit: None,
            },
            20,
        )
        .await?;
        match resp {
            WireMessage::TimelineCatchup {
                events, has_more, ..
            } => {
                let last_seq = events.last().map(|e| e.seq).unwrap_or(since_seq);
                all_events.extend(events);
                if !has_more || last_seq <= since_seq {
                    break;
                }
                since_seq = last_seq;
            }
            _ => anyhow::bail!("unexpected response when fetching timeline"),
        }
    }

    let meta = ExportAgentMeta {
        host_id: client
            .welcome_host()
            .map(|h| h.host_id.clone())
            .unwrap_or_default(),
        host_name: client.welcome_host().map(|h| h.hostname.clone()),
        agent_id: agent.agent_id.clone(),
        title: agent.title.clone(),
        provider: Some(agent.provider),
        model: agent.model.clone(),
        cwd: Some(agent.cwd.clone()),
        workspace_title: ws_title,
        task_summary: agent.task_summary.clone(),
        created_at: Some(agent.created_at),
        exported_at: None,
    };
    let opts = ExportOptions {
        format: format.into(),
        include_thinking: !no_thinking,
        include_tool_calls: !no_tools,
        include_timestamps: !no_timestamps,
    };
    let exported = export_timeline_transcript(&meta, &all_events, &opts);

    if let Some(path) = output {
        write_file_atomically(&path, exported.content.as_bytes()).map_err(anyhow::Error::msg)?;
        eprintln!(
            "[✓] Exported {} ({} turns, {} bytes) -> {}",
            exported.suggested_filename,
            exported.turn_count,
            exported.byte_len,
            path.display()
        );
    } else {
        let mut stdout = std::io::stdout().lock();
        stdout.write_all(exported.content.as_bytes())?;
        stdout.flush()?;
    }
    Ok(())
}

#[cfg(test)]
mod fork_rpc_tests {
    use super::*;
    use std::collections::HashMap;

    #[test]
    fn matches_rpc_response_accepts_agent_forked() {
        let req_id = Uuid::new_v4();
        let other_id = Uuid::new_v4();
        let now = chrono::Utc::now();
        let msg = WireMessage::AgentForked {
            request_id: req_id,
            agent: Box::new(orbit_protocol::AgentSummary {
                agent_id: "ag_fork".into(),
                workspace_id: "ws_1".into(),
                cwd: "/tmp/repo".into(),
                title: "Forked".into(),
                provider: orbit_protocol::ProviderKind::ClaudeCode,
                model: None,
                effort: None,
                fast_mode: false,
                mode: orbit_protocol::SessionMode::Default,
                status: orbit_protocol::AgentStatus::Idle,
                parent_agent_id: None,
                parent_host_id: None,
                latest_seq: 1,
                timeline_epoch: 0,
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
                read_seq: 1,
                is_pinned: false,
                pinned_order: 0,
                handle: None,
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: Some("ag_src".into()),
                forked_at_seq: Some(1),
                acp_agent_id: None,
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
            }),
            workspace: None,
        };
        assert_eq!(msg.response_request_id(), Some(req_id));
        assert_ne!(msg.response_request_id(), Some(other_id));
    }

    #[test]
    fn matches_rpc_response_accepts_worktree_handoff_replies() {
        let req_id = Uuid::new_v4();
        let other_id = Uuid::new_v4();
        let preview_msg = WireMessage::WorktreeHandoffPreviewResult {
            request_id: req_id,
            preview: Box::new(orbit_protocol::WorktreeHandoffPreview {
                direction: WorktreeHandoffDirection::WorktreeToLocal,
                source_cwd: "/tmp/wt".into(),
                target_cwd: "/tmp/local".into(),
                source_branch: Some("feat/a".into()),
                target_branch: Some("main".into()),
                commit_count: 1,
                files: Vec::new(),
                total_insertions: 0,
                total_deletions: 0,
                target_dirty: false,
                conflicts: Vec::new(),
                can_apply_cleanly: true,
                warning: None,
            }),
        };
        assert_eq!(preview_msg.response_request_id(), Some(req_id));
        assert_ne!(preview_msg.response_request_id(), Some(other_id));

        let exec_msg = WireMessage::WorktreeHandoffExecuted {
            request_id: req_id,
            outcome: Box::new(orbit_protocol::WorktreeHandoffOutcome {
                direction: WorktreeHandoffDirection::LocalToWorktree,
                mode: WorktreeHandoffMode::Move,
                applied_files: 2,
                backup_ref: Some("refs/orbit/handoff-backup/1-abcd".into()),
                target_workspace: None,
                target_cwd: "/tmp/wt-new".into(),
                had_conflicts: false,
                conflict_files: Vec::new(),
                summary: "Moved 2 files to worktree".into(),
            }),
        };
        assert_eq!(exec_msg.response_request_id(), Some(req_id));
        assert_ne!(exec_msg.response_request_id(), Some(other_id));
    }
}
