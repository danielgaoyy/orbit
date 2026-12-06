//! Discover and import native Claude Code / Codex / Antigravity sessions that were started outside
//! Orbit on this host.
//!
//! Discovery is read-only and bounded: only session metadata (title, cwd, mtime) is surfaced in the
//! listing, and history import keeps at most [`MAX_IMPORTED_ENTRIES`] trailing user/assistant
//! messages so huge transcripts never bloat the Orbit timeline.

use std::collections::{HashMap, VecDeque};
use std::fs::File;
use std::io::{BufRead, BufReader, Read};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, UNIX_EPOCH};

use orbit_protocol::{ExternalSessionSummary, ProviderKind};
use serde_json::Value;

/// Upper bound on trailing history messages copied into the Orbit timeline per import.
pub const MAX_IMPORTED_ENTRIES: usize = 300;
const MAX_ENTRY_CHARS: usize = 24_000;
const HEAD_SCAN_BYTES: u64 = 512 * 1024;
const MAX_HEAD_SCANS: usize = 8_000;
const TITLE_MAX_CHARS: usize = 96;

/// Providers whose native sessions can be imported.
pub const SUPPORTED_PROVIDERS: [ProviderKind; 3] = [
    ProviderKind::ClaudeCode,
    ProviderKind::Codex,
    ProviderKind::Antigravity,
];

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum HistoryEntry {
    User(String),
    Assistant(String),
}

#[derive(Debug, Clone, Default)]
pub struct ImportedHistory {
    pub title: Option<String>,
    pub cwd: Option<String>,
    pub entries: Vec<HistoryEntry>,
    /// Total user/assistant messages found before trimming to [`MAX_IMPORTED_ENTRIES`].
    pub total_entries: usize,
}

pub fn imported_session_key(provider: ProviderKind, session_id: &str) -> String {
    format!("{}:{}", provider.slug(), session_id)
}

/// Native session ids are UUID-like; reject anything that could escape a directory.
pub fn is_valid_session_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 128
        && id
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
}

fn user_home() -> PathBuf {
    crate::platform::resolve_user_home_dir().unwrap_or_else(|| PathBuf::from("."))
}

fn codex_home() -> PathBuf {
    std::env::var_os("CODEX_HOME")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| user_home().join(".codex"))
}

fn claude_home() -> PathBuf {
    std::env::var_os("CLAUDE_CONFIG_DIR")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| user_home().join(".claude"))
}

fn agy_data_dir() -> PathBuf {
    orbit_providers::antigravity::resolve_agy_data_dir()
}

fn mtime_ms(path: &Path) -> i64 {
    std::fs::metadata(path)
        .and_then(|m| m.modified())
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

fn truncate_chars(s: &str, max: usize) -> String {
    if s.chars().count() <= max {
        return s.to_string();
    }
    let mut out: String = s.chars().take(max).collect();
    out.push('…');
    out
}

/// Compact a free-form prompt into a single-line list title.
fn title_from_text(text: &str) -> Option<String> {
    let line = text
        .lines()
        .map(str::trim)
        .find(|l| !l.is_empty())?
        .trim_start_matches('#')
        .trim();
    if line.is_empty() {
        return None;
    }
    Some(truncate_chars(line, TITLE_MAX_CHARS))
}

/// Strip Antigravity `<USER_REQUEST>` wrappers (falling back to the raw prompt).
fn extract_user_request(content: &str) -> String {
    if let Some(start) = content.find("<USER_REQUEST>") {
        let rest = &content[start + "<USER_REQUEST>".len()..];
        let end = rest.find("</USER_REQUEST>").unwrap_or(rest.len());
        return rest[..end].trim().to_string();
    }
    content.trim().to_string()
}

/// Injected environment/instruction blocks that are not real human prompts.
fn is_injected_user_text(text: &str) -> bool {
    let t = text.trim_start();
    t.is_empty()
        || t.starts_with('<')
        || t.starts_with("# AGENTS.md")
        || t.starts_with("Caveat: The messages below")
        || t.starts_with("[Request interrupted")
}

fn read_head_lines(path: &Path, max_bytes: u64) -> Vec<String> {
    let Ok(file) = File::open(path) else {
        return Vec::new();
    };
    let reader = BufReader::new(file.take(max_bytes));
    reader.lines().map_while(Result::ok).collect()
}

fn push_entry(entries: &mut VecDeque<HistoryEntry>, total: &mut usize, entry: HistoryEntry) {
    let entry = match entry {
        HistoryEntry::User(t) => HistoryEntry::User(truncate_chars(t.trim(), MAX_ENTRY_CHARS)),
        HistoryEntry::Assistant(t) => {
            HistoryEntry::Assistant(truncate_chars(t.trim(), MAX_ENTRY_CHARS))
        }
    };
    let is_empty = match &entry {
        HistoryEntry::User(t) | HistoryEntry::Assistant(t) => t.is_empty(),
    };
    if is_empty {
        return;
    }
    // Merge consecutive assistant chunks (streamed blocks of one reply) into a single bubble.
    if let HistoryEntry::Assistant(ref text) = entry
        && let Some(HistoryEntry::Assistant(prev)) = entries.back_mut()
    {
        let merged = format!("{prev}\n\n{text}");
        *prev = truncate_chars(&merged, MAX_ENTRY_CHARS);
        return;
    }
    *total += 1;
    entries.push_back(entry);
    while entries.len() > MAX_IMPORTED_ENTRIES {
        entries.pop_front();
    }
}

fn content_text_parts(content: &Value, accepted: &[&str]) -> String {
    match content {
        Value::String(s) => s.clone(),
        Value::Array(items) => items
            .iter()
            .filter(|it| {
                it.get("type")
                    .and_then(Value::as_str)
                    .is_some_and(|t| accepted.contains(&t))
            })
            .filter_map(|it| it.get("text").and_then(Value::as_str))
            .collect::<Vec<_>>()
            .join("\n"),
        _ => String::new(),
    }
}

// ----------------------------------------------------------------------------------------------
// Codex (`~/.codex/sessions/**/rollout-*.jsonl`)
// ----------------------------------------------------------------------------------------------

fn codex_thread_names() -> HashMap<String, String> {
    let mut out = HashMap::new();
    let Ok(file) = File::open(codex_home().join("session_index.jsonl")) else {
        return out;
    };
    for line in BufReader::new(file).lines().map_while(Result::ok) {
        let Ok(v) = serde_json::from_str::<Value>(&line) else {
            continue;
        };
        if let (Some(id), Some(name)) = (
            v.get("id").and_then(Value::as_str),
            v.get("thread_name").and_then(Value::as_str),
        ) && !name.trim().is_empty()
        {
            out.insert(id.to_string(), name.trim().to_string());
        }
    }
    out
}

fn collect_files(root: &Path, ext: &str, max_depth: usize, out: &mut Vec<(PathBuf, i64)>) {
    let mut stack = vec![(root.to_path_buf(), 0usize)];
    while let Some((dir, depth)) = stack.pop() {
        let Ok(rd) = std::fs::read_dir(&dir) else {
            continue;
        };
        for entry in rd.flatten() {
            let Ok(ft) = entry.file_type() else {
                continue;
            };
            let p = entry.path();
            if ft.is_dir() {
                if depth < max_depth {
                    stack.push((p, depth + 1));
                }
            } else if ft.is_file() && p.extension().and_then(|e| e.to_str()) == Some(ext) {
                let ts = mtime_ms(&p);
                out.push((p, ts));
            }
        }
    }
}

fn codex_id_from_filename(path: &Path) -> Option<String> {
    let stem = path.file_stem()?.to_str()?;
    if stem.len() >= 36 {
        let id = &stem[stem.len() - 36..];
        if is_valid_session_id(id) {
            return Some(id.to_string());
        }
    }
    None
}

fn codex_user_text(payload: &Value) -> Option<String> {
    let text = content_text_parts(payload.get("content")?, &["input_text", "text"]);
    (!is_injected_user_text(&text)).then_some(text)
}

fn codex_head(path: &Path) -> (Option<String>, Option<String>, Option<String>, bool) {
    let mut id = None;
    let mut cwd = None;
    let mut first_prompt = None;
    let mut is_subagent = false;
    for line in read_head_lines(path, HEAD_SCAN_BYTES) {
        let Ok(v) = serde_json::from_str::<Value>(&line) else {
            continue;
        };
        let payload = v.get("payload").cloned().unwrap_or(Value::Null);
        match v.get("type").and_then(Value::as_str) {
            Some("session_meta") => {
                id = payload.get("id").and_then(Value::as_str).map(str::to_string);
                cwd = payload.get("cwd").and_then(Value::as_str).map(str::to_string);
                // Guardian reviews / spawned subagents are internal child threads, not user sessions.
                is_subagent = payload.get("parent_thread_id").is_some()
                    || payload.get("source").is_some_and(|s| s.get("subagent").is_some());
                if is_subagent {
                    break;
                }
            }
            Some("response_item")
                if payload.get("type").and_then(Value::as_str) == Some("message")
                    && payload.get("role").and_then(Value::as_str) == Some("user") =>
            {
                if let Some(t) = codex_user_text(&payload) {
                    first_prompt = Some(t);
                }
            }
            Some("event_msg")
                if payload.get("type").and_then(Value::as_str) == Some("user_message") =>
            {
                if let Some(t) = payload.get("message").and_then(Value::as_str)
                    && !is_injected_user_text(t)
                {
                    first_prompt = Some(t.to_string());
                }
            }
            _ => {}
        }
        if id.is_some() && first_prompt.is_some() {
            break;
        }
    }
    (id, cwd, first_prompt, is_subagent)
}

fn find_codex_rollout(session_id: &str) -> Option<PathBuf> {
    let mut files = Vec::new();
    for sub in ["sessions", "archived_sessions"] {
        collect_files(&codex_home().join(sub), "jsonl", 4, &mut files);
    }
    files
        .into_iter()
        .map(|(p, _)| p)
        .find(|p| codex_id_from_filename(p).as_deref() == Some(session_id))
}

fn load_codex_history(session_id: &str) -> anyhow::Result<ImportedHistory> {
    let path = find_codex_rollout(session_id)
        .ok_or_else(|| anyhow::anyhow!("Codex session `{session_id}` not found"))?;
    let file = File::open(&path)?;
    let mut response_entries = VecDeque::new();
    let mut response_total = 0usize;
    let mut event_entries = VecDeque::new();
    let mut event_total = 0usize;
    let mut cwd = None;
    for line in BufReader::new(file).lines().map_while(Result::ok) {
        let Ok(v) = serde_json::from_str::<Value>(&line) else {
            continue;
        };
        let payload = v.get("payload").cloned().unwrap_or(Value::Null);
        let ptype = payload.get("type").and_then(Value::as_str);
        match v.get("type").and_then(Value::as_str) {
            Some("session_meta") => {
                cwd = payload.get("cwd").and_then(Value::as_str).map(str::to_string);
            }
            Some("response_item") if ptype == Some("message") => {
                match payload.get("role").and_then(Value::as_str) {
                    Some("user") => {
                        if let Some(t) = codex_user_text(&payload) {
                            push_entry(&mut response_entries, &mut response_total, HistoryEntry::User(t));
                        }
                    }
                    Some("assistant") => {
                        let t = payload
                            .get("content")
                            .map(|c| content_text_parts(c, &["output_text", "text"]))
                            .unwrap_or_default();
                        push_entry(
                            &mut response_entries,
                            &mut response_total,
                            HistoryEntry::Assistant(t),
                        );
                    }
                    _ => {}
                }
            }
            Some("event_msg") => match ptype {
                Some("user_message") => {
                    if let Some(t) = payload.get("message").and_then(Value::as_str)
                        && !is_injected_user_text(t)
                    {
                        push_entry(&mut event_entries, &mut event_total, HistoryEntry::User(t.into()));
                    }
                }
                Some("agent_message") => {
                    if let Some(t) = payload.get("message").and_then(Value::as_str) {
                        push_entry(
                            &mut event_entries,
                            &mut event_total,
                            HistoryEntry::Assistant(t.into()),
                        );
                    }
                }
                _ => {}
            },
            _ => {}
        }
    }
    let (entries, total) = if response_entries.is_empty() {
        (event_entries, event_total)
    } else {
        (response_entries, response_total)
    };
    let title = codex_thread_names().remove(session_id).or_else(|| {
        entries.iter().find_map(|e| match e {
            HistoryEntry::User(t) => title_from_text(t),
            HistoryEntry::Assistant(_) => None,
        })
    });
    Ok(ImportedHistory {
        title,
        cwd,
        entries: entries.into_iter().collect(),
        total_entries: total,
    })
}

fn list_codex(query: &str, limit: usize, out: &mut Vec<ExternalSessionSummary>) {
    let names = codex_thread_names();
    let mut files = Vec::new();
    collect_files(&codex_home().join("sessions"), "jsonl", 4, &mut files);
    files.sort_by(|a, b| b.1.cmp(&a.1));
    let mut found = 0usize;
    for (path, ts) in files.into_iter().take(MAX_HEAD_SCANS) {
        if found >= limit {
            break;
        }
        let file_id = codex_id_from_filename(&path);
        let (meta_id, cwd, first_prompt, is_subagent) = codex_head(&path);
        if is_subagent {
            continue;
        }
        let Some(id) = meta_id.or(file_id) else {
            continue;
        };
        let named = names.get(&id).cloned();
        if named.is_none() && first_prompt.is_none() {
            continue;
        }
        let title = named
            .or_else(|| first_prompt.as_deref().and_then(title_from_text))
            .unwrap_or_else(|| "(untitled)".into());
        if !matches_query(query, &title, &id, cwd.as_deref()) {
            continue;
        }
        found += 1;
        out.push(ExternalSessionSummary {
            provider: ProviderKind::Codex,
            session_id: id,
            title,
            cwd,
            updated_at_ms: ts,
            imported_agent_id: None,
        });
    }
}

// ----------------------------------------------------------------------------------------------
// Claude Code (`~/.claude/projects/<encoded-cwd>/<session-id>.jsonl`)
// ----------------------------------------------------------------------------------------------

/// Claude Code encodes a project cwd by replacing every non-alphanumeric char with `-`.
pub fn claude_project_dir_name(cwd: &str) -> String {
    cwd.chars()
        .map(|c| if c.is_ascii_alphanumeric() { c } else { '-' })
        .collect()
}

fn claude_user_text(v: &Value) -> Option<String> {
    if v.get("isMeta").and_then(Value::as_bool) == Some(true)
        || v.get("isSidechain").and_then(Value::as_bool) == Some(true)
    {
        return None;
    }
    let text = content_text_parts(v.get("message")?.get("content")?, &["text"]);
    (!is_injected_user_text(&text)).then_some(text)
}

fn claude_head(path: &Path) -> (Option<String>, Option<String>) {
    let mut cwd = None;
    let mut title = None;
    let mut first_prompt = None;
    for line in read_head_lines(path, HEAD_SCAN_BYTES) {
        let Ok(v) = serde_json::from_str::<Value>(&line) else {
            continue;
        };
        if cwd.is_none() {
            cwd = v.get("cwd").and_then(Value::as_str).map(str::to_string);
        }
        match v.get("type").and_then(Value::as_str) {
            Some("summary") if title.is_none() => {
                title = v.get("summary").and_then(Value::as_str).map(str::to_string);
            }
            Some("custom-title") => {
                title = v
                    .get("customTitle")
                    .and_then(Value::as_str)
                    .map(str::to_string)
                    .or(title);
            }
            Some("user") if first_prompt.is_none() => first_prompt = claude_user_text(&v),
            _ => {}
        }
        if cwd.is_some() && first_prompt.is_some() && title.is_some() {
            break;
        }
    }
    let title = title
        .and_then(|t| title_from_text(&t))
        .or_else(|| first_prompt.as_deref().and_then(title_from_text));
    (cwd, title)
}

fn claude_session_files() -> Vec<(PathBuf, i64)> {
    let mut files = Vec::new();
    let Ok(rd) = std::fs::read_dir(claude_home().join("projects")) else {
        return files;
    };
    for proj in rd.flatten() {
        let Ok(ft) = proj.file_type() else {
            continue;
        };
        if !ft.is_dir() {
            continue;
        }
        let Ok(inner) = std::fs::read_dir(proj.path()) else {
            continue;
        };
        for f in inner.flatten() {
            let p = f.path();
            if p.extension().and_then(|e| e.to_str()) == Some("jsonl")
                && f.file_type().is_ok_and(|t| t.is_file())
            {
                let ts = mtime_ms(&p);
                files.push((p, ts));
            }
        }
    }
    files
}

fn find_claude_session(session_id: &str) -> Option<PathBuf> {
    claude_session_files()
        .into_iter()
        .map(|(p, _)| p)
        .find(|p| p.file_stem().and_then(|s| s.to_str()) == Some(session_id))
}

fn load_claude_history(session_id: &str) -> anyhow::Result<ImportedHistory> {
    let path = find_claude_session(session_id)
        .ok_or_else(|| anyhow::anyhow!("Claude Code session `{session_id}` not found"))?;
    let (head_cwd, head_title) = claude_head(&path);
    let file = File::open(&path)?;
    let mut entries = VecDeque::new();
    let mut total = 0usize;
    for line in BufReader::new(file).lines().map_while(Result::ok) {
        let Ok(v) = serde_json::from_str::<Value>(&line) else {
            continue;
        };
        if v.get("isSidechain").and_then(Value::as_bool) == Some(true) {
            continue;
        }
        match v.get("type").and_then(Value::as_str) {
            Some("user") => {
                if let Some(t) = claude_user_text(&v) {
                    push_entry(&mut entries, &mut total, HistoryEntry::User(t));
                }
            }
            Some("assistant") => {
                let t = v
                    .get("message")
                    .and_then(|m| m.get("content"))
                    .map(|c| content_text_parts(c, &["text"]))
                    .unwrap_or_default();
                push_entry(&mut entries, &mut total, HistoryEntry::Assistant(t));
            }
            _ => {}
        }
    }
    Ok(ImportedHistory {
        title: head_title,
        cwd: head_cwd,
        entries: entries.into_iter().collect(),
        total_entries: total,
    })
}

fn list_claude(query: &str, limit: usize, out: &mut Vec<ExternalSessionSummary>) {
    let mut files = claude_session_files();
    files.sort_by(|a, b| b.1.cmp(&a.1));
    let mut found = 0usize;
    for (path, ts) in files.into_iter().take(MAX_HEAD_SCANS) {
        if found >= limit {
            break;
        }
        let Some(id) = path
            .file_stem()
            .and_then(|s| s.to_str())
            .filter(|s| is_valid_session_id(s))
            .map(str::to_string)
        else {
            continue;
        };
        let (cwd, title) = claude_head(&path);
        let Some(title) = title else {
            continue;
        };
        if !matches_query(query, &title, &id, cwd.as_deref()) {
            continue;
        }
        found += 1;
        out.push(ExternalSessionSummary {
            provider: ProviderKind::ClaudeCode,
            session_id: id,
            title,
            cwd,
            updated_at_ms: ts,
            imported_agent_id: None,
        });
    }
}

/// Claude Code resolves `--resume <id>` relative to the current project dir; mirror the native
/// transcript into the target project's folder when the session was recorded under another cwd.
pub fn prepare_claude_resume(session_id: &str, target_cwd: &str) -> anyhow::Result<()> {
    let src = find_claude_session(session_id)
        .ok_or_else(|| anyhow::anyhow!("Claude Code session `{session_id}` not found"))?;
    let dest_dir = claude_home()
        .join("projects")
        .join(claude_project_dir_name(target_cwd));
    let dest = dest_dir.join(format!("{session_id}.jsonl"));
    if dest == src || dest.exists() {
        return Ok(());
    }
    std::fs::create_dir_all(&dest_dir)?;
    std::fs::copy(&src, &dest)?;
    Ok(())
}

// ----------------------------------------------------------------------------------------------
// Antigravity (`~/.gemini/antigravity-cli/brain/<id>/.system_generated/logs/transcript*.jsonl`)
// ----------------------------------------------------------------------------------------------

fn agy_transcript_paths(session_id: &str) -> (PathBuf, PathBuf) {
    let logs = agy_data_dir()
        .join("brain")
        .join(session_id)
        .join(".system_generated")
        .join("logs");
    (logs.join("transcript_full.jsonl"), logs.join("transcript.jsonl"))
}

fn find_agy_executable() -> Option<PathBuf> {
    let mut candidates: Vec<PathBuf> = std::env::var_os("PATH")
        .map(|p| std::env::split_paths(&p).map(|d| d.join("agy")).collect())
        .unwrap_or_default();
    candidates.push(user_home().join(".local").join("bin").join("agy"));
    candidates.into_iter().find(|p| p.is_file())
}

/// Titles from `agy conversations list --limit 0 --sort age` (fast, bounded by a short timeout).
fn agy_cli_titles() -> HashMap<String, String> {
    let mut out = HashMap::new();
    let Some(exe) = find_agy_executable() else {
        return out;
    };
    let Ok(mut child) = Command::new(exe)
        .args(["conversations", "list", "--limit", "0", "--sort", "age"])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
    else {
        return out;
    };
    let mut stdout = String::new();
    if let Some(mut pipe) = child.stdout.take() {
        let (tx, rx) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            let mut buf = String::new();
            let _ = pipe.read_to_string(&mut buf);
            let _ = tx.send(buf);
        });
        match rx.recv_timeout(Duration::from_secs(8)) {
            Ok(buf) => stdout = buf,
            Err(_) => {
                let _ = child.kill();
            }
        }
    }
    let _ = child.wait();
    for line in stdout.lines() {
        let cols: Vec<&str> = line
            .split("  ")
            .map(str::trim)
            .filter(|c| !c.is_empty())
            .collect();
        if cols.len() < 5 || !is_valid_session_id(cols[0]) || cols[0].len() < 32 {
            continue;
        }
        let title = cols[4..].join(" ");
        if !title.is_empty() && title != "(untitled)" {
            out.insert(cols[0].to_string(), title);
        }
    }
    out
}

fn agy_first_user_prompt(session_id: &str) -> Option<String> {
    let (full, compact) = agy_transcript_paths(session_id);
    let path = if compact.is_file() { compact } else { full };
    for line in read_head_lines(&path, HEAD_SCAN_BYTES) {
        let Ok(v) = serde_json::from_str::<Value>(&line) else {
            continue;
        };
        if v.get("type").and_then(Value::as_str) == Some("USER_INPUT")
            && let Some(c) = v.get("content").and_then(Value::as_str)
        {
            let req = extract_user_request(c);
            if !req.is_empty() {
                return Some(req);
            }
        }
    }
    None
}

fn load_agy_history(session_id: &str) -> anyhow::Result<ImportedHistory> {
    let (full, compact) = agy_transcript_paths(session_id);
    let path = if full.is_file() {
        full
    } else if compact.is_file() {
        compact
    } else {
        anyhow::bail!("Antigravity session `{session_id}` transcript not found");
    };
    let file = File::open(&path)?;
    let mut entries = VecDeque::new();
    let mut total = 0usize;
    for line in BufReader::new(file).lines().map_while(Result::ok) {
        let Ok(v) = serde_json::from_str::<Value>(&line) else {
            continue;
        };
        let content = v.get("content").and_then(Value::as_str).unwrap_or("");
        match v.get("type").and_then(Value::as_str) {
            Some("USER_INPUT") => {
                push_entry(&mut entries, &mut total, HistoryEntry::User(extract_user_request(content)));
            }
            Some("PLANNER_RESPONSE") if !content.trim().is_empty() => {
                push_entry(&mut entries, &mut total, HistoryEntry::Assistant(content.to_string()));
            }
            _ => {}
        }
    }
    let title = agy_cli_titles().remove(session_id).or_else(|| {
        entries.iter().find_map(|e| match e {
            HistoryEntry::User(t) => title_from_text(t),
            HistoryEntry::Assistant(_) => None,
        })
    });
    Ok(ImportedHistory {
        title,
        cwd: None,
        entries: entries.into_iter().collect(),
        total_entries: total,
    })
}

fn list_agy(query: &str, limit: usize, out: &mut Vec<ExternalSessionSummary>) {
    let brain = agy_data_dir().join("brain");
    let Ok(rd) = std::fs::read_dir(&brain) else {
        return;
    };
    let mut dirs: Vec<(String, i64)> = rd
        .flatten()
        .filter_map(|e| {
            let name = e.file_name().to_str()?.to_string();
            if !is_valid_session_id(&name) || name.len() < 32 {
                return None;
            }
            let (full, compact) = agy_transcript_paths(&name);
            let ts = mtime_ms(&full).max(mtime_ms(&compact));
            (ts > 0).then_some((name, ts))
        })
        .collect();
    dirs.sort_by(|a, b| b.1.cmp(&a.1));
    let titles = agy_cli_titles();
    let mut found = 0usize;
    for (id, ts) in dirs.into_iter().take(MAX_HEAD_SCANS) {
        if found >= limit {
            break;
        }
        let prompt = agy_first_user_prompt(&id);
        let title = match titles.get(&id) {
            Some(t) => t.clone(),
            None => match prompt.as_deref().and_then(title_from_text) {
                Some(t) => t,
                // Skip orbit/system-dispatched subagent runs with no human prompt or title.
                None => continue,
            },
        };
        if !matches_query(query, &title, &id, None) {
            continue;
        }
        found += 1;
        out.push(ExternalSessionSummary {
            provider: ProviderKind::Antigravity,
            session_id: id,
            title,
            cwd: None,
            updated_at_ms: ts,
            imported_agent_id: None,
        });
    }
}

// ----------------------------------------------------------------------------------------------
// Public entry points
// ----------------------------------------------------------------------------------------------

fn matches_query(query: &str, title: &str, id: &str, cwd: Option<&str>) -> bool {
    if query.is_empty() {
        return true;
    }
    let q = query.to_lowercase();
    title.to_lowercase().contains(&q)
        || id.to_lowercase().contains(&q)
        || cwd.is_some_and(|c| c.to_lowercase().contains(&q))
}

/// List importable native sessions on this host, newest first.
pub fn list_external_sessions(
    providers: &[ProviderKind],
    query: Option<&str>,
    limit: usize,
) -> Vec<ExternalSessionSummary> {
    let wanted: Vec<ProviderKind> = if providers.is_empty() {
        SUPPORTED_PROVIDERS.to_vec()
    } else {
        providers
            .iter()
            .copied()
            .filter(|p| SUPPORTED_PROVIDERS.contains(p))
            .collect()
    };
    let query = query.map(str::trim).unwrap_or("");
    let limit = limit.clamp(1, 1_000);
    let mut out = Vec::new();
    for p in wanted {
        match p {
            ProviderKind::Codex => list_codex(query, limit, &mut out),
            ProviderKind::ClaudeCode => list_claude(query, limit, &mut out),
            ProviderKind::Antigravity => list_agy(query, limit, &mut out),
            _ => {}
        }
    }
    out.sort_by(|a, b| b.updated_at_ms.cmp(&a.updated_at_ms));
    out.truncate(limit);
    out
}

/// Load the trailing user/assistant history of a native session.
pub fn load_external_history(
    provider: ProviderKind,
    session_id: &str,
) -> anyhow::Result<ImportedHistory> {
    anyhow::ensure!(is_valid_session_id(session_id), "invalid session id");
    match provider {
        ProviderKind::Codex => load_codex_history(session_id),
        ProviderKind::ClaudeCode => load_claude_history(session_id),
        ProviderKind::Antigravity => load_agy_history(session_id),
        other => anyhow::bail!("{} sessions cannot be imported", other.display_name()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn claude_project_dir_name_matches_native_encoding() {
        assert_eq!(
            claude_project_dir_name("/home/zhongwenyu/project/ai-playlet"),
            "-home-zhongwenyu-project-ai-playlet"
        );
        assert_eq!(claude_project_dir_name("/tmp/a_b.c"), "-tmp-a-b-c");
    }

    #[test]
    fn extracts_user_request_and_filters_injected_blocks() {
        assert_eq!(
            extract_user_request("<USER_REQUEST>\n你好\n</USER_REQUEST>\n<ADDITIONAL_METADATA>x"),
            "你好"
        );
        assert!(is_injected_user_text("<environment_context>cwd</environment_context>"));
        assert!(is_injected_user_text("# AGENTS.md instructions for /x"));
        assert!(!is_injected_user_text("修复登录页 bug"));
        assert!(!is_valid_session_id("../etc/passwd"));
        assert!(is_valid_session_id("36f0d3c1-8c89-4df4-bc17-b435fe795b2d"));
    }

    #[test]
    fn merges_assistant_chunks_and_caps_history() {
        let mut entries = VecDeque::new();
        let mut total = 0;
        push_entry(&mut entries, &mut total, HistoryEntry::User("hi".into()));
        push_entry(&mut entries, &mut total, HistoryEntry::Assistant("a".into()));
        push_entry(&mut entries, &mut total, HistoryEntry::Assistant("b".into()));
        assert_eq!(entries.len(), 2);
        assert_eq!(entries[1], HistoryEntry::Assistant("a\n\nb".into()));
        for i in 0..(MAX_IMPORTED_ENTRIES * 2) {
            push_entry(&mut entries, &mut total, HistoryEntry::User(format!("u{i}")));
        }
        assert_eq!(entries.len(), MAX_IMPORTED_ENTRIES);
    }
}
