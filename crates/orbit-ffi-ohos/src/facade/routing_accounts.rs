use super::{OhosCoreFacade, from_json_ctx, normalize_required_id, opt_trimmed};
use crate::dto::{OhosCreateAccountSlotPayload, OhosResolveTaskRoutePayload};
use orbit_protocol::{
    AccountFailoverPolicy, AccountSwitchMigrationScope, FailoverReconcileAction, ProviderKind,
    TaskRole, TaskRoutingPolicy,
};

fn parse_provider_strict(raw: &str) -> Result<ProviderKind, String> {
    ProviderKind::from_slug(raw.trim()).ok_or_else(|| format!("unknown provider `{raw}`"))
}

impl OhosCoreFacade {
    pub fn get_task_routing_policy_json(&self, host_id: &str) -> Result<String, String> {
        let host_id = normalize_required_id(host_id, "host_id")?;
        self.rpc_json(self.inner.get_task_routing_policy_on_host(&host_id))
    }

    pub fn update_task_routing_policy_json(
        &self,
        host_id: &str,
        policy_json: &str,
    ) -> Result<String, String> {
        let host_id = normalize_required_id(host_id, "host_id")?;
        let policy: TaskRoutingPolicy = from_json_ctx(policy_json, "task routing policy JSON")?;
        self.rpc_json(
            self.inner
                .update_task_routing_policy_on_host(&host_id, policy),
        )
    }

    pub fn resolve_task_route_json(&self, req_json: &str) -> Result<String, String> {
        let req: OhosResolveTaskRoutePayload =
            from_json_ctx(req_json, "resolve_task_route payload")?;
        let host_id = normalize_required_id(&req.host_id, "host_id")?;
        let explicit_role =
            opt_trimmed(req.explicit_role).map(|s| TaskRole::from_slug_or_custom(&s));
        let parent_provider = opt_trimmed(req.parent_provider)
            .map(|raw| parse_provider_strict(&raw))
            .transpose()?;
        self.rpc_json(self.inner.resolve_task_route_on_host(
            &host_id,
            req.prompt,
            explicit_role,
            req.workspace_cwd.filter(|s| !s.trim().is_empty()),
            parent_provider,
            req.parent_model.filter(|s| !s.trim().is_empty()),
            req.parent_account_slot_id.filter(|s| !s.trim().is_empty()),
        ))
    }

    pub fn list_account_slots_json(&self, host_id: &str) -> Result<String, String> {
        let host_id = normalize_required_id(host_id, "host_id")?;
        self.rpc_json(self.inner.list_account_slots_on_host(&host_id))
    }

    pub fn create_account_slot_json(&self, req_json: &str) -> Result<String, String> {
        let req: OhosCreateAccountSlotPayload =
            from_json_ctx(req_json, "create_account_slot payload")?;
        let host_id = normalize_required_id(&req.host_id, "host_id")?;
        let provider = parse_provider_strict(&req.provider)?;
        let label = normalize_required_id(&req.label, "label")?;
        self.rpc_json(self.inner.create_account_slot_on_host(
            &host_id,
            provider,
            &label,
            req.isolation_kind,
        ))
    }

    pub fn delete_account_slot_json(
        &self,
        host_id: &str,
        provider: &str,
        slot_id: &str,
    ) -> Result<String, String> {
        let host_id = normalize_required_id(host_id, "host_id")?;
        let provider = parse_provider_strict(provider)?;
        let slot_id = normalize_required_id(slot_id, "slot_id")?;
        self.rpc_json(
            self.inner
                .delete_account_slot_on_host(&host_id, provider, &slot_id),
        )
    }

    pub fn set_default_account_slot_json(
        &self,
        host_id: &str,
        provider: &str,
        slot_id: &str,
    ) -> Result<String, String> {
        let host_id = normalize_required_id(host_id, "host_id")?;
        let provider = parse_provider_strict(provider)?;
        let slot_id = normalize_required_id(slot_id, "slot_id")?;
        self.rpc_json(
            self.inner
                .set_default_account_slot_on_host(&host_id, provider, &slot_id),
        )
    }

    pub fn set_default_account_slot_with_scope_json(
        &self,
        host_id: &str,
        provider: &str,
        slot_id: &str,
        migration_scope: Option<String>,
    ) -> Result<String, String> {
        let host_id = normalize_required_id(host_id, "host_id")?;
        let provider = parse_provider_strict(provider)?;
        let slot_id = normalize_required_id(slot_id, "slot_id")?;
        let scope = match opt_trimmed(migration_scope) {
            Some(raw) => Some(
                serde_json::from_value::<AccountSwitchMigrationScope>(serde_json::Value::String(
                    raw.clone(),
                ))
                .map_err(|e| format!("invalid migration_scope `{raw}`: {e}"))?,
            ),
            None => None,
        };
        self.rpc_json(
            self.inner
                .set_default_account_slot_with_scope_on_host(&host_id, provider, &slot_id, scope),
        )
    }

    pub fn rename_account_slot_json(
        &self,
        host_id: &str,
        provider: &str,
        slot_id: &str,
        label: &str,
    ) -> Result<String, String> {
        let host_id = normalize_required_id(host_id, "host_id")?;
        let provider = parse_provider_strict(provider)?;
        let slot_id = normalize_required_id(slot_id, "slot_id")?;
        let label = normalize_required_id(label, "label")?;
        self.rpc_json(
            self.inner
                .rename_account_slot_on_host(&host_id, provider, &slot_id, &label),
        )
    }

    pub fn set_account_failover_policy_json(
        &self,
        host_id: &str,
        policy_json: &str,
    ) -> Result<String, String> {
        let host_id = normalize_required_id(host_id, "host_id")?;
        let policy: AccountFailoverPolicy = from_json_ctx(policy_json, "failover policy JSON")?;
        self.rpc_json(
            self.inner
                .set_account_failover_policy_on_host(&host_id, policy),
        )
    }

    pub fn switch_conversation_account_json(
        &self,
        host_id: &str,
        agent_id: &str,
        target_slot_id: Option<String>,
        resume_partial_turn: bool,
    ) -> Result<String, String> {
        let host_id = normalize_required_id(host_id, "host_id")?;
        let agent_id = normalize_required_id(agent_id, "agent_id")?;
        self.rpc_json(self.inner.switch_conversation_account_on_host(
            &host_id,
            &agent_id,
            opt_trimmed(target_slot_id),
            resume_partial_turn,
        ))
    }

    pub fn reconcile_conversation_failover_json(
        &self,
        host_id: &str,
        agent_id: &str,
        action: &str,
    ) -> Result<String, String> {
        let host_id = normalize_required_id(host_id, "host_id")?;
        let agent_id = normalize_required_id(agent_id, "agent_id")?;
        let act: FailoverReconcileAction =
            serde_json::from_value(serde_json::Value::String(action.trim().to_string()))
                .map_err(|e| format!("invalid reconcile action `{action}`: {e}"))?;
        self.rpc_json(
            self.inner
                .reconcile_conversation_failover_on_host(&host_id, &agent_id, act),
        )
    }

    pub fn refresh_recommended_task_routing_json(
        &self,
        host_id: &str,
        source_url: Option<String>,
        reset_custom_overrides: bool,
    ) -> Result<String, String> {
        let host_id = normalize_required_id(host_id, "host_id")?;
        self.rpc_json(self.inner.refresh_recommended_task_routing_on_host(
            &host_id,
            opt_trimmed(source_url),
            reset_custom_overrides,
        ))
    }

    pub fn list_cli_harnesses_json(
        &self,
        host_id: &str,
        include_acp: bool,
    ) -> Result<String, String> {
        let host_id = normalize_required_id(host_id, "host_id")?;
        self.rpc_json(self.inner.list_cli_harnesses_on_host(&host_id, include_acp))
    }

    pub fn update_cli_harnesses_json(
        &self,
        host_id: &str,
        harness_ids_json: &str,
        include_acp: bool,
        refresh_models: bool,
    ) -> Result<String, String> {
        let host_id = normalize_required_id(host_id, "host_id")?;
        let harness_ids: Vec<String> = if harness_ids_json.trim().is_empty() {
            Vec::new()
        } else {
            from_json_ctx(harness_ids_json, "harness_ids JSON array")?
        };
        self.rpc_json(self.inner.update_cli_harnesses_on_host(
            &host_id,
            harness_ids,
            include_acp,
            refresh_models,
        ))
    }

    pub fn refresh_provider_models_now_json(
        &self,
        host_id: &str,
        force_refresh: bool,
    ) -> Result<String, String> {
        let host_id = normalize_required_id(host_id, "host_id")?;
        self.rpc_json(
            self.inner
                .refresh_provider_models_now_on_host(&host_id, force_refresh),
        )
    }

    pub fn refresh_host_capabilities_json(
        &self,
        host_id: &str,
        force: bool,
    ) -> Result<String, String> {
        let host_id = normalize_required_id(host_id, "host_id")?;
        self.rpc_json(
            self.inner
                .refresh_host_capabilities_on_host(&host_id, force),
        )
    }

    pub fn install_cli_harness_json(
        &self,
        host_id: &str,
        harness_id: &str,
        expose_in_local_bin: bool,
    ) -> Result<String, String> {
        let host_id = normalize_required_id(host_id, "host_id")?;
        let harness_id = normalize_required_id(harness_id, "harness_id")?;
        self.rpc_json(self.inner.install_cli_harness_on_host(
            &host_id,
            harness_id,
            expose_in_local_bin,
        ))
    }

    pub fn cancel_cli_harness_install(&self, host_id: &str, job_id: &str) -> Result<(), String> {
        let host_id = normalize_required_id(host_id, "host_id")?;
        let job_id = normalize_required_id(job_id, "job_id")?;
        self.inner.run_mobile_rpc(
            self.inner
                .cancel_cli_harness_install_on_host(&host_id, job_id),
        )
    }

    pub fn uninstall_cli_harness(&self, host_id: &str, harness_id: &str) -> Result<bool, String> {
        let host_id = normalize_required_id(host_id, "host_id")?;
        let harness_id = normalize_required_id(harness_id, "harness_id")?;
        self.inner.run_mobile_rpc(
            self.inner
                .uninstall_cli_harness_on_host(&host_id, harness_id),
        )
    }
}
