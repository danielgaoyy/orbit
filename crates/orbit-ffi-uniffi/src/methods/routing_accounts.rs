#[uniffi::export]
impl OrbitMobileCore {
    // --- 10-Role Task Routing, QA Verification & Multi-Account Failover ---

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

    pub fn run_qa_verification_json(
        &self,
        host_id: String,
        agent_id: String,
        workspace_cwd: String,
        criteria_json: Option<String>,
        budget_json: Option<String>,
        deterministic_only: bool,
    ) -> Result<String, FfiOrbitError> {
        let host_id = harmony_parity::normalize_required_id(&host_id, "host_id")?;
        let agent_id = harmony_parity::normalize_required_id(&agent_id, "agent_id")?;
        let workspace_cwd =
            harmony_parity::validate_required_path(&workspace_cwd, "workspace_cwd")?;
        let criteria = ffi_from_opt_json!(criteria_json, Vec<QaCheckCriterion>, "criteria JSON");
        let budget = ffi_from_opt_json!(budget_json, QaBudget, "budget JSON");
        ffi_to_json!(self.rpc_raw(self.inner.run_qa_verification_on_host(
            &host_id,
            &agent_id,
            &workspace_cwd,
            criteria,
            budget,
            deterministic_only,
        ))?)
    }

    pub fn get_qa_verification_json(
        &self,
        host_id: String,
        agent_id: String,
    ) -> Result<String, FfiOrbitError> {
        let host_id = harmony_parity::normalize_required_id(&host_id, "host_id")?;
        let agent_id = harmony_parity::normalize_required_id(&agent_id, "agent_id")?;
        ffi_to_json!(self.rpc_raw(self.inner.get_qa_verification_on_host(&host_id, &agent_id))?)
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
}
