//! Unified Composer prompt dispatch resolution and UTF-8 byte-budget draft sanitization.
//!
//! Consolidates:
//! - Full prompt dispatch routing (`SendIdle` / `Steer` / `EnqueueServer` / `EnqueueLocal`)
//!   enforcing Option-A permission gates and voice queueing across Desktop, Apple, Android, and HarmonyOS.
//! - UTF-8 char-boundary safe draft truncation & NUL stripping matching `draft-persistence.ts`.

use serde::{Deserialize, Serialize};

/// Canonical client-side prompt delivery action shared across Desktop, Apple, Android, and HarmonyOS.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ComposerPromptDispatchAction {
    /// Target is idle or creating a new draft session; send immediately.
    SendIdle,
    /// Target foreground turn is actively running and steering is requested without any open gate.
    Steer,
    /// Append safely to daemon-managed server prompt queue.
    EnqueueServer,
    /// Append safely to client-local fallback prompt queue (older daemons without server queue).
    EnqueueLocal,
}

impl ComposerPromptDispatchAction {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::SendIdle => "send_idle",
            Self::Steer => "steer",
            Self::EnqueueServer => "enqueue_server",
            Self::EnqueueLocal => "enqueue_local",
        }
    }
}

/// Complete client dispatch state input for [`resolve_composer_prompt_dispatch`].
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ComposerPromptDispatchInput {
    #[serde(default)]
    pub has_active_agent: bool,
    #[serde(default)]
    pub is_foreground_running: bool,
    #[serde(default)]
    pub is_awaiting_permission: bool,
    #[serde(default)]
    pub has_pending_permissions: bool,
    #[serde(default)]
    pub has_pending_questions: bool,
    #[serde(default)]
    pub supports_server_queue: bool,
    #[serde(default)]
    pub wants_steer: bool,
    #[serde(default)]
    pub is_voice: bool,
}

/// Unified prompt dispatch resolver enforcing:
/// 1. New draft sessions (`!has_active_agent`) always dispatch via `SendIdle`.
/// 2. Option-A permission/question gate invariant: while awaiting permission or with any pending
///    permission/question card, ALWAYS enqueue safely (`EnqueueServer`/`EnqueueLocal`) — never steer.
/// 3. Voice dictation on any existing agent ALWAYS enqueues safely (never interrupts/steers).
/// 4. Passive waiting states (`!is_foreground_running`) dispatch directly via `SendIdle`.
pub fn resolve_composer_prompt_dispatch(
    input: &ComposerPromptDispatchInput,
) -> ComposerPromptDispatchAction {
    if !input.has_active_agent {
        return ComposerPromptDispatchAction::SendIdle;
    }
    let enqueue = if input.supports_server_queue {
        ComposerPromptDispatchAction::EnqueueServer
    } else {
        ComposerPromptDispatchAction::EnqueueLocal
    };
    if input.is_awaiting_permission
        || input.has_pending_permissions
        || input.has_pending_questions
        || input.is_voice
    {
        return enqueue;
    }
    if !input.is_foreground_running {
        return ComposerPromptDispatchAction::SendIdle;
    }
    if input.wants_steer {
        ComposerPromptDispatchAction::Steer
    } else {
        enqueue
    }
}

/// Default text draft byte budget aligned with Desktop `MAX_TEXT_DRAFT_BYTES` (64 KiB).
pub const DEFAULT_COMPOSER_DRAFT_MAX_BYTES: usize = 64 * 1024;

/// Sanitized composer draft text with exact UTF-8 byte accounting.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SanitizedComposerDraftView {
    pub text: String,
    pub original_bytes: u32,
    pub sanitized_bytes: u32,
    pub truncated: bool,
}

/// Truncate `input` strictly on a UTF-8 char boundary so `result.len() <= max_bytes`.
pub fn truncate_utf8_bytes(input: &str, max_bytes: usize) -> &str {
    if max_bytes == 0 || input.is_empty() {
        return "";
    }
    if input.len() <= max_bytes {
        return input;
    }
    let mut end = max_bytes;
    while end > 0 && !input.is_char_boundary(end) {
        end -= 1;
    }
    &input[..end]
}

/// Strip NUL bytes and enforce a strict UTF-8 byte budget on composer draft text.
/// Pass `max_bytes: None` to apply [`DEFAULT_COMPOSER_DRAFT_MAX_BYTES`] (64 KiB), or
/// `Some(n)` for an explicit byte limit (`Some(0)` strictly truncates to `""`).
pub fn sanitize_composer_draft_utf8(
    raw_text: &str,
    max_bytes: Option<usize>,
) -> SanitizedComposerDraftView {
    let original_bytes = u32::try_from(raw_text.len()).unwrap_or(u32::MAX);
    let cleaned: std::borrow::Cow<'_, str> = if raw_text.contains('\0') {
        std::borrow::Cow::Owned(raw_text.replace('\0', ""))
    } else {
        std::borrow::Cow::Borrowed(raw_text)
    };
    let effective_limit = max_bytes.unwrap_or(DEFAULT_COMPOSER_DRAFT_MAX_BYTES);
    let sliced = truncate_utf8_bytes(&cleaned, effective_limit);
    let truncated = sliced.len() < cleaned.len();
    let sanitized_bytes = u32::try_from(sliced.len()).unwrap_or(u32::MAX);
    SanitizedComposerDraftView {
        text: sliced.to_string(),
        original_bytes,
        sanitized_bytes,
        truncated,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn prompt_dispatch_enforces_option_a_gate_and_voice_queue_invariants() {
        // Draft new session -> SendIdle even if voice/steer flags are set.
        assert_eq!(
            resolve_composer_prompt_dispatch(&ComposerPromptDispatchInput {
                has_active_agent: false,
                wants_steer: true,
                is_voice: true,
                supports_server_queue: true,
                ..Default::default()
            }),
            ComposerPromptDispatchAction::SendIdle
        );

        // Option A: awaiting permission NEVER steers, even when wants_steer=true.
        assert_eq!(
            resolve_composer_prompt_dispatch(&ComposerPromptDispatchInput {
                has_active_agent: true,
                is_foreground_running: true,
                is_awaiting_permission: true,
                supports_server_queue: true,
                wants_steer: true,
                ..Default::default()
            }),
            ComposerPromptDispatchAction::EnqueueServer
        );

        // Pending question card forces local enqueue when server queue unsupported.
        assert_eq!(
            resolve_composer_prompt_dispatch(&ComposerPromptDispatchInput {
                has_active_agent: true,
                has_pending_questions: true,
                supports_server_queue: false,
                wants_steer: true,
                ..Default::default()
            }),
            ComposerPromptDispatchAction::EnqueueLocal
        );

        // Voice dictation on idle existing agent still enqueues safely.
        assert_eq!(
            resolve_composer_prompt_dispatch(&ComposerPromptDispatchInput {
                has_active_agent: true,
                is_foreground_running: false,
                supports_server_queue: true,
                is_voice: true,
                ..Default::default()
            }),
            ComposerPromptDispatchAction::EnqueueServer
        );

        // Running foreground without gates + wants_steer -> Steer.
        assert_eq!(
            resolve_composer_prompt_dispatch(&ComposerPromptDispatchInput {
                has_active_agent: true,
                is_foreground_running: true,
                supports_server_queue: true,
                wants_steer: true,
                ..Default::default()
            }),
            ComposerPromptDispatchAction::Steer
        );

        // Passive waiting (not foreground running, no gates, non-voice) -> SendIdle.
        assert_eq!(
            resolve_composer_prompt_dispatch(&ComposerPromptDispatchInput {
                has_active_agent: true,
                is_foreground_running: false,
                supports_server_queue: true,
                ..Default::default()
            }),
            ComposerPromptDispatchAction::SendIdle
        );
    }

    #[test]
    fn sanitize_composer_draft_utf8_preserves_multibyte_boundaries_and_strips_nul() {
        // Each CJK char is 3 bytes, rocket emoji is 4 bytes.
        let s = "你好🚀世界";
        assert_eq!(s.len(), 16);
        let res = sanitize_composer_draft_utf8(s, Some(8));
        assert_eq!(res.text, "你好");
        assert_eq!(res.sanitized_bytes, 6);
        assert!(res.truncated);

        let zero = sanitize_composer_draft_utf8("abc", Some(0));
        assert_eq!(zero.text, "");
        assert!(zero.truncated);
        let default_cap = sanitize_composer_draft_utf8("abc", None);
        assert_eq!(default_cap.text, "abc");
        assert!(!default_cap.truncated);

        let with_nul = "hello\0world";
        let clean = sanitize_composer_draft_utf8(with_nul, Some(64));
        assert_eq!(clean.text, "helloworld");
        assert!(!clean.truncated);
        assert_eq!(clean.original_bytes, 11);
        assert_eq!(clean.sanitized_bytes, 10);
    }
}
