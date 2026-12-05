//! Same-Harness Multi-Account Slot Registry (<= 3 slots per `(HostId, ProviderKind)`),
//! Safe Per-Shim Env Isolation, Capability Boundaries, and `FailoverCoordinator` State Machine.
//!
//! Security & Invariants:
//! - Persists `$ORBIT_HOME/accounts.json` atomically (`0o600` on Unix) and creates per-slot
//!   credential directories under `$ORBIT_HOME/account_slots/<provider>/<slot_id>` with `0o700`.
//! - NEVER serializes filesystem paths, access tokens, or refresh tokens onto `WireMessage`,
//!   MCP JSON, FFI DTOs, or `accounts.json`.
//! - Slot IDs (`slot_1`, `slot_2`, `slot_3`, ...) are monotonic and NEVER reused after deletion (`S4`).

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Instant;

use chrono::{DateTime, Utc};
use orbit_protocol::{
    AccountFailoverMode, AccountFailoverPolicy, AccountIsolationKind, AccountSlotAuthState,
    ConversationFailoverState, ConversationFailoverStatus, FailoverCandidateSummary,
    FailoverReconcileAction, MAX_ACCOUNT_SLOTS_PER_PROVIDER, ProviderAccountSlot, ProviderKind,
    ProviderMultiAccountCapability, ProviderQuotaSnapshot, QuotaSignal, QuotaSignalKind,
};
use orbit_providers::{detect_pi_wrapper_override, find_provider_executable};
use serde::{Deserialize, Serialize};
use tokio::sync::RwLock;
use uuid::Uuid;

use crate::task_router::RoutingSlotAvailability;

pub const ACCOUNTS_CONFIG_FILE: &str = "accounts.json";
const ACCOUNT_SLOTS_DIR: &str = "account_slots";

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
struct PersistedAccountsFile {
    #[serde(default)]
    next_seq_by_provider: HashMap<ProviderKind, u64>,
    #[serde(default)]
    slots: Vec<ProviderAccountSlot>,
    #[serde(default)]
    policy: AccountFailoverPolicy,
}

#[derive(Debug, Clone)]
pub struct BlockedPromptRecord {
    pub msg_id: String,
    pub prompt: String,
}

#[derive(Debug, Clone, PartialEq)]
pub enum FailoverDirective {
    RetryAfterDelay {
        retry_after_secs: u64,
    },
    EscalateProbe,
    OfferSwitch {
        candidates: Vec<FailoverCandidateSummary>,
    },
    AutoSwitch {
        target_slot_id: String,
    },
    PausedPartialTurn {
        summary: String,
    },
    AllExhausted {
        earliest_reset_at: Option<DateTime<Utc>>,
    },
}

pub struct AccountSlotsManager {
    home_dir: PathBuf,
    store_data: Arc<RwLock<PersistedAccountsFile>>,
    failover_states: Arc<RwLock<HashMap<String, ConversationFailoverState>>>,
    blocked_prompts: Arc<RwLock<HashMap<String, BlockedPromptRecord>>>,
    in_flight_keys: Arc<RwLock<HashSet<String>>>,
    last_spare_probe_at: Arc<RwLock<Option<Instant>>>,
    last_known_quotas: Arc<RwLock<Vec<ProviderQuotaSnapshot>>>,
}

impl AccountSlotsManager {
    pub fn open(home_dir: &Path) -> Arc<Self> {
        let loaded = load_accounts_file(home_dir).unwrap_or_default();
        Arc::new(Self {
            home_dir: home_dir.to_path_buf(),
            store_data: Arc::new(RwLock::new(loaded)),
            failover_states: Arc::new(RwLock::new(HashMap::new())),
            blocked_prompts: Arc::new(RwLock::new(HashMap::new())),
            in_flight_keys: Arc::new(RwLock::new(HashSet::new())),
            last_spare_probe_at: Arc::new(RwLock::new(None)),
            last_known_quotas: Arc::new(RwLock::new(Vec::new())),
        })
    }

    pub async fn update_cached_quotas(&self, snapshots: &[ProviderQuotaSnapshot]) {
        *self.last_known_quotas.write().await = snapshots.to_vec();
    }

    pub async fn cached_quotas(&self) -> Vec<ProviderQuotaSnapshot> {
        self.last_known_quotas.read().await.clone()
    }

    pub fn slot_dir(&self, provider: ProviderKind, slot_id: &str) -> PathBuf {
        self.home_dir
            .join(ACCOUNT_SLOTS_DIR)
            .join(provider.slug())
            .join(slot_id)
    }

    /// Build honest host capability descriptors for multi-account onboarding UI & validation.
    pub fn capabilities(&self) -> Vec<ProviderMultiAccountCapability> {
        let claude_supported = !cfg!(target_os = "macos");
        let pi_wrapper = find_provider_executable(ProviderKind::Pi)
            .and_then(|exe| detect_pi_wrapper_override(&exe));
        let pi_supported = pi_wrapper.is_none();

        vec![
            ProviderMultiAccountCapability {
                provider: ProviderKind::Codex,
                supported: true,
                max_slots: MAX_ACCOUNT_SLOTS_PER_PROVIDER as u8,
                isolation_kind: AccountIsolationKind::EnvDir,
                supported_isolation_kinds: vec![AccountIsolationKind::EnvDir],
                reason: None,
                alternatives: Vec::new(),
            },
            ProviderMultiAccountCapability {
                provider: ProviderKind::ClaudeCode,
                supported: claude_supported,
                max_slots: if claude_supported {
                    MAX_ACCOUNT_SLOTS_PER_PROVIDER as u8
                } else {
                    1
                },
                isolation_kind: if claude_supported {
                    AccountIsolationKind::EnvDir
                } else {
                    AccountIsolationKind::SingleHostUnsupported
                },
                supported_isolation_kinds: if claude_supported {
                    vec![AccountIsolationKind::EnvDir]
                } else {
                    Vec::new()
                },
                reason: (!claude_supported).then(|| {
                    "macOS Claude Code Keychain shares a single service item; same-host multi-account switching requires isolated Linux env or multi-host Fleet."
                        .to_string()
                }),
                alternatives: if claude_supported {
                    Vec::new()
                } else {
                    vec!["Multi-Host Fleet (one Claude account per Orbit host)".to_string()]
                },
            },
            ProviderMultiAccountCapability {
                provider: ProviderKind::Antigravity,
                supported: false,
                max_slots: 1,
                isolation_kind: AccountIsolationKind::SingleHostUnsupported,
                supported_isolation_kinds: vec![
                    AccountIsolationKind::GcpAdc,
                    AccountIsolationKind::ApiKey,
                ],
                reason: Some(
                    "Personal OAuth Antigravity binds OS Keyring and `agy usage` rejects ACP directory flags; personal OAuth is limited to 1 slot per host, while GCP ADC and GEMINI_API_KEY slots support up to 3 isolated accounts."
                        .to_string(),
                ),
                alternatives: vec![
                    "GCP Application Default Credentials (AGY_ADC_AUTH)".to_string(),
                    "GEMINI_API_KEY isolated slots".to_string(),
                    "Multi-Host Fleet (one Antigravity account per Orbit host)".to_string(),
                ],
            },
            ProviderMultiAccountCapability {
                provider: ProviderKind::Pi,
                supported: pi_supported,
                max_slots: if pi_supported {
                    MAX_ACCOUNT_SLOTS_PER_PROVIDER as u8
                } else {
                    1
                },
                isolation_kind: if pi_supported {
                    AccountIsolationKind::EnvDir
                } else {
                    AccountIsolationKind::WrapperPinnedUnsupported
                },
                supported_isolation_kinds: if pi_supported {
                    vec![AccountIsolationKind::EnvDir]
                } else {
                    Vec::new()
                },
                reason: pi_wrapper.map(|pinned| {
                    format!(
                        "Pi wrapper script overrides `PI_CODING_AGENT_DIR` (`{pinned}`), preventing isolated slots unless called via unwrapped binary."
                    )
                }),
                alternatives: if pi_supported {
                    Vec::new()
                } else {
                    vec!["Invoke direct unwrapped Pi CLI binary".to_string()]
                },
            },
        ]
    }

    pub async fn list_slots(&self) -> Vec<ProviderAccountSlot> {
        self.store_data.read().await.slots.clone()
    }

    pub async fn get_policy(&self) -> AccountFailoverPolicy {
        self.store_data.read().await.policy.clone()
    }

    pub async fn list_active_failovers(&self) -> Vec<ConversationFailoverState> {
        self.failover_states
            .read()
            .await
            .values()
            .cloned()
            .collect()
    }

    pub async fn set_policy(
        &self,
        policy: AccountFailoverPolicy,
    ) -> anyhow::Result<AccountFailoverPolicy> {
        let mut data = self.store_data.write().await;
        let mut next = policy;
        next.max_burst_retries = next.max_burst_retries.clamp(1, 5);
        next.spare_probe_interval_secs = next.spare_probe_interval_secs.max(60);
        data.policy = next.clone();
        save_accounts_file_atomic(&self.home_dir, &data)?;
        Ok(next)
    }

    /// Provision a new isolated account slot (`<= 3` per `(host, provider)`), never reusing
    /// previously deleted `slot_N` IDs (`S4`).
    pub async fn create_slot(
        &self,
        provider: ProviderKind,
        label: String,
        requested_isolation: Option<AccountIsolationKind>,
    ) -> anyhow::Result<(ProviderAccountSlot, Option<String>, String)> {
        let isolation = validate_slot_creation_capability(provider, requested_isolation)?;
        let clean_label = label.trim().to_string();
        if clean_label.is_empty() {
            anyhow::bail!("account slot label cannot be empty");
        }

        let mut data = self.store_data.write().await;
        let current_count = data.slots.iter().filter(|s| s.provider == provider).count();
        if current_count >= MAX_ACCOUNT_SLOTS_PER_PROVIDER {
            anyhow::bail!(
                "{} already has the maximum of {MAX_ACCOUNT_SLOTS_PER_PROVIDER} account slots on this host",
                provider.display_name()
            );
        }

        let next_seq = data
            .next_seq_by_provider
            .entry(provider)
            .and_modify(|n| *n += 1)
            .or_insert(1);
        let slot_id = format!("slot_{}", *next_seq);
        let slot_path = self.slot_dir(provider, &slot_id);
        ensure_private_dir(&slot_path)?;
        if provider == ProviderKind::Pi {
            ensure_private_dir(&slot_path.join("agent"))?;
            ensure_private_dir(&slot_path.join("sessions"))?;
        }

        let is_default = current_count == 0;
        let now = Utc::now();
        let slot = ProviderAccountSlot {
            slot_id,
            provider,
            label: clean_label,
            isolation_kind: isolation,
            principal_hash: None,
            is_default,
            auth_state: AccountSlotAuthState::Unauthenticated,
            cooldown_until: None,
            created_at: now,
            last_used_at: None,
        };
        data.slots.push(slot.clone());
        save_accounts_file_atomic(&self.home_dir, &data)?;

        let (login_cmd, login_hint) = match (provider, isolation) {
            (ProviderKind::Codex, _) => (
                Some("codex login".to_string()),
                "Sign in inside the managed Codex slot terminal (credentials stay isolated per slot).".to_string(),
            ),
            (ProviderKind::ClaudeCode, _) => (
                Some("claude /login".to_string()),
                "Complete Claude login inside the managed slot terminal.".to_string(),
            ),
            (ProviderKind::Antigravity, AccountIsolationKind::GcpAdc) => (
                Some("gcloud auth application-default login".to_string()),
                "Authenticate GCP ADC credentials inside the isolated Antigravity ADC slot.".to_string(),
            ),
            (ProviderKind::Antigravity, AccountIsolationKind::ApiKey) => (
                None,
                "Configure `GEMINI_API_KEY` for this isolated Antigravity API slot.".to_string(),
            ),
            (ProviderKind::Pi, _) => (
                Some("pi".to_string()),
                "Configure provider credentials inside the isolated Pi slot directory.".to_string(),
            ),
            _ => (None, "Complete login in this isolated slot.".to_string()),
        };

        Ok((slot, login_cmd, login_hint))
    }

    pub async fn delete_slot(&self, provider: ProviderKind, slot_id: &str) -> anyhow::Result<()> {
        let mut data = self.store_data.write().await;
        let before = data.slots.len();
        let removed_was_default = data
            .slots
            .iter()
            .find(|s| s.provider == provider && s.slot_id == slot_id)
            .is_some_and(|s| s.is_default);
        data.slots
            .retain(|s| !(s.provider == provider && s.slot_id == slot_id));
        if data.slots.len() == before {
            anyhow::bail!("account slot `{slot_id}` for {} not found", provider.slug());
        }
        if removed_was_default
            && let Some(first_remaining) = data.slots.iter_mut().find(|s| s.provider == provider)
        {
            first_remaining.is_default = true;
        }
        save_accounts_file_atomic(&self.home_dir, &data)?;
        let dir = self.slot_dir(provider, slot_id);
        let _ = std::fs::remove_dir_all(dir);
        Ok(())
    }

    pub async fn set_default_slot(
        &self,
        provider: ProviderKind,
        slot_id: &str,
    ) -> anyhow::Result<()> {
        let mut data = self.store_data.write().await;
        let found = data
            .slots
            .iter()
            .any(|s| s.provider == provider && s.slot_id == slot_id);
        if !found {
            anyhow::bail!("account slot `{slot_id}` for {} not found", provider.slug());
        }
        for s in &mut data.slots {
            if s.provider == provider {
                s.is_default = s.slot_id == slot_id;
            }
        }
        save_accounts_file_atomic(&self.home_dir, &data)?;
        Ok(())
    }

    pub async fn default_slot_for(&self, provider: ProviderKind) -> Option<String> {
        let data = self.store_data.read().await;
        data.slots
            .iter()
            .find(|s| s.provider == provider && s.is_default)
            .or_else(|| data.slots.iter().find(|s| s.provider == provider))
            .map(|s| s.slot_id.clone())
    }

    pub async fn get_slot(
        &self,
        provider: ProviderKind,
        slot_id: &str,
    ) -> Option<ProviderAccountSlot> {
        self.store_data
            .read()
            .await
            .slots
            .iter()
            .find(|s| s.provider == provider && s.slot_id == slot_id)
            .cloned()
    }

    pub async fn mark_slot_auth_state(
        &self,
        provider: ProviderKind,
        slot_id: &str,
        state: AccountSlotAuthState,
        cooldown_until: Option<DateTime<Utc>>,
    ) {
        let mut data = self.store_data.write().await;
        if let Some(slot) = data
            .slots
            .iter_mut()
            .find(|s| s.provider == provider && s.slot_id == slot_id)
        {
            slot.auth_state = state;
            slot.cooldown_until = cooldown_until;
            let _ = save_accounts_file_atomic(&self.home_dir, &data);
        }
    }

    /// Build private environment overrides for spawning a shim pinned to `(provider, slot_id)`.
    /// Values remain strictly inside daemon process memory and child shim env.
    pub async fn slot_env_for(
        &self,
        provider: ProviderKind,
        slot_id: &str,
    ) -> HashMap<String, String> {
        let Some(slot) = self.get_slot(provider, slot_id).await else {
            return HashMap::new();
        };
        let dir = self.slot_dir(provider, slot_id);
        let mut env = HashMap::new();
        match (provider, slot.isolation_kind) {
            (ProviderKind::Codex, _) => {
                env.insert("CODEX_HOME".to_string(), dir.to_string_lossy().to_string());
            }
            (ProviderKind::ClaudeCode, _) => {
                env.insert(
                    "CLAUDE_CONFIG_DIR".to_string(),
                    dir.to_string_lossy().to_string(),
                );
            }
            (ProviderKind::Pi, _) => {
                env.insert(
                    "PI_CODING_AGENT_DIR".to_string(),
                    dir.join("agent").to_string_lossy().to_string(),
                );
                env.insert(
                    "ORBIT_PI_SESSION_DIR".to_string(),
                    dir.join("sessions").to_string_lossy().to_string(),
                );
            }
            (ProviderKind::Antigravity, AccountIsolationKind::GcpAdc) => {
                env.insert("AGY_ADC_AUTH".to_string(), "true".to_string());
                env.insert(
                    "CLOUDSDK_CONFIG".to_string(),
                    dir.join("gcloud").to_string_lossy().to_string(),
                );
                let adc_file = dir.join("adc.json");
                if adc_file.is_file() {
                    env.insert(
                        "GOOGLE_APPLICATION_CREDENTIALS".to_string(),
                        adc_file.to_string_lossy().to_string(),
                    );
                }
            }
            (ProviderKind::Antigravity, AccountIsolationKind::ApiKey) => {
                if let Ok(key) = std::fs::read_to_string(dir.join("gemini_api_key")) {
                    let trimmed = key.trim();
                    if !trimmed.is_empty() {
                        env.insert("GEMINI_API_KEY".to_string(), trimmed.to_string());
                    }
                }
            }
            _ => {}
        }
        env
    }

    /// Project current slots + latest quota snapshots into `TaskRouter` availability rows.
    pub async fn routing_slot_availability(
        &self,
        quotas: &[ProviderQuotaSnapshot],
    ) -> Vec<RoutingSlotAvailability> {
        let now = Utc::now();
        let data = self.store_data.read().await;
        let mut out = Vec::with_capacity(data.slots.len());
        for slot in &data.slots {
            let snap = quotas.iter().find(|q| {
                q.provider == slot.provider
                    && q.account_slot_id.as_deref() == Some(slot.slot_id.as_str())
            });
            let remaining = snap.and_then(min_remaining_percent);
            let in_cooldown = slot.cooldown_until.is_some_and(|until| until > now);
            let exhausted = remaining.is_some_and(|r| r <= 0.01)
                || slot.auth_state == AccountSlotAuthState::Exhausted
                || in_cooldown;
            let auth_blocked = matches!(
                slot.auth_state,
                AccountSlotAuthState::AuthRequired | AccountSlotAuthState::Unauthenticated
            );
            let ready = !exhausted && !auth_blocked;
            out.push(RoutingSlotAvailability {
                slot_id: slot.slot_id.clone(),
                provider: slot.provider,
                label: slot.label.clone(),
                remaining_percent: remaining,
                ready,
                is_default: slot.is_default,
            });
        }
        out
    }

    /// Return whether spare account probing should run on this cycle (respecting 15-min interval).
    pub async fn should_probe_spares(&self, force: bool) -> bool {
        let interval_secs = self
            .store_data
            .read()
            .await
            .policy
            .spare_probe_interval_secs;
        let mut last = self.last_spare_probe_at.write().await;
        let now = Instant::now();
        let due = force
            || last
                .map(|prev| now.saturating_duration_since(prev).as_secs() >= interval_secs)
                .unwrap_or(true);
        if due {
            *last = Some(now);
        }
        due
    }

    /// Read-only per-slot quota probes respecting active-slot vs lazy spare polling frequency.
    pub async fn probe_configured_slot_quotas(
        &self,
        force_spares: bool,
    ) -> Vec<ProviderQuotaSnapshot> {
        let probe_spares = self.should_probe_spares(force_spares).await;
        let slots = self.list_slots().await;
        let mut out = Vec::new();
        for slot in slots {
            if !slot.is_default && !probe_spares {
                continue;
            }
            let dir = self.slot_dir(slot.provider, &slot.slot_id);
            let snap = match slot.provider {
                ProviderKind::Codex => {
                    orbit_providers::probe_codex_quota_in_dir(&dir, Some(&slot.slot_id)).await
                }
                ProviderKind::ClaudeCode => {
                    orbit_providers::probe_claude_quota_in_dir(&dir, Some(&slot.slot_id)).await
                }
                _ => continue,
            };
            let rem = min_remaining_percent(&snap);
            if let Some(err) = snap.error.as_deref() {
                if err.contains("401") || err.contains("not found") || err.contains("missing") {
                    self.mark_slot_auth_state(
                        slot.provider,
                        &slot.slot_id,
                        AccountSlotAuthState::AuthRequired,
                        None,
                    )
                    .await;
                }
            } else if rem.is_some_and(|r| r <= 0.01) {
                let earliest_reset = snap.windows.iter().filter_map(|w| w.resets_at).min();
                self.mark_slot_auth_state(
                    slot.provider,
                    &slot.slot_id,
                    AccountSlotAuthState::Exhausted,
                    earliest_reset,
                )
                .await;
            } else {
                self.mark_slot_auth_state(
                    slot.provider,
                    &slot.slot_id,
                    AccountSlotAuthState::Ready,
                    None,
                )
                .await;
            }
            out.push(snap);
        }
        out
    }

    pub async fn record_blocked_prompt(&self, agent_id: &str, msg_id: String, prompt: String) {
        self.blocked_prompts
            .write()
            .await
            .insert(agent_id.to_string(), BlockedPromptRecord { msg_id, prompt });
    }

    pub async fn take_blocked_prompt(&self, agent_id: &str) -> Option<BlockedPromptRecord> {
        self.blocked_prompts.write().await.remove(agent_id)
    }

    pub async fn get_failover_state(&self, agent_id: &str) -> Option<ConversationFailoverState> {
        self.failover_states.read().await.get(agent_id).cloned()
    }

    /// Single-flight coordinator handling upstream `QuotaSignal` events (`S1-S5` safe).
    #[allow(clippy::too_many_arguments)]
    pub async fn on_quota_signal(
        &self,
        agent_id: &str,
        provider: ProviderKind,
        current_slot_id: Option<&str>,
        signal: &QuotaSignal,
        had_partial_output_or_mutating_tool: bool,
        msg_id: Option<&str>,
        quotas: &[ProviderQuotaSnapshot],
    ) -> (FailoverDirective, ConversationFailoverState) {
        let policy = self.get_policy().await;
        let now = Utc::now();

        let mut states = self.failover_states.write().await;
        let prev = states
            .get(agent_id)
            .cloned()
            .unwrap_or(ConversationFailoverState {
                agent_id: agent_id.to_string(),
                provider,
                current_slot_id: current_slot_id.map(ToOwned::to_owned),
                status: ConversationFailoverStatus::Idle,
                epoch: 1,
                generation: 0,
                burst_retries: 0,
                pending_msg_id: msg_id.map(ToOwned::to_owned),
                candidates: Vec::new(),
                earliest_reset_at: signal.resets_at,
                partial_turn_summary: None,
                detail: None,
                updated_at: now,
            });

        let mut next = prev.clone();
        next.current_slot_id = current_slot_id
            .map(ToOwned::to_owned)
            .or(prev.current_slot_id);
        next.pending_msg_id = msg_id.map(ToOwned::to_owned).or(prev.pending_msg_id);
        next.updated_at = now;

        // S5: Transient Burst 429 vs confirmed EntitlementExhausted separation.
        if signal.kind == QuotaSignalKind::BurstBackoff {
            next.burst_retries = prev.burst_retries.saturating_add(1);
            if next.burst_retries <= policy.max_burst_retries {
                let delay = signal.retry_after_secs.unwrap_or(4).clamp(1, 30);
                next.status = ConversationFailoverStatus::BurstBackoff;
                next.detail = Some(format!(
                    "Transient rate limit ({}/{}); retrying cleanly before failover",
                    next.burst_retries, policy.max_burst_retries
                ));
                states.insert(agent_id.to_string(), next.clone());
                return (
                    FailoverDirective::RetryAfterDelay {
                        retry_after_secs: delay,
                    },
                    next,
                );
            }
            next.detail =
                Some("Burst retry cap exceeded; escalating to fresh quota probe".to_string());
            states.insert(agent_id.to_string(), next.clone());
            return (FailoverDirective::EscalateProbe, next);
        }

        if signal.kind != QuotaSignalKind::EntitlementExhausted {
            states.insert(agent_id.to_string(), next.clone());
            return (FailoverDirective::EscalateProbe, next);
        }

        // Mark depleted source slot in registry so neither routing nor dynamic advance picks it again.
        if let Some(src) = current_slot_id {
            self.mark_slot_auth_state(
                provider,
                src,
                AccountSlotAuthState::Exhausted,
                signal.resets_at,
            )
            .await;
        }

        let availability = self.routing_slot_availability(quotas).await;
        let data = self.store_data.read().await;
        let mut candidates: Vec<FailoverCandidateSummary> = availability
            .iter()
            .filter(|a| {
                a.provider == provider && a.ready && current_slot_id != Some(a.slot_id.as_str())
            })
            .map(|a| {
                let resets_at = quotas
                    .iter()
                    .find(|q| {
                        q.provider == provider
                            && q.account_slot_id.as_deref() == Some(a.slot_id.as_str())
                    })
                    .and_then(|q| q.windows.iter().filter_map(|w| w.resets_at).min());
                FailoverCandidateSummary {
                    slot_id: a.slot_id.clone(),
                    label: a.label.clone(),
                    remaining_percent: a.remaining_percent,
                    resets_at,
                }
            })
            .collect();
        candidates.sort_by(|a, b| {
            b.remaining_percent
                .unwrap_or(50.0)
                .total_cmp(&a.remaining_percent.unwrap_or(50.0))
        });

        let earliest_reset_at = data
            .slots
            .iter()
            .filter(|s| s.provider == provider)
            .filter_map(|s| s.cooldown_until)
            .chain(signal.resets_at)
            .min();
        drop(data);

        next.candidates = candidates.clone();
        next.earliest_reset_at = earliest_reset_at;
        next.burst_retries = 0;

        // S3: Mid-turn partial output / mutating tool guard -> NEVER auto-replay silently.
        if had_partial_output_or_mutating_tool {
            let summary = "Quota exhausted after partial output or side-effecting tools; paused safely at checkpoint.".to_string();
            next.status = ConversationFailoverStatus::PausedPartialTurn;
            next.partial_turn_summary = Some(summary.clone());
            next.detail = Some(summary.clone());
            states.insert(agent_id.to_string(), next.clone());
            return (FailoverDirective::PausedPartialTurn { summary }, next);
        }

        if let Some(best) = candidates.first() {
            // S1: Dynamic advance in both Auto and Manual modes when spare slot is READY.
            if policy.mode == AccountFailoverMode::AutoAfterOptIn && policy.opt_in_confirmed {
                next.status = ConversationFailoverStatus::Switching;
                next.detail = Some(format!("Auto-switching to `{}`", best.label));
                states.insert(agent_id.to_string(), next.clone());
                return (
                    FailoverDirective::AutoSwitch {
                        target_slot_id: best.slot_id.clone(),
                    },
                    next,
                );
            }
            next.status = ConversationFailoverStatus::OfferAvailable;
            next.detail = Some(format!(
                "Quota exhausted; `{}` ready for one-click switch",
                best.label
            ));
            states.insert(agent_id.to_string(), next.clone());
            return (FailoverDirective::OfferSwitch { candidates }, next);
        }

        next.status = ConversationFailoverStatus::AllExhausted;
        next.detail = Some("All configured account slots are exhausted".to_string());
        states.insert(agent_id.to_string(), next.clone());
        (FailoverDirective::AllExhausted { earliest_reset_at }, next)
    }

    /// Pick the highest-remaining READY spare slot for `provider` (excluding `exclude_slot_id`).
    pub async fn pick_best_spare_slot(
        &self,
        provider: ProviderKind,
        exclude_slot_id: Option<&str>,
        quotas: &[ProviderQuotaSnapshot],
    ) -> Option<ProviderAccountSlot> {
        let avail = self.routing_slot_availability(quotas).await;
        let best_id = avail
            .into_iter()
            .filter(|a| {
                a.provider == provider
                    && a.ready
                    && exclude_slot_id.is_none_or(|ex| ex != a.slot_id)
            })
            .max_by(|a, b| {
                a.remaining_percent
                    .unwrap_or(50.0)
                    .total_cmp(&b.remaining_percent.unwrap_or(50.0))
            })
            .map(|a| a.slot_id)?;
        self.get_slot(provider, &best_id).await
    }

    pub async fn try_begin_single_flight(&self, key: &str) -> bool {
        let mut guard = self.in_flight_keys.write().await;
        guard.insert(key.to_string())
    }

    pub async fn finish_single_flight(&self, key: &str) {
        self.in_flight_keys.write().await.remove(key);
    }

    pub async fn record_completed_switch(
        &self,
        agent_id: &str,
        provider: ProviderKind,
        to_slot_id: &str,
        generation: u64,
    ) -> ConversationFailoverState {
        let now = Utc::now();
        let mut states = self.failover_states.write().await;
        let next = ConversationFailoverState {
            agent_id: agent_id.to_string(),
            provider,
            current_slot_id: Some(to_slot_id.to_string()),
            status: ConversationFailoverStatus::Idle,
            epoch: states.get(agent_id).map_or(1, |s| s.epoch + 1),
            generation,
            burst_retries: 0,
            pending_msg_id: None,
            candidates: Vec::new(),
            earliest_reset_at: None,
            partial_turn_summary: None,
            detail: Some(format!("Switched active slot to `{to_slot_id}`")),
            updated_at: now,
        };
        states.insert(agent_id.to_string(), next.clone());
        next
    }

    /// Reset transient `burst_retries` after a turn completes successfully so occasional
    /// burst 429s across a long session never accumulate into false `EscalateProbe`.
    pub async fn record_turn_succeeded(&self, agent_id: &str) {
        let mut states = self.failover_states.write().await;
        if let Some(state) = states.get_mut(agent_id) {
            state.burst_retries = 0;
            if state.status == ConversationFailoverStatus::BurstBackoff {
                state.status = ConversationFailoverStatus::Idle;
                state.detail = None;
                state.updated_at = Utc::now();
            }
        }
    }

    pub async fn mark_delivery_uncertain(
        &self,
        agent_id: &str,
        provider: ProviderKind,
        current_slot_id: Option<&str>,
        msg_id: &str,
        reason: &str,
    ) -> ConversationFailoverState {
        let now = Utc::now();
        let mut states = self.failover_states.write().await;
        let next = ConversationFailoverState {
            agent_id: agent_id.to_string(),
            provider,
            current_slot_id: current_slot_id.map(ToOwned::to_owned),
            status: ConversationFailoverStatus::DeliveryUncertain,
            epoch: states.get(agent_id).map_or(1, |s| s.epoch),
            generation: states.get(agent_id).map_or(0, |s| s.generation),
            burst_retries: 0,
            pending_msg_id: Some(msg_id.to_string()),
            candidates: Vec::new(),
            earliest_reset_at: None,
            partial_turn_summary: None,
            detail: Some(reason.to_string()),
            updated_at: now,
        };
        states.insert(agent_id.to_string(), next.clone());
        next
    }

    /// Reconcile an uncertain delivery state (`S2`) so new human prompts never lock up forever.
    pub async fn reconcile_delivery(
        &self,
        agent_id: &str,
        provider: ProviderKind,
        action: FailoverReconcileAction,
        delivered_in_store: bool,
    ) -> ConversationFailoverState {
        let now = Utc::now();
        let mut states = self.failover_states.write().await;
        let prev = states
            .get(agent_id)
            .cloned()
            .unwrap_or(ConversationFailoverState {
                agent_id: agent_id.to_string(),
                provider,
                current_slot_id: None,
                status: ConversationFailoverStatus::Idle,
                epoch: 1,
                generation: 0,
                burst_retries: 0,
                pending_msg_id: None,
                candidates: Vec::new(),
                earliest_reset_at: None,
                partial_turn_summary: None,
                detail: None,
                updated_at: now,
            });
        let mut next = prev.clone();
        next.updated_at = now;
        match action {
            FailoverReconcileAction::CheckIfDelivered => {
                if delivered_in_store {
                    next.status = ConversationFailoverStatus::Idle;
                    next.pending_msg_id = None;
                    next.detail = Some("Verified prompt was already delivered".to_string());
                } else {
                    next.status = ConversationFailoverStatus::DeliveryUncertain;
                    next.detail = Some(
                        "Prompt not found on target slot; ready for manual resend or cancel"
                            .to_string(),
                    );
                }
            }
            FailoverReconcileAction::ManualResend => {
                next.status = ConversationFailoverStatus::Idle;
                next.detail = Some("Retrying pending prompt explicitly".to_string());
            }
            FailoverReconcileAction::CancelPending => {
                next.status = ConversationFailoverStatus::Idle;
                next.pending_msg_id = None;
                self.blocked_prompts.write().await.remove(agent_id);
                next.detail =
                    Some("Canceled pending failover prompt; conversation unlocked".to_string());
            }
        }
        states.insert(agent_id.to_string(), next.clone());
        next
    }
}

fn validate_slot_creation_capability(
    provider: ProviderKind,
    requested_isolation: Option<AccountIsolationKind>,
) -> anyhow::Result<AccountIsolationKind> {
    match provider {
        ProviderKind::Codex => Ok(AccountIsolationKind::EnvDir),
        ProviderKind::ClaudeCode => {
            if cfg!(target_os = "macos") {
                anyhow::bail!(
                    "macOS Claude Code Keychain shares a single entry across profiles; single-host multi-account slots are unsupported on macOS (use multi-host Fleet instead)"
                );
            }
            Ok(AccountIsolationKind::EnvDir)
        }
        ProviderKind::Antigravity => match requested_isolation {
            Some(AccountIsolationKind::GcpAdc) => Ok(AccountIsolationKind::GcpAdc),
            Some(AccountIsolationKind::ApiKey) => Ok(AccountIsolationKind::ApiKey),
            _ => anyhow::bail!(
                "Personal OAuth Antigravity single-host multi-account slots are unsupported due to OS Keyring & CLI flag restrictions; choose GCP ADC, GEMINI_API_KEY, or Multi-Host Fleet."
            ),
        },
        ProviderKind::Pi => {
            if let Some(exe) = find_provider_executable(ProviderKind::Pi)
                && let Some(pinned) = detect_pi_wrapper_override(&exe)
            {
                anyhow::bail!(
                    "Pi wrapper pins `PI_CODING_AGENT_DIR` to `{pinned}`, blocking isolated slots"
                );
            }
            Ok(AccountIsolationKind::EnvDir)
        }
        other => anyhow::bail!(
            "{} does not support same-host multi-account slots on this host",
            other.display_name()
        ),
    }
}

fn min_remaining_percent(q: &ProviderQuotaSnapshot) -> Option<f32> {
    let mut min_rem: Option<f32> = None;
    for w in &q.windows {
        if w.unknown {
            continue;
        }
        let rem = (100.0 - w.used_percent).clamp(0.0, 100.0);
        min_rem = Some(match min_rem {
            Some(prev) => prev.min(rem),
            None => rem,
        });
    }
    min_rem
}

fn ensure_private_dir(dir: &Path) -> std::io::Result<()> {
    std::fs::create_dir_all(dir)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700));
    }
    Ok(())
}

fn load_accounts_file(home_dir: &Path) -> Option<PersistedAccountsFile> {
    let raw = std::fs::read_to_string(home_dir.join(ACCOUNTS_CONFIG_FILE)).ok()?;
    serde_json::from_str::<PersistedAccountsFile>(&raw).ok()
}

fn save_accounts_file_atomic(home_dir: &Path, data: &PersistedAccountsFile) -> std::io::Result<()> {
    std::fs::create_dir_all(home_dir)?;
    let payload = serde_json::to_string_pretty(data).map_err(std::io::Error::other)?;
    let target = home_dir.join(ACCOUNTS_CONFIG_FILE);
    let tmp = home_dir.join(format!(".accounts.json.tmp.{}", Uuid::new_v4().simple()));

    #[cfg(unix)]
    {
        use std::io::Write;
        use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
        let mut file = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&tmp)?;
        file.write_all(payload.as_bytes())?;
        file.sync_all()?;
        let _ = std::fs::set_permissions(&tmp, std::fs::Permissions::from_mode(0o600));
    }
    #[cfg(not(unix))]
    {
        std::fs::write(&tmp, payload.as_bytes())?;
    }

    if let Err(err) = std::fs::rename(&tmp, &target) {
        let _ = std::fs::remove_file(&tmp);
        return Err(err);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use orbit_protocol::QuotaWindow;

    #[tokio::test]
    async fn monotonic_slot_ids_never_reuse_deleted_slot_and_enforce_three_slot_cap() {
        let dir = std::env::temp_dir().join(format!("orbit_acc_slots_{}", Uuid::new_v4().simple()));
        let mgr = AccountSlotsManager::open(&dir);

        let (s1, _, _) = mgr
            .create_slot(ProviderKind::Codex, "A".into(), None)
            .await
            .expect("s1");
        let (s2, _, _) = mgr
            .create_slot(ProviderKind::Codex, "B".into(), None)
            .await
            .expect("s2");
        let (s3, _, _) = mgr
            .create_slot(ProviderKind::Codex, "C".into(), None)
            .await
            .expect("s3");
        assert_eq!(
            (
                s1.slot_id.as_str(),
                s2.slot_id.as_str(),
                s3.slot_id.as_str()
            ),
            ("slot_1", "slot_2", "slot_3")
        );

        // 4th slot rejected.
        assert!(
            mgr.create_slot(ProviderKind::Codex, "D".into(), None)
                .await
                .is_err()
        );

        // Delete slot_2 -> next created slot MUST be slot_4 (S4: never reuse deleted slot_2!).
        mgr.delete_slot(ProviderKind::Codex, "slot_2")
            .await
            .expect("delete");
        let (s4, _, _) = mgr
            .create_slot(ProviderKind::Codex, "D".into(), None)
            .await
            .expect("s4");
        assert_eq!(s4.slot_id, "slot_4");

        // Personal OAuth Antigravity single-host rejected; GCP ADC & API Key allowed.
        assert!(
            mgr.create_slot(ProviderKind::Antigravity, "Personal".into(), None)
                .await
                .is_err()
        );
        let (agy_adc, _, _) = mgr
            .create_slot(
                ProviderKind::Antigravity,
                "GCP ADC".into(),
                Some(AccountIsolationKind::GcpAdc),
            )
            .await
            .expect("adc");
        assert_eq!(agy_adc.isolation_kind, AccountIsolationKind::GcpAdc);

        let caps = mgr.capabilities();
        let agy_cap = caps
            .iter()
            .find(|c| c.provider == ProviderKind::Antigravity)
            .expect("agy capability");
        assert!(!agy_cap.supported);
        assert_eq!(agy_cap.max_slots, 1);
        assert_eq!(
            agy_cap.isolation_kind,
            AccountIsolationKind::SingleHostUnsupported
        );
        assert_eq!(
            agy_cap.supported_isolation_kinds,
            vec![AccountIsolationKind::GcpAdc, AccountIsolationKind::ApiKey]
        );

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let cfg_mode = std::fs::metadata(dir.join(ACCOUNTS_CONFIG_FILE))
                .expect("meta")
                .permissions()
                .mode()
                & 0o777;
            assert_eq!(cfg_mode, 0o600);
            let slot_mode = std::fs::metadata(mgr.slot_dir(ProviderKind::Codex, "slot_1"))
                .expect("dir meta")
                .permissions()
                .mode()
                & 0o777;
            assert_eq!(slot_mode, 0o700);
        }

        // Security boundary: wire serialization has no local path strings.
        let json = serde_json::to_string(&mgr.list_slots().await).expect("json");
        assert!(!json.contains(&dir.to_string_lossy().to_string()));

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn failover_coordinator_handles_s1_through_s5_cleanly() {
        let dir =
            std::env::temp_dir().join(format!("orbit_failover_fsm_{}", Uuid::new_v4().simple()));
        let mgr = AccountSlotsManager::open(&dir);
        mgr.create_slot(ProviderKind::Codex, "Main".into(), None)
            .await
            .expect("s1");
        mgr.create_slot(ProviderKind::Codex, "Spare 2".into(), None)
            .await
            .expect("s2");
        mgr.create_slot(ProviderKind::Codex, "Spare 3".into(), None)
            .await
            .expect("s3");
        mgr.mark_slot_auth_state(
            ProviderKind::Codex,
            "slot_1",
            AccountSlotAuthState::Ready,
            None,
        )
        .await;
        mgr.mark_slot_auth_state(
            ProviderKind::Codex,
            "slot_2",
            AccountSlotAuthState::Ready,
            None,
        )
        .await;
        mgr.mark_slot_auth_state(
            ProviderKind::Codex,
            "slot_3",
            AccountSlotAuthState::Ready,
            None,
        )
        .await;

        let quotas = vec![
            ProviderQuotaSnapshot {
                provider: ProviderKind::Codex,
                account_slot_id: Some("slot_2".into()),
                account_label: None,
                windows: vec![QuotaWindow {
                    label: "5h".into(),
                    used_percent: 60.0,
                    resets_at: None,
                    unknown: false,
                }],
                credits_remaining: None,
                error: None,
                updated_at: Utc::now(),
            },
            ProviderQuotaSnapshot {
                provider: ProviderKind::Codex,
                account_slot_id: Some("slot_3".into()),
                account_label: None,
                windows: vec![QuotaWindow {
                    label: "5h".into(),
                    used_percent: 15.0,
                    resets_at: None,
                    unknown: false,
                }],
                credits_remaining: None,
                error: None,
                updated_at: Utc::now(),
            },
        ];

        // S5: Transient Burst 429 retries up to 3 times, then escalates to fresh probe.
        let burst = QuotaSignal {
            kind: QuotaSignalKind::BurstBackoff,
            status_code: Some(429),
            retry_after_secs: Some(3),
            resets_at: None,
            message: "rate limit".into(),
        };
        for attempt in 1..=3 {
            let (dir_res, st) = mgr
                .on_quota_signal(
                    "ag_1",
                    ProviderKind::Codex,
                    Some("slot_1"),
                    &burst,
                    false,
                    Some("m1"),
                    &quotas,
                )
                .await;
            assert!(matches!(dir_res, FailoverDirective::RetryAfterDelay { .. }));
            assert_eq!(st.burst_retries, attempt);
        }
        let (esc, _) = mgr
            .on_quota_signal(
                "ag_1",
                ProviderKind::Codex,
                Some("slot_1"),
                &burst,
                false,
                Some("m1"),
                &quotas,
            )
            .await;
        assert_eq!(esc, FailoverDirective::EscalateProbe);

        // S3: Mid-turn partial output / mutating tool -> PausedPartialTurn (no auto replay).
        let exhausted = QuotaSignal {
            kind: QuotaSignalKind::EntitlementExhausted,
            status_code: Some(429),
            retry_after_secs: None,
            resets_at: None,
            message: "usage_limit_reached".into(),
        };
        let (paused_dir, paused_st) = mgr
            .on_quota_signal(
                "ag_1",
                ProviderKind::Codex,
                Some("slot_1"),
                &exhausted,
                true,
                Some("m1"),
                &quotas,
            )
            .await;
        assert!(matches!(
            paused_dir,
            FailoverDirective::PausedPartialTurn { .. }
        ));
        assert_eq!(
            paused_st.status,
            ConversationFailoverStatus::PausedPartialTurn
        );

        // S1: Clean pre-effect exhaustion with Auto opt-in dynamically picks highest spare (slot_3 = 85%),
        // then when slot_3 also exhausts advances dynamically to slot_2 without sticking!
        mgr.set_policy(AccountFailoverPolicy {
            mode: AccountFailoverMode::AutoAfterOptIn,
            opt_in_confirmed: true,
            ..Default::default()
        })
        .await
        .expect("policy");

        let (d1, _) = mgr
            .on_quota_signal(
                "ag_2",
                ProviderKind::Codex,
                Some("slot_1"),
                &exhausted,
                false,
                Some("m2"),
                &quotas,
            )
            .await;
        assert_eq!(
            d1,
            FailoverDirective::AutoSwitch {
                target_slot_id: "slot_3".into()
            }
        );

        let (d2, _) = mgr
            .on_quota_signal(
                "ag_2",
                ProviderKind::Codex,
                Some("slot_3"),
                &exhausted,
                false,
                Some("m3"),
                &quotas,
            )
            .await;
        assert_eq!(
            d2,
            FailoverDirective::AutoSwitch {
                target_slot_id: "slot_2".into()
            }
        );

        // S2: DeliveryUncertain check & cancel unlocks conversation cleanly.
        let unc = mgr
            .mark_delivery_uncertain(
                "ag_2",
                ProviderKind::Codex,
                Some("slot_2"),
                "m_u",
                "timeout",
            )
            .await;
        assert_eq!(unc.status, ConversationFailoverStatus::DeliveryUncertain);
        let rec = mgr
            .reconcile_delivery(
                "ag_2",
                ProviderKind::Codex,
                FailoverReconcileAction::CancelPending,
                false,
            )
            .await;
        assert_eq!(rec.status, ConversationFailoverStatus::Idle);
        assert_eq!(rec.pending_msg_id, None);

        // Sporadic burst 429s separated by turn completion must reset burst_retries cleanly.
        let burst = QuotaSignal {
            kind: QuotaSignalKind::BurstBackoff,
            status_code: Some(429),
            retry_after_secs: Some(2),
            resets_at: None,
            message: "429".into(),
        };
        for _ in 0..4 {
            let (d, st) = mgr
                .on_quota_signal(
                    "ag_burst_reset",
                    ProviderKind::Codex,
                    Some("slot_2"),
                    &burst,
                    false,
                    Some("m_burst"),
                    &quotas,
                )
                .await;
            assert_eq!(
                d,
                FailoverDirective::RetryAfterDelay {
                    retry_after_secs: 2
                }
            );
            assert_eq!(st.burst_retries, 1);
            mgr.record_turn_succeeded("ag_burst_reset").await;
        }

        let _ = std::fs::remove_dir_all(&dir);
    }
}
