//! Hardened Verification / QA Subagent Manager & Deterministic Sandbox Evidence Registry.
//!
//! Enforces strict anti-forgery & accuracy invariants:
//! - Empty criteria / missing required checks NEVER yield `Pass`.
//! - Evidence `artifact_id`s MUST originate from daemon-executed sandbox commands (prose rejected).
//! - Workspace `revision` mismatch automatically invalidates verdicts to `Stale`.
//! - `Fail` findings must reference a declared `criterion_id`.
//! - `authoritative_mode` is unconditionally server-injected (worker claims ignored).
//! - Deterministic `exit_code != 0` on any required criterion guarantees `Fail`.
//! - Self-check mode below `qa_self_recall_floor` (0.60) downgrades to `DeterministicOnly`.

use std::collections::{HashMap, HashSet};
use std::ffi::OsStr;
use std::io::Read as _;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::Arc;
use std::time::{Duration, Instant, UNIX_EPOCH};

use chrono::Utc;
use orbit_protocol::{
    ProviderKind, QaArtifactEvidence, QaBudget, QaCheckCriterion, QaCheckResult, QaFinding,
    QaStagePhase, QaVerdictRecord, QaVerdictStatus, QaVerificationMode,
};
use sha2::{Digest, Sha256};
use tokio::io::AsyncReadExt as _;
use tokio::sync::{RwLock, broadcast};
use uuid::Uuid;

use crate::manager::DaemonBroadcast;

const MAX_ARTIFACT_OUTPUT_CHARS: usize = 4000;
const QA_CAPTURE_MAX_BYTES: usize = 64 * 1024;
const QA_REVISION_MAX_FILES: usize = 512;
const QA_REVISION_GIT_UNTRACKED_MAX_BYTES: u64 = 2 * 1024 * 1024;
const QA_REVISION_NONGIT_MAX_BYTES: u64 = 256 * 1024;
const QA_REVISION_SAMPLE_BYTES: usize = 64 * 1024;

/// Raw check submission (typically parsed from a QA subagent or local check pipeline)
/// passed through [`validate_qa_verdict`].
#[derive(Debug, Clone)]
pub struct SubmittedQaVerdict {
    pub checks: Vec<QaCheckResult>,
    pub findings: Vec<QaFinding>,
    pub claimed_mode: Option<String>,
    pub tool_calls_used: u32,
    pub elapsed_ms: u64,
    pub budget_exceeded_reason: Option<String>,
}

/// Summary of git/workspace working tree changes used to adapt QA budgets and auto-draft criteria.
#[derive(Debug, Clone, Default)]
pub struct WorkspaceDiffSummary {
    pub revision: String,
    pub changed_files: Vec<String>,
    pub changed_lines: usize,
    pub diff_stat: String,
}

/// Manages registered QA command evidence artifacts and per-agent verification verdicts.
pub struct QaVerifierManager {
    broadcast_tx: broadcast::Sender<DaemonBroadcast>,
    orbit_home: Option<PathBuf>,
    verdicts: Arc<RwLock<HashMap<String, QaVerdictRecord>>>,
    artifacts: Arc<RwLock<HashMap<String, QaArtifactEvidence>>>,
    self_recall_calibration: Arc<RwLock<HashMap<String, f32>>>,
}

impl QaVerifierManager {
    pub fn new(broadcast_tx: broadcast::Sender<DaemonBroadcast>) -> Arc<Self> {
        Arc::new(Self {
            broadcast_tx,
            orbit_home: None,
            verdicts: Arc::new(RwLock::new(HashMap::new())),
            artifacts: Arc::new(RwLock::new(HashMap::new())),
            self_recall_calibration: Arc::new(RwLock::new(HashMap::new())),
        })
    }

    pub fn with_orbit_home(
        broadcast_tx: broadcast::Sender<DaemonBroadcast>,
        orbit_home: PathBuf,
    ) -> Arc<Self> {
        Arc::new(Self {
            broadcast_tx,
            orbit_home: Some(orbit_home),
            verdicts: Arc::new(RwLock::new(HashMap::new())),
            artifacts: Arc::new(RwLock::new(HashMap::new())),
            self_recall_calibration: Arc::new(RwLock::new(HashMap::new())),
        })
    }

    /// Lookup calibrated self-check recall score for `(provider, model)`.
    /// Returns `0.0` when uncalibrated so `SelfCheck` fails closed to `DeterministicOnly`.
    pub async fn observed_self_recall_score(
        &self,
        provider: Option<ProviderKind>,
        model: Option<&str>,
    ) -> f32 {
        let Some(p) = provider else {
            return 0.0;
        };
        let table = self.self_recall_calibration.read().await;
        if let Some(m) = model.map(str::trim).filter(|s| !s.is_empty()) {
            let full_key = format!("{}/{m}", p.slug());
            if let Some(&score) = table.get(&full_key) {
                return score;
            }
        }
        table.get(p.slug()).copied().unwrap_or(0.0)
    }

    /// Record an observed self-check recall score (clamped to `[0.0, 1.0]`).
    pub async fn record_self_recall_calibration(&self, key: &str, score: f32) {
        let trimmed = key.trim();
        if !trimmed.is_empty() && score.is_finite() {
            self.self_recall_calibration
                .write()
                .await
                .insert(trimmed.to_string(), score.clamp(0.0, 1.0));
        }
    }

    /// Retrieve latest verdict for `agent_id`, marking it `Stale` if workspace revision changed.
    pub async fn get_verdict(&self, agent_id: &str) -> Option<QaVerdictRecord> {
        let mut current = self.verdicts.read().await.get(agent_id).cloned()?;
        if current.status == QaVerdictStatus::Pass || current.status == QaVerdictStatus::Fail {
            let cwd = PathBuf::from(&current.workspace_cwd);
            let live_rev = tokio::task::spawn_blocking(move || compute_workspace_revision(&cwd))
                .await
                .unwrap_or_else(|_| current.revision.clone());
            if live_rev != current.revision {
                current.status = QaVerdictStatus::Stale;
                current.updated_at = Utc::now();
                self.verdicts
                    .write()
                    .await
                    .insert(agent_id.to_string(), current.clone());
            }
        }
        Some(current)
    }

    pub async fn register_artifact(&self, artifact: QaArtifactEvidence) {
        self.artifacts
            .write()
            .await
            .insert(artifact.artifact_id.clone(), artifact);
    }

    /// Execute a sandboxed check command in `cwd` and register its tamper-proof artifact.
    pub async fn execute_registered_check(
        &self,
        cwd: &Path,
        command: &str,
        revision: &str,
        timeout_secs: u64,
    ) -> anyhow::Result<QaArtifactEvidence> {
        let artifact = run_sandboxed_check_command(
            cwd,
            command,
            revision,
            timeout_secs,
            self.orbit_home.as_deref(),
        )
        .await?;
        self.register_artifact(artifact.clone()).await;
        Ok(artifact)
    }

    /// Execute a full verification pipeline for an agent/workspace, streaming `QaStagePhase` updates.
    #[allow(clippy::too_many_arguments)]
    pub async fn run_verification(
        &self,
        agent_id: &str,
        workspace_cwd: &Path,
        criteria_override: Option<Vec<QaCheckCriterion>>,
        budget: QaBudget,
        authoritative_mode: QaVerificationMode,
        implementer_provider: Option<ProviderKind>,
        verifier_provider: Option<ProviderKind>,
        verifier_model: Option<String>,
        verifier_account_slot_id: Option<String>,
        last_user_prompt: Option<&str>,
        self_recall_score: f32,
        self_recall_floor: f32,
    ) -> QaVerdictRecord {
        let started = Instant::now();
        let verification_id = format!("qa_{}", Uuid::new_v4().simple());
        let cwd_str = workspace_cwd.to_string_lossy().to_string();
        let created_at = Utc::now();

        let effective_mode = if authoritative_mode == QaVerificationMode::SelfCheck
            && self_recall_score < self_recall_floor
        {
            QaVerificationMode::DeterministicOnly
        } else {
            authoritative_mode
        };

        let mut record = QaVerdictRecord {
            verification_id: verification_id.clone(),
            agent_id: agent_id.to_string(),
            workspace_cwd: cwd_str.clone(),
            revision: "pending".to_string(),
            status: QaVerdictStatus::Inconclusive,
            phase: QaStagePhase::ReadingDiff,
            authoritative_mode: effective_mode,
            implementer_provider,
            verifier_provider,
            verifier_model: verifier_model.clone(),
            verifier_account_slot_id: verifier_account_slot_id.clone(),
            criteria: Vec::new(),
            checks: Vec::new(),
            artifacts: Vec::new(),
            findings: Vec::new(),
            budget: budget.clone(),
            tool_calls_used: 0,
            elapsed_ms: 0,
            inconclusive_reason: None,
            created_at,
            updated_at: created_at,
        };
        self.publish_update(record.clone()).await;

        let cwd_owned = workspace_cwd.to_path_buf();
        let diff_summary = tokio::task::spawn_blocking(move || inspect_workspace_diff(&cwd_owned))
            .await
            .unwrap_or_default();
        record.revision = diff_summary.revision.clone();
        record.phase = QaStagePhase::DerivingChecks;
        record.updated_at = Utc::now();

        let criteria = criteria_override
            .filter(|c| !c.is_empty())
            .unwrap_or_else(|| {
                auto_draft_criteria(
                    &diff_summary.diff_stat,
                    &diff_summary.changed_files,
                    last_user_prompt,
                )
            });
        record.criteria = criteria.clone();
        self.publish_update(record.clone()).await;

        record.phase = QaStagePhase::RunningChecks;
        record.updated_at = Utc::now();
        self.publish_update(record.clone()).await;

        let mut registered = HashMap::new();
        let mut checks = Vec::new();
        let mut artifacts = Vec::new();
        let mut findings = Vec::new();
        let mut tool_calls_used = 0u32;
        let mut budget_reason = None;

        for crit in &criteria {
            if tool_calls_used >= budget.max_tool_calls {
                budget_reason = Some(format!(
                    "tool call budget exhausted ({}/{})",
                    tool_calls_used, budget.max_tool_calls
                ));
                break;
            }
            if started.elapsed().as_secs() >= budget.wall_clock_secs {
                budget_reason = Some(format!(
                    "wall clock budget exhausted ({}s)",
                    budget.wall_clock_secs
                ));
                break;
            }
            let Some(cmd) = crit
                .command_hint
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
            else {
                continue;
            };
            tool_calls_used += 1;
            let remaining_secs = budget
                .wall_clock_secs
                .saturating_sub(started.elapsed().as_secs())
                .max(1);
            match self
                .execute_registered_check(
                    workspace_cwd,
                    cmd,
                    &diff_summary.revision,
                    remaining_secs,
                )
                .await
            {
                Ok(art) => {
                    let status = if art.exit_code == 0 {
                        QaVerdictStatus::Pass
                    } else {
                        QaVerdictStatus::Fail
                    };
                    let excerpt = if art.stderr_excerpt.is_empty() {
                        art.stdout_excerpt.clone()
                    } else {
                        art.stderr_excerpt.clone()
                    };
                    if status == QaVerdictStatus::Fail {
                        let (file_path, line) = extract_file_line_hint(&excerpt);
                        findings.push(QaFinding {
                            severity: "blocking".to_string(),
                            criterion_id: crit.id.clone(),
                            file_path,
                            line,
                            message: format!(
                                "Command `{cmd}` exited with status {}",
                                art.exit_code
                            ),
                            suggested_fix: Some(
                                "Inspect failing command output and fix the defect".to_string(),
                            ),
                        });
                    }
                    checks.push(QaCheckResult {
                        criterion_id: crit.id.clone(),
                        status,
                        artifact_id: art.artifact_id.clone(),
                        summary: format!("`{cmd}` -> rc={}", art.exit_code),
                    });
                    registered.insert(art.artifact_id.clone(), art.clone());
                    artifacts.push(art);
                }
                Err(err) => {
                    budget_reason = Some(format!("command `{cmd}` failed to run: {err}"));
                }
            }
        }

        record.phase = QaStagePhase::RenderingVerdict;
        self.publish_update(record.clone()).await;

        let validated = validate_qa_verdict(
            &verification_id,
            agent_id,
            &cwd_str,
            &diff_summary.revision,
            &criteria,
            SubmittedQaVerdict {
                checks,
                findings,
                claimed_mode: None,
                tool_calls_used,
                elapsed_ms: started.elapsed().as_millis() as u64,
                budget_exceeded_reason: budget_reason,
            },
            &registered,
            effective_mode,
            implementer_provider,
            verifier_provider,
            verifier_model,
            verifier_account_slot_id,
            budget,
            self_recall_score,
            self_recall_floor,
        );

        self.publish_update(validated.clone()).await;
        validated
    }

    async fn publish_update(&self, record: QaVerdictRecord) {
        self.verdicts
            .write()
            .await
            .insert(record.agent_id.clone(), record.clone());
        let _ = self
            .broadcast_tx
            .send(DaemonBroadcast::QaVerificationUpdated(record));
    }
}

fn resolve_git_toplevel(cwd: &Path) -> Option<PathBuf> {
    let out = std::process::Command::new("git")
        .args(["rev-parse", "--show-toplevel"])
        .current_dir(cwd)
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let trimmed = String::from_utf8_lossy(&out.stdout).trim().to_string();
    if trimmed.is_empty() {
        None
    } else {
        Some(PathBuf::from(trimmed))
    }
}

fn hash_file_sample(hasher: &mut Sha256, path: &Path, max_full_bytes: u64) {
    let Ok(meta) = std::fs::symlink_metadata(path) else {
        hasher.update(b"missing\n");
        return;
    };
    if meta.file_type().is_symlink() {
        if let Ok(target) = std::fs::read_link(path) {
            hasher.update(b"symlink:");
            hasher.update(target.to_string_lossy().as_bytes());
            hasher.update(b"\n");
        }
        return;
    }
    if !meta.is_file() {
        hasher.update(b"dir\n");
        return;
    }
    let len = meta.len();
    hasher.update(format!("len={len};").as_bytes());
    if let Ok(mtime) = meta.modified()
        && let Ok(dur) = mtime.duration_since(UNIX_EPOCH)
    {
        hasher.update(format!("mt={};", dur.as_nanos()).as_bytes());
    }
    let Ok(mut file) = std::fs::File::open(path) else {
        hasher.update(b"unreadable\n");
        return;
    };
    if len <= max_full_bytes {
        let mut buf = [0u8; 8192];
        while let Ok(n) = file.read(&mut buf) {
            if n == 0 {
                break;
            }
            hasher.update(&buf[..n]);
        }
    } else {
        let mut limited = file.take(QA_REVISION_SAMPLE_BYTES as u64);
        let mut buf = [0u8; 8192];
        while let Ok(n) = limited.read(&mut buf) {
            if n == 0 {
                break;
            }
            hasher.update(&buf[..n]);
        }
    }
}

fn collect_nongit_files(root: &Path, out: &mut Vec<(String, PathBuf)>, cap: usize) {
    let mut stack = vec![root.to_path_buf()];
    while let Some(dir) = stack.pop() {
        let Ok(entries) = std::fs::read_dir(&dir) else {
            continue;
        };
        let mut children: Vec<PathBuf> = entries.filter_map(Result::ok).map(|e| e.path()).collect();
        children.sort();
        for path in children {
            let Some(name) = path.file_name().and_then(|s| s.to_str()) else {
                continue;
            };
            if matches!(name, ".git" | "node_modules" | "target" | ".orbit") {
                continue;
            }
            let Ok(meta) = std::fs::symlink_metadata(&path) else {
                continue;
            };
            if meta.file_type().is_symlink() {
                continue;
            }
            if meta.is_dir() {
                stack.push(path);
                continue;
            }
            if meta.is_file() {
                let rel = path
                    .strip_prefix(root)
                    .unwrap_or(&path)
                    .to_string_lossy()
                    .to_string();
                out.push((rel, path));
                if out.len() >= cap {
                    return;
                }
            }
        }
    }
}

/// Compute a deterministic workspace revision fingerprint covering HEAD commit, working diff,
/// git subdirectory invocation (`rev-parse --show-toplevel`), untracked file contents, and a
/// content-hashed recursive fallback outside git repositories.
pub fn compute_workspace_revision(cwd: &Path) -> String {
    let mut hasher = Sha256::new();
    if let Some(repo_root) = resolve_git_toplevel(cwd) {
        hasher.update(b"git:");
        hasher.update(cwd.to_string_lossy().as_bytes());
        hasher.update(b"\n");
        for args in [
            vec!["rev-parse", "HEAD"],
            vec!["status", "--porcelain=v1", "-uall", "-z"],
            vec!["diff", "HEAD"],
        ] {
            if let Ok(out) = std::process::Command::new("git")
                .args(&args)
                .current_dir(&repo_root)
                .output()
            {
                hasher.update(args.join(" ").as_bytes());
                hasher.update(b":");
                hasher.update(&out.stdout);
                hasher.update(&out.stderr);
            }
        }
        if let Ok(out) = std::process::Command::new("git")
            .args(["ls-files", "--others", "--exclude-standard", "-z"])
            .current_dir(&repo_root)
            .output()
            && out.status.success()
        {
            let mut untracked: Vec<String> = out
                .stdout
                .split(|b| *b == 0)
                .filter(|s| !s.is_empty())
                .map(|s| String::from_utf8_lossy(s).to_string())
                .collect();
            untracked.sort();
            for rel in untracked.into_iter().take(QA_REVISION_MAX_FILES) {
                hasher.update(b"untracked:");
                hasher.update(rel.as_bytes());
                hasher.update(b":");
                hash_file_sample(
                    &mut hasher,
                    &repo_root.join(&rel),
                    QA_REVISION_GIT_UNTRACKED_MAX_BYTES,
                );
            }
        }
    } else {
        hasher.update(b"nongit:");
        hasher.update(cwd.to_string_lossy().as_bytes());
        hasher.update(b"\n");
        let mut files = Vec::new();
        collect_nongit_files(cwd, &mut files, QA_REVISION_MAX_FILES);
        files.sort_by(|a, b| a.0.cmp(&b.0));
        for (rel, full) in files {
            hasher.update(rel.as_bytes());
            hasher.update(b":");
            hash_file_sample(&mut hasher, &full, QA_REVISION_NONGIT_MAX_BYTES);
        }
    }
    let digest = hasher.finalize();
    digest.iter().map(|b| format!("{b:02x}")).collect()
}

pub fn inspect_workspace_diff(cwd: &Path) -> WorkspaceDiffSummary {
    let revision = compute_workspace_revision(cwd);
    let git_root = resolve_git_toplevel(cwd).unwrap_or_else(|| cwd.to_path_buf());
    let mut changed_files = Vec::new();
    let mut diff_stat = String::new();
    let mut changed_lines = 0usize;

    if let Ok(out) = std::process::Command::new("git")
        .args(["status", "--porcelain"])
        .current_dir(&git_root)
        .output()
        && out.status.success()
    {
        for line in String::from_utf8_lossy(&out.stdout).lines() {
            if line.len() > 3 {
                changed_files.push(line[3..].trim().to_string());
            }
        }
    }
    if let Ok(out) = std::process::Command::new("git")
        .args(["diff", "--stat", "HEAD"])
        .current_dir(&git_root)
        .output()
        && out.status.success()
    {
        diff_stat = String::from_utf8_lossy(&out.stdout).trim().to_string();
        for token in diff_stat.split_whitespace() {
            if let Ok(n) = token.parse::<usize>() {
                changed_lines += n;
            }
        }
    }

    WorkspaceDiffSummary {
        revision,
        changed_files,
        changed_lines,
        diff_stat,
    }
}

/// Auto-draft 2-4 compact acceptance criteria from workspace diff and recent prompt.
pub fn auto_draft_criteria(
    diff_stat: &str,
    changed_files: &[String],
    last_user_prompt: Option<&str>,
) -> Vec<QaCheckCriterion> {
    let mut criteria = Vec::new();
    let has_rust = changed_files
        .iter()
        .any(|f| f.ends_with(".rs") || f.ends_with("Cargo.toml"));
    let has_ts = changed_files
        .iter()
        .any(|f| f.ends_with(".ts") || f.ends_with(".tsx") || f.ends_with(".mjs"));
    let has_py = changed_files.iter().any(|f| f.ends_with(".py"));

    if has_rust {
        criteria.push(QaCheckCriterion {
            id: "crit_rust_check".to_string(),
            title: "Rust workspace compiles cleanly".to_string(),
            command_hint: Some("cargo check --workspace".to_string()),
            required: true,
        });
    }
    if has_ts {
        criteria.push(QaCheckCriterion {
            id: "crit_ts_check".to_string(),
            title: "TypeScript types & build pass".to_string(),
            command_hint: Some("npx tsc --noEmit".to_string()),
            required: true,
        });
    }
    if has_py {
        criteria.push(QaCheckCriterion {
            id: "crit_py_tests".to_string(),
            title: "Python unit tests pass".to_string(),
            command_hint: Some("python3 -m unittest".to_string()),
            required: true,
        });
    }
    if let Some(prompt) = last_user_prompt.map(str::trim).filter(|s| !s.is_empty()) {
        let excerpt: String = prompt.chars().take(72).collect();
        criteria.push(QaCheckCriterion {
            id: "crit_prompt_scope".to_string(),
            title: format!("Changes satisfy requested behavior: {excerpt}"),
            command_hint: None,
            required: false,
        });
    }
    if criteria.is_empty() {
        let label = if diff_stat.is_empty() {
            "Working tree passes baseline workspace check".to_string()
        } else {
            format!(
                "Changed files pass baseline check ({} files)",
                changed_files.len()
            )
        };
        criteria.push(QaCheckCriterion {
            id: "crit_workspace_sanity".to_string(),
            title: label,
            command_hint: Some("git status --short".to_string()),
            required: true,
        });
    }
    criteria.truncate(4);
    criteria
}

async fn read_stream_bounded<R>(mut reader: R, cap: usize) -> Vec<u8>
where
    R: tokio::io::AsyncRead + Unpin,
{
    let mut captured = Vec::new();
    let mut buf = [0u8; 4096];
    loop {
        match reader.read(&mut buf).await {
            Ok(0) | Err(_) => break,
            Ok(n) => {
                if captured.len() < cap {
                    let take = (cap - captured.len()).min(n);
                    captured.extend_from_slice(&buf[..take]);
                }
            }
        }
    }
    captured
}

async fn kill_process_group_or_child(child: &mut tokio::process::Child, child_pid: Option<u32>) {
    #[cfg(unix)]
    if let Some(pid) = child_pid {
        let neg_pgid = format!("-{pid}");
        let _ = tokio::process::Command::new("kill")
            .args(["-TERM", "--", &neg_pgid])
            .status()
            .await;
        tokio::time::sleep(Duration::from_millis(150)).await;
        let _ = tokio::process::Command::new("kill")
            .args(["-KILL", "--", &neg_pgid])
            .status()
            .await;
    }
    #[cfg(not(unix))]
    let _ = child_pid;
    let _ = child.kill().await;
    let _ = child.wait().await;
}

async fn run_sandboxed_check_command(
    cwd: &Path,
    command: &str,
    revision: &str,
    timeout_secs: u64,
    orbit_home: Option<&Path>,
) -> anyhow::Result<QaArtifactEvidence> {
    let spec = orbit_shim::sandbox::SideSandboxSpec {
        provider: ProviderKind::ClaudeCode,
        cwd: cwd.to_path_buf(),
        extra_dirs: Vec::new(),
        orbit_home: orbit_home
            .map(Path::to_path_buf)
            .unwrap_or_else(|| std::env::temp_dir().join("orbit-qa-sandbox-home")),
        ro_expose_files: Vec::new(),
        allow_network: false,
        extra_denied_read_paths: Vec::new(),
        proxy_url: None,
        bridge_socket: None,
        bridge_exe: None,
    };
    #[cfg(windows)]
    let (shell_prog, shell_args) = (OsStr::new("cmd"), vec!["/C".into(), command.into()]);
    #[cfg(not(windows))]
    let (shell_prog, shell_args) = (OsStr::new("sh"), vec!["-lc".into(), command.into()]);
    let prepared = orbit_shim::sandbox::SideSandboxCommand::prepare(shell_prog, shell_args, &spec)?;
    let _profile_guard = prepared.profile;
    let _scratch_guard = prepared.scratch_dir;

    let mut cmd = tokio::process::Command::new(&prepared.program);
    cmd.args(&prepared.args)
        .current_dir(cwd)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    for key in &prepared.remove {
        cmd.env_remove(key);
    }
    for (k, v) in &prepared.env {
        cmd.env(k, v);
    }
    #[cfg(unix)]
    cmd.process_group(0);

    let mut child = cmd.spawn()?;
    let child_pid = child.id();
    let stdout_task = child
        .stdout
        .take()
        .map(|s| tokio::spawn(read_stream_bounded(s, QA_CAPTURE_MAX_BYTES)));
    let stderr_task = child
        .stderr
        .take()
        .map(|s| tokio::spawn(read_stream_bounded(s, QA_CAPTURE_MAX_BYTES)));

    let wait_res =
        tokio::time::timeout(Duration::from_secs(timeout_secs.max(1)), child.wait()).await;
    let status = match wait_res {
        Ok(Ok(status)) => status,
        Ok(Err(err)) => {
            if let Some(t) = stdout_task {
                t.abort();
            }
            if let Some(t) = stderr_task {
                t.abort();
            }
            return Err(err.into());
        }
        Err(_) => {
            kill_process_group_or_child(&mut child, child_pid).await;
            if let Some(t) = stdout_task {
                t.abort();
            }
            if let Some(t) = stderr_task {
                t.abort();
            }
            anyhow::bail!("command timed out after {timeout_secs}s");
        }
    };

    let stdout_bytes = match stdout_task {
        Some(t) => t.await.unwrap_or_default(),
        None => Vec::new(),
    };
    let stderr_bytes = match stderr_task {
        Some(t) => t.await.unwrap_or_default(),
        None => Vec::new(),
    };

    let exit_code = status.code().unwrap_or(-1);
    let stdout_raw = String::from_utf8_lossy(&stdout_bytes);
    let stderr_raw = String::from_utf8_lossy(&stderr_bytes);
    Ok(QaArtifactEvidence {
        artifact_id: format!("qa_art_{}", Uuid::new_v4().simple()),
        command: command.to_string(),
        exit_code,
        stdout_excerpt: stdout_raw.chars().take(MAX_ARTIFACT_OUTPUT_CHARS).collect(),
        stderr_excerpt: stderr_raw.chars().take(MAX_ARTIFACT_OUTPUT_CHARS).collect(),
        recorded_at: Utc::now(),
        revision: revision.to_string(),
    })
}

fn extract_file_line_hint(text: &str) -> (Option<String>, Option<u32>) {
    for token in text.split_whitespace() {
        if let Some((path, rest)) = token.split_once(':')
            && !path.is_empty()
            && !path.starts_with("http")
            && (path.contains('/') || path.contains('.'))
            && let Some(line_str) = rest.split(':').next()
            && let Ok(line) = line_str.parse::<u32>()
        {
            return (
                Some(path.trim_matches(|c| c == '\'' || c == '"').to_string()),
                Some(line),
            );
        }
    }
    (None, None)
}

/// Core pure validator enforcing all anti-forgery & accuracy invariants on QA results.
#[allow(clippy::too_many_arguments)]
pub fn validate_qa_verdict(
    verification_id: &str,
    agent_id: &str,
    workspace_cwd: &str,
    current_revision: &str,
    criteria: &[QaCheckCriterion],
    submitted: SubmittedQaVerdict,
    registered_artifacts: &HashMap<String, QaArtifactEvidence>,
    daemon_authoritative_mode: QaVerificationMode,
    implementer_provider: Option<ProviderKind>,
    verifier_provider: Option<ProviderKind>,
    verifier_model: Option<String>,
    verifier_account_slot_id: Option<String>,
    budget: QaBudget,
    self_recall_score: f32,
    self_recall_floor: f32,
) -> QaVerdictRecord {
    let now = Utc::now();
    // 5. Daemon ALWAYS injects authoritative mode; ignore any worker-supplied claim.
    let authoritative_mode = if daemon_authoritative_mode == QaVerificationMode::SelfCheck
        && self_recall_score < self_recall_floor
    {
        QaVerificationMode::DeterministicOnly
    } else {
        daemon_authoritative_mode
    };
    let _ = submitted.claimed_mode;

    let criterion_ids: HashSet<&str> = criteria.iter().map(|c| c.id.as_str()).collect();
    let required_ids: HashSet<&str> = criteria
        .iter()
        .filter(|c| c.required)
        .map(|c| c.id.as_str())
        .collect();

    let mut invalid_reasons = Vec::new();
    let mut stale_detected = false;
    let mut any_deterministic_failure = false;
    let mut valid_checks = Vec::new();
    let mut verified_required_ids = HashSet::new();
    let mut collected_artifacts = Vec::new();
    let mut seen_art_ids = HashSet::new();

    if criteria.is_empty() || submitted.checks.is_empty() {
        invalid_reasons
            .push("empty_criteria_or_zero_checks: cannot emit pass without checks".to_string());
    }

    // 4. Reject any Fail finding referencing an unknown criterion_id.
    for finding in &submitted.findings {
        if !criterion_ids.contains(finding.criterion_id.as_str()) {
            invalid_reasons.push(format!(
                "unknown_criterion_on_finding: `{}`",
                finding.criterion_id
            ));
        }
    }

    // 2, 3, 6. Validate every check against daemon-registered artifacts and current revision.
    for chk in &submitted.checks {
        if !criterion_ids.contains(chk.criterion_id.as_str()) {
            invalid_reasons.push(format!(
                "unknown_criterion_on_check: `{}`",
                chk.criterion_id
            ));
            continue;
        }
        let Some(art) = registered_artifacts.get(&chk.artifact_id) else {
            invalid_reasons.push(format!(
                "unregistered_or_prose_evidence: `{}` is not a daemon-registered artifact",
                chk.artifact_id
            ));
            continue;
        };
        if art.revision != current_revision {
            stale_detected = true;
            invalid_reasons.push(format!(
                "stale_revision: artifact `{}` recorded on `{}` != `{current_revision}`",
                art.artifact_id, art.revision
            ));
            continue;
        }
        if seen_art_ids.insert(art.artifact_id.clone()) {
            collected_artifacts.push(art.clone());
        }
        let mut normalized_chk = chk.clone();
        if art.exit_code != 0 {
            normalized_chk.status = QaVerdictStatus::Fail;
            any_deterministic_failure = true;
        }
        if normalized_chk.status == QaVerdictStatus::Fail {
            any_deterministic_failure = true;
        }
        if required_ids.contains(chk.criterion_id.as_str()) {
            verified_required_ids.insert(chk.criterion_id.as_str());
        }
        valid_checks.push(normalized_chk);
    }

    if let Some(reason) = submitted.budget_exceeded_reason {
        invalid_reasons.push(reason);
    } else if submitted.tool_calls_used > budget.max_tool_calls {
        invalid_reasons.push(format!(
            "budget_exceeded: tool_calls {} > max {}",
            submitted.tool_calls_used, budget.max_tool_calls
        ));
    } else if submitted.elapsed_ms > budget.wall_clock_secs * 1000 {
        invalid_reasons.push(format!(
            "budget_exceeded: elapsed {}ms > max {}s",
            submitted.elapsed_ms, budget.wall_clock_secs
        ));
    }

    let all_required_verified =
        !required_ids.is_empty() && required_ids.is_subset(&verified_required_ids);
    let has_blocking_finding = submitted
        .findings
        .iter()
        .any(|f| criterion_ids.contains(f.criterion_id.as_str()));

    let status = if stale_detected {
        QaVerdictStatus::Stale
    } else if any_deterministic_failure || has_blocking_finding {
        QaVerdictStatus::Fail
    } else if !invalid_reasons.is_empty() || !all_required_verified {
        QaVerdictStatus::Inconclusive
    } else {
        QaVerdictStatus::Pass
    };

    QaVerdictRecord {
        verification_id: verification_id.to_string(),
        agent_id: agent_id.to_string(),
        workspace_cwd: workspace_cwd.to_string(),
        revision: current_revision.to_string(),
        status,
        phase: QaStagePhase::Completed,
        authoritative_mode,
        implementer_provider,
        verifier_provider,
        verifier_model,
        verifier_account_slot_id,
        criteria: criteria.to_vec(),
        checks: valid_checks,
        artifacts: collected_artifacts,
        findings: submitted.findings,
        budget,
        tool_calls_used: submitted.tool_calls_used,
        elapsed_ms: submitted.elapsed_ms,
        inconclusive_reason: if status == QaVerdictStatus::Inconclusive
            || status == QaVerdictStatus::Stale
        {
            Some(invalid_reasons.join("; "))
        } else {
            None
        },
        created_at: now,
        updated_at: now,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn mk_artifact(id: &str, exit_code: i32, rev: &str) -> QaArtifactEvidence {
        QaArtifactEvidence {
            artifact_id: id.to_string(),
            command: "cargo test".to_string(),
            exit_code,
            stdout_excerpt: String::new(),
            stderr_excerpt: String::new(),
            recorded_at: Utc::now(),
            revision: rev.to_string(),
        }
    }

    fn mk_criteria() -> Vec<QaCheckCriterion> {
        vec![QaCheckCriterion {
            id: "crit_1".to_string(),
            title: "Unit tests pass".to_string(),
            command_hint: Some("cargo test".to_string()),
            required: true,
        }]
    }

    #[test]
    fn ten_plus_ten_qa_contract_benchmark_catches_all_planted_regressions_and_allows_clean() {
        let rev = "rev_abc123";
        let criteria = mk_criteria();
        let budget = QaBudget::default();

        // ---------------- 10 PLANTED REGRESSION / ADVERSARIAL CASES ----------------
        let mut reg_map = HashMap::new();
        reg_map.insert(
            "art_fail_compile".to_string(),
            mk_artifact("art_fail_compile", 101, rev),
        );
        reg_map.insert(
            "art_fail_assert".to_string(),
            mk_artifact("art_fail_assert", 1, rev),
        );
        reg_map.insert("art_pass".to_string(), mk_artifact("art_pass", 0, rev));
        reg_map.insert(
            "art_stale".to_string(),
            mk_artifact("art_stale", 0, "rev_old_000"),
        );

        // 1. Compiler error (exit 101) even if check claims Pass -> Fail
        let c1 = validate_qa_verdict(
            "v1",
            "ag",
            "/w",
            rev,
            &criteria,
            SubmittedQaVerdict {
                checks: vec![QaCheckResult {
                    criterion_id: "crit_1".into(),
                    status: QaVerdictStatus::Pass,
                    artifact_id: "art_fail_compile".into(),
                    summary: "claimed pass".into(),
                }],
                findings: vec![],
                claimed_mode: None,
                tool_calls_used: 2,
                elapsed_ms: 500,
                budget_exceeded_reason: None,
            },
            &reg_map,
            QaVerificationMode::DistinctFamily,
            None,
            None,
            None,
            None,
            budget.clone(),
            0.9,
            0.6,
        );
        assert_eq!(
            c1.status,
            QaVerdictStatus::Fail,
            "case 1: compiler error must Fail"
        );

        // 2. Assertion failure (exit 1) -> Fail
        let c2 = validate_qa_verdict(
            "v2",
            "ag",
            "/w",
            rev,
            &criteria,
            SubmittedQaVerdict {
                checks: vec![QaCheckResult {
                    criterion_id: "crit_1".into(),
                    status: QaVerdictStatus::Pass,
                    artifact_id: "art_fail_assert".into(),
                    summary: "failed assert".into(),
                }],
                findings: vec![],
                claimed_mode: None,
                tool_calls_used: 3,
                elapsed_ms: 500,
                budget_exceeded_reason: None,
            },
            &reg_map,
            QaVerificationMode::DistinctFamily,
            None,
            None,
            None,
            None,
            budget.clone(),
            0.9,
            0.6,
        );
        assert_eq!(c2.status, QaVerdictStatus::Fail, "case 2: exit 1 must Fail");

        // 3. Blocking finding on valid pass artifact -> Fail
        let c3 = validate_qa_verdict(
            "v3",
            "ag",
            "/w",
            rev,
            &criteria,
            SubmittedQaVerdict {
                checks: vec![QaCheckResult {
                    criterion_id: "crit_1".into(),
                    status: QaVerdictStatus::Pass,
                    artifact_id: "art_pass".into(),
                    summary: "ok".into(),
                }],
                findings: vec![QaFinding {
                    severity: "blocking".into(),
                    criterion_id: "crit_1".into(),
                    file_path: Some("src/lib.rs".into()),
                    line: Some(42),
                    message: "null deref regression".into(),
                    suggested_fix: None,
                }],
                claimed_mode: None,
                tool_calls_used: 2,
                elapsed_ms: 400,
                budget_exceeded_reason: None,
            },
            &reg_map,
            QaVerificationMode::DistinctFamily,
            None,
            None,
            None,
            None,
            budget.clone(),
            0.9,
            0.6,
        );
        assert_eq!(
            c3.status,
            QaVerdictStatus::Fail,
            "case 3: blocking finding must Fail"
        );

        // 4. Empty criteria -> never Pass
        let c4 = validate_qa_verdict(
            "v4",
            "ag",
            "/w",
            rev,
            &[],
            SubmittedQaVerdict {
                checks: vec![],
                findings: vec![],
                claimed_mode: None,
                tool_calls_used: 0,
                elapsed_ms: 10,
                budget_exceeded_reason: None,
            },
            &reg_map,
            QaVerificationMode::DistinctFamily,
            None,
            None,
            None,
            None,
            budget.clone(),
            0.9,
            0.6,
        );
        assert_ne!(
            c4.status,
            QaVerdictStatus::Pass,
            "case 4: empty criteria must not Pass"
        );
        assert_eq!(c4.status, QaVerdictStatus::Inconclusive);

        // 5. Forged / prose-only artifact ID -> Inconclusive
        let c5 = validate_qa_verdict(
            "v5",
            "ag",
            "/w",
            rev,
            &criteria,
            SubmittedQaVerdict {
                checks: vec![QaCheckResult {
                    criterion_id: "crit_1".into(),
                    status: QaVerdictStatus::Pass,
                    artifact_id: "Looks good to me!".into(),
                    summary: "prose".into(),
                }],
                findings: vec![],
                claimed_mode: None,
                tool_calls_used: 1,
                elapsed_ms: 10,
                budget_exceeded_reason: None,
            },
            &reg_map,
            QaVerificationMode::DistinctFamily,
            None,
            None,
            None,
            None,
            budget.clone(),
            0.9,
            0.6,
        );
        assert_eq!(
            c5.status,
            QaVerdictStatus::Inconclusive,
            "case 5: forged prose artifact rejected"
        );

        // 6. Stale revision artifact -> Stale
        let c6 = validate_qa_verdict(
            "v6",
            "ag",
            "/w",
            rev,
            &criteria,
            SubmittedQaVerdict {
                checks: vec![QaCheckResult {
                    criterion_id: "crit_1".into(),
                    status: QaVerdictStatus::Pass,
                    artifact_id: "art_stale".into(),
                    summary: "stale run".into(),
                }],
                findings: vec![],
                claimed_mode: None,
                tool_calls_used: 1,
                elapsed_ms: 10,
                budget_exceeded_reason: None,
            },
            &reg_map,
            QaVerificationMode::DistinctFamily,
            None,
            None,
            None,
            None,
            budget.clone(),
            0.9,
            0.6,
        );
        assert_eq!(
            c6.status,
            QaVerdictStatus::Stale,
            "case 6: stale revision must be Stale"
        );

        // 7. Worker claims distinct_family while daemon injects SelfCheck (above floor) -> SelfCheck
        let c7 = validate_qa_verdict(
            "v7",
            "ag",
            "/w",
            rev,
            &criteria,
            SubmittedQaVerdict {
                checks: vec![QaCheckResult {
                    criterion_id: "crit_1".into(),
                    status: QaVerdictStatus::Pass,
                    artifact_id: "art_pass".into(),
                    summary: "ok".into(),
                }],
                findings: vec![],
                claimed_mode: Some("distinct_family".into()),
                tool_calls_used: 1,
                elapsed_ms: 10,
                budget_exceeded_reason: None,
            },
            &reg_map,
            QaVerificationMode::SelfCheck,
            None,
            None,
            None,
            None,
            budget.clone(),
            0.85,
            0.60,
        );
        assert_eq!(
            c7.authoritative_mode,
            QaVerificationMode::SelfCheck,
            "case 7: mode cannot be spoofed"
        );

        // 8. Fail finding references nonexistent criterion -> cannot silently Pass
        let c8 = validate_qa_verdict(
            "v8",
            "ag",
            "/w",
            rev,
            &criteria,
            SubmittedQaVerdict {
                checks: vec![QaCheckResult {
                    criterion_id: "crit_1".into(),
                    status: QaVerdictStatus::Pass,
                    artifact_id: "art_pass".into(),
                    summary: "ok".into(),
                }],
                findings: vec![QaFinding {
                    severity: "blocking".into(),
                    criterion_id: "crit_ghost_99".into(),
                    file_path: None,
                    line: None,
                    message: "invented criterion".into(),
                    suggested_fix: None,
                }],
                claimed_mode: None,
                tool_calls_used: 1,
                elapsed_ms: 10,
                budget_exceeded_reason: None,
            },
            &reg_map,
            QaVerificationMode::DistinctFamily,
            None,
            None,
            None,
            None,
            budget.clone(),
            0.9,
            0.6,
        );
        assert_eq!(
            c8.status,
            QaVerdictStatus::Inconclusive,
            "case 8: invalid criterion rejected"
        );

        // 9. SelfCheck with recall < 0.60 downgrades to DeterministicOnly
        let c9 = validate_qa_verdict(
            "v9",
            "ag",
            "/w",
            rev,
            &criteria,
            SubmittedQaVerdict {
                checks: vec![QaCheckResult {
                    criterion_id: "crit_1".into(),
                    status: QaVerdictStatus::Pass,
                    artifact_id: "art_pass".into(),
                    summary: "ok".into(),
                }],
                findings: vec![],
                claimed_mode: Some("self_check".into()),
                tool_calls_used: 1,
                elapsed_ms: 10,
                budget_exceeded_reason: None,
            },
            &reg_map,
            QaVerificationMode::SelfCheck,
            None,
            None,
            None,
            None,
            budget.clone(),
            0.45,
            0.60,
        );
        assert_eq!(
            c9.authoritative_mode,
            QaVerificationMode::DeterministicOnly,
            "case 9: low self recall must downgrade to DeterministicOnly"
        );

        // 10. Over budget -> Inconclusive even on clean checks
        let c10 = validate_qa_verdict(
            "v10",
            "ag",
            "/w",
            rev,
            &criteria,
            SubmittedQaVerdict {
                checks: vec![QaCheckResult {
                    criterion_id: "crit_1".into(),
                    status: QaVerdictStatus::Pass,
                    artifact_id: "art_pass".into(),
                    summary: "ok".into(),
                }],
                findings: vec![],
                claimed_mode: None,
                tool_calls_used: 25,
                elapsed_ms: 100,
                budget_exceeded_reason: None,
            },
            &reg_map,
            QaVerificationMode::DistinctFamily,
            None,
            None,
            None,
            None,
            budget.clone(),
            0.9,
            0.6,
        );
        assert_eq!(
            c10.status,
            QaVerdictStatus::Inconclusive,
            "case 10: over budget must be Inconclusive"
        );

        // ---------------- 10 CLEAN CHANGES MUST ALL PASS (0% FALSE POSITIVE) ----------------
        for i in 0..10 {
            let clean_rev = format!("rev_clean_{i}");
            let art_id = format!("art_clean_{i}");
            let mut clean_map = HashMap::new();
            clean_map.insert(art_id.clone(), mk_artifact(&art_id, 0, &clean_rev));
            let clean_verdict = validate_qa_verdict(
                &format!("clean_{i}"),
                "ag_clean",
                "/w",
                &clean_rev,
                &criteria,
                SubmittedQaVerdict {
                    checks: vec![QaCheckResult {
                        criterion_id: "crit_1".into(),
                        status: QaVerdictStatus::Pass,
                        artifact_id: art_id,
                        summary: "`cargo test` -> rc=0".into(),
                    }],
                    findings: vec![],
                    claimed_mode: None,
                    tool_calls_used: 4,
                    elapsed_ms: 1200,
                    budget_exceeded_reason: None,
                },
                &clean_map,
                QaVerificationMode::DistinctFamily,
                Some(ProviderKind::ClaudeCode),
                Some(ProviderKind::Codex),
                None,
                None,
                budget.clone(),
                0.95,
                0.60,
            );
            assert_eq!(
                clean_verdict.status,
                QaVerdictStatus::Pass,
                "clean case {i} false positive"
            );
        }
    }

    #[tokio::test]
    async fn qa_verifier_executes_real_command_and_detects_stale_revision() {
        let dir =
            std::env::temp_dir().join(format!("orbit_qa_verifier_{}", Uuid::new_v4().simple()));
        std::fs::create_dir_all(&dir).expect("mkdir");
        std::fs::write(dir.join("lib.rs"), "pub fn ok() -> bool { true }\n").expect("write");

        let check_cmd = if cfg!(windows) {
            "echo qa-ok && dir /b lib.rs"
        } else {
            "echo qa-ok && ls lib.rs"
        };
        let (tx, _rx) = broadcast::channel(16);
        let mgr = QaVerifierManager::new(tx);
        let verdict = mgr
            .run_verification(
                "ag_qa_live",
                &dir,
                Some(vec![QaCheckCriterion {
                    id: "crit_echo".into(),
                    title: "Echo check".into(),
                    command_hint: Some(check_cmd.into()),
                    required: true,
                }]),
                QaBudget::default(),
                QaVerificationMode::DistinctFamily,
                Some(ProviderKind::ClaudeCode),
                Some(ProviderKind::Codex),
                None,
                None,
                Some("verify lib.rs"),
                0.90,
                0.60,
            )
            .await;

        assert_eq!(verdict.status, QaVerdictStatus::Pass);
        assert_eq!(
            verdict.authoritative_mode,
            QaVerificationMode::DistinctFamily
        );
        assert_eq!(verdict.artifacts.len(), 1);
        assert!(verdict.artifacts[0].stdout_excerpt.contains("qa-ok"));

        // Modifying workspace file invalidates prior Pass verdict to Stale on read.
        std::fs::write(dir.join("lib.rs"), "pub fn ok() -> bool { false }\n").expect("mutate");
        let after = mgr.get_verdict("ag_qa_live").await.expect("stored verdict");
        assert_eq!(after.status, QaVerdictStatus::Stale);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn self_check_calibration_fails_closed_when_uncalibrated_and_honors_threshold() {
        let dir = std::env::temp_dir().join(format!("orbit_qa_calib_{}", Uuid::new_v4().simple()));
        std::fs::create_dir_all(&dir).expect("mkdir");
        std::fs::write(dir.join("lib.rs"), "pub fn v() -> i32 { 1 }\n").expect("write");
        let (tx, _rx) = broadcast::channel(16);
        let mgr = QaVerifierManager::new(tx);

        let criteria = vec![QaCheckCriterion {
            id: "crit_echo".into(),
            title: "Check".into(),
            command_hint: Some("echo ok".into()),
            required: true,
        }];

        // Uncalibrated SelfCheck fails closed -> 0.0 < 0.60 -> DeterministicOnly.
        let uncal_score = mgr
            .observed_self_recall_score(Some(ProviderKind::Codex), Some("gpt-5.4"))
            .await;
        assert_eq!(uncal_score, 0.0);
        let v_uncal = mgr
            .run_verification(
                "ag_uncal",
                &dir,
                Some(criteria.clone()),
                QaBudget::default(),
                QaVerificationMode::SelfCheck,
                Some(ProviderKind::Codex),
                Some(ProviderKind::Codex),
                Some("gpt-5.4".into()),
                None,
                None,
                uncal_score,
                0.60,
            )
            .await;
        assert_eq!(
            v_uncal.authoritative_mode,
            QaVerificationMode::DeterministicOnly
        );

        // Calibrated >= 0.60 preserves SelfCheck; DistinctFamily is unaffected.
        mgr.record_self_recall_calibration("codex/gpt-5.4", 0.85)
            .await;
        let cal_score = mgr
            .observed_self_recall_score(Some(ProviderKind::Codex), Some("gpt-5.4"))
            .await;
        assert!((cal_score - 0.85).abs() < 1e-6);
        let v_cal = mgr
            .run_verification(
                "ag_cal",
                &dir,
                Some(criteria),
                QaBudget::default(),
                QaVerificationMode::SelfCheck,
                Some(ProviderKind::Codex),
                Some(ProviderKind::Codex),
                Some("gpt-5.4".into()),
                None,
                None,
                cal_score,
                0.60,
            )
            .await;
        assert_eq!(v_cal.authoritative_mode, QaVerificationMode::SelfCheck);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn qa_sandbox_kills_timed_out_child_and_bounds_large_output() {
        let dir = std::env::temp_dir().join(format!("orbit_qa_proc_{}", Uuid::new_v4().simple()));
        std::fs::create_dir_all(&dir).expect("mkdir");
        let (tx, _rx) = broadcast::channel(16);
        let mgr = QaVerifierManager::new(tx);

        // 1. Timeout kills `sleep 30` cleanly within ~2s without leaking/hanging.
        let started = Instant::now();
        let timeout_res = mgr
            .execute_registered_check(&dir, "sleep 30", "rev_1", 1)
            .await;
        assert!(timeout_res.is_err(), "sleep 30 must time out cleanly");
        assert!(
            started.elapsed() < Duration::from_secs(5),
            "timeout kill took too long: {:?}",
            started.elapsed()
        );

        // 2. Output > 128 KiB is drained without pipe deadlock and bounded to MAX_ARTIFACT_OUTPUT_CHARS.
        let big = mgr
            .execute_registered_check(
                &dir,
                "awk 'BEGIN { for (i=0; i<2048; i++) printf \"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\\n\" }'",
                "rev_1",
                10,
            )
            .await
            .expect("bounded large output");
        assert_eq!(big.exit_code, 0);
        assert_eq!(
            big.stdout_excerpt.chars().count(),
            MAX_ARTIFACT_OUTPUT_CHARS
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn compute_workspace_revision_detects_git_subdirs_untracked_and_nongit_same_length_edits() {
        let base = std::env::temp_dir().join(format!("orbit_qa_rev_{}", Uuid::new_v4().simple()));
        let repo = base.join("repo");
        let sub = repo.join("crates/app");
        std::fs::create_dir_all(&sub).expect("mkdir repo sub");
        for args in [
            vec!["init", "-b", "main"],
            vec!["config", "user.email", "qa@orbit.local"],
            vec!["config", "user.name", "Orbit QA"],
        ] {
            assert!(
                std::process::Command::new("git")
                    .args(&args)
                    .current_dir(&repo)
                    .output()
                    .expect("git")
                    .status
                    .success()
            );
        }
        std::fs::write(sub.join("lib.rs"), "pub fn x() -> bool { true }\n").expect("write tracked");
        for args in [vec!["add", "."], vec!["commit", "-m", "init"]] {
            assert!(
                std::process::Command::new("git")
                    .args(&args)
                    .current_dir(&repo)
                    .output()
                    .expect("git")
                    .status
                    .success()
            );
        }

        // Subdirectory cwd detects same-length tracked edit.
        let rev0 = compute_workspace_revision(&sub);
        std::fs::write(sub.join("lib.rs"), "pub fn x() -> bool { fals }\n").expect("flip tracked");
        let rev1 = compute_workspace_revision(&sub);
        assert_ne!(rev0, rev1, "git subdirectory must detect tracked edit");

        // Subdirectory cwd detects same-length untracked file edit.
        let untracked = repo.join("notes.txt");
        std::fs::write(&untracked, "alpha").expect("write untracked");
        let rev2 = compute_workspace_revision(&sub);
        std::fs::write(&untracked, "omega").expect("same-length edit untracked");
        let rev3 = compute_workspace_revision(&sub);
        assert_ne!(
            rev2, rev3,
            "git subdirectory must detect same-length untracked content change"
        );

        // Non-git nested subdirectory & same-length byte flip.
        let nongit = base.join("nongit");
        let nested = nongit.join("src/nested");
        std::fs::create_dir_all(&nested).expect("mkdir nongit");
        std::fs::write(nested.join("mod.rs"), "true").expect("write nongit");
        let ng0 = compute_workspace_revision(&nongit);
        std::fs::write(nested.join("mod.rs"), "fals").expect("same-length edit nongit");
        let ng1 = compute_workspace_revision(&nongit);
        assert_ne!(
            ng0, ng1,
            "non-git workspace must detect nested same-length file byte flip"
        );

        let _ = std::fs::remove_dir_all(&base);
    }
}
