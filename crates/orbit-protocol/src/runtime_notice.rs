//! Shared classification, normalization, and coalescing primitives for provider-injected
//! transient runtime warnings and API retry notices (e.g. HTTP 503 capacity / rate-limit /
//! transport backoff loops).

use serde::{Deserialize, Serialize};

/// Structured metadata for a single or coalesced burst of transient API retry notices.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RetryNoticeView {
    /// Highest 1-based attempt number observed in this contiguous retry burst.
    pub attempt: u32,
    /// Optional attempt cap when formatted as `(attempt N/M)` or `(attempt N of M)`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_attempts: Option<u32>,
    /// Number of consecutive retry notices folded into this single entry (`>= 1`).
    pub merged_count: u32,
    /// Whether forward progress occurred after this retry burst in the same turn/timeline.
    pub recovered: bool,
    /// Concise single-line reason summary for compact / collapsed display.
    pub summary: String,
    /// Deduplicated human-readable error detail.
    pub detail: String,
}

/// Parsed representation of a single `API error (attempt N): ...` or `Retrying (attempt N): ...` notice.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedApiRetryNotice {
    pub attempt: u32,
    pub max_attempts: Option<u32>,
    pub detail: String,
    pub raw_detail: String,
    pub summary: String,
    pub already_recovered: bool,
}

/// Returns `true` when `body` (already stripped of any leading `⚠` marker and trimmed)
/// is a provider-injected runtime transport/capacity/rate-limit warning rather than model prose.
pub fn is_provider_runtime_warning_body(body: &str) -> bool {
    let lower = body.trim().to_ascii_lowercase();
    lower.starts_with("api error")
        || lower.starts_with("the stream was interrupted")
        || lower.starts_with("rate limit")
        || lower.starts_with("request failed")
        || lower.starts_with("connection ")
        || lower.starts_with("network ")
        || lower.starts_with("retrying")
        || lower.starts_with("error:")
        || lower.starts_with("our servers are experiencing")
        || lower.starts_with("servers are experiencing")
        || lower.starts_with("service unavailable")
        || lower.starts_with("server overloaded")
        || lower.starts_with("overloaded")
        || lower.starts_with("temporarily unavailable")
        || lower.starts_with("no capacity available")
        || lower.starts_with("too many requests")
        || lower.starts_with("quota exceeded")
        || lower.starts_with("model capacity")
}

/// Parses a transient API retry notice such as:
/// - `API error (attempt 4): transport error (Unavailable, HTTP 503): No capacity available...`
/// - `API error (attempt 2/5): dial tcp 1.2.3.4:443: i/o timeout`
/// - `Retrying (attempt 3): connection reset by peer`
/// - `API error (recovered after 8 retries): ...`
pub fn parse_api_retry_notice(message: &str) -> Option<ParsedApiRetryNotice> {
    let trimmed = message.trim().trim_start_matches('⚠').trim();
    if trimmed.is_empty() {
        return None;
    }
    let lower = trimmed.to_ascii_lowercase();
    let has_retry_prefix = lower.starts_with("api error")
        || lower.starts_with("retrying")
        || lower.starts_with("request failed (attempt");
    if !has_retry_prefix {
        return None;
    }

    let open_paren = trimmed.find('(')?;
    if trimmed[..open_paren].contains(':') {
        return None;
    }
    let close_rel = trimmed[open_paren + 1..].find(')')?;
    let close_paren = open_paren + 1 + close_rel;
    let inside = trimmed[open_paren + 1..close_paren].trim();
    let after_paren = trimmed[close_paren + 1..].trim();
    let raw_detail = after_paren
        .strip_prefix(':')
        .or_else(|| after_paren.strip_prefix('-'))
        .map(str::trim)
        .unwrap_or(after_paren);

    let (attempt, max_attempts, already_recovered) = parse_attempt_clause(inside)?;
    let detail = if raw_detail.is_empty() {
        trimmed[..open_paren].trim().to_string()
    } else {
        normalize_retry_error_detail(raw_detail)
    };
    let summary = summarize_retry_error_detail(&detail);

    Some(ParsedApiRetryNotice {
        attempt: attempt.max(1),
        max_attempts,
        detail,
        raw_detail: raw_detail.to_string(),
        summary,
        already_recovered,
    })
}

fn parse_attempt_clause(inside: &str) -> Option<(u32, Option<u32>, bool)> {
    let lower = inside.to_ascii_lowercase();
    if let Some(rest) = lower.strip_prefix("attempt") {
        let rest = rest.trim().trim_start_matches('#').trim();
        if let Some((a, b)) = rest.split_once('/') {
            let attempt = a.trim().parse::<u32>().ok()?;
            let max_a = b.trim().parse::<u32>().ok().filter(|&m| m > 0);
            return Some((attempt, max_a, false));
        }
        if let Some((a, b)) = rest.split_once(" of ") {
            let attempt = a.trim().parse::<u32>().ok()?;
            let max_a = b.trim().parse::<u32>().ok().filter(|&m| m > 0);
            return Some((attempt, max_a, false));
        }
        let num_end = rest
            .find(|c: char| !c.is_ascii_digit())
            .unwrap_or(rest.len());
        if num_end == 0 {
            return None;
        }
        let attempt = rest[..num_end].parse::<u32>().ok()?;
        return Some((attempt, None, false));
    }

    if let Some(rest) = lower.strip_prefix("recovered after ") {
        let rest = rest.trim();
        let num_end = rest
            .find(|c: char| !c.is_ascii_digit())
            .unwrap_or(rest.len());
        if num_end == 0 {
            return None;
        }
        let count = rest[..num_end].parse::<u32>().ok()?;
        let tail = rest[num_end..].trim();
        if tail == "retry" || tail == "retries" || tail == "attempt" || tail == "attempts" {
            return Some((count, None, true));
        }
    }

    None
}

/// Removes duplicated wrapped gRPC/HTTP status clauses emitted by upstream CLIs, e.g.:
/// `transport error (Unavailable, HTTP 503): No capacity available for model X on the server: UNAVAILABLE (code 503): No capacity available for model X on the server`
/// -> `transport error (Unavailable, HTTP 503): No capacity available for model X on the server`.
pub fn normalize_retry_error_detail(raw: &str) -> String {
    let trimmed = raw.trim();
    if !trimmed.contains(": ") {
        return trimmed.to_string();
    }

    let segments: Vec<&str> = trimmed
        .split(": ")
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .collect();
    if segments.len() <= 1 {
        return trimmed.to_string();
    }

    let mut kept: Vec<&str> = Vec::with_capacity(segments.len());
    for seg in segments {
        let is_substantive_dup = seg.len() >= 12
            && kept
                .iter()
                .any(|prev| prev.eq_ignore_ascii_case(seg) || contains_ascii_ci(prev, seg));
        if is_substantive_dup {
            if kept.len() >= 2
                && let Some(wrapper) = kept.last().copied()
                && is_redundant_status_wrapper(wrapper, &kept[..kept.len() - 1])
            {
                kept.pop();
            }
            continue;
        }
        kept.push(seg);
    }

    kept.join(": ")
}

fn is_redundant_status_wrapper(candidate: &str, earlier: &[&str]) -> bool {
    let lower = candidate.trim().to_ascii_lowercase();
    // Matches e.g. `UNAVAILABLE (code 503)`, `RESOURCE_EXHAUSTED (code 429)`, `INTERNAL (code 500)`.
    let looks_like_code_wrapper = (lower.contains("(code ") && lower.ends_with(')'))
        || matches!(
            lower.as_str(),
            "unavailable"
                | "resource_exhausted"
                | "deadline_exceeded"
                | "internal"
                | "aborted"
                | "service unavailable"
        );
    if !looks_like_code_wrapper {
        return false;
    }

    // Extract any 3-digit HTTP/gRPC code inside `candidate` and check if an earlier segment
    // already carries that code or status word.
    let code_opt = extract_three_digit_code(&lower);
    earlier.iter().any(|prev| {
        let prev_lower = prev.to_ascii_lowercase();
        if let Some(code) = code_opt
            && prev_lower.contains(code)
        {
            return true;
        }
        let status_head = lower
            .split(|c: char| !c.is_ascii_alphabetic() && c != '_')
            .next()
            .unwrap_or("");
        !status_head.is_empty() && prev_lower.contains(status_head)
    })
}

fn extract_three_digit_code(s: &str) -> Option<&str> {
    let bytes = s.as_bytes();
    if bytes.len() < 3 {
        return None;
    }
    for i in 0..=bytes.len() - 3 {
        let slice = &bytes[i..i + 3];
        if slice.iter().all(u8::is_ascii_digit) {
            let prev_blocked = i > 0
                && (bytes[i - 1].is_ascii_digit() || bytes[i - 1] == b'.' || bytes[i - 1] == b':');
            let next_blocked = i + 3 < bytes.len()
                && (bytes[i + 3].is_ascii_digit() || bytes[i + 3] == b'.' || bytes[i + 3] == b':');
            if !prev_blocked
                && !next_blocked
                && let Ok(code_str) = std::str::from_utf8(slice)
                && let Ok(code_num) = code_str.parse::<u16>()
                && (400..=599).contains(&code_num)
            {
                return Some(code_str);
            }
        }
    }
    None
}

fn contains_ascii_ci(haystack: &str, needle: &str) -> bool {
    if needle.is_empty() || needle.len() > haystack.len() {
        return false;
    }
    haystack
        .as_bytes()
        .windows(needle.len())
        .any(|w| w.eq_ignore_ascii_case(needle.as_bytes()))
}

/// Produces a concise single-line summary for compact/recovered display, e.g.:
/// `transport error (Unavailable, HTTP 503): No capacity available for model X on the server`
/// -> `HTTP 503 · No capacity available for model X on the server`.
pub fn summarize_retry_error_detail(detail: &str) -> String {
    let clean = normalize_retry_error_detail(detail);
    let first_line = clean.lines().next().unwrap_or("").trim();
    if let Some((head, tail)) = first_line.split_once(": ") {
        let head_lower = head.to_ascii_lowercase();
        if (head_lower.starts_with("transport error")
            || head_lower.contains("(code ")
            || head_lower.starts_with("unavailable")
            || head_lower.starts_with("resource_exhausted"))
            && !tail.trim().is_empty()
        {
            if let Some(code) = extract_three_digit_code(&head_lower) {
                return format!("HTTP {code} · {}", tail.trim());
            }
            return tail.trim().to_string();
        }
    }
    first_line.to_string()
}

/// Formats the canonical `TimelineItemView::Notice.message` text for a single or coalesced retry burst.
pub fn format_api_retry_notice_message(
    attempt: u32,
    max_attempts: Option<u32>,
    merged_count: u32,
    recovered: bool,
    detail: &str,
) -> String {
    let effective = attempt.max(merged_count).max(1);
    let bounded_max = max_attempts.filter(|&m| m >= effective);
    let clean_detail = normalize_retry_error_detail(detail);
    if recovered {
        let unit = if effective == 1 { "retry" } else { "retries" };
        if clean_detail.is_empty() {
            format!("API error (recovered after {effective} {unit})")
        } else {
            format!("API error (recovered after {effective} {unit}): {clean_detail}")
        }
    } else if let Some(max_a) = bounded_max {
        if clean_detail.is_empty() {
            format!("API error (attempt {effective}/{max_a})")
        } else {
            format!("API error (attempt {effective}/{max_a}): {clean_detail}")
        }
    } else if clean_detail.is_empty() {
        format!("API error (attempt {effective})")
    } else {
        format!("API error (attempt {effective}): {clean_detail}")
    }
}

/// Builds a `RetryNoticeView` from accumulated retry attempts.
pub fn build_retry_notice_view(
    attempt: u32,
    max_attempts: Option<u32>,
    merged_count: u32,
    recovered: bool,
    detail: &str,
) -> RetryNoticeView {
    let clean_detail = normalize_retry_error_detail(detail);
    let summary = summarize_retry_error_detail(&clean_detail);
    let effective_attempt = attempt.max(merged_count).max(1);
    RetryNoticeView {
        attempt: effective_attempt,
        max_attempts: max_attempts.filter(|&m| m >= effective_attempt),
        merged_count: merged_count.max(1),
        recovered,
        summary,
        detail: clean_detail,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn runtime_warning_body_catches_high_traffic_and_preserves_normal_prose() {
        assert!(is_provider_runtime_warning_body(
            "API error (attempt 1): request failed: read: connection reset by peer"
        ));
        assert!(is_provider_runtime_warning_body(
            "Our servers are experiencing high traffic right now, please try again in a minute. (UNAVAILABLE (code 503): No capacity available)"
        ));
        assert!(is_provider_runtime_warning_body(
            "Service unavailable: upstream model overloaded"
        ));
        assert!(!is_provider_runtime_warning_body(
            "Note: check that capacity_limit is non-zero before calling build()"
        ));
    }

    #[test]
    fn parses_and_deduplicates_agy_503_capacity_retry_notice() {
        let raw = "API error (attempt 4): transport error (Unavailable, HTTP 503): No capacity available for model gemini-4-neon-xhigh on the server: UNAVAILABLE (code 503): No capacity available for model gemini-4-neon-xhigh on the server";
        let parsed = parse_api_retry_notice(raw).expect("should parse retry notice");
        assert_eq!(parsed.attempt, 4);
        assert_eq!(parsed.max_attempts, None);
        assert!(!parsed.already_recovered);
        assert_eq!(
            parsed.detail,
            "transport error (Unavailable, HTTP 503): No capacity available for model gemini-4-neon-xhigh on the server"
        );
        assert_eq!(
            parsed.summary,
            "HTTP 503 · No capacity available for model gemini-4-neon-xhigh on the server"
        );
    }

    #[test]
    fn preserves_non_duplicated_transport_details_and_fractional_attempts() {
        let reset = parse_api_retry_notice(
            "API error (attempt 1): request failed: read: connection reset by peer",
        )
        .expect("parse reset");
        assert_eq!(reset.attempt, 1);
        assert_eq!(
            reset.detail,
            "request failed: read: connection reset by peer"
        );

        let bounded =
            parse_api_retry_notice("Retrying (attempt 2/5): dial tcp 1.2.3.4:443: i/o timeout")
                .expect("parse fractional");
        assert_eq!(bounded.attempt, 2);
        assert_eq!(bounded.max_attempts, Some(5));
        assert_eq!(bounded.detail, "dial tcp 1.2.3.4:443: i/o timeout");
    }

    #[test]
    fn formats_active_and_recovered_messages_idempotently() {
        let msg_active = format_api_retry_notice_message(
            8,
            None,
            5,
            false,
            "transport error (Unavailable, HTTP 503): No capacity available for model gemini-4-neon-xhigh on the server: UNAVAILABLE (code 503): No capacity available for model gemini-4-neon-xhigh on the server",
        );
        assert_eq!(
            msg_active,
            "API error (attempt 8): transport error (Unavailable, HTTP 503): No capacity available for model gemini-4-neon-xhigh on the server"
        );

        let msg_recovered = format_api_retry_notice_message(8, None, 8, true, &msg_active[22..]);
        assert_eq!(
            msg_recovered,
            "API error (recovered after 8 retries): transport error (Unavailable, HTTP 503): No capacity available for model gemini-4-neon-xhigh on the server"
        );
        let reparsed = parse_api_retry_notice(&msg_recovered).expect("reparse recovered");
        assert_eq!(reparsed.attempt, 8);
        assert!(reparsed.already_recovered);
    }

    #[test]
    fn ignores_non_retry_notices() {
        assert!(parse_api_retry_notice("Context compacted automatically").is_none());
        assert!(
            parse_api_retry_notice(
                "Background wakeup stopped after 8 error(s): API error (attempt 8): timeout"
            )
            .is_none()
        );
        assert!(parse_api_retry_notice("No space left on device").is_none());
        assert!(
            parse_api_retry_notice("API error: parser failed on (attempt 2): bad input").is_none()
        );
    }

    #[test]
    fn guards_bounded_attempt_overflow_and_ip_address_digits() {
        let zero_max = parse_api_retry_notice("Retrying (attempt 2/0): timeout").expect("parse");
        assert_eq!(zero_max.attempt, 2);
        assert_eq!(zero_max.max_attempts, None);

        let view = build_retry_notice_view(3, Some(3), 4, false, "timeout");
        assert_eq!(view.attempt, 4);
        assert_eq!(view.max_attempts, None);
        assert_eq!(
            format_api_retry_notice_message(3, Some(3), 4, false, "timeout"),
            "API error (attempt 4): timeout"
        );

        let ip_summary =
            summarize_retry_error_detail("transport error (dial tcp 172.16.0.1:443): i/o timeout");
        assert_eq!(ip_summary, "i/o timeout");
    }
}
