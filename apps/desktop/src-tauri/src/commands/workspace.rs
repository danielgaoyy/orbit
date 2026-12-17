//! Workspace lifecycle, files, boards, dev scripts, worktree handoff, instructions, path rules, memory, LSP, and FIM commands.

use std::path::PathBuf;

use base64::Engine as _;
use orbit_client_core::app_core::WorkspaceFileView;
use orbit_client_core::contract::{
    CreateWorkspaceEntryRequest, DeletePathRuleRequest, DeleteWorkspaceEntryRequest,
    ExecuteWorktreeHandoffRequest, InstructionFileContentView, InstructionFileSavedView,
    InstructionFilesSnapshotView, ListInstructionFilesRequest, MatchPathRulesRequest,
    MatchedPathRulesView, MediaUrlView, PathRulesSnapshotView, PreviewWorktreeHandoffRequest,
    ReadInstructionFileRequest, RenameWorkspaceEntryRequest, SaveInstructionFileRequest,
    SearchWorkspaceSymbolsRequest, SpawnWorkspacePeerRequest, UpsertPathRuleRequest,
    UpsertProjectMemoryRequest, WorkspaceEntryMutationResultView, WorkspaceFileWriteResultView,
    WorkspaceSymbolsView, WriteWorkspaceFileRequest,
};
use orbit_client_core::desktop_ops::list_local_workspace_files;
use orbit_client_core::export::write_file_atomically;
use orbit_client_core::render::{HighlightedLineView, highlight_code_lines_capped};
use orbit_protocol::{
    FimConfig, InlineEditInput, InlineEditResult, LspCodeAction, LspCompletionItem, LspDiagnostic,
    LspHoverInfo, LspLocation, LspReferenceLocation, LspServerStatus, LspWorkspaceEdit,
    LspWorkspaceEditResult, MemoryCategory, MemoryStatus, ProjectMemoryItem,
    ProjectMemorySearchHit, RuleScope, RuleTriggerMode, WorkspaceIsolation, WorktreeHandoffOutcome,
    WorktreeHandoffPreview,
};

use crate::commands::{
    core_async, core_blocking, core_blocking_try, core_passthrough, run_blocking,
};

core_passthrough! {
    list_directory(host_id: String, path: Option<String>) => |c| c.list_directory(&host_id, path);
    fetch_workspace_board(host_id: String, workspace_id: String)
        => |c| c.fetch_workspace_board(&host_id, &workspace_id);
    update_workspace_board(
        host_id: String,
        workspace_id: String,
        content: String,
        section: Option<String>,
        updated_by: Option<String>
    ) => |c| c.update_workspace_board(&host_id, &workspace_id, content, section, updated_by);
    fetch_workspace_events(host_id: String, workspace_id: String, limit: Option<u32>)
        => |c| c.fetch_workspace_events(&host_id, &workspace_id, limit);
    update_workspace_goal(host_id: String, workspace_id: String, goal: String)
        => |c| c.update_workspace_goal(&host_id, &workspace_id, goal);
    reset_workspace_board(
        host_id: String,
        workspace_id: String,
        new_goal: Option<String>,
        keep_notes: Option<String>
    ) => |c| c.reset_workspace_board(&host_id, &workspace_id, new_goal, keep_notes);
    resolve_workspace_conflict(
        host_id: String,
        workspace_id: String,
        file_path: Option<String>,
        resolution: Option<String>
    ) => |c| c.resolve_workspace_conflict(&host_id, &workspace_id, file_path, resolution);
    move_agent_to_workspace_v2(
        host_id: String,
        agent_id: String,
        target_workspace_id: Option<String>,
        new_workspace_title: Option<String>,
        make_unclassified: bool
    ) => |c| c.move_agent_to_workspace_v2(&host_id, &agent_id, target_workspace_id, new_workspace_title, make_unclassified);
    organize_project_workspaces(
        host_id: String,
        project_root: String,
        agent_ids: Vec<String>,
        auto_apply: bool
    ) => |c| c.organize_project_workspaces(&host_id, &project_root, agent_ids, auto_apply);
    merge_workspaces(host_id: String, source_workspace_id: String, target_workspace_id: String)
        => |c| c.merge_workspaces(&host_id, &source_workspace_id, &target_workspace_id);
    dismiss_cluster_suggestion(host_id: String, agent_id: String)
        => |c| c.dismiss_cluster_suggestion(&host_id, &agent_id);
    spawn_workspace_peer(req: SpawnWorkspacePeerRequest) -> String
        => |c| c.spawn_workspace_peer(req);
    create_mission_workspace(
        host_id: String,
        source_cwd: String,
        title: String,
        mission_goal: Option<String>,
        isolation: WorkspaceIsolation,
        worktree_branch: Option<String>,
        base_ref: Option<String>
    ) => |c| c.create_mission_workspace(&host_id, &source_cwd, title, mission_goal, isolation, worktree_branch, base_ref);
    rename_workspace(host_id: String, workspace_id: String, title: String)
        => |c| c.rename_workspace(&host_id, &workspace_id, &title);
    list_workspace_scripts(host_id: String, workspace_id: String)
        => |c| c.list_workspace_scripts(&host_id, &workspace_id);
    start_workspace_script(host_id: String, workspace_id: String, script_name: String)
        => |c| c.start_workspace_script(&host_id, &workspace_id, &script_name);
    stop_workspace_script(host_id: String, workspace_id: String, script_name: String)
        => |c| c.stop_workspace_script(&host_id, &workspace_id, &script_name);
}

core_blocking! {
    get_workspace_files(host_id: String, cwd: String, force: Option<bool>) -> Vec<String> => |c| {
        if !force.unwrap_or(false) {
            let cached = c.workspace_files(&host_id, &cwd);
            if !cached.is_empty() {
                return cached;
            }
        }
        c.fetch_workspace_files(&host_id, &cwd);
        if c.is_local_host(&host_id) {
            list_local_workspace_files(&cwd, 10_000).unwrap_or_default()
        } else {
            c.workspace_files(&host_id, &cwd)
        }
    };
}

core_blocking_try! {
    resolve_media_url(host_id: String, cwd: String, path: String) -> MediaUrlView
        => |c| c.resolve_media_url(&host_id, &cwd, &path);
}

/// Maximum payload size accepted by `save_local_file` for client-generated or `blob:` saves.
const MAX_INLINE_SAVE_BYTES: usize = 128 * 1024 * 1024;

/// Open the native OS "Save As" dialog anchored to `window` (in-process macOS `NSSavePanel` sheet,
/// Windows `SaveFileDialog`, or Linux `zenity`/`kdialog`), defaulting to the user's local Downloads
/// directory when `initial_dir` is absent or does not exist locally.
pub(crate) async fn pick_save_path_for_window(
    window: &tauri::WebviewWindow,
    default_filename: &str,
    extension: &str,
    initial_dir: Option<&str>,
    dialog_title: &str,
) -> Result<Option<String>, String> {
    #[cfg(target_os = "macos")]
    {
        let inputs = orbit_client_core::desktop_ops::prepare_save_dialog_inputs(
            default_filename,
            extension,
            initial_dir,
            dialog_title,
        );
        let mut dialog = rfd::AsyncFileDialog::new()
            .set_parent(window)
            .set_title(&inputs.dialog_title)
            .set_file_name(&inputs.default_filename);
        if let Some(dir) = inputs.start_dir {
            dialog = dialog.set_directory(dir);
        }
        Ok(dialog
            .save_file()
            .await
            .map(|handle| handle.path().to_string_lossy().into_owned()))
    }

    #[cfg(not(target_os = "macos"))]
    {
        let _ = window;
        let name = default_filename.to_string();
        let ext = extension.to_string();
        let dir = initial_dir.map(str::to_string);
        let title = dialog_title.to_string();
        crate::commands::run_blocking_try("save_file_dialog", move || {
            orbit_client_core::desktop_ops::pick_local_save_file_with_title(
                &name,
                &ext,
                dir.as_deref(),
                &title,
            )
        })
        .await
    }
}

fn decode_inline_save_bytes(
    content: Option<String>,
    content_base64: Option<String>,
) -> Result<Vec<u8>, String> {
    match (content, content_base64) {
        (Some(text), None) => {
            if text.len() > MAX_INLINE_SAVE_BYTES {
                return Err("File content exceeds 128 MiB save limit".to_string());
            }
            Ok(text.into_bytes())
        }
        (None, Some(b64)) => {
            let trimmed = b64.trim();
            let max_b64_len = (MAX_INLINE_SAVE_BYTES / 3 + 2) * 4;
            if trimmed.len() > max_b64_len {
                return Err("File content exceeds 128 MiB save limit".to_string());
            }
            let bytes = base64::engine::general_purpose::STANDARD
                .decode(trimmed)
                .map_err(|e| format!("Invalid base64 file content: {e}"))?;
            if bytes.len() > MAX_INLINE_SAVE_BYTES {
                return Err("File content exceeds 128 MiB save limit".to_string());
            }
            Ok(bytes)
        }
        (None, None) => Err("File content cannot be empty".to_string()),
        (Some(_), Some(_)) => {
            Err("Provide either `content` or `content_base64`, not both".to_string())
        }
    }
}

#[tauri::command]
pub async fn save_media_file(
    window: tauri::WebviewWindow,
    state: tauri::State<'_, crate::DesktopAppState>,
    host_id: Option<String>,
    cwd: Option<String>,
    path: String,
    suggested_filename: Option<String>,
    initial_dir: Option<String>,
) -> Result<Option<String>, String> {
    let normalized = orbit_protocol::media::normalize_media_path_input(&path);
    let clean_path = normalized.trim().to_string();
    if clean_path.is_empty() {
        return Err("File path cannot be empty".to_string());
    }
    let fallback_name = clean_path
        .split('#')
        .next()
        .unwrap_or(&clean_path)
        .split('?')
        .next()
        .unwrap_or(&clean_path)
        .rsplit(['/', '\\'])
        .next()
        .filter(|s| !s.is_empty())
        .unwrap_or("download")
        .to_string();
    let effective_name = suggested_filename
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or(fallback_name);

    let chosen = pick_save_path_for_window(
        &window,
        &effective_name,
        "",
        initial_dir.as_deref(),
        "Save File",
    )
    .await?;

    let Some(target) = chosen else {
        return Ok(None);
    };
    let dest_path = PathBuf::from(&target);
    state
        .core
        .download_media_to_local_path_async(
            host_id.as_deref().unwrap_or(""),
            cwd.as_deref().unwrap_or(""),
            &clean_path,
            &dest_path,
        )
        .await?;
    Ok(Some(target))
}

/// Prompt with the native OS "Save As" dialog and atomically write in-memory text or binary bytes
/// (diagrams, artifacts, security/diagnostic exports, `blob:` images) to the current local machine.
#[tauri::command]
pub async fn save_local_file(
    window: tauri::WebviewWindow,
    suggested_filename: String,
    content: Option<String>,
    content_base64: Option<String>,
    initial_dir: Option<String>,
    dialog_title: Option<String>,
) -> Result<Option<String>, String> {
    let bytes = decode_inline_save_bytes(content, content_base64)?;
    let title = dialog_title
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("Save File");
    let chosen = pick_save_path_for_window(
        &window,
        &suggested_filename,
        "",
        initial_dir.as_deref(),
        title,
    )
    .await?;

    let Some(target) = chosen else {
        return Ok(None);
    };
    let dest_path = PathBuf::from(&target);
    crate::commands::run_blocking_try("save_local_file_write", move || {
        write_file_atomically(&dest_path, &bytes)
    })
    .await?;
    Ok(Some(target))
}

core_async! {
    archive_workspace_v2(host_id: String, workspace_id: String, keep_agents_unclassified: bool) -> ()
        => |c| c.archive_workspace_confirmed(&host_id, &workspace_id, keep_agents_unclassified);
    preview_worktree_handoff(req: PreviewWorktreeHandoffRequest) -> WorktreeHandoffPreview
        => |c| c.preview_worktree_handoff_on_host(req);
    execute_worktree_handoff(req: ExecuteWorktreeHandoffRequest) -> WorktreeHandoffOutcome
        => |c| c.execute_worktree_handoff_on_host(req);
    read_workspace_file(host_id: String, cwd: String, path: String) -> WorkspaceFileView
        => |c| c.read_workspace_file_on_host_prefix(&host_id, &cwd, &path);
    search_workspace_symbols(host_id: String, cwd: String, query: String, limit: Option<u32>) -> WorkspaceSymbolsView
        => |c| c.search_workspace_symbols_on_host(SearchWorkspaceSymbolsRequest {
            host_id,
            cwd,
            query,
            limit: limit.unwrap_or(30),
        });
    write_workspace_file(
        host_id: String,
        cwd: String,
        path: String,
        content: String,
        expected_etag: Option<String>,
        force: Option<bool>
    ) -> WorkspaceFileWriteResultView => |c| c.write_workspace_file_on_host(WriteWorkspaceFileRequest {
        host_id,
        cwd,
        path,
        content,
        expected_etag,
        force: force.unwrap_or(false),
    });
    create_workspace_entry(
        host_id: String,
        cwd: String,
        path: String,
        is_dir: bool,
        initial_content: Option<String>
    ) -> WorkspaceEntryMutationResultView => |c| c.create_workspace_entry_on_host(CreateWorkspaceEntryRequest {
        host_id,
        cwd,
        path,
        is_dir,
        initial_content,
    });
    rename_workspace_entry(
        host_id: String,
        cwd: String,
        old_path: String,
        new_path: String
    ) -> WorkspaceEntryMutationResultView => |c| c.rename_workspace_entry_on_host(RenameWorkspaceEntryRequest {
        host_id,
        cwd,
        old_path,
        new_path,
    });
    delete_workspace_entry(host_id: String, cwd: String, path: String) -> WorkspaceEntryMutationResultView
        => |c| c.delete_workspace_entry_on_host(DeleteWorkspaceEntryRequest { host_id, cwd, path });
    list_instruction_files(host_id: String, cwd: String) -> InstructionFilesSnapshotView
        => |c| c.list_instruction_files_on_host(ListInstructionFilesRequest { host_id, cwd });
    read_instruction_file(host_id: String, cwd: String, path: String) -> InstructionFileContentView
        => |c| c.read_instruction_file_on_host(ReadInstructionFileRequest { host_id, cwd, path });
    save_instruction_file(
        host_id: String,
        cwd: String,
        path: String,
        content: String,
        expected_etag: Option<String>
    ) -> InstructionFileSavedView => |c| c.save_instruction_file_on_host(SaveInstructionFileRequest {
        host_id,
        cwd,
        path,
        content,
        expected_etag,
    });
    list_path_rules(host_id: String, cwd: String) -> PathRulesSnapshotView
        => |c| c.list_path_rules_on_host(host_id, cwd);
    upsert_path_rule(
        host_id: String,
        cwd: String,
        scope: RuleScope,
        name: String,
        description: String,
        trigger_mode: RuleTriggerMode,
        globs: Vec<String>,
        enabled: bool,
        body: String,
        expected_etag: Option<String>
    ) -> PathRulesSnapshotView => |c| c.upsert_path_rule_on_host(UpsertPathRuleRequest {
        host_id,
        cwd,
        scope,
        name,
        description,
        trigger_mode,
        globs,
        enabled,
        body,
        expected_etag,
    });
    delete_path_rule(host_id: String, cwd: String, path: String) -> PathRulesSnapshotView
        => |c| c.delete_path_rule_on_host(DeletePathRuleRequest { host_id, cwd, path });
    match_path_rules(
        host_id: String,
        cwd: String,
        active_paths: Vec<String>,
        manual_rule_names: Vec<String>
    ) -> MatchedPathRulesView => |c| c.match_path_rules_on_host(MatchPathRulesRequest {
        host_id,
        cwd,
        active_paths,
        manual_rule_names,
    });
    list_lsp_servers(host_id: String, cwd: String) -> Vec<LspServerStatus>
        => |c| c.list_lsp_servers_on_host(&host_id, &cwd);
    lsp_get_diagnostics(host_id: String, cwd: String, path: Option<String>) -> Vec<LspDiagnostic>
        => |c| c.lsp_get_diagnostics_on_host(&host_id, &cwd, path);
    lsp_goto_definition(host_id: String, cwd: String, path: String, line: u32, col: u32) -> Vec<LspLocation>
        => |c| c.lsp_goto_definition_on_host(&host_id, &cwd, &path, line, col);
    lsp_hover(host_id: String, cwd: String, path: String, line: u32, col: u32, content: Option<String>) -> Option<LspHoverInfo>
        => |c| c.lsp_hover_on_host(&host_id, &cwd, &path, line, col, content);
    lsp_references(
        host_id: String,
        cwd: String,
        path: String,
        line: u32,
        col: u32,
        include_declaration: Option<bool>,
        content: Option<String>
    ) -> Vec<LspReferenceLocation> => |c| c.lsp_references_on_host(
        &host_id,
        &cwd,
        &path,
        line,
        col,
        include_declaration.unwrap_or(true),
        content,
    );
    lsp_completion(
        host_id: String,
        cwd: String,
        path: String,
        line: u32,
        col: u32,
        trigger_character: Option<String>,
        content: Option<String>
    ) -> Vec<LspCompletionItem> => |c| c.lsp_completion_on_host(
        &host_id,
        &cwd,
        &path,
        line,
        col,
        trigger_character,
        content,
    );
    lsp_code_action(
        host_id: String,
        cwd: String,
        path: String,
        line: u32,
        col: u32,
        end_line: u32,
        end_col: u32,
        diagnostics: Option<Vec<LspDiagnostic>>,
        content: Option<String>
    ) -> Vec<LspCodeAction> => |c| c.lsp_code_action_on_host(
        &host_id,
        &cwd,
        &path,
        line,
        col,
        end_line,
        end_col,
        diagnostics.unwrap_or_default(),
        content,
    );
    lsp_rename(
        host_id: String,
        cwd: String,
        path: String,
        line: u32,
        col: u32,
        new_name: String,
        content: Option<String>
    ) -> LspWorkspaceEditResult => |c| c.lsp_rename_on_host(&host_id, &cwd, &path, line, col, &new_name, content);
    lsp_apply_workspace_edit(host_id: String, cwd: String, edit: LspWorkspaceEdit) -> LspWorkspaceEditResult
        => |c| c.lsp_apply_workspace_edit_on_host(&host_id, &cwd, edit);
    restart_lsp_server(host_id: String, cwd: String, server_id: String) -> Vec<LspServerStatus>
        => |c| c.restart_lsp_server_on_host(&host_id, &cwd, &server_id);
    get_fim_config(host_id: String) -> FimConfig => |c| c.get_fim_config(&host_id);
    update_fim_config(host_id: String, config: FimConfig) -> FimConfig
        => |c| c.update_fim_config(&host_id, config);
    predict_inline_edit(host_id: String, input: InlineEditInput) -> InlineEditResult
        => |c| c.predict_inline_edit(&host_id, input);
    list_project_memories(
        host_id: String,
        cwd: String,
        status: Option<MemoryStatus>,
        category: Option<MemoryCategory>,
        query: Option<String>,
        limit: Option<u32>
    ) -> Vec<ProjectMemoryItem> => |c| c.list_project_memories(&host_id, &cwd, status, category, query, limit);
    upsert_project_memory(req: UpsertProjectMemoryRequest) -> ProjectMemoryItem
        => |c| c.upsert_project_memory(req);
    confirm_project_memory(host_id: String, cwd: String, memory_id: String) -> ProjectMemoryItem
        => |c| c.confirm_project_memory(&host_id, &cwd, &memory_id);
    delete_project_memory(host_id: String, cwd: String, memory_id: String) -> bool
        => |c| c.delete_project_memory(&host_id, &cwd, &memory_id);
    recall_project_memory(
        host_id: String,
        cwd: String,
        query: String,
        limit: Option<u32>,
        include_unconfirmed: Option<bool>
    ) -> Vec<ProjectMemorySearchHit> => |c| c.recall_project_memory(&host_id, &cwd, &query, limit, include_unconfirmed);
}

#[tauri::command]
pub async fn resolve_host_home_dir(
    state: tauri::State<'_, crate::DesktopAppState>,
    host_id: String,
) -> Result<String, String> {
    resolve_host_home_dir_impl(&state.core, &host_id).await
}

async fn resolve_host_home_dir_impl(
    core: &std::sync::Arc<orbit_client_core::app_core::OrbitAppCore>,
    host_id: &str,
) -> Result<String, String> {
    let trimmed_host = host_id.trim();
    if trimmed_host.is_empty() {
        return Err("host_id is required".into());
    }
    core.resolve_host_home_dir(trimmed_host).await
}

#[tauri::command]
pub async fn highlight_workspace_code(
    language: String,
    content: String,
    max_lines: Option<usize>,
) -> Result<Vec<HighlightedLineView>, String> {
    let cap = max_lines.unwrap_or(2500).clamp(1, 5000);
    run_blocking("highlight_workspace_code", move || {
        highlight_code_lines_capped(&language, &content, cap)
    })
    .await
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn resolve_host_home_dir_rejects_empty_and_unknown_host() {
        let core = orbit_client_core::app_core::OrbitAppCore::open_in_memory_with_discovery(false)
            .expect("core");
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .expect("rt");
        let empty_err = rt
            .block_on(resolve_host_home_dir_impl(&core, "   "))
            .expect_err("empty host_id must fail");
        assert!(empty_err.contains("host_id is required"));
        assert!(
            rt.block_on(resolve_host_home_dir_impl(&core, "missing-host"))
                .is_err()
        );
    }

    #[test]
    fn decode_inline_save_bytes_handles_text_base64_and_rejects_invalid_inputs() {
        assert_eq!(
            decode_inline_save_bytes(Some("<svg/>".to_string()), None).expect("utf8 text"),
            b"<svg/>"
        );
        let raw = vec![0x89, b'P', b'N', b'G', 0x0d, 0x0a, 0x1a, 0x0a];
        let encoded = base64::engine::general_purpose::STANDARD.encode(&raw);
        assert_eq!(
            decode_inline_save_bytes(None, Some(encoded)).expect("base64 binary"),
            raw
        );
        assert!(decode_inline_save_bytes(None, None).is_err());
        assert!(decode_inline_save_bytes(Some("a".to_string()), Some("YQ==".to_string())).is_err());
        assert!(decode_inline_save_bytes(None, Some("not-valid-base64!!!".to_string())).is_err());
    }
}
