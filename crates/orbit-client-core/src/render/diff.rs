//! Structured Git unified diff & intra-line word diff projection.

use std::sync::Arc;

use serde::{Deserialize, Serialize};
use similar::{ChangeTag, TextDiff};

use super::{HighlightedTokenView, detect_language_for_path, highlight_code_lines_capped_arc};

// --- Structured Git Unified Diff & Inline Diff ---

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DiffLineKind {
    Meta,
    HunkHeader,
    Context,
    Added,
    Removed,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct InlineDiffSpan {
    pub start: usize,
    pub end: usize,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DiffLineView {
    pub kind: DiffLineKind,
    pub old_line: Option<u32>,
    pub new_line: Option<u32>,
    pub content: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub tokens: Vec<HighlightedTokenView>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub inline_changes: Vec<InlineDiffSpan>,
}

impl DiffLineView {
    fn plain(
        kind: DiffLineKind,
        old_line: Option<u32>,
        new_line: Option<u32>,
        content: String,
    ) -> Self {
        Self {
            kind,
            old_line,
            new_line,
            content,
            tokens: Vec::new(),
            inline_changes: Vec::new(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DiffFileView {
    pub path: String,
    pub additions: u32,
    pub deletions: u32,
    pub lines: Arc<Vec<DiffLineView>>,
}

pub(super) const MAX_RENDERED_DIFF_LINES_PER_FILE: usize = 400;

fn is_generated_or_lockfile_path(path: &str) -> bool {
    let base = path.rsplit(['/', '\\']).next().unwrap_or(path);
    matches!(
        base,
        "Cargo.lock"
            | "package-lock.json"
            | "pnpm-lock.yaml"
            | "yarn.lock"
            | "Podfile.lock"
            | "Gemfile.lock"
            | "composer.lock"
            | "poetry.lock"
            | "uv.lock"
            | "bun.lockb"
            | "bun.lock"
            | "go.sum"
    ) || base.ends_with(".lock")
        || base.ends_with(".pbxproj")
        || base.ends_with(".min.js")
        || base.ends_with(".min.css")
        || base.starts_with("orbit_ffi_uniffi.")
        || path.contains("/Generated/")
        || path.contains("\\Generated\\")
        || path.starts_with("Generated/")
        || path.starts_with("Generated\\")
}

fn flush_omitted_diff_notice(files: &mut [DiffFileView], omitted_lines: &mut usize) {
    if *omitted_lines > 0
        && let Some(last) = files.last_mut()
    {
        Arc::make_mut(&mut last.lines).push(DiffLineView::plain(
            DiffLineKind::Meta,
            None,
            None,
            format!("… {} more diff lines omitted", *omitted_lines),
        ));
    }
    *omitted_lines = 0;
}

fn push_capped_diff_line(
    file: &mut DiffFileView,
    omitted_lines: &mut usize,
    line: DiffLineView,
    max_lines: usize,
) {
    if file.lines.len() < max_lines {
        Arc::make_mut(&mut file.lines).push(line);
    } else {
        *omitted_lines += 1;
    }
}

/// Fast single-pass count of added and removed lines in a unified diff without syntax highlighting.
pub fn count_unified_diff_stats(unified_diff: &str) -> (u32, u32) {
    let mut additions = 0u32;
    let mut deletions = 0u32;
    for raw_line in unified_diff.lines() {
        if raw_line.starts_with("+++ ") || raw_line.starts_with("--- ") {
            continue;
        }
        if raw_line.starts_with('+') {
            additions = additions.saturating_add(1);
        } else if raw_line.starts_with('-') {
            deletions = deletions.saturating_add(1);
        }
    }
    (additions, deletions)
}

/// Parse a `git diff` unified output string into per-file structured diff lines with dual line numbers.
/// Counts exact `additions` / `deletions` across arbitrarily large files while capping rendered lines per file
/// and sorting handwritten source files ahead of lockfiles & generated bindings.
pub fn parse_unified_diff(unified_diff: &str) -> Vec<DiffFileView> {
    parse_unified_diff_capped(unified_diff, MAX_RENDERED_DIFF_LINES_PER_FILE, true)
}

/// Parse a unified diff with a caller-specified per-file rendered line cap and optional syntax
/// highlighting + word-level intra-line diffing.
/// Unescape a Git C-quoted path token starting with `"` and return `(decoded_path, tail)`.
fn parse_git_c_quoted_token(input: &str) -> Option<(String, &str)> {
    let inner = input.strip_prefix('"')?;
    let bytes = inner.as_bytes();
    let mut out: Vec<u8> = Vec::with_capacity(bytes.len());
    let mut i = 0usize;
    while i < bytes.len() {
        let b = bytes[i];
        if b == b'"' {
            let decoded = String::from_utf8_lossy(&out).into_owned();
            return Some((decoded, &inner[i + 1..]));
        }
        if b == b'\\' && i + 1 < bytes.len() {
            i += 1;
            match bytes[i] {
                b'\\' => out.push(b'\\'),
                b'"' => out.push(b'"'),
                b't' => out.push(b'\t'),
                b'n' => out.push(b'\n'),
                b'r' => out.push(b'\r'),
                b'a' => out.push(0x07),
                b'b' => out.push(0x08),
                b'f' => out.push(0x0c),
                b'v' => out.push(0x0b),
                d0 @ b'0'..=b'7'
                    if i + 2 < bytes.len()
                        && (b'0'..=b'7').contains(&bytes[i + 1])
                        && (b'0'..=b'7').contains(&bytes[i + 2]) =>
                {
                    let val =
                        ((d0 - b'0') << 6) | ((bytes[i + 1] - b'0') << 3) | (bytes[i + 2] - b'0');
                    out.push(val);
                    i += 2;
                }
                other => out.push(other),
            }
        } else {
            out.push(b);
        }
        i += 1;
    }
    None
}

/// Parse the path from a unified diff `--- ` or `+++ ` header line, preserving leading/trailing
/// literal spaces (e.g. `report.txt `), stripping Git's optional `\t<timestamp>` separator on
/// unquoted paths, and decoding Git C-quoted escapes (`"..."`).
fn parse_unified_header_path(after_marker: &str, strip_prefix: &str) -> Option<String> {
    let raw = after_marker.trim_end_matches(['\r', '\n']);
    let decoded = if raw.starts_with('"') {
        let (path, _tail) = parse_git_c_quoted_token(raw)?;
        path
    } else {
        raw.split('\t').next().unwrap_or(raw).to_string()
    };
    if decoded.is_empty() || decoded == "/dev/null" {
        return None;
    }
    let stripped = decoded.strip_prefix(strip_prefix).unwrap_or(&decoded);
    (!stripped.is_empty()).then(|| stripped.to_string())
}

/// Parse the literal path from a Git `rename from`, `rename to`, `copy from`, or `copy to`
/// header line. Git does not prepend `a/` or `b/` and does not append a timestamp tab; if the
/// path contains special bytes Git wraps it in C-quotes (`"..."`).
fn parse_git_rename_copy_path(after_marker: &str) -> Option<String> {
    let raw = after_marker.trim_end_matches(['\r', '\n']);
    if raw.is_empty() {
        return None;
    }
    if raw.starts_with('"')
        && let Some((decoded, tail)) = parse_git_c_quoted_token(raw)
        && tail.is_empty()
    {
        return (!decoded.is_empty()).then_some(decoded);
    }
    Some(raw.to_string())
}

/// Parse the target path from a `diff --git <a_path> <b_path>` header without stripping spaces
/// from filenames (e.g. `diff --git a/report.txt  b/report.txt `).
fn parse_git_diff_header_path(rest: &str) -> String {
    let line = rest.trim_end_matches(['\r', '\n']);
    if line.starts_with('"')
        && let Some((a_tok, after_a)) = parse_git_c_quoted_token(line)
    {
        let b_part = after_a.strip_prefix(' ').unwrap_or(after_a);
        let b_tok = if b_part.starts_with('"') {
            parse_git_c_quoted_token(b_part).map(|(p, _)| p)
        } else {
            (!b_part.is_empty()).then(|| b_part.to_string())
        };
        if let Some(b_raw) = b_tok {
            let clean = b_raw.strip_prefix("b/").unwrap_or(&b_raw);
            if !clean.is_empty() {
                return clean.to_string();
            }
        }
        let clean_a = a_tok.strip_prefix("a/").unwrap_or(&a_tok);
        if !clean_a.is_empty() {
            return clean_a.to_string();
        }
    }
    if let Some(after_a) = line.strip_prefix("a/")
        && after_a.len() >= 3
        && (after_a.len() - 3).is_multiple_of(2)
    {
        let x_len = (after_a.len() - 3) / 2;
        if x_len > 0
            && after_a.is_char_boundary(x_len)
            && after_a.is_char_boundary(x_len + 3)
            && &after_a[x_len..x_len + 3] == " b/"
            && after_a[..x_len] == after_a[x_len + 3..]
        {
            return after_a[..x_len].to_string();
        }
    }
    if line.ends_with('"') {
        for (idx, _) in line.match_indices(" \"") {
            if let Some((b_raw, tail)) = parse_git_c_quoted_token(&line[idx + 1..])
                && tail.is_empty()
            {
                let clean = b_raw.strip_prefix("b/").unwrap_or(&b_raw);
                if !clean.is_empty() {
                    return clean.to_string();
                }
            }
        }
    }
    if let Some((_, after_b)) = line.rsplit_once(" b/")
        && !after_b.is_empty()
    {
        return after_b.to_string();
    }
    line.split_whitespace()
        .last()
        .map(|p| p.strip_prefix("b/").unwrap_or(p).to_string())
        .filter(|p| !p.is_empty())
        .unwrap_or_else(|| "modified".to_string())
}

pub fn parse_unified_diff_capped(
    unified_diff: &str,
    max_lines_per_file: usize,
    highlight: bool,
) -> Vec<DiffFileView> {
    let max_lines = max_lines_per_file.max(1);
    let mut files: Vec<DiffFileView> = Vec::new();
    let mut old_ln: u32 = 0;
    let mut new_ln: u32 = 0;
    let mut in_hunk = false;
    let mut omitted_lines: usize = 0;

    for raw_line in unified_diff.lines() {
        if let Some(rest) = raw_line.strip_prefix("diff --git ") {
            flush_omitted_diff_notice(&mut files, &mut omitted_lines);
            let path = parse_git_diff_header_path(rest);
            files.push(DiffFileView {
                path,
                additions: 0,
                deletions: 0,
                lines: Arc::new(Vec::new()),
            });
            old_ln = 0;
            new_ln = 0;
            in_hunk = false;
            continue;
        }

        if files.is_empty() && !raw_line.trim().is_empty() {
            files.push(DiffFileView {
                path: "Working Tree".to_string(),
                additions: 0,
                deletions: 0,
                lines: Arc::new(Vec::new()),
            });
        }

        let Some(cur_file) = files.last_mut() else {
            continue;
        };

        if !in_hunk {
            if let Some(after_plus) = raw_line.strip_prefix("+++ ") {
                if let Some(parsed) = parse_unified_header_path(after_plus, "b/") {
                    cur_file.path = parsed;
                } else {
                    push_capped_diff_line(
                        cur_file,
                        &mut omitted_lines,
                        DiffLineView::plain(DiffLineKind::Meta, None, None, raw_line.to_string()),
                        max_lines,
                    );
                }
                continue;
            }
            if let Some(after_minus) = raw_line.strip_prefix("--- ") {
                if (cur_file.path == "Working Tree" || cur_file.path == "modified")
                    && let Some(parsed) = parse_unified_header_path(after_minus, "a/")
                {
                    cur_file.path = parsed;
                }
                push_capped_diff_line(
                    cur_file,
                    &mut omitted_lines,
                    DiffLineView::plain(DiffLineKind::Meta, None, None, raw_line.to_string()),
                    max_lines,
                );
                continue;
            }
            if let Some(after_to) = raw_line
                .strip_prefix("rename to ")
                .or_else(|| raw_line.strip_prefix("copy to "))
            {
                if let Some(parsed) = parse_git_rename_copy_path(after_to) {
                    cur_file.path = parsed;
                }
                push_capped_diff_line(
                    cur_file,
                    &mut omitted_lines,
                    DiffLineView::plain(DiffLineKind::Meta, None, None, raw_line.to_string()),
                    max_lines,
                );
                continue;
            }
            if let Some(after_from) = raw_line
                .strip_prefix("rename from ")
                .or_else(|| raw_line.strip_prefix("copy from "))
            {
                if (cur_file.path == "Working Tree" || cur_file.path == "modified")
                    && let Some(parsed) = parse_git_rename_copy_path(after_from)
                {
                    cur_file.path = parsed;
                }
                push_capped_diff_line(
                    cur_file,
                    &mut omitted_lines,
                    DiffLineView::plain(DiffLineKind::Meta, None, None, raw_line.to_string()),
                    max_lines,
                );
                continue;
            }
            if raw_line.starts_with("index ")
                || raw_line.starts_with("new file mode")
                || raw_line.starts_with("deleted file mode")
                || raw_line.starts_with("old mode ")
                || raw_line.starts_with("new mode ")
                || raw_line.starts_with("similarity index ")
                || raw_line.starts_with("dissimilarity index ")
            {
                push_capped_diff_line(
                    cur_file,
                    &mut omitted_lines,
                    DiffLineView::plain(DiffLineKind::Meta, None, None, raw_line.to_string()),
                    max_lines,
                );
                continue;
            }
        }

        if raw_line.starts_with("@@ ") {
            let (o, n) = parse_hunk_header_numbers(raw_line);
            old_ln = o;
            new_ln = n;
            in_hunk = true;
            push_capped_diff_line(
                cur_file,
                &mut omitted_lines,
                DiffLineView::plain(DiffLineKind::HunkHeader, None, None, raw_line.to_string()),
                max_lines,
            );
            continue;
        }

        if let Some(added) = raw_line.strip_prefix('+') {
            cur_file.additions += 1;
            let ln = new_ln;
            new_ln = new_ln.saturating_add(1);
            push_capped_diff_line(
                cur_file,
                &mut omitted_lines,
                DiffLineView::plain(DiffLineKind::Added, None, Some(ln), added.to_string()),
                max_lines,
            );
        } else if let Some(removed) = raw_line.strip_prefix('-') {
            cur_file.deletions += 1;
            let ln = old_ln;
            old_ln = old_ln.saturating_add(1);
            push_capped_diff_line(
                cur_file,
                &mut omitted_lines,
                DiffLineView::plain(DiffLineKind::Removed, Some(ln), None, removed.to_string()),
                max_lines,
            );
        } else {
            let content = raw_line.strip_prefix(' ').unwrap_or(raw_line).to_string();
            let o = if old_ln > 0 { Some(old_ln) } else { None };
            let n = if new_ln > 0 { Some(new_ln) } else { None };
            if old_ln > 0 {
                old_ln = old_ln.saturating_add(1);
            }
            if new_ln > 0 {
                new_ln = new_ln.saturating_add(1);
            }
            push_capped_diff_line(
                cur_file,
                &mut omitted_lines,
                DiffLineView::plain(DiffLineKind::Context, o, n, content),
                max_lines,
            );
        }
    }

    flush_omitted_diff_notice(&mut files, &mut omitted_lines);
    files.sort_by_key(|f| is_generated_or_lockfile_path(&f.path));
    if highlight {
        // Budget eager syntax highlighting across huge multi-file diffs so IPC payloads stay small
        // and parsing stays < 15ms; single-file diffs always highlight in full.
        let mut remaining_highlight_budget: usize = if files.len() <= 1 {
            max_lines
        } else {
            2400.min(max_lines.saturating_mul(files.len()))
        };
        for file in &mut files {
            enrich_diff_file_highlights_and_intraline(file, &mut remaining_highlight_budget);
        }
    }
    files
}

/// Compute a line-by-line diff between two snapshots in pure Rust using `similar`,
/// bounded by an 80ms LCS deadline so multi-MB high-churn snapshots never stall UI workers.
pub fn diff_two_texts(path: &str, old_text: &str, new_text: &str) -> DiffFileView {
    let diff = TextDiff::configure()
        .timeout(std::time::Duration::from_millis(80))
        .diff_lines(old_text, new_text);
    let mut file = DiffFileView {
        path: path.to_string(),
        additions: 0,
        deletions: 0,
        lines: Arc::new(Vec::new()),
    };
    let mut omitted_lines = 0usize;

    for change in diff.iter_all_changes() {
        let content = change
            .value()
            .trim_end_matches(&['\r', '\n'][..])
            .to_string();
        match change.tag() {
            ChangeTag::Equal => push_capped_diff_line(
                &mut file,
                &mut omitted_lines,
                DiffLineView::plain(
                    DiffLineKind::Context,
                    change.old_index().map(|i| (i + 1) as u32),
                    change.new_index().map(|i| (i + 1) as u32),
                    content,
                ),
                MAX_RENDERED_DIFF_LINES_PER_FILE,
            ),
            ChangeTag::Delete => {
                file.deletions += 1;
                push_capped_diff_line(
                    &mut file,
                    &mut omitted_lines,
                    DiffLineView::plain(
                        DiffLineKind::Removed,
                        change.old_index().map(|i| (i + 1) as u32),
                        None,
                        content,
                    ),
                    MAX_RENDERED_DIFF_LINES_PER_FILE,
                );
            }
            ChangeTag::Insert => {
                file.additions += 1;
                push_capped_diff_line(
                    &mut file,
                    &mut omitted_lines,
                    DiffLineView::plain(
                        DiffLineKind::Added,
                        None,
                        change.new_index().map(|i| (i + 1) as u32),
                        content,
                    ),
                    MAX_RENDERED_DIFF_LINES_PER_FILE,
                );
            }
        }
    }

    if omitted_lines > 0 {
        Arc::make_mut(&mut file.lines).push(DiffLineView::plain(
            DiffLineKind::Meta,
            None,
            None,
            format!("… {omitted_lines} more diff lines omitted"),
        ));
    }

    let mut budget = MAX_RENDERED_DIFF_LINES_PER_FILE;
    enrich_diff_file_highlights_and_intraline(&mut file, &mut budget);
    file
}

fn enrich_diff_file_highlights_and_intraline(
    file: &mut DiffFileView,
    remaining_highlight_budget: &mut usize,
) {
    if file.lines.is_empty() || is_generated_or_lockfile_path(&file.path) {
        return;
    }

    // 1. Syntax-highlight code lines via cached syntect pipeline within multi-file budget
    let lang = detect_language_for_path(&file.path);
    if !lang.is_empty() && lang != "text" && *remaining_highlight_budget > 0 {
        let mut code_indices: Vec<usize> = Vec::with_capacity(file.lines.len());
        let estimated_bytes: usize = file
            .lines
            .iter()
            .take(*remaining_highlight_budget)
            .map(|l| l.content.len().saturating_add(1))
            .sum();
        let mut joined = String::with_capacity(estimated_bytes);
        for (idx, line) in file.lines.iter().enumerate() {
            if code_indices.len() >= *remaining_highlight_budget {
                break;
            }
            if matches!(
                line.kind,
                DiffLineKind::Added | DiffLineKind::Removed | DiffLineKind::Context
            ) && line.content.len() <= 600
            {
                code_indices.push(idx);
                joined.push_str(&line.content);
                joined.push('\n');
            }
        }
        if !code_indices.is_empty() {
            let cap = code_indices.len().min(MAX_RENDERED_DIFF_LINES_PER_FILE);
            let highlighted = highlight_code_lines_capped_arc(lang, &joined, cap);
            let lines_mut = Arc::make_mut(&mut file.lines);
            for (line_pos, &line_idx) in code_indices.iter().enumerate() {
                if let Some(hl) = highlighted.get(line_pos) {
                    lines_mut[line_idx].tokens = hl.tokens.clone();
                }
            }
            *remaining_highlight_budget =
                remaining_highlight_budget.saturating_sub(code_indices.len());
        }
    }

    // 2. Word-level intra-line diff for paired Removed/Added batches
    let lines_mut = Arc::make_mut(&mut file.lines);
    let mut i = 0usize;
    let total = lines_mut.len();
    while i < total {
        if lines_mut[i].kind != DiffLineKind::Removed {
            i += 1;
            continue;
        }
        let rem_start = i;
        while i < total && lines_mut[i].kind == DiffLineKind::Removed {
            i += 1;
        }
        let rem_end = i;
        let add_start = i;
        while i < total && lines_mut[i].kind == DiffLineKind::Added {
            i += 1;
        }
        let add_end = i;

        let pair_count = (rem_end - rem_start).min(add_end - add_start).min(32);
        for k in 0..pair_count {
            let old_s = lines_mut[rem_start + k].content.as_str();
            let new_s = lines_mut[add_start + k].content.as_str();
            if old_s.len() > 2048 || new_s.len() > 2048 || old_s == new_s {
                continue;
            }
            let (old_spans, new_spans) = compute_intraline_word_spans(old_s, new_s);
            lines_mut[rem_start + k].inline_changes = old_spans;
            lines_mut[add_start + k].inline_changes = new_spans;
        }
    }
}

fn compute_intraline_word_spans(
    old_line: &str,
    new_line: &str,
) -> (Vec<InlineDiffSpan>, Vec<InlineDiffSpan>) {
    let diff = TextDiff::configure()
        .timeout(std::time::Duration::from_millis(15))
        .diff_words(old_line, new_line);
    let mut old_spans: Vec<InlineDiffSpan> = Vec::new();
    let mut new_spans: Vec<InlineDiffSpan> = Vec::new();
    let mut old_pos = 0usize;
    let mut new_pos = 0usize;

    for change in diff.iter_all_changes() {
        let val = change.value();
        let len_utf16 = if val.is_ascii() {
            val.len()
        } else {
            val.encode_utf16().count()
        };
        match change.tag() {
            ChangeTag::Equal => {
                old_pos += len_utf16;
                new_pos += len_utf16;
            }
            ChangeTag::Delete => {
                if len_utf16 > 0 {
                    if let Some(last) = old_spans.last_mut()
                        && last.end == old_pos
                    {
                        last.end = old_pos + len_utf16;
                    } else {
                        old_spans.push(InlineDiffSpan {
                            start: old_pos,
                            end: old_pos + len_utf16,
                        });
                    }
                    old_pos += len_utf16;
                }
            }
            ChangeTag::Insert => {
                if len_utf16 > 0 {
                    if let Some(last) = new_spans.last_mut()
                        && last.end == new_pos
                    {
                        last.end = new_pos + len_utf16;
                    } else {
                        new_spans.push(InlineDiffSpan {
                            start: new_pos,
                            end: new_pos + len_utf16,
                        });
                    }
                    new_pos += len_utf16;
                }
            }
        }
    }

    (old_spans, new_spans)
}

fn parse_hunk_header_numbers(header: &str) -> (u32, u32) {
    let mut old_start = 1u32;
    let mut new_start = 1u32;
    for token in header.split_whitespace() {
        if let Some(old_spec) = token.strip_prefix('-') {
            if let Some(num_str) = old_spec.split(',').next()
                && let Ok(n) = num_str.parse::<u32>()
            {
                old_start = n;
            }
        } else if let Some(new_spec) = token.strip_prefix('+')
            && let Some(num_str) = new_spec.split(',').next()
            && let Ok(n) = num_str.parse::<u32>()
        {
            new_start = n;
        }
    }
    (old_start, new_start)
}
