//! Agent-referenced temporary file validation and structured timeline lookup.
//!
//! Never allowlists system temp directories as browsable roots; instead, allows read-only
//! validation ONLY when an exact canonicalized regular temp file (owned by the current Unix
//! user, never a symlink) was explicitly referenced in structured timeline, provider subagent,
//! `/btw` side-question, or client replica metadata.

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

/// Shared read-only preview scope for AGY artifacts generated in isolated accounts.
/// Match the canonical layout, never a symlink-resolved allowlist root supplied by a slot.
pub fn is_registered_agy_artifact(orbit_home: &Path, canonical: &Path) -> bool {
    use orbit_protocol::{AccountIsolationKind, ProviderAccountSlot, ProviderKind};
    #[derive(serde::Deserialize)]
    struct Accounts {
        slots: Vec<ProviderAccountSlot>,
    }

    let Ok(home) = canonicalize_clean(orbit_home) else {
        return false;
    };
    let Ok(path) = canonicalize_clean(canonical) else {
        return false;
    };
    let root = home
        .join("account_slots")
        .join(ProviderKind::Antigravity.slug());
    let Ok(relative) = path.strip_prefix(root) else {
        return false;
    };
    let mut parts = relative.components();
    let Some(Component::Normal(id)) = parts.next() else {
        return false;
    };
    let Some(slot_id) = id.to_str() else {
        return false;
    };
    if !slot_id
        .strip_prefix("slot_")
        .is_some_and(|s| !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit()))
    {
        return false;
    }
    let Ok(artifact) = parts
        .as_path()
        .strip_prefix(".gemini/antigravity-cli/brain")
    else {
        return false;
    };
    let mut components = artifact.components();
    if components.next().is_none()
        || components.next().is_none()
        || artifact
            .components()
            .any(|c| c.as_os_str().to_string_lossy().starts_with('.'))
        || !path.is_file()
    {
        return false;
    }
    std::fs::read(home.join("accounts.json"))
        .ok()
        .and_then(|bytes| serde_json::from_slice::<Accounts>(&bytes).ok())
        .is_some_and(|config| {
            config.slots.iter().any(|s| {
                s.provider == ProviderKind::Antigravity
                    && s.slot_id == slot_id
                    && s.isolation_kind == AccountIsolationKind::EnvDir
                    && !s.is_system_default
            })
        })
}

const MAX_CANDIDATE_EVENT_ROWS: i64 = 256;
const MAX_CANDIDATE_SIDE_QUESTION_ROWS: i64 = 128;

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

/// Validate that `raw_path` points directly (never via a symlink) to an existing regular file
/// strictly inside a system temporary directory and owned by the current Unix user.
pub fn validate_temp_file_candidate(raw_path: &str) -> Option<PathBuf> {
    let trimmed = raw_path.trim();
    if trimmed.is_empty() {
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

    let lmeta_cand = std::fs::symlink_metadata(candidate).ok()?;
    if lmeta_cand.file_type().is_symlink() || !lmeta_cand.is_file() {
        return None;
    }

    let canonical = canonicalize_clean(candidate).ok()?;
    if !is_path_strictly_inside_system_temp(&canonical) {
        return None;
    }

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

fn build_target_aliases(canonical_target: &Path) -> Vec<String> {
    let mut aliases = Vec::with_capacity(3);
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

    aliases
}

fn normalize_referenced_path(raw: &str) -> Option<&str> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    if let Some(rest) = trimmed.strip_prefix("file://") {
        #[cfg(windows)]
        {
            let candidate = rest.strip_prefix('/').unwrap_or(rest);
            let bytes = candidate.as_bytes();
            if bytes.len() >= 2 && bytes[0].is_ascii_alphabetic() && bytes[1] == b':' {
                return Some(candidate);
            }
        }
        if rest.starts_with('/') {
            return Some(rest);
        }
        return None;
    }
    Some(trimmed)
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
    let ref_path = Path::new(norm);
    if !ref_path.is_absolute()
        || ref_path
            .components()
            .any(|c| matches!(c, Component::ParentDir))
    {
        return false;
    }
    if target_aliases.iter().any(|alias| alias == norm) {
        return true;
    }
    if ref_path.file_name() != Some(target_file_name) {
        return false;
    }
    canonicalize_clean(ref_path)
        .ok()
        .is_some_and(|canon| canon == canonical_target)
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
            tool_call_detail_references_temp_file(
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
        }
        TimelinePayload::UserPrompt { badges, .. } => badges.iter().any(|badge| {
            badge.path.as_deref().is_some_and(|p| {
                referenced_path_matches_target(
                    p,
                    canonical_target,
                    target_file_name,
                    target_aliases,
                )
            })
        }),
        TimelinePayload::AssistantThinking { .. }
        | TimelinePayload::AssistantMessage { .. }
        | TimelinePayload::PermissionResolved { .. }
        | TimelinePayload::QuestionRequest { .. }
        | TimelinePayload::QuestionResolved { .. }
        | TimelinePayload::Notice { .. }
        | TimelinePayload::AgentMessage { .. }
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

/// Precomputed matcher for checking whether structured timeline events reference a canonical temp
/// file without performing blocking `realpath()` syscalls while holding shared state locks.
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
        let ref_path = Path::new(norm);
        if !ref_path.is_absolute()
            || ref_path
                .components()
                .any(|c| matches!(c, Component::ParentDir))
        {
            return false;
        }
        if self.target_aliases.iter().any(|alias| alias == norm) {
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

    /// Match `payload` against precomputed aliases with ZERO filesystem syscalls.
    /// Any basename-matching non-alias paths are collected in `fallback_candidates` for later
    /// off-lock canonicalization via [`Self::matches_fallback_candidate`].
    pub fn matches_payload_fast(
        &self,
        payload: &TimelinePayload,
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
                self.matches_detail_fast(detail, fallback_candidates)
                    || plan_approval
                        .as_ref()
                        .and_then(|p| p.plan_file_path.as_deref())
                        .is_some_and(|p| self.matches_raw_fast(p, fallback_candidates))
            }
            TimelinePayload::UserPrompt { badges, .. } => badges.iter().any(|badge| {
                badge
                    .path
                    .as_deref()
                    .is_some_and(|p| self.matches_raw_fast(p, fallback_candidates))
            }),
            TimelinePayload::AssistantThinking { .. }
            | TimelinePayload::AssistantMessage { .. }
            | TimelinePayload::PermissionResolved { .. }
            | TimelinePayload::QuestionRequest { .. }
            | TimelinePayload::QuestionResolved { .. }
            | TimelinePayload::Notice { .. }
            | TimelinePayload::AgentMessage { .. }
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

impl OrbitStore {
    /// Return `true` iff any agent timeline, provider subagent timeline, or `/btw` side-question
    /// entry stored on this host explicitly references `canonical_target` in structured metadata.
    pub fn host_references_temp_file(&self, canonical_target: &Path) -> Result<bool, StoreError> {
        if !is_path_strictly_inside_system_temp(canonical_target) {
            return Ok(false);
        }
        let Some(target_file_name) = canonical_target.file_name() else {
            return Ok(false);
        };
        let Some(file_name_str) = target_file_name.to_str() else {
            return Ok(false);
        };
        let Some(needle) = json_escaped_fragment(file_name_str) else {
            return Ok(false);
        };
        if needle.is_empty() {
            return Ok(false);
        }
        let target_aliases = build_target_aliases(canonical_target);

        let conn = self.read_conn()?;

        let mut stmt = conn.prepare(
            "SELECT payload_json
             FROM timeline_events
             WHERE (event_type IS NULL OR event_type IN ('tool_call', 'permission_request', 'user_prompt'))
               AND instr(payload_json, ?1) > 0
             ORDER BY seq DESC
             LIMIT ?2",
        )?;
        let mut rows = stmt.query(params![&needle, MAX_CANDIDATE_EVENT_ROWS])?;
        while let Some(row) = rows.next()? {
            let raw: String = row.get(0)?;
            if let Ok(payload) = serde_json::from_str::<TimelinePayload>(&raw)
                && timeline_payload_matches_with_precomputed(
                    &payload,
                    canonical_target,
                    target_file_name,
                    &target_aliases,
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
             ORDER BY seq DESC
             LIMIT ?2",
        )?;
        let mut sub_rows = sub_stmt.query(params![&needle, MAX_CANDIDATE_EVENT_ROWS])?;
        while let Some(row) = sub_rows.next()? {
            let raw: String = row.get(0)?;
            if let Ok(payload) = serde_json::from_str::<TimelinePayload>(&raw)
                && timeline_payload_matches_with_precomputed(
                    &payload,
                    canonical_target,
                    target_file_name,
                    &target_aliases,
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
             ORDER BY updated_at_ms DESC
             LIMIT ?2",
        )?;
        let mut sq_rows = sq_stmt.query(params![&needle, MAX_CANDIDATE_SIDE_QUESTION_ROWS])?;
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

        Ok(false)
    }

    /// Return `true` iff the client replica timeline cache for `host_id` explicitly references
    /// `canonical_target` in structured metadata.
    pub fn client_replica_references_temp_file(
        &self,
        host_id: &str,
        canonical_target: &Path,
    ) -> Result<bool, StoreError> {
        if host_id.trim().is_empty() || !is_path_strictly_inside_system_temp(canonical_target) {
            return Ok(false);
        }
        let Some(target_file_name) = canonical_target.file_name() else {
            return Ok(false);
        };
        let Some(file_name_str) = target_file_name.to_str() else {
            return Ok(false);
        };
        let Some(needle) = json_escaped_fragment(file_name_str) else {
            return Ok(false);
        };
        if needle.is_empty() {
            return Ok(false);
        }
        let target_aliases = build_target_aliases(canonical_target);

        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT payload_json
             FROM client_replica_events
             WHERE host_id = ?1
               AND (event_type IS NULL OR event_type IN ('tool_call', 'permission_request', 'user_prompt'))
               AND instr(payload_json, ?2) > 0
             ORDER BY seq DESC
             LIMIT ?3",
        )?;
        let mut rows = stmt.query(params![host_id, &needle, MAX_CANDIDATE_EVENT_ROWS])?;
        while let Some(row) = rows.next()? {
            let raw: String = row.get(0)?;
            if let Ok(payload) = serde_json::from_str::<TimelinePayload>(&raw)
                && timeline_payload_matches_with_precomputed(
                    &payload,
                    canonical_target,
                    target_file_name,
                    &target_aliases,
                )
            {
                return Ok(true);
            }
        }

        Ok(false)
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

    #[test]
    fn agy_slot_preview_is_scoped_to_registered_brain_artifacts() {
        let home = make_temp_dir();
        let cli = home.join("account_slots/antigravity/slot_1/.gemini/antigravity-cli");
        let scratch = cli.join("brain/session/scratch");
        std::fs::create_dir_all(&scratch).expect("scratch");
        let image = scratch.join("output.png");
        std::fs::write(&image, b"example").expect("image");
        assert!(!is_registered_agy_artifact(&home, &image));
        let config = home.join("accounts.json");
        let data = serde_json::json!({"slots":[{"slot_id":"slot_1", "provider":ProviderKind::Antigravity,
            "isolation_kind":"env_dir", "label":"AGY", "created_at":Utc::now()}]});
        std::fs::write(&config, data.to_string()).expect("register");
        assert!(is_registered_agy_artifact(&home, &image));
        let other = cli.join("settings.json");
        std::fs::write(&other, "{}").expect("other");
        assert!(!is_registered_agy_artifact(&home, &other));
        #[cfg(unix)]
        {
            let link = scratch.join("link.png");
            std::os::unix::fs::symlink(&other, &link).expect("symlink");
            assert!(!is_registered_agy_artifact(&home, &link));
        }
        std::fs::write(config, r#"{"slots":[]}"#).expect("unregister");
        assert!(!is_registered_agy_artifact(&home, &image));
        std::fs::remove_dir_all(home).expect("cleanup");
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
}
