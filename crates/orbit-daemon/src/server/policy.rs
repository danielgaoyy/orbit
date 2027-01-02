//! Compile-time exhaustive RPC access policy (`RpcAccessPolicy`) for Scoped Mesh Tokens.
//!
//! Every single variant of [`WireMessage`] MUST be explicitly classified in [`classify_wire_rpc`]
//! with ZERO wildcard (`_ =>`) arms. Adding a new `WireMessage` variant without classifying its
//! security policy fails compilation, eliminating fail-open authorization bypasses permanently.

use std::sync::Arc;

use orbit_protocol::{AgentSummary, MeshScope, ScheduleSpec, WireMessage};
use uuid::Uuid;

use crate::DaemonRuntime;
use crate::server::auth::SessionAuth;
use crate::server::session::rpc_err;

/// Exhaustive access policy for every `WireMessage` variant on a daemon WebSocket/E2EE session.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum RpcAccessPolicy<'a> {
    /// Strictly Master `pairing_secret` sessions only; MeshToken sessions are ALWAYS denied
    /// with `mesh_token_forbidden` (fail-closed).
    MasterOnly { request_id: Option<Uuid> },
    /// Permitted on MeshToken sessions ONLY when the target `agent_id` belongs to the session's
    /// active `MeshScope` (otherwise denied with `mesh_scope_forbidden`).
    ScopedAgent { request_id: Uuid, agent_id: &'a str },
    /// Permitted on MeshToken sessions ONLY when ALL referenced `agent_id`s belong to the
    /// session's active `MeshScope`.
    ScopedAgentBatch {
        request_id: Uuid,
        items: &'a [(String, String)],
    },
    /// Permitted on MeshToken sessions ONLY when the target `schedule_id` belongs to the
    /// session's active `MeshScope`.
    ScopedSchedule {
        request_id: Uuid,
        schedule_id: &'a str,
    },
    /// Permitted on MeshToken sessions; the RPC handler itself filters results or enforces
    /// mesh-scope attenuation on creation (`ListAgents`, `CreateAgent`, `ListSchedules`,
    /// `CreateSchedule`, `ListPendingPermissions`, `ListWorkspaces`).
    ScopedWorkspace,
    /// Safe read-only / handshake / keepalive / discovery RPCs permitted on MeshToken sessions.
    PublicRead,
    /// Outbound daemon-to-client response/event variant; never a valid client request.
    /// Fail-closed if sent by a MeshToken client.
    ClientOnly,
}

/// Compile-time exhaustive classification of every `WireMessage` variant.
///
/// SECURITY INVARIANT: NEVER add a `_ =>` wildcard arm to this match!
pub(crate) fn classify_wire_rpc(req: &WireMessage) -> RpcAccessPolicy<'_> {
    match req {
        // ==================== PUBLIC READ / HANDSHAKE / DISCOVERY ====================
        WireMessage::Hello { .. }
        | WireMessage::Ping { .. }
        | WireMessage::ListModels { .. }
        | WireMessage::ListProviderModels { .. }
        | WireMessage::ListProfiles { .. }
        | WireMessage::GetOrchestrationConfig { .. }
        | WireMessage::GetPersonalRouterStatus { .. }
        | WireMessage::ProbeRouterCapabilities { .. }
        | WireMessage::DiscoverFleetRouterHosts { .. }
        | WireMessage::DiscoverProjects { .. }
        | WireMessage::InspectProjectContext { .. } => RpcAccessPolicy::PublicRead,

        // ==================== SCOPED WORKSPACE / COLLECTION OPS ====================
        // Handlers enforce `session_scope` filtering and strict attenuation on creation.
        WireMessage::ListAgents { .. }
        | WireMessage::CreateAgent(..)
        | WireMessage::ListWorkspaces { .. }
        | WireMessage::ListSchedules { .. }
        | WireMessage::CreateSchedule(..)
        | WireMessage::ListPendingPermissions { .. } => RpcAccessPolicy::ScopedWorkspace,

        // ==================== SCOPED AGENT OPS ====================
        WireMessage::ForkAgent(req) => RpcAccessPolicy::ScopedAgent {
            request_id: req.request_id,
            agent_id: req.source_agent_id.as_str(),
        },
        WireMessage::SendPrompt(req) => RpcAccessPolicy::ScopedAgent {
            request_id: req.request_id,
            agent_id: req.agent_id.as_str(),
        },
        WireMessage::UpdateAgent(req) => RpcAccessPolicy::ScopedAgent {
            request_id: req.request_id,
            agent_id: req.agent_id.as_str(),
        },
        WireMessage::ListProviderSubagents {
            request_id,
            parent_agent_id,
            ..
        }
        | WireMessage::SubscribeProviderSubagent {
            request_id,
            parent_agent_id,
            ..
        } => RpcAccessPolicy::ScopedAgent {
            request_id: *request_id,
            agent_id: parent_agent_id.as_str(),
        },
        WireMessage::EnqueuePrompt {
            request_id,
            agent_id,
            ..
        }
        | WireMessage::RemoveQueuedPrompt {
            request_id,
            agent_id,
            ..
        }
        | WireMessage::FlushQueuedPromptNow {
            request_id,
            agent_id,
            ..
        }
        | WireMessage::ReorderQueuedPrompts {
            request_id,
            agent_id,
            ..
        }
        | WireMessage::InterruptTurn {
            request_id,
            agent_id,
            ..
        }
        | WireMessage::RestartAgentRuntime {
            request_id,
            agent_id,
        }
        | WireMessage::SetSessionMode {
            request_id,
            agent_id,
            ..
        }
        | WireMessage::SetAgentConfig {
            request_id,
            agent_id,
            ..
        }
        | WireMessage::SetAgentModel {
            request_id,
            agent_id,
            ..
        }
        | WireMessage::SwitchAgentProvider {
            request_id,
            agent_id,
            ..
        }
        | WireMessage::ArchiveAgent {
            request_id,
            agent_id,
            ..
        }
        | WireMessage::UnarchiveAgent {
            request_id,
            agent_id,
            ..
        }
        | WireMessage::KillAgent {
            request_id,
            agent_id,
            ..
        }
        | WireMessage::DeleteAgent {
            request_id,
            agent_id,
            ..
        }
        | WireMessage::DetachAgent {
            request_id,
            agent_id,
            ..
        }
        | WireMessage::MarkAgentRead {
            request_id,
            agent_id,
            ..
        }
        | WireMessage::MarkAgentUnread {
            request_id,
            agent_id,
            ..
        }
        | WireMessage::SetAgentPinned {
            request_id,
            agent_id,
            ..
        }
        | WireMessage::HarvestConversation {
            request_id,
            agent_id,
            ..
        }
        | WireMessage::MoveAgentToWorkspace {
            request_id,
            agent_id,
            ..
        }
        | WireMessage::DismissClusterSuggestion {
            request_id,
            agent_id,
            ..
        }
        | WireMessage::SummarizeAgent {
            request_id,
            agent_id,
            ..
        }
        | WireMessage::PreviewRewindAgent {
            request_id,
            agent_id,
            ..
        }
        | WireMessage::RewindAgent {
            request_id,
            agent_id,
            ..
        }
        | WireMessage::ResolvePermission {
            request_id,
            agent_id,
            ..
        }
        | WireMessage::RecommendPermission {
            request_id,
            agent_id,
            ..
        }
        | WireMessage::ResolvePlanApproval {
            request_id,
            agent_id,
            ..
        }
        | WireMessage::AnswerQuestion {
            request_id,
            agent_id,
            ..
        }
        | WireMessage::SubscribeTimeline {
            request_id,
            agent_id,
            ..
        }
        | WireMessage::FetchTimelineBefore {
            request_id,
            agent_id,
            ..
        }
        | WireMessage::CompactAgentContext {
            request_id,
            agent_id,
            ..
        }
        | WireMessage::GetSessionUsage {
            request_id,
            agent_id,
            ..
        }
        | WireMessage::GetContextOccupancy {
            request_id,
            agent_id,
            ..
        }
        | WireMessage::GetSessionTelemetry {
            request_id,
            agent_id,
            ..
        } => RpcAccessPolicy::ScopedAgent {
            request_id: *request_id,
            agent_id: agent_id.as_str(),
        },

        WireMessage::ResolvePermissionsBatch {
            request_id, items, ..
        } => RpcAccessPolicy::ScopedAgentBatch {
            request_id: *request_id,
            items: items.as_slice(),
        },

        // ==================== SCOPED SCHEDULE OPS ====================
        WireMessage::UpdateSchedule(req) => RpcAccessPolicy::ScopedSchedule {
            request_id: req.request_id,
            schedule_id: req.schedule_id.as_str(),
        },
        WireMessage::PauseSchedule {
            request_id,
            schedule_id,
            ..
        }
        | WireMessage::ResumeSchedule {
            request_id,
            schedule_id,
            ..
        }
        | WireMessage::RunScheduleOnce {
            request_id,
            schedule_id,
            ..
        }
        | WireMessage::DeleteSchedule {
            request_id,
            schedule_id,
            ..
        }
        | WireMessage::ListScheduleRuns {
            request_id,
            schedule_id,
            ..
        } => RpcAccessPolicy::ScopedSchedule {
            request_id: *request_id,
            schedule_id: schedule_id.as_str(),
        },

        // ==================== MASTER-ONLY (FAIL-CLOSED FOR MESH TOKENS) ====================
        // Host administration, security, tokens, mesh topology, relay, upgrades
        WireMessage::ConfigureHostRelay { request_id, .. }
        | WireMessage::UpgradeDaemon { request_id, .. }
        | WireMessage::IssueMeshToken { request_id, .. }
        | WireMessage::ListMeshTokens { request_id, .. }
        | WireMessage::RevokeMeshToken { request_id, .. }
        | WireMessage::AddConnectedHost { request_id, .. }
        | WireMessage::UpdateConnectedHost { request_id, .. }
        | WireMessage::RemoveConnectedHost { request_id, .. }
        | WireMessage::SyncMeshMembers { request_id, .. }
        | WireMessage::MigrateMeshScope { request_id, .. }
        | WireMessage::ListConnectedHosts { request_id, .. }
        | WireMessage::UpdateOrchestrationConfig { request_id, .. }
        | WireMessage::SetAccountDefaultMode { request_id, .. }
        | WireMessage::ConfigurePersonalRouter { request_id, .. }
        | WireMessage::ExportHermesBridgeConfig { request_id, .. }
        | WireMessage::GetSandboxConfig { request_id, .. }
        | WireMessage::UpdateSandboxConfig { request_id, .. }
        | WireMessage::GetGuardianConfig { request_id, .. }
        | WireMessage::UpdateGuardianConfig { request_id, .. }
        | WireMessage::ListPermissionRules { request_id, .. }
        | WireMessage::UpsertPermissionRule { request_id, .. }
        | WireMessage::DeletePermissionRule { request_id, .. }
        | WireMessage::ListLifecycleHooks { request_id, .. }
        | WireMessage::UpsertLifecycleHook { request_id, .. }
        | WireMessage::DeleteLifecycleHook { request_id, .. }
        | WireMessage::SetProjectHooksTrust { request_id, .. }
        | WireMessage::TestLifecycleHook { request_id, .. }
        | WireMessage::ListEventTriggers { request_id, .. }
        | WireMessage::DeleteEventTrigger { request_id, .. }
        | WireMessage::TestEventTrigger { request_id, .. }
        | WireMessage::ListImChannels { request_id, .. }
        | WireMessage::DeleteImChannel { request_id, .. }
        | WireMessage::TestImChannel { request_id, .. }
        | WireMessage::ListPushDevices { request_id, .. }
        | WireMessage::RegisterPushDevice { request_id, .. }
        | WireMessage::RegisterLiveActivityToken { request_id, .. }
        | WireMessage::UnregisterPushDevice { request_id, .. }
        | WireMessage::UpdatePushPreferences { request_id, .. }
        | WireMessage::TestPushNotification { request_id, .. }
        | WireMessage::InspectExternalIdeMigration { request_id, .. }
        | WireMessage::ExecuteExternalIdeMigration { request_id, .. }
        | WireMessage::ExportAuditChain { request_id, .. }
        | WireMessage::GetAuditChainStatus { request_id, .. }
        | WireMessage::ExportDiagnosticBundle { request_id, .. }
        | WireMessage::GetHostSyncState { request_id, .. }
        | WireMessage::UpsertHostProject { request_id, .. }
        | WireMessage::DeleteHostProject { request_id, .. }
        | WireMessage::SetHostProjectOrder { request_id, .. }
        | WireMessage::MergeHostClientUiPrefs { request_id, .. }
        | WireMessage::ReorderPinnedAgents { request_id, .. }
        | WireMessage::NotifyFleetVaultChanged { request_id, .. }
        | WireMessage::GetKeepAwakeStatus { request_id, .. }
        | WireMessage::RefreshQuotas { request_id, .. }
        | WireMessage::GetUsageInsights { request_id, .. }
        | WireMessage::GetControlOperationStatus { request_id, .. }
        | WireMessage::ListPersonalAgentActivity { request_id, .. }
        | WireMessage::SearchMessages { request_id, .. }
        | WireMessage::UpsertProfile { request_id, .. }
        | WireMessage::DeleteProfile { request_id, .. }
        // Interactive PTY terminals
        | WireMessage::CreateTerminal { request_id, .. }
        | WireMessage::AttachTerminal { request_id, .. }
        | WireMessage::KillTerminal { request_id, .. }
        | WireMessage::CaptureTerminal { request_id, .. }
        | WireMessage::SendTerminalKeys { request_id, .. }
        | WireMessage::ListTerminals { request_id, .. }
        // Voice, Skills, ACP, External MCP, Path Rules, Plugins, FIM, PR Patrol, Routing, QA, Account Slots
        | WireMessage::GetVoiceConfig { request_id, .. }
        | WireMessage::UpdateVoiceConfig { request_id, .. }
        | WireMessage::DownloadVoiceModel { request_id, .. }
        | WireMessage::DeleteVoiceModel { request_id, .. }
        | WireMessage::TranscribeVoiceAudio { request_id, .. }
        | WireMessage::ParseVoiceTranscript { request_id, .. }
        | WireMessage::ApproveVoicePermission { request_id, .. }
        | WireMessage::SynthesizeVoiceSpeech { request_id, .. }
        | WireMessage::ListOrchestrationSkills { request_id, .. }
        | WireMessage::SyncOrchestrationSkills { request_id, .. }
        | WireMessage::ListManagedSkills { request_id, .. }
        | WireMessage::ReadManagedSkill { request_id, .. }
        | WireMessage::ToggleManagedSkill { request_id, .. }
        | WireMessage::DeleteManagedSkill { request_id, .. }
        | WireMessage::ImportManagedSkill { request_id, .. }
        | WireMessage::ListAcpAgents { request_id, .. }
        | WireMessage::UpsertCustomAcpAgent { request_id, .. }
        | WireMessage::DeleteCustomAcpAgent { request_id, .. }
        | WireMessage::TestAcpAgent { request_id, .. }
        | WireMessage::RefreshAcpRegistry { request_id, .. }
        | WireMessage::ListExternalMcpServers { request_id, .. }
        | WireMessage::UpsertExternalMcpServer { request_id, .. }
        | WireMessage::ToggleExternalMcpServer { request_id, .. }
        | WireMessage::DeleteExternalMcpServer { request_id, .. }
        | WireMessage::ProbeExternalMcpServer { request_id, .. }
        | WireMessage::ListPathRules { request_id, .. }
        | WireMessage::DeletePathRule { request_id, .. }
        | WireMessage::MatchPathRules { request_id, .. }
        | WireMessage::ListPlugins { request_id, .. }
        | WireMessage::InstallPlugin { request_id, .. }
        | WireMessage::SetPluginEnabled { request_id, .. }
        | WireMessage::UninstallPlugin { request_id, .. }
        | WireMessage::InvokePluginOp { request_id, .. }
        | WireMessage::RenderPluginUi { request_id, .. }
        | WireMessage::GetFimConfig { request_id, .. }
        | WireMessage::UpdateFimConfig { request_id, .. }
        | WireMessage::PredictInlineEdit { request_id, .. }
        | WireMessage::RunPrPatrol { request_id, .. }
        | WireMessage::GetTaskRoutingPolicy { request_id, .. }
        | WireMessage::UpdateTaskRoutingPolicy { request_id, .. }
        | WireMessage::RefreshRecommendedTaskRouting { request_id, .. }
        | WireMessage::ListCliHarnesses { request_id, .. }
        | WireMessage::UpdateCliHarnesses { request_id, .. }
        | WireMessage::RefreshHostCapabilities { request_id, .. }
        | WireMessage::InstallCliHarness { request_id, .. }
        | WireMessage::CancelCliHarnessInstall { request_id, .. }
        | WireMessage::UninstallCliHarness { request_id, .. }
        | WireMessage::ResolveTaskRoute { request_id, .. }
        | WireMessage::ListAccountSlots { request_id, .. }
        | WireMessage::CreateAccountSlot { request_id, .. }
        | WireMessage::DeleteAccountSlot { request_id, .. }
        | WireMessage::SetDefaultAccountSlot { request_id, .. }
        | WireMessage::RenameAccountSlot { request_id, .. }
        | WireMessage::SetAccountFailoverPolicy { request_id, .. }
        | WireMessage::SwitchConversationAccount { request_id, .. }
        | WireMessage::ReconcileConversationFailover { request_id, .. }
        | WireMessage::StartAccountSlotLogin { request_id, .. }
        | WireMessage::SubmitAccountSlotLoginCode { request_id, .. }
        | WireMessage::CancelAccountSlotLogin { request_id, .. }
        // Workspace filesystem, scripts, board, worktree handoff, organizer
        | WireMessage::ListDirectory { request_id, .. }
        | WireMessage::RenameWorkspace { request_id, .. }
        | WireMessage::ArchiveWorkspace { request_id, .. }
        | WireMessage::UnarchiveWorkspace { request_id, .. }
        | WireMessage::ListWorkspaceScripts { request_id, .. }
        | WireMessage::StartWorkspaceScript { request_id, .. }
        | WireMessage::StopWorkspaceScript { request_id, .. }
        | WireMessage::ListWorkspaceFiles { request_id, .. }
        | WireMessage::SearchWorkspaceSymbols { request_id, .. }
        | WireMessage::ReadWorkspaceFile { request_id, .. }
        | WireMessage::ReadMediaRange { request_id, .. }
        | WireMessage::WriteWorkspaceFile { request_id, .. }
        | WireMessage::CreateWorkspaceEntry { request_id, .. }
        | WireMessage::RenameWorkspaceEntry { request_id, .. }
        | WireMessage::DeleteWorkspaceEntry { request_id, .. }
        | WireMessage::GetWorkspaceBoard { request_id, .. }
        | WireMessage::UpdateWorkspaceBoard { request_id, .. }
        | WireMessage::ListWorkspaceEvents { request_id, .. }
        | WireMessage::UpdateWorkspaceGoal { request_id, .. }
        | WireMessage::ResetWorkspaceBoard { request_id, .. }
        | WireMessage::ResolveWorkspaceConflict { request_id, .. }
        | WireMessage::MergeWorkspaces { request_id, .. }
        | WireMessage::OrganizeProjectWorkspaces { request_id, .. }
        | WireMessage::PreviewWorktreeHandoff { request_id, .. }
        | WireMessage::ExecuteWorktreeHandoff { request_id, .. }
        // Git inspection & mutations
        | WireMessage::GetGitStatus { request_id, .. }
        | WireMessage::InspectGitRepos { request_id, .. }
        | WireMessage::GetGitDiff { request_id, .. }
        | WireMessage::GitStageFiles { request_id, .. }
        | WireMessage::GitUnstageFiles { request_id, .. }
        | WireMessage::GitApplyHunk { request_id, .. }
        | WireMessage::GitDiscardFiles { request_id, .. }
        | WireMessage::GitCommit { request_id, .. }
        | WireMessage::GitPush { request_id, .. }
        | WireMessage::GitCreatePr { request_id, .. }
        | WireMessage::GitStashList { request_id, .. }
        | WireMessage::GitStashPush { request_id, .. }
        | WireMessage::GitStashApply { request_id, .. }
        | WireMessage::GitStashPop { request_id, .. }
        | WireMessage::GitStashDrop { request_id, .. }
        | WireMessage::GitRebaseStatus { request_id, .. }
        | WireMessage::GitRebaseStart { request_id, .. }
        | WireMessage::GitRebaseContinue { request_id, .. }
        | WireMessage::GitRebaseAbort { request_id, .. }
        | WireMessage::GitRebaseSkip { request_id, .. }
        | WireMessage::GitListConflicts { request_id, .. }
        | WireMessage::GitResolveConflict { request_id, .. }
        | WireMessage::GitPrStatus { request_id, .. }
        | WireMessage::GitGenerateCommitMessage { request_id, .. }
        | WireMessage::GitListBranches { request_id, .. }
        | WireMessage::GitCheckoutBranch { request_id, .. }
        // Project Memory & Instructions
        | WireMessage::ListProjectMemories { request_id, .. }
        | WireMessage::ConfirmProjectMemory { request_id, .. }
        | WireMessage::DeleteProjectMemory { request_id, .. }
        | WireMessage::RecallProjectMemories { request_id, .. }
        | WireMessage::ListInstructionFiles { request_id, .. }
        | WireMessage::ReadInstructionFile { request_id, .. }
        | WireMessage::SaveInstructionFile { request_id, .. }
        // Artifacts & MCP resource/tool execution
        | WireMessage::ListArtifacts { request_id, .. }
        | WireMessage::GetArtifact { request_id, .. }
        | WireMessage::DeleteArtifact { request_id, .. }
        | WireMessage::ReadMcpResource { request_id, .. }
        | WireMessage::CallArtifactMcpTool { request_id, .. }
        // LSP servers & workspace edits
        | WireMessage::ListLspServers { request_id, .. }
        | WireMessage::LspQuerySymbols { request_id, .. }
        | WireMessage::LspGetDiagnostics { request_id, .. }
        | WireMessage::LspGotoDefinition { request_id, .. }
        | WireMessage::LspHover { request_id, .. }
        | WireMessage::LspReferences { request_id, .. }
        | WireMessage::LspCompletion { request_id, .. }
        | WireMessage::LspCodeActionRequest { request_id, .. }
        | WireMessage::LspRename { request_id, .. }
        | WireMessage::LspApplyWorkspaceEdit { request_id, .. }
        | WireMessage::RestartLspServer { request_id, .. }
        // Goals, Monitors, Conditional Timers, Workflows, Browser automation
        | WireMessage::StartGoalRun { request_id, .. }
        | WireMessage::ListGoalRuns { request_id, .. }
        | WireMessage::ControlGoalRun { request_id, .. }
        | WireMessage::UpdateGoalRun { request_id, .. }
        | WireMessage::StartMonitorWatch { request_id, .. }
        | WireMessage::ListMonitorWatches { request_id, .. }
        | WireMessage::StopMonitorWatch { request_id, .. }
        | WireMessage::CreateConditionalTimer { request_id, .. }
        | WireMessage::ListConditionalTimers { request_id, .. }
        | WireMessage::CancelConditionalTimer { request_id, .. }
        | WireMessage::FireConditionalTimerNow { request_id, .. }
        | WireMessage::ListBrowserSessions { request_id, .. }
        | WireMessage::CreateBrowserSession { request_id, .. }
        | WireMessage::ExecuteBrowserAction { request_id, .. }
        | WireMessage::CloseBrowserSession { request_id, .. }
        | WireMessage::UpdateBrowserPolicy { request_id, .. }
        | WireMessage::StartDagWorkflow { request_id, .. }
        | WireMessage::ListWorkflowRuns { request_id, .. }
        | WireMessage::CancelWorkflowRun { request_id, .. }
        | WireMessage::SelectBestOfNWinner { request_id, .. }
        // Side sessions, Attachments, Peer bridges, Preview tunnels
        | WireMessage::StageAttachmentChunk { request_id, .. }
        | WireMessage::WarmSideSession { request_id, .. }
        | WireMessage::CancelSideQuestion { request_id, .. }
        | WireMessage::GetSideQuestionThread { request_id, .. }
        | WireMessage::ResetSideQuestionThread { request_id, .. }
        | WireMessage::PromoteSideQuestionToSession { request_id, .. }
        | WireMessage::PeerBridgeOpen { request_id, .. }
        | WireMessage::PreviewTunnelOpen { request_id, .. } => RpcAccessPolicy::MasterOnly {
            request_id: Some(*request_id),
        },
        WireMessage::UpsertEventTrigger(r) => RpcAccessPolicy::MasterOnly {
            request_id: Some(r.request_id),
        },
        WireMessage::UpsertImChannel(r) => RpcAccessPolicy::MasterOnly {
            request_id: Some(r.request_id),
        },
        WireMessage::UpsertManagedSkill(r) => RpcAccessPolicy::MasterOnly {
            request_id: Some(r.request_id),
        },
        WireMessage::UpsertPathRule(r) => RpcAccessPolicy::MasterOnly {
            request_id: Some(r.request_id),
        },
        WireMessage::CreateWorkspace(r) => RpcAccessPolicy::MasterOnly {
            request_id: Some(r.request_id),
        },
        WireMessage::UpsertProjectMemory(r) => RpcAccessPolicy::MasterOnly {
            request_id: Some(r.request_id),
        },
        WireMessage::UpsertArtifact(r) => RpcAccessPolicy::MasterOnly {
            request_id: Some(r.request_id),
        },
        WireMessage::StartBatchFanout(r) => RpcAccessPolicy::MasterOnly {
            request_id: Some(r.request_id),
        },
        WireMessage::StartBestOfN(r) => RpcAccessPolicy::MasterOnly {
            request_id: Some(r.request_id),
        },
        WireMessage::AskSideQuestion(r) => RpcAccessPolicy::MasterOnly {
            request_id: Some(r.request_id),
        },
        WireMessage::ReadMediaPreview(r) => RpcAccessPolicy::MasterOnly {
            request_id: Some(r.request_id),
        },

        // Master-only fire-and-forget / streaming frames without a `request_id`
        WireMessage::SyncComposerDraft { .. }
        | WireMessage::ListComposerDrafts
        | WireMessage::CancelMediaStream { .. }
        | WireMessage::PeerBridgeData { .. }
        | WireMessage::PeerBridgeClosed { .. }
        | WireMessage::PreviewTunnelData { .. }
        | WireMessage::PreviewTunnelClose { .. } => {
            RpcAccessPolicy::MasterOnly { request_id: None }
        }

        // ==================== CLIENT-ONLY (DAEMON -> CLIENT RESPONSES & EVENTS) ====================
        WireMessage::Welcome { .. }
        | WireMessage::Pong { .. }
        | WireMessage::ProjectMemoriesList { .. }
        | WireMessage::ProjectMemorySaved { .. }
        | WireMessage::ProjectMemoryDeleted { .. }
        | WireMessage::ProjectMemoryRecallResult { .. }
        | WireMessage::VoiceConfigState { .. }
        | WireMessage::VoiceTranscriptionResult { .. }
        | WireMessage::VoicePermissionResult { .. }
        | WireMessage::VoiceSpeechResult { .. }
        | WireMessage::DiscoveredProjectsSnapshot { .. }
        | WireMessage::DirectoryEntriesResponse { .. }
        | WireMessage::ModelsSnapshot { .. }
        | WireMessage::WorkspacesSnapshot { .. }
        | WireMessage::WorkspaceCreated { .. }
        | WireMessage::WorkspaceUpdated { .. }
        | WireMessage::WorkspaceFilesChanged { .. }
        | WireMessage::WorkspaceSetupProgress { .. }
        | WireMessage::WorkspaceScriptsSnapshot { .. }
        | WireMessage::WorkspaceScriptUpdated { .. }
        | WireMessage::GitStatusResponse { .. }
        | WireMessage::GitReposResponse { .. }
        | WireMessage::GitDiffResponse { .. }
        | WireMessage::GitMutationResult { .. }
        | WireMessage::GitBranchCheckedOut { .. }
        | WireMessage::GitCollabResponse { .. }
        | WireMessage::WorkspaceFilesResponse { .. }
        | WireMessage::WorkspaceSymbolsResponse { .. }
        | WireMessage::SearchMessagesResult { .. }
        | WireMessage::WorkspaceFileContentResponse(..)
        | WireMessage::WorkspaceFileWritten { .. }
        | WireMessage::WorkspaceEntryMutated { .. }
        | WireMessage::AgentsSnapshot { .. }
        | WireMessage::AgentCreated { .. }
        | WireMessage::AgentForked { .. }
        | WireMessage::AgentUpdated { .. }
        | WireMessage::AgentDeleted { .. }
        | WireMessage::PendingPermissionsSnapshot { .. }
        | WireMessage::RewindPreviewResult { .. }
        | WireMessage::AgentRewound { .. }
        | WireMessage::PersonalAgentActivitySnapshot { .. }
        | WireMessage::Ack { .. }
        | WireMessage::TimelineCatchup { .. }
        | WireMessage::TimelineHistoryPage { .. }
        | WireMessage::TimelineLive { .. }
        | WireMessage::HostRelayConfigured { .. }
        | WireMessage::TerminalsSnapshot { .. }
        | WireMessage::TerminalAttached { .. }
        | WireMessage::TerminalCaptured { .. }
        | WireMessage::ProfilesSnapshot { .. }
        | WireMessage::ProfileUpserted { .. }
        | WireMessage::SchedulesSnapshot { .. }
        | WireMessage::ScheduleCreated { .. }
        | WireMessage::ScheduleUpdated { .. }
        | WireMessage::ScheduleDeleted { .. }
        | WireMessage::ScheduleRunsSnapshot { .. }
        | WireMessage::ConnectedHostsSnapshot { .. }
        | WireMessage::ConnectedHostAdded { .. }
        | WireMessage::MeshScopeMigrated { .. }
        | WireMessage::ConnectedHostUpdated { .. }
        | WireMessage::ConnectedHostRemoved { .. }
        | WireMessage::MeshTokenIssued { .. }
        | WireMessage::MeshTokensSnapshot { .. }
        | WireMessage::OrchestrationConfigSnapshot { .. }
        | WireMessage::PersonalRouterStatusSnapshot { .. }
        | WireMessage::RouterCapabilitiesResponse { .. }
        | WireMessage::FleetRouterHostsSnapshot { .. }
        | WireMessage::HermesBridgeConfigResponse { .. }
        | WireMessage::ProjectContextResponse { .. }
        | WireMessage::OrchestrationSkillsSnapshot { .. }
        | WireMessage::ManagedSkillsSnapshot { .. }
        | WireMessage::ManagedSkillContentResponse { .. }
        | WireMessage::KeepAwakeStatusSnapshot { .. }
        | WireMessage::KeepAwakeStatusUpdated { .. }
        | WireMessage::ProviderSubagentsSnapshot { .. }
        | WireMessage::ProviderSubagentUpdated { .. }
        | WireMessage::ProviderSubagentTimelineCatchup { .. }
        | WireMessage::ProviderSubagentTimelineLive { .. }
        | WireMessage::QuotaReport { .. }
        | WireMessage::ProviderModelsSnapshot { .. }
        | WireMessage::AttachmentStaged { .. }
        | WireMessage::SideSessionWarmed { .. }
        | WireMessage::SideQuestionThreadLoaded { .. }
        | WireMessage::SideQuestionEvent { .. }
        | WireMessage::SideQuestionDelta { .. }
        | WireMessage::SideQuestionDone { .. }
        | WireMessage::HostSyncStateSnapshot { .. }
        | WireMessage::HostSyncStateUpdated { .. }
        | WireMessage::ComposerDraftUpdated { .. }
        | WireMessage::ComposerDraftsSnapshot { .. }
        | WireMessage::WorkspaceBoardSnapshot { .. }
        | WireMessage::WorkspaceBoardUpdated { .. }
        | WireMessage::WorkspaceEventsSnapshot { .. }
        | WireMessage::WorkspaceEventRecorded { .. }
        | WireMessage::ConversationHarvested { .. }
        | WireMessage::WorkspaceOrganizeProgress { .. }
        | WireMessage::AcpAgentsSnapshot { .. }
        | WireMessage::AcpAgentProbeResult { .. }
        | WireMessage::WorktreeHandoffPreviewResult { .. }
        | WireMessage::WorktreeHandoffExecuted { .. }
        | WireMessage::ArtifactsSnapshot { .. }
        | WireMessage::ArtifactContent { .. }
        | WireMessage::ArtifactUpdated { .. }
        | WireMessage::ArtifactDeleted { .. }
        | WireMessage::McpResourceResponse { .. }
        | WireMessage::ArtifactMcpToolResponse { .. }
        | WireMessage::InstructionFilesSnapshot { .. }
        | WireMessage::InstructionFileContentResponse { .. }
        | WireMessage::InstructionFileSavedResponse { .. }
        | WireMessage::ExternalMcpServersSnapshot { .. }
        | WireMessage::ExternalMcpProbeResponse { .. }
        | WireMessage::PathRulesSnapshot { .. }
        | WireMessage::MatchedPathRulesResponse { .. }
        | WireMessage::PluginsList { .. }
        | WireMessage::PluginInstalled { .. }
        | WireMessage::PluginOpResult { .. }
        | WireMessage::PluginUiRendered { .. }
        | WireMessage::LspServersSnapshot { .. }
        | WireMessage::LspSymbolsResponse { .. }
        | WireMessage::LspDiagnosticsResponse { .. }
        | WireMessage::LspLocationsResponse { .. }
        | WireMessage::LspHoverResponse { .. }
        | WireMessage::LspReferencesResponse { .. }
        | WireMessage::LspCompletionResponse { .. }
        | WireMessage::LspCodeActionResponse { .. }
        | WireMessage::LspWorkspaceEditResponse { .. }
        | WireMessage::SandboxConfig { .. }
        | WireMessage::AuditChainStatus { .. }
        | WireMessage::AuditChainExport { .. }
        | WireMessage::DiagnosticBundleReady { .. }
        | WireMessage::ExternalIdeMigrationResult { .. }
        | WireMessage::SessionUsageResponse { .. }
        | WireMessage::UsageInsightsResponse { .. }
        | WireMessage::ContextOccupancyResponse { .. }
        | WireMessage::SessionTelemetryResponse { .. }
        | WireMessage::SessionTelemetryUpdated { .. }
        | WireMessage::ControlOperationStatus { .. }
        | WireMessage::LifecycleHooksSnapshot { .. }
        | WireMessage::HookTestResultResponse { .. }
        | WireMessage::ConditionalTimerCreated { .. }
        | WireMessage::ConditionalTimersSnapshot { .. }
        | WireMessage::ConditionalTimerUpdated { .. }
        | WireMessage::ConditionalTimerEvent { .. }
        | WireMessage::FimConfigState { .. }
        | WireMessage::InlineEditPrediction { .. }
        | WireMessage::PrPatrolCompleted { .. }
        | WireMessage::GuardianConfigSnapshot { .. }
        | WireMessage::PermissionRulesSnapshot { .. }
        | WireMessage::PermissionRuleUpdated { .. }
        | WireMessage::PermissionRuleDeleted { .. }
        | WireMessage::PermissionsBatchResolved { .. }
        | WireMessage::GoalRunUpdated { .. }
        | WireMessage::GoalRunsSnapshot { .. }
        | WireMessage::GoalRunEvent { .. }
        | WireMessage::MonitorWatchUpdated { .. }
        | WireMessage::MonitorWatchesSnapshot { .. }
        | WireMessage::MonitorWatchEvent { .. }
        | WireMessage::EventTriggersSnapshot { .. }
        | WireMessage::EventTriggerTestResponse { .. }
        | WireMessage::BrowserSessionsSnapshot { .. }
        | WireMessage::BrowserSessionUpdated { .. }
        | WireMessage::BrowserActionResponse { .. }
        | WireMessage::WorkflowRunUpdated { .. }
        | WireMessage::WorkflowRunsSnapshot { .. }
        | WireMessage::WorkflowRunEvent { .. }
        | WireMessage::ImChannelsSnapshot { .. }
        | WireMessage::ImChannelTestResponse { .. }
        | WireMessage::PushDevicesSnapshot { .. }
        | WireMessage::PushTestResponse { .. }
        | WireMessage::PeerBridgeOpened { .. }
        | WireMessage::PreviewTunnelOpened { .. }
        | WireMessage::FleetVaultChanged { .. }
        | WireMessage::TaskRoutingPolicySnapshot { .. }
        | WireMessage::CliHarnessesSnapshot { .. }
        | WireMessage::CliHarnessesUpdated { .. }
        | WireMessage::HostCapabilitiesUpdated { .. }
        | WireMessage::CliHarnessInstallStarted { .. }
        | WireMessage::CliHarnessInstallUpdated { .. }
        | WireMessage::CliHarnessUninstalled { .. }
        | WireMessage::TaskRouteResolved { .. }
        | WireMessage::AccountSlotsSnapshot { .. }
        | WireMessage::AccountSlotCreated { .. }
        | WireMessage::ConversationAccountSwitched { .. }
        | WireMessage::ConversationFailoverUpdated { .. }
        | WireMessage::AccountLoginSessionUpdated { .. }
        | WireMessage::RpcError { .. } => RpcAccessPolicy::ClientOnly,
    }
}

pub(crate) fn is_agent_visible_to_session(
    auth: &SessionAuth,
    session_scope: Option<&MeshScope>,
    agent: &AgentSummary,
) -> bool {
    match auth {
        SessionAuth::MeshToken { scope, .. } => {
            let eff_mesh = session_scope
                .map(|s| s.mesh_id.as_str())
                .unwrap_or(scope.mesh_id.as_str());
            agent.mesh_scope().is_some_and(|m| m.mesh_id == eff_mesh)
        }
        // The host's root Master `pairing_secret` retains full visibility over all local agents
        // across unsynced devices while `session_scope` still isolates Mesh links & tool routing.
        SessionAuth::Master { .. } => true,
    }
}

pub(crate) async fn is_agent_id_visible_to_session_async(
    runtime: &DaemonRuntime,
    auth: &SessionAuth,
    session_scope: Option<&MeshScope>,
    agent_id: &str,
) -> bool {
    match auth {
        SessionAuth::Master { .. } => true,
        SessionAuth::MeshToken { .. } => {
            let store = Arc::clone(&runtime.store);
            let aid = agent_id.to_string();
            let ag = tokio::task::spawn_blocking(move || store.get_agent(&aid).ok().flatten())
                .await
                .ok()
                .flatten();
            ag.is_some_and(|ag| is_agent_visible_to_session(auth, session_scope, &ag))
        }
    }
}

pub(crate) fn is_schedule_visible_to_session(
    auth: &SessionAuth,
    session_scope: Option<&MeshScope>,
    schedule: &ScheduleSpec,
) -> bool {
    match auth {
        SessionAuth::MeshToken { scope, .. } => {
            let eff_mesh = session_scope
                .map(|s| s.mesh_id.as_str())
                .unwrap_or(scope.mesh_id.as_str());
            schedule
                .mesh_scope
                .as_ref()
                .is_some_and(|m| m.mesh_id == eff_mesh)
        }
        SessionAuth::Master { .. } => true,
    }
}

/// Result of enforcing the exhaustive wire security policy on an incoming `WireMessage`.
pub(crate) enum PolicyEnforcement {
    /// Allowed to proceed to RPC dispatch.
    Allow,
    /// Denied with a structured `WireMessage::RpcError` response to send back to the client.
    DenyWithReply(Box<WireMessage>),
    /// Denied silently (frame had no `request_id`, e.g., `SyncComposerDraft` / `ClientOnly` on MeshToken).
    DenyDrop,
}

/// Enforce the compile-time exhaustive [`RpcAccessPolicy`] for every incoming `WireMessage`.
///
/// Master sessions bypass SQLite lookups completely (zero per-RPC worker blocking); MeshToken
/// sessions run any required agent/schedule visibility checks via `tokio::task::spawn_blocking`.
pub(crate) async fn enforce_wire_security_policy(
    runtime: &DaemonRuntime,
    auth: &SessionAuth,
    session_scope: Option<&MeshScope>,
    req: &WireMessage,
) -> PolicyEnforcement {
    if !auth.is_mesh_token() {
        return PolicyEnforcement::Allow;
    }

    match classify_wire_rpc(req) {
        RpcAccessPolicy::PublicRead | RpcAccessPolicy::ScopedWorkspace => PolicyEnforcement::Allow,
        RpcAccessPolicy::MasterOnly {
            request_id: Some(request_id),
        } => PolicyEnforcement::DenyWithReply(Box::new(rpc_err(
            request_id,
            "mesh_token_forbidden",
            "operation is not permitted on a scoped mesh token session",
        ))),
        RpcAccessPolicy::MasterOnly { request_id: None } | RpcAccessPolicy::ClientOnly => {
            PolicyEnforcement::DenyDrop
        }
        RpcAccessPolicy::ScopedAgent {
            request_id,
            agent_id,
        } => {
            let store = Arc::clone(&runtime.store);
            let aid = agent_id.to_string();
            let ag = tokio::task::spawn_blocking(move || store.get_agent(&aid).ok().flatten())
                .await
                .ok()
                .flatten();
            if let Some(ag) = ag
                && !is_agent_visible_to_session(auth, session_scope, &ag)
            {
                return PolicyEnforcement::DenyWithReply(Box::new(rpc_err(
                    request_id,
                    "mesh_scope_forbidden",
                    format!("agent `{agent_id}` is outside this session's mesh scope"),
                )));
            }
            PolicyEnforcement::Allow
        }
        RpcAccessPolicy::ScopedAgentBatch { request_id, items } => {
            let store = Arc::clone(&runtime.store);
            let ids: Vec<String> = items.iter().map(|(aid, _)| aid.clone()).collect();
            let auth_clone = auth.clone();
            let scope_clone = session_scope.cloned();
            let forbidden_agent = tokio::task::spawn_blocking(move || {
                for aid in ids {
                    if let Ok(Some(ag)) = store.get_agent(&aid)
                        && !is_agent_visible_to_session(&auth_clone, scope_clone.as_ref(), &ag)
                    {
                        return Some(aid);
                    }
                }
                None
            })
            .await
            .ok()
            .flatten();
            if let Some(aid) = forbidden_agent {
                return PolicyEnforcement::DenyWithReply(Box::new(rpc_err(
                    request_id,
                    "mesh_scope_forbidden",
                    format!("agent `{aid}` is outside this session's mesh scope"),
                )));
            }
            PolicyEnforcement::Allow
        }
        RpcAccessPolicy::ScopedSchedule {
            request_id,
            schedule_id,
        } => {
            let store = Arc::clone(&runtime.store);
            let sid = schedule_id.to_string();
            let sched =
                tokio::task::spawn_blocking(move || store.get_schedule(&sid).ok().flatten())
                    .await
                    .ok()
                    .flatten();
            if let Some(sched) = sched
                && !is_schedule_visible_to_session(auth, session_scope, &sched)
            {
                return PolicyEnforcement::DenyWithReply(Box::new(rpc_err(
                    request_id,
                    "mesh_scope_forbidden",
                    format!("schedule `{schedule_id}` is outside this session's mesh scope"),
                )));
            }
            PolicyEnforcement::Allow
        }
    }
}
