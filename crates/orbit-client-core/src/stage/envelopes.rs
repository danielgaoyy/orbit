//! Protocol envelope stripping, inter-agent message classification, and user prompt cleaning.

use orbit_protocol::AgentMessageKind;

use super::AgentMessageVisibility;

fn unescape_basic_xml_entities(input: &str) -> String {
    if !input.contains('&') {
        return input.to_string();
    }
    input
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
        .replace("&apos;", "'")
        .replace("&amp;", "&")
}

pub(super) fn strip_leading_protocol_envelopes(raw: &str) -> (String, Option<String>, bool) {
    let normalized = raw.replace("\r\n", "\n").replace('\r', "\n");
    let mut rest = normalized.trim();
    let mut workflow_cmd: Option<String> = None;
    let mut stripped = false;
    const TAGS: &[(&str, &str)] = &[
        ("orbit-context", "</orbit-context>"),
        ("orbit-workspace", "</orbit-workspace>"),
        ("orbit-workspace-delta", "</orbit-workspace-delta>"),
        ("orbit-fleet-state", "</orbit-fleet-state>"),
        ("orbit-fleet-delta", "</orbit-fleet-delta>"),
        ("WORKSPACE_RULES", "</WORKSPACE_RULES>"),
        ("WORKFLOW_INSTRUCTION", "</WORKFLOW_INSTRUCTION>"),
        ("ATTACHED_CONTEXT", "</ATTACHED_CONTEXT>"),
    ];

    while rest.starts_with('<') {
        let mut matched = false;
        for &(tag_name, close_tag) in TAGS {
            let Some(after_lt) = rest.strip_prefix('<') else {
                break;
            };
            let Some(after_name) = after_lt.strip_prefix(tag_name) else {
                continue;
            };
            if !after_name.starts_with(['>', ' ', '\n', '\t']) {
                continue;
            }
            if let Some(close_idx) = rest.find(close_tag) {
                let block = &rest[..close_idx];
                if tag_name == "WORKFLOW_INSTRUCTION"
                    && let Some((opening, _)) = block.split_once('>')
                    && let Some((_, after_cmd)) = opening.split_once("command=\"")
                    && let Some((cmd_val, _)) = after_cmd.split_once('"')
                {
                    let trimmed_cmd = cmd_val.trim();
                    if !trimmed_cmd.is_empty() {
                        workflow_cmd = Some(trimmed_cmd.to_string());
                    }
                }
                rest = rest[close_idx + close_tag.len()..].trim_start();
            } else {
                // Unclosed trailing pure-protocol block
                rest = "";
            }
            stripped = true;
            matched = true;
            break;
        }
        if !matched {
            break;
        }
    }

    if let Some(after_open) = rest.strip_prefix("<USER_REQUEST>")
        && let Some(inner) = after_open.strip_suffix("</USER_REQUEST>")
    {
        rest = inner.trim();
        stripped = true;
    }

    (rest.trim().to_string(), workflow_cmd, stripped)
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct OrbitSystemEnvelopeMeta {
    pub kind: Option<String>,
    pub source_agent_id: Option<String>,
    pub source_host_id: Option<String>,
    pub source_title: Option<String>,
    pub event: Option<String>,
}

/// Extracts metadata attributes from a leading `<orbit-system ...>` envelope (matching Desktop
/// `parseOrbitSystemEnvelope` in `agent-message-clean.ts:220-257`, including spaces around `=`).
pub fn parse_orbit_system_envelope_meta(raw: &str) -> Option<OrbitSystemEnvelopeMeta> {
    let (after_leading, _, _) = strip_leading_protocol_envelopes(raw);
    if !after_leading
        .get(..13)
        .is_some_and(|p| p.eq_ignore_ascii_case("<orbit-system"))
    {
        return None;
    }
    if !after_leading
        .as_bytes()
        .get(13)
        .is_some_and(|b| matches!(b, b'>' | b' ' | b'\n' | b'\t' | b'\r'))
    {
        return None;
    }
    let gt = after_leading.find('>')?;
    let opening = &after_leading[13..gt];
    Some(OrbitSystemEnvelopeMeta {
        kind: parse_orbit_system_attr(opening, "kind"),
        source_agent_id: parse_orbit_system_attr(opening, "source-agent-id"),
        source_host_id: parse_orbit_system_attr(opening, "source-host-id"),
        source_title: parse_orbit_system_attr(opening, "source-agent-title"),
        event: parse_orbit_system_attr(opening, "event"),
    })
}

fn parse_orbit_system_attr(opening: &str, key: &str) -> Option<String> {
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
            return if trimmed.is_empty() {
                None
            } else {
                Some(trimmed.to_string())
            };
        }
    }
    None
}

fn strip_permission_request_xml(input: &str) -> (String, bool) {
    let mut current = input.to_string();
    let mut changed = false;
    loop {
        let lower = current.to_ascii_lowercase();
        let mut search_from = 0usize;
        let mut found_start: Option<usize> = None;
        while let Some(rel) = lower[search_from..].find("<permission-request") {
            let abs = search_from + rel;
            let after_idx = abs + "<permission-request".len();
            // Enforce `\b` word boundary so `<permission-requested>` is NEVER truncated.
            let is_word_boundary = lower
                .as_bytes()
                .get(after_idx)
                .is_none_or(|b| !(b.is_ascii_alphanumeric() || *b == b'-' || *b == b'_'));
            if is_word_boundary {
                found_start = Some(abs);
                break;
            }
            search_from = after_idx;
        }
        let Some(start) = found_start else {
            break;
        };
        changed = true;
        if let Some(rel_end) = lower[start..].find("</permission-request>") {
            let end = start + rel_end + "</permission-request>".len();
            let mut next = String::with_capacity(current.len());
            next.push_str(&current[..start]);
            next.push_str(&current[end..]);
            current = next;
        } else {
            current.truncate(start);
            break;
        }
    }
    (current.trim().to_string(), changed)
}

fn strip_agent_header_prefix_line(line: &str) -> Option<&str> {
    let trimmed = line.trim();
    let rest = trimmed
        .strip_prefix("Agent ")
        .or_else(|| trimmed.strip_prefix("agent "))?;
    let mut idx = 0usize;
    let bytes = rest.as_bytes();
    while idx < bytes.len() && !bytes[idx].is_ascii_whitespace() {
        idx += 1;
    }
    if idx == 0 {
        return None;
    }
    let mut tail = rest[idx..].trim_start();
    if tail.starts_with('(') {
        let close_paren = tail.find(')')?;
        tail = tail[close_paren + 1..].trim_start();
    }
    let lower = tail.to_ascii_lowercase();
    for verb in [
        "finished",
        "completed",
        "failed",
        "canceled",
        "cancelled",
        "stopped",
        "errored",
        "exited",
        "needs permission",
    ] {
        if let Some(after_verb) = lower.strip_prefix(verb) {
            let after_orig = &tail[verb.len()..];
            if after_verb.is_empty() || after_verb == "." {
                return Some("");
            }
            if let Some(after_dot) = after_orig.strip_prefix('.') {
                return Some(after_dot.trim_start());
            }
        }
    }
    None
}

fn is_agent_failed_header_line(line: &str) -> bool {
    let trimmed = line.trim();
    let lower = trimmed.to_ascii_lowercase();
    let Some(rest) = lower.strip_prefix("agent ") else {
        return false;
    };
    let mut idx = 0usize;
    let bytes = rest.as_bytes();
    while idx < bytes.len() && !bytes[idx].is_ascii_whitespace() {
        idx += 1;
    }
    if idx == 0 {
        return false;
    }
    let mut tail = rest[idx..].trim_start();
    if tail.starts_with('(') {
        let Some(close_paren) = tail.rfind(')') else {
            return false;
        };
        tail = tail[close_paren + 1..].trim_start();
    }
    tail.starts_with("failed.") || tail.starts_with("errored.")
}

/// Strips Orbit internal envelope / notification boilerplate (`<orbit-system>`,
/// `Agent ... finished.`, `Host: ...`, `<agent-response>`, `<permission-request>`,
/// and internal truncation footers), matching `extractCleanAgentMessageBody` in
/// `apps/desktop/src/lib/agent-message-clean.ts`.
pub fn extract_clean_agent_message_body(raw: &str) -> String {
    if raw.trim().is_empty() {
        return String::new();
    }
    let mut text = raw.replace("\r\n", "\n").replace('\r', "\n");
    text = text.trim().to_string();

    // 1. Unwrap `<orbit-system ...>...</orbit-system>` envelope if present.
    let lower = text.to_ascii_lowercase();
    if lower.starts_with("<orbit-system")
        && let Some(open_end) = text.find('>')
    {
        let inner = &text[open_end + 1..];
        let inner_trimmed = inner.trim_end();
        let inner_lower = inner_trimmed.to_ascii_lowercase();
        let stripped = if inner_lower.ends_with("</orbit-system>") {
            &inner_trimmed[..inner_trimmed.len() - "</orbit-system>".len()]
        } else {
            inner_trimmed
        };
        text = unescape_basic_xml_entities(stripped).trim().to_string();
    } else if lower.contains("<orbit-system") || lower.contains("</orbit-system>") {
        let mut cleaned = String::with_capacity(text.len());
        let mut cur = text.as_str();
        while let Some(pos) = cur.to_ascii_lowercase().find("<orbit-system") {
            cleaned.push_str(&cur[..pos]);
            if let Some(gt) = cur[pos..].find('>') {
                cur = &cur[pos + gt + 1..];
            } else {
                cur = "";
                break;
            }
        }
        cleaned.push_str(cur);
        text = cleaned
            .replace("</orbit-system>", "")
            .replace("</ORBIT-SYSTEM>", "")
            .trim()
            .to_string();
    }

    // 2. Remove `<permission-request>...</permission-request>` blocks.
    let (without_perm, _) = strip_permission_request_xml(&text);
    text = without_perm;

    // 3. Extract `<agent-response>` payload while keeping preceding `Error: ...` lines.
    let lower_after_perm = text.to_ascii_lowercase();
    if let Some(open_pos) = lower_after_perm.find("<agent-response")
        && let Some(rel_gt) = text[open_pos..].find('>')
    {
        let before = &text[..open_pos];
        let after_open = &text[open_pos + rel_gt + 1..];
        let close_pos = after_open.to_ascii_lowercase().find("</agent-response>");
        let response_inner = match close_pos {
            Some(idx) => after_open[..idx].trim(),
            None => after_open.trim(),
        };
        let error_lines: Vec<&str> = before
            .lines()
            .map(str::trim)
            .filter(|line| {
                line.len() > 6
                    && line
                        .get(..6)
                        .is_some_and(|p| p.eq_ignore_ascii_case("error:"))
                    && !line[6..].trim().is_empty()
            })
            .collect();
        let mut parts: Vec<String> = Vec::new();
        if !error_lines.is_empty() {
            parts.push(error_lines.join("\n"));
        }
        if !response_inner.is_empty() {
            parts.push(response_inner.to_string());
        }
        text = parts.join("\n\n").trim().to_string();
    } else {
        // Strip orphaned `</agent-response>` tags and leading boilerplate headers.
        text = text
            .replace("</agent-response>", "")
            .replace("</AGENT-RESPONSE>", "")
            .trim()
            .to_string();
        let lines: Vec<&str> = text.lines().collect();
        let mut cursor = 0usize;
        let mut stripped_header = false;
        while cursor < lines.len() {
            let trimmed = lines[cursor].trim();
            if trimmed.is_empty() {
                cursor += 1;
                continue;
            }
            if !stripped_header
                && strip_agent_header_prefix_line(trimmed).is_some_and(|rest| rest.is_empty())
            {
                stripped_header = true;
                cursor += 1;
                continue;
            }
            if stripped_header
                && trimmed
                    .get(..5)
                    .is_some_and(|p| p.eq_ignore_ascii_case("host:"))
                && !trimmed[5..].trim().is_empty()
                && !trimmed[5..].trim().contains(char::is_whitespace)
            {
                cursor += 1;
                continue;
            }
            if stripped_header {
                let low = trimmed.to_ascii_lowercase();
                if low.starts_with("respond with `respond_to_permission`")
                    || low.starts_with("respond with respond_to_permission")
                {
                    cursor += 1;
                    continue;
                }
            }
            break;
        }
        text = lines[cursor..].join("\n").trim().to_string();
        if !stripped_header
            && let Some(inline_rest) = strip_agent_header_prefix_line(&text)
            && !inline_rest.is_empty()
        {
            text = inline_rest.trim().to_string();
        }
    }

    // 4. Strip trailing `[truncated N chars; use get_agent_activity ...]` hint.
    let lower_trunc = text.to_ascii_lowercase();
    if let Some(bracket_pos) = lower_trunc.rfind("[truncated ")
        && lower_trunc[bracket_pos..].contains("use get_agent_activity")
        && lower_trunc[bracket_pos..].trim_end().ends_with(']')
    {
        let without = text[..bracket_pos].trim_end();
        text = if !without.is_empty() && !without.ends_with("...") && !without.ends_with('…') {
            format!("{without}…")
        } else {
            without.to_string()
        };
    }

    while text.contains("\n\n\n") {
        text = text.replace("\n\n\n", "\n\n");
    }
    text.trim().to_string()
}

/// Recipient session context controlling whether incoming non-permission
/// `AgentMessageKind::DirectMessage` events surface as delegated prompt bubbles or stay hidden.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AgentMessageRenderContext {
    pub session_kind: orbit_protocol::AgentMessageSessionKind,
    pub routed_by_agent_id: Option<String>,
    pub personal_router_ids: Vec<String>,
}

impl Default for AgentMessageRenderContext {
    fn default() -> Self {
        Self::primary_conversation()
    }
}

impl AgentMessageRenderContext {
    pub fn primary_conversation() -> Self {
        Self {
            session_kind: orbit_protocol::AgentMessageSessionKind::PrimaryConversation,
            routed_by_agent_id: None,
            personal_router_ids: Vec::new(),
        }
    }

    pub fn delegated() -> Self {
        Self {
            session_kind: orbit_protocol::AgentMessageSessionKind::DelegatedSession,
            routed_by_agent_id: None,
            personal_router_ids: Vec::new(),
        }
    }

    pub fn from_summary_iter<'a>(
        agent: Option<&orbit_protocol::AgentSummary>,
        host_agents: impl IntoIterator<Item = &'a orbit_protocol::AgentSummary>,
    ) -> Self {
        let session_kind = agent.map_or(
            orbit_protocol::AgentMessageSessionKind::PrimaryConversation,
            |ag| orbit_protocol::AgentMessageSessionKind::from_session_tier(ag.session_tier()),
        );
        let routed_by_agent_id = agent
            .and_then(|ag| ag.routed_by_agent_id())
            .map(ToOwned::to_owned);
        let mut personal_router_ids: Vec<String> = host_agents
            .into_iter()
            .filter(|a| a.is_personal_router())
            .map(|a| a.agent_id.clone())
            .collect();
        personal_router_ids.sort();
        personal_router_ids.dedup();
        Self {
            session_kind,
            routed_by_agent_id,
            personal_router_ids,
        }
    }

    pub fn from_agent_card(
        agent: Option<&crate::viewmodel::AgentCardView>,
        host_agents: &[crate::viewmodel::AgentCardView],
    ) -> Self {
        let session_kind = agent.map_or(
            orbit_protocol::AgentMessageSessionKind::PrimaryConversation,
            |ag| orbit_protocol::AgentMessageSessionKind::from_session_tier(ag.session_tier()),
        );
        let routed_by_agent_id = agent
            .and_then(|ag| ag.routed_by_agent_id())
            .map(ToOwned::to_owned);
        let mut personal_router_ids: Vec<String> = host_agents
            .iter()
            .filter(|a| {
                a.session_tier() == orbit_protocol::SessionTier::PersonalRouter
                    || a.handle
                        .as_deref()
                        .is_some_and(|h| h.trim().eq_ignore_ascii_case("router"))
            })
            .map(|a| a.agent_id.clone())
            .collect();
        personal_router_ids.sort();
        personal_router_ids.dedup();
        Self {
            session_kind,
            routed_by_agent_id,
            personal_router_ids,
        }
    }

    pub fn is_source_personal_router(&self, source_agent_id: Option<&str>) -> bool {
        let Some(src) = source_agent_id.map(str::trim).filter(|s| !s.is_empty()) else {
            return false;
        };
        self.routed_by_agent_id.as_deref() == Some(src)
            || self.personal_router_ids.iter().any(|id| id == src)
    }
}

/// Classifies an incoming `AgentMessage` into its 3 visibility states and cleaned display text
/// in a delegated/stateless context. Prefer [`classify_agent_message_in_session`] whenever the
/// recipient agent session metadata is available.
pub fn classify_agent_message(
    kind: AgentMessageKind,
    raw_text: &str,
    event: Option<&str>,
    has_permission_context: bool,
) -> (AgentMessageVisibility, Option<String>) {
    classify_agent_message_in_session(
        kind,
        raw_text,
        event,
        None,
        None,
        has_permission_context,
        &AgentMessageRenderContext::delegated(),
    )
}

/// Session-aware classification of an incoming `AgentMessage` into its 3 visibility states and
/// cleaned display text, shared across Desktop, Web WASM, iOS, Android, and HarmonyOS.
///
/// On a primary conversation (`SessionTier::Conversation`), inter-agent `peer_message` chatter
/// and follow-up direct messages from non-router agents classify as `Hidden` so subagent/peer
/// replies never clutter the human chat with right-aligned user-style bubbles, while top-down
/// dispatches (`initial_prompt`, `workspace_broadcast`, external triggers, Personal Router
/// directives) and delegated subagent timelines keep their `DirectPromptBubble` attribution.
pub fn classify_agent_message_in_session(
    kind: AgentMessageKind,
    raw_text: &str,
    event: Option<&str>,
    source_agent_id: Option<&str>,
    source_title: Option<&str>,
    has_permission_context: bool,
    ctx: &AgentMessageRenderContext,
) -> (AgentMessageVisibility, Option<String>) {
    let clean_body = extract_clean_agent_message_body(raw_text);
    let clean_body_opt = (!clean_body.is_empty()).then_some(clean_body.clone());

    if kind == AgentMessageKind::Heartbeat && !has_permission_context {
        let is_conditional_timer = event
            .is_some_and(|e| e.trim().eq_ignore_ascii_case("conditional_timer"))
            || raw_text.trim_start().starts_with("[Conditional Timer ");
        if is_conditional_timer {
            return (AgentMessageVisibility::Hidden, clean_body_opt);
        }
        return (AgentMessageVisibility::InlineCard, clean_body_opt);
    }

    if kind == AgentMessageKind::Heartbeat || has_permission_context {
        return (AgentMessageVisibility::InlineCard, clean_body_opt);
    }

    if kind == AgentMessageKind::FinishNotification {
        let norm_event = event.unwrap_or("").trim().to_ascii_lowercase();
        let failed = matches!(norm_event.as_str(), "failed" | "error" | "errored")
            || raw_text.lines().any(is_agent_failed_header_line)
            || clean_body.lines().any(|line| {
                let t = line.trim_start();
                t.get(..6).is_some_and(|p| p.eq_ignore_ascii_case("error:"))
                    || t.get(..7)
                        .is_some_and(|p| p.eq_ignore_ascii_case("failed:"))
            });
        let vis = if failed {
            AgentMessageVisibility::InlineCard
        } else {
            AgentMessageVisibility::Hidden
        };
        return (vis, clean_body_opt);
    }

    if kind == AgentMessageKind::DirectMessage {
        let (clean_direct, is_noise) = extract_direct_agent_message_clean_text(raw_text, event);
        if !is_noise && !clean_direct.is_empty() {
            let env_meta = parse_orbit_system_envelope_meta(raw_text);
            let eff_event = event
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .or_else(|| env_meta.as_ref().and_then(|m| m.event.as_deref()));
            let eff_source_agent_id = source_agent_id
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .or_else(|| env_meta.as_ref().and_then(|m| m.source_agent_id.as_deref()));
            let eff_source_title = source_title
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .or_else(|| env_meta.as_ref().and_then(|m| m.source_title.as_deref()));
            if orbit_protocol::should_show_direct_agent_message_in_session(
                ctx.session_kind,
                eff_event,
                eff_source_agent_id,
                eff_source_title,
                ctx.is_source_personal_router(eff_source_agent_id),
            ) {
                return (
                    AgentMessageVisibility::DirectPromptBubble,
                    Some(clean_direct),
                );
            }
            return (AgentMessageVisibility::Hidden, Some(clean_direct));
        }
        return (AgentMessageVisibility::Hidden, None);
    }

    (AgentMessageVisibility::Hidden, None)
}

fn extract_direct_agent_message_clean_text(raw: &str, meta_event: Option<&str>) -> (String, bool) {
    if raw.trim().is_empty() {
        return (String::new(), true);
    }
    let (after_leading, _, _) = strip_leading_protocol_envelopes(raw);
    let mut env_kind: Option<String> = None;
    let mut env_event: Option<String> = None;
    let mut clean_text = if after_leading
        .get(..13)
        .is_some_and(|p| p.eq_ignore_ascii_case("<orbit-system"))
        && after_leading
            .as_bytes()
            .get(13)
            .is_some_and(|b| matches!(b, b'>' | b' ' | b'\n' | b'\t' | b'\r'))
        && let Some(gt) = after_leading.find('>')
    {
        let opening = &after_leading[13..gt];
        env_kind = parse_orbit_system_attr(opening, "kind");
        env_event = parse_orbit_system_attr(opening, "event");
        let inner = after_leading[gt + 1..].trim_end();
        let inner_stripped = if inner.to_ascii_lowercase().ends_with("</orbit-system>") {
            &inner[..inner.len() - "</orbit-system>".len()]
        } else {
            inner
        };
        let unescaped = unescape_basic_xml_entities(inner_stripped);
        let (body, _, _) = strip_leading_protocol_envelopes(&unescaped);
        body
    } else {
        after_leading
    };

    let effective_event = meta_event
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_ascii_lowercase)
        .or_else(|| env_event.map(|e| e.to_ascii_lowercase()))
        .unwrap_or_default();

    if matches!(
        env_kind.as_deref(),
        Some("agent-notification" | "heartbeat")
    ) || matches!(
        effective_event.as_str(),
        "finished"
            | "completed"
            | "canceled"
            | "cancelled"
            | "stopped"
            | "heartbeat"
            | "finish_notification"
    ) {
        return (String::new(), true);
    }

    if clean_text
        .to_ascii_lowercase()
        .contains("<permission-request")
    {
        let (stripped, _) = strip_permission_request_xml(&clean_text);
        clean_text = stripped;
    }

    let trimmed = clean_text.trim();
    if trimmed.is_empty() {
        (String::new(), true)
    } else {
        (trimmed.to_string(), false)
    }
}

/// Cleans a `UserPrompt` into `(display_text, slash_directive)`, stripping Orbit protocol
/// envelopes and legacy attachment/diff wrappers while extracting leading slash directives.
pub fn clean_user_prompt_presentation(
    raw: &str,
    badges: &[orbit_protocol::PromptBadge],
) -> (String, Option<String>) {
    let (display_text, directive, _) = clean_user_prompt_presentation_with_badges(raw, badges);
    (display_text, directive)
}

/// Cleans a `UserPrompt` into `(display_text, slash_directive, inferred_badges)`.
/// Existing `badges` are never mutated; when `badges` is empty and exact legacy attachment/diff
/// wrapper lines are stripped, `inferred_badges` preserves their visible metadata.
pub fn clean_user_prompt_presentation_with_badges(
    raw: &str,
    badges: &[orbit_protocol::PromptBadge],
) -> (String, Option<String>, Vec<orbit_protocol::PromptBadge>) {
    const LEGACY_PLAN_PREFIX: &str = "Analyze the relevant codebase and propose a concise step-by-step plan before making edits:";
    const LEGACY_REVIEW_PROMPT: &str = "Review the uncommitted working tree changes for bugs, edge cases, and architectural consistency.";

    let badge_slash = badges
        .iter()
        .find(|b| b.kind == "slash" && !b.label.trim().is_empty())
        .map(|b| normalize_slash_directive(&b.label));

    let (mut working, mut directive, _) = strip_leading_protocol_envelopes(raw);
    if working
        .get(..13)
        .is_some_and(|p| p.eq_ignore_ascii_case("<orbit-system"))
    {
        let (direct_text, is_noise) = extract_direct_agent_message_clean_text(&working, None);
        if is_noise {
            return (String::new(), badge_slash.or(directive), Vec::new());
        }
        working = direct_text;
    }

    let mut inferred_badges: Vec<orbit_protocol::PromptBadge> = Vec::new();
    if badges.is_empty() {
        let (stripped, legacy_badges) = strip_legacy_user_prompt_wrappers_with_badges(&working);
        working = stripped;
        inferred_badges = legacy_badges;
        if let Some(after) = working.strip_prefix(LEGACY_PLAN_PREFIX) {
            working = after.trim().to_string();
            if directive.is_none() {
                directive = Some("/plan".to_string());
            }
        } else if working == LEGACY_REVIEW_PROMPT {
            working.clear();
            if directive.is_none() {
                directive = Some("/review".to_string());
            }
        }
    }

    let mut final_directive =
        badge_slash.or_else(|| directive.map(|d| normalize_slash_directive(&d)));

    // Escaped leading slash (`\/goal ...`) stays verbatim as plain text (not a directive).
    if let Some(after_escape) = working.strip_prefix("\\/") {
        return (format!("/{after_escape}"), final_directive, inferred_badges);
    }

    if let Some((cmd, rest)) = extract_leading_slash_command(&working) {
        match final_directive.as_deref() {
            None => {
                final_directive = Some(cmd);
                working = rest;
            }
            Some(existing) if existing.eq_ignore_ascii_case(&cmd) => {
                working = rest;
            }
            Some(_) => {}
        }
    }

    (working.trim().to_string(), final_directive, inferred_badges)
}

pub(super) fn normalize_slash_directive(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.starts_with('/') {
        trimmed.to_string()
    } else {
        format!("/{trimmed}")
    }
}

pub(super) fn extract_leading_slash_command(text: &str) -> Option<(String, String)> {
    let trimmed = text.trim_start();
    let after_slash = trimmed.strip_prefix('/')?;
    let mut end = 0usize;
    for (idx, ch) in after_slash.char_indices() {
        if ch.is_whitespace() {
            break;
        }
        if idx == 0 && !ch.is_ascii_alphabetic() {
            return None;
        }
        if !(ch.is_ascii_alphanumeric() || ch == '-' || ch == '_') {
            return None;
        }
        end = idx + ch.len_utf8();
    }
    if end == 0 {
        return None;
    }
    let cmd = format!("/{}", &after_slash[..end]);
    let rest = after_slash[end..].trim().to_string();
    Some((cmd, rest))
}

fn parse_single_backtick_path(after_colon: &str) -> Option<&str> {
    let trimmed = after_colon.trim();
    let inner = trimmed.strip_prefix('`')?.strip_suffix('`')?;
    if inner.is_empty() || inner.contains('`') {
        return None;
    }
    Some(inner)
}

fn parse_referenced_workspace_files_list(after_colon: &str) -> Option<Vec<&str>> {
    let trimmed = after_colon.trim();
    if trimmed.is_empty() {
        return None;
    }
    let mut paths: Vec<&str> = Vec::new();
    for segment in trimmed.split(',') {
        let token = segment.trim();
        let inner = token.strip_prefix('`')?.strip_suffix('`')?;
        if inner.is_empty() || inner.contains('`') {
            return None;
        }
        let cleaned = inner.strip_prefix('@').unwrap_or(inner);
        if cleaned.is_empty() {
            return None;
        }
        paths.push(cleaned);
    }
    if paths.is_empty() { None } else { Some(paths) }
}

fn path_basename(raw_path: &str) -> String {
    raw_path
        .rsplit(['/', '\\'])
        .find(|seg| !seg.is_empty())
        .unwrap_or(raw_path)
        .to_string()
}

fn strip_legacy_user_prompt_wrappers_with_badges(
    input: &str,
) -> (String, Vec<orbit_protocol::PromptBadge>) {
    let lines: Vec<&str> = input.lines().collect();
    let mut kept: Vec<&str> = Vec::with_capacity(lines.len());
    let mut inferred_badges: Vec<orbit_protocol::PromptBadge> = Vec::new();
    let mut i = 0usize;
    while i < lines.len() {
        let line = lines[i];
        let trimmed = line.trim();
        let single_attach: Option<(&str, &str)> = trimmed
            .strip_prefix("Attached image file:")
            .map(|r| ("image", r))
            .or_else(|| {
                trimmed
                    .strip_prefix("Attached PDF file:")
                    .map(|r| ("pdf", r))
            })
            .or_else(|| {
                trimmed
                    .strip_prefix("Attached audio file:")
                    .map(|r| ("audio", r))
            })
            .or_else(|| {
                trimmed
                    .strip_prefix("Attached video file:")
                    .map(|r| ("video", r))
            })
            .or_else(|| trimmed.strip_prefix("Attached file:").map(|r| ("file", r)));
        if let Some((kind, after_colon)) = single_attach
            && let Some(raw_path) = parse_single_backtick_path(after_colon)
        {
            inferred_badges.push(orbit_protocol::PromptBadge {
                kind: kind.to_string(),
                label: path_basename(raw_path),
                path: Some(raw_path.to_string()),
            });
            i += 1;
            continue;
        }
        if let Some(after_colon) = trimmed.strip_prefix("Referenced workspace files:")
            && let Some(paths) = parse_referenced_workspace_files_list(after_colon)
        {
            for raw_path in paths {
                inferred_badges.push(orbit_protocol::PromptBadge {
                    kind: "file".to_string(),
                    label: path_basename(raw_path),
                    path: Some(raw_path.to_string()),
                });
            }
            i += 1;
            continue;
        }
        if trimmed.starts_with('>') {
            let after_gt = trimmed.trim_start_matches('>').trim_start();
            let lower_after = after_gt.to_ascii_lowercase();
            if lower_after == "context: inspect staged git changes."
                || lower_after == "context: inspect working tree git changes."
            {
                inferred_badges.push(orbit_protocol::PromptBadge {
                    kind: "git_diff".to_string(),
                    label: if lower_after.contains("staged") {
                        "Staged Diff".to_string()
                    } else {
                        "Working Tree Diff".to_string()
                    },
                    path: None,
                });
                i += 1;
                continue;
            }
            let fence_line = lines.get(i + 1).map(|l| l.trim()).unwrap_or("");
            let matches_diff_fence = (after_gt == "Working Tree Diff:"
                || after_gt == "Staged Diff:")
                && fence_line == "```diff";
            let matches_terminal_fence = after_gt.ends_with("lines:")
                && !after_gt[..after_gt.len() - 1].contains(':')
                && fence_line == "```text";
            let matches_ref_fence = after_gt.starts_with("Reference `")
                && after_gt.ends_with("`:")
                && fence_line.starts_with("```");
            if matches_diff_fence || matches_terminal_fence || matches_ref_fence {
                if matches_diff_fence {
                    inferred_badges.push(orbit_protocol::PromptBadge {
                        kind: "git_diff".to_string(),
                        label: after_gt.trim_end_matches(':').to_string(),
                        path: None,
                    });
                } else if matches_terminal_fence {
                    inferred_badges.push(orbit_protocol::PromptBadge {
                        kind: "terminal".to_string(),
                        label: after_gt.trim_end_matches(':').trim().to_string(),
                        path: None,
                    });
                } else if matches_ref_fence
                    && let Some(loc) = after_gt
                        .strip_prefix("Reference `")
                        .and_then(|s| s.strip_suffix("`:"))
                {
                    inferred_badges.push(orbit_protocol::PromptBadge {
                        kind: "quote".to_string(),
                        label: path_basename(loc),
                        path: Some(loc.to_string()),
                    });
                }
                i += 2;
                while i < lines.len() && !lines[i].trim().starts_with("```") {
                    i += 1;
                }
                if i < lines.len() {
                    i += 1;
                }
                continue;
            }
        }
        kept.push(line);
        i += 1;
    }
    (kept.join("\n").trim().to_string(), inferred_badges)
}
