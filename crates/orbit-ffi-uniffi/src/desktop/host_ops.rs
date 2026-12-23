//! Group A: Local machine discovery, bundled sidecar daemon sync, SSH bootstrap & relay
//! provisioning, external editors, media download, attachment staging, and transcript saving.

use std::path::PathBuf;

use orbit_client_core::desktop_ops::{
    ExternalEditorKind, detect_installed_editors, discover_user_ssh_hosts,
    inspect_local_machine_info, open_in_external_editor, open_local_file_externally,
    provision_cloudflare_tunnel_relay_over_ssh, provision_relay_over_ssh,
    upgrade_remote_daemon_over_ssh,
};
use orbit_client_core::export::ExportOptions;
use orbit_client_core::local_daemon::{
    install_bundled_cli_to_local_bin, sync_local_daemon_from_sidecar,
};

use crate::conversions::{ffi_core_err, ffi_err, ffi_vec};
use crate::desktop::{
    FfiExternalEditorInfo, FfiExternalEditorKind, FfiLocalDaemonSyncResult, FfiLocalMachineInfo,
    FfiSshDaemonUpgradeResult, FfiSshHostItem, FfiStagedAttachmentInfo, OrbitDesktopCore,
    require_desktop_platform,
};
use crate::{FfiExportOptions, FfiHostCard, FfiLocalBootstrapStatus, FfiOrbitError};

#[uniffi::export]
impl OrbitDesktopCore {
    pub fn get_local_machine_info(&self) -> Result<FfiLocalMachineInfo, FfiOrbitError> {
        require_desktop_platform("get_local_machine_info")?;
        Ok(inspect_local_machine_info().into())
    }

    pub fn probe_local_provider_readiness_json(&self) -> Result<String, FfiOrbitError> {
        require_desktop_platform("probe_local_provider_readiness_json")?;
        #[cfg(not(any(target_os = "ios", target_os = "android")))]
        {
            let readiness = orbit_providers::probe_local_provider_readiness();
            ffi_to_json!(readiness)
        }
        #[cfg(any(target_os = "ios", target_os = "android"))]
        {
            Err(ffi_err(
                "UNSUPPORTED_PLATFORM: `probe_local_provider_readiness_json` is only supported on desktop platforms",
            ))
        }
    }

    pub fn list_ssh_hosts(&self) -> Result<Vec<FfiSshHostItem>, FfiOrbitError> {
        require_desktop_platform("list_ssh_hosts")?;
        Ok(ffi_vec(discover_user_ssh_hosts()))
    }

    pub fn pair_local_host(&self) -> Result<FfiHostCard, FfiOrbitError> {
        require_desktop_platform("pair_local_host")?;
        self.inner
            .pair_local_host_blocking()
            .map(Into::into)
            .map_err(ffi_core_err)
    }

    /// Trigger non-blocking automatic local daemon startup, runtime staging, and loopback attach.
    pub fn ensure_local_daemon_ready(&self, force_retry: bool) -> Result<(), FfiOrbitError> {
        require_desktop_platform("ensure_local_daemon_ready")?;
        self.inner.ensure_local_daemon_ready_async(force_retry);
        Ok(())
    }

    pub fn get_local_bootstrap_status(&self) -> Result<FfiLocalBootstrapStatus, FfiOrbitError> {
        require_desktop_platform("get_local_bootstrap_status")?;
        Ok(self.inner.local_bootstrap_status().into())
    }

    pub fn pair_ssh_host(
        &self,
        alias: String,
        remote_port: Option<u16>,
    ) -> Result<FfiHostCard, FfiOrbitError> {
        require_desktop_platform("pair_ssh_host")?;
        let trimmed = alias.trim();
        if trimmed.is_empty() {
            return Err(ffi_err("SSH host alias is required"));
        }
        self.inner
            .pair_ssh_host_blocking(trimmed, remote_port)
            .map(Into::into)
            .map_err(ffi_core_err)
    }

    pub fn upgrade_remote_daemon_over_ssh(
        &self,
        alias: String,
        explicit_port: Option<u16>,
    ) -> Result<FfiSshDaemonUpgradeResult, FfiOrbitError> {
        require_desktop_platform("upgrade_remote_daemon_over_ssh")?;
        let trimmed = alias.trim();
        if trimmed.is_empty() {
            return Err(ffi_err("SSH host alias is required"));
        }
        let (upgraded_version, pair_uri) =
            upgrade_remote_daemon_over_ssh(trimmed, explicit_port).map_err(ffi_err)?;
        Ok(format_ssh_daemon_upgrade_result(upgraded_version, pair_uri))
    }

    pub fn provision_ssh_relay(
        &self,
        alias: String,
        fallback_hostname: String,
        relay_port: u16,
        allowed_pubkeys: Vec<String>,
    ) -> Result<String, FfiOrbitError> {
        require_desktop_platform("provision_ssh_relay")?;
        let trimmed = alias.trim();
        if trimmed.is_empty() {
            return Err(ffi_err("SSH host alias is required"));
        }
        provision_relay_over_ssh(
            trimmed,
            fallback_hostname.trim(),
            relay_port,
            &allowed_pubkeys,
        )
        .map_err(ffi_err)
    }

    pub fn provision_cloudflare_tunnel_relay(
        &self,
        alias: String,
        relay_port: u16,
        allowed_pubkeys: Vec<String>,
        public_hostname: Option<String>,
        tunnel_token: Option<String>,
    ) -> Result<String, FfiOrbitError> {
        require_desktop_platform("provision_cloudflare_tunnel_relay")?;
        let trimmed = alias.trim();
        if trimmed.is_empty() {
            return Err(ffi_err("SSH host alias is required"));
        }
        provision_cloudflare_tunnel_relay_over_ssh(
            trimmed,
            relay_port,
            &allowed_pubkeys,
            public_hostname.as_deref(),
            tunnel_token.as_deref(),
        )
        .map_err(ffi_err)
    }

    pub fn apply_relay_to_all_hosts(&self, raw_relay_url: String) -> Result<u32, FfiOrbitError> {
        self.inner
            .apply_relay_to_fleet(&raw_relay_url)
            .map_err(ffi_core_err)
    }

    pub fn list_external_editors(&self) -> Result<Vec<FfiExternalEditorInfo>, FfiOrbitError> {
        require_desktop_platform("list_external_editors")?;
        Ok(ffi_vec(detect_installed_editors()))
    }

    pub fn open_in_editor(
        &self,
        editor: FfiExternalEditorKind,
        cwd: String,
        ssh_target: Option<String>,
    ) -> Result<(), FfiOrbitError> {
        require_desktop_platform("open_in_editor")?;
        let kind: ExternalEditorKind = editor.into();
        open_in_external_editor(kind, &cwd, ssh_target.as_deref()).map_err(ffi_err)
    }

    pub fn open_local_file_externally(
        &self,
        host_id: String,
        cwd: String,
        raw_path: String,
    ) -> Result<(), FfiOrbitError> {
        require_desktop_platform("open_local_file_externally")?;
        let host = host_id.trim();
        if host.is_empty() || !self.inner.is_local_host(host) {
            return Err(ffi_err(
                "Only files on the local host can be opened externally",
            ));
        }
        let authorized_cwd = self
            .inner
            .resolve_registered_local_cwd_for_external_open(host, &cwd, &raw_path);
        open_local_file_externally(authorized_cwd.as_deref(), &raw_path).map_err(ffi_err)
    }

    pub fn resolve_host_home_dir(&self, host_id: String) -> Result<String, FfiOrbitError> {
        let host = host_id.trim();
        if host.is_empty() {
            return Err(ffi_err("host_id is required"));
        }
        self.inner
            .run_mobile_rpc(self.inner.resolve_host_home_dir(host))
            .map_err(ffi_err)
    }

    /// Stream a local or remote media/workspace file directly to `destination_path` on disk.
    /// Returns the total bytes written.
    pub fn save_media_file(
        &self,
        host_id: String,
        cwd: String,
        path: String,
        destination_path: String,
    ) -> Result<u64, FfiOrbitError> {
        require_desktop_platform("save_media_file")?;
        let host = host_id.trim();
        let dest = destination_path.trim();
        let normalized = orbit_protocol::media::normalize_media_path_input(&path);
        let clean_path = normalized.trim();
        if clean_path.is_empty() {
            return Err(ffi_err("File path cannot be empty"));
        }
        if dest.is_empty() {
            return Err(ffi_err("destination_path is required"));
        }
        let dest_buf = PathBuf::from(dest);
        self.inner
            .run_mobile_rpc(
                self.inner
                    .download_media_to_local_path_async(host, &cwd, clean_path, &dest_buf),
            )
            .map_err(ffi_err)
    }

    /// Upload/stage raw binary attachment bytes onto a local or remote host.
    pub fn stage_host_attachment_bytes(
        &self,
        host_id: String,
        filename: String,
        bytes: Vec<u8>,
    ) -> Result<FfiStagedAttachmentInfo, FfiOrbitError> {
        let host = host_id.trim();
        if host.is_empty() {
            return Err(ffi_err("host_id is required"));
        }
        let safe_name = if filename.trim().is_empty() {
            "attachment.bin"
        } else {
            filename.trim()
        };
        let info = self
            .inner
            .run_mobile_rpc(self.inner.stage_attachment_on_host(host, safe_name, bytes))
            .map_err(ffi_err)?;
        Ok(info.into())
    }

    /// Synchronize `~/.local/bin/orbit` strictly from the bundled signed sidecar (never downgrading)
    /// and hot-restart the local daemon without killing running `orbit shim` processes.
    pub fn sync_local_daemon(
        &self,
        force: bool,
    ) -> Result<FfiLocalDaemonSyncResult, FfiOrbitError> {
        require_desktop_platform("sync_local_daemon")?;
        let res = self
            .inner
            .run_mobile_rpc(sync_local_daemon_from_sidecar(force))
            .map_err(ffi_err)?;
        Ok(res.into())
    }

    /// Copy the bundled `orbit` CLI sidecar atomically to `~/.local/bin/orbit`.
    pub fn install_bundled_cli_to_path(&self) -> Result<String, FfiOrbitError> {
        require_desktop_platform("install_bundled_cli_to_path")?;
        install_bundled_cli_to_local_bin().map_err(ffi_err)
    }

    /// Export a conversation transcript and write it atomically (`0600`, UUID staging, symlink-safe)
    /// to `destination_path`.
    pub fn save_exported_transcript_to_path(
        &self,
        host_id: String,
        agent_id: String,
        options: FfiExportOptions,
        destination_path: String,
    ) -> Result<u64, FfiOrbitError> {
        require_desktop_platform("save_exported_transcript_to_path")?;
        let dest = destination_path.trim();
        if dest.is_empty() {
            return Err(ffi_err("destination_path is required"));
        }
        let core_opts: ExportOptions = options.into();
        let exported = self
            .inner
            .export_agent_transcript(host_id.trim(), agent_id.trim(), &core_opts)
            .map_err(ffi_err)?;
        let target = PathBuf::from(dest);
        orbit_client_core::export::write_file_atomically(&target, exported.content.as_bytes())
            .map_err(ffi_err)?;
        Ok(exported.byte_len as u64)
    }
}

pub(crate) fn format_ssh_daemon_upgrade_result(
    upgraded_version: String,
    pair_uri: Option<String>,
) -> FfiSshDaemonUpgradeResult {
    let trimmed_ver = upgraded_version.trim();
    let concrete_version =
        if trimmed_ver.is_empty() || trimmed_ver.eq_ignore_ascii_case("orbit upgraded") {
            None
        } else {
            Some(trimmed_ver.to_string())
        };
    let summary = match &concrete_version {
        Some(ver) => format!("Upgraded to {ver}"),
        None => "Upgraded remote daemon".to_string(),
    };
    let clean_pair_uri = pair_uri
        .map(|u| u.trim().to_string())
        .filter(|u| !u.is_empty());
    FfiSshDaemonUpgradeResult {
        summary,
        upgraded_version: concrete_version,
        pair_uri: clean_pair_uri,
    }
}
