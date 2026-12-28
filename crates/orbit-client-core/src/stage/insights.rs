//! Session insights derivation, URL/PR extraction, background task summarization, plan projection,
//! and side-question context construction.

use std::borrow::Cow;
use std::collections::{HashMap, HashSet};

use orbit_protocol::{
    GitStatusSnapshot, ProviderSubagentDescriptor, ProviderSubagentStatus, TimelineOutlinePrompt,
    ToolCallDetail, ToolCallStatus,
};

use super::tool_describe::{is_file_create_detail, strip_workspace_prefix};
use super::turns::{is_timer_tool_name, starts_stage_turn};
use super::{
    SessionBackgroundTaskKind, SessionBackgroundTaskStatus, SessionBackgroundTaskView,
    SessionInsightsView, SessionLinkView, SessionOutlinePromptView, SessionPlanStepStatus,
    SessionPlanStepView, SessionPullRequestView, SessionSubagentEntryView,
    SessionTouchedFileAction, SessionTouchedFileView, assign_subagent_entry_avatars,
    managed_subagent_tool_status,
};
use crate::viewmodel::{AgentCardView, TimelineItemView};

pub(super) fn truncate_chars_head(s: &str, max_chars: usize) -> String {
    let mut chars = s.chars();
    let collected: String = chars.by_ref().take(max_chars).collect();
    collected
}

pub(super) fn truncate_chars_tail(s: &str, max_chars: usize) -> String {
    let total = s.chars().count();
    if total <= max_chars {
        return s.to_string();
    }
    s.chars().skip(total - max_chars).collect()
}

fn normalize_detected_url(raw: &str) -> String {
    let replaced = raw.replace("0.0.0.0", "localhost");
    replaced
        .trim_end_matches(&['.', ',', ';', ':', '!', '?'][..])
        .to_string()
}

pub(super) fn collect_local_urls(text: &str, out: &mut Vec<String>) {
    if text.is_empty() || out.len() >= 8 || !text.contains("://") {
        return;
    }
    let lower = text.to_ascii_lowercase();
    let bytes = text.as_bytes();
    let mut offset = 0;

    while offset < lower.len() && out.len() < 8 {
        let rel_http = lower[offset..].find("http://");
        let rel_https = lower[offset..].find("https://");
        let (rel, scheme_len) = match (rel_http, rel_https) {
            (Some(a), Some(b)) => {
                if a <= b {
                    (a, 7)
                } else {
                    (b, 8)
                }
            }
            (Some(a), None) => (a, 7),
            (None, Some(b)) => (b, 8),
            (None, None) => break,
        };
        let start = offset + rel;
        let word_boundary = if start == 0 {
            true
        } else {
            text[..start]
                .chars()
                .next_back()
                .is_none_or(|c| !c.is_alphanumeric() && c != '_')
        };
        let after_scheme = start + scheme_len;
        if word_boundary && lower.is_char_boundary(after_scheme) {
            let rest_lower = &lower[after_scheme..];
            let host_len = if rest_lower.starts_with("localhost:") {
                Some("localhost".len())
            } else if rest_lower.starts_with("127.0.0.1:") {
                Some("127.0.0.1".len())
            } else if rest_lower.starts_with("0.0.0.0:") {
                Some("0.0.0.0".len())
            } else if rest_lower.starts_with("[::1]:") {
                Some("[::1]".len())
            } else {
                None
            };

            if let Some(hl) = host_len {
                let port_start = after_scheme + hl + 1;
                let mut port_end = port_start;
                while port_end < bytes.len()
                    && bytes[port_end].is_ascii_digit()
                    && (port_end - port_start) < 5
                {
                    port_end += 1;
                }
                let port_digits = port_end - port_start;
                let port_terminated_by_digit =
                    port_end < bytes.len() && bytes[port_end].is_ascii_digit();
                if (2..=5).contains(&port_digits) && !port_terminated_by_digit {
                    let mut url_end = port_end;
                    if url_end < bytes.len() && bytes[url_end] == b'/' {
                        url_end += 1;
                        while url_end < text.len() {
                            let Some(ch) = text[url_end..].chars().next() else {
                                break;
                            };
                            if ch.is_whitespace()
                                || matches!(ch, '"' | '\'' | '`' | '<' | '>' | ')' | ']')
                            {
                                break;
                            }
                            url_end += ch.len_utf8();
                        }
                    }
                    let cleaned = normalize_detected_url(&text[start..url_end]);
                    if !cleaned.is_empty() {
                        push_unique(out, &cleaned);
                    }
                    offset = url_end;
                    continue;
                }
            }
        }
        offset = after_scheme;
    }
}

fn is_ignored_external_host(host_lower: &str) -> bool {
    if host_lower.is_empty() || !host_lower.contains('.') {
        return true;
    }
    if host_lower.starts_with("127.") {
        return true;
    }
    if matches!(
        host_lower,
        "localhost"
            | "localhost.localdomain"
            | "0.0.0.0"
            | "::1"
            | "[::1]"
            | "example.com"
            | "www.example.com"
            | "example.org"
            | "example.net"
            | "w3.org"
            | "www.w3.org"
            | "json-schema.org"
            | "schemas.microsoft.com"
            | "schemas.android.com"
            | "purl.org"
            | "xmlns.com"
            | "ogp.me"
            | "registry.npmjs.org"
            | "registry.yarnpkg.com"
            | "pypi.org"
            | "files.pythonhosted.org"
            | "static.crates.io"
            | "index.crates.io"
            | "api.github.com"
            | "raw.githubusercontent.com"
            | "objects.githubusercontent.com"
            | "codeload.github.com"
    ) {
        return true;
    }
    host_lower.ends_with(".local") || host_lower.ends_with(".example")
}

fn is_static_asset_url_path(path_lower: &str) -> bool {
    let last_seg = path_lower.rsplit('/').next().unwrap_or("");
    const ASSET_EXTS: &[&str] = &[
        ".git", ".png", ".jpg", ".jpeg", ".gif", ".webp", ".svg", ".ico", ".bmp", ".avif", ".woff",
        ".woff2", ".ttf", ".eot", ".otf", ".map", ".css", ".js", ".mjs", ".cjs", ".wasm", ".mp4",
        ".mov", ".webm", ".mp3", ".wav", ".zip", ".tar", ".gz", ".tgz", ".dmg", ".pkg", ".exe",
        ".deb", ".rpm",
    ];
    ASSET_EXTS.iter().any(|ext| last_seg.ends_with(ext))
}

/// Strips Markdown fenced code blocks (``` / ~~~) and inline backtick code spans so external
/// link extraction only surfaces URLs genuinely referenced in prose, not code snippets or logs.
fn strip_markdown_code_regions(text: &str) -> Cow<'_, str> {
    if !text.contains('`') && !text.contains("~~~") {
        return Cow::Borrowed(text);
    }
    let mut out = String::with_capacity(text.len());
    let mut in_fence: Option<char> = None;

    for line in text.split_inclusive('\n') {
        let trimmed = line.trim_start();
        if let Some(fence_ch) = in_fence {
            let closes = if fence_ch == '`' {
                trimmed.starts_with("```")
            } else {
                trimmed.starts_with("~~~")
            };
            if closes {
                in_fence = None;
            }
            out.push('\n');
            continue;
        }
        if trimmed.starts_with("```") {
            in_fence = Some('`');
            out.push('\n');
            continue;
        }
        if trimmed.starts_with("~~~") {
            in_fence = Some('~');
            out.push('\n');
            continue;
        }

        // Strip inline backtick spans on this prose line, preserving spaces/newlines
        let bytes = line.as_bytes();
        let mut i = 0;
        let mut inline_ticks: usize = 0;
        while i < bytes.len() {
            if bytes[i] == b'`' {
                let mut tick_end = i;
                while tick_end < bytes.len() && bytes[tick_end] == b'`' {
                    tick_end += 1;
                }
                let run = tick_end - i;
                if inline_ticks == 0 {
                    inline_ticks = run;
                } else if run == inline_ticks {
                    inline_ticks = 0;
                }
                out.push(' ');
                i = tick_end;
                continue;
            }
            if inline_ticks == 0 {
                let Some(ch) = line[i..].chars().next() else {
                    break;
                };
                out.push(ch);
                i += ch.len_utf8();
            } else {
                let Some(ch) = line[i..].chars().next() else {
                    break;
                };
                if ch == '\n' {
                    out.push('\n');
                    inline_ticks = 0;
                } else {
                    out.push(' ');
                }
                i += ch.len_utf8();
            }
        }
    }
    Cow::Owned(out)
}

fn extract_markdown_link_label(text: &str, url_start: usize) -> Option<String> {
    let bytes = text.as_bytes();
    if url_start < 3
        || bytes.get(url_start - 1) != Some(&b'(')
        || bytes.get(url_start - 2) != Some(&b']')
    {
        return None;
    }
    let close_bracket = url_start - 2;
    let search_floor = close_bracket.saturating_sub(180);
    let mut open_bracket = None;
    let mut idx = close_bracket;
    while idx > search_floor {
        idx -= 1;
        match bytes[idx] {
            b'\n' | b'\r' | b']' => return None,
            b'[' => {
                open_bracket = Some(idx);
                break;
            }
            _ => {}
        }
    }
    let open = open_bracket?;
    // Ignore Markdown images `![alt](url)`
    if open > 0 && bytes.get(open - 1) == Some(&b'!') {
        return None;
    }
    let raw_label = text.get(open + 1..close_bracket)?;
    let cleaned: String = raw_label
        .trim()
        .trim_matches(|c: char| matches!(c, '`' | '*' | '_' | '"' | '\''))
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ");
    let lower = cleaned.to_ascii_lowercase();
    if cleaned.is_empty()
        || lower.starts_with("http://")
        || lower.starts_with("https://")
        || cleaned.len() <= 1
    {
        return None;
    }
    Some(cleaned)
}

fn parse_pull_request_url(
    scheme: &str,
    authority: &str,
    path_only: &str,
) -> Option<(String, u64, String)> {
    let segs: Vec<&str> = path_only.split('/').filter(|s| !s.is_empty()).collect();
    if segs.len() < 4 {
        return None;
    }

    // GitLab: /<group...>/<repo>/-/merge_requests/<num>
    if let Some(dash_pos) = segs.iter().position(|s| *s == "-")
        && dash_pos >= 2
        && segs.get(dash_pos + 1).copied() == Some("merge_requests")
        && let Some(num_str) = segs.get(dash_pos + 2)
        && let Ok(number) = num_str.parse::<u64>()
        && number > 0
    {
        let group_repo = segs[..dash_pos].join("/");
        let canonical = format!("{scheme}://{authority}/{group_repo}/-/merge_requests/{number}");
        let repo = if dash_pos >= 2 {
            format!("{}/{}", segs[dash_pos - 2], segs[dash_pos - 1])
        } else {
            group_repo
        };
        return Some((canonical, number, repo));
    }

    // GitHub / GHE (`/owner/repo/pull/123`), Bitbucket (`/ws/repo/pull-requests/123`),
    // Gitea / Forgejo / Codeberg (`/owner/repo/pulls/123`).
    let kind_seg = segs[2];
    if matches!(kind_seg, "pull" | "pull-requests" | "pulls")
        && let Ok(number) = segs[3].parse::<u64>()
        && number > 0
    {
        let owner = segs[0];
        let repo_name = segs[1];
        let canonical = format!("{scheme}://{authority}/{owner}/{repo_name}/{kind_seg}/{number}");
        return Some((canonical, number, format!("{owner}/{repo_name}")));
    }

    None
}

fn is_generic_pr_label(label: &str, number: u64) -> bool {
    let trimmed = label.trim().to_ascii_lowercase();
    trimmed == format!("#{number}")
        || trimmed == format!("pr #{number}")
        || trimmed == format!("pr {number}")
        || trimmed == format!("mr !{number}")
        || trimmed == format!("!{number}")
        || trimmed == format!("pull request #{number}")
}

fn compact_link_fallback_label(display_host: &str, path_and_query: &str) -> String {
    let trimmed_path = path_and_query.trim_end_matches('/');
    if trimmed_path.is_empty() {
        return display_host.to_string();
    }
    let combined = format!("{display_host}{trimmed_path}");
    truncate_chars_head(&combined, 56)
}

pub(super) fn collect_session_urls_from_text(
    text: &str,
    seq: u64,
    pr_map: &mut HashMap<String, SessionPullRequestView>,
    mut link_map: Option<&mut HashMap<String, SessionLinkView>>,
) {
    if text.is_empty() || !text.contains("://") {
        return;
    }
    let lower = text.to_ascii_lowercase();
    let mut offset = 0;

    while offset < lower.len() {
        let rel_http = lower[offset..].find("http://");
        let rel_https = lower[offset..].find("https://");
        let (rel, scheme_len) = match (rel_http, rel_https) {
            (Some(a), Some(b)) => {
                if a <= b {
                    (a, 7)
                } else {
                    (b, 8)
                }
            }
            (Some(a), None) => (a, 7),
            (None, Some(b)) => (b, 8),
            (None, None) => break,
        };
        let start = offset + rel;
        let after_scheme = start + scheme_len;
        let word_boundary = if start == 0 {
            true
        } else {
            text[..start]
                .chars()
                .next_back()
                .is_none_or(|c| !c.is_alphanumeric() && c != '_')
        };
        if !word_boundary || !text.is_char_boundary(after_scheme) {
            offset = after_scheme;
            continue;
        }

        let mut url_end = after_scheme;
        let mut paren_depth: usize = 0;
        while url_end < text.len() {
            let Some(ch) = text[url_end..].chars().next() else {
                break;
            };
            if ch.is_whitespace()
                || matches!(
                    ch,
                    '"' | '\''
                        | '`'
                        | '<'
                        | '>'
                        | ']'
                        | '['
                        | '{'
                        | '}'
                        | '|'
                        | '\\'
                        | '。'
                        | '，'
                        | '；'
                        | '：'
                        | '、'
                        | '）'
                        | '】'
                        | '」'
                        | '』'
                        | '》'
                )
            {
                break;
            }
            if ch == '(' {
                paren_depth += 1;
            } else if ch == ')' {
                if paren_depth == 0 {
                    break;
                }
                paren_depth -= 1;
            }
            url_end += ch.len_utf8();
        }

        let raw_url = text[start..url_end].trim_end_matches(&['.', ',', ';', ':', '!', '?'][..]);
        offset = url_end.max(after_scheme);

        if raw_url.len() <= scheme_len
            || raw_url.contains('$')
            || raw_url.contains('*')
            || raw_url.contains("...")
        {
            continue;
        }

        let scheme = if scheme_len == 8 { "https" } else { "http" };
        let after = &raw_url[scheme_len..];
        let auth_end = after.find(&['/', '?', '#'][..]).unwrap_or(after.len());
        let authority = &after[..auth_end];
        if authority.is_empty() || authority.contains('@') {
            continue;
        }
        let host_part = if authority.starts_with('[') {
            authority
                .find(']')
                .map(|end| &authority[..=end])
                .unwrap_or(authority)
        } else {
            authority.split(':').next().unwrap_or(authority)
        };
        let host_lower = host_part.to_ascii_lowercase();
        if is_ignored_external_host(&host_lower) {
            continue;
        }

        let rest = &after[auth_end..];
        let path_end = rest.find(&['?', '#'][..]).unwrap_or(rest.len());
        let path_only = &rest[..path_end];
        let md_label = extract_markdown_link_label(text, start);

        if let Some((canonical_url, number, repo)) =
            parse_pull_request_url(scheme, authority, path_only)
        {
            let title = md_label
                .as_deref()
                .filter(|lbl| !is_generic_pr_label(lbl, number))
                .map(|lbl| truncate_chars_head(lbl, 72));
            let key = canonical_url.to_ascii_lowercase();
            pr_map
                .entry(key)
                .and_modify(|prev| {
                    prev.last_seq = prev.last_seq.max(seq);
                    if prev.title.is_none() && title.is_some() {
                        prev.title = title.clone();
                    }
                })
                .or_insert_with(|| SessionPullRequestView {
                    url: canonical_url,
                    number,
                    repo,
                    title,
                    last_seq: seq,
                });
            continue;
        }

        let Some(links) = link_map.as_deref_mut() else {
            continue;
        };

        if is_static_asset_url_path(&path_only.to_ascii_lowercase()) {
            continue;
        }

        let display_host = host_lower.strip_prefix("www.").unwrap_or(&host_lower);
        let canonical_url = if rest == "/" {
            raw_url[..raw_url.len() - 1].to_string()
        } else {
            raw_url.to_string()
        };
        let fallback_label = compact_link_fallback_label(display_host, path_only);
        let has_md_label = md_label.is_some();
        let label = md_label
            .map(|lbl| truncate_chars_head(&lbl, 64))
            .unwrap_or_else(|| fallback_label.clone());
        let key = canonical_url.to_ascii_lowercase();
        links
            .entry(key)
            .and_modify(|prev| {
                prev.last_seq = prev.last_seq.max(seq);
                if has_md_label && prev.label == fallback_label {
                    prev.label = label.clone();
                }
            })
            .or_insert_with(|| SessionLinkView {
                url: canonical_url,
                label,
                host: display_host.to_string(),
                last_seq: seq,
            });
    }
}

fn collect_prose_urls(
    text: &str,
    seq: u64,
    pr_map: &mut HashMap<String, SessionPullRequestView>,
    link_map: &mut HashMap<String, SessionLinkView>,
) {
    if text.is_empty() || !text.contains("://") {
        return;
    }
    let prose = strip_markdown_code_regions(text);
    let stripped_code = matches!(prose, Cow::Owned(_));
    if !stripped_code || prose.contains("://") {
        collect_session_urls_from_text(&prose, seq, pr_map, Some(link_map));
    }
    // Also scan full raw text for PR URLs alone in case a PR URL was pasted inside inline backticks.
    if stripped_code
        && (contains_ascii_case_insensitive(text, "/pull/")
            || contains_ascii_case_insensitive(text, "/pulls/")
            || contains_ascii_case_insensitive(text, "/merge_requests/")
            || contains_ascii_case_insensitive(text, "/pull-requests/"))
    {
        collect_session_urls_from_text(text, seq, pr_map, None);
    }
}

fn extract_legacy_log_path_from_line(line: &str) -> Option<String> {
    for marker in ["Task logs are available at: file://", "Log: file://"] {
        if let Some(idx) = line.find(marker) {
            let rest = &line[idx + marker.len()..];
            let path = rest
                .split(|c: char| c.is_whitespace() || matches!(c, '"' | '\'' | ')'))
                .next()
                .unwrap_or("")
                .trim_end_matches('.');
            if !path.is_empty() {
                return Some(path.to_string());
            }
        }
    }
    None
}

/// Strict header-anchored fallback parser for legacy persisted timelines written before structured
/// `BackgroundTaskInfo` existed.
///
/// Only recognizes authentic Antigravity background-task headers where optional blank lines and
/// `Created At:` metadata lines are immediately followed at column 0 by
/// `Tool is running as a background task with task id: <session>/<task>`. Completed tool outputs
/// (`Completed At:`, `Command exited with code`, `Showing lines `, `Command output:`), source code
/// snippets, and embedded quotes are strictly rejected.
pub(crate) fn parse_legacy_bg_task_metadata(
    output_preview: &str,
) -> Option<(String, Option<String>, Option<String>)> {
    const MARKER: &str = "Tool is running as a background task with task id:";
    let mut lines = output_preview.lines().enumerate();
    let mut marker_rest: Option<&str> = None;
    let mut marker_idx: usize = 0;

    for (idx, raw_line) in lines.by_ref() {
        let line = raw_line.trim_end_matches('\r');
        if line.trim().is_empty() {
            if idx >= 4 {
                return None;
            }
            continue;
        }
        if line.starts_with("Created At:") {
            if idx >= 4 {
                return None;
            }
            continue;
        }
        if let Some(rest) = line.strip_prefix(MARKER) {
            marker_rest = Some(rest);
            marker_idx = idx;
        }
        break;
    }

    let task_id = marker_rest?.trim().trim_end_matches('.');
    let (session_part, task_part) = task_id.split_once('/')?;
    if session_part.is_empty()
        || task_part.is_empty()
        || !task_id
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '/' | ':' | '.'))
    {
        return None;
    }

    let mut label: Option<String> = None;
    let mut log_path: Option<String> = None;
    for (idx, raw_line) in lines {
        if idx > marker_idx + 10 {
            break;
        }
        let line = raw_line.trim_end_matches('\r');
        if line.starts_with("Log output:") {
            break;
        }
        if label.is_none()
            && let Some(desc) = line.strip_prefix("Task Description:")
        {
            let trimmed = desc.trim();
            if !trimmed.is_empty() {
                label = Some(trimmed.to_string());
            }
        }
        if log_path.is_none()
            && let Some(path) = extract_legacy_log_path_from_line(line)
        {
            log_path = Some(path);
        }
    }

    Some((task_id.to_string(), label, log_path))
}

fn truncate_with_ellipsis(raw: &str, max_chars: usize) -> String {
    let collapsed = raw.split_whitespace().collect::<Vec<_>>().join(" ");
    if collapsed.chars().count() <= max_chars {
        return collapsed;
    }
    let keep = max_chars.saturating_sub(1);
    let prefix: String = collapsed.chars().take(keep).collect();
    format!("{}…", prefix.trim_end())
}

fn is_env_assignment_token(tok: &str) -> bool {
    let Some((lhs, _)) = tok.split_once('=') else {
        return false;
    };
    !lhs.is_empty()
        && lhs
            .chars()
            .next()
            .is_some_and(|c| c.is_ascii_alphabetic() || c == '_')
        && lhs.chars().all(|c| c.is_ascii_alphanumeric() || c == '_')
}

fn is_shell_like_text(raw: &str) -> bool {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return false;
    }
    if starts_with_ignore_ascii_case(trimmed, "sleep ")
        || starts_with_ignore_ascii_case(trimmed, "cd ")
        || starts_with_ignore_ascii_case(trimmed, "set -")
        || starts_with_ignore_ascii_case(trimmed, "export ")
        || trimmed.starts_with("/bin/")
        || trimmed.starts_with("/usr/bin/")
        || trimmed.starts_with("./")
        || trimmed.starts_with("$ ")
        || trimmed.contains("&&")
        || trimmed.contains("||")
        || trimmed.contains('|')
        || trimmed.contains("$(")
        || trimmed.contains(';')
    {
        return true;
    }
    let first_tok = trimmed.split_whitespace().next().unwrap_or("");
    if is_env_assignment_token(first_tok) {
        return true;
    }
    matches!(
        first_tok,
        "gh" | "cargo"
            | "npm"
            | "pnpm"
            | "yarn"
            | "bun"
            | "npx"
            | "vitest"
            | "vite"
            | "next"
            | "tsc"
            | "node"
            | "git"
            | "pytest"
            | "python"
            | "python3"
            | "uv"
            | "go"
            | "xcodebuild"
            | "gradle"
            | "gradlew"
            | "docker"
            | "kubectl"
            | "sh"
            | "bash"
            | "zsh"
            | "env"
            | "nohup"
            | "timeout"
            | "caffeinate"
    )
}

fn format_timer_duration_short(total_seconds: u64) -> String {
    let secs = total_seconds.max(1);
    if secs < 60 {
        return format!("{secs}s");
    }
    let minutes = secs / 60;
    let rem_secs = secs % 60;
    if minutes >= 60 {
        let hours = minutes / 60;
        let rem_min = minutes % 60;
        return if rem_min > 0 {
            format!("{hours}h {rem_min}m")
        } else {
            format!("{hours}h")
        };
    }
    if rem_secs > 0 {
        format!("{minutes}m {rem_secs}s")
    } else {
        format!("{minutes}m")
    }
}

fn extract_timer_bg_details(
    detail: &ToolCallDetail,
    clean_label: Option<&str>,
) -> (Option<String>, Option<String>, Option<String>) {
    let mut fallback_title: Option<String> = None;
    let mut subtitle_parts: Vec<String> = Vec::new();
    let mut prompt_preview: Option<String> = None;

    if let ToolCallDetail::Generic { arguments_json, .. } = detail
        && let Ok(serde_json::Value::Object(map)) =
            serde_json::from_str::<serde_json::Value>(arguments_json)
    {
        let duration_secs = map
            .get("duration_seconds")
            .or_else(|| map.get("DurationSeconds"))
            .and_then(serde_json::Value::as_f64)
            .filter(|v| v.is_finite() && *v > 0.0)
            .map(|v| v.round() as u64);
        let cron = map
            .get("cron_expression")
            .or_else(|| map.get("CronExpression"))
            .and_then(serde_json::Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty());
        let condition = map
            .get("timer_condition")
            .or_else(|| map.get("TimerCondition"))
            .or_else(|| map.get("condition"))
            .and_then(serde_json::Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty() && !s.eq_ignore_ascii_case("never"));
        let prompt = map
            .get("prompt")
            .or_else(|| map.get("Prompt"))
            .and_then(serde_json::Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty());

        if let Some(c) = cron {
            fallback_title = Some(truncate_with_ellipsis(&format!("Scheduled · {c}"), 48));
            subtitle_parts.push(c.to_string());
        } else if let Some(secs) = duration_secs {
            let dur = format_timer_duration_short(secs);
            fallback_title = Some(format!("Timer · {dur}"));
            subtitle_parts.push(dur);
        }
        if let Some(cond) = condition {
            subtitle_parts.push(cond.to_string());
        }
        if let Some(p) = prompt {
            prompt_preview = Some(p.to_string());
        }
    }

    if prompt_preview.is_none()
        && let Some(lbl) = clean_label
        && let Some((_, tail)) = lbl.split_once(',')
        && let Some(p) = tail
            .trim()
            .strip_prefix("Prompt:")
            .or_else(|| tail.trim().strip_prefix("prompt:"))
            .map(str::trim)
            .filter(|p| !p.is_empty())
    {
        prompt_preview = Some(p.to_string());
    }

    let subtitle = (!subtitle_parts.is_empty()).then(|| subtitle_parts.join(" · "));
    (fallback_title, subtitle, prompt_preview)
}

fn format_timer_or_cron_label(label: &str) -> Option<String> {
    let trimmed = label.trim();
    if let Some(rest) = trimmed
        .strip_prefix("Timer:")
        .or_else(|| trimmed.strip_prefix("timer:"))
    {
        let rest = rest.trim();
        let (dur_part, prompt_part) = match rest.split_once(',') {
            Some((d, tail)) => {
                let prompt = tail
                    .trim()
                    .strip_prefix("Prompt:")
                    .or_else(|| tail.trim().strip_prefix("prompt:"))
                    .map(str::trim)
                    .filter(|p| !p.is_empty());
                (d.trim(), prompt)
            }
            None => (rest, None),
        };
        if dur_part.is_empty() {
            return Some("Timer".to_string());
        }
        if let Some(p) = prompt_part {
            let first_line = p
                .lines()
                .map(str::trim)
                .find(|l| !l.is_empty())
                .unwrap_or("");
            let collapsed = first_line.split_whitespace().collect::<Vec<_>>().join(" ");
            if !collapsed.is_empty() && collapsed.chars().count() <= 24 {
                return Some(truncate_with_ellipsis(
                    &format!("Timer · {dur_part} · {collapsed}"),
                    48,
                ));
            }
        }
        return Some(truncate_with_ellipsis(&format!("Timer · {dur_part}"), 48));
    }
    if starts_with_ignore_ascii_case(trimmed, "cron:") {
        return Some("Scheduled task".to_string());
    }
    None
}

fn split_shell_chain_segments(raw: &str) -> Vec<String> {
    let mut segments = Vec::new();
    let mut current = String::new();
    let mut in_single = false;
    let mut in_double = false;
    let mut escaped = false;
    let mut chars = raw.chars().peekable();

    while let Some(ch) = chars.next() {
        if escaped {
            current.push(ch);
            escaped = false;
            continue;
        }
        if ch == '\\' && !in_single {
            current.push(ch);
            escaped = true;
            continue;
        }
        if ch == '\'' && !in_double {
            in_single = !in_single;
            current.push(ch);
            continue;
        }
        if ch == '"' && !in_single {
            in_double = !in_double;
            current.push(ch);
            continue;
        }
        if !in_single && !in_double {
            if ch == '\n' || ch == ';' {
                let trimmed = current.trim();
                if !trimmed.is_empty() && !trimmed.starts_with('#') {
                    segments.push(trimmed.to_string());
                }
                current.clear();
                continue;
            }
            if ch == '&' && chars.peek() == Some(&'&') {
                let _ = chars.next();
                let trimmed = current.trim();
                if !trimmed.is_empty() && !trimmed.starts_with('#') {
                    segments.push(trimmed.to_string());
                }
                current.clear();
                continue;
            }
        }
        current.push(ch);
    }

    let trimmed = current.trim();
    if !trimmed.is_empty() && !trimmed.starts_with('#') {
        segments.push(trimmed.to_string());
    }
    segments
}

fn strip_unquoted_pipe_and_redirects(seg: &str) -> String {
    let mut out = String::with_capacity(seg.len());
    let mut in_single = false;
    let mut in_double = false;
    let mut escaped = false;
    let mut hit_redirect = false;

    for ch in seg.chars() {
        if escaped {
            out.push(ch);
            escaped = false;
            continue;
        }
        if ch == '\\' && !in_single {
            out.push(ch);
            escaped = true;
            continue;
        }
        if ch == '\'' && !in_double {
            in_single = !in_single;
            out.push(ch);
            continue;
        }
        if ch == '"' && !in_single {
            in_double = !in_double;
            out.push(ch);
            continue;
        }
        if !in_single && !in_double {
            if ch == '|' {
                break;
            }
            if ch == '>' {
                hit_redirect = true;
                break;
            }
        }
        out.push(ch);
    }

    if hit_redirect {
        let trimmed = out.trim_end();
        let cleaned = trimmed
            .strip_suffix('&')
            .or_else(|| {
                let last = trimmed.chars().next_back()?;
                if !last.is_ascii_digit() {
                    return None;
                }
                let before = &trimmed[..trimmed.len() - last.len_utf8()];
                if before.is_empty() || before.chars().next_back().is_some_and(char::is_whitespace)
                {
                    Some(before)
                } else {
                    None
                }
            })
            .unwrap_or(trimmed);
        cleaned.trim().to_string()
    } else {
        out.trim().to_string()
    }
}

fn unwrap_shell_dash_c(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    let mut parts = trimmed.splitn(3, char::is_whitespace);
    let bin = parts.next()?;
    let bin_name = bin.rsplit('/').next().unwrap_or(bin);
    if !matches!(bin_name, "sh" | "bash" | "zsh") {
        return None;
    }
    let flag = parts.next()?.trim();
    if !matches!(flag, "-c" | "-lc" | "-cl") {
        return None;
    }
    let body = parts.next()?.trim();
    let unwrapped = if (body.starts_with('"') && body.ends_with('"') && body.len() >= 2)
        || (body.starts_with('\'') && body.ends_with('\'') && body.len() >= 2)
    {
        &body[1..body.len() - 1]
    } else {
        body
    };
    (!unwrapped.trim().is_empty()).then(|| unwrapped.trim().to_string())
}

fn strip_leading_env_and_wrappers(seg: &str) -> String {
    let mut tokens: Vec<&str> = seg
        .trim()
        .trim_start_matches("$ ")
        .split_whitespace()
        .collect();
    let mut idx = 0usize;
    while idx < tokens.len() {
        let tok = tokens[idx];
        if is_env_assignment_token(tok) {
            idx += 1;
            continue;
        }
        if matches!(tok, "env" | "nohup" | "time" | "exec") {
            idx += 1;
            continue;
        }
        if tok == "caffeinate" {
            idx += 1;
            while idx < tokens.len() && tokens[idx].starts_with('-') {
                idx += 1;
            }
            continue;
        }
        if tok == "timeout" {
            idx += 1;
            while idx < tokens.len() && tokens[idx].starts_with('-') {
                idx += 1;
            }
            if idx < tokens.len() {
                idx += 1; // skip duration token
            }
            continue;
        }
        break;
    }
    tokens.drain(..idx);
    tokens.join(" ")
}

fn is_shell_setup_boilerplate(cleaned_seg: &str) -> bool {
    let first = cleaned_seg.split_whitespace().next().unwrap_or("");
    matches!(
        first,
        "cd" | "sleep" | "set" | "export" | "unset" | "ulimit" | "umask" | "true" | ":"
    )
}

fn extract_primary_shell_command(raw: &str) -> String {
    let unwrapped = unwrap_shell_dash_c(raw);
    let source = unwrapped.as_deref().unwrap_or(raw);
    let segments = split_shell_chain_segments(source);
    for seg in &segments {
        let stripped = strip_leading_env_and_wrappers(seg);
        if stripped.is_empty() || is_shell_setup_boilerplate(&stripped) {
            continue;
        }
        return stripped;
    }
    segments
        .last()
        .map(|s| strip_leading_env_and_wrappers(s))
        .unwrap_or_default()
}

fn extract_cargo_package_arg(tokens: &[&str]) -> Option<String> {
    let mut idx = 0usize;
    while idx < tokens.len() {
        let tok = tokens[idx];
        if (tok == "-p" || tok == "--package")
            && let Some(pkg) = tokens.get(idx + 1)
            && !pkg.starts_with('-')
            && !pkg.is_empty()
        {
            return Some((*pkg).to_string());
        }
        if let Some(pkg) = tok.strip_prefix("--package=")
            && !pkg.is_empty()
        {
            return Some(pkg.to_string());
        }
        idx += 1;
    }
    None
}

pub(super) fn summarize_shell_command(raw_command: &str) -> Option<String> {
    let primary_full = extract_primary_shell_command(raw_command);
    if primary_full.is_empty() {
        return None;
    }
    let primary_cmd = strip_unquoted_pipe_and_redirects(&primary_full);
    let tokens: Vec<&str> = primary_cmd.split_whitespace().collect();
    let first = *tokens.first()?;
    let bin = first.rsplit('/').next().unwrap_or(first);

    match bin {
        "gh" => match (tokens.get(1).copied(), tokens.get(2).copied()) {
            (Some("pr"), Some("checks")) => {
                let is_watch = tokens.iter().any(|t| *t == "--watch" || *t == "-w");
                let pr_num = tokens[3..].iter().find_map(|t| {
                    let clean = t.trim_start_matches('#');
                    (!clean.is_empty() && clean.chars().all(|c| c.is_ascii_digit()))
                        .then_some(clean)
                });
                let verb = if is_watch { "Watch" } else { "Check" };
                return Some(match pr_num {
                    Some(n) => format!("{verb} PR #{n} CI"),
                    None => format!("{verb} PR CI"),
                });
            }
            (Some("run"), Some("watch")) => return Some("Watch GitHub Actions".to_string()),
            (Some("pr"), Some("create")) => return Some("Create pull request".to_string()),
            (Some("pr"), Some("merge")) => return Some("Merge pull request".to_string()),
            _ => {}
        },
        "cargo" => {
            let sub = tokens.get(1).copied().unwrap_or("");
            let sub2 = tokens.get(2).copied().unwrap_or("");
            let pkg = extract_cargo_package_arg(&tokens);
            let with_pkg = |base: &str| match &pkg {
                Some(p) => truncate_with_ellipsis(&format!("{base} ({p})"), 48),
                None => base.to_string(),
            };
            match (sub, sub2) {
                ("tauri", "build") => return Some("Build Desktop app".to_string()),
                ("tauri", "dev") => return Some("Run dev server".to_string()),
                ("test", _) => return Some(with_pkg("Run Rust tests")),
                ("clippy", _) => return Some(with_pkg("Lint Rust")),
                ("build", _) => return Some(with_pkg("Build Rust")),
                ("run", _) => return Some("Run local app".to_string()),
                _ => {}
            }
        }
        "npm" | "pnpm" | "yarn" | "bun" => {
            let sub = tokens.get(1).copied().unwrap_or("");
            let script = if sub == "run" {
                tokens.get(2).copied().unwrap_or("")
            } else {
                sub
            };
            let script_arg = if sub == "run" {
                tokens.get(3).copied().unwrap_or("")
            } else {
                tokens.get(2).copied().unwrap_or("")
            };
            match script {
                "test" | "vitest" => return Some("Run frontend tests".to_string()),
                "tauri" if script_arg == "build" => return Some("Build Desktop app".to_string()),
                "tauri" if script_arg == "dev" => return Some("Run dev server".to_string()),
                "build" => return Some("Build frontend".to_string()),
                "typecheck" | "tsc" => return Some("Typecheck frontend".to_string()),
                "dev" | "start" | "preview" => return Some("Run dev server".to_string()),
                _ => {}
            }
        }
        "npx" => match (tokens.get(1).copied(), tokens.get(2).copied()) {
            (Some("vitest"), _) => return Some("Run frontend tests".to_string()),
            (Some("vite"), Some("build")) => return Some("Build frontend".to_string()),
            (Some("vite"), _) | (Some("next"), Some("dev")) => {
                return Some("Run dev server".to_string());
            }
            (Some("tsc"), _) => return Some("Typecheck frontend".to_string()),
            (Some("tauri"), Some("build")) => return Some("Build Desktop app".to_string()),
            (Some("tauri"), Some("dev")) => return Some("Run dev server".to_string()),
            _ => {}
        },
        "vitest" => return Some("Run frontend tests".to_string()),
        "vite" => {
            if tokens.get(1).copied() == Some("build") {
                return Some("Build frontend".to_string());
            }
            return Some("Run dev server".to_string());
        }
        "next" => {
            if tokens.get(1).copied() == Some("dev") {
                return Some("Run dev server".to_string());
            }
            if tokens.get(1).copied() == Some("build") {
                return Some("Build frontend".to_string());
            }
        }
        "tsc" => return Some("Typecheck frontend".to_string()),
        "node" => {
            if tokens.contains(&"--test") {
                return Some("Run frontend tests".to_string());
            }
        }
        "git" => {
            if matches!(tokens.get(1).copied(), Some("push" | "pull" | "fetch")) {
                return Some("Sync Git remote".to_string());
            }
        }
        "pytest" => return Some("Run Python tests".to_string()),
        "python" | "python3" => {
            if tokens.windows(2).any(|w| w == ["-m", "pytest"]) {
                return Some("Run Python tests".to_string());
            }
            return Some("Run Python script".to_string());
        }
        "uv" => {
            if tokens.contains(&"pytest") {
                return Some("Run Python tests".to_string());
            }
        }
        "go" => match tokens.get(1).copied() {
            Some("test") => return Some("Run Go tests".to_string()),
            Some("build") => return Some("Build Go project".to_string()),
            _ => {}
        },
        "xcodebuild" => return Some("Build iOS / macOS app".to_string()),
        "gradle" | "gradlew" => return Some("Build Android app".to_string()),
        "docker" => return Some("Run container task".to_string()),
        "kubectl" => return Some("Run Kubernetes task".to_string()),
        _ => {}
    }

    Some(truncate_with_ellipsis(&primary_cmd, 44))
}

/// Deterministic, zero-API-quota human-readable title formatter for asynchronous background tasks.
pub fn summarize_background_task_title(
    label: Option<&str>,
    command: Option<&str>,
    summary_title: &str,
) -> String {
    let clean_label = label.map(str::trim).filter(|s| !s.is_empty());

    if let Some(lbl) = clean_label
        && !is_shell_like_text(lbl)
    {
        if let Some(formatted) = format_timer_or_cron_label(lbl) {
            return formatted;
        }
        return truncate_with_ellipsis(lbl, 48);
    }

    if let Some(cmd) = command.map(str::trim).filter(|s| !s.is_empty())
        && let Some(summarized) = summarize_shell_command(cmd)
    {
        return summarized;
    }

    if let Some(lbl) = clean_label
        && let Some(summarized) = summarize_shell_command(lbl)
    {
        return summarized;
    }

    let clean_summary = summary_title.trim();
    if !clean_summary.is_empty()
        && !clean_summary.eq_ignore_ascii_case("run shell")
        && !clean_summary.eq_ignore_ascii_case("shell")
    {
        if is_shell_like_text(clean_summary)
            && let Some(summarized) = summarize_shell_command(clean_summary)
        {
            return summarized;
        }
        return truncate_with_ellipsis(clean_summary, 48);
    }

    "Background task".to_string()
}

pub(super) fn is_generic_subagent_role(role: &str) -> bool {
    let trimmed = role.trim();
    trimmed.is_empty() || trimmed.eq_ignore_ascii_case("subagent")
}

fn derive_subagent_title_from_prompt(prompt: &str) -> Option<String> {
    let first_line = prompt.lines().map(str::trim).find(|l| !l.is_empty())?;
    let cleaned = strip_markdown_line_prefix(first_line);
    let collapsed = cleaned.split_whitespace().collect::<Vec<_>>().join(" ");
    if collapsed.is_empty() {
        return None;
    }
    Some(truncate_with_ellipsis(&collapsed, 36))
}

pub(super) fn resolve_subagent_display_role(
    raw_role: &str,
    prompt_or_subtitle: Option<&str>,
) -> String {
    let trimmed = raw_role.trim();
    if !is_generic_subagent_role(trimmed) {
        return trimmed.to_string();
    }
    if let Some(derived) = prompt_or_subtitle.and_then(derive_subagent_title_from_prompt) {
        return derived;
    }
    "Subagent".to_string()
}

#[derive(Clone, Copy)]
pub(super) enum PlanTool {
    UpdateSteps,
    UpdatePlan,
    TodoWrite,
    TaskCreate,
    TaskUpdate,
}

pub(super) fn plan_action_label(status: ToolCallStatus) -> &'static str {
    match status {
        ToolCallStatus::Running => "Updating plan…",
        ToolCallStatus::Completed => "Updated plan",
        ToolCallStatus::Failed => "Plan update failed",
        ToolCallStatus::Denied => "Declined plan update",
    }
}

impl PlanTool {
    pub(super) fn named(name: &str) -> Option<Self> {
        let lower = name.trim().to_ascii_lowercase();
        // Codex uses "server/tool", while Claude and ACP also expose MCP tool names.
        let mut name = lower
            .split_once('/')
            .map_or(lower.as_str(), |(_, tool)| tool);
        loop {
            if let Some(inner) = name
                .strip_prefix("run ")
                .or_else(|| name.strip_prefix("default_api:"))
            {
                name = inner.trim_start();
            } else if let Some(inner) = name.strip_prefix("mcp__") {
                name = inner.rsplit("__").next().unwrap_or(inner).trim_start();
            } else {
                break;
            }
        }
        match name {
            "update_steps" => Some(Self::UpdateSteps),
            "update_plan" => Some(Self::UpdatePlan),
            "todowrite" | "todo_write" => Some(Self::TodoWrite),
            "taskcreate" | "task_create" => Some(Self::TaskCreate),
            "taskupdate" | "task_update" => Some(Self::TaskUpdate),
            _ => None,
        }
    }
}

impl SessionPlanStepStatus {
    fn from_provider(value: &str) -> Self {
        match value.trim() {
            "done" | "completed" => Self::Completed,
            "in_progress" | "inProgress" | "running" => Self::InProgress,
            "skipped" | "cancelled" | "canceled" => Self::Skipped,
            "failed" | "error" => Self::Failed,
            _ => Self::Pending,
        }
    }
}

#[derive(Default)]
struct SessionPlan {
    steps: Vec<SessionPlanStepView>,
    new_turn: bool,
    has_settled_assistant: bool,
    // Native Claude task numbers span turns and are not reused after deletion.
    last_task_number: u64,
    create_calls: HashSet<String>,
}

fn plan_text(value: &serde_json::Value) -> Option<&str> {
    value.as_str().map(str::trim).filter(|s| !s.is_empty())
}

fn created_task_id(preview: &serde_json::Value) -> Option<String> {
    // Some captured tool envelopes retain the structured result or its text preview.
    // Current Claude Generic events normally retain only the tool input.
    let decoded;
    let result = if let Some(text) = preview.as_str() {
        if let Some((id, rest)) = text
            .trim()
            .strip_prefix("Task #")
            .and_then(|rest| rest.split_once(' '))
            && rest.starts_with("created")
            && !id.is_empty()
        {
            return Some(id.to_owned());
        }
        decoded = serde_json::from_str(text).ok()?;
        &decoded
    } else {
        preview
    };
    result
        .pointer("/task/id")
        .and_then(plan_text)
        .map(str::to_owned)
}

impl SessionPlan {
    fn observe(&mut self, item: &TimelineItemView, has_open_turn: bool) {
        if starts_stage_turn(item, has_open_turn, self.has_settled_assistant) {
            self.new_turn = true;
            self.has_settled_assistant = false;
            self.create_calls.clear();
            return;
        }
        if matches!(
            item,
            TimelineItemView::AssistantMessage {
                streaming: false,
                ..
            }
        ) {
            self.has_settled_assistant = true;
        }
        match item {
            TimelineItemView::ToolCall {
                seq,
                call_id,
                status: ToolCallStatus::Running | ToolCallStatus::Completed,
                detail:
                    ToolCallDetail::Generic {
                        tool_name,
                        arguments_json,
                    },
                ..
            } => {
                if let Some(tool) = PlanTool::named(tool_name)
                    && let Ok(args) = serde_json::from_str(arguments_json)
                {
                    self.apply_tool(tool, &args, call_id, *seq);
                }
            }
            TimelineItemView::Notice { seq, message, .. } => {
                if let Some(rows) = acp_plan_steps(message, *seq) {
                    self.replace_snapshot(rows);
                }
            }
            _ => {}
        }
    }

    fn apply_tool(&mut self, tool: PlanTool, args: &serde_json::Value, call_id: &str, seq: u64) {
        let (list_key, title_key) = match tool {
            PlanTool::UpdateSteps => ("steps", "title"),
            PlanTool::UpdatePlan => ("plan", "step"),
            PlanTool::TodoWrite => ("todos", "content"),
            PlanTool::TaskCreate => return self.create_task(args, call_id, seq),
            PlanTool::TaskUpdate => return self.update_task(args, seq),
        };
        if let Some(entries) = args[list_key].as_array() {
            let rows = entries
                .iter()
                .map(|row| {
                    Some(SessionPlanStepView {
                        id: plan_text(&row["id"]).unwrap_or_default().to_owned(),
                        title: plan_text(&row[title_key])?.to_owned(),
                        status: SessionPlanStepStatus::from_provider(
                            row["status"].as_str().unwrap_or_default(),
                        ),
                        active_form: plan_text(&row["activeForm"]).map(str::to_owned),
                        updated_seq: seq,
                    })
                })
                .collect::<Option<Vec<_>>>();
            if let Some(rows) = rows {
                self.replace_snapshot(rows);
            }
        }
    }

    fn create_task(&mut self, args: &serde_json::Value, call_id: &str, seq: u64) {
        let Some(title) = plan_text(&args["subject"]) else {
            return;
        };
        if !call_id.is_empty() && !self.create_calls.insert(call_id.to_owned()) {
            return;
        }
        if self.new_turn {
            self.steps.clear();
            self.new_turn = false;
        }
        let id = created_task_id(&args["output_preview"]).unwrap_or_else(|| {
            loop {
                let Some(next) = self.last_task_number.checked_add(1) else {
                    return call_id.to_owned();
                };
                self.last_task_number = next;
                let id = next.to_string();
                if !self.steps.iter().any(|step| step.id == id) {
                    return id;
                }
            }
        });
        if let Ok(number) = id.parse::<u64>() {
            self.last_task_number = self.last_task_number.max(number);
        }
        if !self.steps.iter().any(|step| step.id == id) {
            self.steps.push(SessionPlanStepView {
                id,
                title: title.to_owned(),
                active_form: plan_text(&args["activeForm"]).map(str::to_owned),
                status: SessionPlanStepStatus::Pending,
                updated_seq: seq,
            });
        }
    }

    fn update_task(&mut self, args: &serde_json::Value, seq: u64) {
        let Some(id) = plan_text(&args["taskId"]) else {
            return;
        };
        let Some(index) = self.steps.iter().position(|step| step.id == id) else {
            return;
        };
        let status = plan_text(&args["status"]);
        if status == Some("deleted") {
            self.steps.remove(index);
            return;
        }
        let step = &mut self.steps[index];
        let subject = plan_text(&args["subject"]);
        let active_form = args["activeForm"].as_str();
        if status.is_none() && subject.is_none() && active_form.is_none() {
            return;
        }
        if let Some(status) = status {
            step.status = SessionPlanStepStatus::from_provider(status);
        }
        if let Some(title) = subject {
            step.title = title.to_owned();
        }
        if active_form.is_some() {
            step.active_form = plan_text(&args["activeForm"]).map(str::to_owned);
        }
        step.updated_seq = seq;
    }

    fn replace_snapshot(&mut self, mut steps: Vec<SessionPlanStepView>) {
        // Snapshot tools without IDs can reorder their steps. Match by title and
        // occurrence within this turn, allocating compact IDs only for new rows.
        let mut previous = HashMap::<&str, Vec<&String>>::new();
        if !self.new_turn {
            for step in self.steps.iter().rev() {
                previous.entry(&step.title).or_default().push(&step.id);
            }
        }
        let mut ids = HashSet::new();
        for (index, step) in steps.iter_mut().enumerate() {
            if step.id.is_empty() {
                step.id = previous
                    .get_mut(step.title.as_str())
                    .and_then(Vec::pop)
                    .cloned()
                    .unwrap_or_else(|| format!("plan-{}-{index}", step.updated_seq));
            }
            if !ids.insert(step.id.as_str()) {
                return;
            }
        }
        self.steps = steps;
        self.new_turn = false;
    }
}

fn acp_plan_steps(message: &str, seq: u64) -> Option<Vec<SessionPlanStepView>> {
    let mut steps: Vec<SessionPlanStepView> = Vec::new();
    for line in message.strip_prefix("Plan:\n")?.lines() {
        let entry = line.split_once("] ").and_then(|(marker, title)| {
            let status = match marker {
                "[x" => SessionPlanStepStatus::Completed,
                "[~" => SessionPlanStepStatus::InProgress,
                "[ " => SessionPlanStepStatus::Pending,
                "[-" => SessionPlanStepStatus::Skipped,
                "[!" => SessionPlanStepStatus::Failed,
                _ => return None,
            };
            Some((status, title.trim()))
        });
        if let Some((status, title)) = entry {
            if title.is_empty() {
                return None;
            }
            steps.push(SessionPlanStepView {
                id: String::new(),
                title: title.to_owned(),
                status,
                active_form: None,
                updated_seq: seq,
            });
        } else {
            // ACP content can span lines. The adapters prefix only the first line.
            let step = steps.last_mut()?;
            step.title.push('\n');
            step.title.push_str(line);
        }
    }
    Some(steps)
}

/// Derive compact, deduplicated session inventory (touched files, genuinely asynchronous active
/// background tasks, subagents, and detected localhost preview URLs) from the active timeline &
/// host state.
pub fn derive_session_insights(
    items: &[TimelineItemView],
    cwd: Option<&str>,
    current_agent: Option<&AgentCardView>,
    host_agents: &[AgentCardView],
    provider_subagents: &[ProviderSubagentDescriptor],
) -> SessionInsightsView {
    derive_session_insights_borrowed(items, cwd, current_agent, host_agents, provider_subagents)
}

pub(crate) fn derive_session_insights_borrowed<T: std::borrow::Borrow<TimelineItemView>>(
    items: &[T],
    cwd: Option<&str>,
    current_agent: Option<&AgentCardView>,
    host_agents: &[AgentCardView],
    provider_subagents: &[ProviderSubagentDescriptor],
) -> SessionInsightsView {
    let mut plan = SessionPlan::default();
    let mut outline_prompts = Vec::new();
    let mut file_map: HashMap<String, SessionTouchedFileView> = HashMap::new();
    let mut bg_task_order: Vec<String> = Vec::new();
    let mut bg_task_map: HashMap<String, SessionBackgroundTaskView> = HashMap::new();
    let mut subagent_map: HashMap<String, SessionSubagentEntryView> = HashMap::new();
    let mut subagent_key_by_call_id: HashMap<String, String> = HashMap::new();
    let mut detected_local_urls: Vec<String> = Vec::new();
    let mut pr_map: HashMap<String, SessionPullRequestView> = HashMap::new();
    let mut link_map: HashMap<String, SessionLinkView> = HashMap::new();

    let agent_has_live_work =
        current_agent.is_some_and(|a| a.is_session_in_flight() || a.is_awaiting_permission);

    for (index, raw_item_entry) in items.iter().enumerate() {
        let item = raw_item_entry.borrow();
        plan.observe(item, index > 0);
        match item {
            TimelineItemView::UserPrompt {
                seq, text, badges, ..
            } => {
                collect_prose_urls(text, *seq, &mut pr_map, &mut link_map);
                if *seq > 0
                    && let Some(prompt) =
                        TimelineOutlinePrompt::from_user_prompt(*seq, text, badges)
                {
                    outline_prompts.push(SessionOutlinePromptView::from(prompt));
                }
            }
            TimelineItemView::AgentMessage {
                seq,
                kind,
                text,
                permission_context,
                visibility,
                ..
            } => {
                if *seq > 0
                    && *visibility == super::AgentMessageVisibility::DirectPromptBubble
                    && let Some(prompt) = TimelineOutlinePrompt::from_agent_message(
                        *seq,
                        *kind,
                        text,
                        permission_context.is_some(),
                    )
                {
                    outline_prompts.push(SessionOutlinePromptView::from(prompt));
                }
            }
            TimelineItemView::AssistantMessage { seq, text, .. } => {
                collect_local_urls(text, &mut detected_local_urls);
                collect_prose_urls(text, *seq, &mut pr_map, &mut link_map);
            }
            TimelineItemView::ToolCall {
                seq,
                call_id,
                status,
                summary_title,
                detail,
                background_task,
                diff_files,
                timestamp_ms,
                ..
            } => {
                match detail {
                    ToolCallDetail::FileRead { path, .. } => {
                        let raw_path = path.trim();
                        if !raw_path.is_empty() {
                            let display_path = strip_workspace_prefix(raw_path, cwd);
                            file_map
                                .entry(display_path.clone())
                                .and_modify(|prev| prev.last_seq = prev.last_seq.max(*seq))
                                .or_insert_with(|| SessionTouchedFileView {
                                    path: raw_path.to_string(),
                                    display_path,
                                    short_label: String::new(),
                                    action: SessionTouchedFileAction::Read,
                                    additions: 0,
                                    deletions: 0,
                                    last_seq: *seq,
                                });
                        }
                    }
                    ToolCallDetail::FileEdit { path, .. } => {
                        let raw_path = path.trim();
                        if !matches!(status, ToolCallStatus::Failed | ToolCallStatus::Denied)
                            && !raw_path.is_empty()
                            && !orbit_protocol::looks_like_plan_file_path(raw_path)
                        {
                            let display_path = strip_workspace_prefix(raw_path, cwd);
                            let is_create = is_file_create_detail(summary_title, detail);
                            let add: u32 = diff_files.iter().map(|f| f.additions).sum();
                            let del: u32 = diff_files.iter().map(|f| f.deletions).sum();
                            file_map
                                .entry(display_path.clone())
                                .and_modify(|prev| {
                                    prev.action = if prev.action
                                        == SessionTouchedFileAction::Created
                                        || is_create
                                    {
                                        SessionTouchedFileAction::Created
                                    } else {
                                        SessionTouchedFileAction::Edited
                                    };
                                    prev.additions += add;
                                    prev.deletions += del;
                                    prev.last_seq = prev.last_seq.max(*seq);
                                })
                                .or_insert_with(|| SessionTouchedFileView {
                                    path: raw_path.to_string(),
                                    display_path,
                                    short_label: String::new(),
                                    action: if is_create {
                                        SessionTouchedFileAction::Created
                                    } else {
                                        SessionTouchedFileAction::Edited
                                    },
                                    additions: add,
                                    deletions: del,
                                    last_seq: *seq,
                                });
                        }
                    }
                    ToolCallDetail::Shell { output_preview, .. } => {
                        if let Some(out) = output_preview {
                            collect_local_urls(out, &mut detected_local_urls);
                            // Extract PR URLs from shell output (e.g. `gh pr create`), without
                            // flooding `detected_links` with package-registry / git-remote logs.
                            collect_session_urls_from_text(out, *seq, &mut pr_map, None);
                        }
                    }
                    ToolCallDetail::Subagent {
                        child_agent_id,
                        role,
                        prompt_preview,
                        provider,
                        model,
                        error_preview,
                    } => {
                        // Filter legacy misclassified subagent management calls (e.g. `manage_subagents`)
                        // stored before strict subagent launch classification.
                        let is_legacy_non_launch_placeholder =
                            child_agent_id.as_deref().is_none_or(str::is_empty)
                                && prompt_preview.trim().is_empty()
                                && role.trim().eq_ignore_ascii_case("subagent");
                        if !is_legacy_non_launch_placeholder {
                            let has_child_id =
                                child_agent_id.as_deref().is_some_and(|s| !s.is_empty());
                            let key = child_agent_id
                                .as_deref()
                                .filter(|s| !s.is_empty())
                                .unwrap_or(call_id.as_str())
                                .to_string();
                            let mut skip_insert = false;
                            let mut prev_removed: Option<SessionSubagentEntryView> = None;
                            if !call_id.is_empty()
                                && let Some(prev_key) =
                                    subagent_key_by_call_id.get(call_id.as_str()).cloned()
                                && prev_key != key
                            {
                                if has_child_id {
                                    prev_removed = subagent_map.remove(&prev_key);
                                } else if subagent_map.get(&prev_key).is_some_and(|prev| {
                                    prev.child_agent_id
                                        .as_deref()
                                        .is_some_and(|s| !s.is_empty())
                                        || prev.status != ToolCallStatus::Running
                                }) {
                                    skip_insert = true;
                                }
                            }
                            if !skip_insert {
                                if !call_id.is_empty() {
                                    subagent_key_by_call_id.insert(call_id.clone(), key.clone());
                                }
                                let existing_same_key = subagent_map.get(&key);
                                let prev_entry = prev_removed.as_ref().or(existing_same_key);
                                let resolved_provider =
                                    (*provider).or_else(|| prev_entry.and_then(|p| p.provider));
                                let resolved_model = model
                                    .clone()
                                    .or_else(|| prev_entry.and_then(|p| p.model.clone()));
                                let effective_preview = if !prompt_preview.trim().is_empty() {
                                    prompt_preview.clone()
                                } else if let Some(err) =
                                    error_preview.as_deref().filter(|s| !s.trim().is_empty())
                                {
                                    err.to_string()
                                } else {
                                    prev_entry
                                        .map(|p| p.prompt_preview.clone())
                                        .unwrap_or_default()
                                };
                                let resolved_updated_at = timestamp_ms
                                    .filter(|&ms| ms > 0)
                                    .or_else(|| prev_entry.and_then(|p| p.updated_at_ms));
                                subagent_map.insert(
                                    key,
                                    SessionSubagentEntryView {
                                        id: call_id.clone(),
                                        role: resolve_subagent_display_role(
                                            role,
                                            Some(effective_preview.as_str()),
                                        ),
                                        prompt_preview: effective_preview,
                                        status: *status,
                                        child_agent_id: child_agent_id.clone(),
                                        provider_subagent_id: None,
                                        last_seq: *seq,
                                        host_id: None,
                                        host_name: None,
                                        parent_agent_id: current_agent.map(|a| a.agent_id.clone()),
                                        parent_host_id: None,
                                        depth: 1,
                                        lineage: Vec::new(),
                                        avatar_slug: None,
                                        provider: resolved_provider,
                                        model: resolved_model,
                                        updated_at_ms: resolved_updated_at,
                                    },
                                );
                            }
                        }
                    }
                    ToolCallDetail::Search { .. } | ToolCallDetail::Generic { .. } => {}
                }

                // Only include genuinely asynchronous background tasks (never foreground commands,
                // never subagents). Structured `background_task` metadata is authoritative; legacy
                // persisted timelines fall back to strict header-anchored parsing on Shell output.
                if agent_has_live_work
                    && *status == ToolCallStatus::Running
                    && !matches!(detail, ToolCallDetail::Subagent { .. })
                {
                    let resolved_bg = if let Some(bg) = background_task {
                        Some((bg.task_id.clone(), bg.label.clone(), bg.log_path.clone()))
                    } else if let ToolCallDetail::Shell {
                        output_preview: Some(out),
                        ..
                    } = detail
                    {
                        parse_legacy_bg_task_metadata(out)
                            .map(|(tid, lbl, lp)| (Some(tid), lbl, lp))
                    } else {
                        None
                    };

                    if let Some((bg_task_id, bg_label, bg_log_path)) = resolved_bg {
                        let dedup_key = bg_task_id
                            .as_deref()
                            .filter(|s| !s.is_empty())
                            .unwrap_or(call_id.as_str())
                            .to_string();
                        let clean_label =
                            bg_label.as_deref().map(str::trim).filter(|s| !s.is_empty());

                        let is_timer_bg = clean_label
                            .is_some_and(|lbl| format_timer_or_cron_label(lbl).is_some())
                            || matches!(
                                detail,
                                ToolCallDetail::Generic { tool_name, .. }
                                    if is_timer_tool_name(tool_name)
                            )
                            || is_timer_tool_name(summary_title);
                        let bg_kind = if is_timer_bg {
                            SessionBackgroundTaskKind::Timer
                        } else {
                            SessionBackgroundTaskKind::Shell
                        };

                        let (title, subtitle, command, output_preview) = match detail {
                            ToolCallDetail::Shell {
                                command,
                                cwd: shell_cwd,
                                output_preview,
                                ..
                            } => {
                                let first_line = command
                                    .lines()
                                    .map(str::trim)
                                    .find(|l| !l.is_empty())
                                    .unwrap_or("");
                                let title = summarize_background_task_title(
                                    clean_label,
                                    Some(command.as_str()),
                                    summary_title,
                                );
                                let subtitle = shell_cwd
                                    .as_deref()
                                    .map(|c| strip_workspace_prefix(c, cwd))
                                    .filter(|s| !s.is_empty() && !s.eq_ignore_ascii_case(&title))
                                    .or_else(|| {
                                        (!first_line.is_empty()
                                            && !first_line.eq_ignore_ascii_case(&title))
                                        .then(|| truncate_with_ellipsis(first_line, 56))
                                        .filter(|s| !s.eq_ignore_ascii_case(&title))
                                    })
                                    .unwrap_or_else(|| {
                                        if title.eq_ignore_ascii_case("Background task") {
                                            String::new()
                                        } else {
                                            "Background task".to_string()
                                        }
                                    });
                                let cmd_opt = (!command.trim().is_empty()).then(|| command.clone());
                                (title, subtitle, cmd_opt, output_preview.clone())
                            }
                            _ => {
                                if is_timer_bg {
                                    let (fallback_title, timer_subtitle, timer_prompt) =
                                        extract_timer_bg_details(detail, clean_label);
                                    let title = if clean_label.is_some() {
                                        summarize_background_task_title(
                                            clean_label,
                                            None,
                                            summary_title,
                                        )
                                    } else {
                                        fallback_title.unwrap_or_else(|| {
                                            summarize_background_task_title(
                                                clean_label,
                                                None,
                                                summary_title,
                                            )
                                        })
                                    };
                                    let subtitle = timer_subtitle
                                        .filter(|s| !s.eq_ignore_ascii_case(&title))
                                        .unwrap_or_else(|| "Timer".to_string());
                                    (title, subtitle, None, timer_prompt)
                                } else {
                                    let title = summarize_background_task_title(
                                        clean_label,
                                        None,
                                        summary_title,
                                    );
                                    let subtitle = if title.eq_ignore_ascii_case("Background task")
                                    {
                                        String::new()
                                    } else {
                                        "Background task".to_string()
                                    };
                                    (title, subtitle, None, None)
                                }
                            }
                        };

                        if let Some(existing) = bg_task_map.get_mut(&dedup_key) {
                            if bg_kind == SessionBackgroundTaskKind::Timer {
                                existing.kind = SessionBackgroundTaskKind::Timer;
                            }
                            if !title.is_empty() && title != "Background task" {
                                existing.title = title;
                            }
                            if !subtitle.is_empty() && subtitle != "Background task" {
                                existing.subtitle = subtitle;
                            }
                            if command.is_some() {
                                existing.command = command;
                            }
                            if output_preview.is_some() {
                                existing.output_preview = output_preview;
                            }
                            if bg_log_path.is_some() {
                                existing.log_path = bg_log_path;
                            }
                            if existing.started_at_ms.is_none() {
                                existing.started_at_ms = *timestamp_ms;
                            }
                        } else {
                            bg_task_order.push(dedup_key.clone());
                            bg_task_map.insert(
                                dedup_key.clone(),
                                SessionBackgroundTaskView {
                                    id: format!("bg:{dedup_key}"),
                                    kind: bg_kind,
                                    title,
                                    subtitle,
                                    status: SessionBackgroundTaskStatus::Running,
                                    started_at_ms: *timestamp_ms,
                                    command,
                                    output_preview,
                                    log_path: bg_log_path,
                                },
                            );
                        }
                    }
                } else if *status != ToolCallStatus::Running {
                    // Clear any previously queued running entry for the same background task ID
                    // or call ID once a terminal tool call update arrives.
                    if let Some(bg_tid) = background_task
                        .as_ref()
                        .and_then(|b| b.task_id.as_deref())
                        .filter(|s| !s.is_empty())
                    {
                        bg_task_map.remove(bg_tid);
                    }
                    bg_task_map.remove(call_id.as_str());
                }
            }
            _ => {}
        }
    }

    let host_agent_ids: HashSet<&str> = host_agents.iter().map(|a| a.agent_id.as_str()).collect();

    if let Some(cur) = current_agent {
        for ag in host_agents {
            if ag.archived_at_rfc3339.is_some() {
                if let Some(existing) = subagent_map.get_mut(&ag.agent_id)
                    && existing.status == ToolCallStatus::Running
                {
                    existing.status = if contains_ascii_case_insensitive(&ag.status_label, "error")
                    {
                        ToolCallStatus::Failed
                    } else {
                        ToolCallStatus::Completed
                    };
                }
                continue;
            }
            if ag.parent_agent_id.as_deref() == Some(cur.agent_id.as_str()) {
                let status = managed_subagent_tool_status(ag);
                if let Some(existing) = subagent_map.get_mut(&ag.agent_id) {
                    existing.status = status;
                    existing.child_agent_id = Some(ag.agent_id.clone());
                    existing.provider = Some(ag.provider);
                    if ag.model.is_some() {
                        existing.model = ag.model.clone();
                    }
                    if let Ok(dt) = chrono::DateTime::parse_from_rfc3339(&ag.updated_at_rfc3339) {
                        existing.updated_at_ms = Some(dt.timestamp_millis());
                    }
                    if is_generic_subagent_role(&existing.role) {
                        existing.role = resolve_subagent_display_role(
                            &ag.title,
                            ag.task_summary
                                .as_deref()
                                .or((!existing.prompt_preview.is_empty())
                                    .then_some(existing.prompt_preview.as_str())),
                        );
                    }
                } else {
                    subagent_map.insert(
                        ag.agent_id.clone(),
                        SessionSubagentEntryView {
                            id: ag.agent_id.clone(),
                            role: resolve_subagent_display_role(
                                &ag.title,
                                ag.task_summary.as_deref(),
                            ),
                            prompt_preview: ag.status_label.clone(),
                            status,
                            child_agent_id: Some(ag.agent_id.clone()),
                            provider_subagent_id: None,
                            last_seq: ag.latest_seq,
                            host_id: None,
                            host_name: None,
                            parent_agent_id: ag.parent_agent_id.clone(),
                            parent_host_id: ag.parent_host_id.clone(),
                            depth: 1,
                            lineage: Vec::new(),
                            avatar_slug: None,
                            provider: Some(ag.provider),
                            model: ag.model.clone(),
                            updated_at_ms: chrono::DateTime::parse_from_rfc3339(
                                &ag.updated_at_rfc3339,
                            )
                            .ok()
                            .map(|dt| dt.timestamp_millis()),
                        },
                    );
                }
            }
        }
    }

    let parent_inactive = current_agent.is_some_and(|ag| {
        ag.archived_at_rfc3339.is_some()
            || matches!(
                ag.status,
                orbit_protocol::AgentStatus::Closed | orbit_protocol::AgentStatus::Error { .. }
            )
    });

    for ps in provider_subagents {
        let stale_running_on_inactive_parent =
            ps.status == ProviderSubagentStatus::Running && parent_inactive;
        let status = match ps.status {
            ProviderSubagentStatus::Running if parent_inactive => ToolCallStatus::Completed,
            ProviderSubagentStatus::Running => ToolCallStatus::Running,
            ProviderSubagentStatus::Completed => ToolCallStatus::Completed,
            ProviderSubagentStatus::Failed | ProviderSubagentStatus::Canceled => {
                ToolCallStatus::Failed
            }
        };
        let matched_key = subagent_map
            .iter()
            .find(|(k, v)| {
                k.as_str() == ps.subagent_id
                    || v.id == ps.subagent_id
                    || v.child_agent_id.as_deref() == Some(ps.subagent_id.as_str())
                    || v.provider_subagent_id.as_deref() == Some(ps.subagent_id.as_str())
            })
            .map(|(k, _)| k.clone())
            .or_else(|| {
                // Fallback match for legacy timeline entries whose `child_agent_id` could not be
                // extracted when `invoke_subagent` returned plain text JSON: match an unclaimed
                // non-Orbit entry with the exact same role/title.
                let ps_title = ps.title.trim();
                if ps_title.is_empty() {
                    return None;
                }
                subagent_map
                    .iter()
                    .filter(|(_, v)| {
                        v.provider_subagent_id.is_none()
                            && v.child_agent_id.as_deref().is_none_or(|cid| {
                                !cid.starts_with("ag_") && !host_agent_ids.contains(cid)
                            })
                            && v.role.trim().eq_ignore_ascii_case(ps_title)
                    })
                    .min_by_key(|(_, v)| v.last_seq)
                    .map(|(k, _)| k.clone())
            });
        if let Some(key) = matched_key
            && let Some(existing) = subagent_map.get_mut(&key)
        {
            // A failed `invoke_subagent` tool call never spawned a live subagent; do not let
            // a stale persisted `Running` provider descriptor override the terminal failure.
            // Likewise, ignore `ProviderSubagentStatus::Running` when the owning parent session
            // is archived, Closed, or in Error.
            let preserve_failed_launch = existing.status == ToolCallStatus::Failed
                && ps.status == ProviderSubagentStatus::Running
                && existing.child_agent_id.as_deref() == Some(ps.subagent_id.as_str())
                && !host_agent_ids.contains(ps.subagent_id.as_str());
            if stale_running_on_inactive_parent {
                if existing.status == ToolCallStatus::Running {
                    existing.status = ToolCallStatus::Completed;
                }
            } else if !preserve_failed_launch {
                existing.status = status;
            }
            existing.provider_subagent_id = Some(ps.subagent_id.clone());
            // Native provider subagents carry a provider-side conversation UUID, NOT an Orbit
            // managed agent ID; clear non-host `child_agent_id` so the UI opens the provider
            // subagent timeline instead of looking up a non-existent Orbit agent.
            if existing
                .child_agent_id
                .as_deref()
                .is_some_and(|cid| !host_agent_ids.contains(cid))
            {
                existing.child_agent_id = None;
            }
            if is_generic_subagent_role(&existing.role) {
                let fallback_prompt = ps
                    .subtitle
                    .as_deref()
                    .filter(|s| !s.trim().is_empty())
                    .or((!existing.prompt_preview.trim().is_empty())
                        .then_some(existing.prompt_preview.as_str()));
                existing.role = resolve_subagent_display_role(&ps.title, fallback_prompt);
            }
            if existing.prompt_preview.is_empty()
                && let Some(sub) = ps.subtitle.as_deref().filter(|s| !s.trim().is_empty())
            {
                existing.prompt_preview = sub.to_string();
            }
            if existing.provider.is_none() {
                existing.provider = current_agent.map(|a| a.provider);
            }
            let ps_ms = ps.updated_at.timestamp_millis();
            if ps_ms > existing.updated_at_ms.unwrap_or(0) {
                existing.updated_at_ms = Some(ps_ms);
            }
        } else {
            let key = format!("provider:{}", ps.subagent_id);
            let ps_ms = ps.updated_at.timestamp_millis();
            subagent_map.insert(
                key.clone(),
                SessionSubagentEntryView {
                    id: key,
                    role: resolve_subagent_display_role(&ps.title, ps.subtitle.as_deref()),
                    prompt_preview: ps.subtitle.clone().unwrap_or_default(),
                    status,
                    child_agent_id: None,
                    provider_subagent_id: Some(ps.subagent_id.clone()),
                    last_seq: ps_ms.max(0) as u64,
                    host_id: None,
                    host_name: None,
                    parent_agent_id: current_agent.map(|a| a.agent_id.clone()),
                    parent_host_id: None,
                    depth: 1,
                    lineage: Vec::new(),
                    avatar_slug: None,
                    provider: current_agent.map(|a| a.provider),
                    model: None,
                    updated_at_ms: (ps_ms > 0).then_some(ps_ms),
                },
            );
        }
    }

    let mut background_tasks: Vec<SessionBackgroundTaskView> = bg_task_order
        .into_iter()
        .filter_map(|key| bg_task_map.remove(&key))
        .collect();

    // Only emit the synthetic wakeup/waiting fallback when no structured background task item
    // is already surfaced for the session. NEVER synthesize a fake background task card for
    // `WaitingForSubagent` or `WaitingForGoal` (subagents have their own dedicated section).
    if background_tasks.is_empty()
        && let Some(cur) = current_agent
    {
        let act = cur.effective_activity_state();
        let is_waiting_bg = cur.has_background_tasks
            || act == orbit_protocol::AgentActivityState::WaitingForBackgroundTask;
        let is_waiting_timer =
            !is_waiting_bg && act == orbit_protocol::AgentActivityState::WaitingForTimer;
        let is_waking = cur.status.active_wakeup_source().is_some();
        if is_waiting_bg || is_waiting_timer || is_waking {
            background_tasks.push(SessionBackgroundTaskView {
                id: format!("wakeup:{}", cur.agent_id),
                kind: SessionBackgroundTaskKind::Wakeup,
                title: cur.status_label.clone(),
                subtitle: if is_waiting_bg {
                    "Waiting for background task".to_string()
                } else if is_waiting_timer {
                    "Waiting for timer".to_string()
                } else {
                    "Autonomous background wakeup".to_string()
                },
                status: SessionBackgroundTaskStatus::Running,
                started_at_ms: None,
                command: None,
                output_preview: None,
                log_path: None,
            });
        }
    }

    let mut touched_files: Vec<SessionTouchedFileView> = file_map.into_values().collect();
    touched_files.sort_by(|a, b| {
        let a_edit = u8::from(a.action != SessionTouchedFileAction::Read);
        let b_edit = u8::from(b.action != SessionTouchedFileAction::Read);
        b_edit
            .cmp(&a_edit)
            .then_with(|| b.last_seq.cmp(&a.last_seq))
    });
    super::activity_wave::disambiguate_touched_file_labels(&mut touched_files);

    let parent_foreground_settled = current_agent.is_some_and(|a| {
        let act = a.effective_activity_state();
        !act.is_foreground_running()
            && act != orbit_protocol::AgentActivityState::AwaitingPermission
            && !a.is_awaiting_permission
    });
    if parent_foreground_settled {
        for entry in subagent_map.values_mut() {
            if entry.child_agent_id.is_none()
                && entry.provider_subagent_id.is_none()
                && entry.status == ToolCallStatus::Running
            {
                entry.status = ToolCallStatus::Completed;
            }
        }
    }

    let mut subagents: Vec<SessionSubagentEntryView> = subagent_map.into_values().collect();
    subagents.sort_by(|a, b| {
        let a_run = u8::from(a.status == ToolCallStatus::Running);
        let b_run = u8::from(b.status == ToolCallStatus::Running);
        let a_ts = a.updated_at_ms.unwrap_or(0);
        let b_ts = b.updated_at_ms.unwrap_or(0);
        b_run
            .cmp(&a_run)
            .then_with(|| b_ts.cmp(&a_ts))
            .then_with(|| b.last_seq.cmp(&a.last_seq))
    });
    assign_subagent_entry_avatars(&mut subagents);

    let mut pull_requests: Vec<SessionPullRequestView> = pr_map.into_values().collect();
    pull_requests.sort_by(|a, b| {
        b.last_seq
            .cmp(&a.last_seq)
            .then_with(|| b.number.cmp(&a.number))
    });
    pull_requests.truncate(12);

    let mut detected_links: Vec<SessionLinkView> = link_map.into_values().collect();
    detected_links.sort_by(|a, b| b.last_seq.cmp(&a.last_seq).then_with(|| a.url.cmp(&b.url)));
    detected_links.truncate(16);

    outline_prompts.sort_by_key(|prompt| prompt.seq);
    outline_prompts.dedup_by_key(|prompt| prompt.seq);
    SessionInsightsView {
        outline_prompts,
        plan_steps: plan.steps,
        touched_files,
        background_tasks,
        subagents,
        ancestor_lineage: Vec::new(),
        detected_local_urls,
        pull_requests,
        detected_links,
    }
}

/// Build a concise, bounded read-only context summary of the active session for `/btw` side questions.
pub fn build_side_question_context_summary(
    cwd: &str,
    branch_name: Option<&str>,
    items: &[TimelineItemView],
    git_status: Option<&GitStatusSnapshot>,
) -> String {
    let mut sections: Vec<String> = Vec::new();
    let display_cwd = if cwd.trim().is_empty() { "~" } else { cwd };
    let branch_suffix = branch_name
        .filter(|b| !b.trim().is_empty())
        .map(|b| format!(" (branch: {b})"))
        .unwrap_or_default();
    sections.push(format!("Workspace: {display_cwd}{branch_suffix}"));

    if let Some(status) = git_status
        && !status.files.is_empty()
    {
        let total = status.files.len();
        let list: String = status
            .files
            .iter()
            .take(20)
            .map(|f| format!("{} {}", f.status, f.path))
            .collect::<Vec<_>>()
            .join(", ");
        sections.push(format!("Modified files ({total}): {list}"));
    }

    let relevant: Vec<&TimelineItemView> = items
        .iter()
        .filter(|it| match it {
            TimelineItemView::UserPrompt { .. } | TimelineItemView::AssistantMessage { .. } => true,
            TimelineItemView::ToolCall { detail, .. } => matches!(
                detail,
                ToolCallDetail::FileEdit { .. } | ToolCallDetail::Shell { .. }
            ),
            _ => false,
        })
        .collect();

    let start_idx = relevant.len().saturating_sub(18);
    let mut recent_exchanges: Vec<String> = Vec::new();
    for it in &relevant[start_idx..] {
        match it {
            TimelineItemView::UserPrompt { text, .. } => {
                let snippet = truncate_chars_head(text.trim(), 700);
                recent_exchanges.push(format!("User: {snippet}"));
            }
            TimelineItemView::AssistantMessage { text, .. } => {
                let snippet = truncate_chars_head(text.trim(), 1200);
                recent_exchanges.push(format!("Assistant: {snippet}"));
            }
            TimelineItemView::ToolCall { status, detail, .. } => {
                let status_str = match status {
                    ToolCallStatus::Running => "running",
                    ToolCallStatus::Completed => "completed",
                    ToolCallStatus::Failed => "failed",
                    ToolCallStatus::Denied => "denied",
                };
                match detail {
                    ToolCallDetail::FileEdit { path, .. } => {
                        let rel = strip_workspace_prefix(path, Some(cwd));
                        recent_exchanges.push(format!("Tool [edit {rel}] ({status_str})"));
                    }
                    ToolCallDetail::Shell {
                        command, exit_code, ..
                    } => {
                        let cmd = truncate_chars_head(command, 140);
                        let exit_suffix =
                            exit_code.map(|c| format!(" exit={c}")).unwrap_or_default();
                        recent_exchanges
                            .push(format!("Tool [shell: {cmd}] ({status_str}{exit_suffix})"));
                    }
                    _ => {}
                }
            }
            _ => {}
        }
    }

    if !recent_exchanges.is_empty() {
        recent_exchanges.shrink_to_fit();
        sections.push(format!(
            "Recent conversation trace:\n{}",
            recent_exchanges.join("\n\n")
        ));
    }

    truncate_chars_tail(&sections.join("\n\n"), 10_500)
}

pub(super) fn lowercase_clause_lead(clause: &str) -> String {
    let mut chars = clause.chars();
    let Some(first) = chars.next() else {
        return String::new();
    };
    let mut out = first.to_lowercase().collect::<String>();
    out.push_str(chars.as_str());
    out
}

pub(super) fn push_unique(vec: &mut Vec<String>, val: &str) {
    if !vec.iter().any(|existing| existing == val) {
        vec.push(val.to_string());
    }
}

pub(super) fn humanize_identifier(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return raw.to_string();
    }
    let mut spaced = String::with_capacity(trimmed.len() + 4);
    let mut prev_lower_or_digit = false;
    for ch in trimmed.chars() {
        if matches!(ch, '.' | '_' | '-') {
            spaced.push(' ');
            prev_lower_or_digit = false;
            continue;
        }
        if prev_lower_or_digit && ch.is_ascii_uppercase() {
            spaced.push(' ');
        }
        prev_lower_or_digit = ch.is_ascii_lowercase() || ch.is_ascii_digit();
        spaced.push(ch);
    }
    let clean = spaced.split_whitespace().collect::<Vec<_>>().join(" ");
    if clean.is_empty() {
        return raw.to_string();
    }
    let mut chars = clean.chars();
    let Some(first) = chars.next() else {
        return raw.to_string();
    };
    let mut out = first.to_uppercase().collect::<String>();
    out.push_str(&chars.as_str().to_lowercase());
    out
}

pub(super) fn format_server_title(raw_server: &str) -> String {
    let mut base = raw_server;
    if starts_with_ignore_ascii_case(base, "plugin_") {
        let after_plugin = &base[7..];
        if let Some(underscore_idx) = after_plugin.find('_')
            && underscore_idx > 0
            && underscore_idx + 1 < after_plugin.len()
        {
            base = &after_plugin[underscore_idx + 1..];
        }
    }
    let replaced: String = base
        .chars()
        .map(|c| if matches!(c, '.' | '_' | '-') { ' ' } else { c })
        .collect();
    let parts: Vec<&str> = replaced.split_whitespace().collect();
    if parts.is_empty() {
        return raw_server.to_string();
    }
    parts
        .into_iter()
        .map(|part| {
            if part.len() <= 3
                && matches!(
                    part.to_ascii_lowercase().as_str(),
                    "gh" | "pr" | "ci" | "db" | "ui" | "ai" | "os" | "ip"
                )
            {
                part.to_ascii_uppercase()
            } else {
                let mut chars = part.chars();
                match chars.next() {
                    Some(f) => {
                        let mut s = f.to_uppercase().collect::<String>();
                        s.push_str(chars.as_str());
                        s
                    }
                    None => String::new(),
                }
            }
        })
        .collect::<Vec<_>>()
        .join(" ")
}

pub(super) fn strip_markdown_line_prefix(trimmed: &str) -> String {
    let mut s = trimmed;
    // Heading `^#{1,6}\s+`
    let hash_count = s.bytes().take_while(|b| *b == b'#').count();
    if (1..=6).contains(&hash_count) {
        let after = &s[hash_count..];
        if after.chars().next().is_some_and(char::is_whitespace) {
            s = after.trim_start();
        }
    }

    // Bullet `^[-*+]\s+` or numbered `^\d{1,3}\.\s+`
    if let Some(after_bullet) = s.strip_prefix(['-', '*', '+'])
        && after_bullet.chars().next().is_some_and(char::is_whitespace)
    {
        s = after_bullet.trim_start();
    } else {
        let digits = s.bytes().take_while(u8::is_ascii_digit).count();
        if (1..=3).contains(&digits)
            && let Some(after_dot) = s[digits..].strip_prefix('.')
            && after_dot.chars().next().is_some_and(char::is_whitespace)
        {
            s = after_dot.trim_start();
        }
    }

    // Blockquote `^>\s*`
    if let Some(after_quote) = s.strip_prefix('>') {
        s = after_quote.trim_start();
    }

    s.to_string()
}

pub(super) fn strip_markdown_links(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    let mut rest = input;
    while !rest.is_empty() {
        let link_prefix = if let Some(after_bang) = rest.strip_prefix("![") {
            Some(after_bang)
        } else {
            rest.strip_prefix('[')
        };

        if let Some(after_open) = link_prefix
            && let Some(close_bracket) = after_open.find(']')
        {
            let label = &after_open[..close_bracket];
            let after_close = &after_open[close_bracket + 1..];
            if let Some(after_paren) = after_close.strip_prefix('(')
                && let Some(close_paren) = after_paren.find(')')
            {
                out.push_str(label);
                rest = &after_paren[close_paren + 1..];
                continue;
            }
        }

        if let Some(ch) = rest.chars().next() {
            out.push(ch);
            rest = &rest[ch.len_utf8()..];
        } else {
            break;
        }
    }
    out
}

pub(super) fn starts_with_ignore_ascii_case(haystack: &str, prefix: &str) -> bool {
    haystack.len() >= prefix.len()
        && haystack.is_char_boundary(prefix.len())
        && haystack[..prefix.len()].eq_ignore_ascii_case(prefix)
}

pub(super) fn contains_ascii_case_insensitive(haystack: &str, needle_lower: &str) -> bool {
    haystack.to_ascii_lowercase().contains(needle_lower)
}

pub(super) fn contains_word(haystack: &str, phrase: &str) -> bool {
    let mut offset = 0;
    while let Some(pos) = haystack[offset..].find(phrase) {
        let abs = offset + pos;
        let end = abs + phrase.len();
        let before_ok = if abs == 0 {
            true
        } else {
            haystack[..abs]
                .chars()
                .next_back()
                .is_none_or(|c| !c.is_alphanumeric() && c != '_')
        };
        let after_ok = if end >= haystack.len() {
            true
        } else {
            haystack[end..]
                .chars()
                .next()
                .is_none_or(|c| !c.is_alphanumeric() && c != '_')
        };
        if before_ok && after_ok {
            return true;
        }
        offset = abs + 1;
        while offset < haystack.len() && !haystack.is_char_boundary(offset) {
            offset += 1;
        }
    }
    false
}
