use super::core::OrbitHarmonyCore;
use super::run_mobile_deferred;
use napi_derive_ohos::napi;
use napi_ohos::bindgen_prelude::*;

#[napi]
impl OrbitHarmonyCore {
    #[napi]
    pub fn get_task_routing_policy_json(
        &self,
        env: Env,
        host_id: String,
    ) -> Result<PromiseRaw<'_, String>> {
        run_mobile_deferred(env, &self.facade, move |facade| {
            facade.get_task_routing_policy_json(&host_id)
        })
    }

    #[napi]
    pub fn update_task_routing_policy_json(
        &self,
        env: Env,
        host_id: String,
        policy_json: String,
    ) -> Result<PromiseRaw<'_, String>> {
        run_mobile_deferred(env, &self.facade, move |facade| {
            facade.update_task_routing_policy_json(&host_id, &policy_json)
        })
    }

    #[napi]
    pub fn resolve_task_route_json(
        &self,
        env: Env,
        req_json: String,
    ) -> Result<PromiseRaw<'_, String>> {
        run_mobile_deferred(env, &self.facade, move |facade| {
            facade.resolve_task_route_json(&req_json)
        })
    }

    #[napi]
    pub fn list_account_slots_json(
        &self,
        env: Env,
        host_id: String,
    ) -> Result<PromiseRaw<'_, String>> {
        run_mobile_deferred(env, &self.facade, move |facade| {
            facade.list_account_slots_json(&host_id)
        })
    }

    #[napi]
    pub fn create_account_slot_json(
        &self,
        env: Env,
        req_json: String,
    ) -> Result<PromiseRaw<'_, String>> {
        run_mobile_deferred(env, &self.facade, move |facade| {
            facade.create_account_slot_json(&req_json)
        })
    }

    #[napi]
    pub fn delete_account_slot_json(
        &self,
        env: Env,
        host_id: String,
        provider: String,
        slot_id: String,
    ) -> Result<PromiseRaw<'_, String>> {
        run_mobile_deferred(env, &self.facade, move |facade| {
            facade.delete_account_slot_json(&host_id, &provider, &slot_id)
        })
    }

    #[napi]
    pub fn set_default_account_slot_json(
        &self,
        env: Env,
        host_id: String,
        provider: String,
        slot_id: String,
    ) -> Result<PromiseRaw<'_, String>> {
        run_mobile_deferred(env, &self.facade, move |facade| {
            facade.set_default_account_slot_json(&host_id, &provider, &slot_id)
        })
    }

    #[napi]
    pub fn set_default_account_slot_with_scope_json(
        &self,
        env: Env,
        host_id: String,
        provider: String,
        slot_id: String,
        migration_scope: Option<String>,
    ) -> Result<PromiseRaw<'_, String>> {
        run_mobile_deferred(env, &self.facade, move |facade| {
            facade.set_default_account_slot_with_scope_json(
                &host_id,
                &provider,
                &slot_id,
                migration_scope,
            )
        })
    }

    #[napi]
    pub fn rename_account_slot_json(
        &self,
        env: Env,
        host_id: String,
        provider: String,
        slot_id: String,
        label: String,
    ) -> Result<PromiseRaw<'_, String>> {
        run_mobile_deferred(env, &self.facade, move |facade| {
            facade.rename_account_slot_json(&host_id, &provider, &slot_id, &label)
        })
    }

    #[napi]
    pub fn set_account_failover_policy_json(
        &self,
        env: Env,
        host_id: String,
        policy_json: String,
    ) -> Result<PromiseRaw<'_, String>> {
        run_mobile_deferred(env, &self.facade, move |facade| {
            facade.set_account_failover_policy_json(&host_id, &policy_json)
        })
    }

    #[napi]
    pub fn switch_conversation_account_json(
        &self,
        env: Env,
        host_id: String,
        agent_id: String,
        target_slot_id: Option<String>,
        resume_partial_turn: bool,
    ) -> Result<PromiseRaw<'_, String>> {
        run_mobile_deferred(env, &self.facade, move |facade| {
            facade.switch_conversation_account_json(
                &host_id,
                &agent_id,
                target_slot_id,
                resume_partial_turn,
            )
        })
    }

    #[napi]
    pub fn reconcile_conversation_failover_json(
        &self,
        env: Env,
        host_id: String,
        agent_id: String,
        action: String,
    ) -> Result<PromiseRaw<'_, String>> {
        run_mobile_deferred(env, &self.facade, move |facade| {
            facade.reconcile_conversation_failover_json(&host_id, &agent_id, &action)
        })
    }

    #[napi]
    pub fn refresh_recommended_task_routing_json(
        &self,
        env: Env,
        host_id: String,
        source_url: Option<String>,
        reset_custom_overrides: bool,
    ) -> Result<PromiseRaw<'_, String>> {
        run_mobile_deferred(env, &self.facade, move |facade| {
            facade.refresh_recommended_task_routing_json(
                &host_id,
                source_url,
                reset_custom_overrides,
            )
        })
    }

    #[napi]
    pub fn list_cli_harnesses_json(
        &self,
        env: Env,
        host_id: String,
        include_acp: bool,
    ) -> Result<PromiseRaw<'_, String>> {
        run_mobile_deferred(env, &self.facade, move |facade| {
            facade.list_cli_harnesses_json(&host_id, include_acp)
        })
    }

    #[napi]
    pub fn update_cli_harnesses_json(
        &self,
        env: Env,
        host_id: String,
        harness_ids_json: String,
        include_acp: bool,
        refresh_models: bool,
    ) -> Result<PromiseRaw<'_, String>> {
        run_mobile_deferred(env, &self.facade, move |facade| {
            facade.update_cli_harnesses_json(
                &host_id,
                &harness_ids_json,
                include_acp,
                refresh_models,
            )
        })
    }

    #[napi]
    pub fn refresh_provider_models_now_json(
        &self,
        env: Env,
        host_id: String,
        force_refresh: bool,
    ) -> Result<PromiseRaw<'_, String>> {
        run_mobile_deferred(env, &self.facade, move |facade| {
            facade.refresh_provider_models_now_json(&host_id, force_refresh)
        })
    }

    #[napi]
    pub fn refresh_host_capabilities_json(
        &self,
        env: Env,
        host_id: String,
        force: bool,
    ) -> Result<PromiseRaw<'_, String>> {
        run_mobile_deferred(env, &self.facade, move |facade| {
            facade.refresh_host_capabilities_json(&host_id, force)
        })
    }

    #[napi]
    pub fn install_cli_harness_json(
        &self,
        env: Env,
        host_id: String,
        harness_id: String,
        expose_in_local_bin: bool,
    ) -> Result<PromiseRaw<'_, String>> {
        run_mobile_deferred(env, &self.facade, move |facade| {
            facade.install_cli_harness_json(&host_id, &harness_id, expose_in_local_bin)
        })
    }

    #[napi]
    pub fn cancel_cli_harness_install(
        &self,
        env: Env,
        host_id: String,
        job_id: String,
    ) -> Result<PromiseRaw<'_, ()>> {
        run_mobile_deferred(env, &self.facade, move |facade| {
            facade.cancel_cli_harness_install(&host_id, &job_id)
        })
    }

    #[napi]
    pub fn uninstall_cli_harness(
        &self,
        env: Env,
        host_id: String,
        harness_id: String,
    ) -> Result<PromiseRaw<'_, bool>> {
        run_mobile_deferred(env, &self.facade, move |facade| {
            facade.uninstall_cli_harness(&host_id, &harness_id)
        })
    }
}
