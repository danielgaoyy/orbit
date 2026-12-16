use super::{OhosCoreFacade, from_json, to_json_res};
use orbit_client_core::app_core::RegisterPushDeviceRequest;
use orbit_client_core::cloud_sync::CloudAuthProvider;

impl OhosCoreFacade {
    // --- End-to-End Encrypted Cloud Sync & Native Mobile Background Push ---

    ohos_sync_json! {
        pub fn cloud_sync_status_json(&self) => self.inner.cloud_sync_status();
        pub fn cloud_sync_get_preferences_json(&self) => self.inner.cloud_sync_get_preferences();
        pub fn push_registration_status_json(&self) => self.inner.push_registration_status();
    }

    ohos_res_json! {
        pub fn cloud_sync_set_server_url_json(&self, server_url: Option<String>) =>
            self.inner.cloud_sync_set_server_url(server_url);
        pub fn cloud_sync_set_auto_sync_json(&self, enabled: bool) =>
            self.inner.cloud_sync_set_auto_sync(enabled);
        pub fn cloud_sync_poll_auth_flow_json(&self, flow_id: &str, poll_secret: &str, server_url_override: Option<String>) =>
            self.inner.cloud_sync_poll_auth_flow(flow_id, poll_secret, server_url_override);
        pub fn cloud_sync_unlock_with_passphrase_json(&self, passphrase: &str) =>
            self.inner.cloud_sync_unlock_with_passphrase(passphrase);
        pub fn cloud_sync_now_json(&self) => self.inner.cloud_sync_now();
        pub fn cloud_sync_import_device_link_uri_json(&self, uri: &str) =>
            self.inner.cloud_sync_import_device_link_uri(uri);
        pub fn cloud_sync_enable_manual_passphrase_json(&self, passphrase: &str) =>
            self.inner.cloud_sync_enable_manual_passphrase(passphrase);
        pub fn cloud_sync_set_manual_passphrase_mode_json(&self, require_manual: bool) =>
            self.inner.cloud_sync_set_manual_passphrase_mode(require_manual);
        pub fn cloud_sync_logout_json(&self, clear_local_hosts: bool) =>
            self.inner.cloud_sync_logout(clear_local_hosts);
        pub fn unregister_push_device_json(&self, host_id: &str, device_id: &str) =>
            self.inner.unregister_push_device_blocking(host_id, device_id);
        pub fn list_push_devices_json(&self, host_id: &str) =>
            self.inner.list_push_devices_blocking(host_id);
        pub fn register_push_token_json(&self, platform: String, token: String) =>
            self.inner.register_push_token(platform, token);
    }

    ohos_forward! {
        pub fn cloud_sync_generate_passphrase(&self) -> String => self.inner.cloud_sync_generate_passphrase();
        pub fn cloud_sync_export_device_link_uri(&self) -> Result<String, String> =>
            self.inner.cloud_sync_export_device_link_uri().map_err(|e| e.to_string());
        pub fn unregister_push_token(&self, platform: String) -> Result<(), String> =>
            self.inner.unregister_push_token(platform);
    }

    ohos_rpc_json! {
        pub fn test_push_notification_json(&self, host_id: String, device_id: Option<String>) =>
            self.inner.test_push_notification_on_host(&host_id, device_id);
        pub fn register_live_activity_token_json(
            &self,
            host_id: String,
            device_id: String,
            live_activity_token: Option<String>,
        ) => self.inner.register_live_activity_token(&host_id, device_id, live_activity_token);
    }

    pub fn cloud_sync_start_auth_flow_json(
        &self,
        provider: &str,
        server_url_override: Option<String>,
    ) -> Result<String, String> {
        let parsed = CloudAuthProvider::parse(provider).map_err(|e| e.to_string())?;
        to_json_res(
            self.inner
                .cloud_sync_start_auth_flow(parsed, server_url_override),
        )
    }

    pub fn cloud_sync_update_preferences_json(&self, patch_json: &str) -> Result<(), String> {
        let patch: std::collections::HashMap<String, serde_json::Value> = from_json(patch_json)?;
        self.inner
            .cloud_sync_update_preferences(patch)
            .map_err(|e| e.to_string())
    }

    pub fn register_push_device_json(
        &self,
        host_id: &str,
        req_json: &str,
    ) -> Result<String, String> {
        let req: RegisterPushDeviceRequest = from_json(req_json)?;
        to_json_res(self.inner.register_push_device_blocking(host_id, req))
    }

    pub fn update_push_preferences_json(
        &self,
        host_id: String,
        req_json: String,
    ) -> Result<String, String> {
        self.rpc_json(
            self.inner
                .update_push_preferences_on_host(&host_id, from_json(&req_json)?),
        )
    }
}
