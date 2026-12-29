//! Workspace summaries, git working-tree & mutation DTOs, PTY terminal summaries,
//! file conflicts, code symbols, project memory, sandbox, audit, rewind, FIM, and PR patrol types.

use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::{
    GitRebaseActionResult, GitResolveConflictResult, GitStashMutationResult, NestedGitRepo,
    WorkspaceSetupStatus,
};

/// Workspace record (either a direct local checkout, isolated git worktree, or multi-agent Mission Workspace).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WorkspaceSummary {
    pub workspace_id: String,
    pub title: String,
    pub cwd: String,
    pub git_branch: Option<String>,
    pub is_worktree: bool,
    pub updated_at: DateTime<Utc>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_cwd: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub base_ref: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent_workspace_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub archived_at: Option<DateTime<Utc>>,
    #[serde(default)]
    pub background: bool,
    #[serde(default)]
    pub setup_status: WorkspaceSetupStatus,
    /// Optional concise one-line mission goal for a collaborative Mission Workspace.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mission_goal: Option<String>,
    /// Logical project root path (allows peers in separate worktrees or nested repos to share one Mission Workspace).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub project_root: Option<String>,
    /// Monotonic revision counter for the workspace's Shared Blackboard (`BOARD.md`).
    #[serde(default)]
    pub board_revision: u64,
    /// Whether the user explicitly renamed this workspace (prevents auto-title overwrites).
    #[serde(default)]
    pub title_locked: bool,
    /// Whether this workspace has absorbed auto-clustered sessions.
    #[serde(default)]
    pub auto_clustered: bool,
    /// `true` for explicit/curated Mission Workspaces; `false` for unfiled inbox containers.
    #[serde(default)]
    pub is_curated: bool,
}

/// Auto-discovered local project / Git repository choice for zero-typing UI selection.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DiscoveredProject {
    pub path: String,
    pub name: String,
    pub git_branch: Option<String>,
    pub is_git_repo: bool,
    pub last_modified_unix: i64,
    #[serde(default)]
    pub nested_git_repos: Vec<NestedGitRepo>,
}

/// Directory entry for interactive remote/local folder browsing (`+ Add project folder`).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DirectoryEntry {
    pub name: String,
    pub path: String,
    pub is_git_repo: bool,
}

/// Git file entry status for mobile working-tree review.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GitFileEntry {
    pub path: String,
    pub status: String,
    pub staged: bool,
    pub untracked: bool,
}

/// Git checkout snapshot for a workspace directory.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GitStatusSnapshot {
    pub cwd: String,
    pub is_git_repo: bool,
    pub branch: Option<String>,
    pub upstream: Option<String>,
    pub ahead: u32,
    pub behind: u32,
    pub files: Vec<GitFileEntry>,
    #[serde(default)]
    pub nested_git_repos: Vec<NestedGitRepo>,
    /// Repository-root-relative subdirectory prefix for `cwd` (empty string `""` at repo root,
    /// e.g. `"pkg"` inside `<repo>/pkg`). `None` only for non-git directories or legacy daemons.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub repo_prefix: Option<String>,
    /// Canonicalized host-side Git working-tree root (resolving directory symlinks).
    /// `None` only for non-git directories or legacy daemons.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub repo_root: Option<String>,
}

/// Result payload returned after committing staged changes in a Git repository.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GitCommitResult {
    pub commit_sha: String,
    pub short_sha: String,
    pub summary: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub branch: Option<String>,
}

/// Result payload returned after pushing commits to a Git remote.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GitPushResult {
    pub remote: String,
    pub branch: String,
    pub output: String,
}

/// Result payload returned after creating a Pull Request via GitHub CLI (`gh pr create`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GitCreatePrResult {
    pub url: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub number: Option<u64>,
    pub title: String,
}

/// Typed outcome returned by `WireMessage::GitMutationResult`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum GitMutationOutcome {
    FilesStaged {
        paths: Vec<String>,
        all: bool,
    },
    FilesUnstaged {
        paths: Vec<String>,
        all: bool,
    },
    HunkApplied {
        reverse: bool,
        cached: bool,
    },
    FilesDiscarded {
        paths: Vec<String>,
        include_untracked: bool,
    },
    Committed(GitCommitResult),
    Pushed(GitPushResult),
    PrCreated(GitCreatePrResult),
    StashMutated(GitStashMutationResult),
    RebaseAction(GitRebaseActionResult),
    ConflictResolved(GitResolveConflictResult),
}

/// Active detached PTY terminal summary.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TerminalSummary {
    pub terminal_id: String,
    pub cwd: String,
    pub title: String,
    pub cols: u16,
    pub rows: u16,
    pub created_at: DateTime<Utc>,
}

/// Optimistic concurrency conflict returned when saving a workspace file whose on-disk
/// SHA-256 `etag` changed since it was loaded.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorkspaceFileConflict {
    pub current_etag: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub current_content: Option<String>,
    pub current_size_bytes: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub current_mtime_unix_ms: Option<i64>,
}

/// Indexed workspace code symbol entry for `@symbol` fuzzy citation (pure-Rust fast index + optional LSP enrichment).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorkspaceSymbolEntry {
    pub name: String,
    pub kind: String,
    pub path: String,
    pub start_line: u32,
    pub end_line: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub signature: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub container: Option<String>,
    pub language: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MemoryStatus {
    Hypothesis,
    Confirmed,
    NeedsRevalidation,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MemoryCategory {
    Architecture,
    Convention,
    Debugging,
    Workflow,
    Decision,
    Preference,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ProjectMemoryItem {
    pub id: String,
    pub workspace_root: String,
    pub title: String,
    pub content: String,
    pub category: MemoryCategory,
    pub status: MemoryStatus,
    pub confidence: f32,
    #[serde(default)]
    pub file_paths: Vec<String>,
    #[serde(default)]
    pub tags: Vec<String>,
    pub source_provider: Option<String>,
    pub source_agent_id: Option<String>,
    pub source_path: Option<String>,
    pub access_count: u64,
    pub created_at_ms: i64,
    pub updated_at_ms: i64,
    pub last_accessed_ms: i64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ProjectMemorySearchHit {
    pub item: ProjectMemoryItem,
    pub score: f64,
    pub fts_rank: Option<usize>,
    pub vector_rank: Option<usize>,
}

#[derive(Debug, Default, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MemoryEmbeddingProvider {
    #[default]
    BuiltinHash,
    OpenAiCompatible,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct MemoryEmbeddingConfig {
    pub provider: MemoryEmbeddingProvider,
    pub endpoint_url: Option<String>,
    pub model: Option<String>,
    pub api_key_env: Option<String>,
    pub auto_inject_budget_tokens: u32,
}

impl Default for MemoryEmbeddingConfig {
    fn default() -> Self {
        Self {
            provider: MemoryEmbeddingProvider::BuiltinHash,
            endpoint_url: None,
            model: None,
            api_key_env: None,
            auto_inject_budget_tokens: 1200,
        }
    }
}

#[derive(Debug, Copy, Clone, Default, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SandboxMode {
    Off,
    #[default]
    WorkspaceWrite,
    StrictReadOnly,
}

pub const SANDBOX_CREDENTIAL_PATHS: &[&str] = &[
    "~/.ssh",
    "~/.aws",
    "~/.gnupg",
    "~/.kube",
    "~/.orbit/pairing-secret",
    "~/.orbit/daemon.json",
    "~/.orbit/config.json",
    "~/.orbit/host-keypair.json",
    "~/.orbit/run",
    "~/.orbit/shims",
];

#[derive(Debug, Clone, Eq, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct SandboxPolicy {
    pub mode: SandboxMode,
    pub writable_roots: Vec<String>,
    /// Additional exclusions. Platform wrappers always add the host credential paths.
    pub denied_read_paths: Vec<String>,
    pub allow_network: bool,
    pub allowed_domains: Vec<String>,
    pub denied_domains: Vec<String>,
}

impl Default for SandboxPolicy {
    fn default() -> Self {
        Self {
            mode: SandboxMode::WorkspaceWrite,
            writable_roots: Vec::new(),
            denied_read_paths: SANDBOX_CREDENTIAL_PATHS
                .iter()
                .map(|p| (*p).into())
                .collect(),
            allow_network: false,
            allowed_domains: Vec::new(),
            denied_domains: Vec::new(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AuditChainVerification {
    pub verified_entries: u64,
    pub broken_seq: Option<u64>,
    pub signed_checkpoints: u64,
}

#[derive(Debug, Clone, Default, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MigrationConflict {
    #[default]
    Skip,
    Overwrite,
    Rename,
}

/// Strategy available on the daemon for restoring workspace files during a turn rewind.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RewindCheckpointKind {
    GitTree,
    RecordedDiffs,
    #[default]
    None,
}

/// Per-file preview entry computed prior to rewinding workspace files.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RewindPreviewFile {
    /// Workspace-relative file path (normalized forward slashes, guaranteed traversal-free).
    pub path: String,
    /// Action rewinding will perform: `"modify"`, `"delete"`, `"restore"`.
    pub action: String,
    #[serde(default)]
    pub additions: u32,
    #[serde(default)]
    pub deletions: u32,
    /// Reverse unified diff from current disk state back to the pre-turn checkpoint.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub reverse_unified_diff: String,
    /// True when external edits were detected on disk relative to the agent's recorded changes.
    #[serde(default)]
    pub has_external_conflict: bool,
}

/// Safety advisory metadata returned alongside `RewindPreviewResult` so clients can warn when
/// Mission Workspace peers share a non-worktree directory, shell commands ran in the rewound
/// turns, or active child subagents will be stopped on rewind.
#[derive(Debug, Default, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RewindSafetyWarnings {
    /// Active sibling/peer agents sharing the exact same `cwd` (risk of clobbering concurrent edits).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub shared_cwd_peer_handles: Vec<String>,
    /// Number of shell tool executions in the rewound range whose external side effects are not reverted.
    #[serde(default)]
    pub shell_command_count: u32,
    /// Number of live child subagents spawned in the rewound range that will be stopped on rewind.
    #[serde(default)]
    pub active_child_subagent_count: u32,
}

impl RewindSafetyWarnings {
    pub fn is_empty(&self) -> bool {
        self.shared_cwd_peer_handles.is_empty()
            && self.shell_command_count == 0
            && self.active_child_subagent_count == 0
    }
}

/// Host-scoped inline completion policy. Subtle and eager scheduling belong to the editor.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum FimMode {
    #[default]
    Off,
    Subtle,
    Eager,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct FimConfig {
    pub mode: FimMode,
    pub endpoint_url: Option<String>,
    pub model: Option<String>,
    pub api_key_env: Option<String>,
    pub max_tokens: u32,
    pub timeout_ms: u64,
    pub allow_fast_cli_fallback: bool,
}

impl Default for FimConfig {
    fn default() -> Self {
        Self {
            mode: FimMode::Off,
            endpoint_url: None,
            model: None,
            api_key_env: None,
            max_tokens: 128,
            timeout_ms: 1800,
            allow_fast_cli_fallback: false,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct InlineEditInput {
    pub cwd: String,
    pub file_path: String,
    pub language: Option<String>,
    pub prefix: String,
    pub suffix: String,
    pub cursor_line: u32,
    pub cursor_col: u32,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct InlineEditResult {
    pub request_id: Uuid,
    pub completion: String,
    pub latency_ms: u64,
    pub source: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
pub enum PrPatrolSeverity {
    P0,
    P1,
    P2,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PrPatrolCategory {
    Security,
    Correctness,
    Concurrency,
    Performance,
    Maintainability,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PrPatrolFinding {
    pub id: String,
    pub severity: PrPatrolSeverity,
    pub category: PrPatrolCategory,
    pub file_path: String,
    pub start_line: u32,
    pub end_line: u32,
    pub title: String,
    pub summary: String,
    pub evidence: String,
    pub suggested_fix: String,
    pub verified_by_stage2: bool,
    pub confidence: f32,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PrPatrolReport {
    pub repo_root: String,
    pub base_ref: String,
    pub head_ref: String,
    pub pr_number: Option<u64>,
    pub files_reviewed: u32,
    pub candidates_found: u32,
    pub findings: Vec<PrPatrolFinding>,
    pub dropped_false_positives: u32,
    pub summary: String,
    pub duration_ms: u64,
}
