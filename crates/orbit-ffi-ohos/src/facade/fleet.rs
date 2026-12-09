use super::{
    OhosCoreFacade, from_json, parse_sidebar_filter, parse_sidebar_sort, parse_string_vec_json,
    to_json, to_json_res,
};
use crate::dto::OhosThreadPrefSeed;
use orbit_client_core::app_core::ClientThreadPref;
use orbit_client_core::contract::FleetSidebarRequest;

impl OhosCoreFacade {
    ohos_sync_json! {
        pub fn personal_agent_briefing_json(&self, primary_router_host_id: Option<String>) =>
            self.inner.personal_agent_briefing(primary_router_host_id);
        pub fn fleet_overview_json(&self) => self.inner.fleet_overview();
        pub fn bridge_info_json(&self) => self.inner.bridge_info();
        pub fn search_messages_json(&self, query: &str, limit: Option<u32>) =>
            self.inner.search_messages(query, limit.unwrap_or(20));
        pub fn host_detail_json(&self, host_id: &str) => self.inner.host_detail(host_id);
        pub fn fleet_sidebar_json(
            &self,
            sort: Option<&str>,
            filter: Option<&str>,
            query: Option<&str>,
            active_host_id: Option<&str>,
            active_agent_id: Option<&str>,
            active_cwd: Option<&str>,
        ) => self.inner.fleet_sidebar(
            parse_sidebar_sort(sort),
            parse_sidebar_filter(filter),
            query.unwrap_or(""),
            active_host_id,
            active_agent_id,
            active_cwd,
        );
        pub fn project_order_json(&self) => self.inner.project_order();
        pub fn get_ui_preferences_json(&self) => self.inner.ui_preferences();
    }

    ohos_rpc_json! {
        pub fn list_personal_agent_activity_json(&self, host_id: &str, limit: u32, since_ms: Option<i64>) =>
            self.inner.list_personal_agent_activity(host_id, limit, since_ms);
        pub fn discover_fleet_router_hosts_json(&self) => self.inner.discover_fleet_router_hosts();
        pub fn get_session_usage_json(&self, host_id: String, agent_id: String) =>
            self.inner.get_session_usage(&host_id, &agent_id);
    }

    ohos_forward! {
        pub fn discover_local_daemon_uri(&self) -> Option<String> => self.inner.discover_local_daemon_uri();
        pub fn mark_agent_seen(&self, host_id: &str, agent_id: &str, seq: u64) => self.inner.mark_agent_seen(host_id, agent_id, seq);
        pub fn mark_agent_read(&self, host_id: &str, agent_id: &str) => self.inner.mark_agent_read(host_id, agent_id);
        pub fn mark_agent_unread(&self, host_id: &str, agent_id: &str) => self.inner.mark_agent_unread(host_id, agent_id);
        pub fn set_agent_pinned(&self, host_id: &str, agent_id: &str, pinned: bool) => self.inner.set_agent_pinned(host_id, agent_id, pinned);
        pub fn toggle_pin_agent(&self, host_id: &str, agent_id: &str) -> bool => self.inner.toggle_pin_agent(host_id, agent_id);
        pub fn remove_project(&self, project_id: &str) -> Result<(), String> => self.inner.remove_project(project_id).map_err(|e| e.to_string());
        pub fn connect_all_hosts(&self) => self.inner.connect_all_hosts();
        pub fn connect_host(&self, host_id: &str) => self.inner.reconnect_host_async(host_id.to_string());
        pub fn refresh_host(&self, host_id: &str) => self.inner.refresh_host(host_id);
        pub fn refresh_quotas(&self, host_id: &str) => self.inner.refresh_quotas(host_id);
    }

    ohos_res_json! {
        pub fn get_fleet_mesh_snapshot_json(&self) => self.inner.get_fleet_mesh_snapshot();
    }

    pub fn fleet_sidebar_by_request_json(&self, req_json: &str) -> Result<String, String> {
        let req: FleetSidebarRequest = from_json(req_json)?;
        to_json(&self.inner.fleet_sidebar_by_request(&req))
    }

    pub fn seed_thread_prefs_json(&self, prefs_json: &str) -> Result<(), String> {
        let seeds: Vec<OhosThreadPrefSeed> = from_json(prefs_json)?;
        let prefs = seeds
            .into_iter()
            .map(|s| ClientThreadPref {
                host_id: s.host_id,
                agent_id: s.agent_id,
                seen_seq: s.seen_seq,
                is_pinned: s.is_pinned,
                pinned_order: s.pinned_order,
                updated_at_ms: s.updated_at_ms,
            })
            .collect();
        self.inner.seed_thread_prefs(prefs);
        Ok(())
    }

    pub fn upsert_project_json(
        &self,
        project_id: Option<&str>,
        host_id: &str,
        name: &str,
        directories_json: &str,
    ) -> Result<String, String> {
        let dirs = parse_string_vec_json(Some(directories_json))?;
        to_json_res(self.inner.upsert_project(project_id, host_id, name, dirs))
    }

    pub fn reorder_projects_json(&self, ordered_keys_json: &str) -> Result<String, String> {
        to_json_res(
            self.inner
                .reorder_projects(parse_string_vec_json(Some(ordered_keys_json))?),
        )
    }

    pub fn update_ui_preferences_json(&self, patch_json: &str) -> Result<String, String> {
        to_json_res(self.inner.update_ui_preferences(from_json(patch_json)?))
    }

    pub fn seed_ui_preferences_json(&self, patch_json: &str) -> Result<String, String> {
        to_json_res(
            self.inner
                .seed_ui_preferences_if_unset(from_json(patch_json)?),
        )
    }

    pub fn reorder_pinned_agents_json(&self, ordered_keys_json: &str) -> Result<String, String> {
        to_json_res(
            self.inner
                .reorder_pinned_agents(parse_string_vec_json(Some(ordered_keys_json))?),
        )
    }

    pub fn search_messages_remote_json(&self, req_json: String) -> Result<String, String> {
        to_json(
            &self
                .inner
                .search_messages_remote_blocking(from_json(&req_json)?),
        )
    }
}
