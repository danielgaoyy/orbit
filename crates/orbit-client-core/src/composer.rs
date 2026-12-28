//! Unified Composer domain engine shared across Desktop, iOS, Android, and HarmonyOS:
//! - Canonical slash command catalog & fuzzy filtering
//! - `/plan`, `/review`, `/compact`, `/btw` directive parsing & workflow instruction assembly
//! - User-facing prompt badges + structured agent wire prompt composition
//! - `@` workspace file & context mention fuzzy ranking

use orbit_protocol::{PromptBadge, ProviderKind};
use serde::{Deserialize, Serialize};

use crate::stage::basename_of_path;

pub mod command_kernel;
pub mod dispatch;
mod mentions;
mod slash_commands;
pub mod status_shelf;

pub use command_kernel::{
    CommandCatalogQuery, ResolveSlashInputRequest, ResolvedSlashPlanView, RuntimeMcpPromptInput,
    RuntimeProviderCommandInput, SlashCommandDescriptorView, query_slash_commands,
    resolve_slash_input, suggest_verify_command_from_workspace_files,
};
pub use dispatch::{
    ComposerPromptDispatchAction, ComposerPromptDispatchInput, DEFAULT_COMPOSER_DRAFT_MAX_BYTES,
    SanitizedComposerDraftView, resolve_composer_prompt_dispatch, sanitize_composer_draft_utf8,
    truncate_utf8_bytes,
};
pub use mentions::{
    MentionCandidateView, PathRuleMentionInput, WorkspacePeerMentionInput, rank_mention_candidates,
    rank_mention_candidates_with_peers, rank_mention_candidates_with_peers_and_rules,
};
pub use slash_commands::{
    ClientPlatform, FastModeSlashAction, ParsedForkCommand, SlashCommandView, SlashDirective,
    build_workflow_instruction, filter_slash_commands, parse_fast_mode_slash_command,
    parse_leading_btw_question, parse_leading_fork_command, parse_leading_slash_directive,
    slash_commands,
};
pub use status_shelf::{
    GOAL_SUCCEEDED_AUTO_DISMISS_MS, GOAL_SUCCEEDED_FRESH_HANDOFF_MS,
    GOAL_SUCCEEDED_RECENT_WINDOW_MS, GoalShelfPreferenceView, compute_goal_elapsed_secs,
    count_goal_criteria, extract_goal_criteria_from_plan_markdown, format_goal_duration_en,
    format_loop_cadence, is_goal_active_or_paused, reconcile_goal_shelf, select_session_goal_run,
    should_schedule_goal_auto_dismiss,
};

/// Canonical prompt dispatch resolution shared across Desktop, iOS, Android, and HarmonyOS.
/// Active-turn send behavior is strictly `Queue | Steer` (legacy `"interrupt"` degrades to `Queue`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PromptDispatchMode {
    /// Target agent is idle; send immediately as a fresh turn.
    Direct,
    /// Target agent is busy; append to the follow-up queue (or client-side fallback queue).
    Queue,
    /// Target agent is busy and supports live steering; steer the active turn.
    Steer,
}

/// Resolves how a submitted prompt should be dispatched given current turn state, permission
/// approval gate (Option-A invariant: never steer while awaiting human approval), and the user's
/// synced `ActiveTurnSendBehavior` preference (`Queue | Steer`).
pub fn resolve_prompt_dispatch_mode(
    is_turn_busy: bool,
    is_awaiting_permission: bool,
    pref: orbit_protocol::ActiveTurnSendBehavior,
) -> PromptDispatchMode {
    if is_awaiting_permission {
        return PromptDispatchMode::Queue;
    }
    if !is_turn_busy {
        return PromptDispatchMode::Direct;
    }
    match pref {
        orbit_protocol::ActiveTurnSendBehavior::Steer => PromptDispatchMode::Steer,
        orbit_protocol::ActiveTurnSendBehavior::Queue => PromptDispatchMode::Queue,
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum ComposerContextInput {
    Image {
        path: String,
        filename: String,
    },
    Pdf {
        path: String,
        filename: String,
    },
    Audio {
        path: String,
        filename: String,
    },
    Video {
        path: String,
        filename: String,
    },
    StagedFile {
        path: String,
        filename: String,
    },
    WorkspaceFile {
        path: String,
    },
    GitDiff {
        #[serde(default)]
        staged: bool,
        label: String,
        #[serde(default)]
        diff_text: Option<String>,
    },
    TerminalOutput {
        label: String,
        content: String,
    },
    AssistantQuote {
        label: String,
        content: String,
    },
    WorkspacePeer {
        handle: String,
        #[serde(default)]
        summary: String,
    },
    CodeSymbol {
        name: String,
        #[serde(default)]
        symbol_kind: String,
        path: String,
        start_line: u32,
        end_line: u32,
        #[serde(default)]
        signature: Option<String>,
        #[serde(default)]
        container: Option<String>,
        #[serde(default)]
        language: String,
        #[serde(default)]
        snippet: Option<String>,
    },
    DomElement {
        selector: String,
        tag: String,
        #[serde(default)]
        text_preview: String,
        #[serde(default)]
        attributes: std::collections::BTreeMap<String, String>,
        #[serde(default)]
        computed_box: Option<orbit_protocol::PickedElementBox>,
        #[serde(default)]
        outer_html_excerpt: String,
        #[serde(default)]
        page_url: String,
    },
    WorkspaceFolder {
        path: String,
        #[serde(default)]
        file_count: u32,
        #[serde(default)]
        tree_summary: Option<String>,
    },
    PullRequest {
        number: u32,
        title: String,
        #[serde(default)]
        url: Option<String>,
        #[serde(default)]
        state: Option<String>,
        #[serde(default)]
        head_ref: Option<String>,
        #[serde(default)]
        base_ref: Option<String>,
        #[serde(default)]
        summary: Option<String>,
    },
    WebUrl {
        url: String,
        #[serde(default)]
        label: Option<String>,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ComposerQuoteInput {
    pub path: String,
    #[serde(default)]
    pub line_number: Option<u32>,
    pub code: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ComposerPasteInput {
    pub label: String,
    #[serde(default)]
    pub filename: Option<String>,
    pub content: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ComposePromptRequest {
    pub provider: ProviderKind,
    #[serde(default)]
    pub raw_text: String,
    #[serde(default)]
    pub explicit_directive: Option<SlashDirective>,
    #[serde(default)]
    pub host_id: Option<String>,
    #[serde(default)]
    pub cwd: Option<String>,
    #[serde(default)]
    pub contexts: Vec<ComposerContextInput>,
    #[serde(default)]
    pub quotes: Vec<ComposerQuoteInput>,
    #[serde(default)]
    pub pastes: Vec<ComposerPasteInput>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ComposedPromptView {
    pub wire_prompt: String,
    pub display_prompt: String,
    pub badges: Vec<PromptBadge>,
    pub effective_directive: Option<SlashDirective>,
    pub is_compact: bool,
    pub is_btw: bool,
    pub btw_question: Option<String>,
    #[serde(default)]
    pub is_fork: bool,
    #[serde(default)]
    pub fork_worktree: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fork_branch: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fork_prompt: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fast_mode_action: Option<FastModeSlashAction>,
    pub is_empty: bool,
}

fn attachment_filename(filename: &str, path: &str) -> String {
    if filename.trim().is_empty() {
        basename_of_path(path)
    } else {
        filename.to_string()
    }
}

fn attachment_badge(kind: &str, label: String, path: &str) -> PromptBadge {
    let path = path.trim();
    PromptBadge {
        kind: kind.into(),
        label,
        path: (!path.is_empty()).then(|| path.to_string()),
    }
}

fn inferred_staged_media_kind(filename: &str, path: &str) -> Option<&'static str> {
    let candidate = if filename.trim().is_empty() {
        path.trim()
    } else {
        filename.trim()
    };
    let ext = candidate.rsplit('.').next()?.to_ascii_lowercase();
    if !candidate.contains('.') {
        return None;
    }
    match ext.as_str() {
        "pdf" => Some("pdf"),
        "mp3" | "wav" | "m4a" | "aac" | "ogg" | "flac" | "opus" | "weba" => Some("audio"),
        "mp4" | "mov" | "m4v" | "webm" | "mkv" => Some("video"),
        _ => None,
    }
}

fn clip_utf8_prefix(raw: &str, max_bytes: usize) -> &str {
    if raw.len() <= max_bytes {
        return raw;
    }
    let mut end = max_bytes;
    while end > 0 && !raw.is_char_boundary(end) {
        end -= 1;
    }
    &raw[..end]
}

fn escape_xml_attr(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    for ch in raw.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '"' => out.push_str("&quot;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '\r' => out.push_str("&#13;"),
            '\n' => out.push_str("&#10;"),
            _ => out.push(ch),
        }
    }
    out
}

fn sanitize_fence_language(raw: &str) -> String {
    raw.trim()
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '+' | '-' | '#'))
        .take(24)
        .collect()
}

fn dynamic_backtick_fence(body: &str) -> String {
    let mut max_run = 0usize;
    let mut cur = 0usize;
    for b in body.bytes() {
        if b == b'`' {
            cur += 1;
            if cur > max_run {
                max_run = cur;
            }
        } else {
            cur = 0;
        }
    }
    "`".repeat(max_run.max(2) + 1)
}

fn neutralize_close_tag(body: &str, needle: &str) -> String {
    let lower = body.to_ascii_lowercase();
    if !lower.contains(needle) {
        return body.to_string();
    }
    let mut out = String::with_capacity(body.len() + 8);
    let mut cursor = 0usize;
    while let Some(rel_pos) = lower[cursor..].find(needle) {
        let abs_pos = cursor + rel_pos;
        out.push_str(&body[cursor..abs_pos]);
        // Insert a backslash after `<` to prevent premature tag breakout while keeping content readable
        out.push_str("<\\");
        out.push_str(&body[abs_pos + 1..abs_pos + needle.len()]);
        cursor = abs_pos + needle.len();
    }
    out.push_str(&body[cursor..]);
    out
}

fn neutralize_symbol_ref_close_tag(body: &str) -> String {
    neutralize_close_tag(body, "</symbol_ref")
}

/// Strictly validate an explicit `https://...` URL reference without performing any network I/O.
pub fn is_valid_https_reference_url(raw: &str) -> bool {
    let trimmed = raw.trim();
    if trimmed.len() < 10 || trimmed.len() > 2048 {
        return false;
    }
    let Some(rest) = trimmed
        .strip_prefix("https://")
        .or_else(|| trimmed.strip_prefix("HTTPS://"))
    else {
        return false;
    };
    if trimmed
        .chars()
        .any(|c| c.is_control() || c.is_whitespace() || matches!(c, '<' | '>' | '"' | '\''))
    {
        return false;
    }
    let authority = rest.split(['/', '?', '#']).next().unwrap_or("");
    if authority.is_empty() || authority.contains('@') {
        return false;
    }
    let host = authority.split(':').next().unwrap_or("");
    !host.is_empty()
        && host.chars().any(|c| c.is_ascii_alphanumeric())
        && (host.contains('.') || host.eq_ignore_ascii_case("localhost"))
}

fn short_web_url_label(url: &str) -> String {
    let trimmed = url.trim();
    let without_scheme = trimmed
        .strip_prefix("https://")
        .or_else(|| trimmed.strip_prefix("HTTPS://"))
        .unwrap_or(trimmed);
    let clean = without_scheme.trim_end_matches('/');
    if clean.len() <= 44 {
        clean.to_string()
    } else {
        format!("{}…", clip_utf8_prefix(clean, 43))
    }
}

fn is_mention_ident_char(ch: char) -> bool {
    ch.is_ascii_alphanumeric() || ch == '_' || ch == '$'
}

/// Returns `true` when `token` (e.g. `@run`) appears in `text` on clean token boundaries
/// (not immediately followed by `[A-Za-z0-9_$]`, `::`, or `:L<digit>`).
fn contains_mention_token(text: &str, token: &str) -> bool {
    if token.is_empty() || text.is_empty() {
        return false;
    }
    let mut search_from = 0usize;
    while let Some(rel) = text[search_from..].find(token) {
        let start = search_from + rel;
        let end = start + token.len();
        let left_ok = text[..start]
            .chars()
            .next_back()
            .is_none_or(|c| !is_mention_ident_char(c));
        let rest = &text[end..];
        let right_ok = match rest.chars().next() {
            None => true,
            Some(c) if is_mention_ident_char(c) => false,
            Some(':') => {
                if rest.starts_with("::") {
                    false
                } else if let Some(after_l) = rest.strip_prefix(":L") {
                    !after_l.chars().next().is_some_and(|d| d.is_ascii_digit())
                } else {
                    true
                }
            }
            Some(_) => true,
        };
        if left_ok && right_ok {
            return true;
        }
        if let Some(ch) = text[start..].chars().next() {
            search_from = start + ch.len_utf8();
        } else {
            break;
        }
    }
    false
}

pub fn compose_prompt(
    req: &ComposePromptRequest,
    fallback_working_diff: Option<&str>,
    fallback_staged_diff: Option<&str>,
) -> ComposedPromptView {
    compose_prompt_with_diff(req, |staged| {
        if staged {
            fallback_staged_diff
        } else {
            fallback_working_diff
        }
    })
}

pub(crate) fn compose_prompt_with_diff<'a>(
    req: &ComposePromptRequest,
    fallback_diff: impl Fn(bool) -> Option<&'a str>,
) -> ComposedPromptView {
    compose_prompt_inner(req, fallback_diff, true)
}

pub(crate) fn compose_prompt_literal_with_diff<'a>(
    req: &ComposePromptRequest,
    fallback_diff: impl Fn(bool) -> Option<&'a str>,
) -> ComposedPromptView {
    compose_prompt_inner(req, fallback_diff, false)
}

fn compose_prompt_inner<'a>(
    req: &ComposePromptRequest,
    fallback_diff: impl Fn(bool) -> Option<&'a str>,
    parse_leading_slash: bool,
) -> ComposedPromptView {
    let raw_trimmed = req.raw_text.trim();
    if parse_leading_slash
        && req.explicit_directive.is_none()
        && let Some(fork_cmd) = parse_leading_fork_command(raw_trimmed)
    {
        return ComposedPromptView {
            wire_prompt: String::new(),
            display_prompt: String::new(),
            badges: Vec::new(),
            effective_directive: None,
            is_compact: false,
            is_btw: false,
            btw_question: None,
            is_fork: true,
            fork_worktree: fork_cmd.worktree,
            fork_branch: fork_cmd.branch,
            fork_prompt: fork_cmd.initial_prompt,
            fast_mode_action: None,
            is_empty: false,
        };
    }
    if parse_leading_slash
        && req.explicit_directive.is_none()
        && let Some(action) = parse_fast_mode_slash_command(raw_trimmed)
    {
        return ComposedPromptView {
            wire_prompt: String::new(),
            display_prompt: String::new(),
            badges: Vec::new(),
            effective_directive: None,
            is_compact: false,
            is_btw: false,
            btw_question: None,
            is_fork: false,
            fork_worktree: false,
            fork_branch: None,
            fork_prompt: None,
            fast_mode_action: Some(action),
            is_empty: false,
        };
    }
    if parse_leading_slash
        && req.explicit_directive.is_none()
        && let Some(btw_q) = parse_leading_btw_question(raw_trimmed)
    {
        return ComposedPromptView {
            wire_prompt: String::new(),
            display_prompt: String::new(),
            badges: Vec::new(),
            effective_directive: None,
            is_compact: false,
            is_btw: true,
            btw_question: Some(btw_q),
            is_fork: false,
            fork_worktree: false,
            fork_branch: None,
            fork_prompt: None,
            fast_mode_action: None,
            is_empty: false,
        };
    }

    let (parsed_dir, clean_user_text) = if !parse_leading_slash || req.explicit_directive.is_some()
    {
        (None, raw_trimmed.to_string())
    } else {
        parse_leading_slash_directive(raw_trimmed)
    };
    let effective_directive = if parse_leading_slash {
        req.explicit_directive.or(parsed_dir)
    } else {
        None
    };

    if effective_directive == Some(SlashDirective::Compact) {
        let badges = vec![PromptBadge {
            kind: "slash".into(),
            label: "/compact".into(),
            path: None,
        }];
        let wire_prompt = match req.provider {
            ProviderKind::ClaudeCode
            | ProviderKind::Antigravity
            | ProviderKind::Codex
            | ProviderKind::Pi => {
                if clean_user_text.is_empty() {
                    "/compact".to_string()
                } else {
                    format!("/compact {clean_user_text}")
                }
            }
            _ => {
                let instr = build_workflow_instruction(SlashDirective::Compact);
                if clean_user_text.is_empty() {
                    instr.to_string()
                } else {
                    format!("{instr}\n\n<USER_REQUEST>\n{clean_user_text}\n</USER_REQUEST>")
                }
            }
        };
        return ComposedPromptView {
            wire_prompt,
            display_prompt: clean_user_text,
            badges,
            effective_directive,
            is_compact: true,
            is_btw: false,
            btw_question: None,
            is_fork: false,
            fork_worktree: false,
            fork_branch: None,
            fork_prompt: None,
            fast_mode_action: None,
            is_empty: false,
        };
    }

    let review_diff = (effective_directive == Some(SlashDirective::Review)
        && !req
            .contexts
            .iter()
            .any(|c| matches!(c, ComposerContextInput::GitDiff { .. })))
    .then(|| ComposerContextInput::GitDiff {
        staged: false,
        label: "Working Tree Diff".into(),
        diff_text: None,
    });

    let has_substantive = !clean_user_text.is_empty()
        || !req.contexts.is_empty()
        || !req.quotes.is_empty()
        || !req.pastes.is_empty();
    if !has_substantive && effective_directive != Some(SlashDirective::Review) {
        return ComposedPromptView {
            wire_prompt: String::new(),
            display_prompt: String::new(),
            badges: Vec::new(),
            effective_directive,
            is_compact: false,
            is_btw: false,
            btw_question: None,
            is_fork: false,
            fork_worktree: false,
            fork_branch: None,
            fork_prompt: None,
            fast_mode_action: None,
            is_empty: true,
        };
    }

    let mut badges: Vec<PromptBadge> = Vec::new();
    if let Some(dir) = effective_directive {
        badges.push(PromptBadge {
            kind: "slash".into(),
            label: dir.badge_label().into(),
            path: None,
        });
    }

    let mut image_paths = Vec::new();
    let mut pdf_paths = Vec::new();
    let mut audio_paths = Vec::new();
    let mut video_paths = Vec::new();
    let mut staged_file_paths = Vec::new();
    let mut workspace_file_paths = Vec::new();
    let mut context_blocks: Vec<String> = Vec::new();

    for ctx in req.contexts.iter().chain(review_diff.as_ref()) {
        match ctx {
            ComposerContextInput::Image { path, filename } => {
                badges.push(attachment_badge("image", filename.clone(), path));
                image_paths.push(path.as_str());
            }
            ComposerContextInput::Pdf { path, filename } => {
                badges.push(attachment_badge(
                    "pdf",
                    attachment_filename(filename, path),
                    path,
                ));
                pdf_paths.push(path.as_str());
            }
            ComposerContextInput::Audio { path, filename } => {
                badges.push(attachment_badge(
                    "audio",
                    attachment_filename(filename, path),
                    path,
                ));
                audio_paths.push(path.as_str());
            }
            ComposerContextInput::Video { path, filename } => {
                badges.push(attachment_badge(
                    "video",
                    attachment_filename(filename, path),
                    path,
                ));
                video_paths.push(path.as_str());
            }
            ComposerContextInput::StagedFile { path, filename } => {
                let label = attachment_filename(filename, path);
                let (kind, paths) = match inferred_staged_media_kind(&label, path) {
                    Some("pdf") => ("pdf", &mut pdf_paths),
                    Some("audio") => ("audio", &mut audio_paths),
                    Some("video") => ("video", &mut video_paths),
                    _ => ("file", &mut staged_file_paths),
                };
                badges.push(attachment_badge(kind, label, path));
                paths.push(path.as_str());
            }
            ComposerContextInput::WorkspaceFile { path } => {
                let base = basename_of_path(path);
                if !clean_user_text.contains(&format!("@{base}"))
                    && !clean_user_text.contains(&format!("@{path}"))
                {
                    badges.push(attachment_badge("file", base, path));
                }
                workspace_file_paths.push(path.as_str());
            }
            ComposerContextInput::GitDiff {
                staged,
                label,
                diff_text,
            } => {
                let alias = if *staged {
                    "@staged-diff"
                } else {
                    "@working-diff"
                };
                if !clean_user_text.contains(alias)
                    && effective_directive != Some(SlashDirective::Review)
                {
                    badges.push(PromptBadge {
                        kind: "git_diff".into(),
                        label: label.clone(),
                        path: None,
                    });
                }
                let raw_diff = diff_text
                    .as_deref()
                    .filter(|s| !s.trim().is_empty())
                    .or_else(|| fallback_diff(*staged))
                    .unwrap_or("");
                if !raw_diff.trim().is_empty() {
                    let clipped = clip_utf8_prefix(raw_diff, 14_000);
                    context_blocks.push(format!("{label}:\n```diff\n{clipped}\n```"));
                } else {
                    let scope = if *staged { "staged" } else { "working tree" };
                    context_blocks.push(format!(
                        "Context: Inspect {scope} git changes in workspace."
                    ));
                }
            }
            ComposerContextInput::TerminalOutput { label, content } => {
                if !clean_user_text.contains("@terminal") {
                    badges.push(PromptBadge {
                        kind: "terminal".into(),
                        label: label.clone(),
                        path: None,
                    });
                }
                context_blocks.push(format!("{label}:\n```text\n{content}\n```"));
            }
            ComposerContextInput::AssistantQuote { label, content } => {
                badges.push(PromptBadge {
                    kind: "quote".into(),
                    label: label.clone(),
                    path: None,
                });
                context_blocks.push(format!("{label}:\n```text\n{content}\n```"));
            }
            ComposerContextInput::WorkspacePeer { handle, summary } => {
                let clean_handle = handle.trim().trim_start_matches('@');
                let tag = format!("@{clean_handle}");
                if !clean_handle.is_empty() && !clean_user_text.contains(&tag) {
                    badges.push(PromptBadge {
                        kind: "peer".into(),
                        label: tag.clone(),
                        path: None,
                    });
                }
                if !summary.trim().is_empty() {
                    context_blocks.push(format!(
                        "Referenced Mission Workspace peer `{tag}`:\n{}",
                        summary.trim()
                    ));
                }
            }
            ComposerContextInput::CodeSymbol {
                name,
                symbol_kind,
                path,
                start_line,
                end_line,
                signature,
                container,
                language,
                snippet,
            } => {
                let clean_name = name.trim();
                let clean_path = path.trim();
                let clean_kind = if symbol_kind.trim().is_empty() {
                    "symbol"
                } else {
                    symbol_kind.trim()
                };
                let safe_start = (*start_line).max(1);
                let safe_end = (*end_line).max(safe_start);
                let loc = format!("{clean_path}:{safe_start}");
                let base_token = format!("@{clean_name}");
                let container_token = container
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(|c| format!("@{c}::{clean_name}"));
                let line_token = format!("@{clean_name}:L{safe_start}");
                let inline_mentioned = !clean_name.is_empty()
                    && (contains_mention_token(&clean_user_text, &base_token)
                        || container_token
                            .as_deref()
                            .is_some_and(|t| contains_mention_token(&clean_user_text, t))
                        || contains_mention_token(&clean_user_text, &line_token));
                if !clean_name.is_empty() && !inline_mentioned {
                    badges.push(PromptBadge {
                        kind: "symbol".into(),
                        label: base_token,
                        path: (!clean_path.is_empty()).then_some(loc),
                    });
                }
                let container_attr = container
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(|c| format!(" container=\"{}\"", escape_xml_attr(c)))
                    .unwrap_or_default();
                let lines_attr = if safe_end > safe_start {
                    format!("L{safe_start}-L{safe_end}")
                } else {
                    format!("L{safe_start}")
                };
                let lang_tag = sanitize_fence_language(language);
                let body = if let Some(code) = snippet.as_deref().filter(|s| !s.trim().is_empty()) {
                    let clipped = clip_utf8_prefix(code.trim_end(), 8_000);
                    let safe_body = neutralize_symbol_ref_close_tag(clipped);
                    let fence = dynamic_backtick_fence(&safe_body);
                    format!("{fence}{lang_tag}\n{safe_body}\n{fence}")
                } else if let Some(sig) = signature.as_deref().filter(|s| !s.trim().is_empty()) {
                    let clipped = clip_utf8_prefix(sig.trim(), 1_000);
                    let safe_sig = neutralize_symbol_ref_close_tag(clipped);
                    let fence = dynamic_backtick_fence(&safe_sig);
                    format!("{fence}{lang_tag}\n{safe_sig}\n{fence}")
                } else {
                    let fallback = format!("Symbol `{clean_name}` at `{clean_path}:{lines_attr}`");
                    neutralize_symbol_ref_close_tag(&fallback)
                };
                context_blocks.push(format!(
                    "<SYMBOL_REF path=\"{}\" lines=\"{lines_attr}\" kind=\"{}\" name=\"{}\"{container_attr}>\n{body}\n</SYMBOL_REF>",
                    escape_xml_attr(clean_path),
                    escape_xml_attr(clean_kind),
                    escape_xml_attr(clean_name),
                ));
            }
            ComposerContextInput::DomElement {
                selector,
                tag,
                text_preview,
                attributes,
                computed_box,
                outer_html_excerpt,
                page_url,
            } => {
                let clean_selector = selector.trim();
                let clean_tag = if tag.trim().is_empty() {
                    "element"
                } else {
                    tag.trim()
                };
                let short_label = if clean_selector.is_empty() {
                    format!("@element <{clean_tag}>")
                } else {
                    format!("@element {}", clip_utf8_prefix(clean_selector, 48))
                };
                badges.push(PromptBadge {
                    kind: "element".into(),
                    label: short_label,
                    path: (!page_url.trim().is_empty()).then_some(page_url.trim().to_string()),
                });
                let box_attr = computed_box
                    .as_ref()
                    .map(|b| {
                        format!(
                            " box=\"{:.0},{:.0} {:.0}x{:.0}\"",
                            b.x, b.y, b.width, b.height
                        )
                    })
                    .unwrap_or_default();
                let mut lines: Vec<String> = Vec::new();
                if !text_preview.trim().is_empty() {
                    lines.push(format!(
                        "Text: {}",
                        clip_utf8_prefix(text_preview.trim(), 240)
                    ));
                }
                if !attributes.is_empty() {
                    let attrs_str = attributes
                        .iter()
                        .take(16)
                        .map(|(k, v)| format!("{k}={:?}", clip_utf8_prefix(v, 120)))
                        .collect::<Vec<_>>()
                        .join(", ");
                    lines.push(format!("Attributes: {attrs_str}"));
                }
                if !outer_html_excerpt.trim().is_empty() {
                    let clipped = clip_utf8_prefix(outer_html_excerpt.trim(), 600);
                    let fence = dynamic_backtick_fence(clipped);
                    lines.push(format!("{fence}html\n{clipped}\n{fence}"));
                }
                let body = lines.join("\n");
                context_blocks.push(format!(
                    "<DOM_ELEMENT selector=\"{}\" tag=\"{}\" page_url=\"{}\"{box_attr}>\n{body}\n</DOM_ELEMENT>",
                    escape_xml_attr(clean_selector),
                    escape_xml_attr(clean_tag),
                    escape_xml_attr(page_url.trim()),
                ));
            }
            ComposerContextInput::WorkspaceFolder {
                path,
                file_count,
                tree_summary,
            } => {
                let clean_path = path.trim().trim_end_matches('/');
                if clean_path.is_empty() {
                    continue;
                }
                let token = format!("@folder:{clean_path}");
                let slash_token = format!("@{clean_path}/");
                if !clean_user_text.contains(&token) && !clean_user_text.contains(&slash_token) {
                    badges.push(PromptBadge {
                        kind: "folder".into(),
                        label: format!("{clean_path}/"),
                        path: Some(clean_path.to_string()),
                    });
                }
                let count_attr = if *file_count > 0 {
                    format!(" files=\"{file_count}\"")
                } else {
                    String::new()
                };
                let body = tree_summary
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(|summary| {
                        let clipped = clip_utf8_prefix(summary, 6_000);
                        neutralize_close_tag(clipped, "</folder_ref")
                    })
                    .unwrap_or_else(|| {
                        format!("Inspect workspace directory `{clean_path}/` for relevant files.")
                    });
                context_blocks.push(format!(
                    "<FOLDER_REF path=\"{}\"{count_attr}>\n{body}\n</FOLDER_REF>",
                    escape_xml_attr(clean_path),
                ));
            }
            ComposerContextInput::PullRequest {
                number,
                title,
                url,
                state,
                head_ref,
                base_ref,
                summary,
            } => {
                let pr_token = format!("@pr#{number}");
                let pr_label = format!("PR #{number}");
                if !clean_user_text.contains(&pr_token) && !clean_user_text.contains("@pr") {
                    badges.push(PromptBadge {
                        kind: "pr".into(),
                        label: pr_label,
                        path: url
                            .as_deref()
                            .map(str::trim)
                            .filter(|s| !s.is_empty())
                            .map(str::to_string),
                    });
                }
                let mut attrs = format!(
                    "number=\"{number}\" title=\"{}\"",
                    escape_xml_attr(title.trim())
                );
                if let Some(st) = state.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                    attrs.push_str(&format!(" state=\"{}\"", escape_xml_attr(st)));
                }
                if let Some(head) = head_ref.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                    attrs.push_str(&format!(" head=\"{}\"", escape_xml_attr(head)));
                }
                if let Some(base) = base_ref.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                    attrs.push_str(&format!(" base=\"{}\"", escape_xml_attr(base)));
                }
                if let Some(u) = url.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                    attrs.push_str(&format!(" url=\"{}\"", escape_xml_attr(u)));
                }
                let body = summary
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(|s| neutralize_close_tag(clip_utf8_prefix(s, 6_000), "</pr_ref"))
                    .unwrap_or_else(|| {
                        format!("Active GitHub Pull Request #{number}: {}", title.trim())
                    });
                context_blocks.push(format!("<PR_REF {attrs}>\n{body}\n</PR_REF>"));
            }
            ComposerContextInput::WebUrl { url, label } => {
                let clean_url = url.trim();
                if !is_valid_https_reference_url(clean_url) {
                    continue;
                }
                let display_label = label
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string)
                    .unwrap_or_else(|| short_web_url_label(clean_url));
                let web_token = format!("@web:{clean_url}");
                if !clean_user_text.contains(&web_token) && !clean_user_text.contains(clean_url) {
                    badges.push(PromptBadge {
                        kind: "web".into(),
                        label: display_label,
                        path: Some(clean_url.to_string()),
                    });
                }
                context_blocks.push(format!(
                    "<WEB_REF url=\"{}\">\nUser-referenced external HTTPS URL (reference context only; not fetched by Orbit daemon): {}\n</WEB_REF>",
                    escape_xml_attr(clean_url),
                    neutralize_close_tag(clean_url, "</web_ref"),
                ));
            }
        }
    }

    let mut ordered_blocks: Vec<String> = Vec::new();
    for (paths, label) in [
        (image_paths, "Attached image file"),
        (pdf_paths, "Attached PDF file"),
        (audio_paths, "Attached audio file"),
        (video_paths, "Attached video file"),
        (staged_file_paths, "Attached file"),
    ] {
        if !paths.is_empty() {
            ordered_blocks.push(
                paths
                    .into_iter()
                    .map(|path| format!("{label}: `{path}`"))
                    .collect::<Vec<_>>()
                    .join("\n"),
            );
        }
    }
    if !workspace_file_paths.is_empty() {
        let joined = workspace_file_paths
            .iter()
            .map(|p| format!("`@{p}`"))
            .collect::<Vec<_>>()
            .join(", ");
        ordered_blocks.push(format!("Referenced workspace files: {joined}"));
    }
    ordered_blocks.extend(context_blocks);

    for q in &req.quotes {
        let short = basename_of_path(&q.path);
        let badge_lbl = match q.line_number {
            Some(line) => format!("{short}:{line}"),
            None => short,
        };
        let loc = match q.line_number {
            Some(line) => format!("{}:{line}", q.path),
            None => q.path.clone(),
        };
        badges.push(PromptBadge {
            kind: "quote".into(),
            label: badge_lbl,
            path: Some(loc.clone()),
        });
        ordered_blocks.push(format!("Reference `{loc}`:\n```\n{}\n```", q.code));
    }

    for p in &req.pastes {
        let badge_lbl = p
            .filename
            .as_deref()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or(&p.label)
            .to_string();
        badges.push(PromptBadge {
            kind: "paste".into(),
            label: badge_lbl,
            path: None,
        });
        ordered_blocks.push(format!("{}:\n```text\n{}\n```", p.label, p.content));
    }

    let mut wire_sections: Vec<String> = Vec::new();
    if let Some(dir) = effective_directive {
        wire_sections.push(build_workflow_instruction(dir).to_string());
    }
    if !ordered_blocks.is_empty() {
        wire_sections.push(format!(
            "<ATTACHED_CONTEXT>\n{}\n</ATTACHED_CONTEXT>",
            ordered_blocks.join("\n\n")
        ));
    }

    if !clean_user_text.is_empty() {
        if wire_sections.is_empty() {
            wire_sections.push(clean_user_text.clone());
        } else {
            wire_sections.push(format!(
                "<USER_REQUEST>\n{clean_user_text}\n</USER_REQUEST>"
            ));
        }
    } else if effective_directive == Some(SlashDirective::Review) {
        wire_sections.push(
            "<USER_REQUEST>\nReview the attached workspace changes thoroughly.\n</USER_REQUEST>"
                .to_string(),
        );
    }

    ComposedPromptView {
        wire_prompt: wire_sections.join("\n\n"),
        display_prompt: clean_user_text,
        badges,
        effective_directive,
        is_compact: false,
        is_btw: false,
        btw_question: None,
        is_fork: false,
        fork_worktree: false,
        fork_branch: None,
        fork_prompt: None,
        fast_mode_action: None,
        is_empty: false,
    }
}

#[cfg(test)]
mod tests;
