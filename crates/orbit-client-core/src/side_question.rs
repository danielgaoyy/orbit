//! Unified `/btw` Side Question projection helpers, scope key canonicalization,
//! stream event reducer, and Stage Overview multi-thread aggregation kernel.
//!
//! Eliminates duplicated side-question stream reduction & overview ordering across
//! Desktop (`side-question-stream.ts`, `stage-overview-panel.tsx`), macOS
//! (`OrbitStageOverviewDeliverableRows.swift`, `OrbitSideQuestionLogic.swift`),
//! iOS, Android, and HarmonyOS (`OrbitSideQuestionStore.ets`).

use std::collections::HashMap;

#[cfg(feature = "app-core")]
use orbit_protocol::SideQuestionEntryStatus;
use orbit_protocol::{ProviderKind, SideQuestionContextStrategy, SideQuestionStepRecord};
use serde::{Deserialize, Serialize};

#[cfg(feature = "app-core")]
use crate::app_core::SideQuestionStreamEvent;
#[cfg(feature = "app-core")]
use crate::render::parse_markdown_blocks;
#[cfg(feature = "app-core")]
use crate::viewmodel::SideQuestionEntryView;

/// Canonical default thread key for `/btw` side question threads.
pub const DEFAULT_SIDE_QUESTION_THREAD_KEY: &str = "default";

/// Sentinel agent identifier used when composing a draft (unsaved) session.
pub const DRAFT_SESSION_AGENT_ID: &str = "__draft__";

/// Build the canonical, collision-free `/btw` storage scope key matching `orbit-protocol`'s
/// explicit `agent:` vs `draft:` namespace separation:
/// - Saved agent: `<host_id>::agent:<agent_id>` (plus `::sq:<thread_key>` for non-default threads)
/// - Draft session (`agent_id` empty or `"__draft__"`): `<host_id>::draft:<cwd>` (plus `::sq:<thread_key>`)
///
/// Explicit `agent:` / `draft:` / `sq:` prefixes guarantee zero collision even when an `agent_id`
/// is literally `"draft"` or a `cwd` contains `"::"`.
pub fn canonical_side_question_scope_key(
    host_id: &str,
    agent_id: Option<&str>,
    cwd: Option<&str>,
    thread_key: Option<&str>,
) -> String {
    let host = host_id.trim();
    let clean_agent = agent_id
        .map(str::trim)
        .filter(|s| !s.is_empty() && *s != DRAFT_SESSION_AGENT_ID);
    let clean_thread = thread_key
        .map(str::trim)
        .filter(|s| !s.is_empty() && *s != DEFAULT_SIDE_QUESTION_THREAD_KEY);

    let base = match clean_agent {
        Some(aid) => format!("{host}::agent:{aid}"),
        None => {
            let clean_cwd = cwd.map(str::trim).unwrap_or("");
            format!("{host}::draft:{clean_cwd}")
        }
    };
    match clean_thread {
        Some(tk) => format!("{base}::sq:{tk}"),
        None => base,
    }
}

/// Scope-level metadata update emitted when a `SessionMeta` event arrives on a `/btw` stream.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SideQuestionScopeMetaUpdate {
    pub side_thread_id: String,
    pub strategy: SideQuestionContextStrategy,
    pub synced_parent_seq: u64,
    pub parent_latest_seq: u64,
    pub cache_eligible: bool,
    pub effective_provider: ProviderKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effective_acp_agent_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effective_model: Option<String>,
}

/// Merge a side-question tool step by `step_id` in place (preserving chronological insertion order
/// and preserving existing `path`/`command`/`detail` when a partial `StepUpdated` omits them).
pub fn upsert_side_question_step(
    steps: &mut Vec<SideQuestionStepRecord>,
    step: SideQuestionStepRecord,
) {
    if let Some(existing) = steps.iter_mut().find(|s| s.step_id == step.step_id) {
        existing.kind = step.kind;
        existing.status = step.status;
        if !step.label.trim().is_empty() {
            existing.label = step.label;
        }
        if step.path.is_some() {
            existing.path = step.path;
        }
        if step.command.is_some() {
            existing.command = step.command;
        }
        if step.detail.is_some() {
            existing.detail = step.detail;
        }
    } else {
        steps.push(step);
    }
}

/// Apply one [`SideQuestionStreamEvent`] to a live [`SideQuestionEntryView`], returning an
/// optional [`SideQuestionScopeMetaUpdate`] when `SessionMeta` is received.
#[cfg(feature = "app-core")]
pub fn apply_side_question_stream_event(
    entry: &mut SideQuestionEntryView,
    event: &SideQuestionStreamEvent,
    now_ms: i64,
) -> Option<SideQuestionScopeMetaUpdate> {
    entry.updated_at_ms = now_ms.max(entry.updated_at_ms);
    match event {
        SideQuestionStreamEvent::SessionMeta {
            side_thread_id,
            strategy,
            synced_parent_seq,
            parent_latest_seq,
            cache_eligible,
            effective_provider,
            effective_acp_agent_id,
            effective_model,
            ..
        } => {
            entry.strategy = *strategy;
            entry.synced_parent_seq = *synced_parent_seq;
            entry.provider = *effective_provider;
            if effective_acp_agent_id.is_some() {
                entry.acp_agent_id = effective_acp_agent_id.clone();
            }
            entry.provider_label = if *effective_provider == ProviderKind::Acp {
                entry
                    .acp_agent_id
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(ToString::to_string)
                    .unwrap_or_else(|| effective_provider.display_name().to_string())
            } else {
                effective_provider.display_name().to_string()
            };
            if effective_model.is_some() {
                entry.model = effective_model.clone();
            }
            Some(SideQuestionScopeMetaUpdate {
                side_thread_id: side_thread_id.clone(),
                strategy: *strategy,
                synced_parent_seq: *synced_parent_seq,
                parent_latest_seq: *parent_latest_seq,
                cache_eligible: *cache_eligible,
                effective_provider: *effective_provider,
                effective_acp_agent_id: effective_acp_agent_id.clone(),
                effective_model: effective_model.clone(),
            })
        }
        SideQuestionStreamEvent::ThinkingDelta { text_delta, .. } => {
            if !text_delta.is_empty() {
                let buf = entry.thinking.get_or_insert_with(String::new);
                buf.push_str(text_delta);
            }
            None
        }
        SideQuestionStreamEvent::StepStarted { step, .. }
        | SideQuestionStreamEvent::StepUpdated { step, .. } => {
            upsert_side_question_step(&mut entry.steps, step.clone());
            None
        }
        SideQuestionStreamEvent::WriteBlocked { notice, .. } => {
            let duplicate = entry
                .write_blocks
                .iter()
                .any(|w| w.tool_name == notice.tool_name && w.reason == notice.reason);
            if !duplicate {
                entry.write_blocks.push(notice.clone());
            }
            None
        }
        SideQuestionStreamEvent::Blocks { blocks, .. } => {
            entry.blocks = blocks.clone();
            None
        }
        SideQuestionStreamEvent::Delta { text_delta, .. } => {
            if !text_delta.is_empty() {
                entry.answer.push_str(text_delta);
                entry.status = SideQuestionEntryStatus::Streaming;
            }
            None
        }
        SideQuestionStreamEvent::Done {
            full_text,
            blocks,
            error,
            cancelled,
            usage,
            ..
        } => {
            if !full_text.is_empty() {
                entry.answer = full_text.clone();
            }
            if !blocks.is_empty() {
                entry.blocks = blocks.clone();
            } else if !entry.answer.trim().is_empty() {
                entry.blocks = parse_markdown_blocks(&entry.answer, false);
            }
            let clean_err = error
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToString::to_string);
            entry.error = if *cancelled { None } else { clean_err.clone() };
            entry.status = if *cancelled {
                SideQuestionEntryStatus::Cancelled
            } else if clean_err.is_some() {
                SideQuestionEntryStatus::Error
            } else {
                SideQuestionEntryStatus::Done
            };
            if let Some(u) = usage {
                entry.usage = Some(u.clone());
            }
            None
        }
    }
}

/// Input entry for a single `/btw` question inside a side thread (used for Stage Overview projection).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct OverviewSideQuestionItemInput {
    pub id: String,
    pub question: String,
    #[serde(default)]
    pub is_streaming: bool,
}

/// Input thread bucket for Stage Overview `/btw` aggregation.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct OverviewSideQuestionThreadInput {
    pub storage_key: String,
    pub thread_key: String,
    #[serde(default)]
    pub is_streaming: bool,
    #[serde(default)]
    pub entries: Vec<OverviewSideQuestionItemInput>,
}

/// Flattened, ordered `/btw` entry row for Stage Overview across all clients.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct OverviewSideQuestionEntryView {
    pub id: String,
    pub storage_key: String,
    pub thread_key: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub thread_label: Option<String>,
    pub text: String,
    pub is_streaming: bool,
}

/// Canonical Stage Overview `/btw` summary.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct OverviewSideQuestionSummaryView {
    pub entries: Vec<OverviewSideQuestionEntryView>,
    pub any_streaming: bool,
}

/// Aggregate multi-thread `/btw` questions into deterministic Stage Overview rows:
/// 1. Deduplicates buckets by normalized `thread_key` (`""` -> `"default"`).
/// 2. Orders streaming threads first, then `"default"`, then lexicographical `thread_key`.
/// 3. Assigns `"/btw"` / `"#<n>"` badges ONLY when `> 1` active threads exist.
/// 4. Emits non-empty questions newest-first per thread, marking streaming on matching items
///    (or newest item when the thread itself is streaming).
pub fn collect_overview_side_question_entries(
    threads: &[OverviewSideQuestionThreadInput],
) -> OverviewSideQuestionSummaryView {
    struct MergedItem {
        id: String,
        question: String,
        is_streaming: bool,
    }
    struct Bucket {
        storage_key: String,
        thread_key: String,
        items: Vec<MergedItem>,
        is_streaming: bool,
    }

    let mut by_key: HashMap<String, Bucket> = HashMap::new();
    for thread in threads {
        let trimmed_key = thread.thread_key.trim();
        let norm_key = if trimmed_key.is_empty() {
            DEFAULT_SIDE_QUESTION_THREAD_KEY.to_string()
        } else {
            trimmed_key.to_string()
        };
        let non_empty_items: Vec<&OverviewSideQuestionItemInput> = thread
            .entries
            .iter()
            .filter(|e| !e.question.trim().is_empty())
            .collect();
        let streaming = thread.is_streaming || non_empty_items.iter().any(|e| e.is_streaming);
        if non_empty_items.is_empty() && !streaming {
            continue;
        }
        let bucket = by_key.entry(norm_key.clone()).or_insert_with(|| Bucket {
            storage_key: thread.storage_key.clone(),
            thread_key: norm_key,
            items: Vec::new(),
            is_streaming: false,
        });
        if bucket.storage_key.trim().is_empty() && !thread.storage_key.trim().is_empty() {
            bucket.storage_key = thread.storage_key.clone();
        }
        bucket.is_streaming |= streaming;
        for item in non_empty_items {
            if let Some(existing) = bucket.items.iter_mut().find(|m| m.id == item.id) {
                existing.is_streaming |= item.is_streaming;
            } else {
                bucket.items.push(MergedItem {
                    id: item.id.clone(),
                    question: item.question.trim().to_string(),
                    is_streaming: item.is_streaming,
                });
            }
        }
    }

    let mut ordered: Vec<Bucket> = by_key.into_values().collect();
    ordered.sort_by(|a, b| {
        b.is_streaming
            .cmp(&a.is_streaming)
            .then_with(|| {
                let a_def = a.thread_key == DEFAULT_SIDE_QUESTION_THREAD_KEY;
                let b_def = b.thread_key == DEFAULT_SIDE_QUESTION_THREAD_KEY;
                b_def.cmp(&a_def)
            })
            .then_with(|| a.thread_key.cmp(&b.thread_key))
    });

    let any_streaming = ordered.iter().any(|b| b.is_streaming);
    let visible_buckets: Vec<&Bucket> = ordered.iter().filter(|b| !b.items.is_empty()).collect();
    let show_badges = visible_buckets.len() > 1;
    let mut out = Vec::new();
    let mut non_default_badge_ordinal: usize = 0;

    for bucket in visible_buckets {
        let badge = if show_badges {
            if bucket.thread_key == DEFAULT_SIDE_QUESTION_THREAD_KEY {
                Some("/btw".to_string())
            } else {
                non_default_badge_ordinal += 1;
                Some(format!("#{non_default_badge_ordinal}"))
            }
        } else {
            None
        };
        for (rev_idx, item) in bucket.items.iter().rev().enumerate() {
            let item_streaming = item.is_streaming || (bucket.is_streaming && rev_idx == 0);
            out.push(OverviewSideQuestionEntryView {
                id: format!("{}::{}", bucket.storage_key, item.id),
                storage_key: bucket.storage_key.clone(),
                thread_key: bucket.thread_key.clone(),
                thread_label: badge.clone(),
                text: item.question.clone(),
                is_streaming: item_streaming,
            });
        }
    }

    OverviewSideQuestionSummaryView {
        entries: out,
        any_streaming,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[cfg(feature = "app-core")]
    use orbit_protocol::{
        SideQuestionStepKind, SideQuestionStepStatus, SideQuestionUsage,
        SideQuestionWriteBlockNotice,
    };

    #[test]
    fn scope_key_canonicalizes_default_secondary_and_draft_threads() {
        assert_eq!(
            canonical_side_question_scope_key("h1", Some("ag1"), Some("/repo"), None),
            "h1::agent:ag1"
        );
        assert_eq!(
            canonical_side_question_scope_key("h1", Some("ag1"), Some("/repo"), Some("default")),
            "h1::agent:ag1"
        );
        assert_eq!(
            canonical_side_question_scope_key("h1", Some("ag1"), Some("/repo"), Some("t2")),
            "h1::agent:ag1::sq:t2"
        );
        assert_eq!(
            canonical_side_question_scope_key("h1", Some("__draft__"), Some("/repo"), Some("t2")),
            "h1::draft:/repo::sq:t2"
        );
        assert_eq!(
            canonical_side_question_scope_key("h1", None, Some("/repo"), None),
            "h1::draft:/repo"
        );
        assert_ne!(
            canonical_side_question_scope_key("h1", Some("draft"), None, Some("/repo")),
            canonical_side_question_scope_key("h1", None, Some("/repo"), None)
        );
    }

    #[test]
    fn overview_aggregation_merges_duplicates_ignores_empty_streaming_badges_and_numbers_sequentially()
     {
        let summary = collect_overview_side_question_entries(&[
            OverviewSideQuestionThreadInput {
                storage_key: "h1::ag1::default".into(),
                thread_key: "".into(),
                is_streaming: false,
                entries: vec![OverviewSideQuestionItemInput {
                    id: "e1".into(),
                    question: "First".into(),
                    is_streaming: false,
                }],
            },
            OverviewSideQuestionThreadInput {
                storage_key: "h1::ag1::default".into(),
                thread_key: "default".into(),
                is_streaming: false,
                entries: vec![OverviewSideQuestionItemInput {
                    id: "e2".into(),
                    question: "Second".into(),
                    is_streaming: false,
                }],
            },
            OverviewSideQuestionThreadInput {
                storage_key: "h1::ag1::branch_a".into(),
                thread_key: "branch_a".into(),
                is_streaming: true,
                entries: vec![OverviewSideQuestionItemInput {
                    id: "b1".into(),
                    question: "Active check".into(),
                    is_streaming: true,
                }],
            },
            OverviewSideQuestionThreadInput {
                storage_key: "h1::ag1::branch_b".into(),
                thread_key: "branch_b".into(),
                is_streaming: false,
                entries: vec![OverviewSideQuestionItemInput {
                    id: "b2".into(),
                    question: "Settled side".into(),
                    is_streaming: false,
                }],
            },
            OverviewSideQuestionThreadInput {
                storage_key: "h1::ag1::warming".into(),
                thread_key: "warming".into(),
                is_streaming: true,
                entries: vec![],
            },
        ]);

        assert!(summary.any_streaming);
        assert_eq!(summary.entries.len(), 4);
        assert_eq!(summary.entries[0].thread_key, "branch_a");
        assert_eq!(summary.entries[0].thread_label.as_deref(), Some("#1"));
        assert!(summary.entries[0].is_streaming);
        assert_eq!(summary.entries[1].thread_key, "default");
        assert_eq!(summary.entries[1].thread_label.as_deref(), Some("/btw"));
        assert_eq!(summary.entries[1].text, "Second");
        assert_eq!(summary.entries[2].text, "First");
        assert_eq!(summary.entries[3].thread_key, "branch_b");
        assert_eq!(summary.entries[3].thread_label.as_deref(), Some("#2"));

        let single_visible = collect_overview_side_question_entries(&[
            OverviewSideQuestionThreadInput {
                storage_key: "h1::ag1::default".into(),
                thread_key: "default".into(),
                is_streaming: false,
                entries: vec![OverviewSideQuestionItemInput {
                    id: "e1".into(),
                    question: "Only visible".into(),
                    is_streaming: false,
                }],
            },
            OverviewSideQuestionThreadInput {
                storage_key: "h1::ag1::empty".into(),
                thread_key: "empty".into(),
                is_streaming: true,
                entries: vec![],
            },
        ]);
        assert!(single_visible.any_streaming);
        assert_eq!(single_visible.entries.len(), 1);
        assert_eq!(single_visible.entries[0].thread_label, None);
    }

    #[cfg(feature = "app-core")]
    #[test]
    fn stream_reducer_applies_meta_steps_write_blocks_deltas_and_done() {
        let mut entry = SideQuestionEntryView {
            entry_id: "sq_1".into(),
            seq: 1,
            question: "Why?".into(),
            attachments: vec![],
            quotes: vec![],
            answer: String::new(),
            blocks: vec![],
            thinking: None,
            steps: vec![],
            write_blocks: vec![],
            status: SideQuestionEntryStatus::Streaming,
            error: None,
            provider: ProviderKind::ClaudeCode,
            acp_agent_id: None,
            provider_label: "Claude Code".into(),
            model: None,
            strategy: SideQuestionContextStrategy::ContextSnapshot,
            synced_parent_seq: 0,
            usage: None,
            created_at_ms: 100,
            updated_at_ms: 100,
        };

        let meta = apply_side_question_stream_event(
            &mut entry,
            &SideQuestionStreamEvent::SessionMeta {
                request_id: "req1".into(),
                entry_id: "sq_1".into(),
                scope_key: "h1::ag1".into(),
                side_thread_id: "st1".into(),
                strategy: SideQuestionContextStrategy::NativeFork,
                synced_parent_seq: 42,
                parent_latest_seq: 42,
                warm_reused: true,
                cache_eligible: true,
                effective_provider: ProviderKind::Codex,
                effective_acp_agent_id: None,
                effective_model: Some("gpt-5.4".into()),
            },
            200,
        )
        .expect("session_meta should yield update");
        assert_eq!(meta.side_thread_id, "st1");
        assert_eq!(entry.provider, ProviderKind::Codex);
        assert_eq!(entry.provider_label, "Codex");
        assert_eq!(entry.synced_parent_seq, 42);

        apply_side_question_stream_event(
            &mut entry,
            &SideQuestionStreamEvent::StepStarted {
                request_id: "req1".into(),
                step: SideQuestionStepRecord {
                    step_id: "s1".into(),
                    kind: SideQuestionStepKind::Read,
                    label: "Reading".into(),
                    path: Some("foo.rs".into()),
                    command: Some("cat foo.rs".into()),
                    status: SideQuestionStepStatus::Running,
                    detail: Some("lines 1-10".into()),
                },
            },
            210,
        );
        apply_side_question_stream_event(
            &mut entry,
            &SideQuestionStreamEvent::StepUpdated {
                request_id: "req1".into(),
                step: SideQuestionStepRecord {
                    step_id: "s1".into(),
                    kind: SideQuestionStepKind::Read,
                    label: "Read foo.rs".into(),
                    path: None,
                    command: None,
                    status: SideQuestionStepStatus::Completed,
                    detail: None,
                },
            },
            220,
        );
        assert_eq!(entry.steps.len(), 1);
        assert_eq!(entry.steps[0].status, SideQuestionStepStatus::Completed);
        assert_eq!(entry.steps[0].path.as_deref(), Some("foo.rs"));
        assert_eq!(entry.steps[0].command.as_deref(), Some("cat foo.rs"));
        assert_eq!(entry.steps[0].detail.as_deref(), Some("lines 1-10"));

        let notice = SideQuestionWriteBlockNotice {
            tool_name: "file_edit".into(),
            reason: "read-only".into(),
        };
        apply_side_question_stream_event(
            &mut entry,
            &SideQuestionStreamEvent::WriteBlocked {
                request_id: "req1".into(),
                notice: notice.clone(),
            },
            230,
        );
        apply_side_question_stream_event(
            &mut entry,
            &SideQuestionStreamEvent::WriteBlocked {
                request_id: "req1".into(),
                notice,
            },
            231,
        );
        assert_eq!(entry.write_blocks.len(), 1);

        apply_side_question_stream_event(
            &mut entry,
            &SideQuestionStreamEvent::Delta {
                request_id: "req1".into(),
                text_delta: "Because ".into(),
            },
            240,
        );
        apply_side_question_stream_event(
            &mut entry,
            &SideQuestionStreamEvent::Done {
                request_id: "req1".into(),
                full_text: "Because **reasons**.".into(),
                blocks: vec![],
                error: None,
                cancelled: false,
                usage: Some(SideQuestionUsage {
                    input_tokens: Some(10),
                    output_tokens: Some(5),
                    cache_read_tokens: Some(8),
                    cache_creation_tokens: None,
                }),
            },
            250,
        );
        assert_eq!(entry.status, SideQuestionEntryStatus::Done);
        assert_eq!(entry.answer, "Because **reasons**.");
        assert!(!entry.blocks.is_empty());
        assert_eq!(entry.usage.as_ref().and_then(|u| u.output_tokens), Some(5));

        apply_side_question_stream_event(
            &mut entry,
            &SideQuestionStreamEvent::Done {
                request_id: "req1".into(),
                full_text: String::new(),
                blocks: vec![],
                error: Some("aborted by user".into()),
                cancelled: true,
                usage: None,
            },
            260,
        );
        assert_eq!(entry.status, SideQuestionEntryStatus::Cancelled);
        assert_eq!(entry.error, None);
    }
}
