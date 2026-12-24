//! Pure-Rust O(N) streaming Markdown pre-healer and tail holdback engine.
//!
//! Normalizes incomplete Markdown syntax at the active streaming tail BEFORE `pulldown-cmark`
//! runs so every Orbit client (macOS, iOS, Android, HarmonyOS, Tauri Desktop) maintains
//! **monotonic visual layout** — eliminating raw URL bloat-then-collapse on `[label](url...)`,
//! flashing `**`/`~~`/`` ` `` delimiters, bare `<orbit-artifact ...` XML leakage, Setext `---`
//! false-H2 jumps, and raw `| col |` table-header flashes.
//!
//! Invariants:
//! - Zero `unsafe`, zero `.unwrap()` / `.expect()`, strictly O(N) linear scanning.
//! - Only invoked when `streaming == true`; settled (`streaming == false`) parses are untouched.
//! - Never drops text permanently: once a construct completes or streaming ends, the full
//!   authoritative text renders verbatim.

use std::borrow::Cow;

/// Reserved sentinel URL emitted strictly during `streaming == true` when a Markdown link's
/// destination `(` has opened but its closing `)` has not yet arrived (`[label](partial_url`).
///
/// Clients style spans carrying this URL identically to settled links (preventing any width or
/// line-wrap jump when the real URL arrives) while keeping the link non-clickable until settled.
pub const STREAMING_PENDING_LINK_URL: &str = "orbit-pending://link";

/// Output of [`normalize_streaming_markdown`].
pub(super) struct NormalizedStreamingMarkdown<'a> {
    pub(super) text: Cow<'a, str>,
    pub(super) had_unclosed_code_fence: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum EmphMarker {
    DoubleStar,
    DoubleUnderscore,
    DoubleTilde,
    SingleStar,
}

impl EmphMarker {
    fn as_str(self) -> &'static str {
        match self {
            Self::DoubleStar => "**",
            Self::DoubleUnderscore => "__",
            Self::DoubleTilde => "~~",
            Self::SingleStar => "*",
        }
    }
}

/// Normalize an actively streaming Markdown buffer (or incremental tail) so incomplete block and
/// inline constructs render cleanly without raw syntax flicker or expand-then-shrink reflow.
pub(super) fn normalize_streaming_markdown(markdown: &str) -> NormalizedStreamingMarkdown<'_> {
    if markdown.is_empty() {
        return NormalizedStreamingMarkdown {
            text: Cow::Borrowed(markdown),
            had_unclosed_code_fence: false,
        };
    }

    // Pass 1: Line-level block context scan (code fences, display math, multi-line HTML blocks).
    let mut open_fence: Option<(u8, usize)> = None;
    let mut open_dollar_block = false;
    let mut open_bracket_block = false;
    let mut open_html_end: Option<&'static str> = None;
    let mut open_directive_block_start: Option<usize> = None;

    // Track byte range of each line (start, content_end_without_eol, next_line_start)
    // and where the active trailing prose/block segment begins after the last hard block boundary.
    let mut active_inline_start: usize = 0;
    let mut lines_meta: Vec<(usize, usize, usize)> = Vec::new();

    let bytes = markdown.as_bytes();
    let len = bytes.len();
    let mut pos = 0usize;

    while pos < len {
        let line_start = pos;
        let (content_end, next_pos) = match bytes[pos..].iter().position(|&b| b == b'\n') {
            Some(rel) => {
                let nl = pos + rel;
                let ce = if nl > line_start && bytes[nl - 1] == b'\r' {
                    nl - 1
                } else {
                    nl
                };
                (ce, nl + 1)
            }
            None => (len, len),
        };
        lines_meta.push((line_start, content_end, next_pos));
        let line = &markdown[line_start..content_end];
        let trimmed = line.trim();

        if let Some(end_tag) = open_html_end {
            if line.to_ascii_lowercase().contains(end_tag) {
                open_html_end = None;
                open_directive_block_start = None;
                active_inline_start = next_pos;
            }
            pos = next_pos;
            continue;
        }

        // Fenced code block detection (up to 3 leading spaces, 3+ ` or ~)
        let indent = line.bytes().take_while(|&b| b == b' ').count();
        let after_indent = if indent <= 3 { &line[indent..] } else { "" };
        if let Some(first_b) = after_indent.as_bytes().first().copied()
            && (first_b == b'`' || first_b == b'~')
        {
            let run_len = after_indent.bytes().take_while(|&b| b == first_b).count();
            if run_len >= 3 {
                let rest = &after_indent[run_len..];
                match open_fence {
                    None => {
                        if first_b == b'~' || !rest.contains('`') {
                            open_fence = Some((first_b, run_len));
                            pos = next_pos;
                            continue;
                        }
                    }
                    Some((ch, open_len))
                        if ch == first_b && run_len >= open_len && rest.trim().is_empty() =>
                    {
                        open_fence = None;
                        active_inline_start = next_pos;
                        pos = next_pos;
                        continue;
                    }
                    _ => {}
                }
            }
        }

        if open_fence.is_some() {
            pos = next_pos;
            continue;
        }

        // Display math block tracking (`$$` / `\[...\]`)
        if open_dollar_block {
            if trimmed == "$$" || trimmed.ends_with("$$") {
                open_dollar_block = false;
                active_inline_start = next_pos;
            }
            pos = next_pos;
            continue;
        }
        if open_bracket_block {
            if trimmed.contains("\\]") {
                open_bracket_block = false;
                active_inline_start = next_pos;
            }
            pos = next_pos;
            continue;
        }

        if trimmed == "$$" {
            open_dollar_block = true;
            pos = next_pos;
            continue;
        } else if let Some(rest) = trimmed.strip_prefix("$$")
            && !rest.contains("$$")
        {
            open_dollar_block = true;
            pos = next_pos;
            continue;
        } else if let Some(rest) = trimmed.strip_prefix("\\[")
            && !rest.contains("\\]")
        {
            open_bracket_block = true;
            pos = next_pos;
            continue;
        }

        // Multi-line HTML block types 1 & 2 and Orbit inline directives (`<orbit-artifact>`, `<agent-embed>`)
        if trimmed.starts_with('<') {
            let lower = trimmed.to_ascii_lowercase();
            let is_directive =
                lower.starts_with("<orbit-artifact") || lower.starts_with("<agent-embed");
            let is_self_closing_directive = is_directive && trimmed.ends_with("/>");
            let end_marker = if is_self_closing_directive {
                None
            } else if lower.starts_with("<!--") {
                Some("-->")
            } else if lower.starts_with("<pre") {
                Some("</pre>")
            } else if lower.starts_with("<script") {
                Some("</script>")
            } else if lower.starts_with("<style") {
                Some("</style>")
            } else if lower.starts_with("<textarea") {
                Some("</textarea>")
            } else if lower.starts_with("<orbit-artifact") {
                Some("</orbit-artifact>")
            } else if lower.starts_with("<agent-embed") {
                Some("</agent-embed>")
            } else {
                None
            };
            if let Some(end_tag) = end_marker
                && !lower.contains(end_tag)
            {
                open_html_end = Some(end_tag);
                if is_directive {
                    open_directive_block_start = Some(line_start);
                }
                pos = next_pos;
                continue;
            }
        }

        if trimmed.is_empty() {
            active_inline_start = next_pos;
        }
        pos = next_pos;
    }

    // If inside an unclosed fenced code block or display math block, close it cleanly without
    // touching any inline characters inside code/math.
    if let Some((fence_ch, fence_len)) = open_fence {
        let mut owned = String::with_capacity(markdown.len() + fence_len + 2);
        owned.push_str(markdown);
        if !owned.ends_with('\n') {
            owned.push('\n');
        }
        for _ in 0..fence_len {
            owned.push(fence_ch as char);
        }
        return NormalizedStreamingMarkdown {
            text: Cow::Owned(owned),
            had_unclosed_code_fence: true,
        };
    }

    if open_dollar_block {
        let mut owned = String::with_capacity(markdown.len() + 4);
        owned.push_str(markdown);
        owned.push_str("\n$$");
        return NormalizedStreamingMarkdown {
            text: Cow::Owned(owned),
            had_unclosed_code_fence: false,
        };
    }

    if open_bracket_block {
        let mut owned = String::with_capacity(markdown.len() + 4);
        owned.push_str(markdown);
        owned.push_str("\n\\]");
        return NormalizedStreamingMarkdown {
            text: Cow::Owned(owned),
            had_unclosed_code_fence: false,
        };
    }

    if let Some(dir_start) = open_directive_block_start {
        let trimmed_prefix = markdown[..dir_start].trim_end_matches(['\r', '\n']);
        return NormalizedStreamingMarkdown {
            text: Cow::Borrowed(trimmed_prefix),
            had_unclosed_code_fence: false,
        };
    }

    if open_html_end.is_some() {
        return NormalizedStreamingMarkdown {
            text: Cow::Borrowed(markdown),
            had_unclosed_code_fence: false,
        };
    }

    // Pass 2: Block-level trailing holdback (Setext underline, bare ATX/fence opener, unconfirmed table header).
    let truncated_end = compute_block_holdback_end(markdown, &lines_meta);
    let working = &markdown[..truncated_end];
    if working.is_empty() {
        return NormalizedStreamingMarkdown {
            text: Cow::Borrowed(working),
            had_unclosed_code_fence: false,
        };
    }

    let safe_inline_start = active_inline_start.min(working.len());
    let inline_tail = &working[safe_inline_start..];
    if inline_tail.is_empty() {
        return NormalizedStreamingMarkdown {
            text: if truncated_end == markdown.len() {
                Cow::Borrowed(markdown)
            } else {
                Cow::Borrowed(working)
            },
            had_unclosed_code_fence: false,
        };
    }

    // Pass 3: Inline-level streaming healer on the active trailing prose segment.
    match heal_inline_streaming_tail(inline_tail) {
        Cow::Borrowed(healed_tail) if healed_tail.len() == inline_tail.len() => {
            NormalizedStreamingMarkdown {
                text: if truncated_end == markdown.len() {
                    Cow::Borrowed(markdown)
                } else {
                    Cow::Borrowed(working)
                },
                had_unclosed_code_fence: false,
            }
        }
        Cow::Borrowed(healed_tail) => {
            // Strictly a prefix slice of `inline_tail` (holdback without suffix appends).
            let end = safe_inline_start + healed_tail.len();
            NormalizedStreamingMarkdown {
                text: Cow::Borrowed(&working[..end]),
                had_unclosed_code_fence: false,
            }
        }
        Cow::Owned(healed_tail) => {
            let mut owned = String::with_capacity(safe_inline_start + healed_tail.len());
            owned.push_str(&working[..safe_inline_start]);
            owned.push_str(&healed_tail);
            NormalizedStreamingMarkdown {
                text: Cow::Owned(owned),
                had_unclosed_code_fence: false,
            }
        }
    }
}

/// Checks whether the final 1–2 lines are an incomplete block trigger that would cause visual
/// morphing/jumping if parsed mid-stream, and returns the safe truncated byte length.
fn compute_block_holdback_end(markdown: &str, lines_meta: &[(usize, usize, usize)]) -> usize {
    let full_len = markdown.len();
    let Some(&(last_start, last_ce, last_next)) = lines_meta.last() else {
        return full_len;
    };
    let last_has_newline = last_next > last_ce;
    let last_line = &markdown[last_start..last_ce];
    let last_trimmed = last_line.trim();

    if last_trimmed.is_empty() {
        // Still check if the immediately preceding line was an unconfirmed single table header
        // followed by a newline (waiting for the separator row to begin).
        if lines_meta.len() >= 2 {
            let (prev_start, prev_ce, _) = lines_meta[lines_meta.len() - 2];
            let prev_trimmed = markdown[prev_start..prev_ce].trim();
            if looks_like_table_header_row(prev_trimmed)
                && !is_preceded_by_table_row(markdown, lines_meta, lines_meta.len() - 2)
            {
                return prev_start;
            }
        }
        return full_len;
    }

    // 1. Bare incomplete block openers on the active (unterminated) final line:
    //    - ATX heading markers `#`..`######` without trailing space yet
    //    - 1–2 backticks or tildes at line start (may be starting a 3-char code fence)
    if !last_has_newline {
        let indent = last_line.bytes().take_while(|&b| b == b' ').count();
        if indent <= 3 {
            let after = &last_line[indent..];
            if !after.is_empty() && after.len() <= 6 && after.bytes().all(|b| b == b'#') {
                return last_start;
            }
            if matches!(after, "`" | "``" | "~" | "~~") {
                return last_start;
            }
        }
    }

    // 2. Setext heading false-trigger guard:
    //    A trailing line consisting solely of `-` or `=` directly beneath a non-empty paragraph
    //    line (no blank line above) causes CommonMark to morph the entire previous paragraph into
    //    a giant H1/H2 heading before the user finishes typing `---` or `- list item`.
    if !last_has_newline
        && lines_meta.len() >= 2
        && (last_trimmed.bytes().all(|b| b == b'-') || last_trimmed.bytes().all(|b| b == b'='))
    {
        let (prev_start, prev_ce, _) = lines_meta[lines_meta.len() - 2];
        let prev_trimmed = markdown[prev_start..prev_ce].trim();
        let prev_is_plain_prose = !prev_trimmed.is_empty()
            && !prev_trimmed.starts_with('#')
            && !prev_trimmed.starts_with('>')
            && !prev_trimmed.starts_with('|')
            && !prev_trimmed.starts_with("```")
            && !prev_trimmed.starts_with("~~~");
        if prev_is_plain_prose {
            return last_start;
        }
    }

    // 3. Markdown Table header 2-line confirmation:
    //    - Case A: Single pipe line starting a brand-new table (no separator row yet) -> hold back.
    if looks_like_table_header_row(last_trimmed)
        && !is_preceded_by_table_row(markdown, lines_meta, lines_meta.len() - 1)
    {
        return last_start;
    }
    //    - Case B: Header row on line N-1 + in-progress separator row on line N (no trailing `\n`
    //      yet or incomplete separator cells) -> hold back both lines until separator finishes.
    if lines_meta.len() >= 2 {
        let (prev_start, prev_ce, _) = lines_meta[lines_meta.len() - 2];
        let prev_trimmed = markdown[prev_start..prev_ce].trim();
        if looks_like_table_header_row(prev_trimmed)
            && !is_preceded_by_table_row(markdown, lines_meta, lines_meta.len() - 2)
            && looks_like_partial_table_separator(last_trimmed)
        {
            let header_cols = count_table_cells(prev_trimmed);
            let sep_cols = count_complete_separator_cells(last_trimmed);
            if !last_has_newline || sep_cols < header_cols {
                return prev_start;
            }
        }
    }

    full_len
}

fn looks_like_table_header_row(trimmed: &str) -> bool {
    if !trimmed.starts_with('|') {
        return false;
    }
    // Avoid mistaking a single `|` character or pure separator row for a header row.
    trimmed.len() >= 2 && !looks_like_partial_table_separator(trimmed)
}

fn is_preceded_by_table_row(
    markdown: &str,
    lines_meta: &[(usize, usize, usize)],
    line_idx: usize,
) -> bool {
    if line_idx == 0 {
        return false;
    }
    let (prev_start, prev_ce, _) = lines_meta[line_idx - 1];
    let prev = markdown[prev_start..prev_ce].trim();
    prev.starts_with('|') || looks_like_partial_table_separator(prev)
}

fn looks_like_partial_table_separator(trimmed: &str) -> bool {
    if trimmed.is_empty() {
        return false;
    }
    let mut has_pipe_or_dash = false;
    for b in trimmed.bytes() {
        match b {
            b'|' | b'-' => has_pipe_or_dash = true,
            b':' | b' ' | b'\t' => {}
            _ => return false,
        }
    }
    has_pipe_or_dash
}

fn count_table_cells(trimmed: &str) -> usize {
    let inner = trimmed
        .strip_prefix('|')
        .unwrap_or(trimmed)
        .strip_suffix('|')
        .unwrap_or(trimmed.strip_prefix('|').unwrap_or(trimmed));
    if inner.trim().is_empty() {
        return 0;
    }
    inner.split('|').count()
}

fn count_complete_separator_cells(trimmed: &str) -> usize {
    let inner = trimmed.strip_prefix('|').unwrap_or(trimmed);
    let inner = inner.strip_suffix('|').unwrap_or(inner);
    inner
        .split('|')
        .filter(|cell| cell.trim().bytes().any(|b| b == b'-'))
        .count()
}

/// Single-pass O(tail) inline healer for the active trailing prose segment.
fn heal_inline_streaming_tail(tail: &str) -> Cow<'_, str> {
    let bytes = tail.as_bytes();
    let len = bytes.len();
    let mut i = 0usize;
    let mut at_line_start = true;
    let mut emph_stack: Vec<(EmphMarker, usize)> = Vec::new();
    let mut open_directive_start: Option<usize> = None;
    let mut open_directive_tag: Option<&'static str> = None;

    while i < len {
        let b = bytes[i];

        if b == b'\n' {
            at_line_start = true;
            // Emphasis does not span across hard block changes, though soft breaks keep them.
            i += 1;
            continue;
        }

        // Skip leading indentation when checking line-start list markers (`* item`).
        if at_line_start && (b == b' ' || b == b'\t') {
            i += 1;
            continue;
        }

        // While inside an open `<orbit-artifact>` / `<agent-embed>` body, ignore all Markdown
        // syntax (backticks, `$`, `[label](url`, `*`, `~`, etc.) so inner HTML/JS/Markdown can
        // never trigger an early return that leaks raw XML tags. Only inspect `<` for the close tag.
        if open_directive_tag.is_some() && b != b'<' {
            at_line_start = false;
            i += 1;
            continue;
        }

        // Backslash escape: skip escaped ASCII punctuation cleanly.
        if b == b'\\' {
            at_line_start = false;
            if i + 1 < len {
                let next = bytes[i + 1];
                // Unclosed LaTeX inline math `\(...\)`
                if next == b'(' {
                    if let Some(close_end) = find_closing_latex_inline(bytes, i + 2) {
                        i = close_end;
                        continue;
                    }
                    // Hold back incomplete inline math `\(...` so raw half-LaTeX never flashes.
                    if len - i <= 256 {
                        return finalize_with_emph_closes(&tail[..i], &emph_stack);
                    }
                }
                if next.is_ascii_punctuation() {
                    i += 2;
                    continue;
                }
            }
            i += 1;
            continue;
        }

        // 1. Inline code spans (exact backtick run length)
        if b == b'`' {
            at_line_start = false;
            let mut ticks = 0usize;
            while i + ticks < len && bytes[i + ticks] == b'`' {
                ticks += 1;
            }
            if let Some(close_end) = find_closing_backticks(bytes, i + ticks, ticks) {
                i = close_end;
                continue;
            }
            // Unclosed inline code at tail!
            let content_after = &tail[i + ticks..];
            if content_after.is_empty() {
                // Bare trailing backtick(s) -> hold back instead of flashing raw `` ` ``.
                return finalize_with_emph_closes(&tail[..i], &emph_stack);
            }
            // Virtually close the inline code span, then close any enclosing emphasis markers.
            let mut out = String::with_capacity(len + ticks + emph_stack.len() * 2);
            out.push_str(tail);
            // CommonMark: if code ends with a backtick, pad a space before the closing run.
            if content_after.ends_with('`') {
                out.push(' ');
            }
            for _ in 0..ticks {
                out.push('`');
            }
            append_emph_closes(&mut out, &emph_stack);
            return Cow::Owned(out);
        }

        // 2. Inline `$...$` math spans (skip currency like `$50` / `$ 10`)
        if b == b'$' {
            at_line_start = false;
            if i + 1 < len && bytes[i + 1] != b'$' {
                if let Some(close_end) = find_closing_inline_dollar(bytes, i + 1) {
                    i = close_end;
                    continue;
                }
                // Unclosed `$` — only hold back if it genuinely looks like LaTeX math (not `$50`).
                if looks_like_unclosed_inline_math(&tail[i + 1..]) && len - i <= 160 {
                    return finalize_with_emph_closes(&tail[..i], &emph_stack);
                }
            }
            i += 1;
            continue;
        }

        // 3. Images `![alt](url)` and Links `[label](url)`
        if b == b'!' && i + 1 < len && bytes[i + 1] == b'[' {
            at_line_start = false;
            match inspect_bracket_construct(tail, i + 1) {
                BracketOutcome::Complete(end_idx) => {
                    i = end_idx;
                    continue;
                }
                BracketOutcome::UnclosedUrl { .. } | BracketOutcome::UnclosedLabel => {
                    // Hold back incomplete images (`![alt` or `![alt](url...`) so raw URLs /
                    // base64 strings never flash before the image card renders.
                    return finalize_with_emph_closes(&tail[..i], &emph_stack);
                }
                BracketOutcome::PlainBrackets(after_close_bracket) => {
                    i = after_close_bracket;
                    continue;
                }
            }
        }

        if b == b'[' {
            let preceded_by_ident = i > 0 && is_ident_byte(bytes[i - 1]);
            at_line_start = false;
            if !preceded_by_ident {
                match inspect_bracket_construct(tail, i) {
                    BracketOutcome::Complete(end_idx) => {
                        i = end_idx;
                        continue;
                    }
                    BracketOutcome::UnclosedUrl { open_paren_idx } => {
                        // KEY FIX: `[label](partial_url` -> `[label](orbit-pending://link)`
                        // Renders `label` at its exact final link width with ZERO URL expansion/reflow!
                        let mut out = String::with_capacity(
                            open_paren_idx
                                + STREAMING_PENDING_LINK_URL.len()
                                + 2
                                + emph_stack.len() * 2,
                        );
                        out.push_str(&tail[..=open_paren_idx]);
                        out.push_str(STREAMING_PENDING_LINK_URL);
                        out.push(')');
                        append_emph_closes(&mut out, &emph_stack);
                        return Cow::Owned(out);
                    }
                    BracketOutcome::UnclosedLabel => {
                        // Hold back a solitary bare `[` at the very end of the stream so we
                        // don't flash an orphan bracket before `[label](url)` begins.
                        if i + 1 == len {
                            return finalize_with_emph_closes(&tail[..i], &emph_stack);
                        }
                        i += 1;
                        continue;
                    }
                    BracketOutcome::PlainBrackets(_) => {
                        // Plain `[text]` without `(` — continue scanning inside so emphasis inside
                        // `[**bold**]` still tracks cleanly.
                        i += 1;
                        continue;
                    }
                }
            }
            i += 1;
            continue;
        }

        // 4. Inline directives (`<orbit-artifact ...`, `<agent-embed ...`) and HTML tags (`<br>`, `<b>`)
        if b == b'<' {
            let preceded_by_ident = i > 0 && is_ident_byte(bytes[i - 1]);
            at_line_start = false;
            if let Some(tag_end) = find_html_tag_close(bytes, i) {
                let tag_slice = &tail[i..tag_end];
                let lower = tag_slice.to_ascii_lowercase();
                if let Some(active_tag) = open_directive_tag {
                    let close_needle = if active_tag == "orbit-artifact" {
                        "</orbit-artifact"
                    } else {
                        "</agent-embed"
                    };
                    if lower.starts_with(close_needle) {
                        open_directive_tag = None;
                        open_directive_start = None;
                    }
                } else if !tag_slice.trim_end().ends_with("/>") {
                    if lower.starts_with("<orbit-artifact") {
                        open_directive_tag = Some("orbit-artifact");
                        open_directive_start = Some(i);
                    } else if lower.starts_with("<agent-embed") {
                        open_directive_tag = Some("agent-embed");
                        open_directive_start = Some(i);
                    }
                }
                i = tag_end;
                continue;
            }
            // No closing `>` before EOF — check if this is an in-progress tag/directive prefix.
            if !preceded_by_ident && looks_like_incomplete_tag_prefix(&tail[i..]) {
                let cut = open_directive_start.unwrap_or(i);
                return finalize_with_emph_closes(&tail[..cut], &emph_stack);
            }
            i += 1;
            continue;
        }

        // 5. Inline emphasis delimiters (`**`, `__`, `~~`, `*`)
        if b == b'*' {
            // Line-start unordered list marker (`* item` or `*` at very EOF at line start)
            if at_line_start {
                if i + 1 < len && (bytes[i + 1] == b' ' || bytes[i + 1] == b'\t') {
                    at_line_start = false;
                    i += 2;
                    continue;
                }
                if i + 1 == len {
                    // Bare `*` at line start (could become `* item` or `**bold**`) -> hold back.
                    return finalize_with_emph_closes(&tail[..i], &emph_stack);
                }
            }
            at_line_start = false;
            let mut run = 0usize;
            while i + run < len && bytes[i + run] == b'*' {
                run += 1;
            }
            // Skip `***`+ runs (horizontal rule or triple emphasis — leave untouched).
            if run == 2 {
                if let Some(pos_in_stack) = emph_stack
                    .iter()
                    .rposition(|(m, _)| *m == EmphMarker::DoubleStar)
                {
                    emph_stack.truncate(pos_in_stack);
                } else if !is_surrounded_by_whitespace(bytes, i, 2) {
                    emph_stack.push((EmphMarker::DoubleStar, i));
                }
                i += 2;
                continue;
            }
            if run == 1 {
                // If `**` is open and this single `*` is the very last byte (`**bold*`),
                // treat it as the first half of the closing `**` (append one `*` at EOF).
                if i + 1 == len
                    && emph_stack
                        .last()
                        .is_some_and(|(m, _)| *m == EmphMarker::DoubleStar)
                {
                    if i > 0 && bytes[i - 1].is_ascii_whitespace() {
                        // Bare trailing `*` after whitespace inside `**...` could begin nested `*italic*`;
                        // hold it back so `finalize_with_emph_closes` closes `**` cleanly before the space.
                        return finalize_with_emph_closes(&tail[..i], &emph_stack);
                    }
                    let mut out = String::with_capacity(len + 1 + emph_stack.len() * 2);
                    out.push_str(tail);
                    out.push('*');
                    if emph_stack.len() > 1 {
                        append_emph_closes(&mut out, &emph_stack[..emph_stack.len() - 1]);
                    }
                    return Cow::Owned(out);
                }
                if let Some(pos_in_stack) = emph_stack
                    .iter()
                    .rposition(|(m, _)| *m == EmphMarker::SingleStar)
                {
                    emph_stack.truncate(pos_in_stack);
                } else {
                    let prev_non_open = i > 0
                        && (bytes[i - 1].is_ascii_alphanumeric()
                            || matches!(bytes[i - 1], b'/' | b'\\' | b'.' | b'_' | b'-'));
                    if !prev_non_open
                        && !is_surrounded_by_whitespace(bytes, i, 1)
                        && (i + 1 < len && !bytes[i + 1].is_ascii_whitespace())
                    {
                        emph_stack.push((EmphMarker::SingleStar, i));
                    }
                }
                i += 1;
                continue;
            }
            i += run;
            continue;
        }

        if b == b'~' && i + 1 < len && bytes[i + 1] == b'~' {
            at_line_start = false;
            let mut run = 0usize;
            while i + run < len && bytes[i + run] == b'~' {
                run += 1;
            }
            if run == 2 {
                if let Some(pos_in_stack) = emph_stack
                    .iter()
                    .rposition(|(m, _)| *m == EmphMarker::DoubleTilde)
                {
                    emph_stack.truncate(pos_in_stack);
                } else if !is_surrounded_by_whitespace(bytes, i, 2) {
                    emph_stack.push((EmphMarker::DoubleTilde, i));
                }
            }
            i += run;
            continue;
        }

        if b == b'~'
            && i + 1 == len
            && emph_stack
                .last()
                .is_some_and(|(m, _)| *m == EmphMarker::DoubleTilde)
        {
            if i > 0 && bytes[i - 1].is_ascii_whitespace() {
                return finalize_with_emph_closes(&tail[..i], &emph_stack);
            }
            let mut out = String::with_capacity(len + 1 + emph_stack.len() * 2);
            out.push_str(tail);
            out.push('~');
            if emph_stack.len() > 1 {
                append_emph_closes(&mut out, &emph_stack[..emph_stack.len() - 1]);
            }
            return Cow::Owned(out);
        }

        if b == b'_' && i + 1 < len && bytes[i + 1] == b'_' {
            at_line_start = false;
            let mut run = 0usize;
            while i + run < len && bytes[i + run] == b'_' {
                run += 1;
            }
            if run == 2 {
                let prev_word = i > 0 && bytes[i - 1].is_ascii_alphanumeric();
                let next_word = i + 2 < len && bytes[i + 2].is_ascii_alphanumeric();
                // Skip intra-word `__` like `__init__` or `foo__bar`.
                if !(prev_word && next_word) {
                    if let Some(pos_in_stack) = emph_stack
                        .iter()
                        .rposition(|(m, _)| *m == EmphMarker::DoubleUnderscore)
                    {
                        emph_stack.truncate(pos_in_stack);
                    } else if !prev_word && !is_surrounded_by_whitespace(bytes, i, 2) {
                        emph_stack.push((EmphMarker::DoubleUnderscore, i));
                    }
                }
            }
            i += run;
            continue;
        }

        at_line_start = false;
        i += 1;
    }

    // If an unclosed non-self-closing `<orbit-artifact ...>...</orbit-artifact>` directive is open,
    // hold back from its opening tag until the closing tag arrives.
    if let Some(dir_start) = open_directive_start {
        return finalize_with_emph_closes(&tail[..dir_start], &emph_stack);
    }

    if emph_stack.is_empty() {
        return Cow::Borrowed(tail);
    }

    finalize_with_emph_closes(tail, &emph_stack)
}

fn finalize_with_emph_closes<'a>(
    prefix: &'a str,
    emph_stack: &[(EmphMarker, usize)],
) -> Cow<'a, str> {
    // Strip any bare unclosed emphasis opener right at the end of `prefix` (e.g. trailing `**`
    // with zero content after it yet) so we never flash empty `**` or `~~`.
    let mut end = prefix.len();
    let mut active_len = emph_stack.len();
    while active_len > 0 {
        let (marker, start_idx) = emph_stack[active_len - 1];
        if start_idx >= end {
            active_len -= 1;
            continue;
        }
        let marker_len = marker.as_str().len();
        if start_idx + marker_len == end {
            end = start_idx;
            active_len -= 1;
            continue;
        }
        break;
    }

    // CommonMark §6.2 forbids right-flanking closing delimiters immediately after whitespace.
    // Strip trailing whitespace from the inner emphasized text before appending closing markers
    // (and re-append that trailing whitespace *after* the markers) so `"Here is **important "`
    // becomes `"Here is **important** "` instead of flashing literal `"Here is **important **"`.
    let raw_trimmed = &prefix[..end];
    let body_trimmed = raw_trimmed.trim_end_matches(|c: char| c.is_whitespace());
    let trailing_ws = &raw_trimmed[body_trimmed.len()..];
    end = body_trimmed.len();

    // Re-strip any bare opener exposed once trailing whitespace was removed (e.g. `"Hello ** "`).
    while active_len > 0 {
        let (marker, start_idx) = emph_stack[active_len - 1];
        if start_idx >= end {
            active_len -= 1;
            continue;
        }
        let marker_len = marker.as_str().len();
        if start_idx + marker_len == end {
            end = start_idx;
            active_len -= 1;
            continue;
        }
        break;
    }

    let trimmed = &prefix[..end];
    if active_len == 0 {
        return Cow::Borrowed(trimmed);
    }

    let mut out = String::with_capacity(trimmed.len() + active_len * 2 + trailing_ws.len());
    out.push_str(trimmed);
    append_emph_closes(&mut out, &emph_stack[..active_len]);
    out.push_str(trailing_ws);
    Cow::Owned(out)
}

fn append_emph_closes(out: &mut String, emph_stack: &[(EmphMarker, usize)]) {
    for &(marker, _) in emph_stack.iter().rev() {
        out.push_str(marker.as_str());
    }
}

fn is_ident_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_' || b == b')' || b == b']'
}

fn is_surrounded_by_whitespace(bytes: &[u8], start: usize, run_len: usize) -> bool {
    let prev_ws = start == 0 || bytes[start - 1].is_ascii_whitespace();
    // A marker sitting at the very end of the buffer (`start + run_len == bytes.len()`) is an
    // in-progress opener waiting for its first character (e.g. `"Hello **"`), NOT a standalone
    // whitespace-surrounded operator like `"2 * 3"` or `"Hello ** "`.
    let next_ws = start + run_len < bytes.len() && bytes[start + run_len].is_ascii_whitespace();
    prev_ws && next_ws
}

enum BracketOutcome {
    Complete(usize),
    UnclosedUrl { open_paren_idx: usize },
    UnclosedLabel,
    PlainBrackets(usize),
}

fn inspect_bracket_construct(text: &str, open_bracket_idx: usize) -> BracketOutcome {
    let bytes = text.as_bytes();
    let len = bytes.len();
    let mut i = open_bracket_idx + 1;
    let mut depth = 1usize;

    while i < len {
        let b = bytes[i];
        if b == b'\\' && i + 1 < len {
            i += 2;
            continue;
        }
        if b == b'`' {
            let mut ticks = 0usize;
            while i + ticks < len && bytes[i + ticks] == b'`' {
                ticks += 1;
            }
            if let Some(close_end) = find_closing_backticks(bytes, i + ticks, ticks) {
                i = close_end;
                continue;
            }
            return BracketOutcome::UnclosedLabel;
        }
        if b == b'[' {
            depth += 1;
        } else if b == b']' {
            depth -= 1;
            if depth == 0 {
                let after_bracket = i + 1;
                if after_bracket < len && bytes[after_bracket] == b'(' {
                    // Found `[label](` — scan for matching closing `)` respecting nested parens & escapes.
                    let mut j = after_bracket + 1;
                    let mut paren_depth = 1usize;
                    let mut in_angle_dest = j < len && bytes[j] == b'<';
                    while j < len {
                        let c = bytes[j];
                        if c == b'\\' && j + 1 < len {
                            j += 2;
                            continue;
                        }
                        if in_angle_dest {
                            if c == b'>' {
                                in_angle_dest = false;
                            } else if c == b'\n' {
                                return BracketOutcome::PlainBrackets(after_bracket);
                            }
                            j += 1;
                            continue;
                        }
                        if c == b'(' {
                            paren_depth += 1;
                        } else if c == b')' {
                            paren_depth -= 1;
                            if paren_depth == 0 {
                                return BracketOutcome::Complete(j + 1);
                            }
                        } else if c == b'\n' {
                            // CommonMark inline link destinations cannot span blank/newline breaks.
                            return BracketOutcome::PlainBrackets(after_bracket);
                        }
                        j += 1;
                    }
                    return BracketOutcome::UnclosedUrl {
                        open_paren_idx: after_bracket,
                    };
                }
                return BracketOutcome::PlainBrackets(after_bracket);
            }
        }
        i += 1;
    }

    BracketOutcome::UnclosedLabel
}

fn find_closing_backticks(bytes: &[u8], start: usize, run_len: usize) -> Option<usize> {
    let len = bytes.len();
    let mut i = start;
    while i < len {
        if bytes[i] == b'`' {
            let mut k = 0usize;
            while i + k < len && bytes[i + k] == b'`' {
                k += 1;
            }
            if k == run_len {
                return Some(i + k);
            }
            i += k;
        } else {
            i += 1;
        }
    }
    None
}

fn find_closing_latex_inline(bytes: &[u8], start: usize) -> Option<usize> {
    let len = bytes.len();
    let mut i = start;
    while i + 1 < len {
        if bytes[i] == b'\\' && bytes[i + 1] == b')' {
            return Some(i + 2);
        }
        i += 1;
    }
    None
}

fn find_closing_inline_dollar(bytes: &[u8], start: usize) -> Option<usize> {
    let len = bytes.len();
    if start >= len || bytes[start].is_ascii_whitespace() {
        return None;
    }
    let mut i = start;
    while i < len {
        let b = bytes[i];
        if b == b'\\' && i + 1 < len {
            i += 2;
            continue;
        }
        if b == b'\n' {
            return None;
        }
        if b == b'$' {
            // Closing `$` cannot be preceded by whitespace in Pandoc/GFM inline math.
            if i > start && !bytes[i - 1].is_ascii_whitespace() {
                return Some(i + 1);
            }
            return None;
        }
        i += 1;
    }
    None
}

fn looks_like_unclosed_inline_math(after_dollar: &str) -> bool {
    if after_dollar.is_empty() {
        return false;
    }
    let bytes = after_dollar.as_bytes();
    let first = bytes[0];
    // Never treat `$ 50` or currency `$50`, `$12.99`, `$1,000 USD` as unclosed LaTeX math.
    if first.is_ascii_whitespace() {
        return false;
    }
    if first == b'\\' {
        // E.g. `$\frac{a}{b` or `$\alpha` — unambiguously LaTeX!
        return true;
    }
    if first.is_ascii_digit() {
        // Pure currency digits/punctuation like `$12.50` or `$100` are NOT math unless LaTeX operators appear.
        return after_dollar.contains('\\')
            || after_dollar.contains('^')
            || after_dollar.contains('_');
    }
    // Single-variable or expression math like `$x^2 + y` or `$E = mc`
    after_dollar.contains('\\')
        || after_dollar.contains('^')
        || after_dollar.contains('_')
        || after_dollar.contains('=')
        || (after_dollar.len() <= 16
            && bytes.iter().all(|b| {
                b.is_ascii_alphanumeric()
                    || matches!(b, b'+' | b'-' | b'*' | b'/' | b'(' | b')' | b' ')
            }))
}

fn find_html_tag_close(bytes: &[u8], open_idx: usize) -> Option<usize> {
    let len = bytes.len();
    if open_idx + 1 >= len {
        return None;
    }
    let next = bytes[open_idx + 1];
    if !(next.is_ascii_alphabetic() || next == b'/' || next == b'!') {
        return None;
    }
    let mut i = open_idx + 2;
    let mut quote: Option<u8> = None;
    let max_scan = (open_idx + 1024).min(len);
    while i < max_scan {
        let b = bytes[i];
        if let Some(q) = quote {
            if b == q {
                quote = None;
            }
        } else if b == b'"' || b == b'\'' {
            quote = Some(b);
        } else if b == b'>' {
            return Some(i + 1);
        } else if b == b'<' {
            return None;
        }
        i += 1;
    }
    None
}

fn looks_like_incomplete_tag_prefix(slice: &str) -> bool {
    let bytes = slice.as_bytes();
    if bytes.is_empty() || bytes[0] != b'<' || bytes.len() > 512 {
        return false;
    }
    // Never hold back `a < b` or `x < 5` (space or digit right after `<`).
    if bytes.len() == 1 {
        return false;
    }
    let second = bytes[1];
    if second == b'/' {
        // Closing tag prefix `</...`
        return bytes[2..]
            .iter()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b' '));
    }
    if !second.is_ascii_alphabetic() {
        return false;
    }
    // Check tag name up to first whitespace/slash; hold back known Orbit directives & HTML tags
    // while avoiding swallowing generic Rust/TS type syntax like `Vec<String` (which is preceded by
    // an identifier — handled nicely if tag name contains no newlines and looks like tag attrs).
    let rest = &slice[1..];
    if rest.contains('\n') {
        return false;
    }
    let name_end = rest
        .bytes()
        .position(|b| b.is_ascii_whitespace() || b == b'/')
        .unwrap_or(rest.len());
    let tag_name = &rest[..name_end];
    if !tag_name
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || b == b'-')
    {
        return false;
    }
    let lower = tag_name.to_ascii_lowercase();
    let is_orbit_directive_prefix =
        "orbit-artifact".starts_with(&lower) || "agent-embed".starts_with(&lower);
    let is_known_html_tag = matches!(
        lower.as_str(),
        "br" | "hr"
            | "b"
            | "strong"
            | "i"
            | "em"
            | "s"
            | "del"
            | "strike"
            | "code"
            | "a"
            | "img"
            | "video"
            | "audio"
            | "source"
            | "details"
            | "summary"
            | "sup"
            | "sub"
            | "span"
            | "div"
            | "p"
            | "table"
            | "tr"
            | "td"
            | "th"
    );
    is_orbit_directive_prefix || is_known_html_tag
}
