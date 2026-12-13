import { WorkspaceDto } from './OrbitCommonDto';
import { DiffFileDto, HighlightedLineDto, RichBlockDto } from './OrbitRichContentDto';

export interface TerminalSummaryDto {
  terminal_id: string;
  cwd: string;
  title: string;
  cols: number;
  rows: number;
  created_at: string;
}

export interface WorkspaceBoardSnapshotDto {
  workspace_id: string;
  content: string;
  revision: number;
  updated_by?: string | null;
  updated_at: string;
  board_path?: string | null;
}

export interface WorkspaceEventRecordDto {
  seq: number;
  workspace_id: string;
  agent_id?: string | null;
  agent_handle?: string | null;
  kind: string;
  summary: string;
  file_path?: string | null;
  created_at: string;
}

export interface SpawnWorkspacePeerRequestDto {
  host_id: string;
  workspace_id: string;
  cwd: string;
  provider: string;
  model: string | null;
  effort: string | null;
  mode: string;
  initial_prompt: string;
  handle: string | null;
}

export interface WorkspaceScriptInfoDto {
  workspace_id: string;
  name: string;
  command: string;
  kind: string;
  status: string;
  terminal_id?: string | null;
  port?: number | null;
  proxy_url?: string | null;
  last_error?: string | null;
}

export interface NestedGitRepoDto {
  path: string;
  relative_path: string;
  name: string;
  git_branch?: string | null;
}

export interface GitReposInspectionDto {
  path: string;
  is_git_repo: boolean;
  git_branch?: string | null;
  nested_git_repos: NestedGitRepoDto[];
}

export interface WorkspaceOrganizeEventDto {
  request_id?: string | null;
  project_root: string;
  phase: string;
  message: string;
  created_workspaces: number;
  grouped_agents: number;
  summarized_agents: number;
}

export interface WorkspaceFileViewDto {
  host_id: string;
  cwd: string;
  path: string;
  resolved_path: string;
  language: string;
  content_kind: string;
  mime_type: string | null;
  content: string;
  size_bytes: number;
  truncated: boolean;
  etag?: string | null;
  mtime_unix_ms?: number | null;
  writable?: boolean;
  line_ending?: string | null;
  offset_bytes?: number;
  next_offset_bytes?: number;
  etag_mismatch?: boolean;
  highlight_truncated?: boolean;
  highlighted_lines: HighlightedLineDto[];
  markdown_blocks: RichBlockDto[];
}

export interface ReadWorkspaceFileRequestDto {
  host_id: string;
  cwd: string;
  path: string;
  offset_bytes?: number | null;
  max_bytes?: number | null;
  expected_etag?: string | null;
}

export interface UpdateWorkspaceBoardCasRequestDto {
  host_id: string;
  workspace_id: string;
  content: string;
  section?: string | null;
  updated_by?: string | null;
  expected_revision?: number | null;
}

export interface WorkspaceBoardCasResultDto {
  ok: boolean;
  conflict: boolean;
  board: WorkspaceBoardSnapshotDto;
}

export interface OrbitWorkspaceBoardDraft {
  content: string;
  baseRevision: number;
}

export interface OrbitTerminalSlotViewState {
  screen: TerminalScreenDto | null;
  revision: number;
  lastRequestedRevision: number;
  lineInput: string;
  rawMode: boolean;
  ctrlSticky: boolean;
  altSticky: boolean;
}

export interface OrbitHandoffGuardState {
  hasConflicts: boolean;
  hasHardBlocker: boolean;
  hasUntrackedConflict: boolean;
  canOfferThreeWay: boolean;
  canExecute: boolean;
}

export interface WorkspaceFileConflictDto {
  current_etag: string;
  current_content?: string | null;
  current_size_bytes: number;
  current_mtime_unix_ms?: number | null;
}

export interface WorkspaceFileWriteResultDto {
  host_id: string;
  cwd: string;
  path: string;
  etag: string;
  size_bytes: number;
  mtime_unix_ms?: number | null;
  conflict?: WorkspaceFileConflictDto | null;
}

export function isWorkspaceFileEditable(view: WorkspaceFileViewDto | null): boolean {
  if (view === null) {
    return false;
  }
  return view.content_kind === 'text' && !view.truncated && view.writable === true;
}

export interface RenderDiagramRequestDto {
  kind: string; // 'mermaid' | 'svg' | 'graphviz'
  source: string;
  theme: string; // 'light' | 'dark'
}

export interface RenderDiagramViewDto {
  kind: string;
  theme: string;
  svg: string | null;
  width: number;
  height: number;
  error: string | null;
  diagram_type_label: string | null;
}

export interface GitFileEntryDto {
  path: string;
  status: string;
  staged: boolean;
  untracked: boolean;
}

export interface GitStatusSnapshotDto {
  cwd: string;
  is_git_repo: boolean;
  branch: string | null;
  upstream: string | null;
  ahead: number;
  behind: number;
  files: GitFileEntryDto[];
  repo_prefix?: string | null;
  repo_root?: string | null;
}

export interface GitReviewDto {
  revision: number;
  host_id: string;
  cwd: string;
  status: GitStatusSnapshotDto | null;
  selected_path: string | null;
  staged: boolean;
  diff_revision: number;
  diff_in_flight?: boolean;
  status_revision?: number;
  status_identity_epoch?: number;
  status_reverify_pending?: boolean;
  cwd_identity_epoch?: number;
  last_diff_error_revision?: number;
  last_diff_error_status_revision?: number;
  raw_diff: string;
  diff_files: DiffFileDto[];
}

export interface TerminalSpanDto {
  text: string;
  fg_hex: string;
  bg_hex: string | null;
  bold: boolean;
  underline: boolean;
  inverse: boolean;
}

export interface TerminalRowDto {
  row_index: number;
  spans: TerminalSpanDto[];
}

export interface TerminalScreenDto {
  cols: number;
  rows: number;
  cursor_row: number;
  cursor_col: number;
  rows_data: TerminalRowDto[];
  scrollback_lines?: string[];
}

export interface TerminalScreenDeltaDto {
  revision: number;
  slot: number;
  reset: boolean;
  cols: number;
  rows: number;
  cursor_row: number;
  cursor_col: number;
  changed_rows: TerminalRowDto[];
  scrollback_lines?: string[];
}

export interface OrbitTerminalDeltaApplyResult {
  screen: TerminalScreenDto;
  revision: number;
  updatedRowCount: number;
}

export interface GitPushRequestDto {
  host_id: string;
  cwd: string;
  remote?: string | null;
  branch?: string | null;
  set_upstream: boolean;
}

export interface GitPushResultDto {
  remote: string;
  branch: string;
  output: string;
}

export interface GitDiscardFilesRequestDto {
  host_id: string;
  cwd: string;
  paths: string[];
  include_untracked: boolean;
}

export interface HighlightWorkspaceCodeRequestDto {
  language: string;
  code: string;
  max_lines?: number;
  plain_line_numbers?: number[];
}

export interface CreateWorkspaceV2RequestDto {
  host_id: string;
  source_cwd: string;
  title?: string | null;
  isolation?: string | null;
  worktree_mode?: string | null;
  worktree_branch?: string | null;
  base_ref?: string | null;
  pr_number?: number | null;
}

export interface HandoffFileChangeDto {
  path: string;
  status: string;
  insertions: number;
  deletions: number;
  is_untracked?: boolean;
  has_conflict?: boolean;
}

export interface WorktreeHandoffPreviewDto {
  direction: string;
  source_cwd: string;
  target_cwd: string;
  source_branch?: string | null;
  target_branch?: string | null;
  commit_count: number;
  files: HandoffFileChangeDto[];
  total_insertions: number;
  total_deletions: number;
  target_dirty: boolean;
  conflicts: string[];
  can_apply_cleanly: boolean;
  warning?: string | null;
}

export interface WorktreeHandoffOutcomeDto {
  direction: string;
  mode: string;
  applied_files: number;
  backup_ref?: string | null;
  target_workspace?: WorkspaceDto | null;
  target_cwd: string;
  had_conflicts: boolean;
  conflict_files: string[];
  summary: string;
}

export interface PreviewWorktreeHandoffRequestDto {
  host_id: string;
  workspace_id: string;
  source_agent_id?: string | null;
  direction: string;
  target_workspace_id?: string | null;
  include_committed: boolean;
}

export interface ExecuteWorktreeHandoffRequestDto {
  host_id: string;
  workspace_id: string;
  source_agent_id?: string | null;
  direction: string;
  mode: string;
  target_workspace_id?: string | null;
  include_committed: boolean;
  branch?: string | null;
  allow_three_way_conflicts: boolean;
}

export interface WriteWorkspaceFileRequestDto {
  host_id: string;
  cwd: string;
  path: string;
  content: string;
  expected_etag: string | null;
  force: boolean;
}

export interface CreateWorkspaceEntryRequestDto {
  host_id: string;
  cwd: string;
  path: string;
  is_dir: boolean;
  initial_content: string | null;
}

export interface RenameWorkspaceEntryRequestDto {
  host_id: string;
  cwd: string;
  old_path: string;
  new_path: string;
}

export interface DeleteWorkspaceEntryRequestDto {
  host_id: string;
  cwd: string;
  path: string;
}

export interface GitCommitResultDto {
  commit_sha: string;
  short_sha: string;
  summary: string;
  branch?: string | null;
}

export interface GitGeneratedCommitMessageDto {
  message?: string;
  subject?: string;
  body?: string | null;
}

export interface GitPrCheckItemDto {
  name: string;
  status: string;
  conclusion?: string | null;
}

export interface GitPrStatusDto {
  availability: string;
  reason?: string | null;
  number?: number | null;
  title?: string | null;
  url?: string | null;
  state?: string | null;
  is_draft?: boolean;
  head_ref?: string | null;
  base_ref?: string | null;
  passing_checks?: number;
  failing_checks?: number;
  checks?: GitPrCheckItemDto[];
}

export interface GitCreatePrResultDto {
  url: string;
  number?: number | null;
  title: string;
}

export interface GitStashEntryDto {
  stash_ref: string;
  oid?: string | null;
  message: string;
  branch?: string | null;
}

export interface GitConflictEntryDto {
  path: string;
  sha256?: string | null;
  block_count?: number;
}

export interface GitRebaseStatusDto {
  in_progress: boolean;
  current_step?: number | null;
  total_steps?: number | null;
  onto_ref?: string | null;
}

/**
 * Result of strictly validating and merging a chunked continuation into an existing
 * `WorkspaceFileViewDto` (R2-P0-C).
 * Any non-text chunk (binary tail), ETag mismatch, zero/backward byte progress, or offset
 * discontinuity locks the file read-only (`truncated: true`, `writable: false`) so editing
 * can NEVER unlock on a partial/binary file and truncate source bytes on disk.
 */
export interface OrbitFileChunkMergeResult {
  ok: boolean;
  etagMismatch: boolean;
  binaryTail: boolean;
  readOnlyLocked: boolean;
  mergedView: WorkspaceFileViewDto;
  nextLoadedRawBytes: number;
}

/**
 * Result of pre-clipping oversized source strings on safe UTF-16 surrogate boundaries BEFORE
 * JSON serialization across N-API (R2-P1-3), keeping 16 MiB single-line sync highlight `< 5 ms`.
 */
export interface OrbitSyncHighlightClipResult {
  clippedCode: string;
  preTruncated: boolean;
  totalLines: number;
  totalLinesExact: boolean;
  plainLineNumbers: number[];
}
