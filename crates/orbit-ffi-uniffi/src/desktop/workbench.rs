//! Groups C & D: Desktop workbench RPCs — LSP code intelligence, FIM inline edits, PR Patrol,
//! advanced Git operations, Voice pipeline, MCP Apps, Browser sessions, Remote Preview Tunnels,
//! and WASM Plugins.

use orbit_client_core::contract::{
    CreateBrowserSessionRequest, ExecuteBrowserActionRequest, SearchWorkspaceSymbolsRequest,
};
use orbit_protocol::{
    BrowserPolicyConfig, FimConfig, InlineEditInput, LspDiagnostic, LspWorkspaceEdit,
    OrbitPluginUiSlot, VoiceConfig,
};

use crate::FfiOrbitError;
use crate::conversions::ffi_err;
use crate::desktop::OrbitDesktopCore;

#[uniffi::export]
impl OrbitDesktopCore {
    // -----------------------------------------------------------------------
    // Group C: LSP, FIM, PR Patrol & Advanced Git
    // -----------------------------------------------------------------------

    pub fn list_lsp_servers_json(
        &self,
        host_id: String,
        cwd: String,
    ) -> Result<String, FfiOrbitError> {
        self.rpc_json(self.inner.list_lsp_servers_on_host(host_id.trim(), &cwd))
    }

    pub fn restart_lsp_server_json(
        &self,
        host_id: String,
        cwd: String,
        server_id: String,
    ) -> Result<String, FfiOrbitError> {
        self.rpc_json(
            self.inner
                .restart_lsp_server_on_host(host_id.trim(), &cwd, server_id.trim()),
        )
    }

    pub fn lsp_query_symbols_json(
        &self,
        host_id: String,
        cwd: String,
        query: String,
        path: Option<String>,
        limit: u32,
    ) -> Result<String, FfiOrbitError> {
        self.rpc_json(self.inner.lsp_query_symbols_on_host(
            host_id.trim(),
            &cwd,
            &query,
            path,
            limit,
        ))
    }

    pub fn lsp_get_diagnostics_json(
        &self,
        host_id: String,
        cwd: String,
        path: Option<String>,
    ) -> Result<String, FfiOrbitError> {
        self.rpc_json(
            self.inner
                .lsp_get_diagnostics_on_host(host_id.trim(), &cwd, path),
        )
    }

    pub fn lsp_goto_definition_json(
        &self,
        host_id: String,
        cwd: String,
        path: String,
        line: u32,
        col: u32,
    ) -> Result<String, FfiOrbitError> {
        self.rpc_json(self.inner.lsp_goto_definition_on_host(
            host_id.trim(),
            &cwd,
            &path,
            line,
            col,
        ))
    }

    #[allow(clippy::too_many_arguments)]
    pub fn lsp_hover_json(
        &self,
        host_id: String,
        cwd: String,
        path: String,
        line: u32,
        col: u32,
        content: Option<String>,
    ) -> Result<String, FfiOrbitError> {
        self.rpc_json(
            self.inner
                .lsp_hover_on_host(host_id.trim(), &cwd, &path, line, col, content),
        )
    }

    #[allow(clippy::too_many_arguments)]
    pub fn lsp_references_json(
        &self,
        host_id: String,
        cwd: String,
        path: String,
        line: u32,
        col: u32,
        include_declaration: bool,
        content: Option<String>,
    ) -> Result<String, FfiOrbitError> {
        self.rpc_json(self.inner.lsp_references_on_host(
            host_id.trim(),
            &cwd,
            &path,
            line,
            col,
            include_declaration,
            content,
        ))
    }

    #[allow(clippy::too_many_arguments)]
    pub fn lsp_completion_json(
        &self,
        host_id: String,
        cwd: String,
        path: String,
        line: u32,
        col: u32,
        trigger_character: Option<String>,
        content: Option<String>,
    ) -> Result<String, FfiOrbitError> {
        self.rpc_json(self.inner.lsp_completion_on_host(
            host_id.trim(),
            &cwd,
            &path,
            line,
            col,
            trigger_character,
            content,
        ))
    }

    #[allow(clippy::too_many_arguments)]
    pub fn lsp_code_action_json(
        &self,
        host_id: String,
        cwd: String,
        path: String,
        line: u32,
        col: u32,
        end_line: u32,
        end_col: u32,
        diagnostics_json: String,
        content: Option<String>,
    ) -> Result<String, FfiOrbitError> {
        let diagnostics: Vec<LspDiagnostic> =
            ffi_from_json!(&diagnostics_json, Vec<LspDiagnostic>, "LspDiagnostic list")?;
        self.rpc_json(self.inner.lsp_code_action_on_host(
            host_id.trim(),
            &cwd,
            &path,
            line,
            col,
            end_line,
            end_col,
            diagnostics,
            content,
        ))
    }

    #[allow(clippy::too_many_arguments)]
    pub fn lsp_rename_json(
        &self,
        host_id: String,
        cwd: String,
        path: String,
        line: u32,
        col: u32,
        new_name: String,
        content: Option<String>,
    ) -> Result<String, FfiOrbitError> {
        self.rpc_json(self.inner.lsp_rename_on_host(
            host_id.trim(),
            &cwd,
            &path,
            line,
            col,
            &new_name,
            content,
        ))
    }

    pub fn lsp_apply_workspace_edit_json(
        &self,
        host_id: String,
        cwd: String,
        edit_json: String,
    ) -> Result<String, FfiOrbitError> {
        let edit: LspWorkspaceEdit =
            ffi_from_json!(&edit_json, LspWorkspaceEdit, "LspWorkspaceEdit")?;
        self.rpc_json(
            self.inner
                .lsp_apply_workspace_edit_on_host(host_id.trim(), &cwd, edit),
        )
    }

    pub fn search_workspace_symbols_json(&self, req_json: String) -> Result<String, FfiOrbitError> {
        let req: SearchWorkspaceSymbolsRequest = ffi_from_json!(
            &req_json,
            SearchWorkspaceSymbolsRequest,
            "SearchWorkspaceSymbolsRequest"
        )?;
        let view = self
            .inner
            .search_workspace_symbols_blocking(req)
            .map_err(ffi_err)?;
        ffi_to_json!(view)
    }

    pub fn get_fim_config_json(&self, host_id: String) -> Result<String, FfiOrbitError> {
        self.rpc_json(self.inner.get_fim_config(host_id.trim()))
    }

    pub fn update_fim_config_json(
        &self,
        host_id: String,
        config_json: String,
    ) -> Result<String, FfiOrbitError> {
        let config: FimConfig = ffi_from_json!(&config_json, FimConfig, "FimConfig")?;
        self.rpc_json(self.inner.update_fim_config(host_id.trim(), config))
    }

    pub fn predict_inline_edit_json(
        &self,
        host_id: String,
        input_json: String,
    ) -> Result<String, FfiOrbitError> {
        let input: InlineEditInput =
            ffi_from_json!(&input_json, InlineEditInput, "InlineEditInput")?;
        self.rpc_json(self.inner.predict_inline_edit(host_id.trim(), input))
    }

    #[allow(clippy::too_many_arguments)]
    pub fn run_pr_patrol_json(
        &self,
        host_id: String,
        cwd: String,
        base_ref: Option<String>,
        head_ref: Option<String>,
        pr_number: Option<u64>,
        post_github_comments: bool,
    ) -> Result<String, FfiOrbitError> {
        self.rpc_json(self.inner.run_pr_patrol(
            host_id.trim(),
            cwd,
            base_ref,
            head_ref,
            pr_number,
            post_github_comments,
        ))
    }

    pub fn git_apply_hunk_json(
        &self,
        host_id: String,
        cwd: String,
        patch: String,
        reverse: bool,
        cached: bool,
    ) -> Result<String, FfiOrbitError> {
        self.rpc_json(self.inner.git_apply_hunk_on_host(
            host_id.trim(),
            &cwd,
            patch,
            reverse,
            cached,
        ))
    }

    pub fn git_list_conflicts_json(
        &self,
        host_id: String,
        cwd: String,
    ) -> Result<String, FfiOrbitError> {
        self.rpc_json(self.inner.git_list_conflicts_on_host(host_id.trim(), &cwd))
    }

    pub fn git_list_branches_json(
        &self,
        host_id: String,
        cwd: String,
    ) -> Result<String, FfiOrbitError> {
        self.rpc_json(self.inner.git_list_branches_on_host(host_id.trim(), &cwd))
    }

    pub fn git_checkout_branch_json(
        &self,
        host_id: String,
        cwd: String,
        branch: String,
        create: bool,
        start_point: Option<String>,
    ) -> Result<String, FfiOrbitError> {
        self.rpc_json(self.inner.git_checkout_branch_on_host(
            host_id.trim(),
            &cwd,
            &branch,
            create,
            start_point.as_deref(),
        ))
    }

    pub fn inspect_git_repos_json(
        &self,
        host_id: String,
        path: String,
        extra_dirs: Vec<String>,
    ) -> Result<String, FfiOrbitError> {
        self.rpc_json(
            self.inner
                .inspect_git_repos_on_host(host_id.trim(), &path, extra_dirs),
        )
    }

    // -----------------------------------------------------------------------
    // Group D: Voice, MCP Apps, Browser Sessions, Preview Tunnels & Plugins
    // -----------------------------------------------------------------------

    pub fn get_voice_config_json(&self, host_id: String) -> Result<String, FfiOrbitError> {
        let value = self
            .inner
            .run_mobile_rpc(self.inner.get_voice_config(host_id.trim()))
            .map_err(ffi_err)?;
        ffi_to_json!(value)
    }

    pub fn update_voice_config_json(
        &self,
        host_id: String,
        config_json: String,
    ) -> Result<String, FfiOrbitError> {
        let config: VoiceConfig = ffi_from_json!(&config_json, VoiceConfig, "VoiceConfig")?;
        let value = self
            .inner
            .run_mobile_rpc(self.inner.update_voice_config(host_id.trim(), config))
            .map_err(ffi_err)?;
        ffi_to_json!(value)
    }

    pub fn download_voice_model_json(
        &self,
        host_id: String,
        model_id: String,
    ) -> Result<String, FfiOrbitError> {
        let value = self
            .inner
            .run_mobile_rpc(self.inner.download_voice_model(host_id.trim(), model_id))
            .map_err(ffi_err)?;
        ffi_to_json!(value)
    }

    pub fn delete_voice_model_json(
        &self,
        host_id: String,
        model_id: String,
    ) -> Result<String, FfiOrbitError> {
        let value = self
            .inner
            .run_mobile_rpc(self.inner.delete_voice_model(host_id.trim(), model_id))
            .map_err(ffi_err)?;
        ffi_to_json!(value)
    }

    pub fn transcribe_voice_audio_json(
        &self,
        host_id: String,
        pcm16_le_base64: String,
        sample_rate_hz: u32,
        language: Option<String>,
        agent_id: Option<String>,
    ) -> Result<String, FfiOrbitError> {
        let value = self
            .inner
            .run_mobile_rpc(self.inner.transcribe_voice_audio(
                host_id.trim(),
                pcm16_le_base64,
                sample_rate_hz,
                language,
                agent_id,
            ))
            .map_err(ffi_err)?;
        ffi_to_json!(value)
    }

    pub fn parse_voice_transcript_json(
        &self,
        host_id: String,
        text: String,
        language: Option<String>,
        agent_id: Option<String>,
    ) -> Result<String, FfiOrbitError> {
        let value = self
            .inner
            .run_mobile_rpc(self.inner.parse_voice_transcript(
                host_id.trim(),
                text,
                language,
                agent_id,
            ))
            .map_err(ffi_err)?;
        ffi_to_json!(value)
    }

    pub fn approve_voice_permission_json(
        &self,
        host_id: String,
        agent_id: String,
        permission_request_id: String,
        confirmed: bool,
    ) -> Result<String, FfiOrbitError> {
        let value = self
            .inner
            .run_mobile_rpc(self.inner.approve_voice_permission(
                host_id.trim(),
                agent_id,
                permission_request_id,
                confirmed,
            ))
            .map_err(ffi_err)?;
        ffi_to_json!(value)
    }

    pub fn synthesize_voice_speech_json(
        &self,
        host_id: String,
        text: String,
        language: Option<String>,
        voice_id: Option<String>,
    ) -> Result<String, FfiOrbitError> {
        let value = self
            .inner
            .run_mobile_rpc(self.inner.synthesize_voice_speech(
                host_id.trim(),
                text,
                language,
                voice_id,
            ))
            .map_err(ffi_err)?;
        ffi_to_json!(value)
    }

    pub fn read_mcp_resource_json(
        &self,
        host_id: String,
        artifact_id: String,
        artifact_version: Option<u32>,
        uri: String,
    ) -> Result<String, FfiOrbitError> {
        self.rpc_json(self.inner.read_mcp_resource_async(
            host_id.trim(),
            artifact_id.trim(),
            artifact_version,
            &uri,
        ))
    }

    pub fn call_artifact_mcp_tool_json(
        &self,
        host_id: String,
        artifact_id: String,
        artifact_version: Option<u32>,
        tool_name: String,
        arguments_json: String,
    ) -> Result<String, FfiOrbitError> {
        let arguments: serde_json::Value =
            ffi_from_json!(&arguments_json, serde_json::Value, "MCP tool arguments")?;
        self.rpc_json(self.inner.call_artifact_mcp_tool_async(
            host_id.trim(),
            artifact_id.trim(),
            artifact_version,
            tool_name.trim(),
            arguments,
        ))
    }

    pub fn list_browser_sessions_json(&self, host_id: String) -> Result<String, FfiOrbitError> {
        self.rpc_json(self.inner.list_browser_sessions_on_host(host_id.trim()))
    }

    pub fn create_browser_session_json(&self, req_json: String) -> Result<String, FfiOrbitError> {
        let req: CreateBrowserSessionRequest = ffi_from_json!(
            &req_json,
            CreateBrowserSessionRequest,
            "CreateBrowserSessionRequest"
        )?;
        self.rpc_json(self.inner.create_browser_session_on_host(req))
    }

    pub fn execute_browser_action_json(&self, req_json: String) -> Result<String, FfiOrbitError> {
        let req: ExecuteBrowserActionRequest = ffi_from_json!(
            &req_json,
            ExecuteBrowserActionRequest,
            "ExecuteBrowserActionRequest"
        )?;
        self.rpc_json(self.inner.execute_browser_action_on_host(req))
    }

    pub fn close_browser_session_json(
        &self,
        host_id: String,
        session_id: String,
    ) -> Result<String, FfiOrbitError> {
        self.rpc_json(
            self.inner
                .close_browser_session_on_host(host_id.trim(), session_id.trim()),
        )
    }

    pub fn update_browser_policy_json(
        &self,
        host_id: String,
        policy_json: String,
    ) -> Result<String, FfiOrbitError> {
        let policy: BrowserPolicyConfig =
            ffi_from_json!(&policy_json, BrowserPolicyConfig, "BrowserPolicyConfig")?;
        self.rpc_json(
            self.inner
                .update_browser_policy_on_host(host_id.trim(), policy),
        )
    }

    pub fn open_remote_preview_tunnel_json(
        &self,
        host_id: String,
        target_port: u16,
        proxy_host: Option<String>,
    ) -> Result<String, FfiOrbitError> {
        self.rpc_json(self.inner.open_remote_preview_tunnel(
            host_id.trim(),
            target_port,
            proxy_host,
        ))
    }

    pub fn close_remote_preview_tunnel(
        &self,
        host_id: String,
        target_port: u16,
        proxy_host: Option<String>,
    ) -> Result<bool, FfiOrbitError> {
        self.inner
            .close_remote_preview_tunnel(host_id.trim(), target_port, proxy_host)
            .map_err(ffi_err)
    }

    pub fn install_plugin_json(
        &self,
        host_id: String,
        source_path: String,
        enable: bool,
    ) -> Result<String, FfiOrbitError> {
        self.rpc_json(
            self.inner
                .install_plugin(host_id.trim(), &source_path, enable),
        )
    }

    pub fn uninstall_plugin(
        &self,
        host_id: String,
        plugin_id: String,
    ) -> Result<(), FfiOrbitError> {
        self.rpc_ok(
            self.inner
                .uninstall_plugin(host_id.trim(), plugin_id.trim()),
        )
    }

    pub fn invoke_plugin_op_json(
        &self,
        host_id: String,
        plugin_id: String,
        op: String,
        args_json: String,
        cwd: Option<String>,
    ) -> Result<String, FfiOrbitError> {
        let args: serde_json::Value =
            ffi_from_json!(&args_json, serde_json::Value, "plugin op args")?;
        self.rpc_json(self.inner.invoke_plugin_op(
            host_id.trim(),
            plugin_id.trim(),
            op.trim(),
            args,
            cwd,
        ))
    }

    #[allow(clippy::too_many_arguments)]
    pub fn render_plugin_ui_json(
        &self,
        host_id: String,
        plugin_id: String,
        slot_json: String,
        cwd: Option<String>,
        action_id: Option<String>,
        payload_json: Option<String>,
    ) -> Result<String, FfiOrbitError> {
        let slot: OrbitPluginUiSlot =
            ffi_from_json!(&slot_json, OrbitPluginUiSlot, "OrbitPluginUiSlot")?;
        let payload = match payload_json {
            Some(raw) if !raw.trim().is_empty() => Some(ffi_from_json!(
                &raw,
                serde_json::Value,
                "plugin UI payload"
            )?),
            _ => None,
        };
        self.rpc_json(self.inner.render_plugin_ui(
            host_id.trim(),
            plugin_id.trim(),
            slot,
            cwd,
            action_id,
            payload,
        ))
    }
}
