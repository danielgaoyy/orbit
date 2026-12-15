//! Typed reply conversions for RPCs with no other inbound side effects.

use orbit_protocol::{InlineEditResult, ResolvePermissionsBatchResult, WireMessage};

use crate::app_core::state::{AttachmentStageAck, RawFileReadResponse};
use crate::app_core::{
    GuardianConfigSnapshotView, ImChannelTestResultView, ImChannelsSnapshotView,
    ManagedSkillContentView, PushDevicesSnapshotView, PushTestResultView,
};
use crate::contract::{
    BrowserActionResponseView, BrowserSessionsSnapshotView, EventTriggersSnapshotView,
    InstructionFileContentView, InstructionFileSavedView, InstructionFilesSnapshotView,
    LifecycleHooksSnapshotView, MatchedPathRulesView, WorkspaceEntryMutationResultView,
    WorkspaceFileWriteResultView,
};

use super::PendingRpcTable;

macro_rules! resolve_rpc_match {
    (
        $pending_rpcs:expr, $msg:expr,
        $( $var:ident { $req_id:ident, $($field:ident),* $(,)? $(..)? } => $val:expr ),* $(,)?
    ) => {
        match $msg {
            $(
                WireMessage::$var { request_id: $req_id, $($field,)* .. } => {
                    $pending_rpcs.resolve_with($req_id, || $val);
                    return None;
                }
            )*
            other => Some(other),
        }
    };
}

pub(in crate::app_core) fn try_resolve_simple_rpc(
    host_id: &str,
    profile_host_id: &str,
    pending_rpcs: &mut PendingRpcTable,
    msg: WireMessage,
) -> Option<WireMessage> {
    if let WireMessage::WorkspaceFileContentResponse(resp) = msg {
        let orbit_protocol::WorkspaceFileContentResponsePayload {
            request_id,
            resolved_path,
            content_kind,
            mime_type,
            content,
            size_bytes,
            truncated,
            etag,
            mtime_unix_ms,
            writable,
            line_ending,
            offset_bytes,
            next_offset_bytes,
            etag_mismatch,
            ..
        } = *resp;
        pending_rpcs.resolve_with(request_id, || RawFileReadResponse {
            resolved_path,
            content_kind,
            mime_type,
            content,
            size_bytes,
            truncated,
            etag,
            mtime_unix_ms,
            writable,
            line_ending,
            offset_bytes,
            next_offset_bytes,
            etag_mismatch,
        });
        return None;
    }
    resolve_rpc_match!(
        pending_rpcs,
        msg,
        WorktreeHandoffPreviewResult { request_id, preview } => *preview,
        AcpAgentProbeResult { request_id, result } => *result,
        ExternalMcpServersSnapshot { request_id, servers } => servers,
        ExternalMcpProbeResponse { request_id, result, .. } => *result,
        McpResourceResponse { request_id, content, .. } => *content,
        ArtifactMcpToolResponse { request_id, outcome, .. } => outcome,
        GitCollabResponse { request_id, payload, .. } => *payload,
        SearchMessagesResult { request_id, hits } => hits,
        WorkspaceSymbolsResponse { request_id, symbols, truncated, .. } => (symbols, truncated),
        LspServersSnapshot { request_id, servers, .. } => servers,
        LspSymbolsResponse { request_id, symbols, .. } => symbols,
        LspDiagnosticsResponse { request_id, diagnostics, .. } => diagnostics,
        LspLocationsResponse { request_id, locations, .. } => locations,
        LspHoverResponse { request_id, hover, .. } => hover,
        LspReferencesResponse { request_id, references, .. } => references,
        LspCompletionResponse { request_id, items, .. } => items,
        LspCodeActionResponse { request_id, actions, .. } => actions,
        LspWorkspaceEditResponse { request_id, result, .. } => result,
        UsageInsightsResponse { request_id, snapshot } => *snapshot,
        TaskRouteResolved { request_id, decision } => *decision,
        ContextOccupancyResponse { request_id, breakdown } => breakdown,
        SessionTelemetryResponse { request_id, telemetry } => *telemetry,
        ControlOperationStatus { request_id, status } => status,
        HookTestResultResponse { request_id, record } => *record,
        EventTriggerTestResponse { request_id, delivery } => *delivery,
        FimConfigState { request_id, config } => config,
        PrPatrolCompleted { request_id, report } => *report,
        PermissionRulesSnapshot { request_id, rules } => rules,
        PermissionRuleUpdated { request_id, rule } => rule,
        PermissionRuleDeleted { request_id, deleted, .. } => deleted,
        PersonalRouterStatusSnapshot { request_id, status } => *status,
        RouterCapabilitiesResponse { request_id, capabilities } => *capabilities,
        FleetRouterHostsSnapshot { request_id, hosts } => hosts,
        HermesBridgeConfigResponse { request_id, bundle } => *bundle,
        BrowserSessionUpdated { request_id, session } => *session,
        PreviewTunnelOpened { request_id, target_port, .. } => target_port,
        ManagedSkillContentResponse { request_id, skill_id, content, etag } => {
            ManagedSkillContentView { skill_id, content, etag }
        },
        WorkspaceFileWritten { request_id, cwd, path, etag, size_bytes, mtime_unix_ms, conflict } => {
            WorkspaceFileWriteResultView {
                host_id: profile_host_id.to_string(),
                cwd,
                path,
                etag,
                size_bytes,
                mtime_unix_ms,
                conflict: conflict.map(|c| *c),
            }
        },
        WorkspaceEntryMutated { request_id, cwd, path, new_path, action } => {
            WorkspaceEntryMutationResultView {
                host_id: profile_host_id.to_string(),
                cwd,
                path,
                new_path,
                action,
            }
        },
        InstructionFilesSnapshot { request_id, cwd, files, total_tokens, merged_preview } => {
            InstructionFilesSnapshotView {
                host_id: profile_host_id.to_string(),
                cwd,
                files,
                total_tokens,
                merged_preview,
            }
        },
        InstructionFileContentResponse { request_id, cwd, path, content, etag, exists } => {
            InstructionFileContentView {
                host_id: profile_host_id.to_string(),
                cwd,
                path,
                content,
                etag,
                exists,
            }
        },
        InstructionFileSavedResponse { request_id, cwd, path, etag, size_bytes, approx_tokens } => {
            InstructionFileSavedView {
                host_id: profile_host_id.to_string(),
                cwd,
                path,
                etag,
                size_bytes,
                approx_tokens,
            }
        },
        MatchedPathRulesResponse { request_id, cwd, matched, injected_markdown, total_tokens } => {
            MatchedPathRulesView {
                host_id: profile_host_id.to_string(),
                cwd,
                matched,
                injected_markdown,
                total_tokens,
            }
        },
        LifecycleHooksSnapshot { request_id, hooks, recent_executions, project_hooks_trusted } => {
            LifecycleHooksSnapshotView { hooks, recent_executions, project_hooks_trusted }
        },
        EventTriggersSnapshot { request_id, triggers, recent_deliveries, base_webhook_url } => {
            EventTriggersSnapshotView { triggers, recent_deliveries, base_webhook_url }
        },
        InlineEditPrediction { request_id, completion, latency_ms, source } => {
            InlineEditResult { request_id, completion, latency_ms, source }
        },
        GuardianConfigSnapshot { request_id, config, recent_audits } => {
            GuardianConfigSnapshotView { config, recent_audits }
        },
        PermissionsBatchResolved { request_id, resolved_count, skipped_count, skipped_reasons } => {
            ResolvePermissionsBatchResult { resolved_count, skipped_count, skipped_reasons }
        },
        ImChannelsSnapshot { request_id, channels, bindings, base_webhook_url } => {
            ImChannelsSnapshotView { channels, bindings, base_webhook_url }
        },
        ImChannelTestResponse { request_id, ok, detail } => {
            ImChannelTestResultView { ok, detail }
        },
        PushDevicesSnapshot { request_id, devices, preferences } => {
            PushDevicesSnapshotView { devices, preferences }
        },
        PushTestResponse { request_id, attempted, delivered, detail } => {
            PushTestResultView { attempted, delivered, detail }
        },
        BrowserSessionsSnapshot { request_id, sessions, policy, chrome_binary } => {
            BrowserSessionsSnapshotView {
                host_id: host_id.to_string(),
                sessions,
                policy,
                chrome_binary,
            }
        },
        BrowserActionResponse {
            request_id,
            session,
            elements,
            screenshot_base64,
            text_excerpt,
            captcha_detected,
            picked_element,
        } => BrowserActionResponseView {
            host_id: host_id.to_string(),
            session: *session,
            elements,
            screenshot_base64,
            text_excerpt,
            captcha_detected,
            picked_element: picked_element.map(|p| *p),
        },
        AttachmentStaged { request_id, completed, path, filename, size_bytes, .. } => {
            AttachmentStageAck { completed, path, filename, size_bytes }
        },
    )
}
