//! Native Git status, unified diff inspection, workspace file reads, and isolated worktree management.

use std::path::{Component, Path, PathBuf};
use std::process::Stdio;
use std::time::Duration;

use base64::{Engine as _, engine::general_purpose::STANDARD as B64};
use orbit_protocol::{GitFileEntry, GitStatusSnapshot, RewindPreviewFile};
use sha2::{Digest, Sha256};
use tokio::io::{AsyncReadExt, AsyncSeekExt, SeekFrom};
use tokio::process::Command;
use uuid::Uuid;

fn git_cmd() -> Command {
    crate::platform::headless_tokio_command("git")
}

/// Timeout for `git status` and `git diff` subprocesses so hung repositories cannot stall workers.
const GIT_STATUS_TIMEOUT: Duration = Duration::from_secs(10);
const GIT_DIFF_TIMEOUT: Duration = Duration::from_secs(15);

/// Inspect git repository status using `git status --porcelain=v2 -z --branch`.
/// NUL-delimited (`-z`) output disables C-quoting so UTF-8 (`说明.txt`), trailing spaces
/// (`report.txt `), tabs, quotes, and renames/copies (`2 ... path\0origPath\0`) preserve exact
/// literal paths even when `core.quotePath=true`.
///
/// Runs `git status` and `resolve_git_scope` (`git rev-parse --show-toplevel`) concurrently
/// under bounded timeouts.
pub async fn inspect_git_status(cwd: &Path) -> GitStatusSnapshot {
    let cwd_str = cwd.to_string_lossy().to_string();
    let status_fut = tokio::time::timeout(
        GIT_STATUS_TIMEOUT,
        git_cmd()
            .args(["status", "--porcelain=v2", "-z", "--branch"])
            .current_dir(cwd)
            .kill_on_drop(true)
            .output(),
    );
    let (status_res, scope_opt) = tokio::join!(status_fut, resolve_git_scope(cwd));

    let Ok(Ok(out)) = status_res else {
        return empty_non_git(cwd_str);
    };
    if !out.status.success() {
        return empty_non_git(cwd_str);
    }

    let mut branch = None;
    let mut upstream = None;
    let mut ahead = 0u32;
    let mut behind = 0u32;
    let mut files = Vec::new();

    let records: Vec<&[u8]> = out.stdout.split(|b| *b == 0).collect();
    let mut idx = 0usize;
    while idx < records.len() {
        let rec = records[idx];
        idx += 1;
        if rec.is_empty() {
            continue;
        }
        let line = String::from_utf8_lossy(rec);
        if let Some(head) = line.strip_prefix("# branch.head ") {
            if head != "(detached)" {
                branch = Some(head.trim().to_string());
            }
        } else if let Some(up) = line.strip_prefix("# branch.upstream ") {
            upstream = Some(up.trim().to_string());
        } else if let Some(ab) = line.strip_prefix("# branch.ab ") {
            for part in ab.split_whitespace() {
                if let Some(a) = part.strip_prefix('+') {
                    ahead = a.parse().unwrap_or(0);
                } else if let Some(b) = part.strip_prefix('-') {
                    behind = b.parse().unwrap_or(0);
                }
            }
        } else if let Some(untracked_path) = line.strip_prefix("? ") {
            files.push(GitFileEntry {
                path: untracked_path.to_string(),
                status: "??".into(),
                staged: false,
                untracked: true,
            });
        } else if line.starts_with("1 ") {
            // Format: `1 XY sub mH mI mW hH hI path\0`
            let parts: Vec<&str> = line.splitn(9, ' ').collect();
            if parts.len() >= 9 {
                let xy = parts[1];
                let path = parts[8];
                let mut chars = xy.chars();
                let x = chars.next().unwrap_or('.');
                let y = chars.next().unwrap_or('.');
                if x != '.' {
                    files.push(GitFileEntry {
                        path: path.to_string(),
                        status: x.to_string(),
                        staged: true,
                        untracked: false,
                    });
                }
                if y != '.' {
                    files.push(GitFileEntry {
                        path: path.to_string(),
                        status: y.to_string(),
                        staged: false,
                        untracked: false,
                    });
                }
            }
        } else if line.starts_with("2 ") {
            // Format with `-z`: `2 XY sub mH mI mW hH hI Xscore path\0origPath\0`
            // Consume the trailing `origPath` NUL record so it is never misparsed as a new entry.
            if idx < records.len() {
                idx += 1;
            }
            let parts: Vec<&str> = line.splitn(10, ' ').collect();
            if parts.len() >= 10 {
                let xy = parts[1];
                let path = parts[9];
                let mut chars = xy.chars();
                let x = chars.next().unwrap_or('.');
                let y = chars.next().unwrap_or('.');
                if x != '.' {
                    files.push(GitFileEntry {
                        path: path.to_string(),
                        status: x.to_string(),
                        staged: true,
                        untracked: false,
                    });
                }
                if y != '.' {
                    files.push(GitFileEntry {
                        path: path.to_string(),
                        status: y.to_string(),
                        staged: false,
                        untracked: false,
                    });
                }
            }
        } else if line.starts_with("u ") {
            // Unmerged (conflicted) entry: `u XY sub m1 m2 m3 mW h1 h2 h3 path\0`
            let parts: Vec<&str> = line.splitn(11, ' ').collect();
            if parts.len() >= 11 {
                files.push(GitFileEntry {
                    path: parts[10].to_string(),
                    status: parts[1].to_string(),
                    staged: false,
                    untracked: false,
                });
            }
        }
    }

    let (repo_root, repo_prefix) = match scope_opt {
        Some((canon_root, subdir_scope)) => (
            Some(canon_root.to_string_lossy().into_owned()),
            Some(subdir_scope.unwrap_or_default()),
        ),
        None => (None, None),
    };

    GitStatusSnapshot {
        cwd: cwd_str,
        is_git_repo: true,
        branch,
        upstream,
        ahead,
        behind,
        files,
        nested_git_repos: Vec::new(),
        repo_prefix,
        repo_root,
    }
}

const MAX_GIT_DIFF_BYTES: usize = 4 * 1024 * 1024;
const MAX_UNTRACKED_DIFF_BYTES: usize = 256 * 1024;

/// Format a unified diff header path (`b/<rel_path>`), C-quoting whenever the path contains
/// characters that are ambiguous in unquoted `+++ ` headers (`\t`, `\n`, `\r`, `"`, `\`, or ASCII
/// control bytes) so `parse_unified_diff` decodes the exact literal path (R14-N1).
fn format_git_diff_header_path(prefix: &str, rel_path: &str) -> String {
    let full = format!("{prefix}{rel_path}");
    let needs_quote = full
        .bytes()
        .any(|b| matches!(b, b'\t' | b'\n' | b'\r' | b'"' | b'\\') || b < 0x20 || b == 0x7f);
    if !needs_quote {
        return full;
    }
    let mut out = String::with_capacity(full.len() + 8);
    out.push('"');
    for ch in full.chars() {
        match ch {
            '\\' => out.push_str(r"\\"),
            '"' => out.push_str(r#"\""#),
            '\t' => out.push_str(r"\t"),
            '\n' => out.push_str(r"\n"),
            '\r' => out.push_str(r"\r"),
            '\x07' => out.push_str(r"\a"),
            '\x08' => out.push_str(r"\b"),
            '\x0c' => out.push_str(r"\f"),
            '\x0b' => out.push_str(r"\v"),
            c if (c as u32) < 0x20 || (c as u32) == 0x7f => {
                out.push_str(&format!("\\{:03o}", c as u32));
            }
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

/// Normalize a cwd-relative Git path by stripping redundant `./` and empty path segments while
/// preserving every literal character (including `[...]`, spaces, and UTF-8) without glob expansion.
fn normalize_git_rel_path(raw: &str) -> String {
    if raw.starts_with('/') {
        return raw.to_string();
    }
    let mut parts: Vec<&str> = Vec::new();
    for seg in raw.split('/') {
        if seg.is_empty() || seg == "." {
            continue;
        }
        parts.push(seg);
    }
    parts.join("/")
}

/// Stream a `git diff` subprocess's stdout up to `max_bytes` (+ 1 sentinel byte to detect
/// truncation) within `timeout`, killing the child immediately once the cap or timeout is hit
/// so giant diffs never cause multi-hundred-megabyte memory spikes.
async fn run_git_diff_bounded(
    cwd: &Path,
    args: &[&str],
    max_bytes: usize,
    timeout: Duration,
) -> anyhow::Result<(Vec<u8>, bool)> {
    let mut child = git_cmd()
        .args(args)
        .current_dir(cwd)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .spawn()?;

    let Some(stdout) = child.stdout.take() else {
        let _ = child.kill().await;
        anyhow::bail!("failed to capture git diff stdout");
    };

    let limit = (max_bytes as u64).saturating_add(1);
    let read_fut = async {
        let mut buf = Vec::with_capacity(max_bytes.min(64 * 1024));
        let mut reader = stdout.take(limit);
        reader.read_to_end(&mut buf).await?;
        let truncated = buf.len() > max_bytes;
        if truncated {
            buf.truncate(max_bytes);
            let _ = child.kill().await;
        }
        let _ = child.wait().await;
        Ok::<(Vec<u8>, bool), anyhow::Error>((buf, truncated))
    };

    match tokio::time::timeout(timeout, read_fut).await {
        Ok(res) => res,
        Err(_) => {
            let _ = child.kill().await;
            let _ = child.wait().await;
            anyhow::bail!("git diff timed out after {}s", timeout.as_secs());
        }
    }
}

/// Format bounded diff bytes into UTF-8 text with truncation marker when `truncated` is true.
fn format_bounded_diff_bytes(buf: &[u8], truncated: bool) -> String {
    if truncated {
        let mut cut = buf.len();
        while cut > 0 && (buf[cut - 1] & 0b1100_0000) == 0b1000_0000 {
            cut -= 1;
        }
        // If `cut` landed on a multi-byte UTF-8 leading byte whose trailing bytes were truncated,
        // `from_utf8_lossy` handles it safely; step back only if incomplete sequence at end.
        if cut > 0 && (buf[cut - 1] & 0b1000_0000) != 0 && std::str::from_utf8(&buf[..cut]).is_err()
        {
            cut -= 1;
        }
        let mut s = String::from_utf8_lossy(&buf[..cut]).to_string();
        s.push_str("\n... [diff truncated at 4 MiB] ...\n");
        s
    } else {
        String::from_utf8_lossy(buf).to_string()
    }
}

/// Compute unified diff for an entire workspace or a single file (including untracked file preview).
pub async fn compute_git_diff(
    cwd: &Path,
    rel_path: Option<&str>,
    staged: bool,
) -> anyhow::Result<String> {
    compute_git_diff_with_limit(cwd, rel_path, staged, MAX_GIT_DIFF_BYTES, GIT_DIFF_TIMEOUT).await
}

pub(crate) async fn compute_git_diff_with_limit(
    cwd: &Path,
    rel_path: Option<&str>,
    staged: bool,
    max_bytes: usize,
    timeout: Duration,
) -> anyhow::Result<String> {
    let normalized_rel = rel_path.map(normalize_git_rel_path);
    let canonical_rel = normalized_rel.as_deref().filter(|p| !p.is_empty());

    let mut args = vec!["--literal-pathspecs", "diff", "--no-color"];
    if staged {
        args.push("--cached");
    }
    if let Some(p) = canonical_rel {
        args.push("--");
        args.push(p);
    }

    let (stdout_bytes, truncated) = run_git_diff_bounded(cwd, &args, max_bytes, timeout).await?;
    let diff_text = format_bounded_diff_bytes(&stdout_bytes, truncated);
    if !diff_text.trim().is_empty() || staged {
        return Ok(diff_text);
    }

    // If diff is empty for a requested untracked file, synthesize an added-file unified diff.
    // Use `--literal-pathspecs`, NUL-delimited `-z`, and normalized cwd-relative matching so
    // `./daily1.txt` matches `daily1.txt` while literal metacharacters (`daily[1].txt` /
    // `./daily[1].txt`) never glob-match unrelated untracked files (`daily1.txt`).
    if let Some(p) = canonical_rel {
        let untracked_check = git_cmd()
            .args([
                "--literal-pathspecs",
                "ls-files",
                "--others",
                "--exclude-standard",
                "-z",
                "--",
                p,
            ])
            .current_dir(cwd)
            .output()
            .await;
        let is_untracked = matches!(
            untracked_check,
            Ok(ref out)
                if out.status.success()
                    && out.stdout.split(|b| *b == 0).any(|entry| {
                        !entry.is_empty()
                            && std::str::from_utf8(entry)
                                .map(|s| normalize_git_rel_path(s) == p)
                                .unwrap_or_else(|_| entry == p.as_bytes())
                    })
        );
        if is_untracked {
            let candidate = cwd.join(p);
            if candidate.is_file()
                && let Ok(file) = tokio::fs::File::open(&candidate).await
            {
                use tokio::io::AsyncReadExt;
                let mut buf = Vec::with_capacity(64 * 1024);
                let mut limited = file.take(MAX_UNTRACKED_DIFF_BYTES as u64);
                if limited.read_to_end(&mut buf).await.is_ok() {
                    let content = String::from_utf8_lossy(&buf);
                    let header_path = format_git_diff_header_path("b/", p);
                    let mut synth = format!("--- /dev/null\n+++ {header_path}\n");
                    let lines: Vec<&str> = content.lines().collect();
                    synth.push_str(&format!("@@ -0,0 +1,{} @@\n", lines.len()));
                    for l in lines.into_iter().take(500) {
                        synth.push('+');
                        synth.push_str(l);
                        synth.push('\n');
                    }
                    return Ok(synth);
                }
            }
        }
    }

    Ok(diff_text)
}

/// Create an isolated git worktree under `$ORBIT_HOME/worktrees/<repo>-<branch>`.
pub async fn create_isolated_worktree(
    orbit_home: &Path,
    source_cwd: &Path,
    branch_name: &str,
    base_ref: Option<&str>,
) -> anyhow::Result<PathBuf> {
    let sanitized: String = branch_name
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '-' || c == '_' {
                c
            } else {
                '-'
            }
        })
        .collect();
    let repo_name = source_cwd
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("repo");

    let target_dir = orbit_home
        .join("worktrees")
        .join(format!("{repo_name}-{sanitized}"));
    if let Some(parent) = target_dir.parent() {
        tokio::fs::create_dir_all(parent).await?;
    }

    let mut cmd = git_cmd();
    cmd.arg("worktree")
        .arg("add")
        .arg("-b")
        .arg(branch_name)
        .arg(&target_dir);
    if let Some(base) = base_ref {
        cmd.arg(base);
    }
    let out = cmd.current_dir(source_cwd).output().await?;
    if !out.status.success() {
        let stderr = String::from_utf8_lossy(&out.stderr);
        anyhow::bail!("git worktree add failed: {stderr}");
    }

    Ok(target_dir)
}

/// Fast repository file listing (`git ls-files`) for `@` context mention autocomplete across local & remote hosts.
pub async fn list_workspace_files(cwd: &Path, limit: usize) -> Vec<String> {
    if let Ok(out) = git_cmd()
        .args([
            "ls-files",
            "-z",
            "--cached",
            "--others",
            "--exclude-standard",
        ])
        .current_dir(cwd)
        .output()
        .await
        && out.status.success()
    {
        return parse_nul_separated_git_paths(&out.stdout, limit);
    }

    let cwd_owned = cwd.to_path_buf();
    tokio::task::spawn_blocking(move || {
        let mut out = Vec::new();
        collect_shallow_files_sync(&cwd_owned, &cwd_owned, 0, limit, &mut out);
        out
    })
    .await
    .unwrap_or_default()
}

/// Parse NUL-separated `git ls-files -z` output verbatim: no C-style `core.quotePath` escaping,
/// so filenames with spaces, backslashes, quotes, newlines or Unicode survive intact.
fn parse_nul_separated_git_paths(stdout: &[u8], limit: usize) -> Vec<String> {
    stdout
        .split(|b| *b == 0)
        .filter(|chunk| !chunk.is_empty())
        .take(limit)
        .map(|chunk| String::from_utf8_lossy(chunk).into_owned())
        .collect()
}

fn collect_shallow_files_sync(
    root: &Path,
    dir: &Path,
    depth: usize,
    limit: usize,
    out: &mut Vec<String>,
) {
    if depth > 3 || out.len() >= limit {
        return;
    }
    let Ok(entries) = std::fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        if out.len() >= limit {
            break;
        }
        let path = entry.path();
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        if name.starts_with('.')
            || matches!(name, "node_modules" | "target" | "dist" | "build" | ".git")
        {
            continue;
        }
        if path.is_dir() {
            collect_shallow_files_sync(root, &path, depth + 1, limit, out);
        } else if let Ok(rel) = path.strip_prefix(root) {
            out.push(rel.to_string_lossy().replace('\\', "/"));
        }
    }
}

fn empty_non_git(cwd: String) -> GitStatusSnapshot {
    let nested_git_repos = crate::discovery::discover_nested_git_repos(Path::new(&cwd), &[], 3, 24);
    GitStatusSnapshot {
        cwd,
        is_git_repo: false,
        branch: None,
        upstream: None,
        ahead: 0,
        behind: 0,
        files: Vec::new(),
        nested_git_repos,
        repo_prefix: None,
        repo_root: None,
    }
}

use crate::workspace_files::{
    detect_line_ending, is_metadata_writable, is_path_inside_git, metadata_mtime_unix_ms,
    sha256_hex,
};

const DEFAULT_MAX_READ_BYTES: u64 = 2 * 1024 * 1024;
const HARD_MAX_READ_BYTES: u64 = 4 * 1024 * 1024;
/// Upper bound for streaming full-file ETag verification & bounded chunked text reads (16 MiB).
const CHUNKED_READ_MAX_FILE_BYTES: u64 = 16 * 1024 * 1024;
const IMAGE_MAX_READ_BYTES: u64 = 8 * 1024 * 1024;
const MEDIA_MAX_READ_BYTES: u64 = 25 * 1024 * 1024;
const MEDIA_SNIFF_PROBE_BYTES: u64 = 4096;

#[derive(Debug, Clone)]
pub struct WorkspaceFilePayload {
    pub resolved_path: String,
    pub content_kind: String,
    pub mime_type: Option<String>,
    pub content: String,
    pub size_bytes: u64,
    pub truncated: bool,
    pub etag: Option<String>,
    pub mtime_unix_ms: Option<i64>,
    pub writable: bool,
    pub line_ending: Option<String>,
    pub offset_bytes: u64,
    pub next_offset_bytes: u64,
    pub etag_mismatch: bool,
}

#[derive(Debug, Clone, Default)]
struct ManagedWorktreeRoots {
    agy_worktree_roots: Vec<PathBuf>,
    orbit_worktree_roots: Vec<PathBuf>,
}

impl ManagedWorktreeRoots {
    fn from_env(home: Option<&Path>) -> Self {
        let mut agy_worktree_roots = Vec::new();
        let mut orbit_worktree_roots = Vec::new();

        if let Some(dir) = std::env::var_os("ANTIGRAVITY_EXECUTABLE_DATA_DIR")
            .map(PathBuf::from)
            .filter(|p| !p.as_os_str().is_empty())
        {
            agy_worktree_roots.push(dir.join("worktrees"));
        }
        if let Some(h) = home {
            if let Ok(rel) = std::env::var("ANTIGRAVITY_CONFIG_REL_DIR") {
                let rel_trimmed = rel.trim();
                if !rel_trimmed.is_empty() {
                    let custom = h.join(".gemini").join(rel_trimmed).join("worktrees");
                    if !agy_worktree_roots.contains(&custom) {
                        agy_worktree_roots.push(custom);
                    }
                }
            }
            let default_agy = h.join(".gemini").join("antigravity-cli").join("worktrees");
            if !agy_worktree_roots.contains(&default_agy) {
                agy_worktree_roots.push(default_agy);
            }
        }

        if let Some(oh) = std::env::var_os("ORBIT_HOME")
            .map(PathBuf::from)
            .filter(|p| !p.as_os_str().is_empty())
        {
            orbit_worktree_roots.push(oh.join("worktrees"));
        }
        if let Some(h) = home {
            let default_orbit = h.join(".orbit").join("worktrees");
            if !orbit_worktree_roots.contains(&default_orbit) {
                orbit_worktree_roots.push(default_orbit);
            }
        }

        Self {
            agy_worktree_roots,
            orbit_worktree_roots,
        }
    }

    fn all_roots(&self) -> impl Iterator<Item = &PathBuf> {
        self.agy_worktree_roots
            .iter()
            .chain(self.orbit_worktree_roots.iter())
    }
}

fn canonicalize_existing_prefix_sync(path: &Path) -> Option<PathBuf> {
    let mut missing = Vec::new();
    let mut cur = path;
    loop {
        if let Ok(canon) = crate::platform::canonicalize_clean(cur) {
            let mut out = canon;
            for seg in missing.into_iter().rev() {
                out.push(seg);
            }
            return Some(out);
        }
        let name = cur.file_name()?.to_os_string();
        missing.push(name);
        cur = cur.parent()?;
    }
}

fn strip_worktree_rel_with_skip(
    candidate: &Path,
    canon_candidate: Option<&Path>,
    root: &Path,
    skip_leading_segments: usize,
) -> Option<PathBuf> {
    let canon_root = crate::platform::canonicalize_clean(root).ok();
    let tail = candidate
        .strip_prefix(root)
        .ok()
        .or_else(|| {
            canon_root
                .as_deref()
                .and_then(|cr| candidate.strip_prefix(cr).ok())
        })
        .or_else(|| canon_candidate.and_then(|cc| cc.strip_prefix(root).ok()))
        .or_else(|| {
            canon_candidate
                .zip(canon_root.as_deref())
                .and_then(|(cc, cr)| cc.strip_prefix(cr).ok())
        })?;
    let mut normals = Vec::new();
    for comp in tail.components() {
        match comp {
            Component::Normal(seg) => normals.push(seg),
            Component::CurDir => {}
            Component::ParentDir | Component::Prefix(_) | Component::RootDir => return None,
        }
    }
    if normals.len() <= skip_leading_segments {
        return None;
    }
    let mut rel = PathBuf::new();
    for seg in &normals[skip_leading_segments..] {
        rel.push(seg);
    }
    (!rel.as_os_str().is_empty()).then_some(rel)
}

/// Extract a safe workspace-relative path when `candidate` points inside a temporary Antigravity
/// (`<agy_data>/worktrees/<conv>/<wt>/<rel>`) or Orbit (`<orbit_home>/worktrees/<wt>/<rel>`)
/// subagent worktree that has already been cleaned up after merge.
fn extract_deleted_worktree_relative_path(
    candidate: &Path,
    worktree_roots: &ManagedWorktreeRoots,
) -> Option<PathBuf> {
    if !candidate.is_absolute() {
        return None;
    }
    if candidate
        .components()
        .any(|c| matches!(c, Component::ParentDir))
    {
        return None;
    }
    let canon_candidate = canonicalize_existing_prefix_sync(candidate);
    for root in &worktree_roots.agy_worktree_roots {
        if let Some(rel) =
            strip_worktree_rel_with_skip(candidate, canon_candidate.as_deref(), root, 2)
        {
            return Some(rel);
        }
    }
    for root in &worktree_roots.orbit_worktree_roots {
        if let Some(rel) =
            strip_worktree_rel_with_skip(candidate, canon_candidate.as_deref(), root, 1)
        {
            return Some(rel);
        }
    }
    None
}

fn resolve_git_common_dir(start: &Path, stop_root: Option<&Path>) -> Option<PathBuf> {
    let mut cur = if start.is_dir() {
        start
    } else {
        start.parent()?
    };
    loop {
        if let Some(bound) = stop_root
            && (cur == bound || !cur.starts_with(bound))
        {
            return None;
        }
        let dot_git = cur.join(".git");
        if let Ok(meta) = std::fs::symlink_metadata(&dot_git) {
            if meta.is_dir() {
                return crate::platform::canonicalize_clean(&dot_git).ok();
            }
            if meta.is_file() {
                let raw = std::fs::read_to_string(&dot_git).ok()?;
                let first_line = raw.lines().next()?.trim();
                let gitdir_raw = first_line
                    .strip_prefix("gitdir:")
                    .or_else(|| first_line.strip_prefix("GITDIR:"))?
                    .trim();
                if gitdir_raw.is_empty() {
                    return None;
                }
                let gitdir_path = {
                    let p = Path::new(gitdir_raw);
                    if p.is_absolute() {
                        p.to_path_buf()
                    } else {
                        cur.join(p)
                    }
                };
                let canon_gitdir = crate::platform::canonicalize_clean(&gitdir_path).ok()?;
                let commondir_file = canon_gitdir.join("commondir");
                if let Ok(common_raw) = std::fs::read_to_string(&commondir_file) {
                    let common_trim = common_raw.trim();
                    if !common_trim.is_empty() {
                        let common_path = {
                            let p = Path::new(common_trim);
                            if p.is_absolute() {
                                p.to_path_buf()
                            } else {
                                canon_gitdir.join(p)
                            }
                        };
                        return crate::platform::canonicalize_clean(&common_path).ok();
                    }
                }
                return Some(canon_gitdir);
            }
        }
        cur = cur.parent()?;
    }
}

fn resolve_orbit_home_candidates(
    home: Option<&Path>,
    extra_attachments_dir: Option<&Path>,
) -> Vec<PathBuf> {
    let mut out = Vec::with_capacity(2);
    let env_or_default = std::env::var_os("ORBIT_HOME")
        .map(PathBuf::from)
        .filter(|p| !p.as_os_str().is_empty())
        .or_else(|| home.map(|h| h.join(".orbit")))
        .map(|oh| crate::platform::canonicalize_clean(&oh).unwrap_or(oh));
    if let Some(oh) = env_or_default {
        out.push(oh);
    }
    if let Some(att_dir) = extra_attachments_dir
        && att_dir
            .file_name()
            .is_some_and(|n| n.eq_ignore_ascii_case("attachments"))
        && let Some(parent) = att_dir.parent()
        && !parent.as_os_str().is_empty()
    {
        let canon_parent =
            crate::platform::canonicalize_clean(parent).unwrap_or_else(|_| parent.to_path_buf());
        if !out.contains(&canon_parent) {
            out.push(canon_parent);
        }
    }
    out
}

/// Block read-only access outside the active workspace to OS/cloud/Orbit credential stores,
/// `.env` secrets, and private keys, while permitting files strictly inside `$ORBIT_HOME/worktrees`,
/// `$ORBIT_HOME/attachments`, or an isolated account slot's non-credential artifact/brain/plan dir.
fn is_sensitive_read_only_path(
    canonical: &Path,
    home: Option<&Path>,
    extra_attachments_dir: Option<&Path>,
) -> bool {
    let canon_home =
        home.map(|h| crate::platform::canonicalize_clean(h).unwrap_or_else(|_| h.to_path_buf()));
    let orbit_homes = resolve_orbit_home_candidates(home, extra_attachments_dir);
    let orbit_home_refs: Vec<&Path> = orbit_homes.iter().map(PathBuf::as_path).collect();
    orbit_store::temp_refs::is_sensitive_read_only_path_with(
        canonical,
        canon_home.as_deref(),
        &orbit_home_refs,
        cfg!(windows),
    )
}

#[cfg(test)]
fn is_sensitive_read_only_path_with(
    canonical: &Path,
    home: Option<&Path>,
    orbit_home: Option<&Path>,
    case_insensitive: bool,
) -> bool {
    let orbit_homes: Vec<&Path> = orbit_home.into_iter().collect();
    orbit_store::temp_refs::is_sensitive_read_only_path_with(
        canonical,
        home,
        &orbit_homes,
        case_insensitive,
    )
}

/// Verify that `canonical_target` belongs to the exact same Git repository (identical
/// canonicalized Git common dir) as `canonical_cwd`:
/// - Primary workspace / worktree -> managed Orbit or Antigravity worktree of the same repo
/// - Managed or linked worktree -> primary checkout or sibling worktree of the same repo
///
/// Never permits reading `.git` internals, nested submodules, or other repositories' worktrees.
fn is_same_repo_worktree_file(
    canonical_cwd: &Path,
    canonical_target: &Path,
    worktree_roots: &ManagedWorktreeRoots,
    home: Option<&Path>,
    extra_attachments_dir: Option<&Path>,
) -> bool {
    let Ok(raw_canon_cwd) = crate::platform::canonicalize_clean(canonical_cwd) else {
        return false;
    };
    let Ok(raw_canon_target) = crate::platform::canonicalize_clean(canonical_target) else {
        return false;
    };
    if is_sensitive_read_only_path(&raw_canon_target, home, extra_attachments_dir) {
        return false;
    }
    let Some(cwd_common) = resolve_git_common_dir(&raw_canon_cwd, None) else {
        return false;
    };
    if raw_canon_target.starts_with(&cwd_common)
        || is_path_inside_git(&raw_canon_target, &raw_canon_target)
    {
        return false;
    }
    for wt_root in worktree_roots.all_roots() {
        let Ok(canon_wt_root) = crate::platform::canonicalize_clean(wt_root) else {
            continue;
        };
        if !raw_canon_target.starts_with(&canon_wt_root) {
            continue;
        }
        if let Some(target_common) = resolve_git_common_dir(&raw_canon_target, Some(&canon_wt_root))
            && target_common == cwd_common
        {
            return true;
        }
    }
    // Bidirectional: allow worktree sessions to read files in the same repo's primary checkout
    // or another linked worktree sharing the exact same canonical `.git` common dir.
    let is_primary_checkout_target = cwd_common
        .parent()
        .is_some_and(|primary_root| raw_canon_target.starts_with(primary_root));
    if (is_primary_checkout_target || raw_canon_cwd != raw_canon_target)
        && let Some(target_common) = resolve_git_common_dir(&raw_canon_target, None)
        && target_common == cwd_common
    {
        return true;
    }
    false
}

#[cfg(unix)]
pub(crate) fn unix_o_nofollow_flag() -> Option<i32> {
    #[cfg(any(
        target_os = "macos",
        target_os = "ios",
        target_os = "freebsd",
        target_os = "openbsd",
        target_os = "netbsd",
        target_os = "dragonfly"
    ))]
    {
        Some(0x0100)
    }
    #[cfg(all(
        target_os = "linux",
        any(target_arch = "x86_64", target_arch = "x86", target_arch = "riscv64")
    ))]
    {
        Some(0x20000)
    }
    #[cfg(all(target_os = "linux", any(target_arch = "aarch64", target_arch = "arm")))]
    {
        // Linux arm/aarch64 `O_NOFOLLOW` is octal 0100000 (0x8000); 0x10000 is `O_DIRECT`.
        Some(0o100000)
    }
    #[cfg(not(any(
        target_os = "macos",
        target_os = "ios",
        target_os = "freebsd",
        target_os = "openbsd",
        target_os = "netbsd",
        target_os = "dragonfly",
        all(
            target_os = "linux",
            any(
                target_arch = "x86_64",
                target_arch = "x86",
                target_arch = "riscv64",
                target_arch = "aarch64",
                target_arch = "arm"
            )
        )
    )))]
    {
        None
    }
}

/// Open a canonicalized regular file with `O_NOFOLLOW` (where supported) and verify via `fstat`
/// on the opened handle + pre/post `symlink_metadata` `(dev, ino)` identity checks that no
/// symlink swap occurred between containment validation and open.
pub(crate) async fn open_validated_regular_file_async(
    canonical: &Path,
    trimmed: &str,
) -> Result<(tokio::fs::File, std::fs::Metadata), String> {
    let lmeta_before = tokio::fs::symlink_metadata(canonical)
        .await
        .map_err(|e| format!("Cannot read `{trimmed}`: {e}"))?;
    if lmeta_before.file_type().is_symlink() {
        return Err(format!(
            "Access denied: `{trimmed}` resolved to a symlink during open"
        ));
    }
    if !lmeta_before.is_file() {
        return Err(format!("`{trimmed}` is not a regular file"));
    }

    let mut opts = tokio::fs::OpenOptions::new();
    opts.read(true);
    #[cfg(unix)]
    if let Some(flag) = unix_o_nofollow_flag() {
        opts.custom_flags(flag);
    }
    let file = opts
        .open(canonical)
        .await
        .map_err(|e| format!("Failed opening `{trimmed}`: {e}"))?;
    let fmeta = file
        .metadata()
        .await
        .map_err(|e| format!("Cannot inspect `{trimmed}`: {e}"))?;
    if !fmeta.is_file() {
        return Err(format!("`{trimmed}` is not a regular file"));
    }

    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        let lmeta_after = tokio::fs::symlink_metadata(canonical)
            .await
            .map_err(|e| format!("Cannot verify `{trimmed}`: {e}"))?;
        if lmeta_after.file_type().is_symlink()
            || fmeta.dev() != lmeta_before.dev()
            || fmeta.ino() != lmeta_before.ino()
            || fmeta.dev() != lmeta_after.dev()
            || fmeta.ino() != lmeta_after.ino()
        {
            return Err(format!(
                "Access denied: `{trimmed}` changed during validation"
            ));
        }
    }

    Ok((file, fmeta))
}

fn managed_attachment_roots(
    home: Option<&Path>,
    extra_attachments_dir: Option<&Path>,
) -> Vec<PathBuf> {
    let mut roots = Vec::new();
    if let Some(extra) = extra_attachments_dir {
        roots.push(extra.to_path_buf());
    }
    for oh in resolve_orbit_home_candidates(home, extra_attachments_dir) {
        let att = oh.join("attachments");
        if !roots.contains(&att) {
            roots.push(att);
        }
    }
    roots
}

fn managed_agent_artifact_roots(home: Option<&Path>) -> Vec<PathBuf> {
    let mut roots = Vec::new();
    if let Some(h) = home {
        roots.push(h.join(".gemini").join("antigravity-cli").join("brain"));
        roots.push(h.join(".gemini").join("antigravity").join("brain"));
        roots.push(h.join(".claude").join("projects"));
        roots.push(h.join(".claude").join("plans"));
    }
    roots.push(std::env::temp_dir().join("claude"));
    let tmp_claude = PathBuf::from("/tmp/claude");
    if !roots.contains(&tmp_claude) {
        roots.push(tmp_claude);
    }
    roots
}

async fn resolve_managed_artifact_access_for_canonical(
    canonical: &Path,
    home: Option<&Path>,
    extra_attachments_dir: Option<&Path>,
) -> Option<ResolvedFileAccess> {
    for root in managed_attachment_roots(home, extra_attachments_dir) {
        if let Ok(canon_root) = crate::platform::canonicalize_clean_async(&root).await
            && canonical.starts_with(&canon_root)
        {
            return Some(ResolvedFileAccess::standard(canonical.to_path_buf()));
        }
    }

    let is_secret_or_git = is_any_git_component(canonical)
        || canonical
            .file_name()
            .and_then(|n| n.to_str())
            .is_some_and(|name| {
                orbit_store::temp_refs::is_sensitive_secret_filename(&name.to_ascii_lowercase())
            });
    if is_secret_or_git {
        return None;
    }

    for root in managed_agent_artifact_roots(home) {
        if let Ok(canon_root) = crate::platform::canonicalize_clean_async(&root).await
            && canonical.starts_with(&canon_root)
        {
            return Some(ResolvedFileAccess::standard(canonical.to_path_buf()));
        }
    }

    let orbit_homes = resolve_orbit_home_candidates(home, extra_attachments_dir);
    let orbit_home_refs: Vec<&Path> = orbit_homes.iter().map(PathBuf::as_path).collect();
    if orbit_store::temp_refs::is_safe_account_slot_artifact_path_with(
        canonical,
        &orbit_home_refs,
        cfg!(windows),
    ) {
        return Some(ResolvedFileAccess::referenced_file(canonical.to_path_buf()));
    }

    None
}

/// Resolve a path that points directly into an explicitly allowed read-only agent artifact/log
/// root (such as `$ORBIT_HOME/attachments`, default or account-slot Antigravity `brain/`, or
/// Claude Code `projects/` / `plans/` outputs) even when `cwd` is `"~"` or outside that root.
/// Managed worktrees are NOT included here; they are strictly scoped to the same Git repository as
/// `cwd` in [`resolve_contained_file_access_with_roots`].
async fn resolve_managed_artifact_file_if_allowed(
    trimmed: &str,
    allow_managed_artifacts: bool,
    home: Option<&Path>,
    extra_attachments_dir: Option<&Path>,
) -> Option<ResolvedFileAccess> {
    if !allow_managed_artifacts {
        return None;
    }
    let candidate = if let Some(rest) = trimmed
        .strip_prefix("~/")
        .or_else(|| trimmed.strip_prefix(r"~\"))
    {
        home?.join(rest)
    } else {
        let p = Path::new(trimmed);
        if !p.is_absolute() {
            return None;
        }
        p.to_path_buf()
    };

    let canonical = crate::platform::canonicalize_clean_async(&candidate)
        .await
        .ok()?;
    let access =
        resolve_managed_artifact_access_for_canonical(&canonical, home, extra_attachments_dir)
            .await?;
    if access.require_current_user_owner {
        let lmeta = tokio::fs::symlink_metadata(&candidate).await.ok()?;
        if lmeta.file_type().is_symlink() || !lmeta.is_file() {
            return None;
        }
    }
    Some(access)
}

async fn resolve_registered_root_file_if_allowed(
    trimmed: &str,
    allow_managed_artifacts: bool,
    extra_allowed_roots: &[PathBuf],
    home: Option<&Path>,
    extra_attachments_dir: Option<&Path>,
) -> Option<PathBuf> {
    if !allow_managed_artifacts || extra_allowed_roots.is_empty() {
        return None;
    }
    let candidate = if let Some(rest) = trimmed
        .strip_prefix("~/")
        .or_else(|| trimmed.strip_prefix(r"~\"))
    {
        home?.join(rest)
    } else {
        let p = Path::new(trimmed);
        if !p.is_absolute() {
            return None;
        }
        p.to_path_buf()
    };
    if candidate
        .components()
        .any(|c| matches!(c, Component::ParentDir))
    {
        return None;
    }
    let canonical = crate::platform::canonicalize_clean_async(&candidate)
        .await
        .ok()?;
    if is_sensitive_read_only_path(&canonical, home, extra_attachments_dir) {
        return None;
    }
    let canon_home =
        home.map(|h| crate::platform::canonicalize_clean(h).unwrap_or_else(|_| h.to_path_buf()));
    let orbit_homes = resolve_orbit_home_candidates(home, extra_attachments_dir);
    for root in extra_allowed_roots {
        let Ok(canon_root) = crate::platform::canonicalize_clean_async(root).await else {
            continue;
        };
        if crate::platform::is_filesystem_root_path(&canon_root)
            || canon_home.as_ref().is_some_and(|ch| canon_root == *ch)
            || orbit_homes.contains(&canon_root)
        {
            continue;
        }
        if canonical.starts_with(&canon_root) && !is_path_inside_git(&canon_root, &canonical) {
            return Some(canonical);
        }
    }
    None
}

/// Additional read-only authorization scopes permitted when resolving workspace file reads.
#[derive(Debug, Default, Clone, Copy)]
pub struct WorkspaceFileReadScope<'a> {
    pub extra_attachments_dir: Option<&'a Path>,
    pub extra_allowed_roots: &'a [PathBuf],
    /// Exact canonicalized system-temp regular files authorized read-only because an agent
    /// session on this host explicitly referenced them in structured timeline metadata.
    pub extra_allowed_temp_files: &'a [PathBuf],
    /// Exact canonicalized regular files (owned by the current user, excluding sensitive
    /// directories/files and `.git` internals) authorized read-only because an agent session
    /// on this host explicitly referenced them in structured timeline metadata.
    pub extra_allowed_referenced_files: &'a [PathBuf],
    /// Exact canonicalized regular media files authorized read-only ONLY after 4 KiB
    /// magic-byte sniffing confirms viewer-safe media, because an agent message linked them.
    pub extra_allowed_media_files: &'a [PathBuf],
}

fn is_any_git_component(path: &Path) -> bool {
    path.components().any(|c| match c {
        Component::Normal(part) => part.to_string_lossy().eq_ignore_ascii_case(".git"),
        _ => false,
    })
}

async fn resolve_allowed_temp_file_if_authorized(
    trimmed: &str,
    allow_managed_artifacts: bool,
    extra_allowed_temp_files: &[PathBuf],
    home: Option<&Path>,
    extra_attachments_dir: Option<&Path>,
) -> Option<PathBuf> {
    if !allow_managed_artifacts || extra_allowed_temp_files.is_empty() {
        return None;
    }
    let candidate = Path::new(trimmed);
    if !candidate.is_absolute()
        || candidate
            .components()
            .any(|c| matches!(c, Component::ParentDir))
    {
        return None;
    }
    let lmeta_cand = tokio::fs::symlink_metadata(candidate).await.ok()?;
    if lmeta_cand.file_type().is_symlink() || !lmeta_cand.is_file() {
        return None;
    }
    let canonical = crate::platform::canonicalize_clean_async(candidate)
        .await
        .ok()?;
    if !orbit_store::temp_refs::is_path_strictly_inside_system_temp(&canonical) {
        return None;
    }
    if is_sensitive_read_only_path(&canonical, home, extra_attachments_dir)
        || is_any_git_component(&canonical)
    {
        return None;
    }
    let lmeta_canon = tokio::fs::symlink_metadata(&canonical).await.ok()?;
    if lmeta_canon.file_type().is_symlink() || !lmeta_canon.is_file() {
        return None;
    }
    #[cfg(unix)]
    if !orbit_store::temp_refs::is_metadata_owned_by_current_unix_user(&lmeta_canon) {
        return None;
    }
    extra_allowed_temp_files
        .iter()
        .any(|allowed| allowed == &canonical)
        .then_some(canonical)
}

async fn resolve_allowed_referenced_file_if_authorized(
    trimmed: &str,
    allow_managed_artifacts: bool,
    allowed_files: &[PathBuf],
    home: Option<&Path>,
    extra_attachments_dir: Option<&Path>,
) -> Option<PathBuf> {
    if !allow_managed_artifacts || allowed_files.is_empty() {
        return None;
    }
    let candidate = if let Some(rest) = trimmed
        .strip_prefix("~/")
        .or_else(|| trimmed.strip_prefix(r"~\"))
    {
        home?.join(rest)
    } else {
        let p = Path::new(trimmed);
        if !p.is_absolute() {
            return None;
        }
        p.to_path_buf()
    };
    if candidate
        .components()
        .any(|c| matches!(c, Component::ParentDir))
    {
        return None;
    }
    let lmeta_cand = tokio::fs::symlink_metadata(&candidate).await.ok()?;
    if lmeta_cand.file_type().is_symlink() || !lmeta_cand.is_file() {
        return None;
    }
    let canonical = crate::platform::canonicalize_clean_async(&candidate)
        .await
        .ok()?;
    if is_sensitive_read_only_path(&canonical, home, extra_attachments_dir)
        || is_any_git_component(&canonical)
    {
        return None;
    }
    let lmeta_canon = tokio::fs::symlink_metadata(&canonical).await.ok()?;
    if lmeta_canon.file_type().is_symlink() || !lmeta_canon.is_file() {
        return None;
    }
    #[cfg(unix)]
    if !orbit_store::temp_refs::is_metadata_owned_by_current_unix_user(&lmeta_canon) {
        return None;
    }
    allowed_files
        .iter()
        .any(|allowed| allowed == &canonical)
        .then_some(canonical)
}

struct ResolvedFileAccess {
    canonical: PathBuf,
    require_media_sniff: bool,
    require_current_user_owner: bool,
}

impl ResolvedFileAccess {
    fn standard(canonical: PathBuf) -> Self {
        Self {
            canonical,
            require_media_sniff: false,
            require_current_user_owner: false,
        }
    }

    fn referenced_file(canonical: PathBuf) -> Self {
        Self {
            canonical,
            require_media_sniff: false,
            require_current_user_owner: true,
        }
    }

    fn referenced_media(canonical: PathBuf) -> Self {
        Self {
            canonical,
            require_media_sniff: true,
            require_current_user_owner: true,
        }
    }
}

async fn resolve_extra_file_access(
    trimmed: &str,
    allow_managed_artifacts: bool,
    scope: WorkspaceFileReadScope<'_>,
    home: Option<&Path>,
) -> Option<ResolvedFileAccess> {
    if let Some(reg_path) = resolve_registered_root_file_if_allowed(
        trimmed,
        allow_managed_artifacts,
        scope.extra_allowed_roots,
        home,
        scope.extra_attachments_dir,
    )
    .await
    {
        return Some(ResolvedFileAccess::standard(reg_path));
    }
    if let Some(temp_path) = resolve_allowed_temp_file_if_authorized(
        trimmed,
        allow_managed_artifacts,
        scope.extra_allowed_temp_files,
        home,
        scope.extra_attachments_dir,
    )
    .await
    {
        return Some(ResolvedFileAccess::referenced_file(temp_path));
    }
    if let Some(ref_path) = resolve_allowed_referenced_file_if_authorized(
        trimmed,
        allow_managed_artifacts,
        scope.extra_allowed_referenced_files,
        home,
        scope.extra_attachments_dir,
    )
    .await
    {
        return Some(ResolvedFileAccess::referenced_file(ref_path));
    }
    if let Some(media_path) = resolve_allowed_referenced_file_if_authorized(
        trimmed,
        allow_managed_artifacts,
        scope.extra_allowed_media_files,
        home,
        scope.extra_attachments_dir,
    )
    .await
    {
        return Some(ResolvedFileAccess::referenced_media(media_path));
    }
    None
}

async fn resolve_contained_file_access(
    cwd: &Path,
    raw_path: &str,
    allow_managed_artifacts: bool,
    scope: WorkspaceFileReadScope<'_>,
) -> Result<ResolvedFileAccess, String> {
    let home = crate::platform::resolve_user_home_dir();
    let worktree_roots = ManagedWorktreeRoots::from_env(home.as_deref());
    resolve_contained_file_access_with_roots(
        cwd,
        raw_path,
        allow_managed_artifacts,
        &worktree_roots,
        scope,
    )
    .await
}

/// Resolve a canonical file path strictly contained inside `cwd` (or an explicitly allowed
/// read-only agent artifact/log root, same-repository managed worktree/primary checkout,
/// registered project root, or agent-referenced file when `allow_managed_artifacts` is
/// true), blocking path-traversal, credential stores, and symlink escapes.
#[cfg(test)]
async fn resolve_contained_file_path(
    cwd: &Path,
    raw_path: &str,
    allow_managed_artifacts: bool,
    scope: WorkspaceFileReadScope<'_>,
) -> Result<PathBuf, String> {
    resolve_contained_file_access(cwd, raw_path, allow_managed_artifacts, scope)
        .await
        .map(|access| access.canonical)
}

#[cfg(test)]
async fn resolve_contained_file_path_with_roots(
    cwd: &Path,
    raw_path: &str,
    allow_managed_artifacts: bool,
    worktree_roots: &ManagedWorktreeRoots,
    scope: WorkspaceFileReadScope<'_>,
) -> Result<PathBuf, String> {
    resolve_contained_file_access_with_roots(
        cwd,
        raw_path,
        allow_managed_artifacts,
        worktree_roots,
        scope,
    )
    .await
    .map(|access| access.canonical)
}

async fn resolve_contained_file_access_with_roots(
    cwd: &Path,
    raw_path: &str,
    allow_managed_artifacts: bool,
    worktree_roots: &ManagedWorktreeRoots,
    scope: WorkspaceFileReadScope<'_>,
) -> Result<ResolvedFileAccess, String> {
    let normalized = orbit_protocol::media::normalize_media_path_input(raw_path);
    let trimmed = normalized.trim();
    if trimmed.is_empty() {
        return Err("File path cannot be empty".to_string());
    }

    let home = crate::platform::resolve_user_home_dir();
    if let Some(artifact_access) = resolve_managed_artifact_file_if_allowed(
        trimmed,
        allow_managed_artifacts,
        home.as_deref(),
        scope.extra_attachments_dir,
    )
    .await
    {
        return Ok(artifact_access);
    }

    let canonical_cwd = match crate::platform::canonicalize_clean_async(cwd).await {
        Ok(c) => c,
        Err(e) => {
            if let Some(extra) =
                resolve_extra_file_access(trimmed, allow_managed_artifacts, scope, home.as_deref())
                    .await
            {
                return Ok(extra);
            }
            return Err(format!("Workspace directory unavailable: {e}"));
        }
    };

    let candidate = if let Some(rest) = trimmed
        .strip_prefix("~/")
        .or_else(|| trimmed.strip_prefix(r"~\"))
    {
        home.as_deref()
            .map(|h| h.join(rest))
            .ok_or_else(|| "Cannot resolve home directory".to_string())?
    } else {
        let p = Path::new(trimmed);
        if p.is_absolute() {
            p.to_path_buf()
        } else {
            if p.components()
                .any(|c| matches!(c, Component::ParentDir | Component::Prefix(_)))
            {
                return Err(format!("Path `{trimmed}` escapes the workspace directory"));
            }
            canonical_cwd.join(p)
        }
    };

    let canonical = match crate::platform::canonicalize_clean_async(&candidate).await {
        Ok(canon) => canon,
        Err(orig_err) => {
            if allow_managed_artifacts
                && let Some(rel) =
                    extract_deleted_worktree_relative_path(&candidate, worktree_roots)
                && let Ok(fallback) =
                    crate::platform::canonicalize_clean_async(&canonical_cwd.join(&rel)).await
                && fallback.starts_with(&canonical_cwd)
            {
                return Ok(ResolvedFileAccess::standard(fallback));
            }
            return Err(format!("Cannot read `{trimmed}`: {orig_err}"));
        }
    };

    if canonical.starts_with(&canonical_cwd) {
        return Ok(ResolvedFileAccess::standard(canonical));
    }

    if allow_managed_artifacts {
        if let Some(artifact_access) = resolve_managed_artifact_access_for_canonical(
            &canonical,
            home.as_deref(),
            scope.extra_attachments_dir,
        )
        .await
        {
            let leaf_ok = if artifact_access.require_current_user_owner {
                tokio::fs::symlink_metadata(&candidate)
                    .await
                    .ok()
                    .is_some_and(|m| !m.file_type().is_symlink() && m.is_file())
            } else {
                true
            };
            if leaf_ok {
                return Ok(artifact_access);
            }
        }
        if is_same_repo_worktree_file(
            &canonical_cwd,
            &canonical,
            worktree_roots,
            home.as_deref(),
            scope.extra_attachments_dir,
        ) {
            return Ok(ResolvedFileAccess::standard(canonical));
        }
        if let Some(extra) =
            resolve_extra_file_access(trimmed, allow_managed_artifacts, scope, home.as_deref())
                .await
        {
            return Ok(extra);
        }
    }

    Err(format!(
        "Access denied: `{trimmed}` is outside the workspace directory"
    ))
}

async fn compute_workspace_file_writable(
    cwd: &Path,
    trimmed: &str,
    canonical: &Path,
    meta: &std::fs::Metadata,
) -> bool {
    // Mutations strictly require relative workspace paths; never mark absolute or `~/` reads writable.
    if trimmed.is_empty()
        || trimmed.starts_with('/')
        || trimmed == "~"
        || trimmed.starts_with("~/")
        || Path::new(trimmed).is_absolute()
    {
        return false;
    }
    if !is_metadata_writable(meta) {
        return false;
    }
    let Ok(canonical_cwd) = crate::platform::canonicalize_clean_async(cwd).await else {
        return false;
    };
    if !canonical.starts_with(&canonical_cwd) || is_path_inside_git(&canonical_cwd, canonical) {
        return false;
    }
    let direct_candidate = canonical_cwd.join(Path::new(trimmed));
    if let Ok(sym_meta) = tokio::fs::symlink_metadata(&direct_candidate).await
        && sym_meta.file_type().is_symlink()
    {
        return false;
    }
    true
}

/// Read a single workspace file safely on the host (UTF-8 source/text, raster image, PDF,
/// audio, video base64, or binary marker).
pub async fn read_workspace_file(
    cwd: &Path,
    raw_path: &str,
    max_bytes: Option<u64>,
) -> Result<WorkspaceFilePayload, String> {
    read_workspace_file_with_attachments_dir(cwd, raw_path, max_bytes, None).await
}

async fn stream_file_sha256_hex(
    file: &mut tokio::fs::File,
    max_hash_bytes: u64,
    trimmed: &str,
) -> Result<Option<String>, String> {
    use std::fmt::Write as _;
    file.seek(SeekFrom::Start(0))
        .await
        .map_err(|e| format!("Failed seeking `{trimmed}`: {e}"))?;
    let mut hasher = Sha256::new();
    let mut chunk = vec![0u8; 64 * 1024];
    let mut total: u64 = 0;
    loop {
        let n = file
            .read(&mut chunk)
            .await
            .map_err(|e| format!("Failed hashing `{trimmed}`: {e}"))?;
        if n == 0 {
            break;
        }
        total = total.saturating_add(n as u64);
        if total > max_hash_bytes {
            return Ok(None);
        }
        hasher.update(&chunk[..n]);
    }
    let digest = hasher.finalize();
    let mut out = String::with_capacity(64);
    for b in digest {
        let _ = write!(&mut out, "{b:02x}");
    }
    Ok(Some(out))
}

/// Read a single workspace or staged attachment file safely on the host, strictly enforcing
/// canonicalized containment inside `cwd` or managed artifact/attachment roots.
pub async fn read_workspace_file_with_attachments_dir(
    cwd: &Path,
    raw_path: &str,
    max_bytes: Option<u64>,
    extra_attachments_dir: Option<&Path>,
) -> Result<WorkspaceFilePayload, String> {
    read_workspace_file_chunk_with_attachments_dir(
        cwd,
        raw_path,
        None,
        max_bytes,
        None,
        extra_attachments_dir,
    )
    .await
}

/// Read a single workspace file or bounded UTF-8 text chunk safely on the host, supporting
/// `offset_bytes` continuation bound to `expected_etag` for multi-megabyte text files.
pub async fn read_workspace_file_chunk_with_attachments_dir(
    cwd: &Path,
    raw_path: &str,
    offset_bytes: Option<u64>,
    max_bytes: Option<u64>,
    expected_etag: Option<&str>,
    extra_attachments_dir: Option<&Path>,
) -> Result<WorkspaceFilePayload, String> {
    read_workspace_file_chunk_with_roots(
        cwd,
        raw_path,
        offset_bytes,
        max_bytes,
        expected_etag,
        extra_attachments_dir,
        &[],
    )
    .await
}

/// Read a single workspace file or bounded UTF-8 text chunk safely on the host, also permitting
/// read-only access into explicit host-authorized project roots (`extra_allowed_roots`) for
/// absolute or `~/` file paths while strictly blocking sensitive credential directories.
pub async fn read_workspace_file_chunk_with_roots(
    cwd: &Path,
    raw_path: &str,
    offset_bytes: Option<u64>,
    max_bytes: Option<u64>,
    expected_etag: Option<&str>,
    extra_attachments_dir: Option<&Path>,
    extra_allowed_roots: &[PathBuf],
) -> Result<WorkspaceFilePayload, String> {
    read_workspace_file_chunk_with_scope(
        cwd,
        raw_path,
        offset_bytes,
        max_bytes,
        expected_etag,
        WorkspaceFileReadScope {
            extra_attachments_dir,
            extra_allowed_roots,
            ..Default::default()
        },
    )
    .await
}

/// Read a single workspace file or bounded UTF-8 text chunk safely on the host using an explicit
/// [`WorkspaceFileReadScope`], permitting read-only access into agent-referenced temporary files
/// alongside workspace, attachment, worktree, and registered host roots.
pub async fn read_workspace_file_chunk_with_scope(
    cwd: &Path,
    raw_path: &str,
    offset_bytes: Option<u64>,
    max_bytes: Option<u64>,
    expected_etag: Option<&str>,
    scope: WorkspaceFileReadScope<'_>,
) -> Result<WorkspaceFilePayload, String> {
    let trimmed = raw_path.trim();
    let access = resolve_contained_file_access(cwd, trimmed, true, scope).await?;
    let canonical = access.canonical;
    let (mut file, meta) = open_validated_regular_file_async(&canonical, trimmed).await?;
    #[cfg(unix)]
    if access.require_current_user_owner
        && !orbit_store::temp_refs::is_metadata_owned_by_current_unix_user(&meta)
    {
        return Err(format!(
            "Access denied: `{trimmed}` is not owned by the current user"
        ));
    }

    let size_bytes = meta.len();
    let mtime_unix_ms = metadata_mtime_unix_ms(&meta);
    let writable = compute_workspace_file_writable(cwd, trimmed, &canonical, &meta).await;
    let resolved_path = canonical.to_string_lossy().to_string();
    let start_offset = offset_bytes.unwrap_or(0);
    let clean_expected_etag = expected_etag.map(str::trim).filter(|s| !s.is_empty());

    // Chunked text continuation (`offset_bytes > 0`): validate live full-file ETag first so
    // disk mutations never silently stitch stale and new halves together.
    if start_offset > 0 {
        if access.require_media_sniff {
            return Err(format!(
                "Access denied: `{trimmed}` is outside the workspace directory"
            ));
        }
        if start_offset > CHUNKED_READ_MAX_FILE_BYTES {
            return Err(format!(
                "Chunk offset `{start_offset}` exceeds maximum chunked read limit ({CHUNKED_READ_MAX_FILE_BYTES} bytes)"
            ));
        }
        let live_etag = if size_bytes <= CHUNKED_READ_MAX_FILE_BYTES {
            stream_file_sha256_hex(&mut file, CHUNKED_READ_MAX_FILE_BYTES, trimmed).await?
        } else {
            None
        };
        if let Some(exp) = clean_expected_etag
            && live_etag.as_deref() != Some(exp)
        {
            return Ok(WorkspaceFilePayload {
                resolved_path,
                content_kind: "text".to_string(),
                mime_type: Some("text/plain".to_string()),
                content: String::new(),
                size_bytes,
                truncated: true,
                etag: live_etag,
                mtime_unix_ms,
                writable,
                line_ending: None,
                offset_bytes: start_offset,
                next_offset_bytes: start_offset,
                etag_mismatch: true,
            });
        }
        if start_offset >= size_bytes {
            return Ok(WorkspaceFilePayload {
                resolved_path,
                content_kind: "text".to_string(),
                mime_type: Some("text/plain".to_string()),
                content: String::new(),
                size_bytes,
                truncated: false,
                etag: live_etag,
                mtime_unix_ms,
                writable,
                line_ending: None,
                offset_bytes: start_offset,
                next_offset_bytes: size_bytes,
                etag_mismatch: false,
            });
        }
        let remaining_allowed = CHUNKED_READ_MAX_FILE_BYTES.saturating_sub(start_offset);
        let cap = max_bytes
            .unwrap_or(DEFAULT_MAX_READ_BYTES)
            .clamp(4096, HARD_MAX_READ_BYTES)
            .min(remaining_allowed);
        file.seek(SeekFrom::Start(start_offset))
            .await
            .map_err(|e| format!("Failed seeking `{trimmed}`: {e}"))?;
        let mut buf = Vec::new();
        (&mut file)
            .take(cap.saturating_add(1))
            .read_to_end(&mut buf)
            .await
            .map_err(|e| format!("Failed reading chunk of `{trimmed}`: {e}"))?;
        let has_more_raw =
            (buf.len() as u64) > cap || start_offset.saturating_add(buf.len() as u64) < size_bytes;
        if (buf.len() as u64) > cap {
            buf.truncate(cap as usize);
        }
        if buf.contains(&0) {
            return Ok(WorkspaceFilePayload {
                resolved_path,
                content_kind: "binary".to_string(),
                mime_type: None,
                content: String::new(),
                size_bytes,
                truncated: has_more_raw || start_offset > 0,
                etag: live_etag,
                mtime_unix_ms,
                writable: if start_offset > 0 { false } else { writable },
                line_ending: None,
                offset_bytes: start_offset,
                next_offset_bytes: start_offset,
                etag_mismatch: false,
            });
        }
        let text = match String::from_utf8(buf) {
            Ok(s) => s,
            Err(err) => {
                let is_incomplete_tail = err.utf8_error().error_len().is_none();
                let valid_up_to = err.utf8_error().valid_up_to();
                let raw = err.into_bytes();
                if has_more_raw && is_incomplete_tail {
                    String::from_utf8_lossy(&raw[..valid_up_to]).into_owned()
                } else {
                    return Ok(WorkspaceFilePayload {
                        resolved_path,
                        content_kind: "binary".to_string(),
                        mime_type: None,
                        content: String::new(),
                        size_bytes,
                        truncated: has_more_raw || start_offset > 0,
                        etag: live_etag,
                        mtime_unix_ms,
                        writable: if start_offset > 0 { false } else { writable },
                        line_ending: None,
                        offset_bytes: start_offset,
                        next_offset_bytes: start_offset,
                        etag_mismatch: false,
                    });
                }
            }
        };
        let next_offset_bytes = start_offset.saturating_add(text.len() as u64);
        let truncated = next_offset_bytes < size_bytes;
        let line_ending = Some(detect_line_ending(&text));
        return Ok(WorkspaceFilePayload {
            resolved_path,
            content_kind: "text".to_string(),
            mime_type: Some("text/plain".to_string()),
            content: text,
            size_bytes,
            truncated,
            etag: live_etag,
            mtime_unix_ms,
            writable,
            line_ending,
            offset_bytes: start_offset,
            next_offset_bytes,
            etag_mismatch: false,
        });
    }

    // Read a bounded 4 KiB header first so images, PDF, audio, and video files are classified
    // by magic bytes (never blindly by extension) without allocating tens of megabytes in memory.
    let mut header_buf =
        Vec::with_capacity((size_bytes as usize).min(MEDIA_SNIFF_PROBE_BYTES as usize));
    (&mut file)
        .take(MEDIA_SNIFF_PROBE_BYTES)
        .read_to_end(&mut header_buf)
        .await
        .map_err(|e| format!("Failed reading `{trimmed}`: {e}"))?;

    let filename_hint = canonical.file_name().and_then(|n| n.to_str());
    if let Some(sniffed) =
        orbit_protocol::media::sniff_media_or_viewer_image_mime(&header_buf, filename_hint)
    {
        let cap = match sniffed.modality {
            orbit_protocol::media::AttachmentModality::Image => max_bytes
                .unwrap_or(IMAGE_MAX_READ_BYTES)
                .clamp(4096, IMAGE_MAX_READ_BYTES),
            orbit_protocol::media::AttachmentModality::Pdf
            | orbit_protocol::media::AttachmentModality::Audio
            | orbit_protocol::media::AttachmentModality::Video => max_bytes
                .unwrap_or(MEDIA_MAX_READ_BYTES)
                .clamp(4096, MEDIA_MAX_READ_BYTES),
        };
        let kind_str = sniffed.modality.as_str().to_string();
        if size_bytes > cap {
            return Ok(WorkspaceFilePayload {
                resolved_path,
                content_kind: kind_str,
                mime_type: Some(sniffed.mime_type.to_string()),
                content: String::new(),
                size_bytes,
                truncated: true,
                etag: None,
                mtime_unix_ms,
                writable,
                line_ending: None,
                offset_bytes: 0,
                next_offset_bytes: 0,
                etag_mismatch: false,
            });
        }
        let mut bytes = header_buf;
        let remaining_cap = cap.saturating_sub(bytes.len() as u64).saturating_add(1);
        (&mut file)
            .take(remaining_cap)
            .read_to_end(&mut bytes)
            .await
            .map_err(|e| format!("Failed reading media `{trimmed}`: {e}"))?;
        if (bytes.len() as u64) > cap {
            return Ok(WorkspaceFilePayload {
                resolved_path,
                content_kind: kind_str,
                mime_type: Some(sniffed.mime_type.to_string()),
                content: String::new(),
                size_bytes: bytes.len() as u64,
                truncated: true,
                etag: None,
                mtime_unix_ms,
                writable,
                line_ending: None,
                offset_bytes: 0,
                next_offset_bytes: 0,
                etag_mismatch: false,
            });
        }
        let etag = Some(sha256_hex(&bytes));
        let final_len = bytes.len() as u64;
        return Ok(WorkspaceFilePayload {
            resolved_path,
            content_kind: kind_str,
            mime_type: Some(sniffed.mime_type.to_string()),
            content: B64.encode(&bytes),
            size_bytes: final_len,
            truncated: false,
            etag,
            mtime_unix_ms,
            writable,
            line_ending: None,
            offset_bytes: 0,
            next_offset_bytes: final_len,
            etag_mismatch: false,
        });
    }

    if access.require_media_sniff {
        return Err(format!(
            "Access denied: `{trimmed}` is outside the workspace directory"
        ));
    }

    let cap = max_bytes
        .unwrap_or(DEFAULT_MAX_READ_BYTES)
        .clamp(4096, HARD_MAX_READ_BYTES);
    let mut buf = header_buf;
    if (buf.len() as u64) <= cap {
        let remaining = cap.saturating_sub(buf.len() as u64).saturating_add(1);
        (&mut file)
            .take(remaining)
            .read_to_end(&mut buf)
            .await
            .map_err(|e| format!("Failed reading `{trimmed}`: {e}"))?;
    }

    let raw_truncated = (buf.len() as u64) > cap || size_bytes > cap;
    if (buf.len() as u64) > cap {
        buf.truncate(cap as usize);
    }
    let etag = if !raw_truncated {
        Some(sha256_hex(&buf))
    } else if size_bytes <= CHUNKED_READ_MAX_FILE_BYTES {
        stream_file_sha256_hex(&mut file, CHUNKED_READ_MAX_FILE_BYTES, trimmed).await?
    } else {
        None
    };
    if let Some(exp) = clean_expected_etag
        && etag.as_deref() != Some(exp)
    {
        return Ok(WorkspaceFilePayload {
            resolved_path,
            content_kind: "text".to_string(),
            mime_type: Some("text/plain".to_string()),
            content: String::new(),
            size_bytes,
            truncated: true,
            etag,
            mtime_unix_ms,
            writable,
            line_ending: None,
            offset_bytes: 0,
            next_offset_bytes: 0,
            etag_mismatch: true,
        });
    }
    let probe_len = buf.len().min(8192);
    if buf[..probe_len].contains(&0) {
        return Ok(WorkspaceFilePayload {
            resolved_path,
            content_kind: "binary".to_string(),
            mime_type: None,
            content: String::new(),
            size_bytes,
            truncated: raw_truncated,
            etag,
            mtime_unix_ms,
            writable,
            line_ending: None,
            offset_bytes: 0,
            next_offset_bytes: 0,
            etag_mismatch: false,
        });
    }

    // Trim incomplete trailing UTF-8 codepoint only when capped mid-character
    let text = match String::from_utf8(buf) {
        Ok(s) => s,
        Err(err) => {
            let is_incomplete_tail = err.utf8_error().error_len().is_none();
            let valid_up_to = err.utf8_error().valid_up_to();
            let raw = err.into_bytes();
            if raw_truncated && is_incomplete_tail {
                String::from_utf8_lossy(&raw[..valid_up_to]).into_owned()
            } else {
                return Ok(WorkspaceFilePayload {
                    resolved_path,
                    content_kind: "binary".to_string(),
                    mime_type: None,
                    content: String::new(),
                    size_bytes,
                    truncated: raw_truncated,
                    etag,
                    mtime_unix_ms,
                    writable,
                    line_ending: None,
                    offset_bytes: 0,
                    next_offset_bytes: 0,
                    etag_mismatch: false,
                });
            }
        }
    };
    let next_offset_bytes = text.len() as u64;
    let truncated = raw_truncated || next_offset_bytes < size_bytes;
    let line_ending = Some(detect_line_ending(&text));

    Ok(WorkspaceFilePayload {
        resolved_path,
        content_kind: "text".to_string(),
        mime_type: Some("text/plain".to_string()),
        content: text,
        size_bytes,
        truncated,
        etag,
        mtime_unix_ms,
        writable,
        line_ending,
        offset_bytes: 0,
        next_offset_bytes,
        etag_mismatch: false,
    })
}

/// Verified media descriptor returned by [`authorize_media_file_with_scope`].
#[derive(Debug, Clone)]
pub(crate) struct AuthorizedMediaDescriptor {
    pub canonical_path: PathBuf,
    pub size_bytes: u64,
    pub etag: String,
    pub mime_type: String,
    pub require_current_user_owner: bool,
}

/// Authorize a viewer-safe media file (containment, regular file, Unix owner check for
/// out-of-workspace referenced files, and 4 KiB magic-byte sniffing) without reading the file body.
pub(crate) async fn authorize_media_file_with_scope(
    cwd: &Path,
    raw_path: &str,
    scope: WorkspaceFileReadScope<'_>,
) -> Result<AuthorizedMediaDescriptor, String> {
    let trimmed = raw_path.trim();
    let access = resolve_contained_file_access(cwd, trimmed, true, scope).await?;
    let canonical = access.canonical;
    let (mut file, meta) = open_validated_regular_file_async(&canonical, trimmed).await?;
    let require_current_user_owner = access.require_current_user_owner;
    #[cfg(unix)]
    if require_current_user_owner
        && !orbit_store::temp_refs::is_metadata_owned_by_current_unix_user(&meta)
    {
        return Err(format!(
            "Access denied: `{trimmed}` is not owned by the current user"
        ));
    }

    let size_bytes = meta.len();
    if size_bytes > orbit_protocol::MAX_MEDIA_STREAM_FILE_BYTES {
        return Err(format!(
            "Media file `{trimmed}` exceeds maximum streamable size ({} bytes)",
            orbit_protocol::MAX_MEDIA_STREAM_FILE_BYTES
        ));
    }
    let mtime_unix_ms = metadata_mtime_unix_ms(&meta).unwrap_or(0);
    let etag = format!("{size_bytes:x}-{mtime_unix_ms:x}");

    let mut header_buf =
        Vec::with_capacity((size_bytes as usize).min(MEDIA_SNIFF_PROBE_BYTES as usize));
    (&mut file)
        .take(MEDIA_SNIFF_PROBE_BYTES)
        .read_to_end(&mut header_buf)
        .await
        .map_err(|e| format!("Failed sniffing media `{trimmed}`: {e}"))?;

    let filename_hint = canonical.file_name().and_then(|n| n.to_str());
    let Some(sniffed) =
        orbit_protocol::media::sniff_media_or_viewer_image_mime(&header_buf, filename_hint)
    else {
        return Err(format!("`{trimmed}` is not a supported media file"));
    };

    Ok(AuthorizedMediaDescriptor {
        canonical_path: canonical,
        size_bytes,
        etag,
        mime_type: sniffed.mime_type.to_string(),
        require_current_user_owner,
    })
}

/// Target metadata for [`read_authorized_media_range_direct`].
pub(crate) struct DirectMediaRangeTarget<'a> {
    pub canonical: &'a Path,
    pub display_label: &'a str,
    pub mime_type: &'a str,
    pub require_current_user_owner: bool,
    pub override_etag: Option<&'a str>,
}

/// Fast O(1) range read on an already-authorized canonical media file (or cached derived preview),
/// re-verifying regular file metadata, optional Unix owner check, and stat ETag on every call.
pub(crate) async fn read_authorized_media_range_direct(
    target: DirectMediaRangeTarget<'_>,
    offset_bytes: u64,
    max_bytes: u32,
    expected_etag: Option<&str>,
) -> Result<MediaRangePayload, String> {
    let DirectMediaRangeTarget {
        canonical,
        display_label,
        mime_type,
        require_current_user_owner,
        override_etag,
    } = target;
    let (mut file, meta) = open_validated_regular_file_async(canonical, display_label).await?;
    #[cfg(unix)]
    if require_current_user_owner
        && !orbit_store::temp_refs::is_metadata_owned_by_current_unix_user(&meta)
    {
        return Err(format!(
            "Access denied: `{display_label}` is not owned by the current user"
        ));
    }
    #[cfg(not(unix))]
    let _ = require_current_user_owner;

    let size_bytes = meta.len();
    if size_bytes > orbit_protocol::MAX_MEDIA_STREAM_FILE_BYTES {
        return Err(format!(
            "Media file `{display_label}` exceeds maximum streamable size ({} bytes)",
            orbit_protocol::MAX_MEDIA_STREAM_FILE_BYTES
        ));
    }
    let mtime_unix_ms = metadata_mtime_unix_ms(&meta).unwrap_or(0);
    let etag = override_etag
        .map(ToOwned::to_owned)
        .unwrap_or_else(|| format!("{size_bytes:x}-{mtime_unix_ms:x}"));

    let clean_expected = expected_etag.map(str::trim).filter(|s| !s.is_empty());
    if let Some(exp) = clean_expected
        && exp != etag
    {
        return Ok(MediaRangePayload {
            offset_bytes,
            total_size_bytes: size_bytes,
            mime_type: mime_type.to_string(),
            etag,
            eof: false,
            etag_mismatch: true,
            data: Vec::new(),
        });
    }

    if offset_bytes >= size_bytes {
        return Ok(MediaRangePayload {
            offset_bytes,
            total_size_bytes: size_bytes,
            mime_type: mime_type.to_string(),
            etag,
            eof: true,
            etag_mismatch: false,
            data: Vec::new(),
        });
    }

    let requested = if max_bytes == 0 {
        orbit_protocol::DEFAULT_MEDIA_RANGE_CHUNK_BYTES
    } else {
        max_bytes.clamp(4096, orbit_protocol::MAX_MEDIA_RANGE_CHUNK_BYTES)
    } as u64;
    let remaining = size_bytes.saturating_sub(offset_bytes);
    let to_read = requested.min(remaining) as usize;

    if offset_bytes > 0 {
        file.seek(SeekFrom::Start(offset_bytes))
            .await
            .map_err(|e| format!("Failed seeking media `{display_label}`: {e}"))?;
    }
    let mut data = Vec::with_capacity(to_read);
    (&mut file)
        .take(to_read as u64)
        .read_to_end(&mut data)
        .await
        .map_err(|e| format!("Failed reading media range `{display_label}`: {e}"))?;

    let eof = offset_bytes.saturating_add(data.len() as u64) >= size_bytes;
    Ok(MediaRangePayload {
        offset_bytes,
        total_size_bytes: size_bytes,
        mime_type: mime_type.to_string(),
        etag,
        eof,
        etag_mismatch: false,
        data,
    })
}

/// Raw binary media Range payload returned by [`read_media_range_with_scope`].
#[derive(Debug, Clone)]
pub struct MediaRangePayload {
    pub offset_bytes: u64,
    pub total_size_bytes: u64,
    pub mime_type: String,
    pub etag: String,
    pub eof: bool,
    pub etag_mismatch: bool,
    pub data: Vec<u8>,
}

/// Read an authorized byte range of a viewer-safe media file (image, video, audio, PDF)
/// directly into raw bytes with O(1) stat-based ETag validation and zero Base64 overhead.
pub async fn read_media_range_with_scope(
    cwd: &Path,
    raw_path: &str,
    offset_bytes: u64,
    max_bytes: u32,
    expected_etag: Option<&str>,
    scope: WorkspaceFileReadScope<'_>,
) -> Result<MediaRangePayload, String> {
    let trimmed = raw_path.trim();
    let access = resolve_contained_file_access(cwd, trimmed, true, scope).await?;
    let canonical = access.canonical;
    let (mut file, meta) = open_validated_regular_file_async(&canonical, trimmed).await?;
    #[cfg(unix)]
    if access.require_current_user_owner
        && !orbit_store::temp_refs::is_metadata_owned_by_current_unix_user(&meta)
    {
        return Err(format!(
            "Access denied: `{trimmed}` is not owned by the current user"
        ));
    }

    let size_bytes = meta.len();
    if size_bytes > orbit_protocol::MAX_MEDIA_STREAM_FILE_BYTES {
        return Err(format!(
            "Media file `{trimmed}` exceeds maximum streamable size ({} bytes)",
            orbit_protocol::MAX_MEDIA_STREAM_FILE_BYTES
        ));
    }
    let mtime_unix_ms = metadata_mtime_unix_ms(&meta).unwrap_or(0);
    let etag = format!("{size_bytes:x}-{mtime_unix_ms:x}");

    // Always sniff the first 4 KiB header strictly by magic bytes so arbitrary text/secret
    // files can never be streamed via the binary media endpoint.
    let mut header_buf =
        Vec::with_capacity((size_bytes as usize).min(MEDIA_SNIFF_PROBE_BYTES as usize));
    (&mut file)
        .take(MEDIA_SNIFF_PROBE_BYTES)
        .read_to_end(&mut header_buf)
        .await
        .map_err(|e| format!("Failed sniffing media `{trimmed}`: {e}"))?;

    let filename_hint = canonical.file_name().and_then(|n| n.to_str());
    let Some(sniffed) =
        orbit_protocol::media::sniff_media_or_viewer_image_mime(&header_buf, filename_hint)
    else {
        return Err(format!("`{trimmed}` is not a supported media file"));
    };

    let clean_expected = expected_etag.map(str::trim).filter(|s| !s.is_empty());
    if let Some(exp) = clean_expected
        && exp != etag
    {
        return Ok(MediaRangePayload {
            offset_bytes,
            total_size_bytes: size_bytes,
            mime_type: sniffed.mime_type.to_string(),
            etag,
            eof: false,
            etag_mismatch: true,
            data: Vec::new(),
        });
    }

    if offset_bytes >= size_bytes {
        return Ok(MediaRangePayload {
            offset_bytes,
            total_size_bytes: size_bytes,
            mime_type: sniffed.mime_type.to_string(),
            etag,
            eof: true,
            etag_mismatch: false,
            data: Vec::new(),
        });
    }

    let requested = if max_bytes == 0 {
        orbit_protocol::DEFAULT_MEDIA_RANGE_CHUNK_BYTES
    } else {
        max_bytes.clamp(4096, orbit_protocol::MAX_MEDIA_RANGE_CHUNK_BYTES)
    } as u64;
    let remaining = size_bytes.saturating_sub(offset_bytes);
    let to_read = requested.min(remaining) as usize;

    let data = if offset_bytes == 0 && to_read <= header_buf.len() {
        header_buf.truncate(to_read);
        header_buf
    } else if offset_bytes == 0 {
        let mut out = header_buf;
        let more = (to_read.saturating_sub(out.len())) as u64;
        if more > 0 {
            out.reserve(more as usize);
            (&mut file)
                .take(more)
                .read_to_end(&mut out)
                .await
                .map_err(|e| format!("Failed reading media `{trimmed}`: {e}"))?;
        }
        out
    } else {
        file.seek(SeekFrom::Start(offset_bytes))
            .await
            .map_err(|e| format!("Failed seeking media `{trimmed}`: {e}"))?;
        let mut out = Vec::with_capacity(to_read);
        (&mut file)
            .take(to_read as u64)
            .read_to_end(&mut out)
            .await
            .map_err(|e| format!("Failed reading media range `{trimmed}`: {e}"))?;
        out
    };

    let eof = offset_bytes.saturating_add(data.len() as u64) >= size_bytes;
    Ok(MediaRangePayload {
        offset_bytes,
        total_size_bytes: size_bytes,
        mime_type: sniffed.mime_type.to_string(),
        etag,
        eof,
        etag_mismatch: false,
        data,
    })
}

// --- Turn Checkpoint Snapshots & Rewind File Restoration ---

struct TempFileGuard(PathBuf);

impl Drop for TempFileGuard {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.0);
        let mut lock_os = self.0.as_os_str().to_os_string();
        lock_os.push(".lock");
        let _ = std::fs::remove_file(PathBuf::from(lock_os));
    }
}

fn is_safe_relative_repo_path(rel: &str) -> bool {
    if rel.is_empty() {
        return false;
    }
    let p = Path::new(rel);
    if p.is_absolute() {
        return false;
    }
    p.components()
        .all(|c| matches!(c, Component::Normal(_) | Component::CurDir))
}

fn is_valid_git_oid(s: &str) -> bool {
    (s.len() == 40 || s.len() == 64) && s.bytes().all(|b| b.is_ascii_hexdigit())
}

/// Strip ONLY the single trailing record terminator emitted by `git rev-parse --show-toplevel`
/// (`\n` on Unix, `\r\n` or `\n` on Windows), preserving any literal trailing space, `\r`, or
/// `\n` that is part of the POSIX directory name itself (R15-P1-1 / R16-N1).
pub(crate) fn strip_single_line_ending(raw: &str) -> &str {
    #[cfg(windows)]
    {
        raw.strip_suffix("\r\n")
            .or_else(|| raw.strip_suffix('\n'))
            .unwrap_or(raw)
    }
    #[cfg(not(windows))]
    {
        raw.strip_suffix('\n').unwrap_or(raw)
    }
}

/// Resolve Git repo root and optional relative subdir scope when `cwd` is nested inside a monorepo.
pub(crate) async fn resolve_git_scope(cwd: &Path) -> Option<(PathBuf, Option<String>)> {
    let out = tokio::time::timeout(
        Duration::from_secs(2),
        git_cmd()
            .args(["rev-parse", "--show-toplevel"])
            .current_dir(cwd)
            .kill_on_drop(true)
            .output(),
    )
    .await
    .ok()?
    .ok()?;
    if !out.status.success() {
        return None;
    }
    let stdout = String::from_utf8_lossy(&out.stdout);
    let raw = strip_single_line_ending(&stdout);
    if raw.is_empty() {
        return None;
    }
    let repo_root = PathBuf::from(raw);
    let canon_root = crate::platform::canonicalize_clean_async(&repo_root)
        .await
        .unwrap_or_else(|_| repo_root.clone());
    let canon_cwd = crate::platform::canonicalize_clean_async(cwd)
        .await
        .unwrap_or_else(|_| cwd.to_path_buf());
    let subdir_scope = canon_cwd
        .strip_prefix(&canon_root)
        .ok()
        .filter(|rel| !rel.as_os_str().is_empty())
        .map(|rel| {
            let parts: Vec<String> = rel
                .components()
                .filter_map(|c| match c {
                    Component::Normal(os) => Some(os.to_string_lossy().into_owned()),
                    _ => None,
                })
                .collect();
            parts.join("/")
        })
        .filter(|s| !s.is_empty());
    Some((canon_root, subdir_scope))
}

/// Capture an isolated Git tree snapshot of the working tree (scoped to `cwd` if inside a monorepo
/// subdirectory) using a temporary `GIT_INDEX_FILE` so the user's real `.git/index`, `HEAD`,
/// stash, and reflog are never modified.
pub async fn capture_git_tree_snapshot(cwd: &Path) -> Option<String> {
    let (repo_root, subdir_scope) = resolve_git_scope(cwd).await?;
    let tmp_index =
        std::env::temp_dir().join(format!("orbit-snap-{}.idx", Uuid::new_v4().simple()));
    let _guard = TempFileGuard(tmp_index.clone());

    let mut add_cmd = git_cmd();
    add_cmd.args(["add", "-A"]);
    if let Some(ref rel) = subdir_scope {
        add_cmd.arg("--").arg(rel);
    }
    let add_out = tokio::time::timeout(
        Duration::from_secs(3),
        add_cmd
            .env("GIT_INDEX_FILE", &tmp_index)
            .current_dir(&repo_root)
            .kill_on_drop(true)
            .output(),
    )
    .await
    .ok()?
    .ok()?;
    if !add_out.status.success() {
        return None;
    }

    let write_out = tokio::time::timeout(
        Duration::from_secs(3),
        git_cmd()
            .arg("write-tree")
            .env("GIT_INDEX_FILE", &tmp_index)
            .current_dir(&repo_root)
            .kill_on_drop(true)
            .output(),
    )
    .await
    .ok()?
    .ok()?;
    if !write_out.status.success() {
        return None;
    }

    let oid = String::from_utf8_lossy(&write_out.stdout)
        .trim()
        .to_string();
    if is_valid_git_oid(&oid) {
        Some(oid)
    } else {
        None
    }
}

const MAX_REWIND_PREVIEW_DIFF_BYTES_PER_FILE: usize = 64 * 1024;

fn normalize_safe_relative_path(raw: &str) -> Option<String> {
    let trimmed = raw.trim().replace('\\', "/");
    if trimmed.is_empty() || trimmed.contains('\0') {
        return None;
    }
    let stripped = trimmed.trim_start_matches("./");
    if stripped.is_empty() || !is_safe_relative_repo_path(stripped) {
        return None;
    }
    let first = stripped.split('/').next().unwrap_or("");
    if first == ".git" {
        return None;
    }
    // Reject embedded `..` segments or leading/trailing double slashes cleanly
    let mut parts: Vec<&str> = Vec::new();
    for seg in stripped.split('/') {
        if seg.is_empty() || seg == "." {
            continue;
        }
        if seg == ".." {
            return None;
        }
        parts.push(seg);
    }
    if parts.is_empty() {
        return None;
    }
    Some(parts.join("/"))
}

fn validate_restore_path_filter(
    restore_paths: Option<&[String]>,
    subdir_scope: Option<&str>,
) -> anyhow::Result<Option<std::collections::HashSet<String>>> {
    let Some(paths) = restore_paths else {
        return Ok(None);
    };
    let mut allowed = std::collections::HashSet::with_capacity(paths.len());
    for raw in paths {
        let Some(norm) = normalize_safe_relative_path(raw) else {
            anyhow::bail!("invalid restore path rejected by path traversal guard: {raw}");
        };
        if let Some(sub) = subdir_scope {
            let sub_clean = sub.trim_matches('/');
            let prefixed = if norm == sub_clean || norm.starts_with(&format!("{sub_clean}/")) {
                norm
            } else {
                format!("{sub_clean}/{norm}")
            };
            allowed.insert(prefixed);
        } else {
            allowed.insert(norm);
        }
    }
    Ok(Some(allowed))
}

fn repo_rel_to_workspace_rel(rel_path: &str, subdir_scope: Option<&str>) -> String {
    if let Some(sub) = subdir_scope {
        let prefix = format!("{}/", sub.trim_matches('/'));
        if let Some(rest) = rel_path.strip_prefix(&prefix) {
            return rest.to_string();
        }
    }
    rel_path.to_string()
}

fn count_diff_add_del(diff: &str) -> (u32, u32) {
    let mut additions = 0u32;
    let mut deletions = 0u32;
    for line in diff.lines() {
        if line.starts_with("+++ ") || line.starts_with("--- ") {
            continue;
        }
        if line.starts_with('+') {
            additions = additions.saturating_add(1);
        } else if line.starts_with('-') {
            deletions = deletions.saturating_add(1);
        }
    }
    (additions, deletions)
}

fn split_git_diff_by_file(raw_diff: &str) -> std::collections::HashMap<String, String> {
    let mut map = std::collections::HashMap::new();
    let mut cur_path: Option<String> = None;
    let mut cur_buf = String::new();

    let flush = |path_opt: &mut Option<String>,
                 buf: &mut String,
                 out: &mut std::collections::HashMap<String, String>| {
        if let Some(path) = path_opt.take()
            && !buf.is_empty()
        {
            let truncated = if buf.len() > MAX_REWIND_PREVIEW_DIFF_BYTES_PER_FILE {
                let mut end = MAX_REWIND_PREVIEW_DIFF_BYTES_PER_FILE;
                while end > 0 && !buf.is_char_boundary(end) {
                    end -= 1;
                }
                let mut s = buf[..end].to_string();
                s.push_str("\n... (diff preview truncated)\n");
                s
            } else {
                std::mem::take(buf)
            };
            out.insert(path, truncated);
        }
        buf.clear();
    };

    for line in raw_diff.lines() {
        if let Some(rest) = line.strip_prefix("diff --git ") {
            flush(&mut cur_path, &mut cur_buf, &mut map);
            // Parse `a/<path> b/<path>` (also handles quoted git paths cleanly)
            let parsed = rest
                .split(" b/")
                .nth(1)
                .map(|s| s.trim().trim_matches('"').to_string())
                .or_else(|| {
                    rest.split_whitespace()
                        .next()
                        .and_then(|s| s.trim_matches('"').strip_prefix("a/"))
                        .map(ToOwned::to_owned)
                });
            cur_path = parsed;
        }
        if cur_path.is_some() {
            if !cur_buf.is_empty() {
                cur_buf.push('\n');
            }
            cur_buf.push_str(line);
        }
    }
    flush(&mut cur_path, &mut cur_buf, &mut map);
    map
}

fn invert_unified_diff(diff: &str) -> String {
    let mut out = Vec::new();
    let mut old_hdr: Option<String> = None;
    for raw_line in diff.lines() {
        let line = raw_line.trim_end_matches('\r');
        if line.starts_with("--- ") {
            old_hdr = Some(line.to_string());
            continue;
        }
        if line.starts_with("+++ ") {
            let new_as_old = line.replacen("+++ ", "--- ", 1);
            out.push(new_as_old);
            if let Some(oh) = old_hdr.take() {
                out.push(oh.replacen("--- ", "+++ ", 1));
            }
            continue;
        }
        if let Some(oh) = old_hdr.take() {
            out.push(oh);
        }
        if line.starts_with("@@ ") {
            // Swap `-a,b +c,d` -> `-c,d +a,b`
            let parts: Vec<&str> = line.splitn(4, ' ').collect();
            if parts.len() >= 3
                && let (Some(minus_part), Some(plus_part)) =
                    (parts[1].strip_prefix('-'), parts[2].strip_prefix('+'))
            {
                let tail = parts.get(3).copied().unwrap_or("@@");
                out.push(format!("@@ -{plus_part} +{minus_part} {tail}"));
            } else {
                out.push(line.to_string());
            }
        } else if let Some(rest) = line.strip_prefix('+') {
            out.push(format!("-{rest}"));
        } else if let Some(rest) = line.strip_prefix('-') {
            out.push(format!("+{rest}"));
        } else {
            out.push(line.to_string());
        }
    }
    if let Some(oh) = old_hdr.take() {
        out.push(oh);
    }
    out.join("\n")
}

/// Preview the exact file-level restore actions, reverse unified diffs, and external conflict
/// warnings for rewinding a Git tree checkpoint without modifying the working tree.
pub async fn preview_git_tree_snapshot_restore(
    cwd: &Path,
    target_tree_oid: &str,
    recorded_edits: &[(String, String)],
) -> anyhow::Result<(Vec<RewindPreviewFile>, Vec<String>)> {
    if !is_valid_git_oid(target_tree_oid) {
        anyhow::bail!("invalid checkpoint tree id");
    }
    let (repo_root, subdir_scope) = resolve_git_scope(cwd)
        .await
        .ok_or_else(|| anyhow::anyhow!("workspace is not a git repository"))?;

    let type_out = git_cmd()
        .args(["cat-file", "-t", target_tree_oid])
        .current_dir(&repo_root)
        .kill_on_drop(true)
        .output()
        .await?;
    if !type_out.status.success() || String::from_utf8_lossy(&type_out.stdout).trim() != "tree" {
        anyhow::bail!("checkpoint snapshot is no longer available in git object store");
    }

    let Some(cur_tree_oid) = capture_git_tree_snapshot(cwd).await else {
        anyhow::bail!("failed to inspect current workspace state before rewind preview");
    };
    if cur_tree_oid == target_tree_oid {
        return Ok((Vec::new(), Vec::new()));
    }

    let mut status_cmd = git_cmd();
    status_cmd.args([
        "diff",
        "--name-status",
        "-z",
        "--no-renames",
        target_tree_oid,
        &cur_tree_oid,
    ]);
    if let Some(ref rel) = subdir_scope {
        status_cmd.arg("--").arg(rel);
    }
    let status_out = status_cmd
        .current_dir(&repo_root)
        .kill_on_drop(true)
        .output()
        .await?;
    if !status_out.status.success() {
        let stderr = String::from_utf8_lossy(&status_out.stderr);
        anyhow::bail!("git diff checkpoint failed: {}", stderr.trim());
    }

    // Reverse direction (`cur -> target`) shows the exact changes rewinding will apply.
    let mut diff_cmd = git_cmd();
    diff_cmd.args([
        "diff",
        "-U3",
        "--no-renames",
        "--no-color",
        &cur_tree_oid,
        target_tree_oid,
    ]);
    if let Some(ref rel) = subdir_scope {
        diff_cmd.arg("--").arg(rel);
    }
    let diff_out = diff_cmd
        .current_dir(&repo_root)
        .kill_on_drop(true)
        .output()
        .await?;
    let diffs_by_repo_rel = if diff_out.status.success() {
        split_git_diff_by_file(&String::from_utf8_lossy(&diff_out.stdout))
    } else {
        std::collections::HashMap::new()
    };

    // Map agent-recorded edits to repo-relative paths for external conflict detection.
    let canon_cwd = crate::platform::canonicalize_clean_async(cwd)
        .await
        .unwrap_or_else(|_| cwd.to_path_buf());
    let mut recorded_by_repo_rel: std::collections::HashMap<String, Vec<String>> =
        std::collections::HashMap::new();
    for (raw_path, diff) in recorded_edits {
        let p = Path::new(raw_path.trim());
        let resolved_repo_rel = if p.is_absolute() {
            p.strip_prefix(&repo_root)
                .ok()
                .map(|r| r.to_string_lossy().replace('\\', "/"))
                .or_else(|| {
                    p.strip_prefix(&canon_cwd).ok().map(|r| {
                        let rel = r.to_string_lossy().replace('\\', "/");
                        match &subdir_scope {
                            Some(sub) => format!("{}/{}", sub.trim_matches('/'), rel),
                            None => rel,
                        }
                    })
                })
        } else {
            normalize_safe_relative_path(raw_path).map(|norm| match &subdir_scope {
                Some(sub) => {
                    let sub_clean = sub.trim_matches('/');
                    if norm == sub_clean || norm.starts_with(&format!("{sub_clean}/")) {
                        norm
                    } else {
                        format!("{sub_clean}/{norm}")
                    }
                }
                None => norm,
            })
        };
        if let Some(repo_rel) = resolved_repo_rel {
            recorded_by_repo_rel
                .entry(repo_rel)
                .or_default()
                .push(diff.clone());
        }
    }

    let mut preview_files = Vec::new();
    let mut external_conflicts = Vec::new();

    let mut fields = status_out
        .stdout
        .split(|&b| b == 0)
        .filter(|slice| !slice.is_empty());
    while let (Some(status_bytes), Some(path_bytes)) = (fields.next(), fields.next()) {
        let status = String::from_utf8_lossy(status_bytes);
        let repo_rel = String::from_utf8_lossy(path_bytes).into_owned();
        if !is_safe_relative_repo_path(&repo_rel) {
            continue;
        }
        let ws_rel = repo_rel_to_workspace_rel(&repo_rel, subdir_scope.as_deref());
        let action = if status.starts_with('A') {
            "delete".to_string()
        } else if status.starts_with('D') {
            "restore".to_string()
        } else {
            "modify".to_string()
        };

        let reverse_unified_diff = diffs_by_repo_rel
            .get(&repo_rel)
            .cloned()
            .unwrap_or_default();
        let (additions, deletions) = count_diff_add_del(&reverse_unified_diff);

        let mut has_external_conflict = false;
        if !recorded_by_repo_rel.is_empty() {
            if let Some(agent_diffs) = recorded_by_repo_rel.get(&repo_rel) {
                // Verify recorded edits still match disk (unless created/deleted as a whole file).
                if action == "modify"
                    && !agent_diffs
                        .iter()
                        .any(|d| diff_header_indicates_new_file(d))
                {
                    let abs = repo_root.join(&repo_rel);
                    if let Ok(mut content) = tokio::fs::read_to_string(&abs).await {
                        for d in agent_diffs.iter().rev() {
                            if let Some(reverted) = reverse_apply_unified_diff_to_text(&content, d)
                            {
                                content = reverted;
                            } else {
                                has_external_conflict = true;
                                break;
                            }
                        }
                    }
                }
            } else {
                // Changed on disk since pre-turn checkpoint, but not in agent's recorded FileEdits.
                has_external_conflict = true;
            }
        }

        if has_external_conflict {
            external_conflicts.push(ws_rel.clone());
        }

        preview_files.push(RewindPreviewFile {
            path: ws_rel,
            action,
            additions,
            deletions,
            reverse_unified_diff,
            has_external_conflict,
        });
    }

    preview_files.sort_by(|a, b| a.path.cmp(&b.path));
    external_conflicts.sort();
    external_conflicts.dedup();
    Ok((preview_files, external_conflicts))
}

/// Preview recorded-diff fallback restoration without touching disk.
pub async fn preview_file_edit_diffs_restore(
    cwd: &Path,
    edits: &[(String, String)],
) -> (Vec<RewindPreviewFile>, Vec<String>) {
    let Ok(canonical_cwd) = crate::platform::canonicalize_clean_async(cwd).await else {
        return (Vec::new(), Vec::new());
    };

    let mut grouped: Vec<(String, PathBuf, Vec<String>)> = Vec::new();
    let mut idx_by_rel: std::collections::HashMap<String, usize> = std::collections::HashMap::new();

    for (raw_path, diff) in edits {
        let p = Path::new(raw_path.trim());
        if p.as_os_str().is_empty() {
            continue;
        }
        let candidate = if p.is_absolute() {
            p.to_path_buf()
        } else {
            let Some(norm) = normalize_safe_relative_path(raw_path) else {
                continue;
            };
            canonical_cwd.join(norm)
        };
        let Ok(sym_meta) = tokio::fs::symlink_metadata(&candidate).await else {
            continue;
        };
        if sym_meta.file_type().is_symlink() || !sym_meta.is_file() {
            continue;
        }
        let Ok(canonical_target) = crate::platform::canonicalize_clean_async(&candidate).await
        else {
            continue;
        };
        let Ok(rel) = canonical_target.strip_prefix(&canonical_cwd) else {
            continue;
        };
        let rel_str = rel.to_string_lossy().replace('\\', "/");
        if !is_safe_relative_repo_path(&rel_str) {
            continue;
        }
        if let Some(&idx) = idx_by_rel.get(&rel_str) {
            grouped[idx].2.push(diff.clone());
        } else {
            let idx = grouped.len();
            idx_by_rel.insert(rel_str.clone(), idx);
            grouped.push((rel_str, canonical_target, vec![diff.clone()]));
        }
    }

    let mut files = Vec::new();
    let mut external_conflicts = Vec::new();

    for (rel_path, canonical_target, file_diffs) in grouped {
        let creates_file = file_diffs.iter().any(|d| diff_header_indicates_new_file(d));
        let mut reverse_parts: Vec<String> = Vec::new();
        let mut has_external_conflict = false;

        if creates_file {
            if let Ok(cur) = tokio::fs::read_to_string(&canonical_target).await {
                let line_count = cur.lines().count();
                let mut diff_out = format!(
                    "diff --git a/{rel_path} b/{rel_path}\n--- a/{rel_path}\n+++ /dev/null\n@@ -1,{line_count} +0,0 @@\n"
                );
                for line in cur.lines() {
                    diff_out.push('-');
                    diff_out.push_str(line);
                    diff_out.push('\n');
                }
                reverse_parts.push(diff_out);
            }
        } else if let Ok(mut simulated) = tokio::fs::read_to_string(&canonical_target).await {
            for d in file_diffs.iter().rev() {
                if let Some(reverted) = reverse_apply_unified_diff_to_text(&simulated, d) {
                    simulated = reverted;
                    reverse_parts.push(invert_unified_diff(d));
                } else {
                    has_external_conflict = true;
                    reverse_parts.push(invert_unified_diff(d));
                }
            }
        } else {
            has_external_conflict = true;
        }

        let reverse_unified_diff = reverse_parts.join("\n");
        let (additions, deletions) = count_diff_add_del(&reverse_unified_diff);
        if has_external_conflict {
            external_conflicts.push(rel_path.clone());
        }
        files.push(RewindPreviewFile {
            path: rel_path,
            action: if creates_file {
                "delete".into()
            } else {
                "modify".into()
            },
            additions,
            deletions,
            reverse_unified_diff,
            has_external_conflict,
        });
    }

    files.sort_by(|a, b| a.path.cmp(&b.path));
    external_conflicts.sort();
    external_conflicts.dedup();
    (files, external_conflicts)
}

/// Restore only the files within `cwd` that changed since `target_tree_oid`, leaving untouched
/// files, monorepo sibling subdirectories, and the user's real `.git/index` intact.
pub async fn restore_git_tree_snapshot(cwd: &Path, target_tree_oid: &str) -> anyhow::Result<u32> {
    restore_git_tree_snapshot_filtered(cwd, target_tree_oid, None).await
}

/// Restore changed files within `cwd` back to `target_tree_oid`, optionally restricted to an
/// explicit user-selected subset `restore_paths` (validated against path traversal).
pub async fn restore_git_tree_snapshot_filtered(
    cwd: &Path,
    target_tree_oid: &str,
    restore_paths: Option<&[String]>,
) -> anyhow::Result<u32> {
    if !is_valid_git_oid(target_tree_oid) {
        anyhow::bail!("invalid checkpoint tree id");
    }
    let (repo_root, subdir_scope) = resolve_git_scope(cwd)
        .await
        .ok_or_else(|| anyhow::anyhow!("workspace is not a git repository"))?;
    let allowed_repo_paths = validate_restore_path_filter(restore_paths, subdir_scope.as_deref())?;
    if let Some(ref allowed) = allowed_repo_paths
        && allowed.is_empty()
    {
        return Ok(0);
    }

    let type_out = git_cmd()
        .args(["cat-file", "-t", target_tree_oid])
        .current_dir(&repo_root)
        .kill_on_drop(true)
        .output()
        .await?;
    if !type_out.status.success() || String::from_utf8_lossy(&type_out.stdout).trim() != "tree" {
        anyhow::bail!("checkpoint snapshot is no longer available in git object store");
    }

    let Some(cur_tree_oid) = capture_git_tree_snapshot(cwd).await else {
        anyhow::bail!("failed to inspect current workspace state before restore");
    };
    if cur_tree_oid == target_tree_oid {
        return Ok(0);
    }

    let mut diff_cmd = git_cmd();
    diff_cmd.args([
        "diff",
        "--name-status",
        "-z",
        "--no-renames",
        target_tree_oid,
        &cur_tree_oid,
    ]);
    if let Some(ref rel) = subdir_scope {
        diff_cmd.arg("--").arg(rel);
    }
    let diff_out = diff_cmd
        .current_dir(&repo_root)
        .kill_on_drop(true)
        .output()
        .await?;
    if !diff_out.status.success() {
        let stderr = String::from_utf8_lossy(&diff_out.stderr);
        anyhow::bail!("git diff checkpoint failed: {}", stderr.trim());
    }

    let mut paths_to_delete: Vec<String> = Vec::new();
    let mut paths_to_restore: Vec<String> = Vec::new();

    let mut fields = diff_out
        .stdout
        .split(|&b| b == 0)
        .filter(|slice| !slice.is_empty());
    while let (Some(status_bytes), Some(path_bytes)) = (fields.next(), fields.next()) {
        let status = String::from_utf8_lossy(status_bytes);
        let rel_path = String::from_utf8_lossy(path_bytes).into_owned();
        if !is_safe_relative_repo_path(&rel_path) {
            continue;
        }
        if let Some(ref allowed) = allowed_repo_paths
            && !allowed.contains(&rel_path)
        {
            continue;
        }
        if status.starts_with('A') {
            paths_to_delete.push(rel_path);
        } else {
            paths_to_restore.push(rel_path);
        }
    }

    let mut touched_count: u32 = 0;
    let prune_stop = match &subdir_scope {
        Some(rel) => repo_root.join(rel),
        None => repo_root.clone(),
    };

    for rel in &paths_to_delete {
        let abs = repo_root.join(rel);
        if abs.exists() || abs.symlink_metadata().is_ok() {
            if abs.is_dir() && !abs.is_symlink() {
                let _ = tokio::fs::remove_dir_all(&abs).await;
            } else {
                let _ = tokio::fs::remove_file(&abs).await;
            }
            touched_count = touched_count.saturating_add(1);
            // Prune now-empty parent directories strictly inside the workspace boundary
            let mut cur_parent = abs.parent();
            while let Some(parent) = cur_parent {
                if parent == prune_stop || !parent.starts_with(&prune_stop) {
                    break;
                }
                if tokio::fs::remove_dir(parent).await.is_err() {
                    break;
                }
                cur_parent = parent.parent();
            }
        }
    }

    if !paths_to_restore.is_empty() {
        let tmp_index =
            std::env::temp_dir().join(format!("orbit-restore-{}.idx", Uuid::new_v4().simple()));
        let _guard = TempFileGuard(tmp_index.clone());

        let read_out = git_cmd()
            .args(["read-tree", target_tree_oid])
            .env("GIT_INDEX_FILE", &tmp_index)
            .current_dir(&repo_root)
            .kill_on_drop(true)
            .output()
            .await?;
        if !read_out.status.success() {
            let stderr = String::from_utf8_lossy(&read_out.stderr);
            anyhow::bail!("git read-tree failed: {}", stderr.trim());
        }

        for chunk in paths_to_restore.chunks(200) {
            let mut cmd = git_cmd();
            cmd.args(["checkout-index", "-f", "--"])
                .args(chunk)
                .env("GIT_INDEX_FILE", &tmp_index)
                .current_dir(&repo_root)
                .kill_on_drop(true);
            let out = cmd.output().await?;
            if !out.status.success() {
                let stderr = String::from_utf8_lossy(&out.stderr);
                anyhow::bail!("git checkout-index failed: {}", stderr.trim());
            }
            touched_count = touched_count.saturating_add(chunk.len() as u32);
        }
    }

    Ok(touched_count)
}

#[derive(Debug)]
struct ParsedHunk {
    new_start: usize,
    lines: Vec<(char, String)>,
}

fn parse_unified_hunks(diff: &str) -> Vec<ParsedHunk> {
    let mut hunks = Vec::new();
    let mut cur: Option<ParsedHunk> = None;

    for raw_line in diff.lines() {
        let line = raw_line.trim_end_matches('\r');
        if line.starts_with("diff --git ") || line.starts_with("--- ") || line.starts_with("+++ ") {
            if let Some(prev) = cur.take() {
                hunks.push(prev);
            }
            continue;
        }
        if let Some(rest) = line.strip_prefix("@@ ") {
            if let Some(prev) = cur.take() {
                hunks.push(prev);
            }
            // Format: `@@ -old_start,old_len +new_start,new_len @@`
            let new_start = rest
                .split_whitespace()
                .find_map(|tok| tok.strip_prefix('+'))
                .and_then(|s| s.split(',').next())
                .and_then(|n| n.parse::<usize>().ok())
                .unwrap_or(1);
            cur = Some(ParsedHunk {
                new_start,
                lines: Vec::new(),
            });
            continue;
        }
        if let Some(hunk) = cur.as_mut() {
            if line.starts_with("\\ No newline at end of file") {
                continue;
            }
            if line.is_empty() {
                hunk.lines.push((' ', String::new()));
                continue;
            }
            let mut chars = line.chars();
            if let Some(sigil) = chars.next()
                && matches!(sigil, ' ' | '+' | '-')
            {
                hunk.lines.push((sigil, chars.as_str().to_string()));
            }
        }
    }
    if let Some(last) = cur {
        hunks.push(last);
    }
    hunks
}

/// Pure-Rust reverse unified diff applier for pre-checkpoint turns or non-Git workspaces.
/// Verifies post-image lines match before reversing each hunk so unrelated manual edits are never clobbered.
pub fn reverse_apply_unified_diff_to_text(current: &str, diff: &str) -> Option<String> {
    let hunks = parse_unified_hunks(diff);
    if hunks.is_empty() {
        return None;
    }

    let line_ending = if current.contains("\r\n") {
        "\r\n"
    } else {
        "\n"
    };
    let trailing_newline = current.ends_with('\n');
    let mut lines: Vec<String> = current
        .lines()
        .map(|l| l.trim_end_matches('\r').to_string())
        .collect();

    // Apply hunks from bottom to top so line indices remain exact
    for hunk in hunks.iter().rev() {
        let post_lines: Vec<&str> = hunk
            .lines
            .iter()
            .filter_map(|(c, text)| {
                if *c == ' ' || *c == '+' {
                    Some(text.as_str())
                } else {
                    None
                }
            })
            .collect();
        let pre_lines: Vec<String> = hunk
            .lines
            .iter()
            .filter_map(|(c, text)| {
                if *c == ' ' || *c == '-' {
                    Some(text.clone())
                } else {
                    None
                }
            })
            .collect();

        let expected_idx = hunk.new_start.saturating_sub(1);
        let match_idx = if expected_idx + post_lines.len() <= lines.len()
            && lines[expected_idx..expected_idx + post_lines.len()]
                .iter()
                .map(String::as_str)
                .eq(post_lines.iter().copied())
        {
            Some(expected_idx)
        } else {
            // Small fuzzy search within ±20 lines around expected offset
            let lo = expected_idx.saturating_sub(20);
            let hi = (expected_idx + 20).min(lines.len().saturating_sub(post_lines.len()));
            (lo..=hi).find(|&idx| {
                idx + post_lines.len() <= lines.len()
                    && lines[idx..idx + post_lines.len()]
                        .iter()
                        .map(String::as_str)
                        .eq(post_lines.iter().copied())
            })
        };

        let start = match_idx?;
        lines.splice(start..start + post_lines.len(), pre_lines);
    }

    let mut out = lines.join(line_ending);
    if trailing_newline && !out.is_empty() {
        out.push_str(line_ending);
    }
    Some(out)
}

fn diff_header_indicates_new_file(diff: &str) -> bool {
    diff.lines()
        .take_while(|l| !l.starts_with("@@ "))
        .any(|l| l.trim() == "--- /dev/null")
}

/// Fallback restoration when no Git tree checkpoint exists: reverse-applies recorded `FileEdit`
/// unified diffs in reverse chronological order, strictly contained inside canonical `cwd`.
pub async fn reverse_apply_file_edit_diffs(cwd: &Path, edits: &[(String, String)]) -> u32 {
    reverse_apply_file_edit_diffs_filtered(cwd, edits, None)
        .await
        .unwrap_or(0)
}

/// Filtered fallback restoration with strict path traversal guards.
pub async fn reverse_apply_file_edit_diffs_filtered(
    cwd: &Path,
    edits: &[(String, String)],
    restore_paths: Option<&[String]>,
) -> anyhow::Result<u32> {
    let allowed = validate_restore_path_filter(restore_paths, None)?;
    if let Some(ref set) = allowed
        && set.is_empty()
    {
        return Ok(0);
    }
    let Ok(canonical_cwd) = crate::platform::canonicalize_clean_async(cwd).await else {
        return Ok(0);
    };
    let mut restored_paths = std::collections::HashSet::new();

    for (raw_path, diff) in edits.iter().rev() {
        let p = Path::new(raw_path.trim());
        if p.as_os_str().is_empty() {
            continue;
        }
        let candidate = if p.is_absolute() {
            p.to_path_buf()
        } else {
            if p.components()
                .any(|c| matches!(c, Component::ParentDir | Component::Prefix(_)))
            {
                continue;
            }
            canonical_cwd.join(p)
        };
        let Ok(sym_meta) = tokio::fs::symlink_metadata(&candidate).await else {
            continue;
        };
        if sym_meta.file_type().is_symlink() || !sym_meta.is_file() {
            continue;
        }
        let Ok(canonical_target) = crate::platform::canonicalize_clean_async(&candidate).await
        else {
            continue;
        };
        let Ok(rel_target) = canonical_target.strip_prefix(&canonical_cwd) else {
            continue;
        };
        if let Some(ref allowed_set) = allowed {
            let rel_str = rel_target.to_string_lossy().replace('\\', "/");
            if !allowed_set.contains(&rel_str) {
                continue;
            }
        }

        if diff_header_indicates_new_file(diff) {
            if tokio::fs::remove_file(&canonical_target).await.is_ok() {
                restored_paths.insert(canonical_target);
            }
            continue;
        }
        let Ok(current) = tokio::fs::read_to_string(&canonical_target).await else {
            continue;
        };
        if let Some(reverted) = reverse_apply_unified_diff_to_text(&current, diff)
            && tokio::fs::write(&canonical_target, reverted).await.is_ok()
        {
            restored_paths.insert(canonical_target);
        }
    }

    Ok(restored_paths.len() as u32)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sensitive_read_only_path_blocks_windows_verbatim_and_case_variants() {
        let home = Path::new(r"C:\Users\alice");
        let orbit_home = Path::new(r"\\?\C:\Users\alice\.orbit");
        let blocked = [
            r"\\?\C:\Users\alice\.ssh\id_rsa",
            r"c:\users\alice\.orbit\pairing-secret",
            r"\\?\C:\USERS\ALICE\.AWS\config",
            r"c:/users/alice/.config/GH/hosts.yml",
            r"C:\Users\alice\.orbit\orbit.db",
            r"\\?\c:\users\alice\.orbit",
        ];
        for raw in blocked {
            assert!(
                is_sensitive_read_only_path_with(
                    Path::new(raw),
                    Some(home),
                    Some(orbit_home),
                    true
                ),
                "{raw} must be blocked"
            );
        }
        let allowed = [
            r"\\?\C:\Users\alice\.orbit\worktrees\wt1\src\main.rs",
            r"c:\users\alice\.orbit\attachments\a.png",
            r"C:\Users\alice\code\orbit\README.md",
            r"C:\Users\alice\.sshconfig-notes.txt",
        ];
        for raw in allowed {
            assert!(
                !is_sensitive_read_only_path_with(
                    Path::new(raw),
                    Some(home),
                    Some(orbit_home),
                    true
                ),
                "{raw} must stay readable"
            );
        }
        // POSIX keeps case-sensitive semantics.
        let unix_home = Path::new("/home/alice");
        assert!(is_sensitive_read_only_path_with(
            Path::new("/home/alice/.ssh/config"),
            Some(unix_home),
            Some(Path::new("/home/alice/.orbit")),
            false
        ));
        assert!(!is_sensitive_read_only_path_with(
            Path::new("/home/alice/.SSH-notes/readme.md"),
            Some(unix_home),
            Some(Path::new("/home/alice/.orbit")),
            false
        ));
        assert!(is_sensitive_read_only_path_with(
            Path::new("/etc/shadow"),
            None,
            None,
            false
        ));
    }

    #[test]
    fn parse_nul_separated_git_paths_preserves_special_filenames() {
        let raw =
            "src/a b.rs\0docs/\u{4e2d}\u{6587}.md\0weird\\back\"quote.txt\0line\nbreak.txt\0\0";
        let parsed = parse_nul_separated_git_paths(raw.as_bytes(), 10);
        assert_eq!(
            parsed,
            vec![
                "src/a b.rs".to_string(),
                "docs/\u{4e2d}\u{6587}.md".to_string(),
                "weird\\back\"quote.txt".to_string(),
                "line\nbreak.txt".to_string(),
            ]
        );
        assert_eq!(parse_nul_separated_git_paths(raw.as_bytes(), 1).len(), 1);
        assert!(parse_nul_separated_git_paths(b"", 5).is_empty());
    }

    #[tokio::test]
    async fn list_workspace_files_returns_unquoted_unicode_names() {
        let dir = tempfile::tempdir().expect("tempdir");
        let ok = tokio::process::Command::new("git")
            .args(["init", "-q"])
            .current_dir(dir.path())
            .status()
            .await
            .is_ok_and(|s| s.success());
        if !ok {
            return; // git unavailable in this environment
        }
        std::fs::write(dir.path().join("\u{4e2d}\u{6587} file.txt"), b"x").expect("write");
        let files = list_workspace_files(dir.path(), 50).await;
        assert!(
            files.iter().any(|f| f == "\u{4e2d}\u{6587} file.txt"),
            "unexpected listing: {files:?}"
        );
    }

    #[tokio::test]
    async fn read_workspace_file_handles_text_image_binary_and_truncation() {
        let dir = std::env::temp_dir().join(format!("orbit_read_test_{}", uuid::Uuid::new_v4()));
        tokio::fs::create_dir_all(&dir).await.expect("mkdir");

        // 1. UTF-8 text file
        let txt_path = dir.join("hello.rs");
        tokio::fs::write(&txt_path, "fn main() {\n    println!(\"hi\");\n}\n")
            .await
            .expect("write text");
        let text_res = read_workspace_file(&dir, "hello.rs", None)
            .await
            .expect("read text");
        assert_eq!(text_res.content_kind, "text");
        assert!(!text_res.truncated);
        assert!(text_res.content.contains("fn main()"));

        // 2. Binary detection
        let bin_path = dir.join("blob.bin");
        tokio::fs::write(&bin_path, &[0x7f, b'E', b'L', b'F', 0x00, 0x01])
            .await
            .expect("write bin");
        let bin_res = read_workspace_file(&dir, "blob.bin", None)
            .await
            .expect("read bin");
        assert_eq!(bin_res.content_kind, "binary");
        assert!(bin_res.content.is_empty());

        // 3. Raster image base64 (verified by PNG magic bytes, not extension alone)
        let img_path = dir.join("pixel.png");
        let png_sig = b"\x89PNG\r\n\x1a\n";
        tokio::fs::write(&img_path, png_sig)
            .await
            .expect("write png");
        let img_res = read_workspace_file(&dir, "pixel.png", None)
            .await
            .expect("read png");
        assert_eq!(img_res.content_kind, "image");
        assert_eq!(img_res.mime_type.as_deref(), Some("image/png"));
        assert_eq!(img_res.content, B64.encode(png_sig));

        // Spoofed `.png` containing plain text MUST NOT be classified as image
        let fake_png = dir.join("fake.png");
        tokio::fs::write(&fake_png, "not actually a png")
            .await
            .expect("write fake png");
        let fake_png_res = read_workspace_file(&dir, "fake.png", None)
            .await
            .expect("read fake png");
        assert_eq!(fake_png_res.content_kind, "text");

        // UTF-16LE BOM file MUST NOT be misclassified as audio/mpeg
        let utf16_path = dir.join("utf16.txt");
        tokio::fs::write(&utf16_path, &[0xFF, 0xFE, 0x41, 0x00, 0x42, 0x00])
            .await
            .expect("write utf16");
        let utf16_res = read_workspace_file(&dir, "utf16.txt", None)
            .await
            .expect("read utf16");
        assert_eq!(utf16_res.content_kind, "binary");

        // 4. Truncation guard
        let big_path = dir.join("big.txt");
        let big_body = "x".repeat(6000);
        tokio::fs::write(&big_path, &big_body)
            .await
            .expect("write big");
        let trunc_res = read_workspace_file(&dir, "big.txt", Some(4096))
            .await
            .expect("read trunc");
        assert_eq!(trunc_res.content_kind, "text");
        assert!(trunc_res.truncated);
        assert_eq!(trunc_res.size_bytes, 6000);
        assert_eq!(trunc_res.content.len(), 4096);

        let _ = tokio::fs::remove_dir_all(&dir).await;
    }

    #[tokio::test]
    async fn git_tree_snapshot_captures_and_restores_without_touching_index() {
        let dir = std::env::temp_dir().join(format!("orbit_cp_test_{}", Uuid::new_v4()));
        tokio::fs::create_dir_all(&dir).await.expect("mkdir");

        // Initialize minimal repo with one committed file and one dirty uncommitted edit
        for args in [
            vec!["init", "-q"],
            vec!["config", "core.autocrlf", "false"],
            vec!["config", "user.email", "test@orbit.local"],
            vec!["config", "user.name", "Orbit Test"],
        ] {
            let st = git_cmd()
                .args(&args)
                .current_dir(&dir)
                .status()
                .await
                .expect("git init/config");
            assert!(st.success());
        }

        tokio::fs::write(dir.join("base.txt"), "line1\nline2\n")
            .await
            .expect("write base");
        tokio::fs::write(dir.join("keep_del.txt"), "original\n")
            .await
            .expect("write keep_del");
        assert!(
            git_cmd()
                .args(["add", "-A"])
                .current_dir(&dir)
                .status()
                .await
                .expect("git add")
                .success()
        );
        assert!(
            git_cmd()
                .args(["commit", "-q", "-m", "init"])
                .current_dir(&dir)
                .status()
                .await
                .expect("git commit")
                .success()
        );

        // Pre-turn dirty edit + untracked file
        tokio::fs::write(dir.join("base.txt"), "line1\npre-turn-edit\n")
            .await
            .expect("dirty edit");
        tokio::fs::write(dir.join("pre_untracked.txt"), "kept\n")
            .await
            .expect("pre untracked");

        let snap = capture_git_tree_snapshot(&dir)
            .await
            .expect("capture snapshot");

        // Simulate agent turn: modify base.txt, delete keep_del.txt, create nested new file
        tokio::fs::write(dir.join("base.txt"), "line1\nagent-changed\n")
            .await
            .expect("agent edit");
        tokio::fs::remove_file(dir.join("keep_del.txt"))
            .await
            .expect("agent delete");
        tokio::fs::create_dir_all(dir.join("nested/dir"))
            .await
            .expect("mkdir nested");
        tokio::fs::write(dir.join("nested/dir/created.txt"), "brand new\n")
            .await
            .expect("agent create");

        let restored = restore_git_tree_snapshot(&dir, &snap)
            .await
            .expect("restore snapshot");
        assert_eq!(restored, 3);
        assert_eq!(
            tokio::fs::read_to_string(dir.join("base.txt"))
                .await
                .expect("read base"),
            "line1\npre-turn-edit\n"
        );
        assert_eq!(
            tokio::fs::read_to_string(dir.join("keep_del.txt"))
                .await
                .expect("read keep_del"),
            "original\n"
        );
        assert_eq!(
            tokio::fs::read_to_string(dir.join("pre_untracked.txt"))
                .await
                .expect("read pre_untracked"),
            "kept\n"
        );
        assert!(!dir.join("nested/dir/created.txt").exists());
        assert!(!dir.join("nested").exists());

        // Real git index must still have zero staged changes (pre_untracked stays untracked)
        let status = inspect_git_status(&dir).await;
        assert!(status.files.iter().all(|f| !f.staged));

        let _ = tokio::fs::remove_dir_all(&dir).await;
    }

    #[test]
    fn reverse_unified_diff_reverts_hunk_safely_and_preserves_crlf() {
        let post = "alpha\r\nbeta-new\r\ngamma\r\n";
        let diff =
            "--- a/foo.txt\n+++ b/foo.txt\n@@ -1,3 +1,3 @@\n alpha\n-beta-old\n+beta-new\n gamma\n";
        let reverted = reverse_apply_unified_diff_to_text(post, diff).expect("reverse hunk");
        assert_eq!(reverted, "alpha\r\nbeta-old\r\ngamma\r\n");

        // Ensure `--- /dev/null` appearing inside a hunk body is NOT mistaken for a new-file header
        let hunk_with_dashes = "--- a/notes.txt\n+++ b/notes.txt\n@@ -1,2 +1,2 @@\n--- /dev/null\n+replacement\n keep\n";
        assert!(!diff_header_indicates_new_file(hunk_with_dashes));
        assert!(diff_header_indicates_new_file(
            "--- /dev/null\n+++ b/new.txt\n@@ -0,0 +1 @@\n+hello\n"
        ));
    }

    #[tokio::test]
    async fn file_read_and_fallback_rewind_block_path_traversal() {
        let root = std::env::temp_dir().join(format!("orbit_sec_test_{}", Uuid::new_v4()));
        let ws = root.join("workspace");
        tokio::fs::create_dir_all(&ws).await.expect("mkdir ws");
        let outside = root.join("secret.txt");
        tokio::fs::write(&outside, "top-secret\n")
            .await
            .expect("write outside");

        assert!(
            read_workspace_file(&ws, "../secret.txt", None)
                .await
                .is_err()
        );
        assert!(
            read_workspace_file(&ws, outside.to_str().unwrap_or(""), None)
                .await
                .is_err()
        );

        let fake_new_diff = "--- /dev/null\n+++ b/secret.txt\n@@ -0,0 +1 @@\n+top-secret\n";
        let count = reverse_apply_file_edit_diffs(
            &ws,
            &[("../secret.txt".to_string(), fake_new_diff.to_string())],
        )
        .await;
        assert_eq!(count, 0);
        assert!(outside.exists(), "outside file must never be deleted");

        let _ = tokio::fs::remove_dir_all(&root).await;
    }

    #[tokio::test]
    async fn read_workspace_file_classifies_pdf_audio_video_and_enforces_caps_and_allowlist() {
        let root = std::env::temp_dir().join(format!("orbit_media_read_{}", Uuid::new_v4()));
        let ws = root.join("workspace");
        let att_dir = root.join("staged_attachments");
        let outside = root.join("outside");
        tokio::fs::create_dir_all(&ws).await.expect("mkdir ws");
        tokio::fs::create_dir_all(&att_dir)
            .await
            .expect("mkdir att");
        tokio::fs::create_dir_all(&outside)
            .await
            .expect("mkdir outside");

        // 1. PDF inside workspace
        let pdf_bytes = b"%PDF-1.7\n1 0 obj << /Type /Page >> endobj\n%%EOF\n";
        tokio::fs::write(ws.join("spec.pdf"), pdf_bytes)
            .await
            .expect("write pdf");
        let pdf_res = read_workspace_file(&ws, "spec.pdf", None)
            .await
            .expect("read pdf");
        assert_eq!(pdf_res.content_kind, "pdf");
        assert_eq!(pdf_res.mime_type.as_deref(), Some("application/pdf"));
        assert_eq!(pdf_res.content, B64.encode(pdf_bytes));
        assert!(!pdf_res.truncated);

        // 2. Audio (MP3 & WAV)
        let mp3_bytes = b"ID3\x04\x00\x00\x00\x00\x00\x00voice-note";
        tokio::fs::write(ws.join("memo.mp3"), mp3_bytes)
            .await
            .expect("write mp3");
        let mp3_res = read_workspace_file(&ws, "memo.mp3", None)
            .await
            .expect("read mp3");
        assert_eq!(mp3_res.content_kind, "audio");
        assert_eq!(mp3_res.mime_type.as_deref(), Some("audio/mpeg"));
        assert_eq!(mp3_res.content, B64.encode(mp3_bytes));

        // 3. Video (MP4) staged in attachments_dir (outside workspace cwd, explicitly allowlisted)
        let mp4_bytes = b"\x00\x00\x00\x18ftypmp42\x00\x00\x00\x00isomvideo";
        let staged_video = att_dir.join("demo.mp4");
        tokio::fs::write(&staged_video, mp4_bytes)
            .await
            .expect("write staged mp4");
        let vid_res = read_workspace_file_with_attachments_dir(
            &ws,
            staged_video.to_str().unwrap_or(""),
            None,
            Some(&att_dir),
        )
        .await
        .expect("read staged video");
        assert_eq!(vid_res.content_kind, "video");
        assert_eq!(vid_res.mime_type.as_deref(), Some("video/mp4"));
        assert_eq!(vid_res.content, B64.encode(mp4_bytes));

        // 4. Size cap enforcement returns media content_kind with truncated = true and empty body
        let mut large_wav = b"RIFF\x00\x00\x00\x00WAVEfmt ".to_vec();
        large_wav.resize(8192, 0x11);
        tokio::fs::write(ws.join("big.wav"), &large_wav)
            .await
            .expect("write big wav");
        let capped_res = read_workspace_file(&ws, "big.wav", Some(4096))
            .await
            .expect("read capped wav");
        assert_eq!(capped_res.content_kind, "audio");
        assert_eq!(capped_res.mime_type.as_deref(), Some("audio/wav"));
        assert!(capped_res.truncated);
        assert!(capped_res.content.is_empty());

        // 5. Spoofed `.pdf` containing plain text is NOT classified as pdf
        tokio::fs::write(ws.join("fake.pdf"), "plain text masquerading as pdf")
            .await
            .expect("write fake pdf");
        let fake_res = read_workspace_file(&ws, "fake.pdf", None)
            .await
            .expect("read fake pdf");
        assert_eq!(fake_res.content_kind, "text");

        // 6. Outside PDF blocked even when extra_attachments_dir is configured
        let secret_pdf = outside.join("secret.pdf");
        tokio::fs::write(&secret_pdf, pdf_bytes)
            .await
            .expect("write outside pdf");
        assert!(
            read_workspace_file_with_attachments_dir(
                &ws,
                secret_pdf.to_str().unwrap_or(""),
                None,
                Some(&att_dir),
            )
            .await
            .is_err()
        );

        let _ = tokio::fs::remove_dir_all(&root).await;
    }

    #[tokio::test]
    async fn subagent_worktree_reads_allow_live_and_deleted_fallback_readonly_and_block_escapes() {
        let root = std::env::temp_dir().join(format!("orbit_wt_read_{}", Uuid::new_v4()));
        let ws = root.join("repo_a");
        let repo_b = root.join("repo_b");
        let agy_wt_root = root.join("agy_data").join("worktrees");
        let agy_live_wt = agy_wt_root.join("conv-123").join("subagent-track-1-repo-a");
        let agy_other_repo_wt = agy_wt_root.join("conv-456").join("subagent-other-repo-b");
        let orbit_wt_root = root.join("orbit_home").join("worktrees");
        let orbit_live_wt = orbit_wt_root.join("repo-a-feat-foo");
        let orbit_other_repo_wt = orbit_wt_root.join("repo-b-feat-bar");
        let outside = root.join("outside_secrets");

        // Set up real Git common dir + worktree gitdir/commondir links for repo_a and repo_b
        let ws_git = ws.join(".git");
        let ws_wt_agy_gitdir = ws_git.join("worktrees").join("subagent-track-1-repo-a");
        let ws_wt_orbit_gitdir = ws_git.join("worktrees").join("repo-a-feat-foo");
        let repo_b_git = repo_b.join(".git");
        let repo_b_wt_agy_gitdir = repo_b_git.join("worktrees").join("subagent-other-repo-b");
        let repo_b_wt_orbit_gitdir = repo_b_git.join("worktrees").join("repo-b-feat-bar");

        for dir in [
            ws.join("src"),
            ws_wt_agy_gitdir.clone(),
            ws_wt_orbit_gitdir.clone(),
            repo_b.join("src"),
            repo_b_wt_agy_gitdir.clone(),
            repo_b_wt_orbit_gitdir.clone(),
            agy_live_wt.join("src"),
            agy_other_repo_wt.join("src"),
            orbit_live_wt.join("src"),
            orbit_other_repo_wt.join("src"),
            outside.clone(),
        ] {
            tokio::fs::create_dir_all(&dir).await.expect("mkdir");
        }
        for (wt_checkout, gitdir) in [
            (&agy_live_wt, &ws_wt_agy_gitdir),
            (&orbit_live_wt, &ws_wt_orbit_gitdir),
            (&agy_other_repo_wt, &repo_b_wt_agy_gitdir),
            (&orbit_other_repo_wt, &repo_b_wt_orbit_gitdir),
        ] {
            tokio::fs::write(gitdir.join("commondir"), "../..\n")
                .await
                .expect("write commondir");
            tokio::fs::write(
                wt_checkout.join(".git"),
                format!("gitdir: {}\n", gitdir.display()),
            )
            .await
            .expect("write wt .git");
        }

        let primary_file = ws.join("src").join("lib.rs");
        let agy_live_file = agy_live_wt.join("src").join("lib.rs");
        let agy_other_repo_file = agy_other_repo_wt.join("src").join("secret_b.rs");
        let orbit_live_file = orbit_live_wt.join("src").join("lib.rs");
        let orbit_other_repo_file = orbit_other_repo_wt.join("src").join("secret_b.rs");
        let outside_file = outside.join("secret.txt");

        tokio::fs::write(&primary_file, "pub fn primary() {}\n")
            .await
            .expect("write primary");
        tokio::fs::write(&agy_live_file, "pub fn agy_live() {}\n")
            .await
            .expect("write agy live");
        tokio::fs::write(&agy_other_repo_file, "pub fn repo_b_secret() {}\n")
            .await
            .expect("write agy other");
        tokio::fs::write(&orbit_live_file, "pub fn orbit_live() {}\n")
            .await
            .expect("write orbit live");
        tokio::fs::write(&orbit_other_repo_file, "pub fn repo_b_secret() {}\n")
            .await
            .expect("write orbit other");
        tokio::fs::write(&outside_file, "top-secret\n")
            .await
            .expect("write outside");

        let roots = ManagedWorktreeRoots {
            agy_worktree_roots: vec![agy_wt_root.clone()],
            orbit_worktree_roots: vec![orbit_wt_root.clone()],
        };
        let canon_primary = crate::platform::canonicalize_clean_async(&primary_file)
            .await
            .expect("canon primary");
        let canon_agy_live = crate::platform::canonicalize_clean_async(&agy_live_file)
            .await
            .expect("canon agy live");
        let canon_orbit_live = crate::platform::canonicalize_clean_async(&orbit_live_file)
            .await
            .expect("canon orbit live");

        // (a) Same-repo live Antigravity and Orbit worktree files are allowed and strictly read-only
        let agy_raw = agy_live_file.to_string_lossy().to_string();
        let resolved_agy = resolve_contained_file_path_with_roots(
            &ws,
            &agy_raw,
            true,
            &roots,
            WorkspaceFileReadScope::default(),
        )
        .await
        .expect("same-repo live agy worktree file must resolve");
        assert_eq!(resolved_agy, canon_agy_live);
        let agy_meta = tokio::fs::metadata(&resolved_agy).await.expect("meta");
        assert!(
            !compute_workspace_file_writable(&ws, &agy_raw, &resolved_agy, &agy_meta).await,
            "live agy worktree read must remain strictly read-only"
        );

        let orbit_raw = orbit_live_file.to_string_lossy().to_string();
        let resolved_orbit = resolve_contained_file_path_with_roots(
            &ws,
            &orbit_raw,
            true,
            &roots,
            WorkspaceFileReadScope::default(),
        )
        .await
        .expect("same-repo live orbit worktree file must resolve");
        assert_eq!(resolved_orbit, canon_orbit_live);
        let orbit_meta = tokio::fs::metadata(&resolved_orbit).await.expect("meta");
        assert!(
            !compute_workspace_file_writable(&ws, &orbit_raw, &resolved_orbit, &orbit_meta).await,
            "live orbit worktree read must remain strictly read-only"
        );

        // (a2) Cross-repository worktree files MUST BE STRICTLY DENIED (repo_a cannot read repo_b's worktree!)
        assert!(
            resolve_contained_file_path_with_roots(
                &ws,
                &agy_other_repo_file.to_string_lossy(),
                true,
                &roots,
                WorkspaceFileReadScope::default(),
            )
            .await
            .is_err(),
            "repo A must NEVER read a file from repo B's Antigravity worktree"
        );
        assert!(
            resolve_contained_file_path_with_roots(
                &ws,
                &orbit_other_repo_file.to_string_lossy(),
                true,
                &roots,
                WorkspaceFileReadScope::default(),
            )
            .await
            .is_err(),
            "repo A must NEVER read a file from repo B's Orbit worktree"
        );

        // (b) Deleted worktree files gracefully fall back to primary workspace `cwd` (read-only)
        let deleted_agy_path = agy_wt_root
            .join("conv-999")
            .join("deleted-subagent-wt")
            .join("src")
            .join("lib.rs");
        let deleted_agy_raw = deleted_agy_path.to_string_lossy().to_string();
        let fallback_agy = resolve_contained_file_path_with_roots(
            &ws,
            &deleted_agy_raw,
            true,
            &roots,
            WorkspaceFileReadScope::default(),
        )
        .await
        .expect("deleted agy worktree must fall back to primary cwd");
        assert_eq!(fallback_agy, canon_primary);
        let fb_meta = tokio::fs::metadata(&fallback_agy).await.expect("meta");
        assert!(
            !compute_workspace_file_writable(&ws, &deleted_agy_raw, &fallback_agy, &fb_meta).await,
            "fallback absolute worktree read must remain strictly read-only"
        );

        let deleted_orbit_path = orbit_wt_root
            .join("deleted-orbit-wt")
            .join("src")
            .join("lib.rs");
        let deleted_orbit_raw = deleted_orbit_path.to_string_lossy().to_string();
        let fallback_orbit = resolve_contained_file_path_with_roots(
            &ws,
            &deleted_orbit_raw,
            true,
            &roots,
            WorkspaceFileReadScope::default(),
        )
        .await
        .expect("deleted orbit worktree must fall back to primary cwd");
        assert_eq!(fallback_orbit, canon_primary);

        // (c) Traversal, outside-root escapes, and symlink opens remain strictly denied
        let traversal_agy = format!(
            "{}/conv-999/deleted-wt/../../outside_secrets/secret.txt",
            agy_wt_root.display()
        );
        assert!(
            resolve_contained_file_path_with_roots(
                &ws,
                &traversal_agy,
                true,
                &roots,
                WorkspaceFileReadScope::default(),
            )
            .await
            .is_err(),
            "parent-dir traversal inside worktree path must be denied"
        );
        assert!(
            resolve_contained_file_path_with_roots(
                &ws,
                outside_file.to_str().unwrap_or(""),
                true,
                &roots,
                WorkspaceFileReadScope::default(),
            )
            .await
            .is_err(),
            "outside secret file must remain denied"
        );
        assert!(
            resolve_contained_file_path_with_roots(
                &ws,
                &agy_raw,
                false,
                &roots,
                WorkspaceFileReadScope::default(),
            )
            .await
            .is_err(),
            "worktree read must be denied when allow_managed_artifacts is false"
        );

        #[cfg(unix)]
        {
            let sym = ws.join("src").join("swap_link.rs");
            std::os::unix::fs::symlink(&outside_file, &sym).expect("create symlink");
            assert!(
                open_validated_regular_file_async(&sym, "src/swap_link.rs")
                    .await
                    .is_err(),
                "TOCTOU-hardened open must reject symlinks directly"
            );
        }

        let _ = tokio::fs::remove_dir_all(&root).await;
    }

    #[tokio::test]
    async fn preview_and_filtered_restore_git_snapshot_detects_conflicts_and_blocks_traversal() {
        let dir =
            std::env::temp_dir().join(format!("orbit_rewind_preview_{}", uuid::Uuid::new_v4()));
        tokio::fs::create_dir_all(&dir).await.expect("mkdir");
        let run_git = |args: &[&str]| {
            let status = std::process::Command::new("git")
                .args(args)
                .current_dir(&dir)
                .status()
                .expect("run git");
            assert!(status.success(), "git {:?} failed", args);
        };
        run_git(&["init"]);
        run_git(&["config", "user.email", "test@orbit.local"]);
        run_git(&["config", "user.name", "Orbit Test"]);
        run_git(&["config", "core.autocrlf", "false"]);

        tokio::fs::write(dir.join("a.txt"), "alpha-v1\n")
            .await
            .expect("write a");
        tokio::fs::write(dir.join("b.txt"), "beta-v1\n")
            .await
            .expect("write b");
        run_git(&["add", "."]);
        run_git(&["commit", "-m", "init"]);

        let snap = capture_git_tree_snapshot(&dir)
            .await
            .expect("capture pre-turn checkpoint");

        // Agent edits a.txt; external user edits b.txt; agent creates c.txt
        tokio::fs::write(dir.join("a.txt"), "alpha-v2\n")
            .await
            .expect("edit a");
        tokio::fs::write(dir.join("b.txt"), "beta-external\n")
            .await
            .expect("edit b");
        tokio::fs::write(dir.join("c.txt"), "created\n")
            .await
            .expect("create c");

        let recorded = vec![(
            "a.txt".to_string(),
            "--- a/a.txt\n+++ b/a.txt\n@@ -1 +1 @@\n-alpha-v1\n+alpha-v2\n".to_string(),
        )];

        let (preview_files, conflicts) = preview_git_tree_snapshot_restore(&dir, &snap, &recorded)
            .await
            .expect("preview rewind");

        assert_eq!(preview_files.len(), 3);
        let a_prev = preview_files
            .iter()
            .find(|f| f.path == "a.txt")
            .expect("a.txt");
        assert_eq!(a_prev.action, "modify");
        assert!(!a_prev.has_external_conflict);
        assert!(a_prev.reverse_unified_diff.contains("-alpha-v2"));
        assert!(a_prev.reverse_unified_diff.contains("+alpha-v1"));

        let b_prev = preview_files
            .iter()
            .find(|f| f.path == "b.txt")
            .expect("b.txt");
        assert!(b_prev.has_external_conflict);
        assert!(conflicts.contains(&"b.txt".to_string()));

        let c_prev = preview_files
            .iter()
            .find(|f| f.path == "c.txt")
            .expect("c.txt");
        assert_eq!(c_prev.action, "delete");

        // Path traversal guard MUST reject `..`, absolute paths, and `.git/...`
        for bad in ["../escape.txt", "/etc/passwd", ".git/config", "sub/../../x"] {
            let err =
                restore_git_tree_snapshot_filtered(&dir, &snap, Some(&[bad.to_string()])).await;
            assert!(err.is_err(), "expected traversal rejection for {bad}");
        }

        // Filtered restore: only restore a.txt & c.txt, leaving external edit in b.txt untouched
        let selected = vec!["a.txt".to_string(), "c.txt".to_string()];
        let restored = restore_git_tree_snapshot_filtered(&dir, &snap, Some(&selected))
            .await
            .expect("filtered restore");
        assert_eq!(restored, 2);
        assert_eq!(
            tokio::fs::read_to_string(dir.join("a.txt"))
                .await
                .expect("read a")
                .replace("\r\n", "\n"),
            "alpha-v1\n"
        );
        assert_eq!(
            tokio::fs::read_to_string(dir.join("b.txt"))
                .await
                .expect("read b")
                .replace("\r\n", "\n"),
            "beta-external\n"
        );
        assert!(!dir.join("c.txt").exists());

        let _ = tokio::fs::remove_dir_all(&dir).await;
    }

    #[tokio::test]
    async fn compute_git_diff_only_synthesizes_patch_for_untracked_files() {
        let dir = std::env::temp_dir().join(format!(
            "orbit_untracked_diff_guard_{}",
            uuid::Uuid::new_v4()
        ));
        tokio::fs::create_dir_all(&dir).await.expect("mkdir");
        let run_git = |args: &[&str]| {
            let status = std::process::Command::new("git")
                .args(args)
                .current_dir(&dir)
                .status()
                .expect("run git");
            assert!(status.success(), "git {:?} failed", args);
        };
        run_git(&["init"]);
        run_git(&["config", "user.email", "test@orbit.local"]);
        run_git(&["config", "user.name", "Orbit Test"]);
        run_git(&["config", "core.autocrlf", "false"]);

        // 1. Committed clean file must return empty unstaged diff (never synthetic `--- /dev/null`).
        tokio::fs::write(dir.join("clean.txt"), "committed-body\n")
            .await
            .expect("write clean");
        run_git(&["add", "clean.txt"]);
        run_git(&["commit", "-m", "init"]);
        let clean_diff = compute_git_diff(&dir, Some("clean.txt"), false)
            .await
            .expect("clean diff");
        assert!(
            clean_diff.is_empty(),
            "clean committed file should have empty unstaged diff, got: {clean_diff}"
        );

        // 2. Staged-only file (`A  f`, matching index & worktree) must return empty unstaged diff
        //    while staged diff still returns `+index-only`.
        tokio::fs::write(dir.join("f"), "index-only\n")
            .await
            .expect("write staged file");
        run_git(&["add", "f"]);
        let staged_only_unstaged_diff = compute_git_diff(&dir, Some("f"), false)
            .await
            .expect("unstaged diff for A  f");
        assert!(
            staged_only_unstaged_diff.is_empty(),
            "staged-only tracked file (`A  f`) must return empty unstaged diff, got: {staged_only_unstaged_diff}"
        );
        let staged_only_cached_diff = compute_git_diff(&dir, Some("f"), true)
            .await
            .expect("staged diff for A  f");
        assert!(
            staged_only_cached_diff.contains("+index-only"),
            "staged diff for `A  f` should include +index-only, got: {staged_only_cached_diff}"
        );

        // 3. Genuinely untracked file must still synthesize `--- /dev/null\n+++ b/...` patch.
        tokio::fs::write(dir.join("untracked.txt"), "brand-new\nsecond-line\n")
            .await
            .expect("write untracked");
        let untracked_diff = compute_git_diff(&dir, Some("untracked.txt"), false)
            .await
            .expect("untracked diff");
        assert!(
            untracked_diff.starts_with("--- /dev/null\n+++ b/untracked.txt\n"),
            "untracked file should synthesize added-file header, got: {untracked_diff}"
        );
        assert!(untracked_diff.contains("+brand-new\n"));
        assert!(untracked_diff.contains("+second-line\n"));

        // 4. Literal bracket pathspec guard: tracked-and-clean `daily[1].txt` coexisting with
        //    untracked `daily1.txt` MUST return empty diff for `daily[1].txt` while `daily1.txt`
        //    still gets a synthesized untracked preview.
        tokio::fs::write(dir.join("daily[1].txt"), "tracked-literal\n")
            .await
            .expect("write daily[1].txt");
        run_git(&["add", "--", "daily[1].txt"]);
        tokio::fs::write(dir.join("daily1.txt"), "untracked-sibling\n")
            .await
            .expect("write daily1.txt");
        let literal_bracket_diff = compute_git_diff(&dir, Some("daily[1].txt"), false)
            .await
            .expect("unstaged diff for daily[1].txt");
        assert!(
            literal_bracket_diff.is_empty(),
            "tracked literal `daily[1].txt` must not glob-match untracked `daily1.txt`, got: {literal_bracket_diff}"
        );
        let sibling_untracked_diff = compute_git_diff(&dir, Some("daily1.txt"), false)
            .await
            .expect("unstaged diff for daily1.txt");
        assert!(
            sibling_untracked_diff.starts_with("--- /dev/null\n+++ b/daily1.txt\n"),
            "untracked `daily1.txt` must still synthesize added-file diff, got: {sibling_untracked_diff}"
        );
        assert!(sibling_untracked_diff.contains("+untracked-sibling\n"));

        // 5. Redundant `./` relative path normalization: `./daily1.txt` MUST match `daily1.txt`
        //    byte-for-byte, and `./daily[1].txt` MUST still return empty diff.
        let dot_slash_untracked_diff = compute_git_diff(&dir, Some("./daily1.txt"), false)
            .await
            .expect("unstaged diff for ./daily1.txt");
        assert_eq!(
            dot_slash_untracked_diff, sibling_untracked_diff,
            "`./daily1.txt` must produce the exact same synthetic diff as `daily1.txt`"
        );
        let dot_slash_bracket_diff = compute_git_diff(&dir, Some("./daily[1].txt"), false)
            .await
            .expect("unstaged diff for ./daily[1].txt");
        assert!(
            dot_slash_bracket_diff.is_empty(),
            "`./daily[1].txt` must still return empty diff without glob-matching `daily1.txt`, got: {dot_slash_bracket_diff}"
        );

        // 6. R14-P1-6: `inspect_git_status` uses `--porcelain=v2 -z --branch` so even with
        //    `core.quotePath=true`, non-ASCII filenames (`说明.txt`) and pure 100% renames
        //    (`README.md -> part b/tail`) return unquoted exact literal paths and never misparse
        //    the rename's trailing `origPath` NUL record as a separate file!
        run_git(&["config", "core.quotePath", "true"]);
        tokio::fs::write(dir.join("说明.txt"), "utf8-v1\n")
            .await
            .expect("write 说明.txt");
        run_git(&["add", "--", "说明.txt"]);
        run_git(&["commit", "-m", "add utf8 file"]);
        tokio::fs::write(dir.join("说明.txt"), "utf8-v2-working\n")
            .await
            .expect("edit 说明.txt");

        tokio::fs::write(dir.join("README.md"), "rename-source-body\n")
            .await
            .expect("write README.md");
        run_git(&["add", "--", "README.md"]);
        run_git(&["commit", "-m", "add README.md"]);
        tokio::fs::create_dir_all(dir.join("part b"))
            .await
            .expect("mkdir part b");
        run_git(&["mv", "README.md", "part b/tail"]);
        tokio::fs::write(dir.join("tail"), "independent-tail\n")
            .await
            .expect("write independent tail");
        run_git(&["add", "--", "tail"]);

        let quoted_status = inspect_git_status(&dir).await;
        assert!(
            quoted_status
                .files
                .iter()
                .any(|f| f.path == "说明.txt" && !f.staged),
            "porcelain=v2 -z must preserve literal UTF-8 path under core.quotePath=true, got: {:?}",
            quoted_status.files
        );
        assert!(
            quoted_status
                .files
                .iter()
                .any(|f| f.path == "part b/tail" && f.staged && f.status == "R"),
            "porcelain=v2 -z must parse rename destination `part b/tail`, got: {:?}",
            quoted_status.files
        );
        assert!(
            !quoted_status.files.iter().any(|f| f.path == "README.md"),
            "porcelain=v2 -z must consume rename origPath NUL record (`README.md`), got: {:?}",
            quoted_status.files
        );
        assert!(
            quoted_status
                .files
                .iter()
                .any(|f| f.path == "tail" && f.staged && f.status == "A"),
            "independent staged `tail` must remain distinct from `part b/tail`, got: {:?}",
            quoted_status.files
        );

        // Unstaging ONLY `part b/tail` must reset BOTH `part b/tail` and `README.md` (no orphan
        // `D README.md`) while leaving independent staged `tail` untouched in the index!
        crate::git_write::unstage_files(&dir, &["part b/tail".to_string()], false)
            .await
            .expect("unstage pure rename part b/tail");
        let after_unstage_rename = inspect_git_status(&dir).await;
        assert!(
            after_unstage_rename
                .files
                .iter()
                .any(|f| f.path == "tail" && f.staged && f.status == "A"),
            "unstaging `part b/tail` must NOT unstage independent `tail`, got: {:?}",
            after_unstage_rename.files
        );
        assert!(
            !after_unstage_rename
                .files
                .iter()
                .any(|f| (f.path == "README.md" || f.path == "part b/tail") && f.staged),
            "unstaging rename `part b/tail` must NOT leave staged `D README.md` or `A part b/tail`, got: {:?}",
            after_unstage_rename.files
        );

        // 7. Trailing-space & tab filenames (Unix only: Windows forbids trailing spaces / tabs in paths)
        #[cfg(unix)]
        {
            tokio::fs::write(dir.join("report.txt"), "trimmed-sibling-v1\n")
                .await
                .expect("write report.txt");
            run_git(&["add", "--", "report.txt"]);
            run_git(&["commit", "-m", "add report.txt"]);
            tokio::fs::write(dir.join("report.txt"), "trimmed-sibling-v2\n")
                .await
                .expect("edit report.txt");
            tokio::fs::write(dir.join("report.txt "), "trailing-space-body\n")
                .await
                .expect("write report.txt ");

            let trimmed_diff = compute_git_diff(&dir, Some("report.txt"), false)
                .await
                .expect("unstaged diff for report.txt");
            assert!(
                trimmed_diff.contains("+trimmed-sibling-v2"),
                "trimmed `report.txt` should contain its own unstaged edit, got: {trimmed_diff}"
            );
            assert!(
                !trimmed_diff.contains("trailing-space-body"),
                "trimmed `report.txt` must not include `report.txt `, got: {trimmed_diff}"
            );

            let trailing_space_diff = compute_git_diff(&dir, Some("report.txt "), false)
                .await
                .expect("unstaged diff for report.txt ");
            assert!(
                trailing_space_diff.starts_with("--- /dev/null\n+++ b/report.txt \n"),
                "untracked `report.txt ` must preserve trailing space in synthetic diff, got: {trailing_space_diff}"
            );
            assert!(trailing_space_diff.contains("+trailing-space-body\n"));
            assert!(!trailing_space_diff.contains("trimmed-sibling-v2"));

            let dot_slash_trailing_diff = compute_git_diff(&dir, Some("./report.txt "), false)
                .await
                .expect("unstaged diff for ./report.txt ");
            assert_eq!(
                dot_slash_trailing_diff, trailing_space_diff,
                "`./report.txt ` must preserve trailing space and match `report.txt `"
            );

            let status_snap = inspect_git_status(&dir).await;
            assert!(
                status_snap.files.iter().any(|f| f.path == "report.txt "),
                "inspect_git_status must preserve trailing space in untracked path"
            );
            assert!(
                status_snap.files.iter().any(|f| f.path == "report.txt"),
                "inspect_git_status must preserve trimmed sibling path"
            );

            // Stage ONLY `report.txt ` and verify the real Git index stages `report.txt ` while
            // leaving `report.txt` unstaged, then unstage `report.txt ` cleanly.
            crate::git_write::stage_files(&dir, &["report.txt ".to_string()], false)
                .await
                .expect("stage trailing-space file");
            let after_stage_spaced = compute_git_diff(&dir, Some("report.txt "), true)
                .await
                .expect("staged diff for report.txt ");
            assert!(
                after_stage_spaced.contains("+trailing-space-body"),
                "staging `report.txt ` must stage the trailing-space file in Git index, got: {after_stage_spaced}"
            );
            let after_stage_trimmed = compute_git_diff(&dir, Some("report.txt"), true)
                .await
                .expect("staged diff for report.txt");
            assert!(
                after_stage_trimmed.is_empty(),
                "staging `report.txt ` must NOT stage sibling `report.txt`, got: {after_stage_trimmed}"
            );

            crate::git_write::unstage_files(&dir, &["report.txt ".to_string()], false)
                .await
                .expect("unstage trailing-space file");
            let after_unstage_spaced = compute_git_diff(&dir, Some("report.txt "), true)
                .await
                .expect("staged diff after unstage");
            assert!(
                after_unstage_spaced.is_empty(),
                "unstaging `report.txt ` must clear its staged diff, got: {after_unstage_spaced}"
            );

            // R14-N1: Untracked filename containing a literal tab MUST emit a Git-compatible
            // C-quoted header so downstream unified diff parsers recover `budget\t2026.txt`!
            tokio::fs::write(dir.join("budget\t2026.txt"), "q1-plan\n")
                .await
                .expect("write tabbed untracked file");
            let tabbed_diff = compute_git_diff(&dir, Some("budget\t2026.txt"), false)
                .await
                .expect("untracked diff for budget\\t2026.txt");
            assert!(
                tabbed_diff.starts_with("--- /dev/null\n+++ \"b/budget\\t2026.txt\"\n"),
                "untracked filename with tab must C-quote synthesized +++ header, got: {tabbed_diff}"
            );
            let tabbed_status = inspect_git_status(&dir).await;
            assert!(
                tabbed_status
                    .files
                    .iter()
                    .any(|f| f.path == "budget\t2026.txt" && f.untracked),
                "porcelain=v2 -z must preserve literal tab in untracked filename"
            );
        }

        let _ = tokio::fs::remove_dir_all(&dir).await;
    }

    #[tokio::test]
    async fn unstage_files_resets_staged_rename_pair_without_leaving_source_deletion_and_spares_copies()
     {
        let dir = std::env::temp_dir().join(format!("orbit_unstage_rename_{}", Uuid::new_v4()));
        tokio::fs::create_dir_all(&dir).await.expect("mkdir temp");

        let run_git = |args: &[&str]| -> Vec<u8> {
            let out = std::process::Command::new("git")
                .args(args)
                .current_dir(&dir)
                .output()
                .expect("run git");
            assert!(
                out.status.success(),
                "git {:?} failed: {}",
                args,
                String::from_utf8_lossy(&out.stderr)
            );
            out.stdout
        };

        run_git(&["init", "-b", "main"]);
        run_git(&["config", "user.email", "test@orbit.local"]);
        run_git(&["config", "user.name", "Orbit Test"]);
        tokio::fs::write(
            dir.join("README.md"),
            "rename-body-line-1\nrename-body-line-2\n",
        )
        .await
        .expect("write README.md");
        tokio::fs::write(dir.join("copy_src.txt"), "copied-source-content\n")
            .await
            .expect("write copy_src.txt");
        run_git(&["add", "--", "README.md", "copy_src.txt"]);
        run_git(&["commit", "-m", "initial"]);

        // 1. Stage pure rename `README.md -> part b/tail` alongside independent `A tail`.
        tokio::fs::create_dir_all(dir.join("part b"))
            .await
            .expect("mkdir part b");
        run_git(&["mv", "README.md", "part b/tail"]);
        tokio::fs::write(dir.join("tail"), "independent-tail\n")
            .await
            .expect("write tail");
        run_git(&["add", "--", "tail"]);

        let before = run_git(&["diff", "--cached", "--name-status", "-M", "-z"]);
        let before_fields: Vec<String> = before
            .split(|b| *b == 0)
            .filter(|s| !s.is_empty())
            .map(|s| String::from_utf8_lossy(s).into_owned())
            .collect();
        assert!(
            before_fields
                .windows(3)
                .any(|w| w[0].starts_with('R') && w[1] == "README.md" && w[2] == "part b/tail"),
            "expected staged rename R100 README.md -> part b/tail, got: {before_fields:?}"
        );

        // Unstage ONLY `part b/tail` -> index MUST contain ONLY `A tail` (NO `D README.md`!)
        crate::git_write::unstage_files(&dir, &["part b/tail".to_string()], false)
            .await
            .expect("unstage rename target");
        let after = run_git(&["diff", "--cached", "--name-status", "-M", "-z"]);
        assert_eq!(
            after,
            b"A\0tail\0",
            "index after unstaging rename must contain ONLY `A tail`, got: {:?}",
            String::from_utf8_lossy(&after)
        );

        // 2. Control: copy (`copy_src.txt` modified & staged + `copy_dst.txt` staged as copy)
        //    -> unstaging `copy_dst.txt` MUST NOT reset staged changes on `copy_src.txt`!
        run_git(&["config", "diff.renames", "copies"]);
        tokio::fs::write(dir.join("copy_dst.txt"), "copied-source-content\n")
            .await
            .expect("write copy_dst.txt");
        tokio::fs::write(
            dir.join("copy_src.txt"),
            "copied-source-content\n+src-edit\n",
        )
        .await
        .expect("edit copy_src.txt");
        run_git(&["add", "--", "copy_src.txt", "copy_dst.txt"]);
        crate::git_write::unstage_files(&dir, &["copy_dst.txt".to_string()], false)
            .await
            .expect("unstage copy_dst.txt");
        let after_copy = run_git(&["diff", "--cached", "--name-status", "-M", "-z"]);
        assert_eq!(
            after_copy,
            b"M\0copy_src.txt\0A\0tail\0",
            "unstaging copy must spare `copy_src.txt` and `tail`, got: {:?}",
            String::from_utf8_lossy(&after_copy)
        );

        // 3. Control: ordinary file `tail` unstages ONLY `tail`, sparing `M copy_src.txt`!
        crate::git_write::unstage_files(&dir, &["tail".to_string()], false)
            .await
            .expect("unstage ordinary tail");
        let after_ordinary = run_git(&["diff", "--cached", "--name-status", "-M", "-z"]);
        assert_eq!(
            after_ordinary,
            b"M\0copy_src.txt\0",
            "unstaging ordinary file must only reset that file, got: {:?}",
            String::from_utf8_lossy(&after_ordinary)
        );

        let _ = tokio::fs::remove_dir_all(&dir).await;
    }

    #[tokio::test]
    async fn unstage_files_respects_diff_renames_false_and_aborts_cross_subdir_rename_atomically() {
        // 1. R16-P1-3: Under `diff.renames = false`, unstaging `A pkg/moved` MUST NOT also reset
        //    an unselected staged `D README.md`!
        let dir = std::env::temp_dir().join(format!("orbit_unstage_r16_{}", Uuid::new_v4()));
        tokio::fs::create_dir_all(dir.join("pkg"))
            .await
            .expect("mkdir pkg");

        let run_git = |cwd: &Path, args: &[&str]| -> Vec<u8> {
            let out = std::process::Command::new("git")
                .args(args)
                .current_dir(cwd)
                .output()
                .expect("run git");
            assert!(
                out.status.success(),
                "git {:?} failed: {}",
                args,
                String::from_utf8_lossy(&out.stderr)
            );
            out.stdout
        };

        run_git(&dir, &["init", "-b", "main"]);
        run_git(&dir, &["config", "user.email", "test@orbit.local"]);
        run_git(&dir, &["config", "user.name", "Orbit Test"]);
        tokio::fs::write(
            dir.join("README.md"),
            "same-content-line-1\nsame-content-line-2\n",
        )
        .await
        .expect("write README.md");
        tokio::fs::write(dir.join("pkg/a"), "inside-pkg-rename-body\n")
            .await
            .expect("write pkg/a");
        run_git(&dir, &["add", "--", "README.md", "pkg/a"]);
        run_git(&dir, &["commit", "-m", "initial"]);

        // Disable rename detection in repo config, then stage D README.md + A pkg/moved + A tail.
        run_git(&dir, &["config", "diff.renames", "false"]);
        run_git(&dir, &["mv", "README.md", "pkg/moved"]);
        tokio::fs::write(dir.join("tail"), "independent-tail\n")
            .await
            .expect("write tail");
        run_git(&dir, &["add", "--", "tail"]);

        crate::git_write::unstage_files(&dir, &["pkg/moved".to_string()], false)
            .await
            .expect("unstage pkg/moved under diff.renames=false");
        let after_no_renames = run_git(&dir, &["diff", "--cached", "--name-status", "-z"]);
        assert_eq!(
            after_no_renames,
            b"D\0README.md\0A\0tail\0",
            "under diff.renames=false, unstaging pkg/moved must keep D README.md and A tail, got: {:?}",
            String::from_utf8_lossy(&after_no_renames)
        );

        // 2. R16-P1-4: With rename detection enabled (`diff.renames = true`), stage
        //    `R100 README.md -> pkg/moved` + `A tail`. Unstaging `pkg/moved` from inside the
        //    `pkg` subdirectory MUST return Err and leave the index COMPLETELY UNCHANGED!
        run_git(&dir, &["config", "diff.renames", "true"]);
        run_git(&dir, &["add", "--", "pkg/moved"]);
        let before_sub = run_git(&dir, &["diff", "--cached", "--name-status", "-z"]);
        assert!(
            String::from_utf8_lossy(&before_sub).contains("R100\0README.md\0pkg/moved\0"),
            "expected R100 README.md -> pkg/moved before subdir unstage, got: {:?}",
            String::from_utf8_lossy(&before_sub)
        );

        let pkg_dir = dir.join("pkg");
        let err_repo_rel =
            crate::git_write::unstage_files(&pkg_dir, &["pkg/moved".to_string()], false)
                .await
                .expect_err("cross-subdir rename unstage from pkg MUST fail atomically");
        assert!(
            matches!(
                err_repo_rel,
                crate::git_write::GitWriteError::InvalidInput(_)
            ),
            "expected InvalidInput for out-of-scope rename source, got: {err_repo_rel:?}"
        );
        let err_cwd_rel = crate::git_write::unstage_files(&pkg_dir, &["moved".to_string()], false)
            .await
            .expect_err("non-repo-rel path from pkg MUST also fail without touching index");
        assert!(matches!(
            err_cwd_rel,
            crate::git_write::GitWriteError::InvalidPath { .. }
        ));
        let after_sub_err = run_git(&dir, &["diff", "--cached", "--name-status", "-z"]);
        assert_eq!(
            after_sub_err, before_sub,
            "failed cross-subdir rename unstage MUST NOT modify index"
        );

        // Verify `inspect_git_status` sets exact `repo_prefix` for root (`Some("")`) vs subdir (`Some("pkg")`).
        let root_snap = inspect_git_status(&dir).await;
        assert_eq!(root_snap.repo_prefix.as_deref(), Some(""));
        let pkg_snap = inspect_git_status(&pkg_dir).await;
        assert_eq!(pkg_snap.repo_prefix.as_deref(), Some("pkg"));

        // Control: rename ENTIRELY inside `pkg` (`pkg/a -> pkg/b`) CAN be atomically unstaged from `pkg`!
        run_git(&dir, &["mv", "pkg/a", "pkg/b"]);
        crate::git_write::unstage_files(&pkg_dir, &["pkg/b".to_string()], false)
            .await
            .expect("in-scope rename inside pkg must unstage atomically");
        let after_in_scope = run_git(&dir, &["diff", "--cached", "--name-status", "-z"]);
        assert_eq!(
            after_in_scope, before_sub,
            "in-scope pkg/a -> pkg/b unstage must cleanly remove both without touching R100 README.md -> pkg/moved or A tail"
        );

        let _ = tokio::fs::remove_dir_all(&dir).await;
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn strip_single_line_ending_preserves_literal_cr_and_lf_in_posix_repo_dirs() {
        // R16-N1: POSIX repo directories ending with a literal `\r` or `\n` MUST resolve their
        // top-level root cleanly and support diff + stage without false "outside repo root" errors.
        for (label, suffix) in [("cr", "\r"), ("lf", "\n")] {
            let root = std::env::temp_dir().join(format!("orbit_ctrl_{label}_{}", Uuid::new_v4()));
            let repo = root.join(format!("repo{suffix}"));
            tokio::fs::create_dir_all(&repo)
                .await
                .expect("mkdir repo with literal cr/lf");

            let run_git = |args: &[&str]| {
                let out = std::process::Command::new("git")
                    .args(args)
                    .current_dir(&repo)
                    .output()
                    .expect("run git");
                assert!(
                    out.status.success(),
                    "git {:?} failed: {}",
                    args,
                    String::from_utf8_lossy(&out.stderr)
                );
            };
            run_git(&["init", "-b", "main"]);
            run_git(&["config", "user.email", "test@orbit.local"]);
            run_git(&["config", "user.name", "Orbit Test"]);
            tokio::fs::write(repo.join("f"), "base\n")
                .await
                .expect("write base");
            run_git(&["add", "--", "f"]);
            run_git(&["commit", "-m", "init"]);
            tokio::fs::write(repo.join("f"), format!("updated-{label}\n"))
                .await
                .expect("edit f");

            let diff = compute_git_diff(&repo, Some("f"), false)
                .await
                .expect("diff on cr/lf repo");
            assert!(diff.contains(&format!("+updated-{label}")));

            let snap = inspect_git_status(&repo).await;
            assert!(snap.is_git_repo);
            assert_eq!(snap.repo_prefix.as_deref(), Some(""));

            crate::git_write::stage_files(&repo, &["f".to_string()], false)
                .await
                .expect("stage inside repo with literal trailing cr/lf");
            let staged_diff = compute_git_diff(&repo, Some("f"), true)
                .await
                .expect("staged diff on cr/lf repo");
            assert!(staged_diff.contains(&format!("+updated-{label}")));

            let _ = tokio::fs::remove_dir_all(&root).await;
        }
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn posix_symlink_nested_vendor_and_trailing_space_repos_emit_authoritative_repo_root() {
        let base = std::env::temp_dir().join(format!(
            "orbit-git-repo-root-identity-{}",
            Uuid::new_v4().simple()
        ));
        let real_repo = base.join("repo");
        let pkg_dir = real_repo.join("pkg");
        let vendor_repo = real_repo.join("vendor");
        let spaced_repo = base.join("repo ");
        let symlink_repo = base.join("repo_link");

        tokio::fs::create_dir_all(&pkg_dir)
            .await
            .expect("mkdir pkg");
        tokio::fs::create_dir_all(&vendor_repo)
            .await
            .expect("mkdir vendor");
        tokio::fs::create_dir_all(&spaced_repo)
            .await
            .expect("mkdir spaced");
        std::os::unix::fs::symlink(&real_repo, &symlink_repo).expect("symlink repo_link -> repo");

        let init_repo = |dir: &Path, body: &str| {
            let run = |args: &[&str]| {
                let out = std::process::Command::new("git")
                    .args(args)
                    .current_dir(dir)
                    .output()
                    .expect("run git");
                assert!(
                    out.status.success(),
                    "git {:?} failed in {:?}: {}",
                    args,
                    dir,
                    String::from_utf8_lossy(&out.stderr)
                );
            };
            run(&["init", "-b", "main"]);
            run(&["config", "core.autocrlf", "false"]);
            run(&["config", "user.email", "test@orbit.local"]);
            run(&["config", "user.name", "Orbit Test"]);
            std::fs::write(dir.join("f"), body).expect("write f");
            run(&["add", "--", "f"]);
            run(&["commit", "-m", "init"]);
        };

        init_repo(&real_repo, "outer-base\n");
        std::fs::write(real_repo.join(".gitignore"), "vendor/\n").expect("gitignore vendor");
        init_repo(&vendor_repo, "vendor-base\n");
        init_repo(&spaced_repo, "spaced-base\n");

        let real_status = inspect_git_status(&real_repo).await;
        let pkg_status = inspect_git_status(&pkg_dir).await;
        let link_status = inspect_git_status(&symlink_repo).await;
        let link_pkg_status = inspect_git_status(&symlink_repo.join("pkg")).await;
        let vendor_status = inspect_git_status(&vendor_repo).await;
        let spaced_status = inspect_git_status(&spaced_repo).await;

        assert!(real_status.repo_root.is_some());
        assert_eq!(real_status.repo_prefix.as_deref(), Some(""));
        assert_eq!(
            link_status.repo_root, real_status.repo_root,
            "R18-P1-2: POSIX directory symlink MUST resolve to exact same canonical repo_root"
        );
        assert_eq!(link_status.repo_prefix.as_deref(), Some(""));
        assert_eq!(pkg_status.repo_root, real_status.repo_root);
        assert_eq!(pkg_status.repo_prefix.as_deref(), Some("pkg"));
        assert_eq!(link_pkg_status.repo_root, real_status.repo_root);
        assert_eq!(link_pkg_status.repo_prefix.as_deref(), Some("pkg"));

        assert!(vendor_status.repo_root.is_some());
        assert_ne!(
            vendor_status.repo_root, real_status.repo_root,
            "R18-P1-1: independent nested vendor repo MUST carry its own distinct repo_root"
        );
        assert_eq!(vendor_status.repo_prefix.as_deref(), Some(""));

        assert!(spaced_status.repo_root.is_some());
        assert_ne!(
            spaced_status.repo_root, real_status.repo_root,
            "trailing-space sibling repo MUST carry its own distinct repo_root"
        );
        assert_eq!(spaced_status.repo_prefix.as_deref(), Some(""));

        let (link_scope_root, link_scope_prefix) = resolve_git_scope(&symlink_repo)
            .await
            .expect("resolve symlink scope");
        assert_eq!(
            Some(link_scope_root.to_string_lossy().into_owned()),
            real_status.repo_root
        );
        assert_eq!(link_scope_prefix, None);

        let _ = tokio::fs::remove_dir_all(&base).await;
    }

    #[tokio::test]
    async fn read_workspace_file_chunk_loads_past_2mib_to_eof_and_detects_etag_mismatch() {
        let dir = std::env::temp_dir().join(format!("orbit_chunk_read_{}", Uuid::new_v4()));
        tokio::fs::create_dir_all(&dir).await.expect("mkdir");

        // Build a 2.4 MiB UTF-8 file containing multi-byte characters right across the 2 MiB boundary
        // and a distinctive end marker at EOF.
        let mut full_text = String::with_capacity(2_420_000);
        while full_text.len() < 2_097_150 {
            full_text.push_str("0123456789abcdef\n");
        }
        full_text.push_str("界边界🚀BOUNDARY\n");
        while full_text.len() < 2_400_000 {
            full_text.push_str("tail-line-payload-for-chunk-2\n");
        }
        full_text.push_str("END_MARKER_PR5_EOF\n");
        let file_path = dir.join("large.log");
        tokio::fs::write(&file_path, full_text.as_bytes())
            .await
            .expect("write 2.4 MiB file");

        // 1. Initial read hits default 2 MiB cap, reports truncated=true + authoritative full-file ETag.
        let chunk0 = read_workspace_file(&dir, "large.log", None)
            .await
            .expect("read initial chunk");
        assert_eq!(chunk0.content_kind, "text");
        assert!(chunk0.truncated);
        assert_eq!(chunk0.offset_bytes, 0);
        assert!(chunk0.next_offset_bytes > 0 && chunk0.next_offset_bytes < chunk0.size_bytes);
        assert!(!chunk0.content.contains("END_MARKER_PR5_EOF"));
        let initial_etag = chunk0
            .etag
            .clone()
            .expect("truncated text file within 16 MiB must carry full-file ETag");
        assert!(!chunk0.etag_mismatch);

        // 2. Continuation chunk bound to initial ETag loads remaining bytes cleanly to EOF.
        let chunk1 = read_workspace_file_chunk_with_attachments_dir(
            &dir,
            "large.log",
            Some(chunk0.next_offset_bytes),
            None,
            Some(&initial_etag),
            None,
        )
        .await
        .expect("read second chunk");
        assert!(!chunk1.etag_mismatch);
        assert!(!chunk1.truncated);
        assert_eq!(chunk1.offset_bytes, chunk0.next_offset_bytes);
        assert_eq!(chunk1.next_offset_bytes, full_text.len() as u64);
        assert_eq!(chunk1.etag.as_deref(), Some(initial_etag.as_str()));
        let stitched = format!("{}{}", chunk0.content, chunk1.content);
        assert_eq!(stitched, full_text);
        assert!(stitched.ends_with("END_MARKER_PR5_EOF\n"));

        // 3. Modifying the file on disk invalidates expected_etag on chunked continuation.
        let mut modified = full_text.clone();
        modified.push_str("MUTATED_ON_DISK\n");
        tokio::fs::write(&file_path, modified.as_bytes())
            .await
            .expect("overwrite file on disk");
        let conflict_chunk = read_workspace_file_chunk_with_attachments_dir(
            &dir,
            "large.log",
            Some(chunk0.next_offset_bytes),
            None,
            Some(&initial_etag),
            None,
        )
        .await
        .expect("read chunk after disk edit");
        assert!(conflict_chunk.etag_mismatch);
        assert!(conflict_chunk.content.is_empty());
        assert!(conflict_chunk.truncated);
        assert_ne!(conflict_chunk.etag.as_deref(), Some(initial_etag.as_str()));

        let _ = tokio::fs::remove_dir_all(&dir).await;
    }

    #[tokio::test]
    async fn read_workspace_file_chunk_binary_tail_keeps_truncated_true_and_readonly() {
        let dir = std::env::temp_dir().join(format!("orbit_chunk_bin_tail_{}", Uuid::new_v4()));
        tokio::fs::create_dir_all(&dir).await.expect("mkdir");

        // R2-P0-C: First 2 MiB is valid ASCII text, followed by a 13-byte binary tail with NULs.
        let mut raw = vec![b'a'; 2 * 1024 * 1024];
        raw.extend_from_slice(b"\n\x00\x01\x02BINARY\x00!");
        let file_path = dir.join("mixed_tail.txt");
        tokio::fs::write(&file_path, &raw)
            .await
            .expect("write mixed file");

        let chunk0 = read_workspace_file(&dir, "mixed_tail.txt", None)
            .await
            .expect("read chunk 0");
        assert_eq!(chunk0.content_kind, "text");
        assert!(chunk0.truncated);
        assert!(chunk0.writable);
        assert_eq!(chunk0.next_offset_bytes, 2 * 1024 * 1024);
        let etag0 = chunk0.etag.clone().expect("chunk 0 etag");

        let chunk1 = read_workspace_file_chunk_with_attachments_dir(
            &dir,
            "mixed_tail.txt",
            Some(chunk0.next_offset_bytes),
            None,
            Some(&etag0),
            None,
        )
        .await
        .expect("read binary tail chunk");
        assert_eq!(chunk1.content_kind, "binary");
        assert!(chunk1.content.is_empty());
        assert!(
            chunk1.truncated,
            "binary continuation chunk must stay truncated=true so client never unlocks editing"
        );
        assert!(
            !chunk1.writable,
            "binary continuation chunk must lock writable=false"
        );
        assert_eq!(chunk1.offset_bytes, chunk0.next_offset_bytes);
        assert_eq!(chunk1.next_offset_bytes, chunk0.next_offset_bytes);

        let _ = tokio::fs::remove_dir_all(&dir).await;
    }

    #[tokio::test]
    async fn compute_git_diff_with_limit_streams_and_truncates_large_diffs() {
        let dir = std::env::temp_dir().join(format!("orbit_bounded_diff_{}", Uuid::new_v4()));
        std::fs::create_dir_all(&dir).expect("mkdir");

        let run_git = |args: &[&str]| {
            let out = std::process::Command::new("git")
                .args(args)
                .current_dir(&dir)
                .output()
                .expect("run git");
            assert!(
                out.status.success(),
                "git {:?} failed: {}",
                args,
                String::from_utf8_lossy(&out.stderr)
            );
        };
        run_git(&["init", "-b", "main"]);
        run_git(&["config", "user.email", "test@orbit.local"]);
        run_git(&["config", "user.name", "Orbit Test"]);

        std::fs::write(dir.join("big.txt"), "initial line\n").expect("write initial");
        run_git(&["add", "--", "big.txt"]);
        run_git(&["commit", "-m", "init"]);

        // Write ~200 KiB of diff lines and verify streaming cap at 4 KiB truncates cleanly.
        let mut big_body = String::with_capacity(200 * 1024);
        for i in 0..4000 {
            big_body.push_str(&format!(
                "line_{i:04}_abcdefghijklmnopqrstuvwxyz_0123456789\n"
            ));
        }
        std::fs::write(dir.join("big.txt"), &big_body).expect("write big update");

        let diff = compute_git_diff_with_limit(
            &dir,
            Some("big.txt"),
            false,
            4096,
            Duration::from_secs(10),
        )
        .await
        .expect("bounded diff");

        assert!(
            diff.contains("[diff truncated"),
            "expected truncation marker in bounded diff"
        );
        assert!(
            diff.len() <= 4096 + 128,
            "bounded diff exceeded limit + marker: {} bytes",
            diff.len()
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn bidirectional_worktree_and_extra_roots_enforce_readonly_and_block_secrets() {
        let root = std::env::temp_dir().join(format!("orbit_bidir_wt_{}", uuid::Uuid::new_v4()));
        let repo_a = root.join("repo_a");
        let wt_a = root.join("wt_a");
        let wt_a_sib = root.join("wt_a_sib");
        let repo_b = root.join("repo_b");
        let outside = root.join("outside");
        tokio::fs::create_dir_all(repo_a.join("src"))
            .await
            .expect("mkdir repo_a");
        tokio::fs::create_dir_all(repo_b.join("src"))
            .await
            .expect("mkdir repo_b");
        tokio::fs::create_dir_all(&outside)
            .await
            .expect("mkdir outside");

        let init_repo = |dir: &std::path::Path| {
            let run = |args: &[&str]| {
                let status = std::process::Command::new("git")
                    .args(args)
                    .current_dir(dir)
                    .status()
                    .expect("run git");
                assert!(status.success(), "git {:?} failed", args);
            };
            run(&["init", "-b", "main"]);
            run(&["config", "core.autocrlf", "false"]);
            run(&["config", "user.email", "test@orbit.local"]);
            run(&["config", "user.name", "Orbit Test"]);
            run(&["add", "."]);
            run(&["commit", "-m", "init"]);
        };

        tokio::fs::write(repo_a.join("README.md"), "# Repo A\n")
            .await
            .expect("write a readme");
        tokio::fs::write(repo_a.join("src/main.rs"), "fn main() {}\n")
            .await
            .expect("write a main");
        init_repo(&repo_a);
        // Secret files inside primary checkout (untracked)
        tokio::fs::write(repo_a.join(".env"), "API_KEY=secret\n")
            .await
            .expect("write a env");

        tokio::fs::write(repo_b.join("normal.txt"), "repo B content\n")
            .await
            .expect("write b normal");
        init_repo(&repo_b);
        tokio::fs::write(repo_b.join(".env"), "DB_PASS=secret\n")
            .await
            .expect("write b env");
        tokio::fs::write(repo_b.join("id_rsa"), "PRIVATE KEY\n")
            .await
            .expect("write b key");
        tokio::fs::write(repo_b.join("credentials.json"), "{\"token\":1}\n")
            .await
            .expect("write b creds");
        tokio::fs::write(outside.join("secret.txt"), "unregistered\n")
            .await
            .expect("write outside");

        // Create two linked worktrees from repo_a
        for (wt_path, branch) in [(&wt_a, "feat-a"), (&wt_a_sib, "feat-sib")] {
            let status = std::process::Command::new("git")
                .args(["worktree", "add", "-b", branch])
                .arg(wt_path)
                .current_dir(&repo_a)
                .status()
                .expect("git worktree add");
            assert!(status.success(), "git worktree add failed");
        }

        // 1. Bidirectional worktree: cwd inside linked wt_a can read primary checkout & sibling worktree read-only
        let primary_readme = read_workspace_file_chunk_with_roots(
            &wt_a,
            &repo_a.join("README.md").to_string_lossy(),
            None,
            None,
            None,
            None,
            &[],
        )
        .await
        .expect("worktree -> primary checkout read must succeed");
        assert_eq!(primary_readme.content, "# Repo A\n");
        assert!(
            !primary_readme.writable,
            "worktree -> primary checkout must be read-only"
        );

        let sib_main = read_workspace_file_chunk_with_roots(
            &wt_a,
            &wt_a_sib.join("src/main.rs").to_string_lossy(),
            None,
            None,
            None,
            None,
            &[],
        )
        .await
        .expect("worktree -> sibling worktree read must succeed");
        assert_eq!(sib_main.content, "fn main() {}\n");
        assert!(
            !sib_main.writable,
            "worktree -> sibling worktree must be read-only"
        );

        // Primary checkout sensitive files stay blocked when reading from linked worktree
        assert!(
            read_workspace_file_chunk_with_roots(
                &wt_a,
                &repo_a.join(".env").to_string_lossy(),
                None,
                None,
                None,
                None,
                &[]
            )
            .await
            .is_err(),
            "worktree read of primary .env must be denied"
        );
        assert!(
            read_workspace_file_chunk_with_roots(
                &wt_a,
                &repo_a.join(".git/config").to_string_lossy(),
                None,
                None,
                None,
                None,
                &[],
            )
            .await
            .is_err(),
            "worktree read of .git/config must be denied"
        );

        // Cross-repo denied without extra_allowed_roots
        assert!(
            read_workspace_file_chunk_with_roots(
                &wt_a,
                &repo_b.join("normal.txt").to_string_lossy(),
                None,
                None,
                None,
                None,
                &[],
            )
            .await
            .is_err(),
            "unrelated repo must be denied without extra_allowed_roots"
        );

        // 2. Extra registered host roots allow normal files read-only while blocking secrets
        let extra_roots = vec![repo_b.clone()];
        let extra_ok = read_workspace_file_chunk_with_roots(
            &wt_a,
            &repo_b.join("normal.txt").to_string_lossy(),
            None,
            None,
            None,
            None,
            &extra_roots,
        )
        .await
        .expect("extra registered project file must be readable");
        assert_eq!(extra_ok.content, "repo B content\n");
        assert!(
            !extra_ok.writable,
            "extra registered root read must be read-only"
        );

        for denied_path in [
            repo_b.join(".env"),
            repo_b.join("id_rsa"),
            repo_b.join("credentials.json"),
            repo_b.join(".git/config"),
            outside.join("secret.txt"),
        ] {
            assert!(
                read_workspace_file_chunk_with_roots(
                    &wt_a,
                    &denied_path.to_string_lossy(),
                    None,
                    None,
                    None,
                    None,
                    &extra_roots,
                )
                .await
                .is_err(),
                "sensitive or unregistered path {} must be denied",
                denied_path.display()
            );
        }

        let _ = std::fs::remove_dir_all(&root);
    }

    #[tokio::test]
    async fn read_workspace_file_chunk_with_scope_authorizes_temp_files_readonly_and_blocks_escapes()
     {
        let root = std::env::temp_dir().join(format!("orbit_tmp_scope_{}", uuid::Uuid::new_v4()));
        let ws = root.join("workspace");
        let tmp_sub = root.join("logs");
        tokio::fs::create_dir_all(&ws).await.expect("mkdir ws");
        tokio::fs::create_dir_all(&tmp_sub)
            .await
            .expect("mkdir logs");

        let allowed_log = tmp_sub.join("final_make_check.log");
        let sibling_log = tmp_sub.join("unreferenced.log");
        let sensitive_env = tmp_sub.join(".env");
        let sensitive_key = tmp_sub.join("server.key");
        let sensitive_creds = tmp_sub.join("credentials.json");

        tokio::fs::write(&allowed_log, "make: ok\n")
            .await
            .expect("write allowed");
        tokio::fs::write(&sibling_log, "secret temp\n")
            .await
            .expect("write sibling");
        tokio::fs::write(&sensitive_env, "API_KEY=bad\n")
            .await
            .expect("write env");
        tokio::fs::write(&sensitive_key, "PRIVATE KEY\n")
            .await
            .expect("write key");
        tokio::fs::write(&sensitive_creds, "{}\n")
            .await
            .expect("write creds");

        let canon_allowed = crate::platform::canonicalize_clean_async(&allowed_log)
            .await
            .expect("canon allowed");
        let canon_env = crate::platform::canonicalize_clean_async(&sensitive_env)
            .await
            .expect("canon env");
        let canon_key = crate::platform::canonicalize_clean_async(&sensitive_key)
            .await
            .expect("canon key");
        let canon_creds = crate::platform::canonicalize_clean_async(&sensitive_creds)
            .await
            .expect("canon creds");

        let allow_list = vec![canon_allowed.clone(), canon_env, canon_key, canon_creds];
        let scope = WorkspaceFileReadScope {
            extra_attachments_dir: None,
            extra_allowed_roots: &[],
            extra_allowed_temp_files: &allow_list,
            ..Default::default()
        };

        // 1. Authorized temp file reads succeed read-only for normal workspace cwd
        let payload = read_workspace_file_chunk_with_scope(
            &ws,
            &allowed_log.to_string_lossy(),
            None,
            None,
            None,
            scope,
        )
        .await
        .expect("authorized temp file read must succeed");
        assert_eq!(payload.content, "make: ok\n");
        assert!(
            !payload.writable,
            "temp file read must be strictly read-only"
        );

        // 2. Authorized temp file also works when cwd is missing / unavailable
        let missing_cwd = root.join("deleted_workspace");
        let missing_payload = read_workspace_file_chunk_with_scope(
            &missing_cwd,
            &allowed_log.to_string_lossy(),
            None,
            None,
            None,
            scope,
        )
        .await
        .expect("authorized temp file read must succeed when cwd is unavailable");
        assert_eq!(missing_payload.content, "make: ok\n");
        assert!(!missing_payload.writable);

        // 3. Unreferenced sibling and sensitive temp filenames must remain denied
        for denied in [
            &sibling_log,
            &sensitive_env,
            &sensitive_key,
            &sensitive_creds,
        ] {
            assert!(
                read_workspace_file_chunk_with_scope(
                    &ws,
                    &denied.to_string_lossy(),
                    None,
                    None,
                    None,
                    scope,
                )
                .await
                .is_err(),
                "path {} must be denied",
                denied.display()
            );
        }

        // 4. allow_managed_artifacts = false must deny even authorized temp files
        assert!(
            resolve_contained_file_path(&ws, &allowed_log.to_string_lossy(), false, scope)
                .await
                .is_err(),
            "allow_managed_artifacts=false must deny temp file reads"
        );

        // 5. Symlink pointing to an authorized temp file must be rejected
        #[cfg(unix)]
        {
            let link_log = tmp_sub.join("link_make.log");
            std::os::unix::fs::symlink(&allowed_log, &link_log).expect("create symlink");
            assert!(
                read_workspace_file_chunk_with_scope(
                    &ws,
                    &link_log.to_string_lossy(),
                    None,
                    None,
                    None,
                    scope,
                )
                .await
                .is_err(),
                "symlink to authorized temp file must be rejected"
            );
        }

        let _ = std::fs::remove_dir_all(&root);
    }

    #[tokio::test]
    async fn read_media_range_serves_png_slices_enforces_etag_and_rejects_text() {
        let root = std::env::temp_dir().join(format!("orbit_media_range_{}", Uuid::new_v4()));
        let ws = root.join("repo");
        tokio::fs::create_dir_all(&ws).await.expect("create ws");

        let mut png_bytes = vec![0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A];
        png_bytes.extend_from_slice(&[0x42; 10_240]);
        tokio::fs::write(ws.join("shot.png"), &png_bytes)
            .await
            .expect("write png");
        tokio::fs::write(ws.join("notes.rs"), "fn main() {}")
            .await
            .expect("write rs");

        let scope = WorkspaceFileReadScope::default();
        let first = read_media_range_with_scope(&ws, "shot.png", 0, 4096, None, scope)
            .await
            .expect("read first range");
        assert_eq!(first.mime_type, "image/png");
        assert_eq!(first.total_size_bytes, png_bytes.len() as u64);
        assert_eq!(first.offset_bytes, 0);
        assert_eq!(first.data.as_slice(), &png_bytes[..4096]);
        assert!(!first.eof);
        assert!(!first.etag_mismatch);

        let second = read_media_range_with_scope(
            &ws,
            "shot.png",
            4096,
            8192,
            Some(first.etag.as_str()),
            scope,
        )
        .await
        .expect("read tail range");
        assert_eq!(second.offset_bytes, 4096);
        assert_eq!(second.data.as_slice(), &png_bytes[4096..]);
        assert!(second.eof);
        assert!(!second.etag_mismatch);

        let mismatch =
            read_media_range_with_scope(&ws, "shot.png", 0, 64, Some("wrong-etag"), scope)
                .await
                .expect("read with mismatched etag");
        assert!(mismatch.etag_mismatch);
        assert!(mismatch.data.is_empty());

        // Non-media text files must be rejected by magic-byte sniffing
        assert!(
            read_media_range_with_scope(&ws, "notes.rs", 0, 64, None, scope)
                .await
                .is_err()
        );

        let _ = tokio::fs::remove_dir_all(&root).await;
    }

    #[tokio::test]
    async fn referenced_file_and_media_link_scope_enforces_sniff_secrets_and_readonly() {
        let root = std::env::temp_dir().join(format!("orbit_ref_scope_{}", Uuid::new_v4()));
        let ws = root.join("workspace");
        let cache = root.join(".cache").join("mesh_craft");
        let git_dir = cache.join(".git");
        tokio::fs::create_dir_all(&ws).await.expect("mkdir ws");
        tokio::fs::create_dir_all(&git_dir)
            .await
            .expect("mkdir fake git");

        let real_jpg = cache.join("DD10105266-2_diff6x.jpg");
        let spoofed_jpg = cache.join("spoofed_secret.jpg");
        let structured_json = cache.join("metrics.json");
        let sensitive_env = cache.join(".env");
        let git_config = git_dir.join("config");
        let unreferenced_jpg = cache.join("unreferenced.jpg");

        let mut jpg_bytes = vec![0xFF, 0xD8, 0xFF, 0xE0];
        jpg_bytes.extend_from_slice(&[0x00, 0x10, b'J', b'F', b'I', b'F', 0x00, 0x01]);
        tokio::fs::write(&real_jpg, &jpg_bytes)
            .await
            .expect("write real jpg");
        tokio::fs::write(&spoofed_jpg, b"AWS_SECRET_ACCESS_KEY=super-secret\n")
            .await
            .expect("write spoofed jpg");
        tokio::fs::write(&structured_json, b"{\"pass\":true}\n")
            .await
            .expect("write structured json");
        tokio::fs::write(&sensitive_env, b"TOKEN=never\n")
            .await
            .expect("write env");
        tokio::fs::write(&git_config, b"[core]\n\trepositoryformatversion = 0\n")
            .await
            .expect("write git config");
        tokio::fs::write(&unreferenced_jpg, &jpg_bytes)
            .await
            .expect("write unreferenced jpg");

        let canon_real_jpg = crate::platform::canonicalize_clean_async(&real_jpg)
            .await
            .expect("canon real jpg");
        let canon_spoofed = crate::platform::canonicalize_clean_async(&spoofed_jpg)
            .await
            .expect("canon spoofed");
        let canon_json = crate::platform::canonicalize_clean_async(&structured_json)
            .await
            .expect("canon json");
        let canon_env = crate::platform::canonicalize_clean_async(&sensitive_env)
            .await
            .expect("canon env");
        let canon_git_cfg = crate::platform::canonicalize_clean_async(&git_config)
            .await
            .expect("canon git cfg");

        let referenced_list = vec![canon_json, canon_env.clone(), canon_git_cfg.clone()];
        let media_list = vec![canon_real_jpg, canon_spoofed, canon_env, canon_git_cfg];
        let scope = WorkspaceFileReadScope {
            extra_attachments_dir: None,
            extra_allowed_roots: &[],
            extra_allowed_temp_files: &[],
            extra_allowed_referenced_files: &referenced_list,
            extra_allowed_media_files: &media_list,
        };

        // 1. Media-link-authorized real JPEG succeeds in both media stream and ReadWorkspaceFile
        let auth = authorize_media_file_with_scope(&ws, &real_jpg.to_string_lossy(), scope)
            .await
            .expect("media-link JPEG must authorize");
        assert_eq!(auth.mime_type, "image/jpeg");
        assert!(auth.require_current_user_owner);

        let ws_media = read_workspace_file_chunk_with_scope(
            &ws,
            &format!("file://{}", real_jpg.to_string_lossy()),
            None,
            None,
            None,
            scope,
        )
        .await
        .expect("media-link JPEG must read via ReadWorkspaceFile");
        assert_eq!(ws_media.content_kind, "image");
        assert_eq!(ws_media.mime_type.as_deref(), Some("image/jpeg"));
        assert!(!ws_media.writable);

        // Text continuation offset on media-link-only authorization must be denied
        assert!(
            read_workspace_file_chunk_with_scope(
                &ws,
                &real_jpg.to_string_lossy(),
                Some(4),
                None,
                None,
                scope,
            )
            .await
            .is_err(),
            "offset continuation must be denied for extra_allowed_media_files"
        );

        // 2. Spoofed `.jpg` with plaintext secret MUST fail magic-byte sniff in both endpoints!
        assert!(
            authorize_media_file_with_scope(&ws, &spoofed_jpg.to_string_lossy(), scope)
                .await
                .is_err(),
            "spoofed plaintext .jpg must be denied by authorize_media_file_with_scope"
        );
        assert!(
            read_workspace_file_chunk_with_scope(
                &ws,
                &spoofed_jpg.to_string_lossy(),
                None,
                None,
                None,
                scope,
            )
            .await
            .is_err(),
            "spoofed plaintext .jpg must be denied by read_workspace_file_chunk_with_scope"
        );

        // 3. Structured-referenced non-media file succeeds read-only
        let json_payload = read_workspace_file_chunk_with_scope(
            &ws,
            &structured_json.to_string_lossy(),
            None,
            None,
            None,
            scope,
        )
        .await
        .expect("structured-referenced JSON must read");
        assert_eq!(json_payload.content, "{\"pass\":true}\n");
        assert!(!json_payload.writable);

        // 4. Sensitive files, `.git` internals, unreferenced files, and symlinks stay denied
        for denied in [&sensitive_env, &git_config, &unreferenced_jpg] {
            assert!(
                read_workspace_file_chunk_with_scope(
                    &ws,
                    &denied.to_string_lossy(),
                    None,
                    None,
                    None,
                    scope,
                )
                .await
                .is_err(),
                "path {} must remain denied",
                denied.display()
            );
        }
        assert!(
            resolve_contained_file_path(&ws, &real_jpg.to_string_lossy(), false, scope)
                .await
                .is_err(),
            "allow_managed_artifacts=false must deny referenced media"
        );

        #[cfg(unix)]
        {
            let link_jpg = cache.join("sym_diff.jpg");
            std::os::unix::fs::symlink(&real_jpg, &link_jpg).expect("create symlink");
            assert!(
                authorize_media_file_with_scope(&ws, &link_jpg.to_string_lossy(), scope)
                    .await
                    .is_err(),
                "symlink to referenced media must be rejected"
            );
        }

        let _ = tokio::fs::remove_dir_all(&root).await;
    }

    #[tokio::test]
    async fn account_slot_brain_and_claude_artifacts_preview_while_slot_credentials_and_symlinks_stay_denied()
     {
        let root =
            std::env::temp_dir().join(format!("orbit_slot_media_test_{}", uuid::Uuid::new_v4()));
        let ws = root.join("workspace");
        let orbit_home = root.join("custom_orbit_home");
        let attachments_dir = orbit_home.join("attachments");
        let agy_slot = orbit_home
            .join("account_slots")
            .join("antigravity")
            .join("slot_3");
        let agy_scratch = agy_slot
            .join(".gemini")
            .join("antigravity-cli")
            .join("brain")
            .join("614c1ee9-3223-4589-aac8-32da9671de5f")
            .join("scratch")
            .join("live_case_01a282bb");
        let agy_cache = agy_slot
            .join(".gemini")
            .join("antigravity-cli")
            .join("cache");
        let claude_slot = orbit_home
            .join("account_slots")
            .join("claude_code")
            .join("slot_1");
        let claude_projects = claude_slot.join("projects").join("demo");
        let claude_plans = claude_slot.join("plans");
        let codex_slot = orbit_home
            .join("account_slots")
            .join("codex")
            .join("slot_1");

        for dir in [
            &ws,
            &attachments_dir,
            &agy_scratch,
            &agy_cache,
            &claude_projects,
            &claude_plans,
            &codex_slot,
        ] {
            tokio::fs::create_dir_all(dir).await.expect("mkdir");
        }

        let jpeg_bytes = [0xFFu8, 0xD8, 0xFF, 0xE0, 0x00, 0x10, b'J', b'F', b'I', b'F'];
        let diff_jpg = agy_scratch.join("diff_raw_vs_v35_smooth.jpg");
        tokio::fs::write(&diff_jpg, jpeg_bytes)
            .await
            .expect("write slot brain jpeg");

        let claude_img = claude_projects.join("diagram.jpg");
        tokio::fs::write(&claude_img, jpeg_bytes)
            .await
            .expect("write claude slot project jpeg");

        let claude_plan = claude_plans.join("migration.md");
        tokio::fs::write(&claude_plan, "# Slot Plan\n")
            .await
            .expect("write claude slot plan");

        // Secret / credential files in the same account slots MUST remain strictly blocked.
        let agy_token = agy_cache.join("antigravity-oauth-token-unified");
        tokio::fs::write(&agy_token, jpeg_bytes)
            .await
            .expect("write fake oauth token");
        let agy_adc = agy_slot.join("adc.json");
        tokio::fs::write(&agy_adc, "{\"client_secret\":\"nope\"}")
            .await
            .expect("write adc");
        let agy_env_in_brain = agy_scratch.join(".env");
        tokio::fs::write(&agy_env_in_brain, "API_KEY=secret\n")
            .await
            .expect("write .env in brain");
        let claude_creds = claude_slot.join(".credentials.json");
        tokio::fs::write(&claude_creds, "{\"token\":\"nope\"}")
            .await
            .expect("write claude creds");
        let codex_auth = codex_slot.join("auth.json");
        tokio::fs::write(&codex_auth, "{\"token\":\"nope\"}")
            .await
            .expect("write codex auth");
        let pairing_secret = orbit_home.join("pairing-secret");
        tokio::fs::write(&pairing_secret, "secret")
            .await
            .expect("write pairing-secret");

        // Scope uses `extra_attachments_dir` (simulating `--home <orbit_home>` without env var).
        let scope = WorkspaceFileReadScope {
            extra_attachments_dir: Some(&attachments_dir),
            ..Default::default()
        };

        // 1. Exact Antigravity account-slot brain scratch image works in BOTH media & side-panel readers
        let desc = authorize_media_file_with_scope(&ws, &diff_jpg.to_string_lossy(), scope)
            .await
            .expect("Antigravity slot brain image must authorize for preview");
        assert_eq!(desc.mime_type, "image/jpeg");

        let side_panel = read_workspace_file_chunk_with_scope(
            &ws,
            &diff_jpg.to_string_lossy(),
            None,
            None,
            None,
            scope,
        )
        .await
        .expect("Antigravity slot brain image must open in side panel");
        assert_eq!(side_panel.content_kind, "image");
        assert!(!side_panel.writable);

        // 2. Claude Code slot project image & plan file also succeed read-only
        let claude_desc =
            authorize_media_file_with_scope(&ws, &claude_img.to_string_lossy(), scope)
                .await
                .expect("Claude slot project image must authorize");
        assert_eq!(claude_desc.mime_type, "image/jpeg");
        let plan_view = read_workspace_file_chunk_with_scope(
            &ws,
            &claude_plan.to_string_lossy(),
            None,
            None,
            None,
            scope,
        )
        .await
        .expect("Claude slot plan must read");
        assert_eq!(plan_view.content, "# Slot Plan\n");
        assert!(!plan_view.writable);

        // 3. Even if explicitly listed in `extra_allowed_media_files` / `extra_allowed_referenced_files`,
        // ALL slot credentials, OAuth caches, `.env` inside brain, and `$ORBIT_HOME` secrets stay denied.
        let hostile_canon: Vec<PathBuf> = [
            &agy_token,
            &agy_adc,
            &agy_env_in_brain,
            &claude_creds,
            &codex_auth,
            &pairing_secret,
        ]
        .into_iter()
        .map(|p| crate::platform::canonicalize_clean(p).expect("canon"))
        .collect();
        let hostile_scope = WorkspaceFileReadScope {
            extra_attachments_dir: Some(&attachments_dir),
            extra_allowed_referenced_files: &hostile_canon,
            extra_allowed_media_files: &hostile_canon,
            ..Default::default()
        };
        for denied in [
            &agy_token,
            &agy_adc,
            &agy_env_in_brain,
            &claude_creds,
            &codex_auth,
            &pairing_secret,
        ] {
            assert!(
                authorize_media_file_with_scope(&ws, &denied.to_string_lossy(), hostile_scope)
                    .await
                    .is_err(),
                "slot credential {} must remain denied for media stream",
                denied.display()
            );
            assert!(
                read_workspace_file_chunk_with_scope(
                    &ws,
                    &denied.to_string_lossy(),
                    None,
                    None,
                    None,
                    hostile_scope,
                )
                .await
                .is_err(),
                "slot credential {} must remain denied for workspace read",
                denied.display()
            );
        }

        // 4. Symlinks inside slot `brain/` (both escaping to OAuth cache AND leaf symlinks inside
        // brain) and uppercase `.GIT` internals MUST remain strictly denied.
        let upper_git = agy_scratch.join(".GIT");
        tokio::fs::create_dir_all(&upper_git)
            .await
            .expect("mkdir .GIT");
        let upper_git_cfg = upper_git.join("config");
        tokio::fs::write(&upper_git_cfg, "[core]\n")
            .await
            .expect("write .GIT/config");
        assert!(
            read_workspace_file_chunk_with_scope(
                &ws,
                &upper_git_cfg.to_string_lossy(),
                None,
                None,
                None,
                hostile_scope,
            )
            .await
            .is_err(),
            "uppercase .GIT/config inside slot brain must be denied"
        );

        #[cfg(unix)]
        {
            let escape_link = agy_scratch.join("escape_token.jpg");
            std::os::unix::fs::symlink(&agy_token, &escape_link).expect("create escape symlink");
            assert!(
                authorize_media_file_with_scope(&ws, &escape_link.to_string_lossy(), hostile_scope)
                    .await
                    .is_err(),
                "symlink from slot brain to OAuth cache must be strictly denied"
            );
            assert!(
                read_workspace_file_chunk_with_scope(
                    &ws,
                    &escape_link.to_string_lossy(),
                    None,
                    None,
                    None,
                    hostile_scope,
                )
                .await
                .is_err(),
                "symlink from slot brain to OAuth cache must fail workspace read"
            );

            let internal_link = agy_scratch.join("alias_diff.jpg");
            std::os::unix::fs::symlink(&diff_jpg, &internal_link)
                .expect("create internal leaf symlink");
            assert!(
                authorize_media_file_with_scope(&ws, &internal_link.to_string_lossy(), scope)
                    .await
                    .is_err(),
                "leaf symlink inside slot brain must be strictly denied"
            );
        }

        let _ = tokio::fs::remove_dir_all(&root).await;
    }
}
