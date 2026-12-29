//! Automated Cross-Platform Golden Conformance Vector Generator & Verifier (`RFC §5.1 #3`).
//!
//! Exports deterministic JSON conformance suites to `<repo>/tests/conformance/*.json` directly from
//! Rust's authoritative domain engines so Swift (`OrbitAppleKit`), Kotlin (`apps/android`), and
//! HarmonyOS (`apps/harmony`) run identical parity checks in CI:
//! 1. `turn-and-steer-grouping.json` (30 vectors)
//! 2. `sidebar-recency-and-attention.json` (28 vectors)
//! 3. `slash-command-kernel.json` (28 vectors)
//! 4. `streaming-markdown-and-utf16.json` (28 vectors)
//! 5. `binary-abi-and-tlv.json` (14 vectors)

use std::path::Path;

use chrono::{TimeZone, Utc};
use orbit_client_core::composer::command_kernel::{
    CommandCatalogQuery, ResolveSlashInputRequest, RuntimeMcpPromptInput,
    RuntimeProviderCommandInput, query_slash_commands, resolve_slash_input,
};
use orbit_ffi_c::{
    OrbitPagePool, OrbitRecordHeaderC, OrbitStreamKind, PageBuilder, StagedRecordInput,
};
use orbit_protocol::{
    AgentMessageDeliveryStatus, AgentMessageKind, AgentMessageSessionKind, AgentStatus,
    AgentWaitingSummary, BackgroundTaskInfo, GuardianAssessment, GuardianDecision,
    GuardianRiskLevel, ManagedSkillRecord, PermissionCheckpointRef, PlanApprovalPayload,
    PromptBadge, ProviderKind, QuestionItem, SessionMode, SkillSource, TimelineEvent,
    TimelinePayload, ToolCallDetail, ToolCallStatus, split_payload_for_record,
};
use orbit_syntax::{
    OrbitLineLexState, OrbitMarkdownSpanC, OrbitSyntaxLang, OrbitSyntaxTokenC, highlight_code_into,
    scan_markdown_spans,
};
use serde::{Deserialize, Serialize};

use crate::turn_index::{TurnStepIndex, build_turn_step_index};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TurnGroupingVector {
    pub id: String,
    pub description: String,
    pub events: Vec<TimelineEvent>,
    pub expected: TurnStepIndex,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SidebarSortInputThread {
    pub host_id: String,
    pub agent_id: String,
    pub created_at_ms: i64,
    pub updated_at_ms: i64,
    pub last_human_prompt_at_ms: Option<i64>,
    pub needs_attention: bool,
    pub is_pinned: bool,
    pub pinned_order: i32,
    pub is_subagent: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SidebarOrderingVector {
    pub id: String,
    pub threads: Vec<SidebarSortInputThread>,
    pub expected_pinned_keys: Vec<String>,
    pub expected_attention_keys: Vec<String>,
    pub expected_recent_keys: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SlashCommandVector {
    pub id: String,
    pub input: String,
    pub query_prefix: String,
    pub top_suggestion_names: Vec<String>,
    pub resolved_action_kind: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SyntaxAndUtf16Vector {
    pub id: String,
    pub lang: String,
    pub is_markdown: bool,
    pub is_streaming: bool,
    pub source_utf8: String,
    pub expected_total_utf16_units: u32,
    pub expected_healed_tail: bool,
    pub expected_spans: Vec<[u32; 5]>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BinaryAbiTlvVector {
    pub id: String,
    pub record_kind: u16,
    pub aux_codec: u16,
    pub page_hex: String,
    pub expected_seq: u64,
    pub expected_primary_utf8: String,
}

fn hex_encode(bytes: &[u8]) -> String {
    let mut s = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        use std::fmt::Write as _;
        let _ = write!(s, "{b:02x}");
    }
    s
}

/// Authoritative sidebar partition & recency sort rule (`docs/architecture/client-bridge.md §2`):
/// - Internal `Subagent` threads never appear as standalone top-level sidebar rows.
/// - `Pinned` deduplicates by `(host_id, agent_id)` ordered by `pinned_order` ASC, tie-break key.
/// - `Needs Attention` sorts by `updated_at_ms` DESC, tie-break `agent_id` ASC.
/// - `Recent` sorts strictly by monotonic `last_human_prompt_at_ms.unwrap_or(created_at_ms)` DESC,
///   tie-break `agent_id` ASC (never reordered by assistant streaming `updated_at_ms`!).
pub fn evaluate_sidebar_ordering(
    threads: &[SidebarSortInputThread],
) -> (Vec<String>, Vec<String>, Vec<String>) {
    let visible: Vec<&SidebarSortInputThread> = threads.iter().filter(|t| !t.is_subagent).collect();

    let mut pinned: Vec<&SidebarSortInputThread> =
        visible.iter().copied().filter(|t| t.is_pinned).collect();
    pinned.sort_by(|a, b| {
        a.pinned_order
            .cmp(&b.pinned_order)
            .then_with(|| a.host_id.cmp(&b.host_id))
            .then_with(|| a.agent_id.cmp(&b.agent_id))
    });
    let mut pinned_keys = Vec::new();
    for t in pinned {
        let key = format!("{}:{}", t.host_id, t.agent_id);
        if !pinned_keys.contains(&key) {
            pinned_keys.push(key);
        }
    }

    let mut attention: Vec<&SidebarSortInputThread> = visible
        .iter()
        .copied()
        .filter(|t| t.needs_attention)
        .collect();
    attention.sort_by(|a, b| {
        b.updated_at_ms
            .cmp(&a.updated_at_ms)
            .then_with(|| a.agent_id.cmp(&b.agent_id))
            .then_with(|| a.host_id.cmp(&b.host_id))
    });
    let attention_keys = attention
        .into_iter()
        .map(|t| format!("{}:{}", t.host_id, t.agent_id))
        .collect();

    let mut recent: Vec<&SidebarSortInputThread> = visible;
    recent.sort_by(|a, b| {
        let a_ts = a.last_human_prompt_at_ms.unwrap_or(a.created_at_ms);
        let b_ts = b.last_human_prompt_at_ms.unwrap_or(b.created_at_ms);
        b_ts.cmp(&a_ts)
            .then_with(|| a.agent_id.cmp(&b.agent_id))
            .then_with(|| a.host_id.cmp(&b.host_id))
    });
    let recent_keys = recent
        .into_iter()
        .map(|t| format!("{}:{}", t.host_id, t.agent_id))
        .collect();

    (pinned_keys, attention_keys, recent_keys)
}

pub fn generate_turn_grouping_vectors() -> Vec<TurnGroupingVector> {
    let ts = |sec: i64| {
        Utc.timestamp_opt(1_770_000_000 + sec, 0)
            .single()
            .unwrap_or_default()
    };
    let mut out = Vec::with_capacity(30);

    // Vector 1: Mid-turn human steer (`Dispatched` -> binds into running `turn_1` after earlier tool, before later reply)
    {
        let events = vec![
            TimelineEvent {
                seq: 1,
                epoch: 1,
                agent_id: "ag_1".into(),
                turn_id: Some("turn_1".into()),
                timestamp: ts(1),
                payload: TimelinePayload::UserPrompt {
                    message_id: "m_1".into(),
                    text: "Refactor IPC".into(),
                    badges: Vec::new(),
                },
            },
            TimelineEvent {
                seq: 2,
                epoch: 1,
                agent_id: "ag_1".into(),
                turn_id: Some("turn_1".into()),
                timestamp: ts(2),
                payload: TimelinePayload::ToolCall {
                    call_id: "c_1".into(),
                    status: ToolCallStatus::Completed,
                    detail: ToolCallDetail::FileRead {
                        path: "src/lib.rs".into(),
                        start_line: Some(1),
                        end_line: Some(50),
                    },
                    background_task: None,
                },
            },
            TimelineEvent {
                seq: 3,
                epoch: 1,
                agent_id: "ag_1".into(),
                turn_id: None,
                timestamp: ts(3),
                payload: TimelinePayload::UserPrompt {
                    message_id: "m_steer".into(),
                    text: "Also enforce 0600 permissions".into(),
                    badges: Vec::new(),
                },
            },
            TimelineEvent {
                seq: 4,
                epoch: 1,
                agent_id: "ag_1".into(),
                turn_id: Some("turn_1".into()),
                timestamp: ts(3),
                payload: TimelinePayload::AgentMessageDeliveryUpdated {
                    message_id: "m_steer".into(),
                    status: AgentMessageDeliveryStatus::Dispatched,
                    delivery_turn_id: Some("turn_1".into()),
                    blocking_turn_id: None,
                    timestamp_ms: 1_770_000_003_000,
                },
            },
            TimelineEvent {
                seq: 5,
                epoch: 1,
                agent_id: "ag_1".into(),
                turn_id: Some("turn_1".into()),
                timestamp: ts(4),
                payload: TimelinePayload::AssistantMessage {
                    item_id: "a_1".into(),
                    text: "Done with 0600 atomic rename.".into(),
                    streaming: false,
                },
            },
        ];
        let expected = build_turn_step_index(&events, AgentMessageSessionKind::PrimaryConversation);
        out.push(TurnGroupingVector {
            id: "steer_dispatched_mid_turn".into(),
            description: "Confirmed Dispatched steer binds into running turn_1 while preserving both outline anchors".into(),
            events,
            expected,
        });
    }

    // Vectors 2..=30: Systematic parameterized permutations (unconfirmed queued steer stays separate turn,
    // multi-tool failure/running StepGroup counts, `/compact` compaction turn flag, peer chatter suppression,
    // streaming assistant flag, permission request/resolve gating)
    for case_idx in 2..=30u64 {
        let steer_confirmed = case_idx % 3 == 0;
        let has_failure = case_idx % 2 == 0;
        let is_streaming = case_idx % 4 == 1;
        let is_compact = case_idx % 7 == 0;
        let tool_count = ((case_idx % 4) + 1) as usize;

        let mut events = Vec::new();
        let mut seq = 1u64;
        events.push(TimelineEvent {
            seq,
            epoch: 1,
            agent_id: format!("ag_{case_idx}"),
            turn_id: Some("t_a".into()),
            timestamp: ts(seq as i64),
            payload: TimelinePayload::UserPrompt {
                message_id: "p_a".into(),
                text: if is_compact {
                    "/compact preserve ABI decisions".into()
                } else {
                    format!("Execute task #{case_idx}")
                },
                badges: Vec::new(),
            },
        });
        seq += 1;

        for t in 0..tool_count {
            let status = if has_failure && t == 0 {
                ToolCallStatus::Failed
            } else if is_streaming && t + 1 == tool_count {
                ToolCallStatus::Running
            } else {
                ToolCallStatus::Completed
            };
            events.push(TimelineEvent {
                seq,
                epoch: 1,
                agent_id: format!("ag_{case_idx}"),
                turn_id: Some("t_a".into()),
                timestamp: ts(seq as i64),
                payload: TimelinePayload::ToolCall {
                    call_id: format!("call_{t}"),
                    status,
                    detail: ToolCallDetail::Shell {
                        command: format!("cargo check --case {t}"),
                        cwd: None,
                        exit_code: Some(if status == ToolCallStatus::Failed {
                            1
                        } else {
                            0
                        }),
                        output_preview: None,
                    },
                    background_task: None,
                },
            });
            seq += 1;
        }

        events.push(TimelineEvent {
            seq,
            epoch: 1,
            agent_id: format!("ag_{case_idx}"),
            turn_id: if steer_confirmed {
                None
            } else {
                Some("t_b".into())
            },
            timestamp: ts(seq as i64),
            payload: TimelinePayload::UserPrompt {
                message_id: "p_b".into(),
                text: format!("Follow-up #{case_idx}"),
                badges: Vec::new(),
            },
        });
        seq += 1;

        if steer_confirmed {
            events.push(TimelineEvent {
                seq,
                epoch: 1,
                agent_id: format!("ag_{case_idx}"),
                turn_id: Some("t_a".into()),
                timestamp: ts(seq as i64),
                payload: TimelinePayload::AgentMessageDeliveryUpdated {
                    message_id: "p_b".into(),
                    status: AgentMessageDeliveryStatus::Settled,
                    delivery_turn_id: Some("t_a".into()),
                    blocking_turn_id: None,
                    timestamp_ms: 1_770_000_100_000,
                },
            });
            seq += 1;
        }

        events.push(TimelineEvent {
            seq,
            epoch: 1,
            agent_id: format!("ag_{case_idx}"),
            turn_id: Some(if steer_confirmed { "t_a" } else { "t_b" }.into()),
            timestamp: ts(seq as i64),
            payload: TimelinePayload::AssistantMessage {
                item_id: "ans".into(),
                text: format!("Completed case #{case_idx}"),
                streaming: is_streaming,
            },
        });

        let expected = build_turn_step_index(&events, AgentMessageSessionKind::PrimaryConversation);
        out.push(TurnGroupingVector {
            id: format!("turn_case_{case_idx:02}"),
            description: format!(
                "steer_confirmed={steer_confirmed}, has_failure={has_failure}, streaming={is_streaming}, tools={tool_count}"
            ),
            events,
            expected,
        });
    }
    out
}

pub fn generate_sidebar_ordering_vectors() -> Vec<SidebarOrderingVector> {
    let mut out = Vec::with_capacity(28);
    for idx in 1..=28i64 {
        let threads = vec![
            SidebarSortInputThread {
                host_id: "host_local".into(),
                agent_id: format!("ag_alpha_{idx}"),
                created_at_ms: 1000 * idx,
                // Even with huge `updated_at_ms` from streaming replies, `Recent` MUST use `last_human_prompt_at_ms`!
                updated_at_ms: 999_999 * idx,
                last_human_prompt_at_ms: Some(2000 * idx),
                needs_attention: idx % 2 == 0,
                is_pinned: idx % 3 == 0,
                pinned_order: 2,
                is_subagent: false,
            },
            SidebarSortInputThread {
                host_id: "host_remote".into(),
                agent_id: format!("ag_beta_{idx}"),
                created_at_ms: 1500 * idx,
                updated_at_ms: 5000 * idx,
                last_human_prompt_at_ms: Some(4000 * idx),
                needs_attention: true,
                is_pinned: true,
                pinned_order: 1,
                is_subagent: false,
            },
            SidebarSortInputThread {
                host_id: "host_local".into(),
                agent_id: format!("ag_sub_{idx}"),
                created_at_ms: 8000 * idx,
                updated_at_ms: 9000 * idx,
                last_human_prompt_at_ms: Some(8500 * idx),
                needs_attention: true,
                is_pinned: false,
                pinned_order: 0,
                is_subagent: true,
            },
            SidebarSortInputThread {
                host_id: "host_mesh".into(),
                agent_id: format!("ag_gamma_{idx}"),
                created_at_ms: 3500 * idx,
                updated_at_ms: 3600 * idx,
                last_human_prompt_at_ms: None,
                needs_attention: false,
                is_pinned: false,
                pinned_order: 0,
                is_subagent: false,
            },
        ];
        let (expected_pinned_keys, expected_attention_keys, expected_recent_keys) =
            evaluate_sidebar_ordering(&threads);
        out.push(SidebarOrderingVector {
            id: format!("sidebar_order_{idx:02}"),
            threads,
            expected_pinned_keys,
            expected_attention_keys,
            expected_recent_keys,
        });
    }
    out
}

pub fn generate_slash_command_vectors() -> Vec<SlashCommandVector> {
    let managed_skills = vec![
        ManagedSkillRecord {
            id: "cmd:deploy".into(),
            slug: "deploy".into(),
            name: "deploy".into(),
            description: "Custom deploy workflow".into(),
            source: SkillSource::OrbitProject,
            path: ".orbit/commands/deploy.md".into(),
            enabled: true,
            editable: true,
            triggers: Vec::new(),
            allowed_tools: Vec::new(),
            has_scripts: false,
            has_references: false,
            approx_tokens: 42,
            updated_at_ms: 1,
            argument_hint: Some("<env>".into()),
            is_command: true,
        },
        // Collides with built-in `review` to verify `Built-in > Custom` precedence and `/cmd:review`
        ManagedSkillRecord {
            id: "cmd:review".into(),
            slug: "review".into(),
            name: "review".into(),
            description: "Custom team review".into(),
            source: SkillSource::ClaudeProject,
            path: ".claude/commands/review.md".into(),
            enabled: true,
            editable: false,
            triggers: Vec::new(),
            allowed_tools: Vec::new(),
            has_scripts: false,
            has_references: false,
            approx_tokens: 30,
            updated_at_ms: 1,
            argument_hint: None,
            is_command: true,
        },
        ManagedSkillRecord {
            id: "skill:orbit-advisor".into(),
            slug: "orbit-advisor".into(),
            name: "orbit-advisor".into(),
            description: "Independent second-opinion review".into(),
            source: SkillSource::Builtin,
            path: "skills/orbit-advisor/SKILL.md".into(),
            enabled: true,
            editable: false,
            triggers: Vec::new(),
            allowed_tools: Vec::new(),
            has_scripts: false,
            has_references: false,
            approx_tokens: 120,
            updated_at_ms: 1,
            argument_hint: None,
            is_command: false,
        },
    ];
    let mcp_prompts = vec![RuntimeMcpPromptInput {
        server_name: "github".into(),
        prompt_name: "triage".into(),
        description: "Triage open PRs".into(),
        argument_hint: Some("<repo>".into()),
    }];
    let provider_commands = vec![RuntimeProviderCommandInput {
        name: "vim".into(),
        description: "Toggle vim keybindings".into(),
        argument_hint: None,
    }];

    let raw_inputs = [
        ("/plan design zero-copy ABI", "plan"),
        ("/grill-me architecture tradeoffs", "grill"),
        ("/goal finish all 4 phases with zero regressions", "goal"),
        ("/review", "rev"),
        ("/review --staged", "review"),
        ("/review --branch main", "review"),
        ("/review --commit HEAD~1", "review"),
        ("/cmd:review custom override", "cmd:"),
        ("/deploy production", "dep"),
        ("/skill:orbit-advisor check slab alignment", "skill:"),
        ("/mcp:github:triage orbit", "mcp:"),
        ("/provider:vim", "prov"),
        ("/compact keep ABI layout --then continue phase 2", "comp"),
        ("/btw why is OrbitRecordHeaderC 64 bytes?", "btw"),
        ("/loop @every 45s check CI status", "loop"),
        ("/loop 5m check build", "loop"),
        ("/monitor cargo test --workspace", "mon"),
        ("/rewind 2", "rew"),
        ("/fork --worktree experiment-winrust", "fork"),
        ("/model claude-opus-5-5", "mod"),
        ("/effort high", "eff"),
        ("/fast", "fast"),
        ("/arena compare Direct2D vs Metal", "are"),
        ("/learn always run check-docs-index.sh", "lea"),
        ("/context", "con"),
        ("/doctor", "doc"),
        (r"\/plan literal escaped slash", ""),
        ("plain prompt without slash", ""),
    ];

    raw_inputs
        .into_iter()
        .enumerate()
        .map(|(i, (input, query_prefix))| {
            let suggestions = query_slash_commands(&CommandCatalogQuery {
                query: query_prefix.to_string(),
                provider: Some(ProviderKind::ClaudeCode),
                active_mode: Some(SessionMode::Default),
                supports_command_kernel_v2: true,
                managed_skills: managed_skills.clone(),
                mcp_prompts: mcp_prompts.clone(),
                provider_commands: provider_commands.clone(),
                ..Default::default()
            });
            let top_suggestion_names = suggestions.into_iter().take(5).map(|s| s.command).collect();
            let resolved = resolve_slash_input(&ResolveSlashInputRequest {
                raw_text: input.to_string(),
                provider: Some(ProviderKind::ClaudeCode),
                active_mode: Some(SessionMode::Default),
                supports_command_kernel_v2: true,
                managed_skills: managed_skills.clone(),
                mcp_prompts: mcp_prompts.clone(),
                provider_commands: provider_commands.clone(),
                ..Default::default()
            });
            SlashCommandVector {
                id: format!("slash_kernel_{:02}", i + 1),
                input: input.to_string(),
                query_prefix: query_prefix.to_string(),
                top_suggestion_names,
                resolved_action_kind: resolved.kind,
            }
        })
        .collect()
}

pub fn generate_syntax_and_utf16_vectors() -> Vec<SyntaxAndUtf16Vector> {
    let mut out = Vec::with_capacity(28);

    let md_cases = [
        (
            "md_balanced_cjk_emoji",
            "# 架构 🚀\nUse `OrbitBatchPage` and **Fenwick**!",
            false,
        ),
        (
            "md_streaming_unclosed_rust_fence",
            "Streaming:\n```rust\npub fn fast() { let x = \"你好🎯\";",
            true,
        ),
        (
            "md_streaming_unclosed_inline_code",
            "Checking `OrbitRecordHeaderC",
            true,
        ),
        (
            "md_streaming_unclosed_display_math",
            "Formula:\n$$\\frac{-b \\pm \\sqrt{b^2 - 4ac}}{2a}",
            true,
        ),
        (
            "md_gfm_table_and_tasks",
            "- [x] Phase 0\n- [ ] Phase 1\n\n| Col | Val |\n|---|---|\n| ABI | 64B |",
            false,
        ),
        (
            "md_links_and_strikethrough",
            "See ~~UniFFI~~ [RFC](https://orbit.dev/rfc) now.",
            false,
        ),
        (
            "md_tilde_fence_streaming",
            "~~~tsx\nexport const App = () => <div>🚀",
            true,
        ),
        (
            "md_inline_math_and_quote",
            "> Euler: $e^{i\\pi} + 1 = 0$ ✨",
            false,
        ),
    ];

    for (id, src, streaming) in md_cases {
        let mut buf = [OrbitMarkdownSpanC::default(); 64];
        let stats = scan_markdown_spans(src, streaming, &mut buf);
        let spans = buf[..stats.written_spans]
            .iter()
            .map(|s| {
                [
                    s.utf8_start,
                    s.utf8_end,
                    s.utf16_start,
                    s.utf16_end,
                    u32::from(s.kind),
                ]
            })
            .collect();
        out.push(SyntaxAndUtf16Vector {
            id: id.into(),
            lang: "markdown".into(),
            is_markdown: true,
            is_streaming: streaming,
            source_utf8: src.into(),
            expected_total_utf16_units: src.encode_utf16().count() as u32,
            expected_healed_tail: stats.healed_tail,
            expected_spans: spans,
        });
    }

    let code_cases = [
        (
            "code_rust",
            "rust",
            "#[inline]\npub async fn run<'a>(x: &'a str) -> u64 { /* 🚀 */ 42 }",
        ),
        (
            "code_swift",
            "swift",
            "@MainActor\npublic final class StageView: NSView { let title = \"你好✨\" }",
        ),
        (
            "code_ts",
            "ts",
            "export interface PageHdr { readonly magic: number; // 0x3342524F\n}",
        ),
        (
            "code_tsx",
            "tsx",
            "export function Pill({ label }: Props) { return <span>{label}🚀</span>; }",
        ),
        ("code_js", "js", "const calc = (a, b) => `sum=${a + b} 🎯`;"),
        (
            "code_python",
            "py",
            "async def train(lr: float = 1e-4) -> bool:\n    \"\"\"汉字🚀\"\"\"\n    return True",
        ),
        (
            "code_go",
            "go",
            "package main\nfunc serve(ch chan int) { go work(ch) }",
        ),
        (
            "code_c",
            "c",
            "#include <stdint.h>\nstatic const uint32_t MAGIC = 0x3342524Fu;",
        ),
        (
            "code_cpp",
            "cpp",
            "namespace orbit { template<typename T> constexpr auto size() { return sizeof(T); } }",
        ),
        (
            "code_kotlin",
            "kt",
            "@FastNative\nexternal fun drainBatch(ptr: Long): Int // Android minSdk 29",
        ),
        (
            "code_arkts",
            "ets",
            "@ComponentV2\nexport struct StageList { @Local count: number = 0; }",
        ),
        (
            "code_json",
            "json",
            "{\"magic\": \"ORB3\", \"stride\": 64, \"ok\": true, \"emoji\": \"🚀\"}",
        ),
        (
            "code_toml",
            "toml",
            "[package]\nname = \"orbit-engine\"\nunsafe_code = \"forbid\" # strict",
        ),
        (
            "code_yaml",
            "yaml",
            "matrix:\n  os: [macos-14, windows-2022]\n  lto: true",
        ),
        (
            "code_html",
            "html",
            "<!-- header --><section class=\"hero\">Orbit 🚀</section>",
        ),
        (
            "code_css",
            "css",
            ".stage-row { color: #e2e8f0; font-weight: bold; }",
        ),
        (
            "code_sql",
            "sql",
            "PRAGMA mmap_size = 0; -- Windows NTFS safety\nSELECT seq FROM timeline_events WHERE seq > 10;",
        ),
        (
            "code_bash",
            "sh",
            "#!/usr/bin/env bash\nexport ORBIT_HOME=\"${HOME}/.orbit\"\ncargo test --workspace",
        ),
        (
            "code_diff",
            "diff",
            "@@ -1,3 +1,3 @@\n-old_uniffi()\n+orbit_channel_drain_pages()\n context",
        ),
        (
            "code_rust_raw_str",
            "rs",
            "let s = r##\"raw \"inner\" 🚀 你好\"##;",
        ),
    ];

    for (id, lang_tag, src) in code_cases {
        let lang = OrbitSyntaxLang::detect(lang_tag);
        let mut buf = [OrbitSyntaxTokenC::default(); 128];
        let stats = highlight_code_into(lang, src, OrbitLineLexState::NORMAL, 0, 0, &mut buf);
        let spans = buf[..stats.written_tokens]
            .iter()
            .map(|t| {
                [
                    t.utf8_start,
                    t.utf8_end,
                    t.utf16_start,
                    t.utf16_end,
                    u32::from(t.token_kind),
                ]
            })
            .collect();
        out.push(SyntaxAndUtf16Vector {
            id: id.into(),
            lang: lang_tag.into(),
            is_markdown: false,
            is_streaming: false,
            source_utf8: src.into(),
            expected_total_utf16_units: src.encode_utf16().count() as u32,
            expected_healed_tail: false,
            expected_spans: spans,
        });
    }

    out
}

pub fn generate_binary_abi_tlv_vectors() -> Vec<BinaryAbiTlvVector> {
    let pool = OrbitPagePool::new_prewarmed(2);
    let payloads: Vec<(&str, TimelinePayload)> = vec![
        (
            "user_prompt_with_badges",
            TimelinePayload::UserPrompt {
                message_id: "m1".into(),
                text: "Verify ABI 🚀".into(),
                badges: vec![PromptBadge {
                    kind: "slash".into(),
                    label: "/plan".into(),
                    path: None,
                }],
            },
        ),
        (
            "assistant_thinking",
            TimelinePayload::AssistantThinking {
                item_id: "th1".into(),
                text: "Checking 64-byte stride".into(),
            },
        ),
        (
            "assistant_full_streaming",
            TimelinePayload::AssistantMessage {
                item_id: "am1".into(),
                text: "Streaming chunk 1".into(),
                streaming: true,
            },
        ),
        (
            "tool_call_shell",
            TimelinePayload::ToolCall {
                call_id: "tc1".into(),
                status: ToolCallStatus::Completed,
                detail: ToolCallDetail::Shell {
                    command: "cargo clippy".into(),
                    cwd: Some("/repo".into()),
                    exit_code: Some(0),
                    output_preview: Some("ok".into()),
                },
                background_task: Some(BackgroundTaskInfo {
                    task_id: Some("t1".into()),
                    label: Some("clippy".into()),
                    log_path: None,
                }),
            },
        ),
        (
            "permission_request_full",
            TimelinePayload::PermissionRequest {
                request_id: "pr1".into(),
                title: "Approve plan".into(),
                detail: ToolCallDetail::FileEdit {
                    path: "AGENTS.md".into(),
                    unified_diff: Some("+v3".into()),
                },
                allowed_decisions: vec!["allow_once".into(), "deny".into()],
                guardian_assessment: Some(GuardianAssessment {
                    risk_level: GuardianRiskLevel::Low,
                    decision: GuardianDecision::AutoAllow,
                    confidence: 0.99,
                    classifier_tier: "deterministic_tier1".into(),
                    reason: "safe doc edit".into(),
                    signals: Vec::new(),
                    latency_ms: 1,
                }),
                plan_approval: Some(PlanApprovalPayload {
                    plan_markdown: "# Plan".into(),
                    plan_title: Some("Plan".into()),
                    plan_file_path: None,
                    summary: None,
                    plan_file_backed: false,
                    allowed_prompts: Vec::new(),
                    source: Some("codex_plan".into()),
                }),
            },
        ),
        (
            "permission_resolved",
            TimelinePayload::PermissionResolved {
                request_id: "pr1".into(),
                decision: "allow_once".into(),
            },
        ),
        (
            "question_request",
            TimelinePayload::QuestionRequest {
                request_id: "qr1".into(),
                questions: vec![QuestionItem {
                    id: "q1".into(),
                    header: Some("Scope".into()),
                    question: "Pick target".into(),
                    options: vec!["macOS".into(), "Windows".into()],
                    is_multi_select: false,
                }],
            },
        ),
        (
            "question_resolved",
            TimelinePayload::QuestionResolved {
                request_id: "qr1".into(),
                answers: vec![vec!["macOS".into()]],
            },
        ),
        (
            "notice_info",
            TimelinePayload::Notice {
                level: "info".into(),
                message: "Connected via orbit-os-ipc".into(),
            },
        ),
        (
            "agent_message_14_fields",
            TimelinePayload::AgentMessage {
                message_id: "agm1".into(),
                kind: AgentMessageKind::DirectMessage,
                source_agent_id: Some("ag_src".into()),
                source_host_id: Some("host_1".into()),
                source_title: Some("Advisor".into()),
                event: Some("initial_prompt".into()),
                text: "Audit slab pool".into(),
                permission_context: Some(PermissionCheckpointRef {
                    agent_id: "ag_src".into(),
                    host_id: Some("host_1".into()),
                    request_id: "p_sub".into(),
                    title: "Read file".into(),
                    detail: ToolCallDetail::Search {
                        query: "OrbitBatchPage".into(),
                        scope: None,
                    },
                    allowed_decisions: vec!["allow".into()],
                }),
                delivery_status: Some(AgentMessageDeliveryStatus::Settled),
                delivery_turn_id: Some("t1".into()),
                blocking_turn_id: None,
                queued_at_ms: Some(10),
                dispatched_at_ms: Some(20),
                settled_at_ms: Some(30),
            },
        ),
        (
            "agent_message_delivery_updated",
            TimelinePayload::AgentMessageDeliveryUpdated {
                message_id: "m1".into(),
                status: AgentMessageDeliveryStatus::Dispatched,
                delivery_turn_id: Some("t1".into()),
                blocking_turn_id: None,
                timestamp_ms: 1_770_000_000_000,
            },
        ),
        (
            "status_changed_waiting",
            TimelinePayload::StatusChanged {
                status: AgentStatus::Waiting {
                    turn_id: Some("t1".into()),
                    waiting_on: AgentWaitingSummary {
                        timers: 0,
                        subagents: 1,
                        background_tasks: 1,
                        goals: 1,
                    },
                },
            },
        ),
    ];

    let mut out = Vec::with_capacity(payloads.len());
    for (idx, (id, payload)) in payloads.into_iter().enumerate() {
        let seq = (idx as u64) + 1;
        let split = split_payload_for_record(&payload);
        let mut builder = PageBuilder::new(OrbitStreamKind::MainTimeline, 0);
        builder.push_record(StagedRecordInput {
            header: OrbitRecordHeaderC {
                seq,
                timestamp_ms: 1_770_000_000_000 + (seq as i64) * 1000,
                epoch: 1,
                content_rev: seq as u32,
                host_slot: 0,
                host_gen: 1,
                agent_handle: OrbitRecordHeaderC::pack_agent_handle(1, 1),
                turn_slot: 1,
                record_kind: split.record_kind as u16,
                aux_codec: split.aux_codec as u16,
                flags: split.flags,
                metric_a: split.metric_a,
                ..Default::default()
            },
            primary_bytes: split.primary_utf8.as_bytes(),
            aux_bytes: &split.aux_bytes,
        });
        let page = builder.finalize(&pool);
        let page_hex = hex_encode(page.as_bytes());
        let primary_owned = split.primary_utf8.to_owned();
        pool.release(page);
        out.push(BinaryAbiTlvVector {
            id: id.into(),
            record_kind: split.record_kind as u16,
            aux_codec: split.aux_codec as u16,
            page_hex,
            expected_seq: seq,
            expected_primary_utf8: primary_owned,
        });
    }
    out
}

/// Write or verify all 5 conformance JSON suites under `out_dir` (`<repo>/tests/conformance`).
pub fn write_or_check_conformance_suites(
    out_dir: &Path,
    check_only: bool,
) -> Result<usize, String> {
    if !check_only {
        std::fs::create_dir_all(out_dir)
            .map_err(|e| format!("failed to create {}: {e}", out_dir.display()))?;
    }

    let turns = generate_turn_grouping_vectors();
    let sidebar = generate_sidebar_ordering_vectors();
    let slash = generate_slash_command_vectors();
    let syntax = generate_syntax_and_utf16_vectors();
    let abi = generate_binary_abi_tlv_vectors();
    let total_vectors = turns.len() + sidebar.len() + slash.len() + syntax.len() + abi.len();

    let files: [(&str, String); 5] = [
        (
            "turn-and-steer-grouping.json",
            serde_json::to_string_pretty(&turns).map_err(|e| e.to_string())? + "\n",
        ),
        (
            "sidebar-recency-and-attention.json",
            serde_json::to_string_pretty(&sidebar).map_err(|e| e.to_string())? + "\n",
        ),
        (
            "slash-command-kernel.json",
            serde_json::to_string_pretty(&slash).map_err(|e| e.to_string())? + "\n",
        ),
        (
            "streaming-markdown-and-utf16.json",
            serde_json::to_string_pretty(&syntax).map_err(|e| e.to_string())? + "\n",
        ),
        (
            "binary-abi-and-tlv.json",
            serde_json::to_string_pretty(&abi).map_err(|e| e.to_string())? + "\n",
        ),
    ];

    for (name, expected_json) in files {
        let path = out_dir.join(name);
        if check_only {
            let actual = std::fs::read_to_string(&path).map_err(|e| {
                format!(
                    "missing conformance fixture {} ({e}); run conformance export",
                    path.display()
                )
            })?;
            if actual != expected_json {
                return Err(format!(
                    "conformance fixture {} is out of sync with Rust SSOT",
                    path.display()
                ));
            }
        } else {
            std::fs::write(&path, expected_json)
                .map_err(|e| format!("failed writing {}: {e}", path.display()))?;
        }
    }

    Ok(total_vectors)
}
