use orbit_client_core::contract::{RewindPreviewFileView, RewindPreviewView};
use orbit_client_core::render::{
    DiffFileView, DiffLineKind, DiffLineView, HighlightedCodeView, TerminalRowView,
    TerminalScreenDeltaView, TerminalSpanView, highlight_workspace_code_capped,
};
use orbit_client_core::viewmodel::project_git_review_for_mode;
use orbit_ohos::dto::OhosUpdateAgentPayload;
use orbit_protocol::{
    ContextOccupancyBreakdown, ContextSegment, ControlOperationItemView,
    ControlOperationStatusView, ExternalMcpServerRecord, InstalledPluginView, ManagedSkillRecord,
    McpProbeResult, McpServerScope, McpToolSummary, McpTransportKind, MemoryCategory, MemoryStatus,
    OrbitPluginCapabilities, OrbitPluginManifest, OrbitPluginMcpOp, OrbitPluginUiSlot,
    OrbitPluginUiSlotDecl, ProjectMemoryItem, QuotaDepletionForecast, RewindCheckpointKind,
    SandboxPolicy, SkillSource, UsageDailyPoint, UsageInsightsSnapshot, UsageModelBreakdown,
    UsageProjectBreakdown,
};
use serde_json::{Value, to_value};
use std::collections::{BTreeMap, HashMap};
use std::error::Error;

pub(super) fn extra_contracts(host: &str) -> Result<Vec<(String, Value)>, Box<dyn Error>> {
    let rewind_preview = RewindPreviewView {
        agent_id: "ag_1".into(),
        to_seq: 6,
        checkpoint_kind: RewindCheckpointKind::GitTree,
        files: vec![RewindPreviewFileView {
            path: "README.md".into(),
            action: "modify".into(),
            additions: 1,
            deletions: 1,
            reverse_unified_diff: "--- a/README.md\n+++ b/README.md\n@@ -1 +1 @@\n-new\n+old\n"
                .into(),
            has_external_conflict: true,
            diff_file: Some(DiffFileView {
                path: "README.md".into(),
                additions: 1,
                deletions: 1,
                lines: std::sync::Arc::new(vec![DiffLineView {
                    kind: DiffLineKind::Added,
                    old_line: None,
                    new_line: Some(1),
                    content: "old".into(),
                    tokens: vec![],
                    inline_changes: vec![],
                }]),
            }),
        }],
        external_conflicts: vec!["README.md".into()],
        safety_warnings: None,
    };
    let context_occupancy = ContextOccupancyBreakdown {
        agent_id: "ag_1".into(),
        model: "claude-opus-5-5".into(),
        context_window_tokens: 200_000,
        total_used_tokens: 140_000,
        occupancy_percent: 70.0,
        level: orbit_protocol::ContextOccupancyLevel::Warning,
        segments: vec![ContextSegment {
            category: "history".into(),
            label: "Conversation".into(),
            tokens: 140_000,
            percent: 70.0,
        }],
        top_consumers: Vec::new(),
    };
    let mut labels = HashMap::new();
    labels.insert("role".into(), "reviewer".into());
    let update_agent_req = OhosUpdateAgentPayload {
        host_id: host.into(),
        agent_id: "ag_1".into(),
        title: Some("Renamed".into()),
        model: Some("claude-opus-5-5".into()),
        effort: Some("high".into()),
        fast_mode: Some(false),
        mode: Some("accept_edits".into()),
        labels: Some(labels),
        handle: Some("reviewer".into()),
    };
    let control_op_status = ControlOperationStatusView {
        found: true,
        op_id: "ctrl_sample_01".into(),
        agent_id: Some("ag_1".into()),
        aggregate_status: "partially_applied".into(),
        error: Some("session/set_model rejected (-32602): model unavailable".into()),
        items: vec![
            ControlOperationItemView {
                item_index: 0,
                method: "session/set_mode".into(),
                field: "mode".into(),
                target_value: "\"plan\"".into(),
                rpc_id: "101".into(),
                rpc_id_num: 101,
                status: "applied".into(),
                error: None,
                resolved_at_shim_seq: 42,
            },
            ControlOperationItemView {
                item_index: 1,
                method: "session/set_model".into(),
                field: "model".into(),
                target_value: "bad-model".into(),
                rpc_id: "102".into(),
                rpc_id_num: 102,
                status: "rejected".into(),
                error: Some("session/set_model rejected (-32602): model unavailable".into()),
                resolved_at_shim_seq: 43,
            },
        ],
    };
    Ok(vec![
        ("RewindPreviewView".into(), to_value(rewind_preview)?),
        (
            "ContextOccupancyBreakdownView".into(),
            to_value(context_occupancy)?,
        ),
        ("UpdateAgentRequestView".into(), to_value(update_agent_req)?),
        (
            "ControlOperationStatusView".into(),
            to_value(control_op_status)?,
        ),
        (
            "TerminalScreenDeltaView".into(),
            to_value(TerminalScreenDeltaView {
                revision: 2,
                slot: 1,
                reset: false,
                cols: 80,
                rows: 24,
                cursor_row: 1,
                cursor_col: 0,
                changed_rows: vec![TerminalRowView {
                    row_index: 0,
                    spans: vec![TerminalSpanView {
                        text: "ready".into(),
                        fg_hex: "#E2E8F0".into(),
                        bg_hex: None,
                        bold: false,
                        underline: false,
                        inverse: false,
                    }],
                }],
                scrollback_lines: Some(vec!["line 1".into()]),
            })?,
        ),
        (
            "HighlightedCodeView".into(),
            to_value(HighlightedCodeView {
                ..highlight_workspace_code_capped("rust", "fn main() {}\n", 250)
            })?,
        ),
        (
            "GitReviewView".into(),
            to_value(project_git_review_for_mode(
                1, host, "/repo", None, "", None, false, 0,
            ))?,
        ),
        (
            "UsageInsightsSnapshotView".into(),
            to_value(UsageInsightsSnapshot {
                days: 7,
                total_cost_usd: 1.42,
                total_cache_savings_usd: 0.35,
                total_input_tokens: 120_000,
                total_output_tokens: 24_000,
                total_cache_read_tokens: 48_000,
                total_cache_write_tokens: 8_000,
                total_turns: 14,
                daily: vec![UsageDailyPoint {
                    date: "2026-11-28".into(),
                    input_tokens: 120_000,
                    output_tokens: 24_000,
                    cache_read_tokens: 48_000,
                    cache_write_tokens: 8_000,
                    cost_usd: 1.42,
                    turns: 14,
                }],
                by_model: vec![UsageModelBreakdown {
                    provider: "claude".into(),
                    model: "claude-sonnet-4".into(),
                    input_tokens: 120_000,
                    output_tokens: 24_000,
                    cache_read_tokens: 48_000,
                    cache_write_tokens: 8_000,
                    cost_usd: 1.42,
                    turns: 14,
                }],
                by_project: vec![UsageProjectBreakdown {
                    workspace_cwd: "/repo".into(),
                    cost_usd: 1.42,
                    total_tokens: 200_000,
                    turns: 14,
                }],
                forecasts: vec![QuotaDepletionForecast {
                    provider: "claude".into(),
                    account_slot_id: None,
                    window_label: "5h".into(),
                    remaining_percent: 68.5,
                    burn_rate_pct_per_hour: 4.2,
                    estimated_depletion_secs: Some(58_000),
                    resets_in_secs: Some(10_800),
                    likely_to_exhaust_before_reset: false,
                }],
            })?,
        ),
        (
            "ExternalMcpServerRecordView".into(),
            to_value(ExternalMcpServerRecord {
                id: "orbit_user:filesystem".into(),
                name: "filesystem".into(),
                scope: McpServerScope::OrbitUser,
                transport: McpTransportKind::Stdio {
                    command: "npx".into(),
                    args: vec![
                        "-y".into(),
                        "@modelcontextprotocol/server-filesystem".into(),
                    ],
                },
                env_keys: vec!["API_TOKEN".into()],
                masked_env: BTreeMap::from([("API_TOKEN".into(), "••••••".into())]),
                masked_headers: BTreeMap::new(),
                enabled: true,
                editable: true,
                source_path: "~/.orbit/mcp.json".into(),
                last_probe: Some(McpProbeResult {
                    ok: true,
                    server_name: Some("filesystem".into()),
                    server_version: Some("1.0.0".into()),
                    protocol_version: Some("2025-03-26".into()),
                    tools: vec![McpToolSummary {
                        name: "read_file".into(),
                        description: "Read workspace file".into(),
                    }],
                    prompts: Vec::new(),
                    latency_ms: 42,
                    error: None,
                    probed_at_ms: 1_760_000_000_000,
                }),
            })?,
        ),
        (
            "ManagedSkillRecordView".into(),
            to_value(ManagedSkillRecord {
                id: "orbit_user:review".into(),
                slug: "review".into(),
                name: "Code Review".into(),
                description: "Inspect pull request diffs".into(),
                source: SkillSource::OrbitUser,
                path: "~/.orbit/skills/review/SKILL.md".into(),
                enabled: true,
                editable: true,
                triggers: vec!["review".into()],
                allowed_tools: vec!["Read".into()],
                has_scripts: false,
                has_references: true,
                approx_tokens: 420,
                updated_at_ms: 1_760_000_000_000,
                argument_hint: Some("[pr-number]".into()),
                is_command: false,
            })?,
        ),
        (
            "ProjectMemoryItemView".into(),
            to_value(ProjectMemoryItem {
                id: "mem-1".into(),
                workspace_root: "/repo".into(),
                title: "Use Orbit tokens".into(),
                content: "Always route colors through $r('app.color.*').".into(),
                category: MemoryCategory::Convention,
                status: MemoryStatus::Confirmed,
                confidence: 0.95,
                file_paths: vec!["apps/harmony/AGENTS.md".into()],
                tags: vec!["harmony".into()],
                source_provider: Some("claude".into()),
                source_agent_id: Some("ag-1".into()),
                source_path: None,
                access_count: 3,
                created_at_ms: 1_760_000_000_000,
                updated_at_ms: 1_760_000_001_000,
                last_accessed_ms: 1_760_000_002_000,
            })?,
        ),
        (
            "InstalledPluginView".into(),
            to_value(InstalledPluginView {
                manifest: OrbitPluginManifest {
                    id: "orbit-lint".into(),
                    name: "Orbit Lint".into(),
                    version: "1.0.0".into(),
                    description: "Checks workspace hygiene".into(),
                    author: Some("Orbit".into()),
                    wasm_entry: "plugin.wasm".into(),
                    capabilities: OrbitPluginCapabilities {
                        fs_read_globs: vec!["src/**".into()],
                        http_domains: vec![],
                        hook_events: vec!["pre_tool_use".into()],
                        max_fuel: Some(1_000_000),
                        max_memory_bytes: Some(1_048_576),
                    },
                    mcp_ops: vec![OrbitPluginMcpOp {
                        name: "lint_check".into(),
                        description: "Run lint check".into(),
                    }],
                    ui_slots: vec![OrbitPluginUiSlotDecl {
                        slot: OrbitPluginUiSlot::SettingsPanel,
                        title: "Lint".into(),
                    }],
                },
                enabled: true,
            })?,
        ),
        (
            "SandboxPolicyView".into(),
            to_value(SandboxPolicy::default())?,
        ),
    ])
}
