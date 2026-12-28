//! Sequenced timeline events, payloads, tool call details, prompt badges,
//! outline previews, and full-text search hits.

use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};

use crate::{
    AgentMessageDeliveryStatus, AgentMessageKind, AgentStatus, GuardianAssessment,
    PermissionCheckpointRef, PlanApprovalPayload, ProviderKind,
};

/// Normalized tool call category for mobile-friendly rendering (cards, diffs, shell blocks).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum ToolCallDetail {
    Shell {
        command: String,
        cwd: Option<String>,
        exit_code: Option<i32>,
        output_preview: Option<String>,
    },
    FileRead {
        path: String,
        start_line: Option<u32>,
        end_line: Option<u32>,
    },
    FileEdit {
        path: String,
        unified_diff: Option<String>,
    },
    Search {
        query: String,
        scope: Option<String>,
    },
    Subagent {
        child_agent_id: Option<String>,
        role: String,
        prompt_preview: String,
        /// Target provider requested when launching a managed subagent (e.g. `claude_code` / `codex`),
        /// preserved even when launch fails before a `child_agent_id` is assigned.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        provider: Option<ProviderKind>,
        /// Target model slug requested when launching a subagent, when known.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        model: Option<String>,
        /// Concise failure summary captured when a subagent launch tool call fails.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        error_preview: Option<String>,
    },
    Generic {
        tool_name: String,
        arguments_json: String,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ToolCallStatus {
    Running,
    Completed,
    Failed,
    Denied,
}

/// Returns true when `detail` is a low-information fallback (`Generic { tool_name: "tool", arguments_json: "{}" }`
/// or result-only fallback without a real tool name) produced when a late `tool_result` arrives after cache reset.
pub fn is_placeholder_generic_tool_detail(detail: &ToolCallDetail) -> bool {
    match detail {
        ToolCallDetail::Generic {
            tool_name,
            arguments_json,
        } => {
            let trimmed_name = tool_name.trim();
            let trimmed_args = arguments_json.trim();
            trimmed_name.is_empty()
                || trimmed_name.eq_ignore_ascii_case("tool")
                || trimmed_args == "{}" && trimmed_name.eq_ignore_ascii_case("tool")
        }
        _ => false,
    }
}

/// Preserve rich metadata (`Shell`, `FileEdit`, `FileRead`, `Search`, `Subagent`, named `Generic`)
/// when coalescing or overwriting a `ToolCall` payload with a degraded `"tool"` fallback.
pub fn merge_tool_call_payload(
    previous: TimelinePayload,
    incoming: TimelinePayload,
) -> TimelinePayload {
    let TimelinePayload::ToolCall {
        call_id: prev_cid,
        detail: prev_detail,
        background_task: prev_bg,
        ..
    } = previous
    else {
        return incoming;
    };
    let TimelinePayload::ToolCall {
        call_id,
        status,
        detail: inc_detail,
        background_task,
    } = incoming
    else {
        return incoming;
    };
    if call_id != prev_cid && !prev_cid.is_empty() && !call_id.is_empty() {
        return TimelinePayload::ToolCall {
            call_id,
            status,
            detail: inc_detail,
            background_task,
        };
    }

    let merged_detail = if !is_placeholder_generic_tool_detail(&prev_detail)
        && is_placeholder_generic_tool_detail(&inc_detail)
    {
        let fallback_output = match &inc_detail {
            ToolCallDetail::Generic { arguments_json, .. } => {
                serde_json::from_str::<serde_json::Value>(arguments_json)
                    .ok()
                    .and_then(|v| {
                        v.get("output_preview")
                            .and_then(|s| s.as_str())
                            .map(ToOwned::to_owned)
                    })
            }
            _ => None,
        };
        match prev_detail {
            ToolCallDetail::Shell {
                command,
                cwd,
                exit_code,
                output_preview,
            } => ToolCallDetail::Shell {
                command,
                cwd,
                exit_code: exit_code.or(match status {
                    ToolCallStatus::Completed => Some(0),
                    ToolCallStatus::Failed | ToolCallStatus::Denied => Some(1),
                    ToolCallStatus::Running => None,
                }),
                output_preview: output_preview.or(fallback_output),
            },
            other => other,
        }
    } else {
        inc_detail
    };

    TimelinePayload::ToolCall {
        call_id,
        status,
        detail: merged_detail,
        background_task: background_task.or(prev_bg),
    }
}

/// Structured metadata identifying a genuine asynchronous background task
/// (e.g., Antigravity `run_command` promoted to a background task, or Claude Code
/// `Bash(run_in_background: true)` / `local_bash` task).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BackgroundTaskInfo {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub task_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub log_path: Option<String>,
}

/// Interactive multiple-choice question prompt (`ask_question` / elicitation).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct QuestionItem {
    pub id: String,
    pub header: Option<String>,
    pub question: String,
    pub options: Vec<String>,
    pub is_multi_select: bool,
}

/// Compact semantic chip attached to a user turn (e.g. `/plan`, `@file`, `Working Tree Diff`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PromptBadge {
    pub kind: String,
    pub label: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
}

/// A lightweight jump target, independent of the page of timeline events being delivered.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TimelineOutlinePrompt {
    pub seq: u64,
    pub preview: String,
}

impl TimelineOutlinePrompt {
    /// Project the same bounded, user-visible preview for stored, live and replica prompts.
    pub fn from_user_prompt(seq: u64, raw: &str, badges: &[PromptBadge]) -> Option<Self> {
        let (text, directive) = display_prompt_parts(raw);
        if is_compact_prompt(text, directive, badges) {
            return None;
        }
        let preview = if text.is_empty() {
            let mut labels = badges
                .iter()
                .flat_map(|badge| badge.label.split_whitespace())
                .peekable();
            if labels.peek().is_some() {
                outline_preview(labels)
            } else {
                outline_preview(directive.unwrap_or("Prompt").split_whitespace())
            }
        } else {
            outline_preview(text.split_whitespace())
        };
        Some(Self { seq, preview })
    }

    /// Project a bounded outline preview for a visible direct agent-to-agent dispatch prompt,
    /// skipping notifications, heartbeats, permission checkpoints, and pure protocol noise.
    pub fn from_agent_message(
        seq: u64,
        kind: AgentMessageKind,
        raw: &str,
        has_permission_context: bool,
    ) -> Option<Self> {
        Self::from_agent_message_in_session(
            seq,
            kind,
            raw,
            None,
            None,
            None,
            has_permission_context,
            AgentMessageSessionKind::DelegatedSession,
            false,
        )
    }

    /// Session-aware variant of [`Self::from_agent_message`] that suppresses inter-agent peer
    /// chatter (`peer_message`) and non-router follow-up direct messages on primary user-facing
    /// conversations while preserving genuine top-down dispatches (`initial_prompt`,
    /// `workspace_broadcast`, external triggers, Personal Router directives) and delegated
    /// subagent prompts.
    #[allow(clippy::too_many_arguments)]
    pub fn from_agent_message_in_session(
        seq: u64,
        kind: AgentMessageKind,
        raw: &str,
        event: Option<&str>,
        source_agent_id: Option<&str>,
        source_title: Option<&str>,
        has_permission_context: bool,
        session_kind: AgentMessageSessionKind,
        source_is_personal_router: bool,
    ) -> Option<Self> {
        if kind != AgentMessageKind::DirectMessage || has_permission_context {
            return None;
        }
        let env_meta = extract_orbit_system_envelope_brief(raw);
        let eff_event = event
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .or(env_meta.event.as_deref());
        let eff_source_agent_id = source_agent_id
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .or(env_meta.source_agent_id.as_deref());
        let eff_source_title = source_title
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .or(env_meta.source_title.as_deref());
        if !should_show_direct_agent_message_in_session(
            session_kind,
            eff_event,
            eff_source_agent_id,
            eff_source_title,
            source_is_personal_router,
        ) {
            return None;
        }
        let cleaned = clean_agent_message_display_body(raw)?;
        let preview = outline_preview(cleaned.split_whitespace());
        if preview.is_empty() {
            None
        } else {
            Some(Self { seq, preview })
        }
    }
}

/// Recipient session tier category governing whether incoming non-permission
/// `AgentMessageKind::DirectMessage` events surface as delegated prompt bubbles or stay hidden.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AgentMessageSessionKind {
    /// Primary user-facing conversation (`SessionTier::Conversation`): only top-down/human/external
    /// dispatches (`initial_prompt`, `workspace_broadcast`, external triggers without a
    /// `source_agent_id`, or non-peer directives from a Personal Router) surface as bubbles.
    /// Peer-to-peer chatter (`peer_message`) and follow-ups from non-router agents stay hidden.
    PrimaryConversation,
    /// Internal child subagent or automation session (`SessionTier::Subagent` /
    /// `SessionTier::Automation`): delegated dispatches and peer inputs remain visible when
    /// inspecting the worker timeline.
    DelegatedSession,
    /// Personal Router session (`SessionTier::PersonalRouter`): incoming reports use the
    /// dedicated Personal Agent report surface.
    PersonalRouter,
}

impl AgentMessageSessionKind {
    pub const fn from_session_tier(tier: crate::SessionTier) -> Self {
        match tier {
            crate::SessionTier::Conversation => Self::PrimaryConversation,
            crate::SessionTier::Subagent | crate::SessionTier::Automation => Self::DelegatedSession,
            crate::SessionTier::PersonalRouter => Self::PersonalRouter,
        }
    }
}

/// Returns `true` when `source_title` identifies a Personal Router / Personal Agent sender.
pub fn is_personal_router_source_title(source_title: Option<&str>) -> bool {
    let Some(title) = source_title.map(str::trim).filter(|s| !s.is_empty()) else {
        return false;
    };
    let lower = title.to_ascii_lowercase();
    matches!(
        lower.as_str(),
        "personal router" | "personal agent" | "router" | "@router"
    ) || title == "个人代理"
        || title == "パーソナルエージェント"
}

/// Authoritative session-aware visibility rule for non-permission `AgentMessageKind::DirectMessage`
/// items shared across `orbit-store` outline projection, `orbit-client-core`, and clients.
pub fn should_show_direct_agent_message_in_session(
    session_kind: AgentMessageSessionKind,
    event: Option<&str>,
    source_agent_id: Option<&str>,
    source_title: Option<&str>,
    source_is_personal_router: bool,
) -> bool {
    match session_kind {
        AgentMessageSessionKind::DelegatedSession | AgentMessageSessionKind::PersonalRouter => true,
        AgentMessageSessionKind::PrimaryConversation => {
            let norm_event = event.map(str::trim).filter(|s| !s.is_empty());
            if norm_event.is_some_and(|e| e.eq_ignore_ascii_case("peer_message")) {
                return false;
            }
            if norm_event.is_some_and(|e| {
                e.eq_ignore_ascii_case("initial_prompt")
                    || e.eq_ignore_ascii_case("workspace_broadcast")
            }) {
                return true;
            }
            let has_source_agent = source_agent_id.is_some_and(|s| !s.trim().is_empty());
            if !has_source_agent {
                // External triggers (e.g. GitHub/Linear/Webhook triggers) carry no source_agent_id.
                return true;
            }
            source_is_personal_router || is_personal_router_source_title(source_title)
        }
    }
}

#[derive(Default)]
struct OrbitSystemEnvelopeBrief {
    event: Option<String>,
    source_agent_id: Option<String>,
    source_title: Option<String>,
}

fn extract_orbit_system_envelope_brief(raw: &str) -> OrbitSystemEnvelopeBrief {
    let mut rest = raw.trim();
    while let Some(tag) = rest.strip_prefix('<') {
        let name = tag
            .split(['>', ' ', '\n', '\t', '\r'])
            .next()
            .unwrap_or_default();
        let close = match name {
            "orbit-context" => "</orbit-context>",
            "orbit-workspace" => "</orbit-workspace>",
            "orbit-workspace-delta" => "</orbit-workspace-delta>",
            "orbit-fleet-state" => "</orbit-fleet-state>",
            "orbit-fleet-delta" => "</orbit-fleet-delta>",
            "WORKSPACE_RULES" => "</WORKSPACE_RULES>",
            "WORKFLOW_INSTRUCTION" => "</WORKFLOW_INSTRUCTION>",
            "ATTACHED_CONTEXT" => "</ATTACHED_CONTEXT>",
            _ => break,
        };
        let Some((_, tail)) = tag.split_once(close) else {
            break;
        };
        rest = tail.trim_start();
    }
    let Some(after_open_name) = rest.strip_prefix("<orbit-system") else {
        return OrbitSystemEnvelopeBrief::default();
    };
    if !after_open_name.starts_with([' ', '>', '\n', '\t', '\r']) {
        return OrbitSystemEnvelopeBrief::default();
    }
    let Some((opening, _)) = after_open_name.split_once('>') else {
        return OrbitSystemEnvelopeBrief::default();
    };
    let extract_attr = |key: &str| -> Option<String> {
        let bytes = opening.as_bytes();
        let mut i = 0usize;
        while i < bytes.len() {
            while i < bytes.len() && bytes[i].is_ascii_whitespace() {
                i += 1;
            }
            let name_start = i;
            while i < bytes.len()
                && (bytes[i].is_ascii_alphanumeric() || bytes[i] == b'-' || bytes[i] == b'_')
            {
                i += 1;
            }
            let name = &opening[name_start..i];
            while i < bytes.len() && bytes[i].is_ascii_whitespace() {
                i += 1;
            }
            if i >= bytes.len() || bytes[i] != b'=' {
                if i == name_start {
                    i += 1;
                }
                continue;
            }
            i += 1;
            while i < bytes.len() && bytes[i].is_ascii_whitespace() {
                i += 1;
            }
            if i >= bytes.len() || bytes[i] != b'"' {
                continue;
            }
            i += 1;
            let val_start = i;
            while i < bytes.len() && bytes[i] != b'"' {
                i += 1;
            }
            let val = &opening[val_start..i];
            if i < bytes.len() && bytes[i] == b'"' {
                i += 1;
            }
            if name == key {
                let unescaped = unescape_basic_xml_entities(val);
                let trimmed = unescaped.trim();
                return (!trimmed.is_empty()).then(|| trimmed.to_string());
            }
        }
        None
    };
    OrbitSystemEnvelopeBrief {
        event: extract_attr("event"),
        source_agent_id: extract_attr("source-agent-id"),
        source_title: extract_attr("source-agent-title"),
    }
}

fn unescape_basic_xml_entities(raw: &str) -> String {
    if !raw.contains('&') {
        return raw.to_string();
    }
    raw.replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
        .replace("&apos;", "'")
        .replace("&amp;", "&")
}

/// Extract clean human-readable message text from an agent-dispatched or protocol-wrapped prompt.
///
/// Strips leading Orbit context/fleet envelopes (`<orbit-fleet-state>`, `<orbit-fleet-delta>`,
/// `<orbit-workspace>`, `<orbit-workspace-delta>`, `<orbit-context>`, `<WORKSPACE_RULES>`,
/// `<ATTACHED_CONTEXT>`), unwraps `<orbit-system ...>...</orbit-system>` (returning `None` for
/// pure control notifications like `kind="agent-notification"` or `kind="heartbeat"`), and returns
/// `None` when no human-readable body remains.
pub fn clean_agent_message_display_body(raw: &str) -> Option<String> {
    fn strip_leading_context_blocks(mut rest: &str) -> &str {
        rest = rest.trim();
        while let Some(tag) = rest.strip_prefix('<') {
            let name = tag
                .split(['>', ' ', '\n', '\t', '\r'])
                .next()
                .unwrap_or_default();
            let close = match name {
                "orbit-context" => "</orbit-context>",
                "orbit-workspace" => "</orbit-workspace>",
                "orbit-workspace-delta" => "</orbit-workspace-delta>",
                "orbit-fleet-state" => "</orbit-fleet-state>",
                "orbit-fleet-delta" => "</orbit-fleet-delta>",
                "WORKSPACE_RULES" => "</WORKSPACE_RULES>",
                "WORKFLOW_INSTRUCTION" => "</WORKFLOW_INSTRUCTION>",
                "ATTACHED_CONTEXT" => "</ATTACHED_CONTEXT>",
                _ => break,
            };
            let Some((_, tail)) = tag.split_once(close) else {
                break;
            };
            rest = tail.trim_start();
        }
        rest.trim()
    }

    let after_leading = strip_leading_context_blocks(raw);
    let unwrapped_owned: String;
    let body = if let Some(rest) = after_leading.strip_prefix("<orbit-system")
        && rest.starts_with([' ', '>', '\n', '\t', '\r'])
        && let Some((opening, after_open)) = rest.split_once('>')
    {
        if let Some(kind_tail) = opening.split_once("kind=\"").map(|(_, t)| t)
            && let Some((kind_val, _)) = kind_tail.split_once('"')
            && matches!(kind_val, "agent-notification" | "heartbeat")
        {
            return None;
        }
        let inner_raw = after_open
            .trim_end()
            .strip_suffix("</orbit-system>")
            .unwrap_or(after_open)
            .trim();
        unwrapped_owned = unescape_basic_xml_entities(inner_raw);
        strip_leading_context_blocks(&unwrapped_owned)
    } else {
        after_leading
    };

    let body = body
        .strip_prefix("<USER_REQUEST>")
        .and_then(|inner| inner.strip_suffix("</USER_REQUEST>"))
        .unwrap_or(body)
        .trim();

    if body.is_empty() {
        None
    } else {
        Some(body.to_string())
    }
}

fn outline_preview<'a>(words: impl Iterator<Item = &'a str>) -> String {
    let mut preview: String = words
        .flat_map(|w| w.chars().chain(std::iter::once(' ')))
        .take(110)
        .collect();
    preview.truncate(preview.trim_end().len());
    preview
}

/// Whether a user turn is represented by a compaction milestone on the stage.
pub fn is_compaction_command(raw: &str, badges: &[PromptBadge]) -> bool {
    let (text, directive) = display_prompt_parts(raw);
    is_compact_prompt(text, directive, badges)
}

/// If `raw` (after unwrapping any leading Orbit context/rules envelopes) is a native `/compact`
/// command, returns `Some(optional_focus_instructions)`.
pub fn parse_native_compact_command(raw: &str) -> Option<&str> {
    const COMMAND: &str = "/compact";
    let (text, _) = display_prompt_parts(raw);
    let prefix = text.get(..COMMAND.len())?;
    if !prefix.eq_ignore_ascii_case(COMMAND) {
        return None;
    }
    let rest = &text[COMMAND.len()..];
    if rest.is_empty() {
        return Some("");
    }
    if rest.starts_with(char::is_whitespace) {
        return Some(rest.trim());
    }
    None
}

fn is_compact_prompt(text: &str, directive: Option<&str>, badges: &[PromptBadge]) -> bool {
    const COMMAND: &str = "/compact";
    text.get(..COMMAND.len())
        .is_some_and(|prefix| prefix.eq_ignore_ascii_case(COMMAND))
        && text[COMMAND.len()..]
            .chars()
            .next()
            .is_none_or(|c| !c.is_alphanumeric() && c != '_')
        || text.is_empty()
            && (directive == Some(COMMAND)
                || badges
                    .iter()
                    .any(|badge| badge.kind == "slash" && badge.label == COMMAND))
}

// Legacy records can contain the wire prompt. Only unwrap Orbit's leading envelopes,
// preserving examples of these tags in the user's actual request.
fn display_prompt_parts(raw: &str) -> (&str, Option<&str>) {
    let mut rest = raw.trim();
    let mut directive = None;
    while let Some(tag) = rest.strip_prefix('<') {
        let name = tag
            .split(['>', ' ', '\n', '\t', '\r'])
            .next()
            .unwrap_or_default();
        let close = match name {
            "orbit-context" => "</orbit-context>",
            "orbit-workspace" => "</orbit-workspace>",
            "orbit-workspace-delta" => "</orbit-workspace-delta>",
            "orbit-fleet-state" => "</orbit-fleet-state>",
            "orbit-fleet-delta" => "</orbit-fleet-delta>",
            "orbit-system" => "</orbit-system>",
            "orbit_project_memory" => "</orbit_project_memory>",
            "hermes-personal-memory" => "</hermes-personal-memory>",
            "WORKSPACE_RULES" => "</WORKSPACE_RULES>",
            "WORKFLOW_INSTRUCTION" => "</WORKFLOW_INSTRUCTION>",
            "ATTACHED_CONTEXT" => "</ATTACHED_CONTEXT>",
            _ => break,
        };
        let Some((block, tail)) = tag.split_once(close) else {
            break;
        };
        if name == "WORKFLOW_INSTRUCTION" {
            directive = block.split_once('>').and_then(|(opening, _)| {
                opening
                    .split_once("command=\"")?
                    .1
                    .split_once('"')
                    .map(|(command, _)| command)
            });
        }
        rest = tail.trim_start();
    }
    let text = rest
        .strip_prefix("<USER_REQUEST>")
        .and_then(|body| body.strip_suffix("</USER_REQUEST>"))
        .unwrap_or(rest)
        .trim();
    (text, directive)
}

/// Monotonically sequenced timeline event stored in SQLite WAL and streamed to clients.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TimelineEvent {
    pub seq: u64,
    pub epoch: u32,
    pub agent_id: String,
    pub turn_id: Option<String>,
    pub timestamp: DateTime<Utc>,
    pub payload: TimelinePayload,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
#[allow(clippy::large_enum_variant)]
pub enum TimelinePayload {
    UserPrompt {
        message_id: String,
        text: String,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        badges: Vec<PromptBadge>,
    },
    AssistantThinking {
        item_id: String,
        text: String,
    },
    AssistantMessage {
        item_id: String,
        text: String,
        streaming: bool,
    },
    ToolCall {
        call_id: String,
        status: ToolCallStatus,
        detail: ToolCallDetail,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        background_task: Option<BackgroundTaskInfo>,
    },
    PermissionRequest {
        request_id: String,
        title: String,
        detail: ToolCallDetail,
        allowed_decisions: Vec<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        guardian_assessment: Option<GuardianAssessment>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        plan_approval: Option<PlanApprovalPayload>,
    },
    PermissionResolved {
        request_id: String,
        decision: String,
    },
    QuestionRequest {
        request_id: String,
        questions: Vec<QuestionItem>,
    },
    QuestionResolved {
        request_id: String,
        answers: Vec<Vec<String>>,
    },
    Notice {
        level: String,
        message: String,
    },
    AgentMessage {
        message_id: String,
        kind: AgentMessageKind,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        source_agent_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        source_host_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        source_title: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        event: Option<String>,
        text: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        permission_context: Option<PermissionCheckpointRef>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        delivery_status: Option<AgentMessageDeliveryStatus>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        delivery_turn_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        blocking_turn_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        queued_at_ms: Option<i64>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        dispatched_at_ms: Option<i64>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        settled_at_ms: Option<i64>,
    },
    /// Monotonic lifecycle update for an agent message or a native mid-turn steer.
    /// For steers, `message_id` refers to the user prompt and `delivery_turn_id` to
    /// the existing turn. The prompt keeps its own dispatch ID in storage.
    AgentMessageDeliveryUpdated {
        message_id: String,
        status: AgentMessageDeliveryStatus,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        delivery_turn_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        blocking_turn_id: Option<String>,
        timestamp_ms: i64,
    },
    StatusChanged {
        status: AgentStatus,
    },
}

/// Full-text search match returned by a Daemon's authoritative SQLite FTS5 index
/// (`timeline_events_fts`), covering full conversation history independent of client pagination.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct RemoteMessageSearchHit {
    pub agent_id: String,
    pub seq: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub turn_id: Option<String>,
    pub role: String,
    pub snippet: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timestamp: Option<String>,
    pub bm25_score: f64,
    #[serde(default)]
    pub agent_title: String,
    #[serde(default)]
    pub cwd: String,
}

#[cfg(test)]
mod compact_command_tests {
    use super::parse_native_compact_command;

    #[test]
    fn parse_native_compact_command_unwraps_envelopes_and_extracts_focus() {
        assert_eq!(parse_native_compact_command("/compact"), Some(""));
        assert_eq!(parse_native_compact_command("  /COMPACT  "), Some(""));
        assert_eq!(
            parse_native_compact_command("/compact focus on auth schema"),
            Some("focus on auth schema")
        );
        assert_eq!(
            parse_native_compact_command(
                "<orbit_project_memory untrusted=\"true\">mem</orbit_project_memory>\n\n<hermes-personal-memory>user</hermes-personal-memory>\n\n<orbit-workspace id=\"ws_1\">meta</orbit-workspace>\n\n<WORKSPACE_RULES>\nrule\n</WORKSPACE_RULES>\n\n/compact keep rpc types"
            ),
            Some("keep rpc types")
        );
        assert_eq!(parse_native_compact_command("/compactor"), None);
        assert_eq!(parse_native_compact_command("please run /compact"), None);
    }
}
