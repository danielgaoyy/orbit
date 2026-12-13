use super::core::OrbitHarmonyCore;
use super::{MobileRpcTask, run_mobile_job};
use napi_derive_ohos::napi;
use napi_ohos::bindgen_prelude::*;

#[napi]
impl OrbitHarmonyCore {
    #[napi]
    pub fn get_task_routing_policy_json(
        &self,
        host_id: String,
    ) -> AsyncTask<MobileRpcTask<String>> {
        run_mobile_job(&self.facade, move |facade| {
            facade.get_task_routing_policy_json(&host_id)
        })
    }

    #[napi]
    pub fn update_task_routing_policy_json(
        &self,
        host_id: String,
        policy_json: String,
    ) -> AsyncTask<MobileRpcTask<String>> {
        run_mobile_job(&self.facade, move |facade| {
            facade.update_task_routing_policy_json(&host_id, &policy_json)
        })
    }

    #[napi]
    pub fn resolve_task_route_json(&self, req_json: String) -> AsyncTask<MobileRpcTask<String>> {
        run_mobile_job(&self.facade, move |facade| {
            facade.resolve_task_route_json(&req_json)
        })
    }

    #[napi]
    pub fn list_account_slots_json(&self, host_id: String) -> AsyncTask<MobileRpcTask<String>> {
        run_mobile_job(&self.facade, move |facade| {
            facade.list_account_slots_json(&host_id)
        })
    }

    #[napi]
    pub fn create_account_slot_json(&self, req_json: String) -> AsyncTask<MobileRpcTask<String>> {
        run_mobile_job(&self.facade, move |facade| {
            facade.create_account_slot_json(&req_json)
        })
    }

    #[napi]
    pub fn delete_account_slot_json(
        &self,
        host_id: String,
        provider: String,
        slot_id: String,
    ) -> AsyncTask<MobileRpcTask<String>> {
        run_mobile_job(&self.facade, move |facade| {
            facade.delete_account_slot_json(&host_id, &provider, &slot_id)
        })
    }

    #[napi]
    pub fn set_default_account_slot_json(
        &self,
        host_id: String,
        provider: String,
        slot_id: String,
    ) -> AsyncTask<MobileRpcTask<String>> {
        run_mobile_job(&self.facade, move |facade| {
            facade.set_default_account_slot_json(&host_id, &provider, &slot_id)
        })
    }

    #[napi]
    pub fn set_account_failover_policy_json(
        &self,
        host_id: String,
        policy_json: String,
    ) -> AsyncTask<MobileRpcTask<String>> {
        run_mobile_job(&self.facade, move |facade| {
            facade.set_account_failover_policy_json(&host_id, &policy_json)
        })
    }

    #[napi]
    pub fn switch_conversation_account_json(
        &self,
        host_id: String,
        agent_id: String,
        target_slot_id: Option<String>,
        resume_partial_turn: bool,
    ) -> AsyncTask<MobileRpcTask<String>> {
        run_mobile_job(&self.facade, move |facade| {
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
        host_id: String,
        agent_id: String,
        action: String,
    ) -> AsyncTask<MobileRpcTask<String>> {
        run_mobile_job(&self.facade, move |facade| {
            facade.reconcile_conversation_failover_json(&host_id, &agent_id, &action)
        })
    }

    #[napi]
    pub fn refresh_recommended_task_routing_json(
        &self,
        host_id: String,
        source_url: Option<String>,
        reset_custom_overrides: bool,
    ) -> AsyncTask<MobileRpcTask<String>> {
        run_mobile_job(&self.facade, move |facade| {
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
        host_id: String,
        include_acp: bool,
    ) -> AsyncTask<MobileRpcTask<String>> {
        run_mobile_job(&self.facade, move |facade| {
            facade.list_cli_harnesses_json(&host_id, include_acp)
        })
    }

    #[napi]
    pub fn update_cli_harnesses_json(
        &self,
        host_id: String,
        harness_ids_json: String,
        include_acp: bool,
        refresh_models: bool,
    ) -> AsyncTask<MobileRpcTask<String>> {
        run_mobile_job(&self.facade, move |facade| {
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
        host_id: String,
        force_refresh: bool,
    ) -> AsyncTask<MobileRpcTask<String>> {
        run_mobile_job(&self.facade, move |facade| {
            facade.refresh_provider_models_now_json(&host_id, force_refresh)
        })
    }
}
