//! Daemon-side manager for one-click CLI harness installation and uninstallation into the
//! host's user-scoped tools directory, with live streaming progress broadcasts, cancellation,
//! tamper-evident audit logging, and automatic post-install capability hot-reload.

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::Arc;

use orbit_protocol::{CliHarnessInstallJob, CliInstallStage};
use orbit_store::OrbitStore;
use tokio::sync::{RwLock, broadcast, watch};
use tracing::info;
use uuid::Uuid;

use crate::DaemonRuntime;
use crate::manager::DaemonBroadcast;

struct ActiveInstallEntry {
    cancel_tx: watch::Sender<bool>,
    latest: CliHarnessInstallJob,
}

pub struct CliInstallerManager {
    home_dir: PathBuf,
    store: Arc<OrbitStore>,
    broadcast_tx: broadcast::Sender<DaemonBroadcast>,
    jobs: Arc<RwLock<HashMap<String, ActiveInstallEntry>>>,
}

impl CliInstallerManager {
    pub fn new(
        home_dir: PathBuf,
        store: Arc<OrbitStore>,
        broadcast_tx: broadcast::Sender<DaemonBroadcast>,
    ) -> Arc<Self> {
        Arc::new(Self {
            home_dir,
            store,
            broadcast_tx,
            jobs: Arc::new(RwLock::new(HashMap::new())),
        })
    }

    /// Start (or attach to an already in-flight) one-click CLI installation job for `harness_id`.
    pub async fn start_install(
        self: &Arc<Self>,
        runtime: Arc<DaemonRuntime>,
        raw_harness_id: String,
        expose_in_local_bin: bool,
    ) -> Result<(String, String), String> {
        let trimmed = raw_harness_id.trim();
        if trimmed.is_empty() {
            return Err("harness_id must not be empty".to_string());
        }
        let harness_id = if trimmed.eq_ignore_ascii_case("hermes") {
            "acp:hermes".to_string()
        } else if let Some(rest) = trimmed.strip_prefix("acp:") {
            format!("acp:{}", rest.trim())
        } else if let Some(kind) = orbit_protocol::ProviderKind::from_slug(trimmed)
            && kind != orbit_protocol::ProviderKind::Acp
        {
            kind.slug().to_string()
        } else {
            trimmed.to_ascii_lowercase()
        };

        let preview = orbit_providers::inspect_install_plan(&self.home_dir, &harness_id);
        if !preview.can_install {
            return Err(format!(
                "One-click installation is not available for `{harness_id}` on this host."
            ));
        }

        // Deduplicate concurrent installs of the same harness
        {
            let guard = self.jobs.read().await;
            if let Some(existing) = guard.values().find(|entry| {
                entry.latest.harness_id == harness_id && !entry.latest.stage.is_terminal()
            }) {
                return Ok((existing.latest.job_id.clone(), harness_id));
            }
        }

        let job_id = format!("inst_{}", Uuid::new_v4().simple());
        let (cancel_tx, cancel_rx) = watch::channel(false);
        let initial_job = CliHarnessInstallJob {
            job_id: job_id.clone(),
            harness_id: harness_id.clone(),
            display_name: harness_id.clone(),
            stage: CliInstallStage::Pending,
            progress_pct: Some(0),
            bytes_downloaded: 0,
            bytes_total: None,
            stage_detail: Some("Queued for installation…".to_string()),
            installed_version: None,
            executable_path: None,
            user_bin_link: None,
            can_guided_login: orbit_providers::can_harness_guided_login(&harness_id),
            error: None,
        };

        {
            let mut guard = self.jobs.write().await;
            // Prune old terminal jobs so the map stays small
            if guard.len() > 32 {
                guard.retain(|_, v| !v.latest.stage.is_terminal());
            }
            guard.insert(
                job_id.clone(),
                ActiveInstallEntry {
                    cancel_tx,
                    latest: initial_job.clone(),
                },
            );
        }
        let _ = self
            .broadcast_tx
            .send(DaemonBroadcast::CliHarnessInstallUpdated(initial_job));

        let mgr = Arc::clone(self);
        let job_id_bg = job_id.clone();
        let harness_bg = harness_id.clone();
        tokio::spawn(async move {
            let jobs_map = Arc::clone(&mgr.jobs);
            let bcast = mgr.broadcast_tx.clone();
            let jid_cb = job_id_bg.clone();
            let handle = tokio::runtime::Handle::current();
            let on_progress: orbit_providers::InstallProgressCallback = Arc::new(move |update| {
                let jobs_inner = Arc::clone(&jobs_map);
                let jid_inner = jid_cb.clone();
                let u_clone = update.clone();
                handle.spawn(async move {
                    if let Some(entry) = jobs_inner.write().await.get_mut(&jid_inner) {
                        entry.latest = u_clone;
                    }
                });
                let _ = bcast.send(DaemonBroadcast::CliHarnessInstallUpdated(update));
            });

            let outcome = orbit_providers::install_cli_harness(
                &mgr.home_dir,
                job_id_bg.clone(),
                &harness_bg,
                expose_in_local_bin,
                cancel_rx,
                on_progress,
            )
            .await;

            match outcome {
                Ok(final_job) => {
                    if let Some(entry) = mgr.jobs.write().await.get_mut(&job_id_bg) {
                        entry.latest = final_job.clone();
                    }
                    let audit_meta = serde_json::json!({
                        "harness_id": final_job.harness_id,
                        "version": final_job.installed_version,
                        "expose_in_local_bin": expose_in_local_bin,
                        "user_bin_link_created": final_job.user_bin_link.is_some(),
                    });
                    let _ = mgr.store.append_audit_event(
                        "cli_harness",
                        "install",
                        &final_job.harness_id,
                        None,
                        "success",
                        &audit_meta,
                    );
                    // Immediately hot-reload host capabilities, model catalogs, ACP agents & accounts
                    let _ = runtime.refresh_host_capabilities(true).await;
                }
                Err(err) => {
                    let audit_meta = serde_json::json!({
                        "harness_id": harness_bg,
                        "error": err,
                    });
                    let _ = mgr.store.append_audit_event(
                        "cli_harness",
                        "install",
                        &harness_bg,
                        None,
                        "failed",
                        &audit_meta,
                    );
                }
            }
        });

        Ok((job_id, harness_id))
    }

    pub async fn cancel_install(&self, job_id: &str) -> bool {
        let guard = self.jobs.read().await;
        if let Some(entry) = guard.get(job_id) {
            let _ = entry.cancel_tx.send(true);
            return true;
        }
        false
    }

    pub async fn uninstall(
        &self,
        runtime: &Arc<DaemonRuntime>,
        harness_id: &str,
    ) -> Result<bool, String> {
        let removed = orbit_providers::uninstall_cli_harness(&self.home_dir, harness_id).await?;
        if removed {
            info!(harness = %harness_id, "Removed Orbit-managed CLI harness; triggering hot-reload");
            let _ = self.store.append_audit_event(
                "cli_harness",
                "uninstall",
                harness_id,
                None,
                "success",
                &serde_json::json!({ "harness_id": harness_id }),
            );
            let _ = runtime.refresh_host_capabilities(true).await;
        }
        Ok(removed)
    }

    pub async fn active_jobs(&self) -> Vec<CliHarnessInstallJob> {
        self.jobs
            .read()
            .await
            .values()
            .filter(|e| !e.latest.stage.is_terminal())
            .map(|e| e.latest.clone())
            .collect()
    }
}
