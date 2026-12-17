//! Agent-referenced file validation and timeline reference lookup.
//!
//! Never allowlists system temp or arbitrary outside directories as browsable roots; instead,
//! allows read-only validation ONLY when an exact canonicalized regular file (owned by the
//! current Unix user, never a symlink) was explicitly referenced in structured timeline,
//! provider subagent, `/btw` side-question, client replica metadata, or (strictly for
//! magic-byte-verified media files) an explicit agent message link/URI.

use std::collections::HashSet;
use std::ffi::OsStr;
use std::path::{Component, Path, PathBuf};

use orbit_protocol::{
    SideQuestionAttachment, SideQuestionQuote, SideQuestionStepRecord, TimelinePayload,
    ToolCallDetail,
};
use rusqlite::params;

use crate::{OrbitStore, StoreError};

pub use crate::permission_rules::canonicalize_clean;

const MAX_CANDIDATE_EVENT_ROWS: i64 = 256;
const MAX_CANDIDATE_SIDE_QUESTION_ROWS: i64 = 128;
const MAX_CANDIDATE_ARTIFACT_ROWS: i64 = 128;
const MAX_EXTRACTED_TEXT_REFS: usize = 256;

/// Return `true` when `lower_name` (already ASCII-lowercased filename) matches a known secret,
/// credential, private key, or non-template `.env` file.
#[must_use]
pub fn is_sensitive_secret_filename(lower_name: &str) -> bool {
    if matches!(
        lower_name,
        "id_rsa"
            | "id_ed25519"
            | "id_ecdsa"
            | "id_dsa"
            | "authorized_keys"
            | "host-keypair.json"
            | "mcp-token"
            | "pairing-secret"
            | ".netrc"
            | ".npmrc"
            | ".pypirc"
            | ".git-credentials"
            | "secrets.json"
            | "secrets.yaml"
            | "secrets.yml"
            | "credentials.json"
            | ".envrc"
    ) {
        return true;
    }
    if lower_name == ".env" || lower_name.starts_with(".env.") {
        let is_template = matches!(
            lower_name,
            ".env.example" | ".env.sample" | ".env.template" | ".env.dist"
        );
        if !is_template {
            return true;
        }
    }
    lower_name.ends_with(".pem")
        || lower_name.ends_with(".key")
        || lower_name.ends_with(".p12")
        || lower_name.ends_with(".pfx")
        || lower_name.ends_with(".p8")
        || lower_name.ends_with(".jks")
}

/// Normalize a path into a prefix-comparison key: strips Windows `\\?\` / `\\?\UNC\` verbatim
/// prefixes, unifies `\` -> `/`, trims trailing separators, and lowercases when
/// `case_insensitive` (Windows NTFS semantics) so `\\?\C:\Users\Alice` == `c:/users/alice`.
#[must_use]
pub fn sensitive_path_key(path: &Path, case_insensitive: bool) -> String {
    let raw = path.to_string_lossy();
    let stripped: std::borrow::Cow<'_, str> = if let Some(unc) = raw
        .strip_prefix(r"\\?\UNC\")
        .or_else(|| raw.strip_prefix("//?/UNC/"))
    {
        std::borrow::Cow::Owned(format!(r"\\{unc}"))
    } else if let Some(rest) = raw
        .strip_prefix(r"\\?\")
        .or_else(|| raw.strip_prefix("//?/"))
    {
        std::borrow::Cow::Borrowed(rest)
    } else {
        raw
    };
    let mut key = stripped.replace('\\', "/");
    while key.len() > 1 && key.ends_with('/') && !key.ends_with(":/") {
        key.pop();
    }
    if case_insensitive {
        key = key.to_lowercase();
    }
    key
}

/// Component-aware prefix test on normalized keys (`/a/b` contains `/a/b/c`, not `/a/bc`).
#[must_use]
pub fn sensitive_key_has_prefix(path_key: &str, prefix_key: &str) -> bool {
    if prefix_key.is_empty() {
        return false;
    }
    path_key == prefix_key
        || (path_key.starts_with(prefix_key)
            && (prefix_key.ends_with('/')
                || path_key.as_bytes().get(prefix_key.len()) == Some(&b'/')))
}

fn is_valid_account_slot_segment(seg: &str) -> bool {
    !seg.is_empty()
        && seg != "."
        && seg != ".."
        && seg
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'))
}

/// Return `true` iff `rel_key` (normalized `/` path strictly relative to an `$ORBIT_HOME` root,
/// already lowercased on case-insensitive platforms via [`sensitive_path_key`]) points strictly
/// inside an isolated provider account slot's non-credential artifact/brain/plan directory (the
/// exact mirror of default `~/.gemini/antigravity-cli/brain`, `~/.claude/projects`, and
/// `~/.claude/plans`), never matching OAuth token caches, `auth.json`, `adc.json`,
/// `.credentials.json`, `.git`, or any sensitive secret filename.
#[must_use]
pub(crate) fn is_safe_account_slot_artifact_relative_key(rel_key: &str) -> bool {
    let parts: Vec<&str> = rel_key.split('/').collect();
    if parts.len() < 5 || parts[0] != "account_slots" {
        return false;
    }
    let provider = parts[1];
    let slot_id = parts[2];
    if !is_valid_account_slot_segment(slot_id) {
        return false;
    }
    let tail: &[&str] = match provider {
        "antigravity"
            if parts.len() >= 7
                && parts[3] == ".gemini"
                && parts[4] == "antigravity-cli"
                && parts[5] == "brain" =>
        {
            &parts[6..]
        }
        "claude_code" if parts.len() >= 5 && matches!(parts[3], "projects" | "plans") => {
            &parts[4..]
        }
        "claude_code"
            if parts.len() >= 6
                && parts[3] == ".claude"
                && matches!(parts[4], "projects" | "plans") =>
        {
            &parts[5..]
        }
        _ => return false,
    };
    if tail.is_empty()
        || tail.iter().any(|seg| {
            seg.is_empty() || *seg == "." || *seg == ".." || seg.eq_ignore_ascii_case(".git")
        })
    {
        return false;
    }
    let file_name = tail[tail.len() - 1];
    !is_sensitive_secret_filename(&file_name.to_ascii_lowercase())
}

/// Return `true` iff `canonical` points strictly inside a non-credential isolated account-slot
/// artifact subdirectory under any candidate `orbit_homes` root, excluding `.git` and sensitive
/// secret filenames.
#[must_use]
pub fn is_safe_account_slot_artifact_path_with(
    canonical: &Path,
    orbit_homes: &[&Path],
    case_insensitive: bool,
) -> bool {
    let target_key = sensitive_path_key(canonical, case_insensitive);
    for oh in orbit_homes {
        let oh_key = sensitive_path_key(oh, case_insensitive);
        let base = oh_key.trim_end_matches('/');
        if base.is_empty() || !sensitive_key_has_prefix(&target_key, base) {
            continue;
        }
        if let Some(rel) = target_key
            .strip_prefix(base)
            .and_then(|rest| rest.strip_prefix('/'))
            && is_safe_account_slot_artifact_relative_key(rel)
        {
            return true;
        }
    }
    false
}

/// Pure SSOT sensitive-path policy shared by `orbit-daemon` and `orbit-client-core`: blocks
/// read-only access outside the active workspace to OS/cloud/Orbit credential stores, `.env`
/// secrets, and private keys, while permitting files strictly inside `$ORBIT_HOME/worktrees`,
/// `$ORBIT_HOME/attachments`, or an isolated account slot's non-credential artifact/brain/plan
/// subdirectory (never exposing slot OAuth tokens, caches, `auth.json`, `adc.json`, or
/// `.credentials.json`).
#[must_use]
pub fn is_sensitive_read_only_path_with(
    canonical: &Path,
    home: Option<&Path>,
    orbit_homes: &[&Path],
    case_insensitive: bool,
) -> bool {
    let norm = sensitive_path_key(canonical, true);
    if norm == "/etc/shadow" || norm == "/etc/sudoers" {
        return true;
    }
    let target_key = sensitive_path_key(canonical, case_insensitive);
    if let Some(h) = home {
        let home_key = sensitive_path_key(h, case_insensitive);
        for rel in [
            ".ssh",
            ".aws",
            ".gnupg",
            ".kube",
            ".config/gh",
            ".config/gcloud",
            ".config/op",
            ".azure",
            ".netrc",
            ".npmrc",
            ".pypirc",
            ".git-credentials",
            ".docker/config.json",
        ] {
            let rel_key = if case_insensitive {
                rel.to_lowercase()
            } else {
                rel.to_string()
            };
            let blocked = format!("{}/{rel_key}", home_key.trim_end_matches('/'));
            if sensitive_key_has_prefix(&target_key, &blocked) {
                return true;
            }
        }
    }
    for oh in orbit_homes {
        let oh_key = sensitive_path_key(oh, case_insensitive);
        if sensitive_key_has_prefix(&target_key, &oh_key) {
            let base = oh_key.trim_end_matches('/');
            let wt = format!("{base}/worktrees");
            let att = format!("{base}/attachments");
            let in_safe_slot_artifact = target_key
                .strip_prefix(base)
                .and_then(|rest| rest.strip_prefix('/'))
                .is_some_and(is_safe_account_slot_artifact_relative_key);
            let in_safe_orbit_subdir = sensitive_key_has_prefix(&target_key, &wt)
                || sensitive_key_has_prefix(&target_key, &att)
                || in_safe_slot_artifact;
            if !in_safe_orbit_subdir {
                return true;
            }
        }
    }
    let file_name = target_key.rsplit('/').next().unwrap_or_default();
    !file_name.is_empty() && is_sensitive_secret_filename(&file_name.to_ascii_lowercase())
}

/// Controls which timeline surfaces may authorize an agent-referenced file outside the workspace.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FileReferenceMatchMode {
    /// Only structured tool-call (`FileRead`/`FileEdit`), background-task log, permission/plan,
    /// prompt-badge, and `/btw` step/attachment/quote metadata. Never matches prose/stdout.
    StructuredOnly,
    /// Structured metadata plus explicit Markdown link/image destinations, HTML `src`/`href`
    /// attributes, and `file://` URIs in `assistant_message`, `agent_message`, and `/btw`
    /// answers. Callers MUST pair this mode with 4 KiB magic-byte media sniffing so plaintext
    /// secrets can never be read through an assistant link.
    StructuredAndMediaLinks,
}

#[cfg(unix)]
static TMP_UID_PROBE_SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

/// Resolve the current process's effective Unix user ID without `unsafe` FFI.
#[cfg(unix)]
pub fn current_unix_uid() -> std::io::Result<u32> {
    use std::os::unix::fs::MetadataExt;
    use std::process::{Command, Stdio};
    use std::sync::OnceLock;
    use std::sync::atomic::Ordering;

    static CACHED_UID: OnceLock<u32> = OnceLock::new();
    if let Some(&uid) = CACHED_UID.get() {
        return Ok(uid);
    }
    #[cfg(target_os = "linux")]
    if let Ok(meta) = std::fs::metadata("/proc/self") {
        let uid = meta.uid();
        let _ = CACHED_UID.set(uid);
        return Ok(uid);
    }
    if let Ok(out) = Command::new("id")
        .arg("-u")
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        && out.status.success()
        && let Ok(uid) = String::from_utf8_lossy(&out.stdout).trim().parse::<u32>()
    {
        let _ = CACHED_UID.set(uid);
        return Ok(uid);
    }

    let probe = std::env::temp_dir().join(format!(
        ".orbit-uid-probe-{}-{}",
        std::process::id(),
        TMP_UID_PROBE_SEQ.fetch_add(1, Ordering::Relaxed)
    ));
    let file = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&probe)?;
    let meta = file.metadata()?;
    drop(file);
    let _ = std::fs::remove_file(&probe);
    let uid = meta.uid();
    let _ = CACHED_UID.set(uid);
    Ok(uid)
}

/// Return `true` only when `meta` is owned by the current Unix UID (fail-closed on lookup errors).
#[cfg(unix)]
pub fn is_metadata_owned_by_current_unix_user(meta: &std::fs::Metadata) -> bool {
    use std::os::unix::fs::MetadataExt;
    let Ok(my_uid) = current_unix_uid() else {
        return false;
    };
    meta.uid() == my_uid
}

/// Return deduplicated canonicalized system temporary roots (`std::env::temp_dir()` plus `/tmp` on Unix).
pub fn canonical_system_temp_roots() -> Vec<PathBuf> {
    #[cfg(unix)]
    let raw_roots = [std::env::temp_dir(), PathBuf::from("/tmp")];
    #[cfg(not(unix))]
    let raw_roots = [std::env::temp_dir()];

    let mut seen = HashSet::new();
    let mut out = Vec::new();
    for root in raw_roots {
        if let Ok(canon) = canonicalize_clean(&root)
            && seen.insert(canon.clone())
        {
            out.push(canon);
        }
    }
    out
}

/// Return `true` iff `canonical` is strictly inside a system temp directory (never the root itself).
pub fn is_path_strictly_inside_system_temp(canonical: &Path) -> bool {
    canonical_system_temp_roots()
        .into_iter()
        .any(|root| canonical.starts_with(&root) && canonical != root)
}

fn resolve_user_home_dir() -> Option<PathBuf> {
    let home = std::env::var_os("HOME").filter(|v| !v.is_empty());
    let userprofile = std::env::var_os("USERPROFILE").filter(|v| !v.is_empty());
    let ordered = if cfg!(windows) {
        [userprofile, home]
    } else {
        [home, userprofile]
    };
    if let Some(found) = ordered.into_iter().flatten().next() {
        return Some(PathBuf::from(found));
    }
    #[cfg(windows)]
    if let (Some(drive), Some(path)) = (
        std::env::var_os("HOMEDRIVE").filter(|v| !v.is_empty()),
        std::env::var_os("HOMEPATH").filter(|v| !v.is_empty()),
    ) {
        let mut combined = drive;
        combined.push(path);
        return Some(PathBuf::from(combined));
    }
    None
}

/// Validate that `raw_path` points directly (never via a symlink) to an existing regular file
/// owned by the current Unix user (accepting `file://` URIs, percent-encoding, and `~/` paths).
/// Does NOT restrict to system temp roots; callers must still enforce sensitive-path, `.git`,
/// timeline-reference, and (for link-authorized media) magic-byte sniffing checks.
pub fn validate_referenced_file_candidate(raw_path: &str) -> Option<PathBuf> {
    let normalized = normalize_referenced_path(raw_path)?;
    let candidate = Path::new(&normalized);
    if !candidate.is_absolute()
        || candidate
            .components()
            .any(|c| matches!(c, Component::ParentDir))
    {
        return None;
    }

    let lmeta_cand = std::fs::symlink_metadata(candidate).ok()?;
    if lmeta_cand.file_type().is_symlink() || !lmeta_cand.is_file() {
        return None;
    }

    let canonical = canonicalize_clean(candidate).ok()?;

    let lmeta_canon = std::fs::symlink_metadata(&canonical).ok()?;
    if lmeta_canon.file_type().is_symlink() || !lmeta_canon.is_file() {
        return None;
    }
    #[cfg(unix)]
    if !is_metadata_owned_by_current_unix_user(&lmeta_canon) {
        return None;
    }

    Some(canonical)
}

/// Validate that `raw_path` points directly (never via a symlink) to an existing regular file
/// strictly inside a system temporary directory and owned by the current Unix user.
pub fn validate_temp_file_candidate(raw_path: &str) -> Option<PathBuf> {
    validate_referenced_file_candidate(raw_path)
        .filter(|canonical| is_path_strictly_inside_system_temp(canonical))
}

fn build_target_aliases(canonical_target: &Path) -> Vec<String> {
    let mut aliases = Vec::with_capacity(4);
    let canon_str = canonical_target.to_string_lossy().to_string();
    aliases.push(canon_str);

    #[cfg(target_os = "macos")]
    {
        let s = canonical_target.to_string_lossy();
        if let Some(stripped) = s.strip_prefix("/private")
            && (stripped.starts_with("/tmp/") || stripped.starts_with("/var/"))
            && !aliases.iter().any(|a| a == stripped)
        {
            aliases.push(stripped.to_string());
        }
    }

    let raw_temp = std::env::temp_dir();
    if let Ok(canon_temp) = canonicalize_clean(&raw_temp)
        && raw_temp != canon_temp
        && let Ok(rel) = canonical_target.strip_prefix(&canon_temp)
    {
        let alt = raw_temp.join(rel).to_string_lossy().to_string();
        if !aliases.iter().any(|a| a == &alt) {
            aliases.push(alt);
        }
    }

    if let Some(raw_home) = resolve_user_home_dir()
        && let Ok(canon_home) = canonicalize_clean(&raw_home)
        && raw_home != canon_home
        && let Ok(rel) = canonical_target.strip_prefix(&canon_home)
    {
        let alt = raw_home.join(rel).to_string_lossy().to_string();
        if !aliases.iter().any(|a| a == &alt) {
            aliases.push(alt);
        }
    }

    aliases
}

fn normalize_referenced_path(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    let lower = trimmed.to_ascii_lowercase();
    if lower.starts_with("http://") || lower.starts_with("https://") || lower.starts_with("data:") {
        return None;
    }
    let normalized = orbit_protocol::media::normalize_media_path_input(trimmed);
    let norm = normalized.trim();
    if norm.is_empty() {
        return None;
    }
    if let Some(rest) = norm.strip_prefix("~/").or_else(|| norm.strip_prefix(r"~\")) {
        let home = resolve_user_home_dir()?;
        return Some(home.join(rest).to_string_lossy().to_string());
    }
    Some(norm.to_string())
}

fn referenced_path_matches_target(
    raw_ref: &str,
    canonical_target: &Path,
    target_file_name: &OsStr,
    target_aliases: &[String],
) -> bool {
    let Some(norm) = normalize_referenced_path(raw_ref) else {
        return false;
    };
    let ref_path = Path::new(&norm);
    if !ref_path.is_absolute()
        || ref_path
            .components()
            .any(|c| matches!(c, Component::ParentDir))
    {
        return false;
    }
    if target_aliases.iter().any(|alias| alias == &norm) {
        return true;
    }
    if ref_path.file_name() != Some(target_file_name) {
        return false;
    }
    canonicalize_clean(ref_path)
        .ok()
        .is_some_and(|canon| canon == canonical_target)
}

fn push_unique_ref(out: &mut Vec<String>, seen: &mut HashSet<String>, raw: &str) {
    if out.len() >= MAX_EXTRACTED_TEXT_REFS {
        return;
    }
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return;
    }
    let lower = trimmed.to_ascii_lowercase();
    if lower.starts_with("http://")
        || lower.starts_with("https://")
        || lower.starts_with("data:")
        || lower.starts_with("mailto:")
        || trimmed.starts_with('#')
    {
        return;
    }
    if seen.insert(trimmed.to_string()) {
        out.push(trimmed.to_string());
    }
}

/// Strip `#fragment` / `?query` from Markdown link destinations that are non-`file://` paths
/// (e.g., `/path/to/image.png?v=1#top`), while leaving `file://` URIs intact for
/// `normalize_media_path_input`.
fn strip_link_destination_query_fragment(dest: &str) -> &str {
    let lower = dest.to_ascii_lowercase();
    if lower.starts_with("file://") {
        return dest;
    }
    let no_frag = dest.split('#').next().unwrap_or(dest);
    no_frag.split('?').next().unwrap_or(no_frag)
}

fn extract_markdown_inline_links(text: &str, out: &mut Vec<String>, seen: &mut HashSet<String>) {
    let bytes = text.as_bytes();
    let mut i = 0usize;
    while i + 2 < bytes.len() && out.len() < MAX_EXTRACTED_TEXT_REFS {
        if bytes[i] == b']' && bytes[i + 1] == b'(' {
            let mut j = i + 2;
            while j < bytes.len() && matches!(bytes[j], b' ' | b'\t') {
                j += 1;
            }
            if j >= bytes.len() {
                break;
            }
            if bytes[j] == b'<' {
                let start = j + 1;
                let mut end = start;
                while end < bytes.len() && !matches!(bytes[end], b'>' | b'\n' | b'\r') {
                    end += 1;
                }
                if end < bytes.len() && bytes[end] == b'>' {
                    let dest = strip_link_destination_query_fragment(&text[start..end]);
                    push_unique_ref(out, seen, dest);
                    i = end + 1;
                    continue;
                }
            } else {
                let start = j;
                let mut end = start;
                let mut depth = 0usize;
                while end < bytes.len() {
                    let b = bytes[end];
                    if matches!(b, b'\n' | b'\r') {
                        break;
                    }
                    if b == b'(' {
                        depth += 1;
                    } else if b == b')' {
                        if depth == 0 {
                            break;
                        }
                        depth -= 1;
                    } else if matches!(b, b' ' | b'\t') && depth == 0 {
                        // Start of optional Markdown link title: `(dest "title")`
                        break;
                    }
                    end += 1;
                }
                if end > start && end < bytes.len() && matches!(bytes[end], b')' | b' ' | b'\t') {
                    let dest = strip_link_destination_query_fragment(&text[start..end]);
                    push_unique_ref(out, seen, dest);
                    i = end + 1;
                    continue;
                }
            }
        }
        i += 1;
    }
}

fn extract_markdown_ref_definitions(text: &str, out: &mut Vec<String>, seen: &mut HashSet<String>) {
    for line in text.lines() {
        if out.len() >= MAX_EXTRACTED_TEXT_REFS {
            break;
        }
        let trimmed = line.trim_start();
        if !trimmed.starts_with('[') {
            continue;
        }
        let Some((_, after_colon)) = trimmed.split_once("]:") else {
            continue;
        };
        let rest = after_colon.trim_start();
        if let Some(after_lt) = rest.strip_prefix('<') {
            if let Some(end) = after_lt.find('>') {
                let dest = strip_link_destination_query_fragment(&after_lt[..end]);
                push_unique_ref(out, seen, dest);
            }
        } else if let Some(tok) = rest.split_whitespace().next() {
            let dest = strip_link_destination_query_fragment(tok);
            push_unique_ref(out, seen, dest);
        }
    }
}

fn extract_html_src_and_href_attrs(text: &str, out: &mut Vec<String>, seen: &mut HashSet<String>) {
    let bytes = text.as_bytes();
    let mut i = 0usize;
    while i + 5 < bytes.len() && out.len() < MAX_EXTRACTED_TEXT_REFS {
        let attr_len = if i + 3 < bytes.len()
            && bytes[i..i + 3].eq_ignore_ascii_case(b"src")
            && (i == 0 || bytes[i - 1].is_ascii_whitespace() || bytes[i - 1] == b'<')
        {
            3
        } else if i + 4 < bytes.len()
            && bytes[i..i + 4].eq_ignore_ascii_case(b"href")
            && (i == 0 || bytes[i - 1].is_ascii_whitespace() || bytes[i - 1] == b'<')
        {
            4
        } else {
            i += 1;
            continue;
        };

        let mut j = i + attr_len;
        while j < bytes.len() && bytes[j].is_ascii_whitespace() {
            j += 1;
        }
        if j >= bytes.len() || bytes[j] != b'=' {
            i += 1;
            continue;
        }
        j += 1;
        while j < bytes.len() && bytes[j].is_ascii_whitespace() {
            j += 1;
        }
        if j >= bytes.len() {
            break;
        }
        let quote = bytes[j];
        if quote == b'"' || quote == b'\'' {
            let start = j + 1;
            if let Some(rel_end) = text[start..].find(quote as char) {
                let dest = strip_link_destination_query_fragment(&text[start..start + rel_end]);
                push_unique_ref(out, seen, dest);
                i = start + rel_end + 1;
                continue;
            }
        } else {
            let start = j;
            let mut end = start;
            while end < bytes.len()
                && !bytes[end].is_ascii_whitespace()
                && !matches!(bytes[end], b'>' | b'"' | b'\'')
            {
                end += 1;
            }
            if end > start {
                let dest = strip_link_destination_query_fragment(&text[start..end]);
                push_unique_ref(out, seen, dest);
                i = end;
                continue;
            }
        }
        i += 1;
    }
}

fn extract_bare_file_uris(text: &str, out: &mut Vec<String>, seen: &mut HashSet<String>) {
    let bytes = text.as_bytes();
    let mut i = 0usize;
    while i + 7 < bytes.len() && out.len() < MAX_EXTRACTED_TEXT_REFS {
        if bytes[i..i + 7].eq_ignore_ascii_case(b"file://") {
            let start = i;
            let mut end = i + 7;
            let mut paren_depth = 0usize;
            while let Some(ch) = text[end..].chars().next() {
                if ch.is_whitespace()
                    || matches!(
                        ch,
                        '"' | '\''
                            | '`'
                            | '<'
                            | '>'
                            | ']'
                            | ','
                            | ';'
                            | '）'
                            | '】'
                            | '。'
                            | '、'
                            | '，'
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
                end += ch.len_utf8();
            }
            let token = text[start..end].trim_end_matches(['.', ':']);
            if token.len() > 7 {
                push_unique_ref(out, seen, token);
            }
            i = end;
            continue;
        }
        i += 1;
    }
}

/// Extract explicit file link destinations and `file://` URIs from Markdown/HTML message text
/// (`[label](dest)`, `![alt](dest)`, `[id]: dest`, `src="..."`/`href="..."`, and bare `file://`).
pub(crate) fn extract_markdown_and_uri_file_refs(text: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut seen = HashSet::new();
    extract_markdown_inline_links(text, &mut out, &mut seen);
    extract_markdown_ref_definitions(text, &mut out, &mut seen);
    extract_html_src_and_href_attrs(text, &mut out, &mut seen);
    extract_bare_file_uris(text, &mut out, &mut seen);
    out
}

fn extract_legacy_log_path_from_line(line: &str) -> Option<&str> {
    const FILE_SCHEME: &str = "file://";
    for marker in ["Task logs are available at: file://", "Log: file://"] {
        if let Some(idx) = line.find(marker) {
            let path_start = idx + marker.len();
            let rest = &line[path_start..];
            let token = rest
                .split(|c: char| c.is_whitespace() || matches!(c, '"' | '\'' | ')'))
                .next()
                .unwrap_or("")
                .trim_end_matches('.');
            if !token.is_empty() {
                let uri_start = path_start - FILE_SCHEME.len();
                return Some(&line[uri_start..path_start + token.len()]);
            }
        }
    }
    None
}

fn extract_legacy_bg_task_log_path(output_preview: &str) -> Option<&str> {
    const MARKER: &str = "Tool is running as a background task with task id:";
    let mut lines = output_preview.lines().enumerate();
    let mut marker_rest: Option<&str> = None;
    let mut marker_idx: usize = 0;

    for (idx, raw_line) in lines.by_ref() {
        let line = raw_line.trim_end_matches('\r');
        if line.trim().is_empty() || line.starts_with("Created At:") {
            if idx >= 4 {
                return None;
            }
            continue;
        }
        if line.starts_with("Completed At:")
            || line.starts_with("Command exited with code")
            || line.starts_with("Showing lines ")
            || line.starts_with("Command output:")
        {
            return None;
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

    for (idx, raw_line) in lines {
        if idx > marker_idx + 10 {
            break;
        }
        let line = raw_line.trim_end_matches('\r');
        if line.starts_with("Log output:") {
            break;
        }
        if let Some(path) = extract_legacy_log_path_from_line(line) {
            return Some(path);
        }
    }
    None
}

fn tool_call_detail_references_temp_file(
    detail: &ToolCallDetail,
    canonical_target: &Path,
    target_file_name: &OsStr,
    target_aliases: &[String],
) -> bool {
    match detail {
        ToolCallDetail::FileRead { path, .. } | ToolCallDetail::FileEdit { path, .. } => {
            referenced_path_matches_target(path, canonical_target, target_file_name, target_aliases)
        }
        ToolCallDetail::Shell { .. }
        | ToolCallDetail::Search { .. }
        | ToolCallDetail::Subagent { .. }
        | ToolCallDetail::Generic { .. } => false,
    }
}

fn timeline_payload_matches_with_precomputed(
    payload: &TimelinePayload,
    canonical_target: &Path,
    target_file_name: &OsStr,
    target_aliases: &[String],
    mode: FileReferenceMatchMode,
) -> bool {
    match payload {
        TimelinePayload::ToolCall {
            detail,
            background_task,
            ..
        } => {
            if tool_call_detail_references_temp_file(
                detail,
                canonical_target,
                target_file_name,
                target_aliases,
            ) {
                return true;
            }
            if let Some(log_path) = background_task
                .as_ref()
                .and_then(|bg| bg.log_path.as_deref())
                && referenced_path_matches_target(
                    log_path,
                    canonical_target,
                    target_file_name,
                    target_aliases,
                )
            {
                return true;
            }
            if let ToolCallDetail::Shell {
                output_preview: Some(out),
                ..
            } = detail
                && let Some(legacy_log_path) = extract_legacy_bg_task_log_path(out)
            {
                return referenced_path_matches_target(
                    legacy_log_path,
                    canonical_target,
                    target_file_name,
                    target_aliases,
                );
            }
            false
        }
        TimelinePayload::PermissionRequest {
            detail,
            plan_approval,
            ..
        } => {
            if tool_call_detail_references_temp_file(
                detail,
                canonical_target,
                target_file_name,
                target_aliases,
            ) || plan_approval
                .as_ref()
                .and_then(|p| p.plan_file_path.as_deref())
                .is_some_and(|p| {
                    referenced_path_matches_target(
                        p,
                        canonical_target,
                        target_file_name,
                        target_aliases,
                    )
                })
            {
                return true;
            }
            if mode == FileReferenceMatchMode::StructuredAndMediaLinks
                && let Some(plan) = plan_approval.as_ref()
            {
                if extract_markdown_and_uri_file_refs(&plan.plan_markdown)
                    .into_iter()
                    .any(|r| {
                        referenced_path_matches_target(
                            &r,
                            canonical_target,
                            target_file_name,
                            target_aliases,
                        )
                    })
                {
                    return true;
                }
                if plan.summary.as_deref().is_some_and(|summary| {
                    extract_markdown_and_uri_file_refs(summary)
                        .into_iter()
                        .any(|r| {
                            referenced_path_matches_target(
                                &r,
                                canonical_target,
                                target_file_name,
                                target_aliases,
                            )
                        })
                }) {
                    return true;
                }
            }
            false
        }
        TimelinePayload::UserPrompt { text, badges, .. } => {
            if badges.iter().any(|badge| {
                badge.path.as_deref().is_some_and(|p| {
                    referenced_path_matches_target(
                        p,
                        canonical_target,
                        target_file_name,
                        target_aliases,
                    )
                })
            }) {
                return true;
            }
            mode == FileReferenceMatchMode::StructuredAndMediaLinks
                && extract_markdown_and_uri_file_refs(text)
                    .into_iter()
                    .any(|r| {
                        referenced_path_matches_target(
                            &r,
                            canonical_target,
                            target_file_name,
                            target_aliases,
                        )
                    })
        }
        TimelinePayload::AssistantMessage { text, .. }
        | TimelinePayload::AgentMessage { text, .. } => match mode {
            FileReferenceMatchMode::StructuredOnly => false,
            FileReferenceMatchMode::StructuredAndMediaLinks => {
                extract_markdown_and_uri_file_refs(text)
                    .into_iter()
                    .any(|r| {
                        referenced_path_matches_target(
                            &r,
                            canonical_target,
                            target_file_name,
                            target_aliases,
                        )
                    })
            }
        },
        TimelinePayload::AssistantThinking { .. }
        | TimelinePayload::PermissionResolved { .. }
        | TimelinePayload::QuestionRequest { .. }
        | TimelinePayload::QuestionResolved { .. }
        | TimelinePayload::Notice { .. }
        | TimelinePayload::AgentMessageDeliveryUpdated { .. }
        | TimelinePayload::StatusChanged { .. } => false,
    }
}

/// Return `true` iff `payload` references `canonical_target` via structured file, task-log,
/// permission, plan-approval, or prompt-badge metadata (never untrusted prose/stdout).
pub fn timeline_payload_references_temp_file(
    payload: &TimelinePayload,
    canonical_target: &Path,
) -> bool {
    let Some(matcher) = TempFileMatcher::new(canonical_target) else {
        return false;
    };
    let mut fallback_candidates = Vec::new();
    if matcher.matches_payload_fast(payload, &mut fallback_candidates) {
        return true;
    }
    fallback_candidates
        .into_iter()
        .any(|candidate| matcher.matches_fallback_candidate(&candidate))
}

const MAX_FALLBACK_TEMP_CANDIDATES: usize = 32;

/// Precomputed matcher for checking whether timeline events reference a canonical file without
/// performing blocking `realpath()` syscalls while holding shared state locks.
#[derive(Debug, Clone)]
pub struct TempFileMatcher {
    canonical_target: PathBuf,
    target_file_name: std::ffi::OsString,
    target_aliases: Vec<String>,
}

impl TempFileMatcher {
    /// Precompute canonical aliases for `canonical_target` outside any state locks.
    pub fn new(canonical_target: &Path) -> Option<Self> {
        let target_file_name = canonical_target.file_name()?.to_os_string();
        let target_aliases = build_target_aliases(canonical_target);
        Some(Self {
            canonical_target: canonical_target.to_path_buf(),
            target_file_name,
            target_aliases,
        })
    }

    fn matches_raw_fast(&self, raw: &str, fallback_candidates: &mut Vec<String>) -> bool {
        let Some(norm) = normalize_referenced_path(raw) else {
            return false;
        };
        let ref_path = Path::new(&norm);
        if !ref_path.is_absolute()
            || ref_path
                .components()
                .any(|c| matches!(c, Component::ParentDir))
        {
            return false;
        }
        if self.target_aliases.iter().any(|alias| alias == &norm) {
            return true;
        }
        if ref_path.file_name() == Some(self.target_file_name.as_os_str())
            && fallback_candidates.len() < MAX_FALLBACK_TEMP_CANDIDATES
            && !fallback_candidates.iter().any(|existing| existing == raw)
        {
            fallback_candidates.push(raw.to_string());
        }
        false
    }

    fn matches_detail_fast(
        &self,
        detail: &ToolCallDetail,
        fallback_candidates: &mut Vec<String>,
    ) -> bool {
        match detail {
            ToolCallDetail::FileRead { path, .. } | ToolCallDetail::FileEdit { path, .. } => {
                self.matches_raw_fast(path, fallback_candidates)
            }
            ToolCallDetail::Shell { .. }
            | ToolCallDetail::Search { .. }
            | ToolCallDetail::Subagent { .. }
            | ToolCallDetail::Generic { .. } => false,
        }
    }

    /// Match `payload` against precomputed aliases with ZERO filesystem syscalls using
    /// [`FileReferenceMatchMode::StructuredOnly`].
    /// Any basename-matching non-alias paths are collected in `fallback_candidates` for later
    /// off-lock canonicalization via [`Self::matches_fallback_candidate`].
    pub fn matches_payload_fast(
        &self,
        payload: &TimelinePayload,
        fallback_candidates: &mut Vec<String>,
    ) -> bool {
        self.matches_payload_with_mode(
            payload,
            FileReferenceMatchMode::StructuredOnly,
            fallback_candidates,
        )
    }

    /// Match `payload` against precomputed aliases with ZERO filesystem syscalls under `mode`.
    /// Any basename-matching non-alias paths are collected in `fallback_candidates` for later
    /// off-lock canonicalization via [`Self::matches_fallback_candidate`].
    pub fn matches_payload_with_mode(
        &self,
        payload: &TimelinePayload,
        mode: FileReferenceMatchMode,
        fallback_candidates: &mut Vec<String>,
    ) -> bool {
        match payload {
            TimelinePayload::ToolCall {
                detail,
                background_task,
                ..
            } => {
                if self.matches_detail_fast(detail, fallback_candidates) {
                    return true;
                }
                if let Some(log_path) = background_task
                    .as_ref()
                    .and_then(|bg| bg.log_path.as_deref())
                    && self.matches_raw_fast(log_path, fallback_candidates)
                {
                    return true;
                }
                if let ToolCallDetail::Shell {
                    output_preview: Some(out),
                    ..
                } = detail
                    && let Some(legacy_log_path) = extract_legacy_bg_task_log_path(out)
                {
                    return self.matches_raw_fast(legacy_log_path, fallback_candidates);
                }
                false
            }
            TimelinePayload::PermissionRequest {
                detail,
                plan_approval,
                ..
            } => {
                if self.matches_detail_fast(detail, fallback_candidates)
                    || plan_approval
                        .as_ref()
                        .and_then(|p| p.plan_file_path.as_deref())
                        .is_some_and(|p| self.matches_raw_fast(p, fallback_candidates))
                {
                    return true;
                }
                if mode == FileReferenceMatchMode::StructuredAndMediaLinks
                    && let Some(plan) = plan_approval.as_ref()
                {
                    if extract_markdown_and_uri_file_refs(&plan.plan_markdown)
                        .into_iter()
                        .any(|r| self.matches_raw_fast(&r, fallback_candidates))
                    {
                        return true;
                    }
                    if plan.summary.as_deref().is_some_and(|summary| {
                        extract_markdown_and_uri_file_refs(summary)
                            .into_iter()
                            .any(|r| self.matches_raw_fast(&r, fallback_candidates))
                    }) {
                        return true;
                    }
                }
                false
            }
            TimelinePayload::UserPrompt { text, badges, .. } => {
                if badges.iter().any(|badge| {
                    badge
                        .path
                        .as_deref()
                        .is_some_and(|p| self.matches_raw_fast(p, fallback_candidates))
                }) {
                    return true;
                }
                mode == FileReferenceMatchMode::StructuredAndMediaLinks
                    && extract_markdown_and_uri_file_refs(text)
                        .into_iter()
                        .any(|r| self.matches_raw_fast(&r, fallback_candidates))
            }
            TimelinePayload::AssistantMessage { text, .. }
            | TimelinePayload::AgentMessage { text, .. } => match mode {
                FileReferenceMatchMode::StructuredOnly => false,
                FileReferenceMatchMode::StructuredAndMediaLinks => {
                    extract_markdown_and_uri_file_refs(text)
                        .into_iter()
                        .any(|r| self.matches_raw_fast(&r, fallback_candidates))
                }
            },
            TimelinePayload::AssistantThinking { .. }
            | TimelinePayload::PermissionResolved { .. }
            | TimelinePayload::QuestionRequest { .. }
            | TimelinePayload::QuestionResolved { .. }
            | TimelinePayload::Notice { .. }
            | TimelinePayload::AgentMessageDeliveryUpdated { .. }
            | TimelinePayload::StatusChanged { .. } => false,
        }
    }

    /// Resolve a queued fallback candidate against `canonical_target` on a blocking thread.
    pub fn matches_fallback_candidate(&self, raw: &str) -> bool {
        referenced_path_matches_target(
            raw,
            &self.canonical_target,
            self.target_file_name.as_os_str(),
            &self.target_aliases,
        )
    }
}

fn side_question_json_references_temp_file(
    steps_json: &str,
    attachments_json: &str,
    quotes_json: &str,
    canonical_target: &Path,
    target_file_name: &OsStr,
    target_aliases: &[String],
) -> bool {
    let steps: Vec<SideQuestionStepRecord> = serde_json::from_str(steps_json).unwrap_or_default();
    if steps.iter().any(|step| {
        step.path.as_deref().is_some_and(|p| {
            referenced_path_matches_target(p, canonical_target, target_file_name, target_aliases)
        })
    }) {
        return true;
    }

    let attachments: Vec<SideQuestionAttachment> =
        serde_json::from_str(attachments_json).unwrap_or_default();
    if attachments.iter().any(|att| {
        referenced_path_matches_target(
            &att.path,
            canonical_target,
            target_file_name,
            target_aliases,
        )
    }) {
        return true;
    }

    let quotes: Vec<SideQuestionQuote> = serde_json::from_str(quotes_json).unwrap_or_default();
    quotes.iter().any(|quote| {
        quote.path.as_deref().is_some_and(|p| {
            referenced_path_matches_target(p, canonical_target, target_file_name, target_aliases)
        })
    })
}

fn json_escaped_fragment(text: &str) -> Option<String> {
    let serialized = serde_json::to_string(text).ok()?;
    serialized
        .strip_prefix('"')
        .and_then(|s| s.strip_suffix('"'))
        .map(ToOwned::to_owned)
}

fn percent_encode_uri_filename(text: &str, uppercase_hex: bool) -> String {
    use std::fmt::Write as _;
    let mut out = String::with_capacity(text.len());
    for &b in text.as_bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'.' | b'_' | b'~') {
            out.push(b as char);
        } else if uppercase_hex {
            let _ = write!(&mut out, "%{b:02X}");
        } else {
            let _ = write!(&mut out, "%{b:02x}");
        }
    }
    out
}

/// Build up to 3 raw filename search needles for SQLite `instr()` on non-JSON Markdown columns
/// (`side_question_entries.answer`, `artifact_revisions.content`).
fn build_raw_filename_search_needles(file_name_str: &str) -> Option<[String; 3]> {
    if file_name_str.is_empty() {
        return None;
    }
    let primary = file_name_str.to_string();
    let pct_upper = percent_encode_uri_filename(file_name_str, true);
    let needle2 = if !pct_upper.is_empty() && pct_upper != primary {
        pct_upper
    } else {
        String::new()
    };
    let pct_lower = percent_encode_uri_filename(file_name_str, false);
    let needle3 = if !pct_lower.is_empty() && pct_lower != primary && pct_lower != needle2 {
        pct_lower
    } else {
        String::new()
    };
    Some([primary, needle2, needle3])
}

/// Build up to 3 filename search needles for SQLite `instr()` on JSON columns (`payload_json`):
/// 1. Raw JSON-escaped filename (always non-empty),
/// 2. Uppercase percent-encoded URI form (only when different from needle 1, else `""`),
/// 3. Lowercase percent-encoded URI form (only when different from needles 1 & 2, else `""`).
fn build_filename_search_needles(file_name_str: &str) -> Option<[String; 3]> {
    let primary = json_escaped_fragment(file_name_str)?;
    if primary.is_empty() {
        return None;
    }
    let pct_upper_raw = percent_encode_uri_filename(file_name_str, true);
    let pct_upper = json_escaped_fragment(&pct_upper_raw).unwrap_or_default();
    let needle2 = if !pct_upper.is_empty() && pct_upper != primary {
        pct_upper
    } else {
        String::new()
    };
    let pct_lower_raw = percent_encode_uri_filename(file_name_str, false);
    let pct_lower = json_escaped_fragment(&pct_lower_raw).unwrap_or_default();
    let needle3 = if !pct_lower.is_empty() && pct_lower != primary && pct_lower != needle2 {
        pct_lower
    } else {
        String::new()
    };
    Some([primary, needle2, needle3])
}

impl OrbitStore {
    /// Return `true` iff any agent timeline, provider subagent timeline, or `/btw` side-question
    /// entry stored on this host references `canonical_target` under `mode`.
    pub fn host_references_file(
        &self,
        canonical_target: &Path,
        mode: FileReferenceMatchMode,
    ) -> Result<bool, StoreError> {
        let Some(target_file_name) = canonical_target.file_name() else {
            return Ok(false);
        };
        let Some(file_name_str) = target_file_name.to_str() else {
            return Ok(false);
        };
        let Some([needle1, needle2, needle3]) = build_filename_search_needles(file_name_str) else {
            return Ok(false);
        };
        let target_aliases = build_target_aliases(canonical_target);

        let conn = self.read_conn()?;

        // Pass 1: structured timeline, subagent, and `/btw` metadata.
        let mut stmt = conn.prepare(
            "SELECT payload_json
             FROM timeline_events
             WHERE (event_type IS NULL OR event_type IN ('tool_call', 'permission_request', 'user_prompt'))
               AND (
                 instr(payload_json, ?1) > 0
                 OR (?2 != '' AND instr(payload_json, ?2) > 0)
                 OR (?3 != '' AND instr(payload_json, ?3) > 0)
               )
             ORDER BY seq DESC
             LIMIT ?4",
        )?;
        let mut rows = stmt.query(params![
            &needle1,
            &needle2,
            &needle3,
            MAX_CANDIDATE_EVENT_ROWS
        ])?;
        while let Some(row) = rows.next()? {
            let raw: String = row.get(0)?;
            if let Ok(payload) = serde_json::from_str::<TimelinePayload>(&raw)
                && timeline_payload_matches_with_precomputed(
                    &payload,
                    canonical_target,
                    target_file_name,
                    &target_aliases,
                    FileReferenceMatchMode::StructuredOnly,
                )
            {
                return Ok(true);
            }
        }
        drop(rows);
        drop(stmt);

        let mut sub_stmt = conn.prepare(
            "SELECT payload_json
             FROM provider_subagent_events
             WHERE instr(payload_json, ?1) > 0
                OR (?2 != '' AND instr(payload_json, ?2) > 0)
                OR (?3 != '' AND instr(payload_json, ?3) > 0)
             ORDER BY seq DESC
             LIMIT ?4",
        )?;
        let mut sub_rows = sub_stmt.query(params![
            &needle1,
            &needle2,
            &needle3,
            MAX_CANDIDATE_EVENT_ROWS
        ])?;
        while let Some(row) = sub_rows.next()? {
            let raw: String = row.get(0)?;
            if let Ok(payload) = serde_json::from_str::<TimelinePayload>(&raw)
                && timeline_payload_matches_with_precomputed(
                    &payload,
                    canonical_target,
                    target_file_name,
                    &target_aliases,
                    mode,
                )
            {
                return Ok(true);
            }
        }
        drop(sub_rows);
        drop(sub_stmt);

        let mut sq_stmt = conn.prepare(
            "SELECT steps_json, attachments_json, quotes_json
             FROM side_question_entries
             WHERE instr(steps_json, ?1) > 0
                OR instr(attachments_json, ?1) > 0
                OR instr(quotes_json, ?1) > 0
                OR (?2 != '' AND (
                    instr(steps_json, ?2) > 0
                    OR instr(attachments_json, ?2) > 0
                    OR instr(quotes_json, ?2) > 0
                ))
                OR (?3 != '' AND (
                    instr(steps_json, ?3) > 0
                    OR instr(attachments_json, ?3) > 0
                    OR instr(quotes_json, ?3) > 0
                ))
             ORDER BY updated_at_ms DESC
             LIMIT ?4",
        )?;
        let mut sq_rows = sq_stmt.query(params![
            &needle1,
            &needle2,
            &needle3,
            MAX_CANDIDATE_SIDE_QUESTION_ROWS
        ])?;
        while let Some(row) = sq_rows.next()? {
            let steps_json: String = row.get(0)?;
            let attachments_json: String = row.get(1)?;
            let quotes_json: String = row.get(2)?;
            if side_question_json_references_temp_file(
                &steps_json,
                &attachments_json,
                &quotes_json,
                canonical_target,
                target_file_name,
                &target_aliases,
            ) {
                return Ok(true);
            }
        }
        drop(sq_rows);
        drop(sq_stmt);

        if mode == FileReferenceMatchMode::StructuredOnly {
            return Ok(false);
        }

        // Pass 2 (`StructuredAndMediaLinks` only): explicit Markdown/HTML links and `file://` URIs
        // in agent replies, plan approvals, user prompts, `/btw` answers, and persisted artifacts
        // (caller still enforces 4 KiB magic-byte media sniffing + sensitive-path denylist).
        let mut msg_stmt = conn.prepare(
            "SELECT payload_json
             FROM timeline_events
             WHERE (event_type IS NULL OR event_type IN ('assistant_message', 'agent_message', 'permission_request', 'user_prompt'))
               AND (
                 instr(payload_json, ?1) > 0
                 OR (?2 != '' AND instr(payload_json, ?2) > 0)
                 OR (?3 != '' AND instr(payload_json, ?3) > 0)
               )
             ORDER BY seq DESC
             LIMIT ?4",
        )?;
        let mut msg_rows = msg_stmt.query(params![
            &needle1,
            &needle2,
            &needle3,
            MAX_CANDIDATE_EVENT_ROWS
        ])?;
        while let Some(row) = msg_rows.next()? {
            let raw: String = row.get(0)?;
            if let Ok(payload) = serde_json::from_str::<TimelinePayload>(&raw)
                && timeline_payload_matches_with_precomputed(
                    &payload,
                    canonical_target,
                    target_file_name,
                    &target_aliases,
                    FileReferenceMatchMode::StructuredAndMediaLinks,
                )
            {
                return Ok(true);
            }
        }
        drop(msg_rows);
        drop(msg_stmt);

        let [raw_n1, raw_n2, raw_n3] = build_raw_filename_search_needles(file_name_str)
            .unwrap_or_else(|| [needle1.clone(), needle2.clone(), needle3.clone()]);

        let mut sq_ans_stmt = conn.prepare(
            "SELECT answer
             FROM side_question_entries
             WHERE instr(answer, ?1) > 0
                OR (?2 != '' AND instr(answer, ?2) > 0)
                OR (?3 != '' AND instr(answer, ?3) > 0)
             ORDER BY updated_at_ms DESC
             LIMIT ?4",
        )?;
        let mut sq_ans_rows = sq_ans_stmt.query(params![
            &raw_n1,
            &raw_n2,
            &raw_n3,
            MAX_CANDIDATE_SIDE_QUESTION_ROWS
        ])?;
        while let Some(row) = sq_ans_rows.next()? {
            let answer: String = row.get(0)?;
            if extract_markdown_and_uri_file_refs(&answer)
                .into_iter()
                .any(|r| {
                    referenced_path_matches_target(
                        &r,
                        canonical_target,
                        target_file_name,
                        &target_aliases,
                    )
                })
            {
                return Ok(true);
            }
        }
        drop(sq_ans_rows);
        drop(sq_ans_stmt);

        let mut art_stmt = conn.prepare(
            "SELECT content
             FROM artifact_revisions
             WHERE instr(content, ?1) > 0
                OR (?2 != '' AND instr(content, ?2) > 0)
                OR (?3 != '' AND instr(content, ?3) > 0)
             ORDER BY created_at DESC
             LIMIT ?4",
        )?;
        let mut art_rows = art_stmt.query(params![
            &raw_n1,
            &raw_n2,
            &raw_n3,
            MAX_CANDIDATE_ARTIFACT_ROWS
        ])?;
        while let Some(row) = art_rows.next()? {
            let content: String = row.get(0)?;
            if extract_markdown_and_uri_file_refs(&content)
                .into_iter()
                .any(|r| {
                    referenced_path_matches_target(
                        &r,
                        canonical_target,
                        target_file_name,
                        &target_aliases,
                    )
                })
            {
                return Ok(true);
            }
        }

        Ok(false)
    }

    /// Return `true` iff any agent timeline, provider subagent timeline, or `/btw` side-question
    /// entry stored on this host explicitly references `canonical_target` (strictly inside a
    /// system temp directory) in structured metadata.
    pub fn host_references_temp_file(&self, canonical_target: &Path) -> Result<bool, StoreError> {
        if !is_path_strictly_inside_system_temp(canonical_target) {
            return Ok(false);
        }
        self.host_references_file(canonical_target, FileReferenceMatchMode::StructuredOnly)
    }

    /// Return `true` iff the client replica timeline cache for `host_id` references
    /// `canonical_target` under `mode`.
    pub fn client_replica_references_file(
        &self,
        host_id: &str,
        canonical_target: &Path,
        mode: FileReferenceMatchMode,
    ) -> Result<bool, StoreError> {
        if host_id.trim().is_empty() {
            return Ok(false);
        }
        let Some(target_file_name) = canonical_target.file_name() else {
            return Ok(false);
        };
        let Some(file_name_str) = target_file_name.to_str() else {
            return Ok(false);
        };
        let Some([needle1, needle2, needle3]) = build_filename_search_needles(file_name_str) else {
            return Ok(false);
        };
        let target_aliases = build_target_aliases(canonical_target);

        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT payload_json
             FROM client_replica_events
             WHERE host_id = ?1
               AND (event_type IS NULL OR event_type IN ('tool_call', 'permission_request', 'user_prompt'))
               AND (
                 instr(payload_json, ?2) > 0
                 OR (?3 != '' AND instr(payload_json, ?3) > 0)
                 OR (?4 != '' AND instr(payload_json, ?4) > 0)
               )
             ORDER BY seq DESC
             LIMIT ?5",
        )?;
        let mut rows = stmt.query(params![
            host_id,
            &needle1,
            &needle2,
            &needle3,
            MAX_CANDIDATE_EVENT_ROWS
        ])?;
        while let Some(row) = rows.next()? {
            let raw: String = row.get(0)?;
            if let Ok(payload) = serde_json::from_str::<TimelinePayload>(&raw)
                && timeline_payload_matches_with_precomputed(
                    &payload,
                    canonical_target,
                    target_file_name,
                    &target_aliases,
                    FileReferenceMatchMode::StructuredOnly,
                )
            {
                return Ok(true);
            }
        }
        drop(rows);
        drop(stmt);

        if mode == FileReferenceMatchMode::StructuredOnly {
            return Ok(false);
        }

        let mut msg_stmt = conn.prepare(
            "SELECT payload_json
             FROM client_replica_events
             WHERE host_id = ?1
               AND (event_type IS NULL OR event_type IN ('assistant_message', 'agent_message', 'permission_request', 'user_prompt'))
               AND (
                 instr(payload_json, ?2) > 0
                 OR (?3 != '' AND instr(payload_json, ?3) > 0)
                 OR (?4 != '' AND instr(payload_json, ?4) > 0)
               )
             ORDER BY seq DESC
             LIMIT ?5",
        )?;
        let mut msg_rows = msg_stmt.query(params![
            host_id,
            &needle1,
            &needle2,
            &needle3,
            MAX_CANDIDATE_EVENT_ROWS
        ])?;
        while let Some(row) = msg_rows.next()? {
            let raw: String = row.get(0)?;
            if let Ok(payload) = serde_json::from_str::<TimelinePayload>(&raw)
                && timeline_payload_matches_with_precomputed(
                    &payload,
                    canonical_target,
                    target_file_name,
                    &target_aliases,
                    FileReferenceMatchMode::StructuredAndMediaLinks,
                )
            {
                return Ok(true);
            }
        }

        Ok(false)
    }

    /// Return `true` iff the client replica timeline cache for `host_id` explicitly references
    /// `canonical_target` (strictly inside a system temp directory) in structured metadata.
    pub fn client_replica_references_temp_file(
        &self,
        host_id: &str,
        canonical_target: &Path,
    ) -> Result<bool, StoreError> {
        if !is_path_strictly_inside_system_temp(canonical_target) {
            return Ok(false);
        }
        self.client_replica_references_file(
            host_id,
            canonical_target,
            FileReferenceMatchMode::StructuredOnly,
        )
    }
}

#[cfg(test)]
mod tests {
    use std::collections::HashMap;

    use super::*;
    use chrono::Utc;
    use orbit_protocol::{
        AgentStatus, AgentSummary, AttentionState, BackgroundTaskInfo, PlanApprovalPayload,
        PromptBadge, ProviderKind, ProviderSubagentDescriptor, ProviderSubagentStatus,
        ReasoningEffort, SessionMode, SideQuestionContextStrategy, SideQuestionEntryRecord,
        SideQuestionEntryStatus, SideQuestionStepKind, SideQuestionStepStatus, TimelineEvent,
        ToolCallStatus, WorkspaceSetupStatus, WorkspaceSummary,
    };

    fn make_temp_dir() -> PathBuf {
        let dir = std::env::temp_dir().join(format!("orbit_temp_refs_{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).expect("mkdir temp test dir");
        dir
    }

    fn seed_agent(store: &OrbitStore, agent_id: &str, cwd: &Path) {
        let now = Utc::now();
        let cwd_str = cwd.to_str().unwrap_or("/tmp").to_string();
        let ws_id = format!("ws_{agent_id}");
        store
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: ws_id.clone(),
                title: "TempRefTest".into(),
                cwd: cwd_str.clone(),
                git_branch: None,
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: WorkspaceSetupStatus::Idle,
                mission_goal: None,
                project_root: None,
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("upsert workspace");
        store
            .upsert_agent(
                &AgentSummary {
                    agent_id: agent_id.into(),
                    workspace_id: ws_id,
                    cwd: cwd_str,
                    title: "TempRefTest".into(),
                    provider: ProviderKind::ClaudeCode,
                    model: None,
                    effort: None,
                    fast_mode: false,
                    mode: SessionMode::Default,
                    status: AgentStatus::Idle,
                    parent_agent_id: None,
                    parent_host_id: None,
                    latest_seq: 0,
                    timeline_epoch: 0,
                    created_at: now,
                    updated_at: now,
                    archived_at: None,
                    background: false,
                    auto_archive: false,
                    profile_id: None,
                    labels: HashMap::new(),
                    attention: AttentionState::None,
                    last_activity_at: Some(now),
                    last_human_prompt_at: None,
                    queued_prompts: Vec::new(),
                    read_seq: 0,
                    is_pinned: false,
                    pinned_order: 0,
                    handle: None,
                    cluster_suggestion: None,
                    task_summary: None,
                    forked_from_agent_id: None,
                    forked_at_seq: None,
                    acp_agent_id: None,
                    has_pending_async_work: false,
                    waiting_on: None,
                    foreground_started_at_ms: None,
                    foreground_phase: None,
                },
                None,
            )
            .expect("upsert agent");
    }

    fn push_event(store: &OrbitStore, agent_id: &str, payload: TimelinePayload) {
        store
            .append_timeline_event(agent_id, 0, None, payload)
            .expect("append timeline event");
    }

    #[test]
    fn host_references_temp_file_matches_structured_variants_and_rejects_untrusted_text() {
        let dir = make_temp_dir();
        let store = OrbitStore::open_in_memory().expect("open store");
        let uv: i64 = store
            .read_conn()
            .expect("conn")
            .query_row("PRAGMA user_version", [], |r| r.get(0))
            .expect("user_version");
        assert_eq!(uv, 6, "temp_refs must preserve PRAGMA user_version = 6");

        let ws_dir = dir.join("workspace");
        std::fs::create_dir_all(&ws_dir).expect("mkdir ws");
        seed_agent(&store, "ag_main", &ws_dir);

        let f_read = dir.join("read_step.log");
        let f_edit = dir.join("edit_step.txt");
        let f_bg = dir.join("bg_task.log");
        let f_legacy = dir.join("legacy_bg.log");
        let f_perm = dir.join("perm_detail.log");
        let f_plan = dir.join("plan_file.md");
        let f_badge = dir.join("prompt_badge.log");
        let f_subagent = dir.join("subagent_read.log");
        let f_btw = dir.join("btw_step.log");
        let f_btw_att = dir.join("btw_att.txt");
        let f_btw_quote = dir.join("btw_quote.rs");
        let f_prose_only = dir.join("prose_only.log");
        let f_shell_stdout = dir.join("shell_stdout.log");
        let f_unreferenced = dir.join("unreferenced.log");

        for p in [
            &f_read,
            &f_edit,
            &f_bg,
            &f_legacy,
            &f_perm,
            &f_plan,
            &f_badge,
            &f_subagent,
            &f_btw,
            &f_btw_att,
            &f_btw_quote,
            &f_prose_only,
            &f_shell_stdout,
            &f_unreferenced,
        ] {
            std::fs::write(p, "content\n").expect("write temp file");
        }

        // 1. Timeline structured events
        push_event(
            &store,
            "ag_main",
            TimelinePayload::ToolCall {
                call_id: "c_read".into(),
                status: ToolCallStatus::Completed,
                detail: ToolCallDetail::FileRead {
                    path: f_read.to_string_lossy().to_string(),
                    start_line: Some(1),
                    end_line: Some(10),
                },
                background_task: None,
            },
        );
        push_event(
            &store,
            "ag_main",
            TimelinePayload::ToolCall {
                call_id: "c_edit".into(),
                status: ToolCallStatus::Completed,
                detail: ToolCallDetail::FileEdit {
                    path: f_edit.to_string_lossy().to_string(),
                    unified_diff: None,
                },
                background_task: None,
            },
        );
        push_event(
            &store,
            "ag_main",
            TimelinePayload::ToolCall {
                call_id: "c_bg".into(),
                status: ToolCallStatus::Completed,
                detail: ToolCallDetail::Shell {
                    command: "make check".into(),
                    cwd: None,
                    exit_code: Some(0),
                    output_preview: None,
                },
                background_task: Some(BackgroundTaskInfo {
                    task_id: Some("bg-1".into()),
                    label: Some("make".into()),
                    log_path: Some(f_bg.to_string_lossy().to_string()),
                }),
            },
        );
        push_event(
            &store,
            "ag_main",
            TimelinePayload::ToolCall {
                call_id: "c_legacy".into(),
                status: ToolCallStatus::Completed,
                detail: ToolCallDetail::Shell {
                    command: "run".into(),
                    cwd: None,
                    exit_code: Some(0),
                    output_preview: Some(format!(
                        "Tool is running as a background task with task id: sess_1/t_1\nTask Description: build\nTask logs are available at: file://{}\n",
                        f_legacy.display()
                    )),
                },
                background_task: None,
            },
        );
        push_event(
            &store,
            "ag_main",
            TimelinePayload::PermissionRequest {
                request_id: "perm_1".into(),
                title: "Read log".into(),
                detail: ToolCallDetail::FileRead {
                    path: f_perm.to_string_lossy().to_string(),
                    start_line: None,
                    end_line: None,
                },
                allowed_decisions: vec!["allow".into()],
                guardian_assessment: None,
                plan_approval: Some(PlanApprovalPayload {
                    plan_markdown: "# Plan".into(),
                    plan_title: Some("Plan".into()),
                    plan_file_path: Some(f_plan.to_string_lossy().to_string()),
                    summary: None,
                    plan_file_backed: false,
                    allowed_prompts: Vec::new(),
                    source: None,
                }),
            },
        );
        push_event(
            &store,
            "ag_main",
            TimelinePayload::UserPrompt {
                message_id: "u_1".into(),
                text: "check log".into(),
                badges: vec![PromptBadge {
                    kind: "file".into(),
                    label: "prompt_badge.log".into(),
                    path: Some(f_badge.to_string_lossy().to_string()),
                }],
            },
        );

        // Untrusted prose and arbitrary non-bg shell stdout must NOT authorize temp files.
        push_event(
            &store,
            "ag_main",
            TimelinePayload::AssistantMessage {
                item_id: "m_1".into(),
                text: format!("See {}", f_prose_only.display()),
                streaming: false,
            },
        );
        push_event(
            &store,
            "ag_main",
            TimelinePayload::ToolCall {
                call_id: "c_stdout".into(),
                status: ToolCallStatus::Completed,
                detail: ToolCallDetail::Shell {
                    command: "echo".into(),
                    cwd: None,
                    exit_code: Some(0),
                    output_preview: Some(format!(
                        "Completed At: now\nTask logs are available at: file://{}\n",
                        f_shell_stdout.display()
                    )),
                },
                background_task: None,
            },
        );

        // 2. Provider subagent event
        let sub_now = Utc::now();
        store
            .upsert_provider_subagent(&ProviderSubagentDescriptor {
                subagent_id: "sub_1".into(),
                parent_agent_id: "ag_main".into(),
                parent_subagent_id: None,
                title: "Worker".into(),
                subtitle: None,
                model: None,
                status: ProviderSubagentStatus::Completed,
                created_at: sub_now,
                updated_at: sub_now,
            })
            .expect("upsert subagent");
        store
            .append_provider_subagent_event(
                "ag_main",
                "sub_1",
                TimelinePayload::ToolCall {
                    call_id: "sub_read".into(),
                    status: ToolCallStatus::Completed,
                    detail: ToolCallDetail::FileRead {
                        path: f_subagent.to_string_lossy().to_string(),
                        start_line: None,
                        end_line: None,
                    },
                    background_task: None,
                },
            )
            .expect("append subagent event");

        // 3. `/btw` side-question entry
        store
            .upsert_side_question_thread(crate::UpsertSideQuestionThreadInput {
                side_thread_id: "sq_1",
                scope_key: "agent:ag_main",
                parent_agent_id: Some("ag_main"),
                cwd: &ws_dir.to_string_lossy(),
                provider: ProviderKind::ClaudeCode,
                acp_agent_id: None,
                model: None,
                effort: Some(ReasoningEffort::Medium),
                strategy: SideQuestionContextStrategy::ContextSnapshot,
                synced_parent_seq: 0,
                updated_at_ms: 100,
            })
            .expect("upsert side thread");
        store
            .upsert_side_question_entry(
                "sq_1",
                &SideQuestionEntryRecord {
                    entry_id: "sq_e1".into(),
                    seq: 1,
                    question: "why?".into(),
                    attachments: vec![SideQuestionAttachment {
                        path: f_btw_att.to_string_lossy().to_string(),
                        display_name: None,
                        mime_type: None,
                    }],
                    quotes: vec![SideQuestionQuote {
                        label: "q".into(),
                        content: "x".into(),
                        path: Some(f_btw_quote.to_string_lossy().to_string()),
                        start_line: None,
                        end_line: None,
                    }],
                    answer: "ok".into(),
                    thinking: None,
                    steps: vec![SideQuestionStepRecord {
                        step_id: "s1".into(),
                        kind: SideQuestionStepKind::Read,
                        label: "Read".into(),
                        path: Some(f_btw.to_string_lossy().to_string()),
                        command: None,
                        detail: None,
                        status: SideQuestionStepStatus::Completed,
                    }],
                    write_blocks: Vec::new(),
                    status: SideQuestionEntryStatus::Done,
                    error: None,
                    provider: ProviderKind::ClaudeCode,
                    acp_agent_id: None,
                    provider_label: "Claude".into(),
                    model: None,
                    strategy: SideQuestionContextStrategy::ContextSnapshot,
                    synced_parent_seq: 0,
                    usage: None,
                    created_at_ms: 100,
                    updated_at_ms: 100,
                },
            )
            .expect("upsert side entry");

        for expected_yes in [
            &f_read,
            &f_edit,
            &f_bg,
            &f_legacy,
            &f_perm,
            &f_plan,
            &f_badge,
            &f_subagent,
            &f_btw,
            &f_btw_att,
            &f_btw_quote,
        ] {
            let canon = validate_temp_file_candidate(&expected_yes.to_string_lossy())
                .expect("valid temp candidate");
            assert!(
                store
                    .host_references_temp_file(&canon)
                    .expect("query host refs"),
                "expected {} to be authorized",
                expected_yes.display()
            );
        }

        for expected_no in [&f_prose_only, &f_shell_stdout, &f_unreferenced] {
            let canon = validate_temp_file_candidate(&expected_no.to_string_lossy())
                .expect("valid temp candidate");
            assert!(
                !store
                    .host_references_temp_file(&canon)
                    .expect("query host refs"),
                "expected {} NOT to be authorized",
                expected_no.display()
            );
        }

        // Symlink and ParentDir traversal candidates must fail validation outright
        assert!(
            validate_temp_file_candidate(&format!("{}/../bad.log", dir.display())).is_none(),
            "parent traversal must be rejected"
        );
        #[cfg(unix)]
        {
            let link = dir.join("sym_read.log");
            std::os::unix::fs::symlink(&f_read, &link).expect("create symlink");
            assert!(
                validate_temp_file_candidate(&link.to_string_lossy()).is_none(),
                "symlink must be rejected by validate_temp_file_candidate"
            );
        }

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn client_replica_references_temp_file_is_host_scoped() {
        let dir = make_temp_dir();
        let store = OrbitStore::open_in_memory().expect("open store");
        let f_host_a = dir.join("host_a_check.log");
        std::fs::write(&f_host_a, "ok\n").expect("write temp file");
        let canon = validate_temp_file_candidate(&f_host_a.to_string_lossy())
            .expect("valid temp candidate");

        store
            .upsert_replica_timeline_event_for_host(
                "host_a",
                &TimelineEvent {
                    seq: 1,
                    epoch: 1,
                    agent_id: "ag_1".into(),
                    turn_id: None,
                    timestamp: Utc::now(),
                    payload: TimelinePayload::ToolCall {
                        call_id: "c1".into(),
                        status: ToolCallStatus::Completed,
                        detail: ToolCallDetail::FileRead {
                            path: f_host_a.to_string_lossy().to_string(),
                            start_line: None,
                            end_line: None,
                        },
                        background_task: None,
                    },
                },
            )
            .expect("insert replica event");

        assert!(
            store
                .client_replica_references_temp_file("host_a", &canon)
                .expect("host_a lookup")
        );
        assert!(
            !store
                .client_replica_references_temp_file("host_b", &canon)
                .expect("host_b lookup must stay isolated")
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[cfg(unix)]
    #[test]
    fn macos_or_unix_tmp_symlink_alias_matches_canonical_target() {
        let tmp_base = PathBuf::from("/tmp");
        let Ok(canon_tmp) = canonicalize_clean(&tmp_base) else {
            return;
        };
        let unique = format!("orbit_tmp_alias_{}.log", uuid::Uuid::new_v4());
        let raw_tmp_file = tmp_base.join(&unique);
        if std::fs::write(&raw_tmp_file, "alias test\n").is_err() {
            return;
        }
        let store = OrbitStore::open_in_memory().expect("open store");
        seed_agent(&store, "ag_alias", &canon_tmp);
        push_event(
            &store,
            "ag_alias",
            TimelinePayload::ToolCall {
                call_id: "c_alias".into(),
                status: ToolCallStatus::Completed,
                detail: ToolCallDetail::FileRead {
                    path: raw_tmp_file.to_string_lossy().to_string(),
                    start_line: None,
                    end_line: None,
                },
                background_task: None,
            },
        );
        let validated = validate_temp_file_candidate(&raw_tmp_file.to_string_lossy())
            .expect("validate /tmp file");
        assert!(
            store
                .host_references_temp_file(&validated)
                .expect("host ref check"),
            "/tmp vs canonical path (/private/tmp on macOS) must match"
        );
        let _ = std::fs::remove_file(&raw_tmp_file);
    }

    #[test]
    fn host_and_replica_reference_files_via_structured_and_media_links_with_uri_decoding() {
        let dir = make_temp_dir();
        let cache_dir = dir.join(".cache").join("mesh_craft_dev").join("diffs");
        let ws_dir = dir.join("workspace");
        std::fs::create_dir_all(&cache_dir).expect("mkdir cache");
        std::fs::create_dir_all(&ws_dir).expect("mkdir ws");

        let f_read = cache_dir.join("DD10103814-1_diff6x.jpg");
        let f_link_only = cache_dir.join("DD10105266-2_diff6x.jpg");
        let f_encoded = cache_dir.join("diff render 1.jpg");
        let f_angle = cache_dir.join("angle (1).png");
        let f_html = cache_dir.join("html_img.png");
        let f_agent_msg = cache_dir.join("peer_bare.jpg");
        let f_btw_ans = cache_dir.join("btw_answer.png");
        let f_prose_plain = cache_dir.join("plain_unlinked.jpg");
        let f_unreferenced = cache_dir.join("sibling_secret.jpg");

        for f in [
            &f_read,
            &f_link_only,
            &f_encoded,
            &f_angle,
            &f_html,
            &f_agent_msg,
            &f_btw_ans,
            &f_prose_plain,
            &f_unreferenced,
        ] {
            std::fs::write(f, b"\xFF\xD8\xFF\xE0mock-jpeg").expect("write mock media");
        }

        let store = OrbitStore::open_in_memory().expect("open store");
        seed_agent(&store, "ag_media", &ws_dir);

        // Structured tool_call FileRead
        push_event(
            &store,
            "ag_media",
            TimelinePayload::ToolCall {
                call_id: "c_read".into(),
                status: ToolCallStatus::Completed,
                detail: ToolCallDetail::FileRead {
                    path: f_read.to_string_lossy().to_string(),
                    start_line: None,
                    end_line: None,
                },
                background_task: None,
            },
        );

        // AssistantMessage with Markdown links (file://, percent-encoded, angle-bracket, HTML <img>)
        let encoded_uri = format!(
            "file://{}/diff%20render%201.jpg?v=2#top",
            cache_dir.to_string_lossy()
        );
        let assistant_text = format!(
            "1. Diffs: [DD10105266-2_diff6x.jpg](file://{}), [Space]({encoded_uri}), [Angle](<{}>), <img src=\"{}\" />\nPlain prose mention without link syntax: {}",
            f_link_only.to_string_lossy(),
            f_angle.to_string_lossy(),
            f_html.to_string_lossy(),
            f_prose_plain.to_string_lossy(),
        );
        push_event(
            &store,
            "ag_media",
            TimelinePayload::AssistantMessage {
                item_id: "msg_media_1".into(),
                text: assistant_text.clone(),
                streaming: false,
            },
        );

        // AgentMessage with bare file:// URI
        push_event(
            &store,
            "ag_media",
            TimelinePayload::AgentMessage {
                message_id: "am_peer_1".into(),
                kind: orbit_protocol::AgentMessageKind::DirectMessage,
                source_agent_id: Some("ag_peer".into()),
                source_host_id: None,
                source_title: Some("Peer".into()),
                event: None,
                text: format!(
                    "See file://localhost/{}.",
                    f_agent_msg.to_string_lossy().trim_start_matches('/')
                ),
                permission_context: None,
                delivery_status: None,
                delivery_turn_id: None,
                blocking_turn_id: None,
                queued_at_ms: None,
                dispatched_at_ms: None,
                settled_at_ms: None,
            },
        );

        // `/btw` answer with Markdown link
        store
            .upsert_side_question_thread(crate::UpsertSideQuestionThreadInput {
                side_thread_id: "sq_media",
                scope_key: "agent:ag_media",
                parent_agent_id: Some("ag_media"),
                cwd: &ws_dir.to_string_lossy(),
                provider: ProviderKind::ClaudeCode,
                acp_agent_id: None,
                model: None,
                effort: Some(ReasoningEffort::Medium),
                strategy: SideQuestionContextStrategy::ContextSnapshot,
                synced_parent_seq: 0,
                updated_at_ms: 200,
            })
            .expect("upsert side thread");
        store
            .upsert_side_question_entry(
                "sq_media",
                &SideQuestionEntryRecord {
                    entry_id: "sq_media_e1".into(),
                    seq: 1,
                    question: "show?".into(),
                    attachments: Vec::new(),
                    quotes: Vec::new(),
                    answer: format!(
                        "Rendered at [preview](file://{}).",
                        f_btw_ans.to_string_lossy()
                    ),
                    thinking: None,
                    steps: Vec::new(),
                    write_blocks: Vec::new(),
                    status: SideQuestionEntryStatus::Done,
                    error: None,
                    provider: ProviderKind::ClaudeCode,
                    acp_agent_id: None,
                    provider_label: "Claude".into(),
                    model: None,
                    strategy: SideQuestionContextStrategy::ContextSnapshot,
                    synced_parent_seq: 0,
                    usage: None,
                    created_at_ms: 200,
                    updated_at_ms: 200,
                },
            )
            .expect("upsert side entry");

        // validate_referenced_file_candidate accepts file://, percent-encoded spaces, and rejects traversal/symlinks
        let canon_read = validate_referenced_file_candidate(&f_read.to_string_lossy())
            .expect("validate read candidate");
        let canon_encoded = validate_referenced_file_candidate(&encoded_uri)
            .expect("validate percent-encoded file:// URI");
        assert_eq!(
            canon_encoded,
            canonicalize_clean(&f_encoded).expect("canon encoded")
        );
        assert!(
            validate_referenced_file_candidate(&format!(
                "file://{}/%2e%2e/escape.jpg",
                cache_dir.to_string_lossy()
            ))
            .is_none(),
            "percent-encoded parent traversal must be rejected"
        );

        // StructuredOnly matches FileRead and rejects all message-only links
        assert!(
            store
                .host_references_file(&canon_read, FileReferenceMatchMode::StructuredOnly)
                .expect("structured read")
        );
        for link_only in [
            &f_link_only,
            &f_encoded,
            &f_angle,
            &f_html,
            &f_agent_msg,
            &f_btw_ans,
            &f_prose_plain,
            &f_unreferenced,
        ] {
            let canon = validate_referenced_file_candidate(&link_only.to_string_lossy())
                .expect("valid candidate");
            assert!(
                !store
                    .host_references_file(&canon, FileReferenceMatchMode::StructuredOnly)
                    .expect("structured only check"),
                "StructuredOnly must reject message-only path {}",
                link_only.display()
            );
        }

        // StructuredAndMediaLinks matches explicit links/URIs while rejecting plain unlinked prose & siblings
        for expected_yes in [
            &f_read,
            &f_link_only,
            &f_encoded,
            &f_angle,
            &f_html,
            &f_agent_msg,
            &f_btw_ans,
        ] {
            let canon = validate_referenced_file_candidate(&expected_yes.to_string_lossy())
                .expect("valid candidate");
            assert!(
                store
                    .host_references_file(&canon, FileReferenceMatchMode::StructuredAndMediaLinks)
                    .expect("media link check"),
                "StructuredAndMediaLinks must authorize {}",
                expected_yes.display()
            );
        }
        for expected_no in [&f_prose_plain, &f_unreferenced] {
            let canon = validate_referenced_file_candidate(&expected_no.to_string_lossy())
                .expect("valid candidate");
            assert!(
                !store
                    .host_references_file(&canon, FileReferenceMatchMode::StructuredAndMediaLinks)
                    .expect("media link negative check"),
                "StructuredAndMediaLinks must reject unlinked path {}",
                expected_no.display()
            );
        }

        // Replica host-scoped check with StructuredAndMediaLinks
        store
            .upsert_replica_timeline_event_for_host(
                "host_local",
                &TimelineEvent {
                    seq: 1,
                    epoch: 1,
                    agent_id: "ag_media".into(),
                    turn_id: None,
                    timestamp: Utc::now(),
                    payload: TimelinePayload::AssistantMessage {
                        item_id: "msg_replica_1".into(),
                        text: assistant_text,
                        streaming: false,
                    },
                },
            )
            .expect("insert replica assistant msg");
        let canon_link_only = validate_referenced_file_candidate(&f_link_only.to_string_lossy())
            .expect("canon link only");
        assert!(
            !store
                .client_replica_references_file(
                    "host_local",
                    &canon_link_only,
                    FileReferenceMatchMode::StructuredOnly
                )
                .expect("replica structured only")
        );
        assert!(
            store
                .client_replica_references_file(
                    "host_local",
                    &canon_link_only,
                    FileReferenceMatchMode::StructuredAndMediaLinks
                )
                .expect("replica media links")
        );
        assert!(
            !store
                .client_replica_references_file(
                    "other_host",
                    &canon_link_only,
                    FileReferenceMatchMode::StructuredAndMediaLinks
                )
                .expect("replica host isolation")
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn account_slot_artifact_policy_allows_brain_projects_plans_and_blocks_all_credentials() {
        let unix_home = Path::new("/home/ec2-user");
        let unix_oh = Path::new("/home/ec2-user/.orbit");
        let unix_homes = [unix_oh];

        let allowed_unix = [
            "/home/ec2-user/.orbit/account_slots/antigravity/slot_3/.gemini/antigravity-cli/brain/614c1ee9-3223-4589-aac8-32da9671de5f/scratch/live_case_01a282bb/diff_raw_vs_v35_smooth.jpg",
            "/home/ec2-user/.orbit/account_slots/antigravity/slot_1/.gemini/antigravity-cli/brain/conv-1/walkthrough.md",
            "/home/ec2-user/.orbit/account_slots/claude_code/slot_1/projects/proj-a/session.jsonl",
            "/home/ec2-user/.orbit/account_slots/claude_code/slot_2/plans/refactor.md",
            "/home/ec2-user/.orbit/account_slots/claude_code/slot_2/.claude/projects/proj-a/out.png",
            "/home/ec2-user/.orbit/account_slots/claude_code/slot_2/.claude/plans/plan.md",
        ];
        for raw in allowed_unix {
            assert!(
                is_safe_account_slot_artifact_path_with(Path::new(raw), &unix_homes, false),
                "{raw} must be recognized as a safe account-slot artifact path"
            );
            assert!(
                !is_sensitive_read_only_path_with(
                    Path::new(raw),
                    Some(unix_home),
                    &unix_homes,
                    false
                ),
                "{raw} must not be blocked as sensitive"
            );
        }

        let blocked_unix = [
            "/home/ec2-user/.orbit/accounts.json",
            "/home/ec2-user/.orbit/pairing-secret",
            "/home/ec2-user/.orbit/host-keypair.json",
            "/home/ec2-user/.orbit/mcp-token",
            "/home/ec2-user/.orbit/orbit.db",
            "/home/ec2-user/.orbit/account_slots/antigravity/slot_3/.gemini/antigravity-cli/cache/antigravity-oauth-token-unified",
            "/home/ec2-user/.orbit/account_slots/antigravity/slot_3/.gemini/antigravity-cli/antigravity-oauth-token",
            "/home/ec2-user/.orbit/account_slots/antigravity/slot_3/.gemini/antigravity-cli/settings.json",
            "/home/ec2-user/.orbit/account_slots/antigravity/slot_3/adc.json",
            "/home/ec2-user/.orbit/account_slots/antigravity/slot_3/gemini_api_key",
            "/home/ec2-user/.orbit/account_slots/antigravity/slot_3/gcloud/credentials.db",
            "/home/ec2-user/.orbit/account_slots/claude_code/slot_1/.credentials.json",
            "/home/ec2-user/.orbit/account_slots/claude_code/slot_1/.claude.json",
            "/home/ec2-user/.orbit/account_slots/codex/slot_1/auth.json",
            "/home/ec2-user/.orbit/account_slots/pi/slot_1/agent/auth.json",
            "/home/ec2-user/.orbit/account_slots/antigravity/slot_3/.gemini/antigravity-cli/brain",
            "/home/ec2-user/.orbit/account_slots/antigravity/slot_3/.gemini/antigravity-cli/brain/conv/.env",
            "/home/ec2-user/.orbit/account_slots/antigravity/slot_3/.gemini/antigravity-cli/brain/conv/credentials.json",
            "/home/ec2-user/.orbit/account_slots/antigravity/slot_3/.gemini/antigravity-cli/brain/conv/id_ed25519",
            "/home/ec2-user/.orbit/account_slots/antigravity/slot_3/.gemini/antigravity-cli/brain/conv/.git/config",
        ];
        for raw in blocked_unix {
            assert!(
                !is_safe_account_slot_artifact_path_with(Path::new(raw), &unix_homes, false),
                "{raw} must never match safe account-slot artifact allowlist"
            );
            assert!(
                is_sensitive_read_only_path_with(
                    Path::new(raw),
                    Some(unix_home),
                    &unix_homes,
                    false
                ),
                "{raw} must stay blocked as sensitive"
            );
        }

        // Windows verbatim + case-insensitive parity
        let win_home = Path::new(r"C:\Users\Alice");
        let win_oh = Path::new(r"C:\Users\Alice\.orbit");
        let win_homes = [win_oh];
        assert!(is_safe_account_slot_artifact_path_with(
            Path::new(
                r"\\?\c:\users\alice\.orbit\account_slots\antigravity\slot_3\.gemini\antigravity-cli\brain\conv\diff.jpg"
            ),
            &win_homes,
            true
        ));
        assert!(is_sensitive_read_only_path_with(
            Path::new(
                r"\\?\C:\USERS\ALICE\.ORBIT\ACCOUNT_SLOTS\ANTIGRAVITY\SLOT_3\.GEMINI\ANTIGRAVITY-CLI\CACHE\antigravity-oauth-token-unified"
            ),
            Some(win_home),
            &win_homes,
            true
        ));
    }

    #[test]
    fn host_references_file_matches_artifact_plan_markdown_and_user_prompt_media_links() {
        let dir = make_temp_dir();
        let store = OrbitStore::open_in_memory().expect("open store");
        let ws_dir = dir.join("workspace");
        std::fs::create_dir_all(&ws_dir).expect("mkdir ws");
        seed_agent(&store, "ag_media_surfaces", &ws_dir);

        let art_img = dir.join("artifact_chart.png");
        let plan_img = dir.join("plan_preview.jpg");
        let prompt_img = dir.join("user_linked.png");
        for f in [&art_img, &plan_img, &prompt_img] {
            std::fs::write(f, b"img").expect("write dummy");
        }

        // 1. Artifact revision embedding an outside image
        store
            .upsert_artifact(crate::artifacts::UpsertArtifactInput {
                artifact_id: None,
                workspace_id: "ws_ag_media_surfaces".into(),
                agent_id: Some("ag_media_surfaces".into()),
                title: "Visual Diff Report".into(),
                kind: orbit_protocol::ArtifactKind::Markdown,
                language: None,
                mime_type: None,
                resource_uri: None,
                mcp_server_name: None,
                content: format!("![Chart]({})", art_img.display()),
                summary_note: None,
            })
            .expect("upsert artifact");

        // 2. Plan approval markdown embedding an outside image
        push_event(
            &store,
            "ag_media_surfaces",
            TimelinePayload::PermissionRequest {
                request_id: "perm_plan_media".into(),
                title: "Review plan".into(),
                detail: ToolCallDetail::Generic {
                    tool_name: "ExitPlanMode".into(),
                    arguments_json: "{}".into(),
                },
                allowed_decisions: vec!["allow".into()],
                guardian_assessment: None,
                plan_approval: Some(PlanApprovalPayload {
                    plan_markdown: format!("# Plan\n\n![Preview]({})", plan_img.display()),
                    plan_title: Some("Plan".into()),
                    plan_file_path: None,
                    summary: None,
                    plan_file_backed: false,
                    allowed_prompts: Vec::new(),
                    source: None,
                }),
            },
        );

        // 3. UserPrompt text linking an RFC 8089 file:// image URI
        let slash_prompt = prompt_img.to_string_lossy().replace('\\', "/");
        let prompt_uri = if slash_prompt.starts_with('/') {
            format!("file://{slash_prompt}")
        } else {
            format!("file:///{slash_prompt}")
        };
        push_event(
            &store,
            "ag_media_surfaces",
            TimelinePayload::UserPrompt {
                message_id: "u_media_1".into(),
                text: format!("Please compare {prompt_uri}"),
                badges: Vec::new(),
            },
        );

        for f in [&art_img, &plan_img, &prompt_img] {
            let canon = validate_referenced_file_candidate(&f.to_string_lossy()).expect("canon");
            assert!(
                !store
                    .host_references_file(&canon, FileReferenceMatchMode::StructuredOnly)
                    .expect("structured only"),
                "{} must NOT match StructuredOnly",
                f.display()
            );
            assert!(
                store
                    .host_references_file(&canon, FileReferenceMatchMode::StructuredAndMediaLinks)
                    .expect("media links"),
                "{} MUST match StructuredAndMediaLinks",
                f.display()
            );
        }

        let _ = std::fs::remove_dir_all(&dir);
    }
}
