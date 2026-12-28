//! Pure-Rust Workbench Kernels (Git Branch Validation, Unified Diff Single-Hunk Patch Builder,
//! `BOARD.md` Structured Parser, and Daemon-Parity Cron Validator & Humanizer).
//!
//! Shared across Desktop (Tauri), macOS/iOS (Swift / UniFFI), Android (Kotlin / UniFFI),
//! and HarmonyOS (ArkTS / N-API) so zero UI layer duplicates Git, Board, or Cron parsing logic.

use serde::{Deserialize, Serialize};

use crate::render::{DiffFileView, DiffLineKind, DiffLineView};

pub const NO_NEWLINE_MARKER: &str = "\\ No newline at end of file";
const MAX_BRANCH_NAME_BYTES: usize = 256;
const MAX_PATCH_REL_PATH_BYTES: usize = 4096;
const MIN_EVERY_INTERVAL_SECS: u64 = 30;
const MAX_EVERY_INTERVAL_SECS: u64 = 7 * 86_400;

// ============================================================================
// 1. Git Branch Name Validation
// ============================================================================

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GitBranchValidationView {
    pub valid: bool,
    pub normalized: Option<String>,
    pub error: Option<String>,
}

/// Validates a Git branch name using full `git check-ref-format --branch` semantics plus
/// Orbit daemon's strict branch safety rules (zero process spawning required).
pub fn validate_git_branch_name(raw: &str) -> Result<String, String> {
    if raw.contains('\0') {
        return Err("branch name contains invalid NUL byte".to_string());
    }
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err("branch name cannot be empty".to_string());
    }
    if trimmed.len() > MAX_BRANCH_NAME_BYTES {
        return Err(format!(
            "branch name exceeds maximum length ({MAX_BRANCH_NAME_BYTES} bytes)"
        ));
    }
    if trimmed
        .chars()
        .any(|c| c == '\0' || c.is_control() || c.is_whitespace())
    {
        return Err("branch name contains invalid whitespace or control characters".to_string());
    }
    if trimmed == "@" || trimmed == "HEAD" {
        return Err(format!("`{trimmed}` is a reserved Git ref name"));
    }
    if trimmed.starts_with('-')
        || trimmed.starts_with('+')
        || trimmed.starts_with(':')
        || trimmed.starts_with('/')
        || trimmed.starts_with('.')
        || trimmed.ends_with('/')
        || trimmed.ends_with('.')
    {
        return Err(format!("`{trimmed}` is not a valid branch name"));
    }
    if trimmed.contains("..") || trimmed.contains("//") || trimmed.contains("@{") {
        return Err(format!(
            "`{trimmed}` contains a disallowed Git ref sequence"
        ));
    }
    if trimmed
        .chars()
        .any(|c| matches!(c, '~' | '^' | ':' | '?' | '*' | '[' | '\\'))
    {
        return Err(format!(
            "`{trimmed}` contains a disallowed Git ref character"
        ));
    }
    for segment in trimmed.split('/') {
        if segment.is_empty() || segment.starts_with('.') || segment.ends_with(".lock") {
            return Err(format!(
                "`{trimmed}` contains an invalid path component `{segment}`"
            ));
        }
    }
    Ok(trimmed.to_string())
}

pub fn check_git_branch_name(raw: &str) -> GitBranchValidationView {
    match validate_git_branch_name(raw) {
        Ok(normalized) => GitBranchValidationView {
            valid: true,
            normalized: Some(normalized),
            error: None,
        },
        Err(error) => GitBranchValidationView {
            valid: false,
            normalized: None,
            error: Some(error),
        },
    }
}

// ============================================================================
// 2. Unified Diff Hunk Extraction, Single-Hunk Patch Builder & PR Title
// ============================================================================

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ParsedHunkHeaderView {
    pub old_start: u32,
    pub old_count: u32,
    pub new_start: u32,
    pub new_count: u32,
    pub section_heading: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DiffHunkInput {
    #[serde(default)]
    pub header: Option<String>,
    #[serde(default)]
    pub old_start: Option<u32>,
    #[serde(default)]
    pub old_count: Option<u32>,
    #[serde(default)]
    pub new_start: Option<u32>,
    #[serde(default)]
    pub new_count: Option<u32>,
    #[serde(default)]
    pub section_heading: Option<String>,
    pub lines: Vec<DiffLineView>,
    #[serde(default)]
    pub is_new_file: bool,
    #[serde(default)]
    pub is_deleted_file: bool,
    #[serde(default)]
    pub truncated: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct IndexedDiffHunkView {
    pub hunk_index: u32,
    pub header_line_index: u32,
    pub header: String,
    pub old_start: u32,
    pub old_count: u32,
    pub new_start: u32,
    pub new_count: u32,
    pub section_heading: Option<String>,
    pub lines: Vec<DiffLineView>,
    pub is_new_file: bool,
    pub is_deleted_file: bool,
    pub truncated: bool,
}

fn take_ascii_digits(input: &str) -> Option<(u32, &str)> {
    let end = input.bytes().take_while(|b| b.is_ascii_digit()).count();
    if end == 0 {
        return None;
    }
    let val = input[..end].parse::<u32>().ok()?;
    Some((val, &input[end..]))
}

/// Parses a standard unified diff hunk header (`@@ -oldStart[,oldCount] +newStart[,newCount] @@[ heading]`).
pub fn parse_hunk_header(header: &str) -> Option<ParsedHunkHeaderView> {
    let clean = header.strip_suffix('\r').unwrap_or(header);
    let rest = clean.strip_prefix("@@ -")?;
    let (old_start, rest) = take_ascii_digits(rest)?;
    let (old_count, rest) = if let Some(after_comma) = rest.strip_prefix(',') {
        take_ascii_digits(after_comma)?
    } else {
        (1, rest)
    };
    let rest = rest.strip_prefix(" +")?;
    let (new_start, rest) = take_ascii_digits(rest)?;
    let (new_count, rest) = if let Some(after_comma) = rest.strip_prefix(',') {
        take_ascii_digits(after_comma)?
    } else {
        (1, rest)
    };
    let section_heading = rest.strip_prefix(" @@")?;
    if section_heading.contains(['\n', '\r', '\0']) {
        return None;
    }
    Some(ParsedHunkHeaderView {
        old_start,
        old_count,
        new_start,
        new_count,
        section_heading: section_heading.to_string(),
    })
}

fn has_windows_drive_prefix(path: &str) -> bool {
    let bytes = path.as_bytes();
    bytes.len() >= 2 && bytes[0].is_ascii_alphabetic() && bytes[1] == b':'
}

/// Validates and normalizes a repository-relative file path to match Orbit daemon's
/// strict unified diff validator (`validate_git_rel_path`).
/// Preserves literal spaces inside filenames (never calls `.trim()`).
pub fn normalize_and_validate_patch_path(file_path: &str) -> Result<String, String> {
    if file_path.is_empty() {
        return Err("Invalid patch path: path cannot be empty".to_string());
    }
    if file_path.len() > MAX_PATCH_REL_PATH_BYTES {
        return Err("Invalid patch path: path exceeds maximum length".to_string());
    }
    if file_path.chars().any(|c| c == '\0' || c.is_control()) {
        return Err("Invalid patch path: path contains NUL or control characters".to_string());
    }
    if file_path.contains('\\') {
        return Err("Invalid patch path: path must use forward slashes (`/`)".to_string());
    }
    if file_path.starts_with('"') || file_path.ends_with('"') {
        return Err("Invalid patch path: quoted diff paths are not supported".to_string());
    }
    if file_path.starts_with('-') {
        return Err("Invalid patch path: path must not start with `-`".to_string());
    }
    if file_path.starts_with('/')
        || file_path == "~"
        || file_path.starts_with("~/")
        || has_windows_drive_prefix(file_path)
    {
        return Err(
            "Invalid patch path: absolute or home-prefixed paths are not allowed".to_string(),
        );
    }

    let mut segments: Vec<&str> = Vec::new();
    for seg in file_path.split('/') {
        if seg.is_empty() || seg == "." {
            continue;
        }
        if seg == ".." {
            return Err("Invalid patch path: path traversal (`..`) is not allowed".to_string());
        }
        if seg.eq_ignore_ascii_case(".git") {
            return Err("Invalid patch path: modifying `.git` internals is forbidden".to_string());
        }
        segments.push(seg);
    }

    if segments.is_empty() {
        return Err(
            "Invalid patch path: path must target a file inside the repository".to_string(),
        );
    }

    let normalized = segments.join("/");
    if normalized.starts_with('-') {
        return Err("Invalid patch path: normalized path must not start with `-`".to_string());
    }
    if normalized.starts_with('"') || normalized.ends_with('"') {
        return Err("Invalid patch path: quoted diff paths are not supported".to_string());
    }
    if normalized == "~" || normalized.starts_with("~/") || has_windows_drive_prefix(&normalized) {
        return Err(
            "Invalid patch path: normalized absolute or home-prefixed paths are not allowed"
                .to_string(),
        );
    }
    Ok(normalized)
}

fn is_no_newline_line(line: &DiffLineView) -> bool {
    if !matches!(line.kind, DiffLineKind::Context | DiffLineKind::Meta) {
        return false;
    }
    let clean = line.content.strip_suffix('\r').unwrap_or(&line.content);
    clean == NO_NEWLINE_MARKER
}

fn sanitize_hunk_line_content(raw: &str) -> Result<&str, String> {
    let clean = raw.strip_suffix('\r').unwrap_or(raw);
    if clean.contains('\0') || clean.contains('\n') || clean.contains('\r') {
        return Err(
            "Invalid hunk line: embedded newline or NUL character is not allowed".to_string(),
        );
    }
    Ok(clean)
}

/// Builds a strict, self-contained single-hunk unified diff patch compatible with Orbit daemon's
/// per-section validator (`validate_hunk_patch`) and `git apply --unidiff-zero`.
pub fn build_single_hunk_patch(file_path: &str, hunk: &DiffHunkInput) -> Result<String, String> {
    let normalized_path = normalize_and_validate_patch_path(file_path)?;

    if hunk.truncated {
        return Err("Cannot build patch for a truncated hunk preview".to_string());
    }
    if hunk.is_new_file && hunk.is_deleted_file {
        return Err("Invalid hunk: file cannot be both newly added and deleted".to_string());
    }
    if hunk.lines.is_empty() {
        return Err("Cannot build patch from an empty hunk".to_string());
    }

    let parsed_header = hunk.header.as_deref().and_then(parse_hunk_header);

    let mut body_lines: Vec<String> = Vec::with_capacity(hunk.lines.len());
    let mut computed_old_count: u32 = 0;
    let mut computed_new_count: u32 = 0;
    let mut change_count: u32 = 0;
    let mut has_body_line = false;
    let mut first_old_line: Option<u32> = None;
    let mut first_new_line: Option<u32> = None;

    for line in &hunk.lines {
        if is_no_newline_line(line) {
            if has_body_line {
                body_lines.push(NO_NEWLINE_MARKER.to_string());
            }
            continue;
        }
        match line.kind {
            DiffLineKind::Meta | DiffLineKind::HunkHeader => continue,
            DiffLineKind::Context => {
                let content = sanitize_hunk_line_content(&line.content)?;
                if first_old_line.is_none() {
                    first_old_line = line.old_line;
                }
                if first_new_line.is_none() {
                    first_new_line = line.new_line;
                }
                body_lines.push(format!(" {content}"));
                computed_old_count = computed_old_count.saturating_add(1);
                computed_new_count = computed_new_count.saturating_add(1);
                has_body_line = true;
            }
            DiffLineKind::Removed => {
                let content = sanitize_hunk_line_content(&line.content)?;
                if first_old_line.is_none() {
                    first_old_line = line.old_line;
                }
                body_lines.push(format!("-{content}"));
                computed_old_count = computed_old_count.saturating_add(1);
                change_count = change_count.saturating_add(1);
                has_body_line = true;
            }
            DiffLineKind::Added => {
                let content = sanitize_hunk_line_content(&line.content)?;
                if first_new_line.is_none() {
                    first_new_line = line.new_line;
                }
                body_lines.push(format!("+{content}"));
                computed_new_count = computed_new_count.saturating_add(1);
                change_count = change_count.saturating_add(1);
                has_body_line = true;
            }
        }
    }

    if computed_old_count == 0 && computed_new_count == 0 {
        return Err("Cannot build patch from an empty hunk".to_string());
    }
    if change_count == 0 {
        return Err("Cannot build patch from a hunk with no additions or deletions".to_string());
    }

    let resolved_old_start = hunk
        .old_start
        .or_else(|| parsed_header.as_ref().map(|h| h.old_start))
        .or(first_old_line)
        .unwrap_or(if computed_old_count == 0 { 0 } else { 1 });

    let resolved_new_start = hunk
        .new_start
        .or_else(|| parsed_header.as_ref().map(|h| h.new_start))
        .or(first_new_line)
        .unwrap_or(if computed_new_count == 0 { 0 } else { 1 });

    let old_start = if hunk.is_new_file && computed_old_count == 0 {
        0
    } else {
        resolved_old_start
    };
    let new_start = if hunk.is_deleted_file && computed_new_count == 0 {
        0
    } else {
        resolved_new_start
    };

    let raw_heading = hunk
        .section_heading
        .as_deref()
        .or_else(|| parsed_header.as_ref().map(|h| h.section_heading.as_str()))
        .unwrap_or("");
    let mut collapsed_heading = String::with_capacity(raw_heading.len());
    let mut prev_bad = false;
    for ch in raw_heading.chars() {
        if matches!(ch, '\0' | '\r' | '\n') {
            if !prev_bad {
                collapsed_heading.push(' ');
                prev_bad = true;
            }
        } else {
            collapsed_heading.push(ch);
            prev_bad = false;
        }
    }
    let clean_heading = collapsed_heading.trim_end();
    let heading_suffix = if clean_heading.is_empty() {
        String::new()
    } else if clean_heading.starts_with(' ') {
        clean_heading.to_string()
    } else {
        format!(" {clean_heading}")
    };

    let diff_git_header = format!("diff --git a/{normalized_path} b/{normalized_path}");
    let minus_header = if hunk.is_new_file {
        "--- /dev/null".to_string()
    } else {
        format!("--- a/{normalized_path}")
    };
    let plus_header = if hunk.is_deleted_file {
        "+++ /dev/null".to_string()
    } else {
        format!("+++ b/{normalized_path}")
    };
    let hunk_header = format!(
        "@@ -{old_start},{computed_old_count} +{new_start},{computed_new_count} @@{heading_suffix}"
    );

    Ok(format!(
        "{diff_git_header}\n{minus_header}\n{plus_header}\n{hunk_header}\n{}\n",
        body_lines.join("\n")
    ))
}

/// Extracts structured, indexed hunks from a `DiffFileView` produced by `parse_unified_diff`.
pub fn extract_file_hunks(file: &DiffFileView) -> Vec<IndexedDiffHunkView> {
    struct ActiveHunk {
        hunk_index: u32,
        header_line_index: u32,
        header: String,
        parsed: ParsedHunkHeaderView,
        lines: Vec<DiffLineView>,
        body_old_count: u32,
        body_new_count: u32,
    }

    let mut hunks: Vec<IndexedDiffHunkView> = Vec::new();
    let mut is_new_file = false;
    let mut is_deleted_file = false;
    let mut seen_first_hunk = false;
    let mut active: Option<ActiveHunk> = None;

    let flush = |active: &mut Option<ActiveHunk>,
                 hunks: &mut Vec<IndexedDiffHunkView>,
                 is_new_file: bool,
                 is_deleted_file: bool| {
        if let Some(a) = active.take() {
            let truncated =
                a.body_old_count != a.parsed.old_count || a.body_new_count != a.parsed.new_count;
            hunks.push(IndexedDiffHunkView {
                hunk_index: a.hunk_index,
                header_line_index: a.header_line_index,
                header: a.header,
                old_start: a.parsed.old_start,
                old_count: a.parsed.old_count,
                new_start: a.parsed.new_start,
                new_count: a.parsed.new_count,
                section_heading: (!a.parsed.section_heading.is_empty())
                    .then_some(a.parsed.section_heading),
                lines: a.lines,
                is_new_file,
                is_deleted_file,
                truncated,
            });
        }
    };

    for (idx, line) in file.lines.iter().enumerate() {
        if !seen_first_hunk && line.kind != DiffLineKind::HunkHeader {
            let clean = line.content.strip_suffix('\r').unwrap_or(&line.content);
            if line.kind == DiffLineKind::Meta {
                if clean == "--- /dev/null"
                    || clean.starts_with("--- /dev/null\t")
                    || clean.starts_with("new file mode ")
                {
                    is_new_file = true;
                } else if clean == "+++ /dev/null"
                    || clean.starts_with("+++ /dev/null\t")
                    || clean.starts_with("deleted file mode ")
                {
                    is_deleted_file = true;
                }
            } else if line.kind == DiffLineKind::Added && clean == "++ /dev/null" {
                // Legacy fallback if a serialized diff classified `+++ /dev/null` as an added line
                is_deleted_file = true;
            }
            continue;
        }

        if line.kind == DiffLineKind::HunkHeader {
            seen_first_hunk = true;
            flush(&mut active, &mut hunks, is_new_file, is_deleted_file);
            let Some(parsed) = parse_hunk_header(&line.content) else {
                continue;
            };
            active = Some(ActiveHunk {
                hunk_index: u32::try_from(hunks.len()).unwrap_or(u32::MAX),
                header_line_index: u32::try_from(idx).unwrap_or(u32::MAX),
                header: line.content.clone(),
                parsed,
                lines: Vec::new(),
                body_old_count: 0,
                body_new_count: 0,
            });
            continue;
        }

        let Some(ref mut cur) = active else {
            continue;
        };

        if is_no_newline_line(line) {
            cur.lines.push(line.clone());
            continue;
        }
        if line.kind == DiffLineKind::Meta {
            continue;
        }
        cur.lines.push(line.clone());
        match line.kind {
            DiffLineKind::Context => {
                cur.body_old_count = cur.body_old_count.saturating_add(1);
                cur.body_new_count = cur.body_new_count.saturating_add(1);
            }
            DiffLineKind::Removed => {
                cur.body_old_count = cur.body_old_count.saturating_add(1);
            }
            DiffLineKind::Added => {
                cur.body_new_count = cur.body_new_count.saturating_add(1);
            }
            DiffLineKind::Meta | DiffLineKind::HunkHeader => {}
        }
    }

    flush(&mut active, &mut hunks, is_new_file, is_deleted_file);
    hunks
}

/// Derives a clean default Pull Request title from either the latest commit summary
/// or the active Git branch name.
pub fn derive_default_pr_title(branch: Option<&str>, last_commit_summary: Option<&str>) -> String {
    if let Some(summary) = last_commit_summary.map(str::trim).filter(|s| !s.is_empty()) {
        let first_line = summary.split(['\r', '\n']).next().unwrap_or("").trim();
        if !first_line.is_empty() {
            return first_line.to_string();
        }
    }
    let Some(raw_branch) = branch.map(str::trim).filter(|s| !s.is_empty()) else {
        return String::new();
    };
    if matches!(
        raw_branch.to_ascii_lowercase().as_str(),
        "main" | "master" | "head" | "develop"
    ) {
        return String::new();
    }
    let leaf = raw_branch
        .rsplit_once('/')
        .map(|(_, tail)| tail)
        .unwrap_or(raw_branch);
    let mut cleaned = String::with_capacity(leaf.len());
    let mut prev_space = false;
    for ch in leaf.chars() {
        if ch == '-' || ch == '_' || ch.is_whitespace() {
            if !prev_space && !cleaned.is_empty() {
                cleaned.push(' ');
                prev_space = true;
            }
        } else {
            cleaned.push(ch);
            prev_space = false;
        }
    }
    let trimmed = cleaned.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    let mut chars = trimmed.chars();
    let Some(first) = chars.next() else {
        return String::new();
    };
    let mut out = String::with_capacity(trimmed.len());
    for upper in first.to_uppercase() {
        out.push(upper);
    }
    out.push_str(chars.as_str());
    out
}

// ============================================================================
// 3. `BOARD.md` Structured Parser
// ============================================================================

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum BoardSectionKind {
    Decisions,
    Tasks,
    Findings,
    Custom,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ParsedBoardSectionView {
    pub key: String,
    pub raw_heading: String,
    pub display_title: String,
    pub kind: BoardSectionKind,
    pub markdown: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ParsedWorkspaceBoardView {
    pub extracted_goal: Option<String>,
    pub sections: Vec<ParsedBoardSectionView>,
    pub open_task_count: u32,
    pub done_task_count: u32,
    pub is_empty_or_boilerplate: bool,
}

fn strip_leading_bullet(s: &str) -> &str {
    let trimmed = s.trim();
    for bullet in ['-', '*', '•'] {
        if let Some(rest) = trimmed.strip_prefix(bullet)
            && rest.starts_with(char::is_whitespace)
        {
            return rest.trim();
        }
    }
    trimmed
}

fn is_board_boilerplate_line(line: &str) -> bool {
    let cleaned = strip_leading_bullet(line);
    if cleaned.is_empty() {
        return false;
    }
    let lower = cleaned.to_ascii_lowercase();
    lower.starts_with("(record shared apis")
        || lower.starts_with("(track peer ownership")
        || lower.starts_with("(record review findings")
        || lower == "coordinate peers in this mission workspace"
        || lower == "coordinate peers in this mission workspace."
}

fn classify_board_section_heading(heading: &str) -> (BoardSectionKind, String) {
    let trimmed = heading.trim();
    let lower = trimmed.to_lowercase();
    if lower.contains("decision")
        || lower.contains("contract")
        || lower.contains("决策")
        || lower.contains("约定")
    {
        return (
            BoardSectionKind::Decisions,
            "Decisions & Contracts".to_string(),
        );
    }
    if lower.contains("task")
        || lower.contains("todo")
        || lower.contains("任务")
        || lower.contains("分工")
    {
        return (BoardSectionKind::Tasks, "Tasks".to_string());
    }
    if lower.contains("finding")
        || lower.contains("result")
        || lower.contains("progress")
        || lower.contains("结论")
        || lower.contains("进展")
    {
        return (
            BoardSectionKind::Findings,
            "Findings & Progress".to_string(),
        );
    }
    (BoardSectionKind::Custom, trimmed.to_string())
}

fn detect_board_opening_fence(line: &str) -> Option<(char, usize)> {
    let leading_spaces = line.bytes().take_while(|&b| b == b' ').count();
    if leading_spaces > 3 {
        return None;
    }
    let rest = &line[leading_spaces..];
    let fence_ch = if rest.starts_with('`') {
        '`'
    } else if rest.starts_with('~') {
        '~'
    } else {
        return None;
    };
    let run = rest.bytes().take_while(|&b| b == fence_ch as u8).count();
    if run < 3 {
        return None;
    }
    let info = &rest[run..];
    if fence_ch == '`' && info.contains('`') {
        // CommonMark §4.5: backtick fence info strings cannot contain backticks
        return None;
    }
    Some((fence_ch, run))
}

fn is_board_closing_fence(line: &str, fence_ch: char, fence_len: usize) -> bool {
    let leading_spaces = line.bytes().take_while(|&b| b == b' ').count();
    if leading_spaces > 3 {
        return false;
    }
    let rest = &line[leading_spaces..];
    let run = rest.bytes().take_while(|&b| b == fence_ch as u8).count();
    run >= fence_len && rest[run..].bytes().all(|b| b == b' ' || b == b'\t')
}

fn count_markdown_checklist_items(markdown: &str) -> (u32, u32) {
    let mut open: u32 = 0;
    let mut done: u32 = 0;
    let mut active_fence: Option<(char, usize)> = None;

    for raw_line in markdown.lines() {
        let clean_line = raw_line.strip_suffix('\r').unwrap_or(raw_line);
        if let Some((fence_ch, fence_len)) = active_fence {
            if is_board_closing_fence(clean_line, fence_ch, fence_len) {
                active_fence = None;
            }
            continue;
        }
        if let Some(fence) = detect_board_opening_fence(clean_line) {
            active_fence = Some(fence);
            continue;
        }
        let trimmed = clean_line.trim_start();
        let Some(after_bullet) = trimmed
            .strip_prefix('-')
            .or_else(|| trimmed.strip_prefix('*'))
            .or_else(|| trimmed.strip_prefix('+'))
            .and_then(|rest| rest.strip_prefix(' ').or_else(|| rest.strip_prefix('\t')))
        else {
            continue;
        };
        let check = after_bullet.trim_start();
        if check == "[ ]" || check.starts_with("[ ] ") || check.starts_with("[ ]\t") {
            open = open.saturating_add(1);
        } else if check == "[x]"
            || check == "[X]"
            || check.starts_with("[x] ")
            || check.starts_with("[X] ")
            || check.starts_with("[x]\t")
            || check.starts_with("[X]\t")
        {
            done = done.saturating_add(1);
        }
    }

    (open, done)
}

/// Parses a Mission Workspace `BOARD.md` document into structured goal, sections, and checklist counts.
pub fn parse_board_markdown(raw: &str) -> ParsedWorkspaceBoardView {
    struct RawSection<'a> {
        heading: String,
        lines: Vec<&'a str>,
    }

    let mut extracted_goal: Option<String> = None;
    let mut raw_sections: Vec<RawSection<'_>> = Vec::new();
    let mut current: Option<RawSection<'_>> = None;
    let mut active_fence: Option<(char, usize)> = None;

    for line in raw.split('\n').map(|l| l.strip_suffix('\r').unwrap_or(l)) {
        let trimmed = line.trim();
        if let Some((fence_ch, fence_len)) = active_fence {
            if let Some(sec) = &mut current {
                sec.lines.push(line);
            }
            if is_board_closing_fence(line, fence_ch, fence_len) {
                active_fence = None;
            }
            continue;
        }
        if let Some(fence) = detect_board_opening_fence(line) {
            active_fence = Some(fence);
            match &mut current {
                None => {
                    current = Some(RawSection {
                        heading: "Notes".to_string(),
                        lines: vec![line],
                    });
                }
                Some(sec) => sec.lines.push(line),
            }
            continue;
        }
        if trimmed.starts_with("# ") && !trimmed.starts_with("## ") {
            // Skip redundant H1 workspace title (already rendered in header)
            continue;
        }
        if let Some(heading_rest) = trimmed.strip_prefix("## ") {
            if let Some(prev) = current.take() {
                raw_sections.push(prev);
            }
            current = Some(RawSection {
                heading: heading_rest.trim().to_string(),
                lines: Vec::new(),
            });
            continue;
        }
        match &mut current {
            None => {
                if !trimmed.is_empty() {
                    current = Some(RawSection {
                        heading: "Notes".to_string(),
                        lines: vec![line],
                    });
                }
            }
            Some(sec) => sec.lines.push(line),
        }
    }
    if let Some(last) = current.take() {
        raw_sections.push(last);
    }

    let mut sections: Vec<ParsedBoardSectionView> = Vec::new();
    let mut open_task_count: u32 = 0;
    let mut done_task_count: u32 = 0;

    for sec in raw_sections {
        let kept_lines: Vec<&str> = sec
            .lines
            .into_iter()
            .filter(|l| !is_board_boilerplate_line(l))
            .collect();
        let body = kept_lines.join("\n").trim().to_string();
        if body.is_empty() {
            continue;
        }

        let lower_heading = sec.heading.to_lowercase();
        if matches!(lower_heading.as_str(), "goal" | "目标" | "mission goal") {
            let goal = strip_leading_bullet(&body);
            if !goal.is_empty() {
                extracted_goal = Some(goal.to_string());
            }
            continue;
        }

        let (open, done) = count_markdown_checklist_items(&body);
        open_task_count = open_task_count.saturating_add(open);
        done_task_count = done_task_count.saturating_add(done);

        let (kind, display_title) = classify_board_section_heading(&sec.heading);
        let key = format!("{}-{}", sec.heading, sections.len());
        sections.push(ParsedBoardSectionView {
            key,
            raw_heading: sec.heading,
            display_title,
            kind,
            markdown: body,
        });
    }

    let is_empty_or_boilerplate = extracted_goal.is_none() && sections.is_empty();
    ParsedWorkspaceBoardView {
        extracted_goal,
        sections,
        open_task_count,
        done_task_count,
        is_empty_or_boilerplate,
    }
}

// ============================================================================
// 4. Daemon-Parity Cron Validator & Humanizer
// ============================================================================

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CronExprKind {
    Cron5,
    EveryInterval,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CronValidationView {
    pub valid: bool,
    pub normalized: Option<String>,
    pub kind: Option<CronExprKind>,
    pub description: Option<String>,
    pub error: Option<String>,
}

fn parse_ascii_u64(raw: &str) -> Result<u64, String> {
    if raw.is_empty() || !raw.bytes().all(|b| b.is_ascii_digit()) {
        return Err(format!("invalid numeric value `{raw}`"));
    }
    raw.parse::<u64>()
        .map_err(|_| format!("numeric value overflow `{raw}`"))
}

fn parse_interval_duration_secs(raw: &str) -> Result<u64, String> {
    let trimmed = raw.trim().to_ascii_lowercase();
    if trimmed.is_empty() {
        return Err("interval duration cannot be empty".to_string());
    }
    let mut total_secs: u64 = 0;
    let mut num_buf = String::new();
    let mut saw_unit = false;
    for ch in trimmed.chars() {
        if ch.is_ascii_whitespace() {
            continue;
        }
        if ch.is_ascii_digit() {
            num_buf.push(ch);
            continue;
        }
        if num_buf.is_empty() {
            return Err(format!("invalid interval duration `{raw}`"));
        }
        let value: u64 = num_buf
            .parse()
            .map_err(|_| format!("invalid interval number in `{raw}`"))?;
        num_buf.clear();
        let mult = match ch {
            's' => 1u64,
            'm' => 60u64,
            'h' => 3600u64,
            'd' => 86_400u64,
            _ => {
                return Err(format!(
                    "unsupported duration unit `{ch}` in `{raw}` (use s, m, h, or d)"
                ));
            }
        };
        let chunk = value
            .checked_mul(mult)
            .ok_or_else(|| format!("interval overflow in `{raw}`"))?;
        total_secs = total_secs
            .checked_add(chunk)
            .ok_or_else(|| format!("interval overflow in `{raw}`"))?;
        saw_unit = true;
    }
    if !num_buf.is_empty() || !saw_unit {
        return Err(format!(
            "interval duration `{raw}` must specify a unit (e.g. `30s`, `5m`, `2h`)"
        ));
    }
    if !(MIN_EVERY_INTERVAL_SECS..=MAX_EVERY_INTERVAL_SECS).contains(&total_secs) {
        return Err(format!(
            "interval duration `{raw}` ({total_secs}s) must be between {MIN_EVERY_INTERVAL_SECS}s and {MAX_EVERY_INTERVAL_SECS}s (7d)"
        ));
    }
    Ok(total_secs)
}

fn validate_cron_field(field: &str, min: u64, max: u64) -> Result<(), String> {
    for part in field.split(',') {
        let trimmed = part.trim();
        if trimmed.is_empty() {
            return Err(format!("empty cron list element in `{field}`"));
        }
        let (range_part, _step) = if let Some((lhs, rhs)) = trimmed.split_once('/') {
            let s = parse_ascii_u64(rhs)
                .map_err(|_| format!("invalid cron step `{rhs}` in `{field}`"))?;
            if s == 0 || s > u32::MAX as u64 {
                return Err(format!(
                    "cron step `{rhs}` out of bounds (1..={}) in `{field}`",
                    u32::MAX
                ));
            }
            (lhs, s)
        } else {
            (trimmed, 1)
        };

        if range_part == "*" {
            continue;
        }
        if let Some((a_s, b_s)) = range_part.split_once('-') {
            let a =
                parse_ascii_u64(a_s).map_err(|_| format!("invalid cron range start `{a_s}`"))?;
            let b = parse_ascii_u64(b_s).map_err(|_| format!("invalid cron range end `{b_s}`"))?;
            if a < min || b > max || a > b {
                return Err(format!(
                    "cron range `{a}-{b}` out of bounds ({min}..={max})"
                ));
            }
        } else {
            let v = parse_ascii_u64(range_part)
                .map_err(|_| format!("invalid cron value `{range_part}`"))?;
            if v < min || v > max {
                return Err(format!("cron value `{v}` out of bounds ({min}..={max})"));
            }
        }
    }
    Ok(())
}

fn normalize_and_validate_cron(raw: &str) -> Result<(String, CronExprKind), String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err("cron expression cannot be empty".to_string());
    }
    let lower = trimmed.to_ascii_lowercase();
    if let Some(rest) = lower.strip_prefix("@every ") {
        let secs = parse_interval_duration_secs(rest)?;
        return Ok((format!("@every {secs}s"), CronExprKind::EveryInterval));
    }
    if let Some(num) = lower.strip_suffix('s').or_else(|| lower.strip_suffix('d'))
        && !num.is_empty()
        && num.bytes().all(|b| b.is_ascii_digit())
    {
        let secs = parse_interval_duration_secs(&lower)?;
        return Ok((format!("@every {secs}s"), CronExprKind::EveryInterval));
    }

    let compiled = match lower.as_str() {
        "@hourly" | "hourly" => "0 * * * *".to_string(),
        "@daily" | "daily" => "0 9 * * *".to_string(),
        "@weekdays" | "weekdays" => "0 9 * * 1-5".to_string(),
        "@weekly" | "weekly" => "0 9 * * 1".to_string(),
        _ if lower.starts_with("daily ") || lower.starts_with("weekdays ") => {
            let (prefix, dow) = if lower.starts_with("weekdays ") {
                ("weekdays ", "1-5")
            } else {
                ("daily ", "*")
            };
            let hm = lower.trim_start_matches(prefix).trim();
            let (h_s, m_s) = hm
                .split_once(':')
                .ok_or_else(|| format!("expected `{prefix}HH:MM`, got `{raw}`"))?;
            let h = parse_ascii_u64(h_s).map_err(|_| format!("invalid hour in `{raw}`"))?;
            let m = parse_ascii_u64(m_s).map_err(|_| format!("invalid minute in `{raw}`"))?;
            if h > 23 || m > 59 {
                return Err(format!("hour/minute out of range in `{raw}`"));
            }
            format!("{m} {h} * * {dow}")
        }
        _ if lower
            .strip_suffix('m')
            .is_some_and(|n| !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit())) =>
        {
            let num = lower.strip_suffix('m').unwrap_or("");
            let mins = parse_ascii_u64(num)?;
            if mins == 0 || mins > 59 {
                return Err(format!(
                    "minute preset must be between 1m and 59m, got `{raw}`"
                ));
            }
            if mins == 1 {
                "* * * * *".to_string()
            } else {
                format!("*/{mins} * * * *")
            }
        }
        _ if lower
            .strip_suffix('h')
            .is_some_and(|n| !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit())) =>
        {
            let num = lower.strip_suffix('h').unwrap_or("");
            let hrs = parse_ascii_u64(num)?;
            if hrs == 0 || hrs > 23 {
                return Err(format!(
                    "hour preset must be between 1h and 23h, got `{raw}`"
                ));
            }
            if hrs == 1 {
                "0 * * * *".to_string()
            } else {
                format!("0 */{hrs} * * *")
            }
        }
        _ => trimmed.to_string(),
    };

    let fields: Vec<&str> = compiled.split_whitespace().collect();
    if fields.len() != 5 {
        return Err(format!(
            "cron expression must have 5 fields (minute hour dom month dow) or `@every <duration>`, got `{raw}`"
        ));
    }
    validate_cron_field(fields[0], 0, 59)?;
    validate_cron_field(fields[1], 0, 23)?;
    validate_cron_field(fields[2], 1, 31)?;
    validate_cron_field(fields[3], 1, 12)?;
    validate_cron_field(fields[4], 0, 7)?;

    Ok((fields.join(" "), CronExprKind::Cron5))
}

fn format_every_interval_description(total_secs: u64) -> String {
    let mut rem = total_secs;
    let days = rem / 86_400;
    rem %= 86_400;
    let hours = rem / 3_600;
    rem %= 3_600;
    let mins = rem / 60;
    let secs = rem % 60;

    let mut parts: Vec<String> = Vec::new();
    if days > 0 {
        parts.push(if days == 1 {
            "1 day".to_string()
        } else {
            format!("{days} days")
        });
    }
    if hours > 0 {
        parts.push(if hours == 1 {
            "1 hour".to_string()
        } else {
            format!("{hours} hours")
        });
    }
    if mins > 0 {
        parts.push(if mins == 1 {
            "1 minute".to_string()
        } else {
            format!("{mins} minutes")
        });
    }
    if secs > 0 || parts.is_empty() {
        parts.push(if secs == 1 {
            "1 second".to_string()
        } else {
            format!("{secs} seconds")
        });
    }
    format!("Runs every {}", parts.join(" "))
}

fn describe_canonical_cron(normalized: &str, kind: CronExprKind) -> String {
    if kind == CronExprKind::EveryInterval {
        if let Some(secs_str) = normalized
            .strip_prefix("@every ")
            .and_then(|s| s.strip_suffix('s'))
            && let Ok(secs) = secs_str.parse::<u64>()
        {
            return format_every_interval_description(secs);
        }
        return format!("Custom interval: {normalized}");
    }

    let fields: Vec<&str> = normalized.split_whitespace().collect();
    if fields.len() != 5 {
        return format!("Custom schedule: {normalized}");
    }
    let (min, hour, dom, month, dow) = (fields[0], fields[1], fields[2], fields[3], fields[4]);

    if min == "*" && hour == "*" && dom == "*" && month == "*" && dow == "*" {
        return "Runs every minute".to_string();
    }
    if let Some(step_raw) = min.strip_prefix("*/")
        && let Ok(step) = parse_ascii_u64(step_raw)
        && hour == "*"
        && dom == "*"
        && month == "*"
        && dow == "*"
    {
        if step == 1 {
            return "Runs every minute".to_string();
        }
        return format!("Runs every {step} minutes");
    }
    let parsed_min = parse_ascii_u64(min).ok();
    if parsed_min == Some(0) && hour == "*" && dom == "*" && month == "*" && dow == "*" {
        return "Runs every hour on the hour".to_string();
    }
    if parsed_min == Some(0)
        && let Some(step_raw) = hour.strip_prefix("*/")
        && let Ok(step) = parse_ascii_u64(step_raw)
        && dom == "*"
        && month == "*"
        && dow == "*"
    {
        if step == 1 {
            return "Runs every hour on the hour".to_string();
        }
        return format!("Runs every {step} hours");
    }
    if let Some(m) = parsed_min
        && hour == "*"
        && dom == "*"
        && month == "*"
        && dow == "*"
    {
        return format!("Runs every hour at :{m:02}");
    }
    if let (Some(m), Ok(h)) = (parsed_min, parse_ascii_u64(hour))
        && dom == "*"
        && month == "*"
    {
        let hhmm = format!("{h:02}:{m:02}");
        return match dow {
            "*" => format!("Runs daily at {hhmm}"),
            "1-5" => format!("Runs weekdays at {hhmm}"),
            "0,6" | "6,0" | "6,7" | "7,6" => format!("Runs weekends at {hhmm}"),
            "0" | "7" => format!("Runs every Sunday at {hhmm}"),
            "1" => format!("Runs every Monday at {hhmm}"),
            "2" => format!("Runs every Tuesday at {hhmm}"),
            "3" => format!("Runs every Wednesday at {hhmm}"),
            "4" => format!("Runs every Thursday at {hhmm}"),
            "5" => format!("Runs every Friday at {hhmm}"),
            "6" => format!("Runs every Saturday at {hhmm}"),
            _ => format!("Runs at {hhmm} on day-of-week {dow}"),
        };
    }

    format!("Custom schedule: {normalized}")
}

/// Validates and normalizes a Cron expression, preset shorthand, or `@every <duration>` cadence
/// with 100% parity against `orbit-daemon`'s `CronSchedule::parse` / `normalize_cron_expr`.
pub fn validate_cron_expr(expr: &str) -> CronValidationView {
    match normalize_and_validate_cron(expr) {
        Ok((normalized, kind)) => {
            let description = describe_canonical_cron(&normalized, kind);
            CronValidationView {
                valid: true,
                normalized: Some(normalized),
                kind: Some(kind),
                description: Some(description),
                error: None,
            }
        }
        Err(error) => CronValidationView {
            valid: false,
            normalized: None,
            kind: None,
            description: None,
            error: Some(error),
        },
    }
}

/// Returns a concise English human-readable description for a valid Cron / `@every` expression,
/// or `None` when the expression is invalid.
pub fn describe_cron_expr(expr: &str) -> Option<String> {
    validate_cron_expr(expr).description
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use super::*;

    fn line(
        kind: DiffLineKind,
        content: &str,
        old_line: Option<u32>,
        new_line: Option<u32>,
    ) -> DiffLineView {
        DiffLineView {
            kind,
            old_line,
            new_line,
            content: content.to_string(),
            tokens: Vec::new(),
            inline_changes: Vec::new(),
        }
    }

    #[test]
    fn branch_name_validation_enforces_git_ref_format_and_security_rules() {
        assert_eq!(
            validate_git_branch_name("feat/wave-4_kernel").expect("valid branch"),
            "feat/wave-4_kernel"
        );
        assert_eq!(
            validate_git_branch_name("  release/v0.17.1  ").expect("valid trimmed branch"),
            "release/v0.17.1"
        );
        assert_eq!(
            validate_git_branch_name("foo./bar").expect("intermediate trailing dot allowed by git"),
            "foo./bar"
        );

        for invalid in [
            "",
            "   ",
            "HEAD",
            "@",
            "-flag",
            "+force",
            "a:b",
            "feat..bar",
            "feat//bar",
            "feat@{0}",
            "feat~1",
            "feat^2",
            "feat?bar",
            "feat*bar",
            "feat[0]",
            "feat\\bar",
            ".hidden",
            "dir/.hidden",
            "dir/trailing.",
            "feat/",
            "/leading",
            "branch.lock",
            "dir.lock/sub",
            "has space",
            "has\ttab",
            "has\nnewline",
            "has\0nul",
            "del\x7fchar",
        ] {
            assert!(
                validate_git_branch_name(invalid).is_err(),
                "expected branch name `{invalid:?}` to be rejected"
            );
        }

        let long = "a".repeat(MAX_BRANCH_NAME_BYTES + 1);
        assert!(validate_git_branch_name(&long).is_err());

        let ok = check_git_branch_name("fix/issue-42");
        assert!(ok.valid);
        assert_eq!(ok.normalized.as_deref(), Some("fix/issue-42"));
        assert!(ok.error.is_none());

        let bad = check_git_branch_name("-bad");
        assert!(!bad.valid);
        assert!(bad.normalized.is_none());
        assert!(bad.error.is_some());
    }

    #[test]
    fn patch_path_validation_matches_daemon_rules_and_preserves_spaces() {
        assert_eq!(
            normalize_and_validate_patch_path("src/my folder/file name.ts")
                .expect("valid path with spaces"),
            "src/my folder/file name.ts"
        );
        assert_eq!(
            normalize_and_validate_patch_path("./a//b/./c.rs").expect("normalized path"),
            "a/b/c.rs"
        );

        for bad in [
            "",
            "/etc/passwd",
            "~",
            "~/secret",
            "C:/Windows/System32",
            "C:foo.txt",
            "./C:/Windows/System32",
            "./~/secret",
            "./~",
            "src/a\u{0085}b.rs",
            "a\\b.rs",
            "../escape.rs",
            "a/../b.rs",
            ".git/config",
            "sub/.GIT/hooks",
            "-leading.rs",
            "./-leading.rs",
            "\"quoted.rs\"",
            "bad\nline.rs",
            "bad\0nul.rs",
        ] {
            assert!(
                normalize_and_validate_patch_path(bad).is_err(),
                "expected patch path `{bad:?}` to fail"
            );
        }
    }

    #[test]
    fn hunk_header_parsing_extraction_and_single_hunk_patch_builder() {
        let parsed =
            parse_hunk_header("@@ -10,3 +12,4 @@ fn demo() /* @@ */").expect("parsed header");
        assert_eq!(parsed.old_start, 10);
        assert_eq!(parsed.old_count, 3);
        assert_eq!(parsed.new_start, 12);
        assert_eq!(parsed.new_count, 4);
        assert_eq!(parsed.section_heading, " fn demo() /* @@ */");

        let omitted = parse_hunk_header("@@ -5 +6 @@\r").expect("omitted count header");
        assert_eq!(omitted.old_count, 1);
        assert_eq!(omitted.new_count, 1);

        assert!(parse_hunk_header("not a hunk").is_none());
        assert!(parse_hunk_header("@@ -1,1 +1,1 @@ head\ninjected").is_none());
        assert!(parse_hunk_header("@@ -1,1 +1,1 @@ head\0nul").is_none());

        // Round-trip `parse_unified_diff` -> `extract_file_hunks` -> `build_single_hunk_patch`
        // for headerless deleted and newly added files (without `deleted/new file mode`).
        let deleted_diff = "diff --git a/src/old.rs b/src/old.rs\n--- a/src/old.rs\n+++ /dev/null\n@@ -1,1 +0,0 @@\n-bye();\n";
        let deleted_files = crate::render::parse_unified_diff(deleted_diff);
        assert_eq!(deleted_files.len(), 1);
        let deleted_hunks = extract_file_hunks(&deleted_files[0]);
        assert_eq!(deleted_hunks.len(), 1);
        assert!(deleted_hunks[0].is_deleted_file);
        let deleted_patch = build_single_hunk_patch(
            &deleted_files[0].path,
            &DiffHunkInput {
                header: Some(deleted_hunks[0].header.clone()),
                old_start: Some(deleted_hunks[0].old_start),
                old_count: Some(deleted_hunks[0].old_count),
                new_start: Some(deleted_hunks[0].new_start),
                new_count: Some(deleted_hunks[0].new_count),
                section_heading: deleted_hunks[0].section_heading.clone(),
                lines: deleted_hunks[0].lines.clone(),
                is_new_file: deleted_hunks[0].is_new_file,
                is_deleted_file: deleted_hunks[0].is_deleted_file,
                truncated: deleted_hunks[0].truncated,
            },
        )
        .expect("deleted file patch");
        assert!(deleted_patch.contains("+++ /dev/null\n"));

        let added_diff = "diff --git a/src/new.rs b/src/new.rs\n--- /dev/null\n+++ b/src/new.rs\n@@ -0,0 +1,1 @@\n+hi();\n";
        let added_files = crate::render::parse_unified_diff(added_diff);
        assert_eq!(added_files.len(), 1);
        let added_hunks = extract_file_hunks(&added_files[0]);
        assert_eq!(added_hunks.len(), 1);
        assert!(added_hunks[0].is_new_file);
        let added_patch = build_single_hunk_patch(
            &added_files[0].path,
            &DiffHunkInput {
                header: Some(added_hunks[0].header.clone()),
                old_start: Some(added_hunks[0].old_start),
                old_count: Some(added_hunks[0].old_count),
                new_start: Some(added_hunks[0].new_start),
                new_count: Some(added_hunks[0].new_count),
                section_heading: added_hunks[0].section_heading.clone(),
                lines: added_hunks[0].lines.clone(),
                is_new_file: added_hunks[0].is_new_file,
                is_deleted_file: added_hunks[0].is_deleted_file,
                truncated: added_hunks[0].truncated,
            },
        )
        .expect("added file patch");
        assert!(added_patch.contains("--- /dev/null\n"));

        let file = DiffFileView {
            path: "src/app.rs".to_string(),
            additions: 2,
            deletions: 1,
            lines: Arc::new(vec![
                line(DiffLineKind::Meta, "--- a/src/app.rs", None, None),
                line(
                    DiffLineKind::HunkHeader,
                    "@@ -1,2 +1,3 @@ fn main()",
                    None,
                    None,
                ),
                line(DiffLineKind::Context, "fn main() {", Some(1), Some(1)),
                line(DiffLineKind::Removed, "    old();", Some(2), None),
                line(DiffLineKind::Added, "    new_one();", None, Some(2)),
                line(DiffLineKind::Added, "    new_two();", None, Some(3)),
                line(DiffLineKind::Meta, NO_NEWLINE_MARKER, None, None),
            ]),
        };

        let hunks = extract_file_hunks(&file);
        assert_eq!(hunks.len(), 1);
        assert!(!hunks[0].truncated);
        assert!(!hunks[0].is_new_file);
        assert!(!hunks[0].is_deleted_file);

        let patch = build_single_hunk_patch(
            &file.path,
            &DiffHunkInput {
                header: Some(hunks[0].header.clone()),
                old_start: Some(hunks[0].old_start),
                old_count: Some(hunks[0].old_count),
                new_start: Some(hunks[0].new_start),
                new_count: Some(hunks[0].new_count),
                section_heading: hunks[0].section_heading.clone(),
                lines: hunks[0].lines.clone(),
                is_new_file: false,
                is_deleted_file: false,
                truncated: false,
            },
        )
        .expect("single hunk patch");

        assert!(patch.starts_with("diff --git a/src/app.rs b/src/app.rs\n--- a/src/app.rs\n+++ b/src/app.rs\n@@ -1,2 +1,3 @@ fn main()\n"));
        assert!(patch.contains(
            "-    old();\n+    new_one();\n+    new_two();\n\\ No newline at end of file\n"
        ));
    }

    #[test]
    fn derive_default_pr_title_matches_desktop_semantics() {
        assert_eq!(
            derive_default_pr_title(Some("feat/foo"), Some("fix: handle EOF\n\ndetails")),
            "fix: handle EOF"
        );
        assert_eq!(
            derive_default_pr_title(Some("feat/thin-ui_wave4"), None),
            "Thin ui wave4"
        );
        assert_eq!(derive_default_pr_title(Some("main"), None), "");
        assert_eq!(derive_default_pr_title(Some("HEAD"), Some("   ")), "");
    }

    #[test]
    fn parse_board_markdown_strips_boilerplate_and_counts_checklists() {
        let raw = "\
# Mission Workspace

## Goal
- Ship unified Rust workbench kernels

## Decisions & Contracts
- (Record shared APIs, contracts, and decisions here)
- Keep zero production unwrap

## Tasks
- (Track peer ownership and tasks here)
- [x] Implement branch validator
- [ ] Wire UniFFI + OHOS + Tauri
```md
- [ ] Ignored inside code block
```

## 进展
- Wave 4 core implemented
";
        let parsed = parse_board_markdown(raw);
        assert!(!parsed.is_empty_or_boilerplate);
        assert_eq!(
            parsed.extracted_goal.as_deref(),
            Some("Ship unified Rust workbench kernels")
        );
        assert_eq!(parsed.sections.len(), 3);
        assert_eq!(parsed.sections[0].kind, BoardSectionKind::Decisions);
        assert!(!parsed.sections[0].markdown.contains("Record shared APIs"));
        assert_eq!(parsed.sections[1].kind, BoardSectionKind::Tasks);
        assert_eq!(parsed.sections[2].kind, BoardSectionKind::Findings);
        assert_eq!(parsed.open_task_count, 1);
        assert_eq!(parsed.done_task_count, 1);

        let template_only = "## Goal\nCoordinate peers in this mission workspace.\n## Tasks\n- (Track peer ownership)\n";
        let empty = parse_board_markdown(template_only);
        assert!(empty.is_empty_or_boilerplate);
        assert!(empty.extracted_goal.is_none());
        assert!(empty.sections.is_empty());

        let fenced = "## Decisions\n```md\n## NotASection\n- [ ] NotATask\n```\n- Real decision\n";
        let fenced_parsed = parse_board_markdown(fenced);
        assert_eq!(fenced_parsed.sections.len(), 1);
        assert_eq!(fenced_parsed.sections[0].kind, BoardSectionKind::Decisions);
        assert!(
            fenced_parsed.sections[0]
                .markdown
                .contains("## NotASection")
        );
        assert_eq!(fenced_parsed.open_task_count, 0);

        let inline_ticks =
            "## Notes\n```inline```\n    ```not-a-fence\n## Tasks\n-\t[ ] Tabbed real task\n";
        let inline_parsed = parse_board_markdown(inline_ticks);
        assert_eq!(inline_parsed.sections.len(), 2);
        assert_eq!(inline_parsed.sections[1].kind, BoardSectionKind::Tasks);
        assert_eq!(inline_parsed.open_task_count, 1);
    }

    #[test]
    fn cron_validator_and_humanizer_match_daemon_semantics() {
        let daily = validate_cron_expr("0 9 * * *");
        assert!(daily.valid);
        assert_eq!(daily.normalized.as_deref(), Some("0 9 * * *"));
        assert_eq!(daily.kind, Some(CronExprKind::Cron5));
        assert_eq!(daily.description.as_deref(), Some("Runs daily at 09:00"));

        let preset = validate_cron_expr("weekdays 08:30");
        assert!(preset.valid);
        assert_eq!(preset.normalized.as_deref(), Some("30 8 * * 1-5"));
        assert_eq!(
            preset.description.as_deref(),
            Some("Runs weekdays at 08:30")
        );

        let every = validate_cron_expr("@every 1h30m");
        assert!(every.valid);
        assert_eq!(every.normalized.as_deref(), Some("@every 5400s"));
        assert_eq!(every.kind, Some(CronExprKind::EveryInterval));
        assert_eq!(
            every.description.as_deref(),
            Some("Runs every 1 hour 30 minutes")
        );

        assert_eq!(
            describe_cron_expr("*/15 * * * *").as_deref(),
            Some("Runs every 15 minutes")
        );
        assert_eq!(
            describe_cron_expr("0 9 * * 7").as_deref(),
            Some("Runs every Sunday at 09:00")
        );
        assert_eq!(
            describe_cron_expr("0 10 * * 0,6").as_deref(),
            Some("Runs weekends at 10:00")
        );
        assert_eq!(
            describe_cron_expr("00 * * * *").as_deref(),
            Some("Runs every hour on the hour")
        );
        assert_eq!(
            describe_cron_expr("*/01 * * * *").as_deref(),
            Some("Runs every minute")
        );
        assert_eq!(
            describe_cron_expr("00 */04 * * *").as_deref(),
            Some("Runs every 4 hours")
        );

        for invalid in [
            "",
            "* * *",
            "60 * * * *",
            "4294967297 * * * *",
            "0 24 * * *",
            "0 9 0 * *",
            "0 9 * 13 *",
            "0 9 * * 8",
            "0 9 * * MON-FRI",
            "*/0 * * * *",
            "*/4294967296 * * * *",
            "1-5/18446744073709551615 * * * *",
            "5-2 * * * *",
            "@every 10s",
            "@every 8d",
            "@monthly",
            "daily 25:00",
            "0m",
            "24h",
        ] {
            let res = validate_cron_expr(invalid);
            assert!(!res.valid, "expected cron `{invalid}` to be invalid");
            assert!(res.error.is_some());
            assert!(describe_cron_expr(invalid).is_none());
        }
    }
}
