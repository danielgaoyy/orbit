//! Wire types and persisted models for warm, read-only `/btw` Side Question sessions.

use serde::{Deserialize, Serialize};

use crate::{ProviderKind, ReasoningEffort};

/// How the daemon provisioned context for a `/btw` side session.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SideQuestionContextStrategy {
    /// Native upstream session fork (Claude `--resume --fork-session --no-session-persistence`,
    /// Codex `thread/fork(ephemeral: true)`, ACP `session/fork`) preserving KV Prompt Cache.
    NativeFork,
    /// Daemon-authoritative structured context packet built from SQLite full timeline.
    #[default]
    ContextSnapshot,
    /// Workspace-only context (draft new session without a parent conversation yet).
    WorkspaceOnly,
}

/// Kind of read-only inspection step executed inside a `/btw` turn.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SideQuestionStepKind {
    #[default]
    Tool,
    Read,
    Search,
    Shell,
    Web,
    Mcp,
    Thinking,
}

/// Lifecycle state of an individual `/btw` trace step.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SideQuestionStepStatus {
    #[default]
    Running,
    Completed,
    Failed,
    Blocked,
}

/// Single read-only tool or thinking step rendered inside a `/btw` entry's collapsible trace.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SideQuestionStepRecord {
    pub step_id: String,
    #[serde(default)]
    pub kind: SideQuestionStepKind,
    pub label: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub command: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
    #[serde(default)]
    pub status: SideQuestionStepStatus,
}

/// Optional staged file or image attachment sent alongside a `/btw` question.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SideQuestionAttachment {
    pub path: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mime_type: Option<String>,
}

/// Optional structured code, diff, or error quote attached to a `/btw` question.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SideQuestionQuote {
    pub label: String,
    pub content: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub start_line: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub end_line: Option<u32>,
}

/// Notice emitted when Orbit's read-only side-session gate deterministically blocks a write/mutation.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SideQuestionWriteBlockNotice {
    pub tool_name: String,
    pub reason: String,
}

/// Token usage & prompt-cache telemetry reported by the side provider turn (when available).
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct SideQuestionUsage {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub input_tokens: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub output_tokens: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cache_read_tokens: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cache_creation_tokens: Option<u64>,
}

/// Terminal or in-flight status of a persisted `/btw` turn.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SideQuestionEntryStatus {
    #[default]
    Streaming,
    Done,
    Error,
    Cancelled,
}

/// Persisted Q&A entry inside an isolated `/btw` side thread.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SideQuestionEntryRecord {
    pub entry_id: String,
    pub seq: u64,
    pub question: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub attachments: Vec<SideQuestionAttachment>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub quotes: Vec<SideQuestionQuote>,
    #[serde(default)]
    pub answer: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub thinking: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub steps: Vec<SideQuestionStepRecord>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub write_blocks: Vec<SideQuestionWriteBlockNotice>,
    #[serde(default)]
    pub status: SideQuestionEntryStatus,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    pub provider: ProviderKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub acp_agent_id: Option<String>,
    pub provider_label: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default)]
    pub strategy: SideQuestionContextStrategy,
    #[serde(default)]
    pub synced_parent_seq: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub usage: Option<SideQuestionUsage>,
    pub created_at_ms: i64,
    pub updated_at_ms: i64,
}

/// Authoritative snapshot of a per-session or draft `/btw` side thread synced across devices.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SideQuestionThreadSnapshot {
    pub side_thread_id: String,
    pub scope_key: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent_agent_id: Option<String>,
    pub cwd: String,
    pub provider: ProviderKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub acp_agent_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effort: Option<ReasoningEffort>,
    #[serde(default)]
    pub strategy: SideQuestionContextStrategy,
    #[serde(default)]
    pub synced_parent_seq: u64,
    #[serde(default)]
    pub parent_latest_seq: u64,
    #[serde(default)]
    pub warm: bool,
    #[serde(default)]
    pub entries: Vec<SideQuestionEntryRecord>,
    pub updated_at_ms: i64,
}

/// Structured streaming event emitted by `orbit-daemon` during a `/btw` side question turn.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum SideQuestionEventPayload {
    SessionMeta {
        strategy: SideQuestionContextStrategy,
        synced_parent_seq: u64,
        parent_latest_seq: u64,
        cache_eligible: bool,
        effective_provider: ProviderKind,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        effective_acp_agent_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        effective_model: Option<String>,
        #[serde(default)]
        warm_reused: bool,
    },
    ThinkingDelta {
        text_delta: String,
    },
    StepStarted {
        step: SideQuestionStepRecord,
    },
    StepUpdated {
        step: SideQuestionStepRecord,
    },
    TextDelta {
        text_delta: String,
    },
    WriteBlocked {
        notice: SideQuestionWriteBlockNotice,
    },
    Done {
        full_text: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        error: Option<String>,
        #[serde(default)]
        cancelled: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        usage: Option<SideQuestionUsage>,
    },
}

/// Canonical daemon scope key for persisted `/btw` side threads.
/// - Active parent conversation: `agent:<agent_id>` (or `agent:<agent_id>::<thread_key>`)
/// - Draft (no parent conversation yet): `draft:<cwd>` (or `draft:<cwd>::<thread_key>`)
pub fn canonical_side_question_scope_key(parent_agent_id: Option<&str>, cwd: &str) -> String {
    canonical_side_question_scope_key_with_thread(parent_agent_id, cwd, None)
}

/// Canonical daemon scope key for persisted `/btw` side threads, optionally scoped to an
/// individual side conversation (`thread_key`) so multiple `/btw` threads under the same parent
/// session remain isolated across workers and SQLite persistence.
pub fn canonical_side_question_scope_key_with_thread(
    parent_agent_id: Option<&str>,
    cwd: &str,
    thread_key: Option<&str>,
) -> String {
    let base = if let Some(aid) = parent_agent_id.map(str::trim).filter(|s| !s.is_empty()) {
        format!("agent:{aid}")
    } else {
        format!("draft:{}", cwd.trim())
    };
    if let Some(tk) = thread_key.map(str::trim).filter(|s| !s.is_empty()) {
        format!("{base}::{tk}")
    } else {
        base
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn canonical_scope_key_distinguishes_agent_and_draft_scopes() {
        assert_eq!(
            canonical_side_question_scope_key(Some("ag_123"), "/tmp/repo"),
            "agent:ag_123"
        );
        assert_eq!(
            canonical_side_question_scope_key(Some("  "), "/tmp/repo"),
            "draft:/tmp/repo"
        );
        assert_eq!(
            canonical_side_question_scope_key(None, "/tmp/repo"),
            "draft:/tmp/repo"
        );
        assert_eq!(
            canonical_side_question_scope_key_with_thread(Some("ag_123"), "/tmp/repo", None),
            "agent:ag_123"
        );
        assert_eq!(
            canonical_side_question_scope_key_with_thread(Some("ag_123"), "/tmp/repo", Some("  ")),
            "agent:ag_123"
        );
        assert_eq!(
            canonical_side_question_scope_key_with_thread(
                Some("ag_123"),
                "/tmp/repo",
                Some("sq_1")
            ),
            "agent:ag_123::sq_1"
        );
        assert_eq!(
            canonical_side_question_scope_key_with_thread(None, "/tmp/repo", Some("sq_2")),
            "draft:/tmp/repo::sq_2"
        );
    }

    #[test]
    fn side_question_event_payload_roundtrips_json() {
        let ev = SideQuestionEventPayload::SessionMeta {
            strategy: SideQuestionContextStrategy::NativeFork,
            synced_parent_seq: 42,
            parent_latest_seq: 45,
            cache_eligible: true,
            effective_provider: ProviderKind::ClaudeCode,
            effective_acp_agent_id: None,
            effective_model: Some("claude-sonnet-4-6".into()),
            warm_reused: true,
        };
        let raw = serde_json::to_string(&ev).expect("serialize event");
        let parsed: SideQuestionEventPayload =
            serde_json::from_str(&raw).expect("deserialize event");
        assert_eq!(parsed, ev);
    }
}
