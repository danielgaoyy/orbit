use super::OhosCoreFacade;
use crate::dto::{
    OhosCreateAccountSlotPayload, OhosResolveTaskRoutePayload, OhosRunQaVerificationPayload,
};
use orbit_protocol::{
    AccountFailoverPolicy, FailoverReconcileAction, ProviderKind, TaskRole, TaskRoutingPolicy,
};

fn normalize_id(value: &str, field: &str) -> Result<String, String> {
    if value.contains('\0') {
        return Err(format!("{field} cannot contain NUL bytes"));
    }
    let trimmed = value.trim();
    if trimmed.is_empty() {
        return Err(format!("{field} cannot be empty"));
    }
    Ok(trimmed.to_string())
}

fn validate_path(value: &str, field: &str) -> Result<String, String> {
    if value.contains('\0') {
        return Err(format!("{field} cannot contain NUL bytes"));
    }
    if value.trim().is_empty() {
        return Err(format!("{field} cannot be empty"));
    }
    Ok(value.to_string())
}

fn parse_provider_strict(raw: &str) -> Result<ProviderKind, String> {
    ProviderKind::from_slug(raw.trim()).ok_or_else(|| format!("unknown provider `{raw}`"))
}

impl OhosCoreFacade {
    pub fn get_task_routing_policy_json(&self, host_id: &str) -> Result<String, String> {
        let host_id = normalize_id(host_id, "host_id")?;
        let snap = self
            .inner
            .run_mobile_rpc(self.inner.get_task_routing_policy_on_host(&host_id))?;
        serde_json::to_string(&snap).map_err(|e| e.to_string())
    }

    pub fn update_task_routing_policy_json(
        &self,
        host_id: &str,
        policy_json: &str,
    ) -> Result<String, String> {
        let host_id = normalize_id(host_id, "host_id")?;
        let policy: TaskRoutingPolicy = serde_json::from_str(policy_json)
            .map_err(|e| format!("invalid task routing policy JSON: {e}"))?;
        let snap = self.inner.run_mobile_rpc(
            self.inner
                .update_task_routing_policy_on_host(&host_id, policy),
        )?;
        serde_json::to_string(&snap).map_err(|e| e.to_string())
    }

    pub fn resolve_task_route_json(&self, req_json: &str) -> Result<String, String> {
        let req: OhosResolveTaskRoutePayload = serde_json::from_str(req_json)
            .map_err(|e| format!("invalid resolve_task_route payload: {e}"))?;
        let host_id = normalize_id(&req.host_id, "host_id")?;
        let explicit_role = req
            .explicit_role
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(TaskRole::from_slug_or_custom);
        let parent_provider = match req
            .parent_provider
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            Some(raw) => Some(parse_provider_strict(raw)?),
            None => None,
        };
        let decision = self
            .inner
            .run_mobile_rpc(self.inner.resolve_task_route_on_host(
                &host_id,
                req.prompt,
                explicit_role,
                req.workspace_cwd.filter(|s| !s.trim().is_empty()),
                parent_provider,
                req.parent_model.filter(|s| !s.trim().is_empty()),
                req.parent_account_slot_id.filter(|s| !s.trim().is_empty()),
            ))?;
        serde_json::to_string(&decision).map_err(|e| e.to_string())
    }

    pub fn run_qa_verification_json(&self, req_json: &str) -> Result<String, String> {
        let req: OhosRunQaVerificationPayload = serde_json::from_str(req_json)
            .map_err(|e| format!("invalid run_qa_verification payload: {e}"))?;
        let host_id = normalize_id(&req.host_id, "host_id")?;
        let agent_id = normalize_id(&req.agent_id, "agent_id")?;
        let workspace_cwd = validate_path(&req.workspace_cwd, "workspace_cwd")?;
        let verdict = self
            .inner
            .run_mobile_rpc(self.inner.run_qa_verification_on_host(
                &host_id,
                &agent_id,
                &workspace_cwd,
                req.criteria_override,
                req.budget_override,
                req.deterministic_only,
            ))?;
        serde_json::to_string(&verdict).map_err(|e| e.to_string())
    }

    pub fn get_qa_verification_json(
        &self,
        host_id: &str,
        agent_id: &str,
    ) -> Result<String, String> {
        let host_id = normalize_id(host_id, "host_id")?;
        let agent_id = normalize_id(agent_id, "agent_id")?;
        let verdict = self
            .inner
            .run_mobile_rpc(self.inner.get_qa_verification_on_host(&host_id, &agent_id))?;
        serde_json::to_string(&verdict).map_err(|e| e.to_string())
    }

    pub fn list_account_slots_json(&self, host_id: &str) -> Result<String, String> {
        let host_id = normalize_id(host_id, "host_id")?;
        let snap = self
            .inner
            .run_mobile_rpc(self.inner.list_account_slots_on_host(&host_id))?;
        serde_json::to_string(&snap).map_err(|e| e.to_string())
    }

    pub fn create_account_slot_json(&self, req_json: &str) -> Result<String, String> {
        let req: OhosCreateAccountSlotPayload = serde_json::from_str(req_json)
            .map_err(|e| format!("invalid create_account_slot payload: {e}"))?;
        let host_id = normalize_id(&req.host_id, "host_id")?;
        let provider = parse_provider_strict(&req.provider)?;
        let label = normalize_id(&req.label, "label")?;
        let created = self
            .inner
            .run_mobile_rpc(self.inner.create_account_slot_on_host(
                &host_id,
                provider,
                &label,
                req.isolation_kind,
            ))?;
        serde_json::to_string(&created).map_err(|e| e.to_string())
    }

    pub fn delete_account_slot_json(
        &self,
        host_id: &str,
        provider: &str,
        slot_id: &str,
    ) -> Result<String, String> {
        let host_id = normalize_id(host_id, "host_id")?;
        let provider = parse_provider_strict(provider)?;
        let slot_id = normalize_id(slot_id, "slot_id")?;
        let snap = self.inner.run_mobile_rpc(
            self.inner
                .delete_account_slot_on_host(&host_id, provider, &slot_id),
        )?;
        serde_json::to_string(&snap).map_err(|e| e.to_string())
    }

    pub fn set_default_account_slot_json(
        &self,
        host_id: &str,
        provider: &str,
        slot_id: &str,
    ) -> Result<String, String> {
        let host_id = normalize_id(host_id, "host_id")?;
        let provider = parse_provider_strict(provider)?;
        let slot_id = normalize_id(slot_id, "slot_id")?;
        let snap = self.inner.run_mobile_rpc(
            self.inner
                .set_default_account_slot_on_host(&host_id, provider, &slot_id),
        )?;
        serde_json::to_string(&snap).map_err(|e| e.to_string())
    }

    pub fn set_account_failover_policy_json(
        &self,
        host_id: &str,
        policy_json: &str,
    ) -> Result<String, String> {
        let host_id = normalize_id(host_id, "host_id")?;
        let policy: AccountFailoverPolicy = serde_json::from_str(policy_json)
            .map_err(|e| format!("invalid failover policy JSON: {e}"))?;
        let snap = self.inner.run_mobile_rpc(
            self.inner
                .set_account_failover_policy_on_host(&host_id, policy),
        )?;
        serde_json::to_string(&snap).map_err(|e| e.to_string())
    }

    pub fn switch_conversation_account_json(
        &self,
        host_id: &str,
        agent_id: &str,
        target_slot_id: Option<String>,
        resume_partial_turn: bool,
    ) -> Result<String, String> {
        let host_id = normalize_id(host_id, "host_id")?;
        let agent_id = normalize_id(agent_id, "agent_id")?;
        let target = target_slot_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned);
        let switched =
            self.inner
                .run_mobile_rpc(self.inner.switch_conversation_account_on_host(
                    &host_id,
                    &agent_id,
                    target,
                    resume_partial_turn,
                ))?;
        serde_json::to_string(&switched).map_err(|e| e.to_string())
    }

    pub fn reconcile_conversation_failover_json(
        &self,
        host_id: &str,
        agent_id: &str,
        action: &str,
    ) -> Result<String, String> {
        let host_id = normalize_id(host_id, "host_id")?;
        let agent_id = normalize_id(agent_id, "agent_id")?;
        let act: FailoverReconcileAction =
            serde_json::from_value(serde_json::Value::String(action.trim().to_string()))
                .map_err(|e| format!("invalid reconcile action `{action}`: {e}"))?;
        let state = self.inner.run_mobile_rpc(
            self.inner
                .reconcile_conversation_failover_on_host(&host_id, &agent_id, act),
        )?;
        serde_json::to_string(&state).map_err(|e| e.to_string())
    }
}
