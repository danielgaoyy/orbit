#[uniffi::export]
impl OrbitMobileCore {
    // --- 10-Role Task Routing, QA Verification & Multi-Account Failover ---

    pub fn get_task_routing_policy_json(&self, host_id: String) -> Result<String, FfiOrbitError> {
        let host_id = harmony_parity::normalize_required_id(&host_id, "host_id")?;
        let view = self
            .inner
            .run_mobile_rpc(self.inner.get_task_routing_policy_on_host(&host_id))
            .map_err(|detail| FfiOrbitError::Core { detail })?;
        serde_json::to_string(&view).map_err(|e| FfiOrbitError::Core {
            detail: e.to_string(),
        })
    }

    pub fn update_task_routing_policy_json(
        &self,
        host_id: String,
        policy_json: String,
    ) -> Result<String, FfiOrbitError> {
        let host_id = harmony_parity::normalize_required_id(&host_id, "host_id")?;
        let policy: TaskRoutingPolicy =
            serde_json::from_str(&policy_json).map_err(|e| FfiOrbitError::Core {
                detail: format!("invalid task routing policy JSON: {e}"),
            })?;
        let view = self
            .inner
            .run_mobile_rpc(
                self.inner
                    .update_task_routing_policy_on_host(&host_id, policy),
            )
            .map_err(|detail| FfiOrbitError::Core { detail })?;
        serde_json::to_string(&view).map_err(|e| FfiOrbitError::Core {
            detail: e.to_string(),
        })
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
        let role = explicit_role
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(TaskRole::from_slug_or_custom);
        let parent_prov = match parent_provider
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            Some(raw) => Some(
                ProviderKind::from_slug(raw).ok_or_else(|| FfiOrbitError::Core {
                    detail: format!("unknown provider `{raw}`"),
                })?,
            ),
            None => None,
        };
        let decision = self
            .inner
            .run_mobile_rpc(self.inner.resolve_task_route_on_host(
                &host_id,
                prompt,
                role,
                workspace_cwd.filter(|s| !s.trim().is_empty()),
                parent_prov,
                parent_model.filter(|s| !s.trim().is_empty()),
                parent_account_slot_id.filter(|s| !s.trim().is_empty()),
            ))
            .map_err(|detail| FfiOrbitError::Core { detail })?;
        serde_json::to_string(&decision).map_err(|e| FfiOrbitError::Core {
            detail: e.to_string(),
        })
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
        let criteria =
            match criteria_json
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                Some(raw) => Some(serde_json::from_str::<Vec<QaCheckCriterion>>(raw).map_err(
                    |e| FfiOrbitError::Core {
                        detail: format!("invalid criteria JSON: {e}"),
                    },
                )?),
                None => None,
            };
        let budget =
            match budget_json
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                Some(raw) => Some(serde_json::from_str::<QaBudget>(raw).map_err(|e| {
                    FfiOrbitError::Core {
                        detail: format!("invalid budget JSON: {e}"),
                    }
                })?),
                None => None,
            };
        let verdict = self
            .inner
            .run_mobile_rpc(self.inner.run_qa_verification_on_host(
                &host_id,
                &agent_id,
                &workspace_cwd,
                criteria,
                budget,
                deterministic_only,
            ))
            .map_err(|detail| FfiOrbitError::Core { detail })?;
        serde_json::to_string(&verdict).map_err(|e| FfiOrbitError::Core {
            detail: e.to_string(),
        })
    }

    pub fn get_qa_verification_json(
        &self,
        host_id: String,
        agent_id: String,
    ) -> Result<String, FfiOrbitError> {
        let host_id = harmony_parity::normalize_required_id(&host_id, "host_id")?;
        let agent_id = harmony_parity::normalize_required_id(&agent_id, "agent_id")?;
        let verdict = self
            .inner
            .run_mobile_rpc(self.inner.get_qa_verification_on_host(&host_id, &agent_id))
            .map_err(|detail| FfiOrbitError::Core { detail })?;
        serde_json::to_string(&verdict).map_err(|e| FfiOrbitError::Core {
            detail: e.to_string(),
        })
    }

    pub fn list_account_slots_json(&self, host_id: String) -> Result<String, FfiOrbitError> {
        let host_id = harmony_parity::normalize_required_id(&host_id, "host_id")?;
        let snap = self
            .inner
            .run_mobile_rpc(self.inner.list_account_slots_on_host(&host_id))
            .map_err(|detail| FfiOrbitError::Core { detail })?;
        serde_json::to_string(&snap).map_err(|e| FfiOrbitError::Core {
            detail: e.to_string(),
        })
    }

    pub fn create_account_slot_json(
        &self,
        host_id: String,
        provider: String,
        label: String,
        isolation_kind: Option<String>,
    ) -> Result<String, FfiOrbitError> {
        let host_id = harmony_parity::normalize_required_id(&host_id, "host_id")?;
        let prov = ProviderKind::from_slug(provider.trim()).ok_or_else(|| FfiOrbitError::Core {
            detail: format!("unknown provider `{provider}`"),
        })?;
        let isolation = match isolation_kind
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            Some(raw) => Some(
                serde_json::from_value::<AccountIsolationKind>(serde_json::Value::String(
                    raw.to_string(),
                ))
                .map_err(|e| FfiOrbitError::Core {
                    detail: format!("invalid isolation_kind `{raw}`: {e}"),
                })?,
            ),
            None => None,
        };
        let created = self
            .inner
            .run_mobile_rpc(
                self.inner
                    .create_account_slot_on_host(&host_id, prov, &label, isolation),
            )
            .map_err(|detail| FfiOrbitError::Core { detail })?;
        serde_json::to_string(&created).map_err(|e| FfiOrbitError::Core {
            detail: e.to_string(),
        })
    }

    pub fn delete_account_slot_json(
        &self,
        host_id: String,
        provider: String,
        slot_id: String,
    ) -> Result<String, FfiOrbitError> {
        let host_id = harmony_parity::normalize_required_id(&host_id, "host_id")?;
        let prov = ProviderKind::from_slug(provider.trim()).ok_or_else(|| FfiOrbitError::Core {
            detail: format!("unknown provider `{provider}`"),
        })?;
        let slot_id = harmony_parity::normalize_required_id(&slot_id, "slot_id")?;
        let snap = self
            .inner
            .run_mobile_rpc(
                self.inner
                    .delete_account_slot_on_host(&host_id, prov, &slot_id),
            )
            .map_err(|detail| FfiOrbitError::Core { detail })?;
        serde_json::to_string(&snap).map_err(|e| FfiOrbitError::Core {
            detail: e.to_string(),
        })
    }

    pub fn set_default_account_slot_json(
        &self,
        host_id: String,
        provider: String,
        slot_id: String,
    ) -> Result<String, FfiOrbitError> {
        let host_id = harmony_parity::normalize_required_id(&host_id, "host_id")?;
        let prov = ProviderKind::from_slug(provider.trim()).ok_or_else(|| FfiOrbitError::Core {
            detail: format!("unknown provider `{provider}`"),
        })?;
        let slot_id = harmony_parity::normalize_required_id(&slot_id, "slot_id")?;
        let snap = self
            .inner
            .run_mobile_rpc(
                self.inner
                    .set_default_account_slot_on_host(&host_id, prov, &slot_id),
            )
            .map_err(|detail| FfiOrbitError::Core { detail })?;
        serde_json::to_string(&snap).map_err(|e| FfiOrbitError::Core {
            detail: e.to_string(),
        })
    }

    pub fn set_account_failover_policy_json(
        &self,
        host_id: String,
        policy_json: String,
    ) -> Result<String, FfiOrbitError> {
        let host_id = harmony_parity::normalize_required_id(&host_id, "host_id")?;
        let policy: AccountFailoverPolicy =
            serde_json::from_str(&policy_json).map_err(|e| FfiOrbitError::Core {
                detail: format!("invalid failover policy JSON: {e}"),
            })?;
        let snap = self
            .inner
            .run_mobile_rpc(
                self.inner
                    .set_account_failover_policy_on_host(&host_id, policy),
            )
            .map_err(|detail| FfiOrbitError::Core { detail })?;
        serde_json::to_string(&snap).map_err(|e| FfiOrbitError::Core {
            detail: e.to_string(),
        })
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
        let target = target_slot_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned);
        let switched = self
            .inner
            .run_mobile_rpc(self.inner.switch_conversation_account_on_host(
                &host_id,
                &agent_id,
                target,
                resume_partial_turn,
            ))
            .map_err(|detail| FfiOrbitError::Core { detail })?;
        serde_json::to_string(&switched).map_err(|e| FfiOrbitError::Core {
            detail: e.to_string(),
        })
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
        .map_err(|e| FfiOrbitError::Core {
            detail: format!("invalid reconcile action `{action}`: {e}"),
        })?;
        let fstate = self
            .inner
            .run_mobile_rpc(
                self.inner
                    .reconcile_conversation_failover_on_host(&host_id, &agent_id, act),
            )
            .map_err(|detail| FfiOrbitError::Core { detail })?;
        serde_json::to_string(&fstate).map_err(|e| FfiOrbitError::Core {
            detail: e.to_string(),
        })
    }
}
