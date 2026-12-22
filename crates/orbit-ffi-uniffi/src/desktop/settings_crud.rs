//! Group E: Full Desktop Settings CRUD, Account Login (Hermes & Multi-Account), Personal Router,
//! Project Memory, Instructions, Path Rules, Lifecycle Hooks, Event Triggers, IM Channels,
//! Profiles, Managed Skills, External MCP Servers, Connected Host Mesh, Security/Audit/Migration,
//! Orchestration Workflows, and Session Telemetry (Versioned JSON-DTO cold path).

use orbit_client_core::app_core::{
    ImportManagedSkillRequest, UpsertImChannelRequest, UpsertManagedSkillRequest,
};
use orbit_client_core::contract::{
    DeletePathRuleRequest, ListInstructionFilesRequest, MatchPathRulesRequest,
    ReadInstructionFileRequest, SaveInstructionFileRequest, SelectBestOfNWinnerRequest,
    StartBatchFanoutRequest, StartBestOfNRequest, StartDagWorkflowRequest,
    StartMonitorWatchRequest, UpsertEventTriggerRequest, UpsertExternalMcpServerRequest,
    UpsertPathRuleRequest, UpsertProjectMemoryRequest,
};
use orbit_protocol::{
    AccountIsolationKind, AgentProfile, HookScope, LifecycleHookRule, MigrationConflict,
    OrchestrationConfig, PersonalRouterConfig, ProviderKind, SandboxPolicy, TimerCondition,
};

use crate::FfiOrbitError;
use crate::conversions::ffi_err;
use crate::desktop::OrbitDesktopCore;

#[uniffi::export]
impl OrbitDesktopCore {
    // -----------------------------------------------------------------------
    // Account-Slot Login (Hermes & Multi-Account)
    // -----------------------------------------------------------------------

    #[allow(clippy::too_many_arguments)]
    pub fn start_account_slot_login_json(
        &self,
        host_id: String,
        provider_json: String,
        slot_id: Option<String>,
        label: Option<String>,
        isolation_kind_json: Option<String>,
        remote_mode: bool,
    ) -> Result<String, FfiOrbitError> {
        let provider: ProviderKind = ffi_from_json!(&provider_json, ProviderKind, "ProviderKind")?;
        let isolation_kind = match isolation_kind_json {
            Some(raw) if !raw.trim().is_empty() => Some(ffi_from_json!(
                &raw,
                AccountIsolationKind,
                "AccountIsolationKind"
            )?),
            _ => None,
        };
        self.rpc_json(self.inner.start_account_slot_login_on_host(
            host_id.trim(),
            provider,
            slot_id,
            label,
            isolation_kind,
            remote_mode,
        ))
    }

    pub fn submit_account_slot_login_code_json(
        &self,
        host_id: String,
        session_id: String,
        code: String,
    ) -> Result<String, FfiOrbitError> {
        self.rpc_json(self.inner.submit_account_slot_login_code_on_host(
            host_id.trim(),
            session_id.trim(),
            &code,
        ))
    }

    pub fn cancel_account_slot_login_json(
        &self,
        host_id: String,
        session_id: String,
    ) -> Result<String, FfiOrbitError> {
        self.rpc_json(
            self.inner
                .cancel_account_slot_login_on_host(host_id.trim(), session_id.trim()),
        )
    }

    // -----------------------------------------------------------------------
    // Personal Router & Project Memory
    // -----------------------------------------------------------------------

    pub fn get_personal_router_status_json(
        &self,
        host_id: String,
    ) -> Result<String, FfiOrbitError> {
        self.rpc_json(
            self.inner
                .get_personal_router_status_on_host(host_id.trim()),
        )
    }

    pub fn configure_personal_router_json(
        &self,
        host_id: String,
        config_json: String,
        external_webhook_secret: Option<String>,
        activate: bool,
    ) -> Result<String, FfiOrbitError> {
        let config: PersonalRouterConfig =
            ffi_from_json!(&config_json, PersonalRouterConfig, "PersonalRouterConfig")?;
        self.rpc_json(self.inner.configure_personal_router_on_host(
            host_id.trim(),
            config,
            external_webhook_secret,
            activate,
        ))
    }

    pub fn upsert_project_memory_json(&self, req_json: String) -> Result<String, FfiOrbitError> {
        let req: UpsertProjectMemoryRequest = ffi_from_json!(
            &req_json,
            UpsertProjectMemoryRequest,
            "UpsertProjectMemoryRequest"
        )?;
        self.rpc_json(self.inner.upsert_project_memory(req))
    }

    pub fn recall_project_memory_json(
        &self,
        host_id: String,
        cwd: String,
        query: String,
        limit: Option<u32>,
        include_unconfirmed: Option<bool>,
    ) -> Result<String, FfiOrbitError> {
        self.rpc_json(self.inner.recall_project_memory(
            host_id.trim(),
            &cwd,
            &query,
            limit,
            include_unconfirmed,
        ))
    }

    // -----------------------------------------------------------------------
    // Instructions, Path Rules, Lifecycle Hooks, Triggers & IM Channels
    // -----------------------------------------------------------------------

    pub fn list_instruction_files_json(&self, req_json: String) -> Result<String, FfiOrbitError> {
        let req: ListInstructionFilesRequest = ffi_from_json!(
            &req_json,
            ListInstructionFilesRequest,
            "ListInstructionFilesRequest"
        )?;
        let view = self
            .inner
            .list_instruction_files_blocking(req)
            .map_err(ffi_err)?;
        ffi_to_json!(view)
    }

    pub fn read_instruction_file_json(&self, req_json: String) -> Result<String, FfiOrbitError> {
        let req: ReadInstructionFileRequest = ffi_from_json!(
            &req_json,
            ReadInstructionFileRequest,
            "ReadInstructionFileRequest"
        )?;
        let view = self
            .inner
            .read_instruction_file_blocking(req)
            .map_err(ffi_err)?;
        ffi_to_json!(view)
    }

    pub fn save_instruction_file_json(&self, req_json: String) -> Result<String, FfiOrbitError> {
        let req: SaveInstructionFileRequest = ffi_from_json!(
            &req_json,
            SaveInstructionFileRequest,
            "SaveInstructionFileRequest"
        )?;
        let view = self
            .inner
            .save_instruction_file_blocking(req)
            .map_err(ffi_err)?;
        ffi_to_json!(view)
    }

    pub fn list_path_rules_json(
        &self,
        host_id: String,
        cwd: String,
    ) -> Result<String, FfiOrbitError> {
        self.rpc_json(
            self.inner
                .list_path_rules_on_host(host_id.trim().to_string(), cwd),
        )
    }

    pub fn upsert_path_rule_json(&self, req_json: String) -> Result<String, FfiOrbitError> {
        let req: UpsertPathRuleRequest =
            ffi_from_json!(&req_json, UpsertPathRuleRequest, "UpsertPathRuleRequest")?;
        self.rpc_json(self.inner.upsert_path_rule_on_host(req))
    }

    pub fn delete_path_rule_json(&self, req_json: String) -> Result<String, FfiOrbitError> {
        let req: DeletePathRuleRequest =
            ffi_from_json!(&req_json, DeletePathRuleRequest, "DeletePathRuleRequest")?;
        self.rpc_json(self.inner.delete_path_rule_on_host(req))
    }

    pub fn match_path_rules_json(&self, req_json: String) -> Result<String, FfiOrbitError> {
        let req: MatchPathRulesRequest =
            ffi_from_json!(&req_json, MatchPathRulesRequest, "MatchPathRulesRequest")?;
        self.rpc_json(self.inner.match_path_rules_on_host(req))
    }

    pub fn list_lifecycle_hooks_json(
        &self,
        host_id: String,
        cwd: Option<String>,
    ) -> Result<String, FfiOrbitError> {
        self.rpc_json(self.inner.list_lifecycle_hooks_on_host(host_id.trim(), cwd))
    }

    pub fn upsert_lifecycle_hook_json(
        &self,
        host_id: String,
        cwd: Option<String>,
        hook_json: String,
    ) -> Result<String, FfiOrbitError> {
        let hook: LifecycleHookRule =
            ffi_from_json!(&hook_json, LifecycleHookRule, "LifecycleHookRule")?;
        self.rpc_json(
            self.inner
                .upsert_lifecycle_hook_on_host(host_id.trim(), cwd, hook),
        )
    }

    pub fn delete_lifecycle_hook_json(
        &self,
        host_id: String,
        cwd: Option<String>,
        hook_id: String,
        scope_json: String,
    ) -> Result<String, FfiOrbitError> {
        let scope: HookScope = ffi_from_json!(&scope_json, HookScope, "HookScope")?;
        self.rpc_json(
            self.inner
                .delete_lifecycle_hook_on_host(host_id.trim(), cwd, hook_id, scope),
        )
    }

    pub fn test_lifecycle_hook_json(
        &self,
        host_id: String,
        cwd: Option<String>,
        hook_id: String,
        sample_payload_json: String,
    ) -> Result<String, FfiOrbitError> {
        let sample_payload: serde_json::Value = ffi_from_json!(
            &sample_payload_json,
            serde_json::Value,
            "hook sample payload"
        )?;
        self.rpc_json(self.inner.test_lifecycle_hook_on_host(
            host_id.trim(),
            cwd,
            hook_id,
            sample_payload,
        ))
    }

    pub fn set_project_hooks_trust_json(
        &self,
        host_id: String,
        cwd: String,
        trusted: bool,
    ) -> Result<String, FfiOrbitError> {
        self.rpc_json(
            self.inner
                .set_project_hooks_trust_on_host(host_id.trim(), cwd, trusted),
        )
    }

    pub fn list_event_triggers_json(&self, host_id: String) -> Result<String, FfiOrbitError> {
        self.rpc_json(self.inner.list_event_triggers_on_host(host_id.trim()))
    }

    pub fn upsert_event_trigger_json(&self, req_json: String) -> Result<String, FfiOrbitError> {
        let req: UpsertEventTriggerRequest = ffi_from_json!(
            &req_json,
            UpsertEventTriggerRequest,
            "UpsertEventTriggerRequest"
        )?;
        self.rpc_json(self.inner.upsert_event_trigger_on_host(req))
    }

    pub fn delete_event_trigger_json(
        &self,
        host_id: String,
        trigger_id: String,
    ) -> Result<String, FfiOrbitError> {
        self.rpc_json(
            self.inner
                .delete_event_trigger_on_host(host_id.trim(), trigger_id),
        )
    }

    pub fn test_event_trigger_json(
        &self,
        host_id: String,
        trigger_id: String,
        sample_event_type: String,
        sample_payload_json: String,
    ) -> Result<String, FfiOrbitError> {
        let sample_payload: serde_json::Value = ffi_from_json!(
            &sample_payload_json,
            serde_json::Value,
            "trigger sample payload"
        )?;
        self.rpc_json(self.inner.test_event_trigger_on_host(
            host_id.trim(),
            trigger_id,
            sample_event_type,
            sample_payload,
        ))
    }

    pub fn list_im_channels_json(&self, host_id: String) -> Result<String, FfiOrbitError> {
        self.rpc_json(self.inner.list_im_channels_on_host(host_id.trim()))
    }

    pub fn upsert_im_channel_json(
        &self,
        host_id: String,
        req_json: String,
    ) -> Result<String, FfiOrbitError> {
        let req: UpsertImChannelRequest =
            ffi_from_json!(&req_json, UpsertImChannelRequest, "UpsertImChannelRequest")?;
        self.rpc_json(self.inner.upsert_im_channel_on_host(host_id.trim(), req))
    }

    pub fn delete_im_channel_json(
        &self,
        host_id: String,
        channel_id: String,
    ) -> Result<String, FfiOrbitError> {
        self.rpc_json(
            self.inner
                .delete_im_channel_on_host(host_id.trim(), channel_id),
        )
    }

    pub fn test_im_channel_json(
        &self,
        host_id: String,
        channel_id: String,
        target_chat_id: String,
        message: String,
    ) -> Result<String, FfiOrbitError> {
        self.rpc_json(self.inner.test_im_channel_on_host(
            host_id.trim(),
            channel_id,
            target_chat_id,
            message,
        ))
    }

    // -----------------------------------------------------------------------
    // Profiles, Managed Skills & External MCP Servers
    // -----------------------------------------------------------------------

    pub fn list_profiles_json(&self, host_id: String) -> Result<String, FfiOrbitError> {
        let profiles = self
            .inner
            .host_detail(host_id.trim())
            .map(|d| d.profiles)
            .unwrap_or_default();
        ffi_to_json!(profiles)
    }

    pub fn upsert_profile_json(
        &self,
        host_id: String,
        profile_json: String,
    ) -> Result<(), FfiOrbitError> {
        let profile: AgentProfile = ffi_from_json!(&profile_json, AgentProfile, "AgentProfile")?;
        self.inner.upsert_profile(host_id.trim(), profile);
        Ok(())
    }

    pub fn delete_profile(&self, host_id: String, profile_id: String) -> Result<(), FfiOrbitError> {
        let host = host_id.trim();
        let pid = profile_id.trim();
        if host.is_empty() || pid.is_empty() {
            return Err(ffi_err("host_id and profile_id are required"));
        }
        self.inner.delete_profile(host, pid);
        Ok(())
    }

    pub fn read_managed_skill_json(
        &self,
        host_id: String,
        skill_id: String,
        cwd: Option<String>,
    ) -> Result<String, FfiOrbitError> {
        self.rpc_json(
            self.inner
                .read_managed_skill_async(host_id.trim(), skill_id.trim(), cwd),
        )
    }

    pub fn upsert_managed_skill_json(&self, req_json: String) -> Result<String, FfiOrbitError> {
        let req: UpsertManagedSkillRequest = ffi_from_json!(
            &req_json,
            UpsertManagedSkillRequest,
            "UpsertManagedSkillRequest"
        )?;
        self.rpc_json(self.inner.upsert_managed_skill_async(req))
    }

    pub fn toggle_managed_skill_json(
        &self,
        host_id: String,
        skill_id: String,
        enabled: bool,
        cwd: Option<String>,
    ) -> Result<String, FfiOrbitError> {
        self.rpc_json(self.inner.toggle_managed_skill_async(
            host_id.trim(),
            skill_id.trim(),
            enabled,
            cwd,
        ))
    }

    pub fn delete_managed_skill_json(
        &self,
        host_id: String,
        skill_id: String,
        cwd: Option<String>,
    ) -> Result<String, FfiOrbitError> {
        self.rpc_json(
            self.inner
                .delete_managed_skill_async(host_id.trim(), skill_id.trim(), cwd),
        )
    }

    pub fn import_managed_skill_json(&self, req_json: String) -> Result<String, FfiOrbitError> {
        let req: ImportManagedSkillRequest = ffi_from_json!(
            &req_json,
            ImportManagedSkillRequest,
            "ImportManagedSkillRequest"
        )?;
        self.rpc_json(self.inner.import_managed_skill_async(req))
    }

    pub fn probe_external_mcp_server_json(
        &self,
        host_id: String,
        server_id: String,
        cwd: Option<String>,
    ) -> Result<String, FfiOrbitError> {
        self.rpc_json(self.inner.probe_external_mcp_server_async(
            host_id.trim(),
            server_id.trim(),
            cwd,
        ))
    }

    pub fn upsert_external_mcp_server_json(
        &self,
        req_json: String,
    ) -> Result<String, FfiOrbitError> {
        let req: UpsertExternalMcpServerRequest = ffi_from_json!(
            &req_json,
            UpsertExternalMcpServerRequest,
            "UpsertExternalMcpServerRequest"
        )?;
        self.rpc_json(self.inner.upsert_external_mcp_server_async(req))
    }

    pub fn delete_external_mcp_server_json(
        &self,
        host_id: String,
        server_id: String,
        cwd: Option<String>,
    ) -> Result<String, FfiOrbitError> {
        self.rpc_json(self.inner.delete_external_mcp_server_async(
            host_id.trim(),
            server_id.trim(),
            cwd,
        ))
    }

    // -----------------------------------------------------------------------
    // Connected Host Mesh, Security Ops, Orchestration & Session Telemetry
    // -----------------------------------------------------------------------

    pub fn add_connected_host(
        &self,
        host_id: String,
        label: Option<String>,
        pairing_uri: String,
        ssh_alias: Option<String>,
        remote_daemon_port: Option<u16>,
    ) -> Result<(), FfiOrbitError> {
        let host = host_id.trim();
        if host.is_empty() || pairing_uri.trim().is_empty() {
            return Err(ffi_err("host_id and pairing_uri are required"));
        }
        self.inner.add_connected_host_with_transport(
            host,
            label,
            &pairing_uri,
            ssh_alias,
            remote_daemon_port,
        );
        Ok(())
    }

    pub fn update_connected_host(
        &self,
        host_id: String,
        registration_id: String,
        label: Option<String>,
        enabled: Option<bool>,
    ) -> Result<(), FfiOrbitError> {
        self.rpc_ok(self.inner.update_connected_host_confirmed(
            host_id.trim(),
            registration_id.trim(),
            label,
            enabled,
        ))
    }

    pub fn remove_connected_host(
        &self,
        host_id: String,
        registration_id: String,
    ) -> Result<(), FfiOrbitError> {
        let host = host_id.trim();
        let reg = registration_id.trim();
        if host.is_empty() || reg.is_empty() {
            return Err(ffi_err("host_id and registration_id are required"));
        }
        self.inner.remove_connected_host(host, reg);
        Ok(())
    }

    pub fn sync_fleet_connected_hosts(&self, target_host_id: String) -> u32 {
        self.inner.sync_fleet_connected_hosts(target_host_id.trim())
    }

    pub fn update_sandbox_config_json(
        &self,
        host_id: String,
        sandbox_policy_json: Option<String>,
    ) -> Result<String, FfiOrbitError> {
        let policy = match sandbox_policy_json {
            Some(raw) if !raw.trim().is_empty() && raw.trim() != "null" => {
                Some(ffi_from_json!(&raw, SandboxPolicy, "SandboxPolicy")?)
            }
            _ => None,
        };
        self.rpc_json(self.inner.update_sandbox_config(host_id.trim(), policy))
    }

    pub fn get_audit_chain_status_json(&self, host_id: String) -> Result<String, FfiOrbitError> {
        self.rpc_json(self.inner.get_audit_chain_status(host_id.trim()))
    }

    pub fn export_audit_chain_json(
        &self,
        host_id: String,
        after_seq: u64,
    ) -> Result<String, FfiOrbitError> {
        self.rpc_json(self.inner.export_audit_chain(host_id.trim(), after_seq))
    }

    pub fn export_diagnostic_bundle_json(&self, host_id: String) -> Result<String, FfiOrbitError> {
        self.rpc_json(self.inner.export_diagnostic_bundle(host_id.trim()))
    }

    pub fn inspect_external_ide_migration_json(
        &self,
        host_id: String,
        source: Option<String>,
        cwd: Option<String>,
        conflict_json: Option<String>,
    ) -> Result<String, FfiOrbitError> {
        let conflict = match conflict_json {
            Some(raw) if !raw.trim().is_empty() => {
                ffi_from_json!(&raw, MigrationConflict, "MigrationConflict")?
            }
            _ => MigrationConflict::default(),
        };
        self.rpc_json(self.inner.inspect_external_ide_migration(
            host_id.trim(),
            source,
            cwd,
            conflict,
        ))
    }

    pub fn execute_external_ide_migration_json(
        &self,
        host_id: String,
        source: Option<String>,
        cwd: Option<String>,
        conflict_json: Option<String>,
    ) -> Result<String, FfiOrbitError> {
        let conflict = match conflict_json {
            Some(raw) if !raw.trim().is_empty() => {
                ffi_from_json!(&raw, MigrationConflict, "MigrationConflict")?
            }
            _ => MigrationConflict::default(),
        };
        self.rpc_json(self.inner.execute_external_ide_migration(
            host_id.trim(),
            source,
            cwd,
            conflict,
        ))
    }

    pub fn sync_orchestration_skills(
        &self,
        host_id: String,
        skill_ids: Vec<String>,
    ) -> Result<(), FfiOrbitError> {
        let host = host_id.trim();
        if host.is_empty() {
            return Err(ffi_err("host_id is required"));
        }
        self.inner.sync_orchestration_skills(host, skill_ids);
        Ok(())
    }

    pub fn get_orchestration_config_json(&self, host_id: String) -> Result<String, FfiOrbitError> {
        let detail = self
            .inner
            .host_detail(host_id.trim())
            .ok_or_else(|| ffi_err("host detail not hydrated yet"))?;
        ffi_to_json!(detail.orchestration_config)
    }

    pub fn update_orchestration_config_json(
        &self,
        host_id: String,
        config_json: String,
    ) -> Result<(), FfiOrbitError> {
        let config: OrchestrationConfig =
            ffi_from_json!(&config_json, OrchestrationConfig, "OrchestrationConfig")?;
        self.inner
            .update_orchestration_config(host_id.trim(), config);
        Ok(())
    }

    pub fn start_batch_fanout_json(&self, req_json: String) -> Result<String, FfiOrbitError> {
        let req: StartBatchFanoutRequest = ffi_from_json!(
            &req_json,
            StartBatchFanoutRequest,
            "StartBatchFanoutRequest"
        )?;
        self.rpc_json(self.inner.start_batch_fanout_on_host(req))
    }

    pub fn start_best_of_n_json(&self, req_json: String) -> Result<String, FfiOrbitError> {
        let req: StartBestOfNRequest =
            ffi_from_json!(&req_json, StartBestOfNRequest, "StartBestOfNRequest")?;
        self.rpc_json(self.inner.start_best_of_n_on_host(req))
    }

    pub fn select_best_of_n_winner_json(&self, req_json: String) -> Result<String, FfiOrbitError> {
        let req: SelectBestOfNWinnerRequest = ffi_from_json!(
            &req_json,
            SelectBestOfNWinnerRequest,
            "SelectBestOfNWinnerRequest"
        )?;
        self.rpc_json(self.inner.select_best_of_n_winner_on_host(req))
    }

    pub fn start_dag_workflow_json(&self, req_json: String) -> Result<String, FfiOrbitError> {
        let req: StartDagWorkflowRequest = ffi_from_json!(
            &req_json,
            StartDagWorkflowRequest,
            "StartDagWorkflowRequest"
        )?;
        self.rpc_json(self.inner.start_dag_workflow_on_host(req))
    }

    pub fn start_monitor_watch_json(&self, req_json: String) -> Result<String, FfiOrbitError> {
        let req: StartMonitorWatchRequest = ffi_from_json!(
            &req_json,
            StartMonitorWatchRequest,
            "StartMonitorWatchRequest"
        )?;
        self.rpc_json(self.inner.start_monitor_watch_on_host(req))
    }

    pub fn create_conditional_timer_json(
        &self,
        host_id: String,
        agent_id: String,
        duration_seconds: u64,
        prompt: String,
        condition_json: String,
    ) -> Result<String, FfiOrbitError> {
        let condition: TimerCondition =
            ffi_from_json!(&condition_json, TimerCondition, "TimerCondition")?;
        self.rpc_json(self.inner.create_conditional_timer_on_host(
            host_id.trim(),
            agent_id.trim(),
            duration_seconds,
            prompt,
            condition,
        ))
    }

    pub fn harvest_conversation(
        &self,
        host_id: String,
        agent_id: String,
        summary_note: Option<String>,
        append_to_workspace_board: bool,
    ) -> Result<(), FfiOrbitError> {
        let host = host_id.trim();
        let agent = agent_id.trim();
        if host.is_empty() || agent.is_empty() {
            return Err(ffi_err("host_id and agent_id are required"));
        }
        self.inner
            .harvest_conversation(host, agent, summary_note, append_to_workspace_board);
        Ok(())
    }

    pub fn export_hermes_bridge_config_json(
        &self,
        host_id: String,
    ) -> Result<String, FfiOrbitError> {
        self.rpc_json(
            self.inner
                .export_hermes_bridge_config_on_host(host_id.trim()),
        )
    }

    pub fn get_session_telemetry(
        &self,
        host_id: String,
        agent_id: String,
    ) -> Result<crate::FfiSessionTelemetrySnapshot, FfiOrbitError> {
        let snap = self
            .inner
            .run_mobile_rpc(
                self.inner
                    .get_session_telemetry_on_host(host_id.trim(), agent_id.trim()),
            )
            .map_err(ffi_err)?;
        Ok(snap.into())
    }

    pub fn get_cached_session_telemetry(
        &self,
        host_id: String,
        agent_id: String,
    ) -> Option<crate::FfiSessionTelemetrySnapshot> {
        self.inner
            .cached_session_telemetry(host_id.trim(), agent_id.trim())
            .map(Into::into)
    }

    pub fn get_session_telemetry_json(
        &self,
        host_id: String,
        agent_id: String,
    ) -> Result<String, FfiOrbitError> {
        self.rpc_json(
            self.inner
                .get_session_telemetry_on_host(host_id.trim(), agent_id.trim()),
        )
    }

    pub fn get_cached_session_telemetry_json(
        &self,
        host_id: String,
        agent_id: String,
    ) -> Result<Option<String>, FfiOrbitError> {
        match self
            .inner
            .cached_session_telemetry(host_id.trim(), agent_id.trim())
        {
            Some(snap) => Ok(Some(ffi_to_json!(snap)?)),
            None => Ok(None),
        }
    }
}
