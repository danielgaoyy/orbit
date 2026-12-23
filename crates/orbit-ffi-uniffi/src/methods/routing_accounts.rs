#[uniffi::export]
impl OrbitMobileCore {
    // --- 10-Role Task Routing & Multi-Account Failover ---

    pub fn get_task_routing_policy_json(&self, host_id: String) -> Result<String, FfiOrbitError> {
        let host_id = harmony_parity::normalize_required_id(&host_id, "host_id")?;
        ffi_to_json!(self.rpc_raw(self.inner.get_task_routing_policy_on_host(&host_id))?)
    }

    pub fn update_task_routing_policy_json(
        &self,
        host_id: String,
        policy_json: String,
    ) -> Result<String, FfiOrbitError> {
        let host_id = harmony_parity::normalize_required_id(&host_id, "host_id")?;
        let policy = ffi_from_json!(&policy_json, TaskRoutingPolicy, "task routing policy JSON")?;
        ffi_to_json!(self.rpc_raw(
            self.inner
                .update_task_routing_policy_on_host(&host_id, policy)
        )?)
    }

    #[allow(clippy::too_many_arguments)]
    pub fn resolve_task_route_json(
        &self,
        host_id: String,
        prompt: String,
        explicit_role: Option<String>,
        workspace_cwd: Option<String>,
        parent_provider: Option<String>,
        parent_model: Option<String>,
        parent_account_slot_id: Option<String>,
    ) -> Result<String, FfiOrbitError> {
        let host_id = harmony_parity::normalize_required_id(&host_id, "host_id")?;
        let role = opt_trimmed(explicit_role).map(|s| TaskRole::from_slug_or_custom(&s));
        let parent_prov = opt_trimmed(parent_provider)
            .map(|raw| parse_provider(&raw))
            .transpose()?;
        ffi_to_json!(self.rpc_raw(self.inner.resolve_task_route_on_host(
            &host_id,
            prompt,
            role,
            workspace_cwd.filter(|s| !s.trim().is_empty()),
            parent_prov,
            parent_model.filter(|s| !s.trim().is_empty()),
            parent_account_slot_id.filter(|s| !s.trim().is_empty()),
        ))?)
    }

    pub fn list_account_slots(
        &self,
        host_id: String,
    ) -> Result<FfiAccountSlotsSnapshot, FfiOrbitError> {
        let host_id = harmony_parity::normalize_required_id(&host_id, "host_id")?;
        Ok(self
            .rpc_raw(self.inner.list_account_slots_on_host(&host_id))?
            .into())
    }

    pub fn list_account_slots_json(&self, host_id: String) -> Result<String, FfiOrbitError> {
        let host_id = harmony_parity::normalize_required_id(&host_id, "host_id")?;
        ffi_to_json!(self.rpc_raw(self.inner.list_account_slots_on_host(&host_id))?)
    }

    pub fn create_account_slot_json(
        &self,
        host_id: String,
        provider: String,
        label: String,
        isolation_kind: Option<String>,
    ) -> Result<String, FfiOrbitError> {
        let host_id = harmony_parity::normalize_required_id(&host_id, "host_id")?;
        let prov = parse_provider(&provider)?;
        let isolation = opt_trimmed(isolation_kind)
            .map(|raw| {
                serde_json::from_value::<AccountIsolationKind>(serde_json::Value::String(
                    raw.clone(),
                ))
                .map_err(|e| ffi_err(format!("invalid isolation_kind `{raw}`: {e}")))
            })
            .transpose()?;
        ffi_to_json!(self.rpc_raw(
            self.inner
                .create_account_slot_on_host(&host_id, prov, &label, isolation)
        )?)
    }

    pub fn delete_account_slot_json(
        &self,
        host_id: String,
        provider: String,
        slot_id: String,
    ) -> Result<String, FfiOrbitError> {
        let host_id = harmony_parity::normalize_required_id(&host_id, "host_id")?;
        let prov = parse_provider(&provider)?;
        let slot_id = harmony_parity::normalize_required_id(&slot_id, "slot_id")?;
        ffi_to_json!(self.rpc_raw(
            self.inner
                .delete_account_slot_on_host(&host_id, prov, &slot_id)
        )?)
    }

    pub fn set_default_account_slot_json(
        &self,
        host_id: String,
        provider: String,
        slot_id: String,
    ) -> Result<String, FfiOrbitError> {
        let host_id = harmony_parity::normalize_required_id(&host_id, "host_id")?;
        let prov = parse_provider(&provider)?;
        let slot_id = harmony_parity::normalize_required_id(&slot_id, "slot_id")?;
        ffi_to_json!(self.rpc_raw(
            self.inner
                .set_default_account_slot_on_host(&host_id, prov, &slot_id)
        )?)
    }

    pub fn set_default_account_slot_with_scope_json(
        &self,
        host_id: String,
        provider: String,
        slot_id: String,
        migration_scope: Option<String>,
    ) -> Result<String, FfiOrbitError> {
        let host_id = harmony_parity::normalize_required_id(&host_id, "host_id")?;
        let prov = parse_provider(&provider)?;
        let slot_id = harmony_parity::normalize_required_id(&slot_id, "slot_id")?;
        let scope = match opt_trimmed(migration_scope) {
            Some(raw) => Some(
                serde_json::from_value::<orbit_protocol::AccountSwitchMigrationScope>(
                    serde_json::Value::String(raw.clone()),
                )
                .map_err(|e| ffi_err(format!("invalid migration_scope `{raw}`: {e}")))?,
            ),
            None => None,
        };
        ffi_to_json!(self.rpc_raw(
            self.inner
                .set_default_account_slot_with_scope_on_host(&host_id, prov, &slot_id, scope)
        )?)
    }

    pub fn rename_account_slot_json(
        &self,
        host_id: String,
        provider: String,
        slot_id: String,
        label: String,
    ) -> Result<String, FfiOrbitError> {
        let host_id = harmony_parity::normalize_required_id(&host_id, "host_id")?;
        let prov = parse_provider(&provider)?;
        let slot_id = harmony_parity::normalize_required_id(&slot_id, "slot_id")?;
        let label = harmony_parity::normalize_required_id(&label, "label")?;
        ffi_to_json!(self.rpc_raw(
            self.inner
                .rename_account_slot_on_host(&host_id, prov, &slot_id, &label)
        )?)
    }

    pub fn set_account_failover_policy_json(
        &self,
        host_id: String,
        policy_json: String,
    ) -> Result<String, FfiOrbitError> {
        let host_id = harmony_parity::normalize_required_id(&host_id, "host_id")?;
        let policy = ffi_from_json!(&policy_json, AccountFailoverPolicy, "failover policy JSON")?;
        ffi_to_json!(self.rpc_raw(
            self.inner
                .set_account_failover_policy_on_host(&host_id, policy)
        )?)
    }

    pub fn switch_conversation_account_json(
        &self,
        host_id: String,
        agent_id: String,
        target_slot_id: Option<String>,
        resume_partial_turn: bool,
    ) -> Result<String, FfiOrbitError> {
        let host_id = harmony_parity::normalize_required_id(&host_id, "host_id")?;
        let agent_id = harmony_parity::normalize_required_id(&agent_id, "agent_id")?;
        ffi_to_json!(self.rpc_raw(self.inner.switch_conversation_account_on_host(
            &host_id,
            &agent_id,
            opt_trimmed(target_slot_id),
            resume_partial_turn,
        ))?)
    }

    pub fn switch_conversation_account_with_timing_json(
        &self,
        host_id: String,
        agent_id: String,
        target_slot_id: Option<String>,
        resume_partial_turn: bool,
        timing: Option<String>,
    ) -> Result<String, FfiOrbitError> {
        let host_id = harmony_parity::normalize_required_id(&host_id, "host_id")?;
        let agent_id = harmony_parity::normalize_required_id(&agent_id, "agent_id")?;
        let parsed_timing: Option<orbit_protocol::AccountSwitchTiming> = opt_trimmed(timing)
            .map(|raw| {
                serde_json::from_value(serde_json::Value::String(raw.clone()))
                    .map_err(|e| ffi_err(format!("invalid switch timing `{raw}`: {e}")))
            })
            .transpose()?;
        ffi_to_json!(self.rpc_raw(
            self.inner.switch_conversation_account_with_timing_on_host(
                &host_id,
                &agent_id,
                opt_trimmed(target_slot_id),
                resume_partial_turn,
                parsed_timing,
            )
        )?)
    }

    pub fn reconcile_conversation_failover_json(
        &self,
        host_id: String,
        agent_id: String,
        action: String,
    ) -> Result<String, FfiOrbitError> {
        let host_id = harmony_parity::normalize_required_id(&host_id, "host_id")?;
        let agent_id = harmony_parity::normalize_required_id(&agent_id, "agent_id")?;
        let act: FailoverReconcileAction = serde_json::from_value(serde_json::Value::String(
            action.trim().to_string(),
        ))
        .map_err(|e| ffi_err(format!("invalid reconcile action `{action}`: {e}")))?;
        ffi_to_json!(self.rpc_raw(
            self.inner
                .reconcile_conversation_failover_on_host(&host_id, &agent_id, act)
        )?)
    }

    pub fn refresh_recommended_task_routing_json(
        &self,
        host_id: String,
        source_url: Option<String>,
        reset_custom_overrides: bool,
    ) -> Result<String, FfiOrbitError> {
        let host_id = harmony_parity::normalize_required_id(&host_id, "host_id")?;
        ffi_to_json!(self.rpc_raw(self.inner.refresh_recommended_task_routing_on_host(
            &host_id,
            opt_trimmed(source_url),
            reset_custom_overrides,
        ))?)
    }

    pub fn list_cli_harnesses_json(
        &self,
        host_id: String,
        include_acp: bool,
    ) -> Result<String, FfiOrbitError> {
        let host_id = harmony_parity::normalize_required_id(&host_id, "host_id")?;
        ffi_to_json!(self.rpc_raw(self.inner.list_cli_harnesses_on_host(&host_id, include_acp))?)
    }

    pub fn update_cli_harnesses_json(
        &self,
        host_id: String,
        harness_ids_json: String,
        include_acp: bool,
        refresh_models: bool,
    ) -> Result<String, FfiOrbitError> {
        let host_id = harmony_parity::normalize_required_id(&host_id, "host_id")?;
        let harness_ids: Vec<String> = if harness_ids_json.trim().is_empty() {
            Vec::new()
        } else {
            ffi_from_json!(&harness_ids_json, Vec<String>, "harness_ids JSON array")?
        };
        ffi_to_json!(self.rpc_raw(self.inner.update_cli_harnesses_on_host(
            &host_id,
            harness_ids,
            include_acp,
            refresh_models,
        ))?)
    }

    pub fn refresh_provider_models_now_json(
        &self,
        host_id: String,
        force_refresh: bool,
    ) -> Result<String, FfiOrbitError> {
        let host_id = harmony_parity::normalize_required_id(&host_id, "host_id")?;
        ffi_to_json!(self.rpc_raw(
            self.inner
                .refresh_provider_models_now_on_host(&host_id, force_refresh)
        )?)
    }

    pub fn refresh_host_capabilities_json(
        &self,
        host_id: String,
        force: bool,
    ) -> Result<String, FfiOrbitError> {
        let host_id = harmony_parity::normalize_required_id(&host_id, "host_id")?;
        ffi_to_json!(self.rpc_raw(
            self.inner
                .refresh_host_capabilities_on_host(&host_id, force)
        )?)
    }

    pub fn install_cli_harness_json(
        &self,
        host_id: String,
        harness_id: String,
        expose_in_local_bin: bool,
    ) -> Result<String, FfiOrbitError> {
        let host_id = harmony_parity::normalize_required_id(&host_id, "host_id")?;
        let harness_id = harmony_parity::normalize_required_id(&harness_id, "harness_id")?;
        ffi_to_json!(self.rpc_raw(self.inner.install_cli_harness_on_host(
            &host_id,
            harness_id,
            expose_in_local_bin,
        ))?)
    }

    pub fn cancel_cli_harness_install(
        &self,
        host_id: String,
        job_id: String,
    ) -> Result<(), FfiOrbitError> {
        let host_id = harmony_parity::normalize_required_id(&host_id, "host_id")?;
        let job_id = harmony_parity::normalize_required_id(&job_id, "job_id")?;
        self.rpc_raw(
            self.inner
                .cancel_cli_harness_install_on_host(&host_id, job_id),
        )
    }

    pub fn uninstall_cli_harness(
        &self,
        host_id: String,
        harness_id: String,
    ) -> Result<bool, FfiOrbitError> {
        let host_id = harmony_parity::normalize_required_id(&host_id, "host_id")?;
        let harness_id = harmony_parity::normalize_required_id(&harness_id, "harness_id")?;
        self.rpc_raw(
            self.inner
                .uninstall_cli_harness_on_host(&host_id, harness_id),
        )
    }
}
