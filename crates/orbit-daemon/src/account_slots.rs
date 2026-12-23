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
#[cfg(test)]
use orbit_protocol::AccountSelectionStrategy;
use orbit_protocol::{
    AccountFailoverMode, AccountFailoverPolicy, AccountIsolationKind, AccountSlotAuthState,
    AccountSlotSchedulingRole, AccountSlotSelectionCandidate, ConversationFailoverState,
    ConversationFailoverStatus, DEFAULT_ACCOUNT_SLOT_ID, FailoverCandidateSummary,
    FailoverReconcileAction, MAX_ACCOUNT_SLOTS_PER_PROVIDER, ProviderAccountSlot, ProviderKind,
    ProviderLoginMethodOption, ProviderMultiAccountCapability, ProviderQuotaSnapshot,
    QuotaProbeStatus, QuotaSignal, QuotaSignalKind, account_slot_role_key, model_quota_pool_key,
    quota_snapshot_other_pool_healthy, quota_snapshot_pool_exhausted, quota_snapshot_pool_metrics,
    quota_snapshot_pool_remaining_for_model, quota_snapshot_pool_reset_at,
    rank_account_slot_candidates,
};
use orbit_providers::{detect_pi_wrapper_override, find_provider_executable};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use tokio::sync::RwLock;
#[cfg(test)]
use uuid::Uuid;

use crate::task_router::RoutingSlotAvailability;

pub const ACCOUNTS_CONFIG_FILE: &str = "accounts.json";
const ACCOUNT_SLOTS_DIR: &str = "account_slots";
const DETECTED_DEFAULTS_TTL_SECS: u64 = 60;
const ACTIVE_SLOT_QUOTA_TTL_SECS: u64 = 60;
const ANTIGRAVITY_ACTIVE_SLOT_QUOTA_TTL_SECS: u64 = 300;

/// Compute a stable, non-reversible SHA-256 fingerprint for an account email / principal ID.
pub fn principal_hash_for_identity(raw: &str) -> String {
    let normalized = raw.trim().to_ascii_lowercase();
    let digest = Sha256::digest(normalized.as_bytes());
    let mut hex = String::with_capacity(7 + 32);
    hex.push_str("sha256:");
    for b in &digest[..16] {
        use std::fmt::Write as _;
        let _ = write!(&mut hex, "{b:02x}");
    }
    hex
}

/// Non-credential Antigravity subdirectories & config files shared from the user's primary
/// `~/.gemini` directory into isolated OAuth slots (credentials/tokens are NEVER shared).
const ANTIGRAVITY_SHARED_DIRS: &[&str] = &[
    "antigravity-cli/skills",
    "antigravity-cli/builtin",
    "antigravity-cli/mcp",
    "antigravity-cli/bin",
];
const ANTIGRAVITY_SHARED_CONFIG_ENTRIES: &[&str] = &["config", "antigravity-cli/settings.json"];

fn share_antigravity_non_credential_entries(src_gemini: &Path, dst_gemini: &Path) {
    if crate::platform::workspace_cwds_equivalent(
        &src_gemini.to_string_lossy(),
        &dst_gemini.to_string_lossy(),
    ) {
        return;
    }
    #[cfg(unix)]
    {
        for rel in ANTIGRAVITY_SHARED_CONFIG_ENTRIES
            .iter()
            .chain(ANTIGRAVITY_SHARED_DIRS.iter())
        {
            let src = src_gemini.join(rel);
            let dst = dst_gemini.join(rel);
            if src.exists() && !dst.exists() && dst.symlink_metadata().is_err() {
                let _ = std::os::unix::fs::symlink(&src, &dst);
            }
        }
    }
    #[cfg(windows)]
    {
        // Use NTFS junctions for non-credential directories (zero admin privileges required!).
        for rel in ANTIGRAVITY_SHARED_DIRS {
            let src = src_gemini.join(rel);
            let dst = dst_gemini.join(rel);
            if src.is_dir() && !dst.exists() && dst.symlink_metadata().is_err() {
                let _ = crate::fast_copy::create_windows_dir_link(&src, &dst);
            }
        }
        // Safely copy non-credential config files (or junction if `config` is a directory).
        for rel in ANTIGRAVITY_SHARED_CONFIG_ENTRIES {
            let src = src_gemini.join(rel);
            let dst = dst_gemini.join(rel);
            if !src.exists() || dst.exists() || dst.symlink_metadata().is_ok() {
                continue;
            }
            let Ok(meta) = std::fs::symlink_metadata(&src) else {
                continue;
            };
            if crate::platform::metadata_is_link_or_reparse_point(&meta) {
                continue;
            }
            if meta.is_dir() {
                let _ = crate::fast_copy::create_windows_dir_link(&src, &dst);
            } else if meta.is_file() {
                if let Some(parent) = dst.parent() {
                    let _ = std::fs::create_dir_all(parent);
                }
                if std::fs::copy(&src, &dst).is_ok() {
                    let _ = crate::platform::harden_private_file_logged(&dst);
                }
            }
        }
    }
    #[cfg(not(any(unix, windows)))]
    {
        let _ = (src_gemini, dst_gemini);
    }
}

/// Prepare an isolated Antigravity Personal Google OAuth slot directory.
///
/// Creates/refreshes `<slot_dir>/.gemini/antigravity-cli/cache/antigravity-keyring-unavailable`
/// (paired with `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1` at launch) so `agy` (`agy login`,
/// `agy login --status`, `agy -p /usage`, and `agy acp --gemini-dir <slot_dir>/.gemini`) uses
/// isolated file token storage (`antigravity-oauth-token-unified` or legacy
/// `antigravity-oauth-token`) without touching OS Keyring, while sharing non-auth user
/// customizations (`config`, `settings.json`, `skills`, `builtin`, `mcp`, `bin`) from the host's
/// `~/.gemini` directory (symlinks on Unix; NTFS junctions + safe config copies on Windows).
pub fn prepare_antigravity_oauth_slot_dir(slot_dir: &Path) -> std::io::Result<()> {
    ensure_private_dir(slot_dir)?;
    let gemini_dir = slot_dir.join(".gemini");
    let app_dir = gemini_dir.join("antigravity-cli");
    let cache_dir = app_dir.join("cache");
    ensure_private_dir(&gemini_dir)?;
    ensure_private_dir(&app_dir)?;
    ensure_private_dir(&cache_dir)?;

    orbit_providers::antigravity::refresh_antigravity_slot_isolation_markers(slot_dir);

    if let Some(real_home) = crate::platform::resolve_user_home_dir() {
        let src_gemini = real_home.join(".gemini");
        share_antigravity_non_credential_entries(&src_gemini, &gemini_dir);
    }

    Ok(())
}

#[derive(Debug, Clone)]
struct DetectedDefaultAccount {
    email: Option<String>,
    principal_hash: Option<String>,
    auth_state: AccountSlotAuthState,
    cooldown_until: Option<DateTime<Utc>>,
    detected_at: DateTime<Utc>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
struct PersistedAccountsFile {
    #[serde(default)]
    next_seq_by_provider: HashMap<ProviderKind, u64>,
    #[serde(default)]
    slots: Vec<ProviderAccountSlot>,
    #[serde(default)]
    policy: AccountFailoverPolicy,
    /// Optional user-defined display aliases for host-default (`"default"`) slots per provider.
    #[serde(default)]
    default_labels: HashMap<ProviderKind, String>,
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

type PoolCooldownKey = (ProviderKind, String, &'static str);
type PoolCooldownMap = HashMap<PoolCooldownKey, Option<DateTime<Utc>>>;

pub struct AccountSlotsManager {
    home_dir: PathBuf,
    store_data: Arc<RwLock<PersistedAccountsFile>>,
    detected_defaults: Arc<RwLock<HashMap<ProviderKind, DetectedDefaultAccount>>>,
    detected_hermes: Arc<RwLock<Vec<ProviderAccountSlot>>>,
    detected_hermes_login_methods: Arc<std::sync::RwLock<Vec<ProviderLoginMethodOption>>>,
    last_default_scan_at: Arc<RwLock<Option<Instant>>>,
    failover_states: Arc<RwLock<HashMap<String, ConversationFailoverState>>>,
    failover_models: Arc<RwLock<HashMap<String, String>>>,
    exhausted_pool_cooldowns: Arc<RwLock<PoolCooldownMap>>,
    blocked_prompts: Arc<RwLock<HashMap<String, BlockedPromptRecord>>>,
    in_flight_keys: Arc<RwLock<HashSet<String>>>,
    last_spare_probe_at: Arc<RwLock<Option<Instant>>>,
    last_slot_probe_at: Arc<RwLock<HashMap<(ProviderKind, String), Instant>>>,
    last_known_quotas: Arc<RwLock<Vec<ProviderQuotaSnapshot>>>,
    #[cfg(test)]
    agy_exe_override: Option<PathBuf>,
}

impl AccountSlotsManager {
    pub fn open(home_dir: &Path) -> anyhow::Result<Arc<Self>> {
        let loaded = load_accounts_file(home_dir)?;
        Ok(Arc::new(Self {
            home_dir: home_dir.to_path_buf(),
            store_data: Arc::new(RwLock::new(loaded)),
            detected_defaults: Arc::new(RwLock::new(HashMap::new())),
            detected_hermes: Arc::new(RwLock::new(Vec::new())),
            detected_hermes_login_methods: Arc::new(std::sync::RwLock::new(Vec::new())),
            last_default_scan_at: Arc::new(RwLock::new(None)),
            failover_states: Arc::new(RwLock::new(HashMap::new())),
            failover_models: Arc::new(RwLock::new(HashMap::new())),
            exhausted_pool_cooldowns: Arc::new(RwLock::new(HashMap::new())),
            blocked_prompts: Arc::new(RwLock::new(HashMap::new())),
            in_flight_keys: Arc::new(RwLock::new(HashSet::new())),
            last_spare_probe_at: Arc::new(RwLock::new(None)),
            last_slot_probe_at: Arc::new(RwLock::new(HashMap::new())),
            last_known_quotas: Arc::new(RwLock::new(Vec::new())),
            #[cfg(test)]
            agy_exe_override: None,
        }))
    }

    #[cfg(all(test, unix))]
    pub(crate) fn open_with_agy_override(home_dir: &Path, agy_exe: PathBuf) -> Arc<Self> {
        let loaded = load_accounts_file(home_dir).expect("test accounts");
        Arc::new(Self {
            home_dir: home_dir.to_path_buf(),
            store_data: Arc::new(RwLock::new(loaded)),
            detected_defaults: Arc::new(RwLock::new(HashMap::new())),
            detected_hermes: Arc::new(RwLock::new(Vec::new())),
            detected_hermes_login_methods: Arc::new(std::sync::RwLock::new(Vec::new())),
            last_default_scan_at: Arc::new(RwLock::new(None)),
            failover_states: Arc::new(RwLock::new(HashMap::new())),
            failover_models: Arc::new(RwLock::new(HashMap::new())),
            exhausted_pool_cooldowns: Arc::new(RwLock::new(HashMap::new())),
            blocked_prompts: Arc::new(RwLock::new(HashMap::new())),
            in_flight_keys: Arc::new(RwLock::new(HashSet::new())),
            last_spare_probe_at: Arc::new(RwLock::new(None)),
            last_slot_probe_at: Arc::new(RwLock::new(HashMap::new())),
            last_known_quotas: Arc::new(RwLock::new(Vec::new())),
            agy_exe_override: Some(agy_exe),
        })
    }

    fn antigravity_exe(&self) -> Option<PathBuf> {
        #[cfg(test)]
        if let Some(ref exe) = self.agy_exe_override {
            return Some(exe.clone());
        }
        find_provider_executable(ProviderKind::Antigravity)
    }

    pub async fn update_cached_quotas(&self, snapshots: &[ProviderQuotaSnapshot]) -> bool {
        *self.last_known_quotas.write().await = snapshots.to_vec();
        self.clear_recovered_pool_cooldowns(snapshots).await;
        let mut changed = false;
        let mut map = self.detected_defaults.write().await;
        for (&provider, det) in map.iter_mut() {
            let Some(quota_snap) =
                find_quota_for_slot(snapshots, provider, DEFAULT_ACCOUNT_SLOT_ID)
            else {
                continue;
            };
            if quota_snap.error.is_some() {
                continue;
            }
            let Some(rem) = quota_snapshot_pool_remaining_for_model(quota_snap, None, false) else {
                continue;
            };
            if rem <= 0.01 {
                let reset = quota_snapshot_pool_reset_at(quota_snap, None);
                if det.auth_state != AccountSlotAuthState::Exhausted || det.cooldown_until != reset
                {
                    det.auth_state = AccountSlotAuthState::Exhausted;
                    det.cooldown_until = reset;
                    changed = true;
                }
            } else if rem > 5.0
                && (det.auth_state == AccountSlotAuthState::Exhausted
                    || det.cooldown_until.is_some())
            {
                det.auth_state = AccountSlotAuthState::Ready;
                det.cooldown_until = None;
                changed = true;
            }
        }
        changed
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

    pub fn hermes_login_methods(&self) -> Vec<ProviderLoginMethodOption> {
        self.detected_hermes_login_methods
            .read()
            .map(|guard| guard.clone())
            .unwrap_or_default()
    }

    /// Build honest host capability descriptors for multi-account onboarding UI & validation.
    pub fn capabilities(&self) -> Vec<ProviderMultiAccountCapability> {
        let claude_supported = !cfg!(target_os = "macos");
        let pi_wrapper = find_provider_executable(ProviderKind::Pi)
            .and_then(|exe| detect_pi_wrapper_override(&exe));
        let pi_supported = pi_wrapper.is_none();
        let hermes_login_methods = self.hermes_login_methods();

        let mut caps = vec![
            ProviderMultiAccountCapability {
                provider: ProviderKind::Codex,
                supported: true,
                max_slots: MAX_ACCOUNT_SLOTS_PER_PROVIDER as u8,
                isolation_kind: AccountIsolationKind::EnvDir,
                supported_isolation_kinds: vec![AccountIsolationKind::EnvDir],
                reason: None,
                alternatives: Vec::new(),
                login_methods: Vec::new(),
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
                login_methods: Vec::new(),
            },
            ProviderMultiAccountCapability {
                provider: ProviderKind::Antigravity,
                supported: true,
                max_slots: MAX_ACCOUNT_SLOTS_PER_PROVIDER as u8,
                isolation_kind: AccountIsolationKind::EnvDir,
                supported_isolation_kinds: vec![
                    AccountIsolationKind::EnvDir,
                    AccountIsolationKind::GcpAdc,
                    AccountIsolationKind::ApiKey,
                ],
                reason: None,
                alternatives: Vec::new(),
                login_methods: Vec::new(),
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
                login_methods: Vec::new(),
            },
        ];
        if !hermes_login_methods.is_empty() {
            caps.push(ProviderMultiAccountCapability {
                provider: ProviderKind::Acp,
                supported: true,
                max_slots: 0,
                isolation_kind: AccountIsolationKind::EnvDir,
                supported_isolation_kinds: vec![
                    AccountIsolationKind::EnvDir,
                    AccountIsolationKind::ApiKey,
                ],
                reason: None,
                alternatives: Vec::new(),
                login_methods: hermes_login_methods,
            });
        }
        caps
    }

    pub async fn list_slots(&self) -> Vec<ProviderAccountSlot> {
        self.store_data.read().await.slots.clone()
    }

    /// Return all effective accounts for UI, failover, and routing: auto-detected host default CLI
    /// logins (`slot_id = "default"`, `is_system_default = true`) combined with all Orbit-managed
    /// isolated slots (`slot_1`, `slot_2`, ...).
    pub async fn list_effective_slots(&self) -> Vec<ProviderAccountSlot> {
        let (persisted, default_labels) = {
            let guard = self.store_data.read().await;
            (guard.slots.clone(), guard.default_labels.clone())
        };
        let detected = self.detected_defaults.read().await.clone();
        let hermes_slots = self.detected_hermes.read().await.clone();
        let mut out = Vec::with_capacity(persisted.len() + detected.len() + hermes_slots.len());

        let provider_order = [
            ProviderKind::Antigravity,
            ProviderKind::Codex,
            ProviderKind::ClaudeCode,
            ProviderKind::Pi,
        ];
        for provider in provider_order {
            if let Some(det) = detected.get(&provider) {
                let persisted_has_default = persisted
                    .iter()
                    .any(|s| s.provider == provider && s.is_default);
                let label = default_labels
                    .get(&provider)
                    .map(|s| s.trim())
                    .filter(|s| !s.is_empty())
                    .map(ToOwned::to_owned)
                    .or_else(|| det.email.clone())
                    .unwrap_or_else(|| format!("{} (Default)", provider.display_name()));
                out.push(ProviderAccountSlot {
                    slot_id: DEFAULT_ACCOUNT_SLOT_ID.to_string(),
                    provider,
                    label,
                    isolation_kind: AccountIsolationKind::EnvDir,
                    account_email: det.email.clone(),
                    is_system_default: true,
                    principal_hash: det.principal_hash.clone(),
                    is_default: !persisted_has_default,
                    auth_state: det.auth_state,
                    cooldown_until: det.cooldown_until,
                    created_at: det.detected_at,
                    last_used_at: None,
                });
            }
            for s in persisted.iter().filter(|s| s.provider == provider) {
                out.push(s.clone());
            }
        }
        for s in persisted
            .into_iter()
            .filter(|s| !provider_order.contains(&s.provider))
        {
            out.push(s);
        }
        out.extend(hermes_slots);
        orbit_protocol::sort_provider_account_slots(&mut out);
        out
    }

    /// Refresh host-managed Hermes credential pools (`hermes auth list`) and dynamically
    /// discovered Hermes login methods. Returns `true` when either changed.
    pub async fn refresh_hermes_credentials(&self) -> bool {
        let (next_creds, next_methods) = tokio::join!(
            crate::account_login::hermes::list_credentials(&self.home_dir),
            crate::account_login::hermes::discover_login_methods(&self.home_dir),
        );
        let mut changed = false;
        {
            let mut guard = self.detected_hermes.write().await;
            if *guard != next_creds {
                *guard = next_creds;
                changed = true;
            }
        }
        if let Ok(mut guard) = self.detected_hermes_login_methods.write()
            && *guard != next_methods
        {
            *guard = next_methods;
            changed = true;
        }
        changed
    }

    /// Return cached `(email, principal_hash)` for the host's default CLI login of `provider`.
    pub async fn detected_default_identity(
        &self,
        provider: ProviderKind,
    ) -> Option<(Option<String>, Option<String>)> {
        self.detected_defaults
            .read()
            .await
            .get(&provider)
            .map(|d| (d.email.clone(), d.principal_hash.clone()))
    }

    /// Force-refresh default CLI login detection for a single provider and return its latest
    /// `(email, principal_hash)` if signed in. Used on quota exhaustion to detect external
    /// `agy login` / `codex login` / `claude auth login` account changes immediately.
    pub async fn refresh_default_identity_for(
        &self,
        provider: ProviderKind,
    ) -> Option<(Option<String>, Option<String>)> {
        let agy_exe = (provider == ProviderKind::Antigravity)
            .then(|| self.antigravity_exe())
            .flatten();
        let probed = probe_default_account_for(provider, agy_exe.as_deref()).await;
        let mut map = self.detected_defaults.write().await;
        match probed {
            Some((email, principal_key)) => {
                let p_hash = principal_key
                    .as_deref()
                    .or(email.as_deref())
                    .map(principal_hash_for_identity);
                let prev = map.get(&provider);
                let changed = prev.is_some_and(|p| p.principal_hash != p_hash);
                let prev_detected_at = prev.map_or_else(Utc::now, |p| p.detected_at);
                let (auth_state, cooldown_until) = if changed {
                    (AccountSlotAuthState::Ready, None)
                } else if let Some(p) = prev {
                    (p.auth_state, p.cooldown_until)
                } else {
                    (AccountSlotAuthState::Ready, None)
                };
                map.insert(
                    provider,
                    DetectedDefaultAccount {
                        email: email.clone(),
                        principal_hash: p_hash.clone(),
                        auth_state,
                        cooldown_until,
                        detected_at: prev_detected_at,
                    },
                );
                Some((email, p_hash))
            }
            None => {
                map.remove(&provider);
                None
            }
        }
    }

    pub async fn is_detected_accounts_stale(&self) -> bool {
        let last = self.last_default_scan_at.read().await;
        last.is_none_or(|t| {
            Instant::now().saturating_duration_since(t).as_secs() >= DETECTED_DEFAULTS_TTL_SECS
        })
    }

    /// Scan host default CLI logins (Antigravity, Codex, Claude Code) and backfill any persisted
    /// isolated slots whose credentials exist on disk. Cached with a 60s TTL unless `force = true`.
    /// Returns `true` when any detected account identity or state changed.
    pub async fn refresh_detected_accounts(&self, force: bool) -> bool {
        {
            let last = self.last_default_scan_at.read().await;
            if !force
                && last.is_some_and(|t| {
                    Instant::now().saturating_duration_since(t).as_secs()
                        < DETECTED_DEFAULTS_TTL_SECS
                })
            {
                return false;
            }
        }
        *self.last_default_scan_at.write().await = Some(Instant::now());

        let agy_exe = self.antigravity_exe();
        let (agy_res, codex_res, claude_res, hermes_res, hermes_methods) = tokio::join!(
            probe_default_account_for(ProviderKind::Antigravity, agy_exe.as_deref()),
            probe_default_account_for(ProviderKind::Codex, None),
            probe_default_account_for(ProviderKind::ClaudeCode, None),
            crate::account_login::hermes::list_credentials(&self.home_dir),
            crate::account_login::hermes::discover_login_methods(&self.home_dir),
        );

        let quotas = self.last_known_quotas.read().await.clone();
        let now = Utc::now();
        let mut changed = false;
        {
            let mut hermes_guard = self.detected_hermes.write().await;
            if *hermes_guard != hermes_res {
                *hermes_guard = hermes_res;
                changed = true;
            }
        }
        if let Ok(mut methods_guard) = self.detected_hermes_login_methods.write()
            && *methods_guard != hermes_methods
        {
            *methods_guard = hermes_methods;
            changed = true;
        }
        {
            let mut map = self.detected_defaults.write().await;
            for (provider, res) in [
                (ProviderKind::Antigravity, agy_res),
                (ProviderKind::Codex, codex_res),
                (ProviderKind::ClaudeCode, claude_res),
            ] {
                match res {
                    Some((mut email, principal_key)) => {
                        if email.is_none() {
                            email = quotas
                                .iter()
                                .find(|q| q.provider == provider && q.account_slot_id.is_none())
                                .and_then(|q| q.account_label.clone());
                        }
                        let p_hash = principal_key
                            .as_deref()
                            .or(email.as_deref())
                            .map(principal_hash_for_identity);
                        let prev = map.get(&provider);
                        let prev_detected_at = prev.map_or(now, |p| p.detected_at);
                        let identity_changed = prev.is_some_and(|p| {
                            (p.principal_hash.is_some()
                                && p_hash.is_some()
                                && p.principal_hash != p_hash)
                                || (p.email.is_some() && email.is_some() && p.email != email)
                        });
                        let quota_snap =
                            find_quota_for_slot(&quotas, provider, DEFAULT_ACCOUNT_SLOT_ID);
                        let rem = quota_snap
                            .filter(|q| q.error.is_none())
                            .and_then(|q| quota_snapshot_pool_remaining_for_model(q, None, false));
                        let (auth_state, cooldown_until) = if identity_changed {
                            (AccountSlotAuthState::Ready, None)
                        } else if rem.is_some_and(|r| r <= 0.01) {
                            let reset =
                                quota_snap.and_then(|q| quota_snapshot_pool_reset_at(q, None));
                            (AccountSlotAuthState::Exhausted, reset)
                        } else if rem.is_some_and(|r| r > 5.0) {
                            (AccountSlotAuthState::Ready, None)
                        } else if let Some(p) = prev
                            && p.auth_state == AccountSlotAuthState::Exhausted
                            && p.cooldown_until.is_some_and(|u| u > now)
                        {
                            (p.auth_state, p.cooldown_until)
                        } else {
                            (AccountSlotAuthState::Ready, None)
                        };
                        let entry_changed = prev.is_none_or(|p| {
                            p.email != email
                                || p.principal_hash != p_hash
                                || p.auth_state != auth_state
                                || p.cooldown_until != cooldown_until
                        });
                        if entry_changed {
                            changed = true;
                        }
                        map.insert(
                            provider,
                            DetectedDefaultAccount {
                                email,
                                principal_hash: p_hash,
                                auth_state,
                                cooldown_until,
                                detected_at: prev_detected_at,
                            },
                        );
                    }
                    None => {
                        if map.remove(&provider).is_some() {
                            changed = true;
                        }
                    }
                }
            }
        }

        // Backfill persisted isolated slots that have credentials on disk without identity metadata.
        let persisted = self.list_slots().await;
        for slot in persisted {
            if slot.account_email.is_some()
                && slot.auth_state != AccountSlotAuthState::Unauthenticated
            {
                continue;
            }
            let dir = self.slot_dir(slot.provider, &slot.slot_id);
            match (slot.provider, slot.isolation_kind) {
                (ProviderKind::Antigravity, AccountIsolationKind::EnvDir) => {
                    if let Some(exe) = self.antigravity_exe() {
                        let st =
                            orbit_providers::probe_antigravity_login_status(&exe, Some(&dir)).await;
                        if st.logged_in {
                            let hash = st.email.as_deref().map(principal_hash_for_identity);
                            self.update_slot_identity(
                                slot.provider,
                                &slot.slot_id,
                                st.email,
                                hash,
                                AccountSlotAuthState::Ready,
                                false,
                            )
                            .await;
                            changed = true;
                        }
                    }
                }
                (ProviderKind::Codex, _) => {
                    let id = orbit_providers::detect_codex_account_identity(&dir);
                    if id.logged_in {
                        let hash = id
                            .email
                            .as_deref()
                            .or(id.account_id.as_deref())
                            .map(principal_hash_for_identity);
                        self.update_slot_identity(
                            slot.provider,
                            &slot.slot_id,
                            id.email,
                            hash,
                            AccountSlotAuthState::Ready,
                            false,
                        )
                        .await;
                        changed = true;
                    }
                }
                (ProviderKind::ClaudeCode, _) => {
                    let exe = find_provider_executable(ProviderKind::ClaudeCode);
                    let id =
                        orbit_providers::detect_claude_account_identity(exe.as_deref(), Some(&dir))
                            .await;
                    if id.logged_in {
                        let email_or_sub = id.email.or(id.subscription_label);
                        let hash = email_or_sub.as_deref().map(principal_hash_for_identity);
                        self.update_slot_identity(
                            slot.provider,
                            &slot.slot_id,
                            email_or_sub,
                            hash,
                            AccountSlotAuthState::Ready,
                            false,
                        )
                        .await;
                        changed = true;
                    }
                }
                _ => {}
            }
        }
        changed
    }

    /// Check whether `principal_hash` already belongs to another slot (including `"default"`)
    /// for the same `provider`.
    pub async fn find_duplicate_slot_by_principal(
        &self,
        provider: ProviderKind,
        principal_hash: &str,
        exclude_slot_id: Option<&str>,
    ) -> Option<String> {
        let effective = self.list_effective_slots().await;
        effective
            .into_iter()
            .find(|s| {
                s.provider == provider
                    && exclude_slot_id.is_none_or(|ex| ex != s.slot_id)
                    && s.principal_hash.as_deref() == Some(principal_hash)
            })
            .map(|s| s.slot_id)
    }

    /// Update a persisted slot's verified identity after sign-in or credential detection.
    pub async fn update_slot_identity(
        &self,
        provider: ProviderKind,
        slot_id: &str,
        account_email: Option<String>,
        principal_hash: Option<String>,
        auth_state: AccountSlotAuthState,
        replace_auto_label: bool,
    ) {
        let mut data = self.store_data.write().await;
        if let Some(slot) = data
            .slots
            .iter_mut()
            .find(|s| s.provider == provider && s.slot_id == slot_id)
        {
            if let Some(ref email) = account_email {
                if replace_auto_label
                    || slot
                        .label
                        .starts_with(&format!("{} #", provider.display_name()))
                {
                    slot.label = email.clone();
                }
                slot.account_email = Some(email.clone());
            }
            if principal_hash.is_some() {
                slot.principal_hash = principal_hash;
            }
            slot.auth_state = auth_state;
            if auth_state == AccountSlotAuthState::Ready {
                slot.cooldown_until = None;
            }
            let _ = save_accounts_file_atomic(&self.home_dir, &data);
        }
    }

    /// Probe quota immediately for one specific slot (e.g. right after guided login finishes) and
    /// merge it into `last_known_quotas`.
    pub async fn probe_single_slot_quota(
        &self,
        provider: ProviderKind,
        slot_id: &str,
    ) -> Option<ProviderQuotaSnapshot> {
        let is_default = slot_id == DEFAULT_ACCOUNT_SLOT_ID;
        let dir = self.slot_dir(provider, slot_id);
        let mut snap = match provider {
            ProviderKind::Antigravity => {
                let exe = self.antigravity_exe()?;
                if is_default {
                    orbit_providers::antigravity::probe_antigravity_quota(&exe).await
                } else {
                    orbit_providers::probe_antigravity_quota_in_dir(&exe, &dir, slot_id).await
                }
            }
            ProviderKind::Codex => {
                if is_default {
                    orbit_providers::codex::probe_codex_quota().await
                } else {
                    orbit_providers::probe_codex_quota_in_dir(&dir, Some(slot_id)).await
                }
            }
            ProviderKind::ClaudeCode => {
                if is_default {
                    orbit_providers::claude::probe_claude_quota().await
                } else {
                    orbit_providers::probe_claude_quota_in_dir(&dir, Some(slot_id)).await
                }
            }
            _ => return None,
        };
        if snap.account_label.is_none()
            && !is_default
            && let Some(slot_meta) = self.get_slot(provider, slot_id).await
        {
            snap.account_label = slot_meta.account_email.or_else(|| {
                let trimmed = slot_meta.label.trim();
                (!trimmed.is_empty()).then(|| trimmed.to_string())
            });
        }
        {
            let mut quotas = self.last_known_quotas.write().await;
            let target_key = (!is_default).then_some(slot_id);
            quotas.retain(|q| {
                !(q.provider == provider && q.account_slot_id.as_deref() == target_key)
            });
            quotas.push(snap.clone());
            orbit_protocol::canonicalize_provider_quotas(&mut quotas);
        }
        self.clear_recovered_pool_cooldowns(std::slice::from_ref(&snap))
            .await;
        if quota_snapshot_indicates_auth_required(&snap) {
            self.mark_slot_auth_state(provider, slot_id, AccountSlotAuthState::AuthRequired, None)
                .await;
        } else if snap.error.is_none()
            && let Some(rem) = quota_snapshot_pool_remaining_for_model(&snap, None, false)
        {
            if rem <= 0.01 {
                let earliest_reset = quota_snapshot_pool_reset_at(&snap, None);
                self.mark_slot_auth_state(
                    provider,
                    slot_id,
                    AccountSlotAuthState::Exhausted,
                    earliest_reset,
                )
                .await;
            } else if rem > 5.0
                && let Some(slot_meta) = self.get_slot(provider, slot_id).await
                && (slot_meta.auth_state == AccountSlotAuthState::Exhausted
                    || slot_meta.cooldown_until.is_some())
            {
                self.mark_slot_auth_state(provider, slot_id, AccountSlotAuthState::Ready, None)
                    .await;
            }
        }
        Some(snap)
    }

    /// Resolve per-slot credential fingerprints for multi-account quota series partitioning.
    pub async fn slot_auth_fingerprints(&self) -> HashMap<(ProviderKind, String), String> {
        let slots = self.list_slots().await;
        let items: Vec<(ProviderKind, String, PathBuf)> = slots
            .into_iter()
            .map(|s| {
                let dir = self.slot_dir(s.provider, &s.slot_id);
                (s.provider, s.slot_id, dir)
            })
            .collect();
        tokio::task::spawn_blocking(move || {
            let mut out = HashMap::with_capacity(items.len());
            for (provider, slot_id, dir) in items {
                let fp = match provider {
                    ProviderKind::Codex => {
                        orbit_providers::auth_fingerprint::codex_auth_fingerprint_in_dir(&dir)
                    }
                    ProviderKind::ClaudeCode => {
                        orbit_providers::auth_fingerprint::claude_auth_fingerprint_in_dir(&dir)
                    }
                    ProviderKind::Antigravity => {
                        let agy_data_dir = dir.join(".gemini").join("antigravity-cli");
                        orbit_providers::auth_fingerprint::antigravity_auth_fingerprint_in_dir(
                            &agy_data_dir,
                        )
                    }
                    _ => None,
                };
                if let Some(fp) = fp {
                    out.insert((provider, slot_id.clone()), format!("slot:{slot_id}:{fp}"));
                }
            }
            out
        })
        .await
        .unwrap_or_default()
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
        next.normalize_slot_roles();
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
        } else if provider == ProviderKind::Antigravity && isolation == AccountIsolationKind::EnvDir
        {
            prepare_antigravity_oauth_slot_dir(&slot_path)?;
        }

        let has_detected_default = self.detected_defaults.read().await.contains_key(&provider);
        let is_default = current_count == 0 && !has_detected_default;
        let now = Utc::now();
        let slot = ProviderAccountSlot {
            slot_id,
            provider,
            label: clean_label,
            isolation_kind: isolation,
            account_email: None,
            is_system_default: false,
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
                "Sign in with ChatGPT for this isolated Codex account slot.".to_string(),
            ),
            (ProviderKind::ClaudeCode, _) => (
                Some("claude auth login".to_string()),
                "Sign in with Claude for this isolated Claude Code account slot.".to_string(),
            ),
            (ProviderKind::Antigravity, AccountIsolationKind::EnvDir) => (
                Some("agy login".to_string()),
                "Sign in with Google for this isolated Antigravity account slot.".to_string(),
            ),
            (ProviderKind::Antigravity, AccountIsolationKind::GcpAdc) => (
                Some("gcloud auth application-default login".to_string()),
                "Authenticate GCP ADC credentials inside the isolated Antigravity ADC slot."
                    .to_string(),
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

    /// Remove a slot from `accounts.json` and in-memory caches, returning the isolated slot
    /// directory path to remove from disk AFTER callers finish stopping live shims & `/btw` workers.
    pub async fn remove_slot_from_registry(
        &self,
        provider: ProviderKind,
        slot_id: &str,
    ) -> anyhow::Result<Option<PathBuf>> {
        if provider == ProviderKind::Acp && slot_id.starts_with("hermes:") {
            crate::account_login::hermes::remove_credential(&self.home_dir, slot_id).await?;
            let _ = self.refresh_hermes_credentials().await;
            return Ok(None);
        }
        if slot_id == DEFAULT_ACCOUNT_SLOT_ID {
            anyhow::bail!(
                "cannot remove the host's default {} CLI login slot",
                provider.display_name()
            );
        }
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
        let has_detected_default = self.detected_defaults.read().await.contains_key(&provider);
        if removed_was_default
            && !has_detected_default
            && let Some(first_remaining) = data.slots.iter_mut().find(|s| s.provider == provider)
        {
            first_remaining.is_default = true;
        }
        data.policy
            .slot_roles
            .remove(&account_slot_role_key(provider, slot_id));
        save_accounts_file_atomic(&self.home_dir, &data)?;
        drop(data);
        self.last_known_quotas
            .write()
            .await
            .retain(|q| !(q.provider == provider && q.account_slot_id.as_deref() == Some(slot_id)));
        self.last_slot_probe_at
            .write()
            .await
            .remove(&(provider, slot_id.to_string()));
        self.exhausted_pool_cooldowns
            .write()
            .await
            .retain(|(p, sid, _), _| !(*p == provider && sid == slot_id));
        Ok(Some(self.slot_dir(provider, slot_id)))
    }

    pub async fn delete_slot(&self, provider: ProviderKind, slot_id: &str) -> anyhow::Result<()> {
        if let Some(dir) = self.remove_slot_from_registry(provider, slot_id).await? {
            let _ = std::fs::remove_dir_all(dir);
        }
        Ok(())
    }

    pub async fn set_default_slot(
        &self,
        provider: ProviderKind,
        slot_id: &str,
    ) -> anyhow::Result<()> {
        if provider == ProviderKind::Acp && slot_id.starts_with("hermes:") {
            crate::account_login::hermes::set_active_credential(&self.home_dir, slot_id).await?;
            let _ = self.refresh_hermes_credentials().await;
            return Ok(());
        }
        if slot_id == DEFAULT_ACCOUNT_SLOT_ID {
            let mut data = self.store_data.write().await;
            for s in &mut data.slots {
                if s.provider == provider {
                    s.is_default = false;
                }
            }
            save_accounts_file_atomic(&self.home_dir, &data)?;
            return Ok(());
        }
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

    /// Rename the display alias of an existing account slot (including the host `"default"` slot).
    pub async fn rename_slot(
        &self,
        provider: ProviderKind,
        slot_id: &str,
        label: &str,
    ) -> anyhow::Result<ProviderAccountSlot> {
        if provider == ProviderKind::Acp && slot_id.starts_with("hermes:") {
            anyhow::bail!("Hermes credential pools cannot be renamed inside Orbit");
        }
        let trimmed = label.trim();
        if trimmed.is_empty() {
            anyhow::bail!("account slot label cannot be empty");
        }
        if trimmed.chars().count() > 64 {
            anyhow::bail!("account slot label must be 64 characters or fewer");
        }
        if slot_id == DEFAULT_ACCOUNT_SLOT_ID {
            if !self.detected_defaults.read().await.contains_key(&provider) {
                anyhow::bail!(
                    "default account slot for {} is not signed in",
                    provider.display_name()
                );
            }
            let mut data = self.store_data.write().await;
            data.default_labels.insert(provider, trimmed.to_string());
            save_accounts_file_atomic(&self.home_dir, &data)?;
            drop(data);
            return self
                .get_slot(provider, DEFAULT_ACCOUNT_SLOT_ID)
                .await
                .ok_or_else(|| anyhow::anyhow!("default slot for {} not found", provider.slug()));
        }
        let mut data = self.store_data.write().await;
        let Some(slot) = data
            .slots
            .iter_mut()
            .find(|s| s.provider == provider && s.slot_id == slot_id)
        else {
            anyhow::bail!("account slot `{slot_id}` for {} not found", provider.slug());
        };
        slot.label = trimmed.to_string();
        let updated = slot.clone();
        save_accounts_file_atomic(&self.home_dir, &data)?;
        Ok(updated)
    }

    async fn build_selection_candidates_for_provider(
        &self,
        provider: ProviderKind,
        model: Option<&str>,
        quotas: &[ProviderQuotaSnapshot],
        active_running_counts: &HashMap<(ProviderKind, String), usize>,
        now: DateTime<Utc>,
    ) -> (
        AccountFailoverPolicy,
        Vec<ProviderAccountSlot>,
        Vec<AccountSlotSelectionCandidate>,
    ) {
        let policy = self.get_policy().await;
        let effective: Vec<ProviderAccountSlot> = self
            .list_effective_slots()
            .await
            .into_iter()
            .filter(|s| s.provider == provider)
            .collect();
        let pool_cooldowns = self.exhausted_pool_cooldowns.read().await.clone();
        let model_pool = model.and_then(|m| model_quota_pool_key(provider, m));
        let mut candidates = Vec::with_capacity(effective.len());
        for slot in &effective {
            let role = policy.role_for(provider, &slot.slot_id);
            let snap =
                find_quota_for_slot(quotas, provider, &slot.slot_id).filter(|q| q.error.is_none());
            let metrics = snap
                .map(|q| quota_snapshot_pool_metrics(q, model))
                .unwrap_or_default();
            let auth_blocked = matches!(
                slot.auth_state,
                AccountSlotAuthState::AuthRequired
                    | AccountSlotAuthState::Unauthenticated
                    | AccountSlotAuthState::Exhausted
            );
            let in_cooldown = slot.cooldown_until.is_some_and(|until| until > now);
            let pool_in_cooldown = model_pool
                .and_then(|pk| pool_cooldowns.get(&(provider, slot.slot_id.clone(), pk)))
                .is_some_and(|until_opt| until_opt.is_none_or(|until| until > now));
            let is_available =
                !auth_blocked && !in_cooldown && !pool_in_cooldown && !metrics.is_exhausted;
            let active_running_count = active_running_counts
                .get(&(provider, slot.slot_id.clone()))
                .copied()
                .unwrap_or(0);
            candidates.push(AccountSlotSelectionCandidate {
                slot_id: slot.slot_id.clone(),
                is_default: slot.is_default,
                role,
                is_available,
                metrics,
                active_running_count,
            });
        }
        (policy, effective, candidates)
    }

    /// Select the account slot to bind when starting a new conversation/subagent without an
    /// explicit slot override. Honors `AccountFailoverPolicy::new_session_strategy`, per-slot
    /// scheduling roles (`Auto` > `Standby`, excluding `Paused`), active model-pool exhaustion
    /// skipping (even under `DefaultSlot`), and concurrent running load spread.
    pub async fn select_slot_for_new_session_with_load(
        &self,
        provider: ProviderKind,
        model: Option<&str>,
        active_running_counts: &HashMap<(ProviderKind, String), usize>,
    ) -> Option<String> {
        if provider == ProviderKind::Acp {
            return None;
        }
        let quotas = self.last_known_quotas.read().await.clone();
        let now = Utc::now();
        let (policy, effective, candidates) = self
            .build_selection_candidates_for_provider(
                provider,
                model,
                &quotas,
                active_running_counts,
                now,
            )
            .await;
        if effective.len() <= 1 {
            return self.default_slot_for(provider).await;
        }
        let ranked = rank_account_slot_candidates(&candidates, policy.new_session_strategy, now);
        ranked
            .into_iter()
            .next()
            .or(self.default_slot_for(provider).await)
    }

    /// Convenience wrapper around [`Self::select_slot_for_new_session_with_load`] with zero active
    /// concurrency counts.
    pub async fn select_slot_for_new_session(
        &self,
        provider: ProviderKind,
        model: Option<&str>,
    ) -> Option<String> {
        self.select_slot_for_new_session_with_load(provider, model, &HashMap::new())
            .await
    }

    /// Return an isolated Antigravity `EnvDir` slot directory for live ACP model probing when
    /// the effective default is an isolated slot (or when the host default login is absent).
    pub async fn antigravity_model_probe_slot_dir(&self) -> Option<PathBuf> {
        let default_slot = self.default_slot_for(ProviderKind::Antigravity).await;
        if let Some(ref sid) = default_slot
            && sid != DEFAULT_ACCOUNT_SLOT_ID
            && let Some(slot) = self.get_slot(ProviderKind::Antigravity, sid).await
            && slot.isolation_kind == AccountIsolationKind::EnvDir
            && !matches!(
                slot.auth_state,
                AccountSlotAuthState::AuthRequired | AccountSlotAuthState::Unauthenticated
            )
        {
            let dir = self.slot_dir(ProviderKind::Antigravity, sid);
            if dir.is_dir() {
                return Some(dir);
            }
        }
        let has_ready_default = self
            .detected_defaults
            .read()
            .await
            .get(&ProviderKind::Antigravity)
            .is_some_and(|d| {
                !matches!(
                    d.auth_state,
                    AccountSlotAuthState::AuthRequired | AccountSlotAuthState::Unauthenticated
                )
            });
        if has_ready_default {
            return None;
        }
        let persisted = self.list_slots().await;
        for slot in persisted {
            if slot.provider == ProviderKind::Antigravity
                && slot.isolation_kind == AccountIsolationKind::EnvDir
                && !matches!(
                    slot.auth_state,
                    AccountSlotAuthState::AuthRequired | AccountSlotAuthState::Unauthenticated
                )
            {
                let dir = self.slot_dir(ProviderKind::Antigravity, &slot.slot_id);
                if dir.is_dir() {
                    return Some(dir);
                }
            }
        }
        None
    }

    /// Return providers that have at least one ready/authenticated Orbit-managed isolated slot.
    pub async fn ready_isolated_providers(&self) -> HashSet<ProviderKind> {
        self.store_data
            .read()
            .await
            .slots
            .iter()
            .filter(|s| {
                !matches!(
                    s.auth_state,
                    AccountSlotAuthState::AuthRequired | AccountSlotAuthState::Unauthenticated
                )
            })
            .map(|s| s.provider)
            .collect()
    }

    pub async fn has_detected_default(&self, provider: ProviderKind) -> bool {
        self.detected_defaults.read().await.contains_key(&provider)
    }

    pub async fn default_slot_for(&self, provider: ProviderKind) -> Option<String> {
        let data = self.store_data.read().await;
        if let Some(explicit) = data
            .slots
            .iter()
            .find(|s| s.provider == provider && s.is_default)
        {
            return Some(explicit.slot_id.clone());
        }
        if self.detected_defaults.read().await.contains_key(&provider) {
            return Some(DEFAULT_ACCOUNT_SLOT_ID.to_string());
        }
        data.slots
            .iter()
            .find(|s| s.provider == provider)
            .map(|s| s.slot_id.clone())
    }

    pub async fn get_slot(
        &self,
        provider: ProviderKind,
        slot_id: &str,
    ) -> Option<ProviderAccountSlot> {
        if slot_id == DEFAULT_ACCOUNT_SLOT_ID {
            let det = self.detected_defaults.read().await.get(&provider).cloned();
            let (persisted_has_default, custom_label) = {
                let guard = self.store_data.read().await;
                let has_def = guard
                    .slots
                    .iter()
                    .any(|s| s.provider == provider && s.is_default);
                let custom = guard
                    .default_labels
                    .get(&provider)
                    .map(|s| s.trim())
                    .filter(|s| !s.is_empty())
                    .map(ToOwned::to_owned);
                (has_def, custom)
            };
            let label = custom_label
                .or_else(|| det.as_ref().and_then(|d| d.email.clone()))
                .unwrap_or_else(|| format!("{} (Default)", provider.display_name()));
            return Some(ProviderAccountSlot {
                slot_id: DEFAULT_ACCOUNT_SLOT_ID.to_string(),
                provider,
                label,
                isolation_kind: AccountIsolationKind::EnvDir,
                account_email: det.as_ref().and_then(|d| d.email.clone()),
                is_system_default: true,
                principal_hash: det.as_ref().and_then(|d| d.principal_hash.clone()),
                is_default: !persisted_has_default,
                auth_state: det
                    .as_ref()
                    .map_or(AccountSlotAuthState::Ready, |d| d.auth_state),
                cooldown_until: det.as_ref().and_then(|d| d.cooldown_until),
                created_at: det.as_ref().map_or_else(Utc::now, |d| d.detected_at),
                last_used_at: None,
            });
        }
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
        if state == AccountSlotAuthState::Ready && cooldown_until.is_none() {
            self.exhausted_pool_cooldowns
                .write()
                .await
                .retain(|(p, sid, _), _| !(*p == provider && sid == slot_id));
        }
        if slot_id == DEFAULT_ACCOUNT_SLOT_ID {
            let mut map = self.detected_defaults.write().await;
            if let Some(det) = map.get_mut(&provider) {
                det.auth_state = state;
                det.cooldown_until = cooldown_until;
            }
            return;
        }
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
        if slot_id == DEFAULT_ACCOUNT_SLOT_ID {
            return HashMap::new();
        }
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
            (ProviderKind::Antigravity, AccountIsolationKind::EnvDir) => {
                let _ = prepare_antigravity_oauth_slot_dir(&dir);
                let gemini_dir = dir.join(".gemini");
                let app_data_dir = gemini_dir.join("antigravity-cli");
                env.insert(
                    "ORBIT_AGY_GEMINI_DIR".to_string(),
                    gemini_dir.to_string_lossy().to_string(),
                );
                env.insert(
                    "ANTIGRAVITY_EXECUTABLE_DATA_DIR".to_string(),
                    app_data_dir.to_string_lossy().to_string(),
                );
                env.insert(
                    orbit_providers::antigravity::AGY_FORCE_FILE_TOKEN_STORAGE_ENV.to_string(),
                    "1".to_string(),
                );
                env.insert("AGY_ADC_AUTH".to_string(), String::new());
                env.insert("GEMINI_API_KEY".to_string(), String::new());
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

    /// Return the single isolated slot directory that `/btw` OS sandboxes must expose when
    /// `slot_env` directs the active provider CLI to files inside `$ORBIT_HOME/account_slots`.
    ///
    /// Returns `None` for `"default"`, deleted/missing slots, or env-only isolation kinds (such
    /// as `ApiKey`, which passes `GEMINI_API_KEY` in-memory and needs no slot directory mount).
    pub fn sandbox_slot_dir_for(
        &self,
        provider: ProviderKind,
        slot_id: &str,
        slot_env: &HashMap<String, String>,
    ) -> Option<PathBuf> {
        if slot_id == DEFAULT_ACCOUNT_SLOT_ID || slot_env.is_empty() {
            return None;
        }
        let dir = self.slot_dir(provider, slot_id);
        if !dir.is_dir() {
            return None;
        }
        let env_references_dir = slot_env
            .values()
            .any(|v| !v.is_empty() && Path::new(v).starts_with(&dir));
        env_references_dir.then_some(dir)
    }

    /// Project current effective slots (detected default + isolated slots) + latest quota
    /// snapshots into `TaskRouter` availability rows.
    pub async fn routing_slot_availability(
        &self,
        quotas: &[ProviderQuotaSnapshot],
    ) -> Vec<RoutingSlotAvailability> {
        self.routing_slot_availability_for_model(quotas, None, false)
            .await
    }

    async fn clear_recovered_pool_cooldowns(&self, snapshots: &[ProviderQuotaSnapshot]) {
        let mut cooldowns = self.exhausted_pool_cooldowns.write().await;
        if cooldowns.is_empty() {
            return;
        }
        let now = Utc::now();
        cooldowns.retain(|(provider, slot_id, pool_key), until_opt| {
            if until_opt.is_some_and(|until| until <= now) {
                return false;
            }
            let Some(snap) =
                find_quota_for_slot(snapshots, *provider, slot_id).filter(|q| q.error.is_none())
            else {
                return true;
            };
            let probe_model = match (*provider, *pool_key) {
                (ProviderKind::Antigravity, "gemini") => Some("gemini-4-neon"),
                (ProviderKind::Antigravity, "claude_gpt") => Some("claude-sonnet-4-6"),
                (ProviderKind::ClaudeCode, "opus") => Some("claude-opus-4-6"),
                (ProviderKind::ClaudeCode, "general") => Some("claude-sonnet-4-6"),
                _ => None,
            };
            let recovered = quota_snapshot_pool_remaining_for_model(snap, probe_model, false)
                .is_some_and(|rem| rem > 5.0);
            !recovered
        });
    }

    /// Model-pool-aware variant of [`Self::routing_slot_availability`].
    pub async fn routing_slot_availability_for_model(
        &self,
        quotas: &[ProviderQuotaSnapshot],
        model: Option<&str>,
        prefer_weekly: bool,
    ) -> Vec<RoutingSlotAvailability> {
        let now = Utc::now();
        let policy = self.get_policy().await;
        let effective = self.list_effective_slots().await;
        let pool_cooldowns = self.exhausted_pool_cooldowns.read().await.clone();
        let mut out = Vec::with_capacity(effective.len());
        let mut by_provider: HashMap<ProviderKind, Vec<AccountSlotSelectionCandidate>> =
            HashMap::new();
        for slot in &effective {
            let role = policy.role_for(slot.provider, &slot.slot_id);
            let snap = find_quota_for_slot(quotas, slot.provider, &slot.slot_id)
                .filter(|q| q.error.is_none());
            let metrics = snap
                .map(|q| quota_snapshot_pool_metrics(q, model))
                .unwrap_or_default();
            let remaining =
                snap.and_then(|q| quota_snapshot_pool_remaining_for_model(q, model, prefer_weekly));
            let pool_exhausted = snap.is_some_and(|q| quota_snapshot_pool_exhausted(q, model));
            let pool_in_cooldown = model
                .and_then(|m| model_quota_pool_key(slot.provider, m))
                .and_then(|pk| pool_cooldowns.get(&(slot.provider, slot.slot_id.clone(), pk)))
                .is_some_and(|until_opt| until_opt.is_none_or(|until| until > now));
            let in_cooldown = slot.cooldown_until.is_some_and(|until| until > now);
            let exhausted = pool_exhausted
                || pool_in_cooldown
                || slot.auth_state == AccountSlotAuthState::Exhausted
                || in_cooldown;
            let auth_blocked = matches!(
                slot.auth_state,
                AccountSlotAuthState::AuthRequired | AccountSlotAuthState::Unauthenticated
            );
            let ready = !exhausted && !auth_blocked && role != AccountSlotSchedulingRole::Paused;
            by_provider
                .entry(slot.provider)
                .or_default()
                .push(AccountSlotSelectionCandidate {
                    slot_id: slot.slot_id.clone(),
                    is_default: slot.is_default,
                    role,
                    is_available: !exhausted && !auth_blocked,
                    metrics,
                    active_running_count: 0,
                });
            out.push(RoutingSlotAvailability {
                slot_id: slot.slot_id.clone(),
                provider: slot.provider,
                label: slot.label.clone(),
                remaining_percent: remaining,
                ready,
                is_default: slot.is_default,
                is_standby: role == AccountSlotSchedulingRole::Standby,
                preference_rank: None,
            });
        }
        let mut rank_lookup: HashMap<(ProviderKind, String), usize> = HashMap::new();
        for (prov, cands) in by_provider {
            for (rank, sid) in
                rank_account_slot_candidates(&cands, policy.new_session_strategy, now)
                    .into_iter()
                    .enumerate()
            {
                rank_lookup.insert((prov, sid), rank);
            }
        }
        for row in &mut out {
            row.preference_rank = rank_lookup
                .get(&(row.provider, row.slot_id.clone()))
                .copied();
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
    ///
    /// Preserves previously cached snapshots for spare slots skipped between lazy-poll windows so
    /// multi-account quota lists never drop or shuffle accounts between refreshes.
    pub async fn probe_configured_slot_quotas(
        &self,
        force_spares: bool,
    ) -> Vec<ProviderQuotaSnapshot> {
        self.probe_configured_slot_quotas_with_active(force_spares, &HashSet::new())
            .await
    }

    /// Same as [`Self::probe_configured_slot_quotas`], additionally treating any slot currently
    /// bound to a live agent shim (`active_slot_keys`) as an active slot refreshed on its per-slot
    /// polling TTL rather than waiting for `spare_probe_interval_secs`.
    pub async fn probe_configured_slot_quotas_with_active(
        &self,
        force_spares: bool,
        active_slot_keys: &HashSet<(ProviderKind, String)>,
    ) -> Vec<ProviderQuotaSnapshot> {
        self.probe_configured_slot_quotas_with_active_status(force_spares, active_slot_keys)
            .await
            .0
    }

    /// TTL-aware per-slot quota probing returning `(snapshots, any_freshly_probed)`.
    ///
    /// Enforces per-slot cooldowns (`60s` active/default, `300s` live Antigravity slot,
    /// `spare_probe_interval_secs` inactive spare) unless `force_spares` is `true`, avoiding
    /// redundant subprocess probes and spurious `AccountSlotsUpdated` broadcasts on cache hits.
    pub async fn probe_configured_slot_quotas_with_active_status(
        &self,
        force_spares: bool,
        active_slot_keys: &HashSet<(ProviderKind, String)>,
    ) -> (Vec<ProviderQuotaSnapshot>, bool) {
        let probe_spares = self.should_probe_spares(force_spares).await;
        let mut slots = self.list_slots().await;
        orbit_protocol::sort_provider_account_slots(&mut slots);
        let prev_cached = self.last_known_quotas.read().await.clone();
        let pool_cooldowns = self.exhausted_pool_cooldowns.read().await.clone();
        let agy_exe = self.antigravity_exe();
        let now_inst = Instant::now();
        let now_utc = Utc::now();
        let mut out = Vec::new();
        let mut any_freshly_probed = false;
        for slot in slots {
            let slot_key = (slot.provider, slot.slot_id.clone());
            let is_live_slot = active_slot_keys.contains(&slot_key);
            let is_active_slot = slot.is_default || is_live_slot;
            let cached_snap = prev_cached
                .iter()
                .find(|q| {
                    q.provider == slot.provider
                        && q.account_slot_id.as_deref() == Some(slot.slot_id.as_str())
                })
                .cloned();
            let last_probe_age_secs = self
                .last_slot_probe_at
                .read()
                .await
                .get(&slot_key)
                .map(|prev| now_inst.saturating_duration_since(*prev).as_secs());
            let reset_due = last_probe_age_secs.is_none_or(|age| age >= 30)
                && (slot.cooldown_until.is_some_and(|until| until <= now_utc)
                    || pool_cooldowns.iter().any(|((p, sid, _), until_opt)| {
                        *p == slot.provider
                            && sid == &slot.slot_id
                            && until_opt.is_some_and(|until| until <= now_utc)
                    })
                    || cached_snap.as_ref().is_some_and(|snap| {
                        snap.error.is_none()
                            && snap.windows.iter().any(|w| {
                                !w.unknown
                                    && w.used_percent.is_finite()
                                    && (100.0 - w.used_percent) <= 0.01
                                    && w.resets_at.is_some_and(|t| t <= now_utc)
                            })
                    }));
            let slot_ttl_secs = if is_live_slot && slot.provider == ProviderKind::Antigravity {
                ANTIGRAVITY_ACTIVE_SLOT_QUOTA_TTL_SECS
            } else {
                ACTIVE_SLOT_QUOTA_TTL_SECS
            };
            let within_active_ttl = !force_spares
                && !reset_due
                && cached_snap.is_some()
                && last_probe_age_secs.is_some_and(|age| age < slot_ttl_secs);
            if (!is_active_slot && !probe_spares && !reset_due)
                || (is_active_slot && within_active_ttl)
            {
                if let Some(cached) = cached_snap {
                    out.push(cached);
                }
                continue;
            }
            let dir = self.slot_dir(slot.provider, &slot.slot_id);
            let mut snap = match (slot.provider, slot.isolation_kind) {
                (ProviderKind::Codex, _) => {
                    orbit_providers::probe_codex_quota_in_dir(&dir, Some(&slot.slot_id)).await
                }
                (ProviderKind::ClaudeCode, _) => {
                    orbit_providers::probe_claude_quota_in_dir(&dir, Some(&slot.slot_id)).await
                }
                (ProviderKind::Antigravity, AccountIsolationKind::EnvDir) => {
                    let Some(ref exe) = agy_exe else {
                        continue;
                    };
                    orbit_providers::probe_antigravity_quota_in_dir(exe, &dir, &slot.slot_id).await
                }
                _ => continue,
            };
            self.last_slot_probe_at
                .write()
                .await
                .insert(slot_key, Instant::now());
            any_freshly_probed = true;
            if snap.account_label.is_none() {
                snap.account_label = slot.account_email.clone().or_else(|| {
                    let trimmed = slot.label.trim();
                    (!trimmed.is_empty()).then(|| trimmed.to_string())
                });
            }
            let rem = quota_snapshot_pool_remaining_for_model(&snap, None, false);
            if snap.error.is_some() || snap.effective_status() == QuotaProbeStatus::Unauthenticated
            {
                if quota_snapshot_indicates_auth_required(&snap) {
                    self.mark_slot_auth_state(
                        slot.provider,
                        &slot.slot_id,
                        AccountSlotAuthState::AuthRequired,
                        None,
                    )
                    .await;
                }
            } else if rem.is_some_and(|r| r <= 0.01) {
                let earliest_reset = quota_snapshot_pool_reset_at(&snap, None);
                self.mark_slot_auth_state(
                    slot.provider,
                    &slot.slot_id,
                    AccountSlotAuthState::Exhausted,
                    earliest_reset,
                )
                .await;
            } else {
                self.clear_recovered_pool_cooldowns(std::slice::from_ref(&snap))
                    .await;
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
        (out, any_freshly_probed)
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

    pub async fn peek_blocked_prompt(&self, agent_id: &str) -> Option<BlockedPromptRecord> {
        self.blocked_prompts.read().await.get(agent_id).cloned()
    }

    pub async fn take_blocked_prompt_matching(
        &self,
        agent_id: &str,
        expected_msg_id: &str,
    ) -> Option<BlockedPromptRecord> {
        let mut guard = self.blocked_prompts.write().await;
        if guard
            .get(agent_id)
            .is_some_and(|b| b.msg_id == expected_msg_id)
        {
            guard.remove(agent_id)
        } else {
            None
        }
    }

    pub async fn restore_blocked_prompt_if_absent(
        &self,
        agent_id: &str,
        record: BlockedPromptRecord,
    ) {
        let mut guard = self.blocked_prompts.write().await;
        guard.entry(agent_id.to_string()).or_insert(record);
    }

    pub async fn clear_failover_for_archived_agent(&self, agent_id: &str) {
        self.failover_states.write().await.remove(agent_id);
        self.failover_models.write().await.remove(agent_id);
        self.blocked_prompts.write().await.remove(agent_id);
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
        self.on_quota_signal_with_relogin(
            agent_id,
            provider,
            current_slot_id,
            signal,
            had_partial_output_or_mutating_tool,
            msg_id,
            quotas,
            None,
        )
        .await
    }

    /// Extended coordinator that also surfaces external host CLI re-logins (`external_relogin_account`)
    /// so stale long-lived shims (e.g. `agy acp`) reload immediately with the newly signed-in account.
    #[allow(clippy::too_many_arguments)]
    pub async fn on_quota_signal_with_relogin(
        &self,
        agent_id: &str,
        provider: ProviderKind,
        current_slot_id: Option<&str>,
        signal: &QuotaSignal,
        had_partial_output_or_mutating_tool: bool,
        msg_id: Option<&str>,
        quotas: &[ProviderQuotaSnapshot],
        external_relogin_account: Option<String>,
    ) -> (FailoverDirective, ConversationFailoverState) {
        self.on_quota_signal_for_model(
            agent_id,
            provider,
            None,
            current_slot_id,
            signal,
            had_partial_output_or_mutating_tool,
            msg_id,
            quotas,
            external_relogin_account,
        )
        .await
    }

    /// Model-pool-aware failover coordinator: avoids marking a dual-pool Antigravity/Claude slot
    /// globally `Exhausted` when another model pool still has healthy quota, and ranks candidate
    /// spare slots by weekly remaining quota for the active model pool.
    #[allow(clippy::too_many_arguments)]
    pub async fn on_quota_signal_for_model(
        &self,
        agent_id: &str,
        provider: ProviderKind,
        model: Option<&str>,
        current_slot_id: Option<&str>,
        signal: &QuotaSignal,
        had_partial_output_or_mutating_tool: bool,
        msg_id: Option<&str>,
        quotas: &[ProviderQuotaSnapshot],
        external_relogin_account: Option<String>,
    ) -> (FailoverDirective, ConversationFailoverState) {
        let policy = self.get_policy().await;
        let now = Utc::now();
        let effective_current = current_slot_id
            .filter(|s| !s.trim().is_empty())
            .unwrap_or(DEFAULT_ACCOUNT_SLOT_ID);

        let effective_msg_id = match msg_id {
            Some(id) => Some(id.to_string()),
            None => self
                .blocked_prompts
                .read()
                .await
                .get(agent_id)
                .map(|b| b.msg_id.clone()),
        };

        let mut states = self.failover_states.write().await;
        let prev = states
            .get(agent_id)
            .cloned()
            .unwrap_or(ConversationFailoverState {
                agent_id: agent_id.to_string(),
                provider,
                current_slot_id: Some(effective_current.to_string()),
                status: ConversationFailoverStatus::Idle,
                epoch: 1,
                generation: 0,
                burst_retries: 0,
                pending_msg_id: effective_msg_id.clone(),
                pending_switch_slot_id: None,
                candidates: Vec::new(),
                earliest_reset_at: signal.resets_at,
                partial_turn_summary: None,
                detail: None,
                default_credential_changed: false,
                detected_default_account: None,
                updated_at: now,
            });

        let mut next = prev.clone();
        next.current_slot_id = Some(effective_current.to_string());
        next.pending_msg_id = effective_msg_id.or(prev.pending_msg_id);
        next.default_credential_changed = external_relogin_account.is_some();
        next.detected_default_account = external_relogin_account.clone();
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

        // If the host's default CLI login changed externally (e.g. user ran `agy login` with a new
        // Google account while this `agy acp` process still cached the old account's token), mark
        // `"default"` ready and offer / auto-execute an in-place credential reload!
        if let Some(ref new_account) = external_relogin_account {
            self.mark_slot_auth_state(
                provider,
                DEFAULT_ACCOUNT_SLOT_ID,
                AccountSlotAuthState::Ready,
                None,
            )
            .await;
            let default_rem = find_quota_for_slot(quotas, provider, DEFAULT_ACCOUNT_SLOT_ID)
                .filter(|q| q.error.is_none())
                .and_then(|q| quota_snapshot_pool_remaining_for_model(q, model, true));
            let reload_candidate = FailoverCandidateSummary {
                slot_id: DEFAULT_ACCOUNT_SLOT_ID.to_string(),
                label: new_account.clone(),
                remaining_percent: default_rem,
                resets_at: None,
            };
            next.candidates = vec![reload_candidate];
            next.earliest_reset_at = signal.resets_at;
            next.burst_retries = 0;

            if !had_partial_output_or_mutating_tool
                && policy.mode == AccountFailoverMode::AutoAfterOptIn
                && policy.opt_in_confirmed
            {
                next.status = ConversationFailoverStatus::Switching;
                next.detail = Some(format!(
                    "Detected new sign-in `{new_account}`; reloading session credentials"
                ));
                states.insert(agent_id.to_string(), next.clone());
                return (
                    FailoverDirective::AutoSwitch {
                        target_slot_id: DEFAULT_ACCOUNT_SLOT_ID.to_string(),
                    },
                    next,
                );
            }

            next.status = if had_partial_output_or_mutating_tool {
                ConversationFailoverStatus::PausedPartialTurn
            } else {
                ConversationFailoverStatus::OfferAvailable
            };
            next.detail = Some(format!(
                "Host CLI is now signed in as `{new_account}`; reload this session to use the new account"
            ));
            let cands = next.candidates.clone();
            states.insert(agent_id.to_string(), next.clone());
            return if had_partial_output_or_mutating_tool {
                let summary = next.detail.clone().unwrap_or_default();
                (FailoverDirective::PausedPartialTurn { summary }, next)
            } else {
                (FailoverDirective::OfferSwitch { candidates: cands }, next)
            };
        }

        // Mark depleted source slot globally `Exhausted` unless a *strictly distinct* model pool
        // on a multi-pool provider (e.g. Antigravity `Gemini` while `Claude & GPT` hit 429) is
        // confirmed healthy. Never let a stale cached snapshot for the *same* pool (or any
        // single-pool provider like Codex) suppress marking the slot `Exhausted`.
        if let Some(m) = model.map(str::trim).filter(|m| !m.is_empty()) {
            self.failover_models
                .write()
                .await
                .insert(agent_id.to_string(), m.to_string());
        }
        let current_snap =
            find_quota_for_slot(quotas, provider, effective_current).filter(|q| q.error.is_none());
        let other_pool_healthy =
            current_snap.is_some_and(|s| quota_snapshot_other_pool_healthy(s, model));
        if other_pool_healthy {
            if let Some(pool_key) = model.and_then(|m| model_quota_pool_key(provider, m)) {
                self.exhausted_pool_cooldowns.write().await.insert(
                    (provider, effective_current.to_string(), pool_key),
                    signal.resets_at,
                );
            }
        } else {
            self.mark_slot_auth_state(
                provider,
                effective_current,
                AccountSlotAuthState::Exhausted,
                signal.resets_at,
            )
            .await;
        }

        let (candidates, earliest_reset_at) = self
            .build_failover_candidates_and_reset(
                provider,
                model,
                effective_current,
                quotas,
                signal.resets_at,
            )
            .await;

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

    async fn build_failover_candidates_and_reset(
        &self,
        provider: ProviderKind,
        model: Option<&str>,
        exclude_slot_id: &str,
        quotas: &[ProviderQuotaSnapshot],
        signal_reset_at: Option<DateTime<Utc>>,
    ) -> (Vec<FailoverCandidateSummary>, Option<DateTime<Utc>>) {
        let now = Utc::now();
        let empty_load = HashMap::new();
        let (policy, effective, all_candidates) = self
            .build_selection_candidates_for_provider(provider, model, quotas, &empty_load, now)
            .await;
        let filtered: Vec<AccountSlotSelectionCandidate> = all_candidates
            .into_iter()
            .filter(|c| c.slot_id.as_str() != exclude_slot_id)
            .collect();
        let ranked_ids = rank_account_slot_candidates(&filtered, policy.new_session_strategy, now);
        let candidates: Vec<FailoverCandidateSummary> = ranked_ids
            .into_iter()
            .filter_map(|sid| {
                let slot = effective.iter().find(|s| s.slot_id == sid)?;
                let snap =
                    find_quota_for_slot(quotas, provider, &sid).filter(|q| q.error.is_none());
                let remaining_percent = snap.and_then(|q| {
                    quota_snapshot_pool_remaining_for_model(q, model, true)
                        .or_else(|| quota_snapshot_pool_remaining_for_model(q, model, false))
                });
                let resets_at = snap.and_then(|q| quota_snapshot_pool_reset_at(q, model));
                Some(FailoverCandidateSummary {
                    slot_id: sid,
                    label: slot.label.clone(),
                    remaining_percent,
                    resets_at,
                })
            })
            .collect();

        let data = self.store_data.read().await;
        let default_cooldown = self
            .detected_defaults
            .read()
            .await
            .get(&provider)
            .and_then(|d| d.cooldown_until);
        let earliest_reset_at = data
            .slots
            .iter()
            .filter(|s| s.provider == provider)
            .filter_map(|s| s.cooldown_until)
            .chain(default_cooldown)
            .chain(signal_reset_at)
            .min();
        (candidates, earliest_reset_at)
    }

    /// Return the earliest upcoming (or just-passed within 60s) reset timestamp across all
    /// exhausted/cooling-down slots, pool cooldowns, exhausted quota windows, and quota-blocked
    /// failover states so the daemon can schedule a single targeted `resets_at + 15s` re-probe.
    pub async fn next_exhausted_slot_reset_at(&self) -> Option<DateTime<Utc>> {
        let now = Utc::now();
        let min_ts = now - chrono::Duration::seconds(60);
        let max_ts = now + chrono::Duration::hours(24);
        let mut earliest: Option<DateTime<Utc>> = None;
        let mut consider = |ts: DateTime<Utc>| {
            if ts >= min_ts && ts <= max_ts {
                earliest = Some(match earliest {
                    Some(prev) => prev.min(ts),
                    None => ts,
                });
            }
        };

        {
            let data = self.store_data.read().await;
            for slot in &data.slots {
                if (slot.auth_state == AccountSlotAuthState::Exhausted
                    || slot.auth_state == AccountSlotAuthState::Cooldown
                    || slot.cooldown_until.is_some())
                    && let Some(ts) = slot.cooldown_until
                {
                    consider(ts);
                }
            }
        }
        {
            let defaults = self.detected_defaults.read().await;
            for det in defaults.values() {
                if (det.auth_state == AccountSlotAuthState::Exhausted
                    || det.auth_state == AccountSlotAuthState::Cooldown
                    || det.cooldown_until.is_some())
                    && let Some(ts) = det.cooldown_until
                {
                    consider(ts);
                }
            }
        }
        {
            let pool_cd = self.exhausted_pool_cooldowns.read().await;
            for ts in pool_cd.values().flatten() {
                consider(*ts);
            }
        }
        {
            let quotas = self.last_known_quotas.read().await;
            for snap in quotas.iter().filter(|q| q.error.is_none()) {
                for w in &snap.windows {
                    if !w.unknown
                        && w.used_percent.is_finite()
                        && (100.0 - w.used_percent) <= 0.01
                        && let Some(ts) = w.resets_at
                    {
                        consider(ts);
                    }
                }
            }
        }
        {
            let states = self.failover_states.read().await;
            for st in states.values() {
                if st.status.is_quota_blocked()
                    && let Some(ts) = st.earliest_reset_at
                {
                    consider(ts);
                }
            }
        }
        earliest
    }

    /// Clear `AllExhausted` / `OfferAvailable` failover states whose **own current slot** has
    /// recovered confirmed quota (`> 5%`) after a quota reset, without touching `PausedPartialTurn`
    /// (preserving S3 partial-turn checkpoint safety). Returns `(agent_id, next_state, expected_msg_id)`.
    pub async fn clear_self_recovered_failovers(
        &self,
        quotas: &[ProviderQuotaSnapshot],
    ) -> Vec<(String, ConversationFailoverState, Option<String>)> {
        let candidates: Vec<(String, ProviderKind, String, u64)> = {
            let states = self.failover_states.read().await;
            states
                .iter()
                .filter(|(_, s)| {
                    !s.default_credential_changed
                        && matches!(
                            s.status,
                            ConversationFailoverStatus::AllExhausted
                                | ConversationFailoverStatus::OfferAvailable
                        )
                })
                .map(|(aid, s)| {
                    (
                        aid.clone(),
                        s.provider,
                        s.current_slot_id
                            .clone()
                            .filter(|id| !id.trim().is_empty())
                            .unwrap_or_else(|| DEFAULT_ACCOUNT_SLOT_ID.to_string()),
                        s.epoch,
                    )
                })
                .collect()
        };
        if candidates.is_empty() {
            return Vec::new();
        }

        let now = Utc::now();
        let failover_models = self.failover_models.read().await.clone();
        let pool_cooldowns = self.exhausted_pool_cooldowns.read().await.clone();
        let mut recovered_ids = Vec::new();
        for (agent_id, provider, slot_id, prev_epoch) in candidates {
            let Some(slot) = self.get_slot(provider, &slot_id).await else {
                continue;
            };
            if matches!(
                slot.auth_state,
                AccountSlotAuthState::AuthRequired
                    | AccountSlotAuthState::Unauthenticated
                    | AccountSlotAuthState::Exhausted
            ) || slot.cooldown_until.is_some_and(|until| until > now)
            {
                continue;
            }
            let model = failover_models.get(&agent_id).map(String::as_str);
            if let Some(pk) = model.and_then(|m| model_quota_pool_key(provider, m))
                && pool_cooldowns
                    .get(&(provider, slot_id.clone(), pk))
                    .is_some_and(|until_opt| until_opt.is_none_or(|until| until > now))
            {
                continue;
            }
            let confirmed_ready = find_quota_for_slot(quotas, provider, &slot_id)
                .filter(|q| q.error.is_none())
                .and_then(|q| quota_snapshot_pool_remaining_for_model(q, model, false))
                .is_some_and(|rem| rem > 5.0);
            if confirmed_ready {
                recovered_ids.push((agent_id, prev_epoch));
            }
        }
        if recovered_ids.is_empty() {
            return Vec::new();
        }

        let mut cleared = Vec::with_capacity(recovered_ids.len());
        let mut states = self.failover_states.write().await;
        let mut models = self.failover_models.write().await;
        for (agent_id, prev_epoch) in recovered_ids {
            let Some(state) = states.get_mut(&agent_id) else {
                continue;
            };
            if state.epoch != prev_epoch
                || !matches!(
                    state.status,
                    ConversationFailoverStatus::AllExhausted
                        | ConversationFailoverStatus::OfferAvailable
                )
            {
                continue;
            }
            let expected_msg_id = state.pending_msg_id.clone();
            state.status = ConversationFailoverStatus::Idle;
            state.epoch = state.epoch.saturating_add(1);
            state.burst_retries = 0;
            state.pending_msg_id = None;
            state.candidates.clear();
            state.earliest_reset_at = None;
            state.partial_turn_summary = None;
            state.detail = Some("Account quota reset and recovered".to_string());
            state.updated_at = now;
            models.remove(&agent_id);
            cleared.push((agent_id, state.clone(), expected_msg_id));
        }
        cleared
    }

    /// Reconcile active quota-blocked failover states whenever account slots or quota snapshots
    /// change (e.g. a new spare account was signed in, a deleted slot disappeared, or an
    /// exhausted slot recovered quota). Returns only states that actually changed so callers can
    /// broadcast `ConversationFailoverUpdated`.
    pub async fn reconcile_active_failovers(
        &self,
        quotas: &[ProviderQuotaSnapshot],
    ) -> Vec<ConversationFailoverState> {
        let snapshot: Vec<(String, ConversationFailoverState)> = {
            let states = self.failover_states.read().await;
            states
                .iter()
                .filter(|(_, s)| {
                    !s.default_credential_changed
                        && matches!(
                            s.status,
                            ConversationFailoverStatus::AllExhausted
                                | ConversationFailoverStatus::OfferAvailable
                                | ConversationFailoverStatus::PausedPartialTurn
                        )
                })
                .map(|(k, v)| (k.clone(), v.clone()))
                .collect()
        };
        if snapshot.is_empty() {
            return Vec::new();
        }

        let failover_models = self.failover_models.read().await.clone();
        let mut recomputed = Vec::with_capacity(snapshot.len());
        for (agent_id, prev) in snapshot {
            let exclude = prev
                .current_slot_id
                .as_deref()
                .filter(|s| !s.trim().is_empty())
                .unwrap_or(DEFAULT_ACCOUNT_SLOT_ID);
            let agent_model = failover_models.get(&agent_id).map(String::as_str);
            let (candidates, earliest_reset_at) = self
                .build_failover_candidates_and_reset(
                    prev.provider,
                    agent_model,
                    exclude,
                    quotas,
                    prev.earliest_reset_at,
                )
                .await;
            recomputed.push((agent_id, prev.epoch, candidates, earliest_reset_at));
        }

        let now = Utc::now();
        let mut changed = Vec::new();
        let mut states = self.failover_states.write().await;
        for (agent_id, prev_epoch, candidates, earliest_reset_at) in recomputed {
            let Some(state) = states.get_mut(&agent_id) else {
                continue;
            };
            if state.epoch != prev_epoch || state.default_credential_changed {
                continue;
            }
            let next_status = match state.status {
                ConversationFailoverStatus::AllExhausted if !candidates.is_empty() => {
                    ConversationFailoverStatus::OfferAvailable
                }
                ConversationFailoverStatus::OfferAvailable if candidates.is_empty() => {
                    ConversationFailoverStatus::AllExhausted
                }
                ConversationFailoverStatus::AllExhausted
                | ConversationFailoverStatus::OfferAvailable
                | ConversationFailoverStatus::PausedPartialTurn => state.status,
                _ => continue,
            };
            let status_changed = next_status != state.status;
            let candidates_changed = state.candidates != candidates;
            let reset_changed = state.earliest_reset_at != earliest_reset_at;
            if !status_changed && !candidates_changed && !reset_changed {
                continue;
            }
            state.status = next_status;
            state.candidates = candidates;
            state.earliest_reset_at = earliest_reset_at;
            if status_changed {
                state.detail = match next_status {
                    ConversationFailoverStatus::OfferAvailable => {
                        state.candidates.first().map(|c| {
                            format!("Quota exhausted; `{}` ready for one-click switch", c.label)
                        })
                    }
                    ConversationFailoverStatus::AllExhausted => {
                        Some("All configured account slots are exhausted".to_string())
                    }
                    _ => state.detail.clone(),
                };
            }
            state.updated_at = now;
            changed.push(state.clone());
        }
        changed
    }

    /// Pick the best READY spare slot for `provider` (excluding `exclude_slot_id`), honoring
    /// `AccountFailoverPolicy::new_session_strategy` and per-slot scheduling roles (`Auto` > `Standby`,
    /// excluding `Paused`).
    pub async fn pick_best_spare_slot(
        &self,
        provider: ProviderKind,
        exclude_slot_id: Option<&str>,
        quotas: &[ProviderQuotaSnapshot],
    ) -> Option<ProviderAccountSlot> {
        let now = Utc::now();
        let empty_load = HashMap::new();
        let (policy, _, all_candidates) = self
            .build_selection_candidates_for_provider(provider, None, quotas, &empty_load, now)
            .await;
        let filtered: Vec<AccountSlotSelectionCandidate> = all_candidates
            .into_iter()
            .filter(|c| exclude_slot_id.is_none_or(|ex| ex != c.slot_id.as_str()))
            .collect();
        let best_id = rank_account_slot_candidates(&filtered, policy.new_session_strategy, now)
            .into_iter()
            .next()?;
        self.get_slot(provider, &best_id).await
    }

    pub async fn try_begin_single_flight(&self, key: &str) -> bool {
        let mut guard = self.in_flight_keys.write().await;
        guard.insert(key.to_string())
    }

    pub async fn finish_single_flight(&self, key: &str) {
        self.in_flight_keys.write().await.remove(key);
    }

    /// Clear active failover states and blocked prompts for any conversation whose current slot
    /// was deleted and reassigned to `fallback_slot_id`.
    pub async fn clear_failovers_for_deleted_slot(
        &self,
        provider: ProviderKind,
        deleted_slot_id: &str,
        fallback_slot_id: Option<&str>,
    ) -> Vec<ConversationFailoverState> {
        let now = Utc::now();
        let mut cleared_agents = Vec::new();
        let mut updated = Vec::new();
        {
            let mut states = self.failover_states.write().await;
            for (agent_id, state) in states.iter_mut() {
                let cleared_pending =
                    state.pending_switch_slot_id.as_deref() == Some(deleted_slot_id);
                if state.provider != provider {
                    continue;
                }
                if cleared_pending {
                    state.pending_switch_slot_id = None;
                }
                if state.current_slot_id.as_deref() != Some(deleted_slot_id) {
                    if cleared_pending {
                        state.updated_at = now;
                        updated.push(state.clone());
                    }
                    continue;
                }
                cleared_agents.push(agent_id.clone());
                state.current_slot_id = fallback_slot_id.map(ToOwned::to_owned);
                state.status = ConversationFailoverStatus::Idle;
                state.epoch = state.epoch.saturating_add(1);
                state.burst_retries = 0;
                state.pending_msg_id = None;
                state.pending_switch_slot_id = None;
                state.candidates.clear();
                state.earliest_reset_at = None;
                state.partial_turn_summary = None;
                state.detail = None;
                state.default_credential_changed = false;
                state.detected_default_account = None;
                state.updated_at = now;
                updated.push(state.clone());
            }
        }
        if !cleared_agents.is_empty() {
            let mut blocked = self.blocked_prompts.write().await;
            let mut models = self.failover_models.write().await;
            for aid in &cleared_agents {
                blocked.remove(aid);
                models.remove(aid);
            }
        }
        updated
    }

    pub async fn set_pending_switch_slot(
        &self,
        agent_id: &str,
        provider: ProviderKind,
        current_slot_id: Option<&str>,
        pending_slot_id: Option<&str>,
        generation: u64,
    ) -> ConversationFailoverState {
        let now = Utc::now();
        let mut states = self.failover_states.write().await;
        let next = if let Some(prev) = states.get(agent_id) {
            let mut updated = prev.clone();
            updated.pending_switch_slot_id = pending_slot_id.map(ToOwned::to_owned);
            if updated.current_slot_id.is_none() {
                updated.current_slot_id = current_slot_id.map(ToOwned::to_owned);
            }
            updated.epoch = updated.epoch.saturating_add(1);
            updated.updated_at = now;
            updated
        } else {
            ConversationFailoverState {
                agent_id: agent_id.to_string(),
                provider,
                current_slot_id: current_slot_id.map(ToOwned::to_owned),
                status: ConversationFailoverStatus::Idle,
                epoch: 1,
                generation,
                burst_retries: 0,
                pending_msg_id: None,
                pending_switch_slot_id: pending_slot_id.map(ToOwned::to_owned),
                candidates: Vec::new(),
                earliest_reset_at: None,
                partial_turn_summary: None,
                detail: None,
                default_credential_changed: false,
                detected_default_account: None,
                updated_at: now,
            }
        };
        states.insert(agent_id.to_string(), next.clone());
        next
    }

    pub async fn record_completed_switch(
        &self,
        agent_id: &str,
        provider: ProviderKind,
        to_slot_id: &str,
        generation: u64,
    ) -> ConversationFailoverState {
        self.failover_models.write().await.remove(agent_id);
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
            pending_switch_slot_id: None,
            candidates: Vec::new(),
            earliest_reset_at: None,
            partial_turn_summary: None,
            detail: Some(format!("Switched active slot to `{to_slot_id}`")),
            default_credential_changed: false,
            detected_default_account: None,
            updated_at: now,
        };
        states.insert(agent_id.to_string(), next.clone());
        next
    }

    /// Reset transient `burst_retries` and clear stale quota-blocked states (`BurstBackoff`,
    /// `AllExhausted`, `OfferAvailable`) after a turn completes successfully so manual recoveries
    /// never leave stale failover state behind for future reset wakeups.
    pub async fn record_turn_succeeded(&self, agent_id: &str) {
        let mut clear_auxiliary = false;
        {
            let mut states = self.failover_states.write().await;
            if let Some(state) = states.get_mut(agent_id) {
                state.burst_retries = 0;
                if matches!(
                    state.status,
                    ConversationFailoverStatus::BurstBackoff
                        | ConversationFailoverStatus::AllExhausted
                        | ConversationFailoverStatus::OfferAvailable
                ) {
                    state.status = ConversationFailoverStatus::Idle;
                    state.pending_msg_id = None;
                    state.candidates.clear();
                    state.earliest_reset_at = None;
                    state.detail = None;
                    state.updated_at = Utc::now();
                    clear_auxiliary = true;
                }
            }
        }
        if clear_auxiliary {
            self.failover_models.write().await.remove(agent_id);
            self.blocked_prompts.write().await.remove(agent_id);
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
            pending_switch_slot_id: states
                .get(agent_id)
                .and_then(|s| s.pending_switch_slot_id.clone()),
            candidates: Vec::new(),
            earliest_reset_at: None,
            partial_turn_summary: None,
            detail: Some(reason.to_string()),
            default_credential_changed: false,
            detected_default_account: None,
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
                pending_switch_slot_id: None,
                candidates: Vec::new(),
                earliest_reset_at: None,
                partial_turn_summary: None,
                detail: None,
                default_credential_changed: false,
                detected_default_account: None,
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

async fn probe_default_account_for(
    provider: ProviderKind,
    agy_exe_override: Option<&Path>,
) -> Option<(Option<String>, Option<String>)> {
    match provider {
        ProviderKind::Antigravity => {
            let exe = agy_exe_override
                .map(PathBuf::from)
                .or_else(|| find_provider_executable(ProviderKind::Antigravity))?;
            let st = orbit_providers::probe_antigravity_login_status(&exe, None).await;
            st.logged_in.then(|| {
                let key = st.email.clone();
                (st.email, key)
            })
        }
        ProviderKind::Codex => {
            let dir = orbit_providers::resolve_default_codex_home_dir();
            let id = orbit_providers::detect_codex_account_identity(&dir);
            id.logged_in.then(|| {
                let key = id.email.clone().or(id.account_id);
                (id.email, key)
            })
        }
        ProviderKind::ClaudeCode => {
            let exe = find_provider_executable(ProviderKind::ClaudeCode);
            let id = orbit_providers::detect_claude_account_identity(exe.as_deref(), None).await;
            id.logged_in.then(|| {
                let label = id.email.or(id.subscription_label);
                let key = label.clone();
                (label, key)
            })
        }
        _ => None,
    }
}

fn quota_snapshot_indicates_auth_required(snap: &ProviderQuotaSnapshot) -> bool {
    if snap.effective_status() == QuotaProbeStatus::Unauthenticated {
        return true;
    }
    snap.error.as_deref().is_some_and(|err| {
        let lower = err.to_ascii_lowercase();
        lower.contains("401")
            || lower.contains("not found")
            || lower.contains("missing")
            || lower.contains("not signed in")
            || lower.contains("not logged in")
            || lower.contains("please sign in")
            || lower.contains("expired or revoked")
    })
}

fn find_quota_for_slot<'a>(
    quotas: &'a [ProviderQuotaSnapshot],
    provider: ProviderKind,
    slot_id: &str,
) -> Option<&'a ProviderQuotaSnapshot> {
    if slot_id == DEFAULT_ACCOUNT_SLOT_ID {
        quotas.iter().find(|q| {
            q.provider == provider
                && (q.account_slot_id.is_none()
                    || q.account_slot_id.as_deref() == Some(DEFAULT_ACCOUNT_SLOT_ID))
        })
    } else {
        quotas
            .iter()
            .find(|q| q.provider == provider && q.account_slot_id.as_deref() == Some(slot_id))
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
            None | Some(AccountIsolationKind::EnvDir) => Ok(AccountIsolationKind::EnvDir),
            Some(AccountIsolationKind::GcpAdc) => Ok(AccountIsolationKind::GcpAdc),
            Some(AccountIsolationKind::ApiKey) => Ok(AccountIsolationKind::ApiKey),
            _ => anyhow::bail!(
                "Unsupported Antigravity isolation mode; choose Personal Google OAuth, GCP ADC, or GEMINI_API_KEY."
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

fn ensure_private_dir(dir: &Path) -> std::io::Result<()> {
    crate::platform::reject_link_or_reparse_point(dir)?;
    std::fs::create_dir_all(dir)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700));
    }
    #[cfg(windows)]
    crate::platform::harden_private_dir(dir)?;
    Ok(())
}

fn load_accounts_file(home_dir: &Path) -> anyhow::Result<PersistedAccountsFile> {
    let path = home_dir.join(ACCOUNTS_CONFIG_FILE);
    match path.symlink_metadata() {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Default::default()),
        result => anyhow::ensure!(result?.is_file(), "expected regular accounts file"),
    }
    crate::platform::harden_private_file(&path)?;
    Ok(serde_json::from_slice(&std::fs::read(path)?)?)
}

#[test]
fn corrupt_store_blocks_mutations() -> anyhow::Result<()> {
    let dir = tempfile::tempdir()?;
    AccountSlotsManager::open(dir.path())?;
    let path = dir.path().join(ACCOUNTS_CONFIG_FILE);
    std::fs::write(&path, b"{")?;
    assert!(AccountSlotsManager::open(dir.path()).is_err());
    assert_eq!(std::fs::read(&path)?, b"{");
    std::fs::remove_file(&path)?;
    std::fs::create_dir(path)?;
    assert!(AccountSlotsManager::open(dir.path()).is_err());
    Ok(())
}

fn save_accounts_file_atomic(home_dir: &Path, data: &PersistedAccountsFile) -> std::io::Result<()> {
    ensure_private_dir(home_dir)?;
    let payload = serde_json::to_string_pretty(data).map_err(std::io::Error::other)?;
    let target = home_dir.join(ACCOUNTS_CONFIG_FILE);
    crate::platform::write_private_file_atomic(&target, payload.as_bytes())
}

#[cfg(test)]
mod tests {
    use super::*;
    use orbit_protocol::QuotaWindow;

    #[tokio::test]
    async fn monotonic_slot_ids_never_reuse_deleted_slot_and_enforce_three_slot_cap() {
        let dir = std::env::temp_dir().join(format!("orbit_acc_slots_{}", Uuid::new_v4().simple()));
        let mgr = AccountSlotsManager::open(&dir).expect("test accounts");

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

        // Personal OAuth Antigravity (`EnvDir`) is now supported natively via isolated
        // `.gemini/antigravity-cli/cache/antigravity-keyring-unavailable` + `--gemini-dir`,
        // alongside GCP ADC & GEMINI_API_KEY.
        let (agy_personal, _, _) = mgr
            .create_slot(ProviderKind::Antigravity, "Personal 2".into(), None)
            .await
            .expect("agy personal oauth");
        assert_eq!(agy_personal.isolation_kind, AccountIsolationKind::EnvDir);
        assert!(
            mgr.slot_dir(ProviderKind::Antigravity, &agy_personal.slot_id)
                .join(".gemini/antigravity-cli/cache/antigravity-keyring-unavailable")
                .is_file()
        );
        let agy_env = mgr
            .slot_env_for(ProviderKind::Antigravity, &agy_personal.slot_id)
            .await;
        assert!(agy_env.contains_key("ORBIT_AGY_GEMINI_DIR"));
        assert!(agy_env.contains_key("ANTIGRAVITY_EXECUTABLE_DATA_DIR"));
        assert_eq!(
            agy_env
                .get(orbit_providers::antigravity::AGY_FORCE_FILE_TOKEN_STORAGE_ENV)
                .map(String::as_str),
            Some("1")
        );
        assert_eq!(agy_env.get("AGY_ADC_AUTH").map(String::as_str), Some(""));
        assert_eq!(agy_env.get("GEMINI_API_KEY").map(String::as_str), Some(""));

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
        assert!(agy_cap.supported);
        assert_eq!(agy_cap.max_slots, MAX_ACCOUNT_SLOTS_PER_PROVIDER as u8);
        assert_eq!(agy_cap.isolation_kind, AccountIsolationKind::EnvDir);
        assert_eq!(
            agy_cap.supported_isolation_kinds,
            vec![
                AccountIsolationKind::EnvDir,
                AccountIsolationKind::GcpAdc,
                AccountIsolationKind::ApiKey
            ]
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
        let mgr = AccountSlotsManager::open(&dir).expect("test accounts");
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
                status: None,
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
                status: None,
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

    #[tokio::test]
    async fn quota_signal_emits_all_exhausted_without_extra_slots_and_detects_external_relogin() {
        let dir =
            std::env::temp_dir().join(format!("orbit_relogin_fsm_{}", Uuid::new_v4().simple()));
        let mgr = AccountSlotsManager::open(&dir).expect("test accounts");

        let exhausted = QuotaSignal {
            kind: QuotaSignalKind::EntitlementExhausted,
            status_code: None,
            retry_after_secs: None,
            resets_at: Some(Utc::now() + chrono::Duration::hours(41)),
            message: "⚠ Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 41h5m50s.".into(),
        };

        // Case A: Single-account user (0 extra slots) still receives `AllExhausted` + reset ETA.
        let (dir_single, st_single) = mgr
            .on_quota_signal(
                "ag_agy_1",
                ProviderKind::Antigravity,
                None,
                &exhausted,
                false,
                Some("m_agy_1"),
                &[],
            )
            .await;
        assert!(matches!(
            dir_single,
            FailoverDirective::AllExhausted {
                earliest_reset_at: Some(_)
            }
        ));
        assert_eq!(st_single.status, ConversationFailoverStatus::AllExhausted);
        assert!(st_single.earliest_reset_at.is_some());
        assert!(!st_single.default_credential_changed);

        // Case B: User externally ran `agy login` to a fresh account while shim cached old token.
        let (dir_relogin, st_relogin) = mgr
            .on_quota_signal_with_relogin(
                "ag_agy_2",
                ProviderKind::Antigravity,
                None,
                &exhausted,
                false,
                Some("m_agy_2"),
                &[],
                Some("daniel.gaoyy@gmail.com".into()),
            )
            .await;
        assert!(matches!(dir_relogin, FailoverDirective::OfferSwitch { .. }));
        assert_eq!(
            st_relogin.status,
            ConversationFailoverStatus::OfferAvailable
        );
        assert!(st_relogin.default_credential_changed);
        assert_eq!(
            st_relogin.detected_default_account.as_deref(),
            Some("daniel.gaoyy@gmail.com")
        );
        assert_eq!(st_relogin.candidates.len(), 1);
        assert_eq!(st_relogin.candidates[0].slot_id, DEFAULT_ACCOUNT_SLOT_ID);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn slot_auth_fingerprints_detect_same_slot_credential_switch() {
        let dir = std::env::temp_dir().join(format!(
            "orbit_slot_fp_test_{}",
            uuid::Uuid::new_v4().simple()
        ));
        std::fs::create_dir_all(&dir).expect("mkdir");
        let mgr = AccountSlotsManager::open(&dir).expect("test accounts");
        let (slot, _, _) = mgr
            .create_slot(ProviderKind::Codex, "Work".into(), None)
            .await
            .expect("create slot");
        let slot_dir = mgr.slot_dir(ProviderKind::Codex, &slot.slot_id);

        std::fs::write(
            slot_dir.join("auth.json"),
            r#"{"auth_mode":"chatgpt","tokens":{"access_token":"t1","refresh_token":"r1","account_id":"acct_1"}}"#,
        )
        .expect("write auth 1");
        let fp1 = mgr.slot_auth_fingerprints().await;
        let v1 = fp1
            .get(&(ProviderKind::Codex, slot.slot_id.clone()))
            .cloned()
            .expect("slot fp 1");
        assert!(v1.starts_with(&format!("slot:{}:sha256:", slot.slot_id)));

        std::fs::write(
            slot_dir.join("auth.json"),
            r#"{"auth_mode":"chatgpt","tokens":{"access_token":"t2","refresh_token":"r2","account_id":"acct_2"}}"#,
        )
        .expect("write auth 2");
        let fp2 = mgr.slot_auth_fingerprints().await;
        let v2 = fp2
            .get(&(ProviderKind::Codex, slot.slot_id))
            .cloned()
            .expect("slot fp 2");
        assert_ne!(v1, v2);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn antigravity_slot_fingerprints_and_marker_refresh_handle_unified_tokens() {
        let dir = std::env::temp_dir().join(format!(
            "orbit_agy_slot_fp_test_{}",
            uuid::Uuid::new_v4().simple()
        ));
        std::fs::create_dir_all(&dir).expect("mkdir");
        let mgr = AccountSlotsManager::open(&dir).expect("test accounts");
        let (slot, _, _) = mgr
            .create_slot(ProviderKind::Antigravity, "Spare".into(), None)
            .await
            .expect("create agy slot");
        let slot_dir = mgr.slot_dir(ProviderKind::Antigravity, &slot.slot_id);
        let gemini_dir = slot_dir.join(".gemini");
        let data_dir = gemini_dir.join("antigravity-cli");
        let marker = data_dir.join("cache/antigravity-keyring-unavailable");

        // Simulate a >2h stale marker and a legacy `.gemini/antigravity-unified-session` flag.
        let stale_time = std::time::SystemTime::now() - std::time::Duration::from_secs(7200);
        std::fs::OpenOptions::new()
            .write(true)
            .open(&marker)
            .expect("open marker")
            .set_modified(stale_time)
            .expect("set stale mtime");
        std::fs::write(gemini_dir.join("antigravity-unified-session"), b"").expect("legacy flag");
        std::fs::write(
            data_dir.join("antigravity-oauth-token-unified"),
            r#"{"auth_method":"consumer","id_token_email":"spare1@example.com","token":{"refresh_token":"r1"}}"#,
        )
        .expect("write unified token 1");

        // Preparing the slot refreshes marker mtime and bridges the unified session flag for
        // `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1`.
        let env = mgr
            .slot_env_for(ProviderKind::Antigravity, &slot.slot_id)
            .await;
        assert_eq!(
            env.get(orbit_providers::antigravity::AGY_FORCE_FILE_TOKEN_STORAGE_ENV)
                .map(String::as_str),
            Some("1")
        );
        let refreshed_mtime = std::fs::metadata(&marker)
            .expect("marker meta")
            .modified()
            .expect("mtime");
        assert!(refreshed_mtime > stale_time);
        assert!(
            data_dir
                .join("antigravity-oauth-token-unified-session")
                .is_file()
        );

        let fp1 = mgr.slot_auth_fingerprints().await;
        let v1 = fp1
            .get(&(ProviderKind::Antigravity, slot.slot_id.clone()))
            .cloned()
            .expect("antigravity slot fingerprint 1");
        assert!(v1.starts_with(&format!("slot:{}:sha256:", slot.slot_id)));

        std::fs::write(
            data_dir.join("antigravity-oauth-token-unified"),
            r#"{"auth_method":"consumer","id_token_email":"spare2@example.com","token":{"refresh_token":"r2"}}"#,
        )
        .expect("write unified token 2");
        let fp2 = mgr.slot_auth_fingerprints().await;
        let v2 = fp2
            .get(&(ProviderKind::Antigravity, slot.slot_id))
            .cloned()
            .expect("antigravity slot fingerprint 2");
        assert_ne!(v1, v2);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn probe_configured_slot_quotas_preserves_cached_spares_between_lazy_windows() {
        let dir = std::env::temp_dir().join(format!(
            "orbit_spare_preserve_test_{}",
            uuid::Uuid::new_v4().simple()
        ));
        std::fs::create_dir_all(&dir).expect("mkdir");
        let mgr = AccountSlotsManager::open(&dir).expect("test accounts");
        let (slot1, _, _) = mgr
            .create_slot(ProviderKind::Codex, "Primary".into(), None)
            .await
            .expect("create slot1");
        let (slot2, _, _) = mgr
            .create_slot(ProviderKind::Codex, "Spare".into(), None)
            .await
            .expect("create slot2");
        assert!(slot1.is_default);
        assert!(!slot2.is_default);

        // Mark spare poll as recently run so `force_spares = false` skips re-probing slot2.
        assert!(mgr.should_probe_spares(false).await);
        assert!(!mgr.should_probe_spares(false).await);

        let cached_spare = ProviderQuotaSnapshot {
            provider: ProviderKind::Codex,
            status: Some(orbit_protocol::QuotaProbeStatus::Ready),
            account_slot_id: Some(slot2.slot_id.clone()),
            account_label: Some("spare@example.com (PLUS)".into()),
            windows: vec![orbit_protocol::QuotaWindow {
                label: "Codex · 5-Hour Window".into(),
                used_percent: 25.0,
                resets_at: None,
                unknown: false,
            }],
            credits_remaining: None,
            error: None,
            updated_at: Utc::now(),
        };
        mgr.update_cached_quotas(std::slice::from_ref(&cached_spare))
            .await;

        let probed = mgr.probe_configured_slot_quotas(false).await;
        assert!(
            probed.iter().any(|q| {
                q.provider == ProviderKind::Codex
                    && q.account_slot_id.as_deref() == Some(slot2.slot_id.as_str())
                    && q.account_label.as_deref() == Some("spare@example.com (PLUS)")
            }),
            "lazy non-forced probe must preserve previously cached spare slot quotas"
        );
        // Active slot1 with empty label fallback must also carry its slot label.
        assert!(
            probed.iter().any(|q| {
                q.provider == ProviderKind::Codex
                    && q.account_slot_id.as_deref() == Some(slot1.slot_id.as_str())
                    && q.account_label.as_deref() == Some("Primary")
            }),
            "configured slot snapshot should retain slot label fallback"
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn share_antigravity_non_credential_entries_shares_skills_without_tokens() {
        let root = tempfile::tempdir().expect("tempdir");
        let src_gemini = root.path().join("src/.gemini");
        let dst_gemini = root.path().join("slot/.gemini");
        std::fs::create_dir_all(src_gemini.join("antigravity-cli/skills/my-skill"))
            .expect("mkdir skills");
        std::fs::write(
            src_gemini.join("antigravity-cli/skills/my-skill/SKILL.md"),
            "# skill",
        )
        .expect("write skill");
        std::fs::write(
            src_gemini.join("antigravity-cli/settings.json"),
            r#"{"theme":"dark"}"#,
        )
        .expect("write settings");
        // Credential file must NEVER be shared into the isolated slot.
        std::fs::write(
            src_gemini.join("antigravity-cli/antigravity-oauth-token-unified"),
            "SECRET_TOKEN",
        )
        .expect("write token");
        std::fs::create_dir_all(dst_gemini.join("antigravity-cli")).expect("mkdir dst");

        share_antigravity_non_credential_entries(&src_gemini, &dst_gemini);

        assert!(
            dst_gemini
                .join("antigravity-cli/skills/my-skill/SKILL.md")
                .is_file(),
            "non-credential skills must be shared"
        );
        assert!(
            dst_gemini.join("antigravity-cli/settings.json").is_file(),
            "settings.json must be shared"
        );
        assert!(
            !dst_gemini
                .join("antigravity-cli/antigravity-oauth-token-unified")
                .exists(),
            "oauth token file must NEVER be shared into isolated slot"
        );
    }

    #[tokio::test]
    async fn update_cached_quotas_clears_stale_default_exhausted_and_reconciles_failovers() {
        let dir = std::env::temp_dir().join(format!(
            "orbit_reconcile_failover_test_{}",
            Uuid::new_v4().simple()
        ));
        let mgr = AccountSlotsManager::open(&dir).expect("test accounts");

        // Seed a detected default Antigravity login currently stuck in Exhausted + future cooldown.
        {
            let mut map = mgr.detected_defaults.write().await;
            map.insert(
                ProviderKind::Antigravity,
                DetectedDefaultAccount {
                    email: Some("old@gmail.com".into()),
                    principal_hash: Some(principal_hash_for_identity("old@gmail.com")),
                    auth_state: AccountSlotAuthState::Exhausted,
                    cooldown_until: Some(Utc::now() + chrono::Duration::hours(24)),
                    detected_at: Utc::now(),
                },
            );
        }

        // Trigger both PausedPartialTurn and AllExhausted on "default" with zero ready spares.
        let exhausted = QuotaSignal {
            kind: QuotaSignalKind::EntitlementExhausted,
            status_code: Some(429),
            retry_after_secs: None,
            resets_at: Some(Utc::now() + chrono::Duration::hours(24)),
            message: "Quota exhausted".into(),
        };
        let (_, st_partial) = mgr
            .on_quota_signal(
                "ag_partial",
                ProviderKind::Antigravity,
                Some(DEFAULT_ACCOUNT_SLOT_ID),
                &exhausted,
                true,
                Some("m_p"),
                &[],
            )
            .await;
        assert_eq!(
            st_partial.status,
            ConversationFailoverStatus::PausedPartialTurn
        );
        assert!(st_partial.candidates.is_empty());

        let (_, st_all) = mgr
            .on_quota_signal(
                "ag_all",
                ProviderKind::Antigravity,
                Some(DEFAULT_ACCOUNT_SLOT_ID),
                &exhausted,
                false,
                Some("m_a"),
                &[],
            )
            .await;
        assert_eq!(st_all.status, ConversationFailoverStatus::AllExhausted);
        assert!(st_all.candidates.is_empty());

        // 1. Fresh quota snapshot reporting 78% remaining on "default" MUST clear stale Exhausted + cooldown.
        let default_recovered = ProviderQuotaSnapshot {
            provider: ProviderKind::Antigravity,
            status: Some(orbit_protocol::QuotaProbeStatus::Ready),
            account_slot_id: None,
            account_label: Some("new@gmail.com".into()),
            windows: vec![QuotaWindow {
                label: "Gemini · Weekly".into(),
                used_percent: 22.0,
                resets_at: None,
                unknown: false,
            }],
            credits_remaining: None,
            error: None,
            updated_at: Utc::now(),
        };
        assert!(
            mgr.update_cached_quotas(std::slice::from_ref(&default_recovered))
                .await,
            "fresh healthy quota should clear stale default Exhausted state"
        );
        let default_slot = mgr
            .get_slot(ProviderKind::Antigravity, DEFAULT_ACCOUNT_SLOT_ID)
            .await
            .expect("default slot");
        assert_eq!(default_slot.auth_state, AccountSlotAuthState::Ready);
        assert!(default_slot.cooldown_until.is_none());

        // 2. Adding a ready spare slot (`slot_1`) and reconciling active failovers MUST populate
        //    candidates on `PausedPartialTurn` (keeping PausedPartialTurn) and promote `AllExhausted` -> `OfferAvailable`.
        let (spare, _, _) = mgr
            .create_slot(ProviderKind::Antigravity, "Spare".into(), None)
            .await
            .expect("create spare");
        mgr.update_slot_identity(
            ProviderKind::Antigravity,
            &spare.slot_id,
            Some("spare@gmail.com".into()),
            Some(principal_hash_for_identity("spare@gmail.com")),
            AccountSlotAuthState::Ready,
            true,
        )
        .await;
        let spare_quota = ProviderQuotaSnapshot {
            provider: ProviderKind::Antigravity,
            status: Some(orbit_protocol::QuotaProbeStatus::Ready),
            account_slot_id: Some(spare.slot_id.clone()),
            account_label: Some("spare@gmail.com".into()),
            windows: vec![QuotaWindow {
                label: "Gemini · Weekly".into(),
                used_percent: 22.0,
                resets_at: None,
                unknown: false,
            }],
            credits_remaining: None,
            error: None,
            updated_at: Utc::now(),
        };
        let quotas = vec![default_recovered.clone(), spare_quota];
        let updated = mgr.reconcile_active_failovers(&quotas).await;
        assert_eq!(updated.len(), 2);

        let partial_after = mgr
            .get_failover_state("ag_partial")
            .await
            .expect("partial after");
        assert_eq!(
            partial_after.status,
            ConversationFailoverStatus::PausedPartialTurn
        );
        assert_eq!(partial_after.candidates.len(), 1);
        assert_eq!(partial_after.candidates[0].slot_id, spare.slot_id);
        assert_eq!(partial_after.candidates[0].remaining_percent, Some(78.0));

        let all_after = mgr.get_failover_state("ag_all").await.expect("all after");
        assert_eq!(all_after.status, ConversationFailoverStatus::OfferAvailable);
        assert_eq!(all_after.candidates.len(), 1);
        assert_eq!(all_after.candidates[0].slot_id, spare.slot_id);

        // 3. Removing the spare slot and reconciling demotes `OfferAvailable` back to `AllExhausted`
        //    and clears stale candidates from `PausedPartialTurn`.
        mgr.delete_slot(ProviderKind::Antigravity, &spare.slot_id)
            .await
            .expect("delete spare");
        let demoted = mgr
            .reconcile_active_failovers(std::slice::from_ref(&default_recovered))
            .await;
        assert_eq!(demoted.len(), 2);
        assert_eq!(
            mgr.get_failover_state("ag_all")
                .await
                .expect("all demoted")
                .status,
            ConversationFailoverStatus::AllExhausted
        );
        assert!(
            mgr.get_failover_state("ag_partial")
                .await
                .expect("partial cleared")
                .candidates
                .is_empty()
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn rename_slot_persists_aliases_for_isolated_and_default_slots() {
        let dir = std::env::temp_dir().join(format!("orbit_rename_slot_{}", Uuid::new_v4()));
        std::fs::create_dir_all(&dir).expect("mkdir");
        let mgr = AccountSlotsManager::open(&dir).expect("open");
        {
            let mut det = mgr.detected_defaults.write().await;
            det.insert(
                ProviderKind::Antigravity,
                DetectedDefaultAccount {
                    email: Some("main@gmail.com".into()),
                    principal_hash: Some(principal_hash_for_identity("main@gmail.com")),
                    auth_state: AccountSlotAuthState::Ready,
                    cooldown_until: None,
                    detected_at: Utc::now(),
                },
            );
        }
        let (slot_1, _, _) = mgr
            .create_slot(ProviderKind::Antigravity, "Account 1".into(), None)
            .await
            .expect("create slot_1");

        let renamed_def = mgr
            .rename_slot(
                ProviderKind::Antigravity,
                DEFAULT_ACCOUNT_SLOT_ID,
                "Personal Ultra",
            )
            .await
            .expect("rename default");
        assert_eq!(renamed_def.label, "Personal Ultra");
        assert_eq!(renamed_def.account_email.as_deref(), Some("main@gmail.com"));

        let renamed_iso = mgr
            .rename_slot(ProviderKind::Antigravity, &slot_1.slot_id, "Team Backup")
            .await
            .expect("rename isolated");
        assert_eq!(renamed_iso.label, "Team Backup");

        assert!(
            mgr.rename_slot(ProviderKind::Antigravity, &slot_1.slot_id, "   ")
                .await
                .is_err()
        );
        assert!(
            mgr.rename_slot(ProviderKind::Antigravity, &slot_1.slot_id, &"a".repeat(65),)
                .await
                .is_err()
        );

        // Reload from disk and verify both aliases survive restart.
        let reloaded = AccountSlotsManager::open(&dir).expect("reopen");
        {
            let mut det = reloaded.detected_defaults.write().await;
            det.insert(
                ProviderKind::Antigravity,
                DetectedDefaultAccount {
                    email: Some("main@gmail.com".into()),
                    principal_hash: Some(principal_hash_for_identity("main@gmail.com")),
                    auth_state: AccountSlotAuthState::Ready,
                    cooldown_until: None,
                    detected_at: Utc::now(),
                },
            );
        }
        let eff = reloaded.list_effective_slots().await;
        let def_after = eff
            .iter()
            .find(|s| s.slot_id == DEFAULT_ACCOUNT_SLOT_ID)
            .expect("default after reload");
        assert_eq!(def_after.label, "Personal Ultra");
        let iso_after = eff
            .iter()
            .find(|s| s.slot_id == slot_1.slot_id)
            .expect("slot_1 after reload");
        assert_eq!(iso_after.label, "Team Backup");

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn select_slot_for_new_session_honors_least_used_weekly_and_skips_exhausted_5h_pool() {
        use orbit_protocol::QuotaWindow;

        let dir = std::env::temp_dir().join(format!("orbit_least_used_{}", Uuid::new_v4()));
        std::fs::create_dir_all(&dir).expect("mkdir");
        let mgr = AccountSlotsManager::open(&dir).expect("open");
        {
            let mut det = mgr.detected_defaults.write().await;
            det.insert(
                ProviderKind::Antigravity,
                DetectedDefaultAccount {
                    email: Some("a@gmail.com".into()),
                    principal_hash: Some(principal_hash_for_identity("a@gmail.com")),
                    auth_state: AccountSlotAuthState::Ready,
                    cooldown_until: None,
                    detected_at: Utc::now(),
                },
            );
        }
        let (slot_1, _, _) = mgr
            .create_slot(ProviderKind::Antigravity, "Work B".into(), None)
            .await
            .expect("slot_1");
        let (slot_2, _, _) = mgr
            .create_slot(ProviderKind::Antigravity, "Work C".into(), None)
            .await
            .expect("slot_2");
        for (sid, email) in [
            (&slot_1.slot_id, "b@gmail.com"),
            (&slot_2.slot_id, "c@gmail.com"),
        ] {
            mgr.update_slot_identity(
                ProviderKind::Antigravity,
                sid,
                Some(email.into()),
                Some(principal_hash_for_identity(email)),
                AccountSlotAuthState::Ready,
                true,
            )
            .await;
        }

        let now = Utc::now();
        // default: Gemini weekly 40% (5h 80%), Claude weekly 10%
        // slot_1: Gemini weekly 95% BUT Gemini 5h 0% (blocked right now!)
        // slot_2: Gemini weekly 85% (5h 90%), Claude weekly 0% (Claude exhausted, Gemini healthy!)
        let quotas = vec![
            ProviderQuotaSnapshot {
                provider: ProviderKind::Antigravity,
                status: Some(orbit_protocol::QuotaProbeStatus::Ready),
                account_slot_id: None,
                account_label: Some("a@gmail.com".into()),
                windows: vec![
                    QuotaWindow {
                        label: "Gemini Models · Weekly Quota".into(),
                        used_percent: 60.0,
                        resets_at: None,
                        unknown: false,
                    },
                    QuotaWindow {
                        label: "Gemini Models · 5-Hour Quota".into(),
                        used_percent: 20.0,
                        resets_at: None,
                        unknown: false,
                    },
                    QuotaWindow {
                        label: "Claude & GPT Models · Weekly Quota".into(),
                        used_percent: 90.0,
                        resets_at: None,
                        unknown: false,
                    },
                ],
                credits_remaining: None,
                error: None,
                updated_at: now,
            },
            ProviderQuotaSnapshot {
                provider: ProviderKind::Antigravity,
                status: Some(orbit_protocol::QuotaProbeStatus::Ready),
                account_slot_id: Some(slot_1.slot_id.clone()),
                account_label: Some("b@gmail.com".into()),
                windows: vec![
                    QuotaWindow {
                        label: "Gemini Models · Weekly Quota".into(),
                        used_percent: 5.0,
                        resets_at: None,
                        unknown: false,
                    },
                    QuotaWindow {
                        label: "Gemini Models · 5-Hour Quota".into(),
                        used_percent: 100.0,
                        resets_at: None,
                        unknown: false,
                    },
                    QuotaWindow {
                        label: "Claude & GPT Models · Weekly Quota".into(),
                        used_percent: 15.0,
                        resets_at: None,
                        unknown: false,
                    },
                ],
                credits_remaining: None,
                error: None,
                updated_at: now,
            },
            ProviderQuotaSnapshot {
                provider: ProviderKind::Antigravity,
                status: Some(orbit_protocol::QuotaProbeStatus::Ready),
                account_slot_id: Some(slot_2.slot_id.clone()),
                account_label: Some("c@gmail.com".into()),
                windows: vec![
                    QuotaWindow {
                        label: "Gemini Models · Weekly Quota".into(),
                        used_percent: 15.0,
                        resets_at: None,
                        unknown: false,
                    },
                    QuotaWindow {
                        label: "Gemini Models · 5-Hour Quota".into(),
                        used_percent: 10.0,
                        resets_at: None,
                        unknown: false,
                    },
                    QuotaWindow {
                        label: "Claude & GPT Models · Weekly Quota".into(),
                        used_percent: 100.0,
                        resets_at: None,
                        unknown: false,
                    },
                ],
                credits_remaining: None,
                error: None,
                updated_at: now,
            },
        ];
        mgr.update_cached_quotas(&quotas).await;

        // Under DefaultSlot strategy: always picks "default".
        assert_eq!(
            mgr.select_slot_for_new_session(ProviderKind::Antigravity, Some("gemini-4-neon"))
                .await
                .as_deref(),
            Some(DEFAULT_ACCOUNT_SLOT_ID)
        );

        // Switch to LeastUsedWeekly:
        let mut policy = mgr.get_policy().await;
        policy.new_session_strategy = AccountSelectionStrategy::LeastUsedWeekly;
        mgr.set_policy(policy).await.expect("set policy");

        // For Gemini: slot_1 has 95% weekly but 0% 5h -> skipped! slot_2 has 85% weekly & healthy 5h -> picked!
        assert_eq!(
            mgr.select_slot_for_new_session(ProviderKind::Antigravity, Some("gemini-4-neon"))
                .await
                .as_deref(),
            Some(slot_2.slot_id.as_str())
        );
        // For Claude: slot_2 has 0% Claude -> skipped! slot_1 has 85% Claude -> picked!
        assert_eq!(
            mgr.select_slot_for_new_session(ProviderKind::Antigravity, Some("claude-sonnet-4-6"))
                .await
                .as_deref(),
            Some(slot_1.slot_id.as_str())
        );

        // Deleting slot_2 must also prune its cached quota entry.
        mgr.delete_slot(ProviderKind::Antigravity, &slot_2.slot_id)
            .await
            .expect("delete slot_2");
        assert!(
            !mgr.cached_quotas()
                .await
                .iter()
                .any(|q| q.account_slot_id.as_deref() == Some(slot_2.slot_id.as_str()))
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn antigravity_single_pool_exhaustion_keeps_slot_ready_for_other_pool() {
        use orbit_protocol::QuotaWindow;

        let dir = std::env::temp_dir().join(format!("orbit_dual_pool_{}", Uuid::new_v4()));
        std::fs::create_dir_all(&dir).expect("mkdir");
        let mgr = AccountSlotsManager::open(&dir).expect("open");
        {
            let mut det = mgr.detected_defaults.write().await;
            det.insert(
                ProviderKind::Antigravity,
                DetectedDefaultAccount {
                    email: Some("main@gmail.com".into()),
                    principal_hash: Some(principal_hash_for_identity("main@gmail.com")),
                    auth_state: AccountSlotAuthState::Ready,
                    cooldown_until: None,
                    detected_at: Utc::now(),
                },
            );
        }
        let now = Utc::now();
        let snap = ProviderQuotaSnapshot {
            provider: ProviderKind::Antigravity,
            status: Some(orbit_protocol::QuotaProbeStatus::Ready),
            account_slot_id: None,
            account_label: Some("main@gmail.com".into()),
            windows: vec![
                QuotaWindow {
                    label: "Gemini Models · Weekly Quota".into(),
                    used_percent: 1.0,
                    resets_at: Some(now + chrono::Duration::days(6)),
                    unknown: false,
                },
                QuotaWindow {
                    label: "Claude & GPT Models · Weekly Quota".into(),
                    used_percent: 100.0,
                    resets_at: Some(now + chrono::Duration::days(3)),
                    unknown: false,
                },
            ],
            credits_remaining: None,
            error: None,
            updated_at: now,
        };
        mgr.update_cached_quotas(std::slice::from_ref(&snap)).await;

        let default_slot = mgr
            .get_slot(ProviderKind::Antigravity, DEFAULT_ACCOUNT_SLOT_ID)
            .await
            .expect("default slot");
        assert_eq!(
            default_slot.auth_state,
            AccountSlotAuthState::Ready,
            "exhausting Claude & GPT pool alone must NOT mark Antigravity slot globally Exhausted"
        );

        // Even when a Claude session hits a 429 EntitlementExhausted signal on this slot,
        // the slot must remain Ready so Gemini conversations continue unaffected.
        let signal = QuotaSignal {
            kind: QuotaSignalKind::EntitlementExhausted,
            status_code: Some(429),
            retry_after_secs: None,
            resets_at: Some(now + chrono::Duration::days(3)),
            message: "Claude pool exhausted".into(),
        };
        let _ = mgr
            .on_quota_signal_for_model(
                "ag_claude_1",
                ProviderKind::Antigravity,
                Some("claude-sonnet-4-6"),
                Some(DEFAULT_ACCOUNT_SLOT_ID),
                &signal,
                false,
                None,
                std::slice::from_ref(&snap),
                None,
            )
            .await;
        let default_after = mgr
            .get_slot(ProviderKind::Antigravity, DEFAULT_ACCOUNT_SLOT_ID)
            .await
            .expect("default after");
        assert_eq!(default_after.auth_state, AccountSlotAuthState::Ready);

        // Per-pool cooldown must block Claude selection on `default` while keeping Gemini ready.
        let mut policy = mgr.get_policy().await;
        policy.new_session_strategy = AccountSelectionStrategy::LeastUsedWeekly;
        mgr.set_policy(policy).await.expect("set policy");
        let (slot_1, _, _) = mgr
            .create_slot(
                ProviderKind::Antigravity,
                "Spare".into(),
                Some(AccountIsolationKind::EnvDir),
            )
            .await
            .expect("create slot_1");
        mgr.mark_slot_auth_state(
            ProviderKind::Antigravity,
            &slot_1.slot_id,
            AccountSlotAuthState::Ready,
            None,
        )
        .await;
        let spare_snap = ProviderQuotaSnapshot {
            provider: ProviderKind::Antigravity,
            status: Some(orbit_protocol::QuotaProbeStatus::Ready),
            account_slot_id: Some(slot_1.slot_id.clone()),
            account_label: Some("spare@gmail.com".into()),
            windows: vec![
                QuotaWindow {
                    label: "Gemini Models · Weekly Quota".into(),
                    used_percent: 50.0,
                    resets_at: Some(now + chrono::Duration::days(6)),
                    unknown: false,
                },
                QuotaWindow {
                    label: "Claude & GPT Models · Weekly Quota".into(),
                    used_percent: 100.0,
                    resets_at: Some(now + chrono::Duration::days(3)),
                    unknown: false,
                },
            ],
            credits_remaining: None,
            error: None,
            updated_at: now,
        };
        let all_snaps = vec![snap.clone(), spare_snap];
        // Reconcile must remember `ag_claude_1`'s Claude model so `slot_1` (0% Claude, 50% Gemini)
        // is NOT falsely surfaced as a ready failover candidate.
        let reconciled = mgr.reconcile_active_failovers(&all_snaps).await;
        if let Some(st) = reconciled.iter().find(|s| s.agent_id == "ag_claude_1") {
            assert!(
                st.candidates.iter().all(|c| c.slot_id != slot_1.slot_id),
                "reconcile_active_failovers must preserve Claude pool model check"
            );
        }

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn codex_stale_snapshot_429_marks_slot_exhausted_and_guards_rename_and_acp() {
        use orbit_protocol::QuotaWindow;

        let dir = std::env::temp_dir().join(format!("orbit_codex_429_{}", Uuid::new_v4()));
        std::fs::create_dir_all(&dir).expect("mkdir");
        let mgr = AccountSlotsManager::open(&dir).expect("open");

        // Renaming "default" when no host default was detected must fail.
        assert!(
            mgr.rename_slot(ProviderKind::Codex, DEFAULT_ACCOUNT_SLOT_ID, "Main")
                .await
                .is_err(),
            "renaming undetected host default slot must error"
        );
        // ACP new-session slot selection must always return None.
        assert_eq!(
            mgr.select_slot_for_new_session(ProviderKind::Acp, None)
                .await,
            None
        );

        let (slot_1, _, _) = mgr
            .create_slot(
                ProviderKind::Codex,
                "Codex #1".into(),
                Some(AccountIsolationKind::EnvDir),
            )
            .await
            .expect("create slot_1");
        mgr.mark_slot_auth_state(
            ProviderKind::Codex,
            &slot_1.slot_id,
            AccountSlotAuthState::Ready,
            None,
        )
        .await;

        let now = Utc::now();
        // Stale cached snapshot still claims slot_1 has 50% remaining when a real 429 arrives.
        let stale_snap = ProviderQuotaSnapshot {
            provider: ProviderKind::Codex,
            status: Some(orbit_protocol::QuotaProbeStatus::Ready),
            account_slot_id: Some(slot_1.slot_id.clone()),
            account_label: Some("codex1@example.com".into()),
            windows: vec![QuotaWindow {
                label: "Weekly Quota".into(),
                used_percent: 50.0,
                resets_at: Some(now + chrono::Duration::days(4)),
                unknown: false,
            }],
            credits_remaining: None,
            error: None,
            updated_at: now,
        };
        let signal = QuotaSignal {
            kind: QuotaSignalKind::EntitlementExhausted,
            status_code: Some(429),
            retry_after_secs: None,
            resets_at: Some(now + chrono::Duration::hours(2)),
            message: "Usage limit exceeded".into(),
        };
        let _ = mgr
            .on_quota_signal_for_model(
                "ag_codex_1",
                ProviderKind::Codex,
                Some("gpt-5.4"),
                Some(&slot_1.slot_id),
                &signal,
                false,
                None,
                std::slice::from_ref(&stale_snap),
                None,
            )
            .await;

        let slot_after = mgr
            .get_slot(ProviderKind::Codex, &slot_1.slot_id)
            .await
            .expect("slot_1 after 429");
        assert_eq!(
            slot_after.auth_state,
            AccountSlotAuthState::Exhausted,
            "single-pool provider 429 with stale cached snapshot MUST mark slot Exhausted"
        );
        assert!(slot_after.cooldown_until.is_some());

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn quota_snapshot_indicates_auth_required_matches_unauthenticated_status_and_revoked_errors() {
        let now = Utc::now();
        let make = |status, error: Option<&str>| ProviderQuotaSnapshot {
            provider: ProviderKind::Antigravity,
            status,
            account_slot_id: Some("slot_2".into()),
            account_label: None,
            windows: Vec::new(),
            credits_remaining: None,
            error: error.map(ToOwned::to_owned),
            updated_at: now,
        };

        assert!(quota_snapshot_indicates_auth_required(&make(
            Some(QuotaProbeStatus::Unauthenticated),
            None,
        )));
        assert!(quota_snapshot_indicates_auth_required(&make(
            Some(QuotaProbeStatus::Error),
            Some("Saved credentials are expired or revoked"),
        )));
        assert!(quota_snapshot_indicates_auth_required(&make(
            None,
            Some("Not signed in to Antigravity"),
        )));
        assert!(!quota_snapshot_indicates_auth_required(&make(
            Some(QuotaProbeStatus::Error),
            Some("HTTP 503 service unavailable"),
        )));
        assert!(!quota_snapshot_indicates_auth_required(&make(
            Some(QuotaProbeStatus::Ready),
            None,
        )));
    }

    #[tokio::test]
    async fn select_slot_for_new_session_breaks_weekly_ties_using_model_pool_5h_headroom() {
        use orbit_protocol::QuotaWindow;

        let dir = std::env::temp_dir().join(format!("orbit_pool_tiebreak_{}", Uuid::new_v4()));
        std::fs::create_dir_all(&dir).expect("mkdir");
        let mgr = AccountSlotsManager::open(&dir).expect("open");
        let (slot_1, _, _) = mgr
            .create_slot(
                ProviderKind::Antigravity,
                "Work".into(),
                Some(AccountIsolationKind::EnvDir),
            )
            .await
            .expect("slot_1");
        let (slot_2, _, _) = mgr
            .create_slot(
                ProviderKind::Antigravity,
                "Personal".into(),
                Some(AccountIsolationKind::EnvDir),
            )
            .await
            .expect("slot_2");
        mgr.mark_slot_auth_state(
            ProviderKind::Antigravity,
            &slot_1.slot_id,
            AccountSlotAuthState::Ready,
            None,
        )
        .await;
        mgr.mark_slot_auth_state(
            ProviderKind::Antigravity,
            &slot_2.slot_id,
            AccountSlotAuthState::Ready,
            None,
        )
        .await;
        mgr.set_default_slot(ProviderKind::Antigravity, &slot_1.slot_id)
            .await
            .expect("set default slot_1");

        let mut policy = mgr.get_policy().await;
        policy.new_session_strategy = AccountSelectionStrategy::LeastUsedWeekly;
        mgr.set_policy(policy).await.expect("set policy");

        let now = Utc::now();
        // Both accounts tie at 80% weekly for Claude/GPT pool, but slot_2 has 90% 5h headroom vs 15% on slot_1.
        mgr.update_cached_quotas(&[
            ProviderQuotaSnapshot {
                provider: ProviderKind::Antigravity,
                status: Some(QuotaProbeStatus::Ready),
                account_slot_id: Some(slot_1.slot_id.clone()),
                account_label: Some("work@example.com".into()),
                windows: vec![
                    QuotaWindow {
                        label: "Claude and GPT models · Weekly Quota".into(),
                        used_percent: 20.0,
                        resets_at: None,
                        unknown: false,
                    },
                    QuotaWindow {
                        label: "Claude and GPT models · 5-Hour Window".into(),
                        used_percent: 85.0,
                        resets_at: None,
                        unknown: false,
                    },
                ],
                credits_remaining: None,
                error: None,
                updated_at: now,
            },
            ProviderQuotaSnapshot {
                provider: ProviderKind::Antigravity,
                status: Some(QuotaProbeStatus::Ready),
                account_slot_id: Some(slot_2.slot_id.clone()),
                account_label: Some("personal@example.com".into()),
                windows: vec![
                    QuotaWindow {
                        label: "Claude and GPT models · Weekly Quota".into(),
                        used_percent: 20.0,
                        resets_at: None,
                        unknown: false,
                    },
                    QuotaWindow {
                        label: "Claude and GPT models · 5-Hour Window".into(),
                        used_percent: 10.0,
                        resets_at: None,
                        unknown: false,
                    },
                ],
                credits_remaining: None,
                error: None,
                updated_at: now,
            },
        ])
        .await;

        assert_eq!(
            mgr.select_slot_for_new_session(ProviderKind::Antigravity, Some("claude-opus-4-6"))
                .await
                .as_deref(),
            Some(slot_2.slot_id.as_str()),
            "weekly tie must prefer the account with higher 5h pool headroom"
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn default_slot_skips_exhausted_default_and_soonest_reset_honors_roles_load_and_wakeup() {
        use orbit_protocol::{AccountSlotSchedulingRole, QuotaWindow, account_slot_role_key};

        let dir = std::env::temp_dir().join(format!("orbit_smart_sched_{}", Uuid::new_v4()));
        std::fs::create_dir_all(&dir).expect("mkdir");
        let mgr = AccountSlotsManager::open(&dir).expect("open");

        let (slot_1, _, _) = mgr
            .create_slot(
                ProviderKind::Codex,
                "Primary".into(),
                Some(AccountIsolationKind::EnvDir),
            )
            .await
            .expect("slot_1");
        let (slot_2, _, _) = mgr
            .create_slot(
                ProviderKind::Codex,
                "Secondary".into(),
                Some(AccountIsolationKind::EnvDir),
            )
            .await
            .expect("slot_2");
        let (slot_3, _, _) = mgr
            .create_slot(
                ProviderKind::Codex,
                "Backup".into(),
                Some(AccountIsolationKind::EnvDir),
            )
            .await
            .expect("slot_3");

        for sid in [&slot_1.slot_id, &slot_2.slot_id, &slot_3.slot_id] {
            mgr.mark_slot_auth_state(ProviderKind::Codex, sid, AccountSlotAuthState::Ready, None)
                .await;
        }
        mgr.set_default_slot(ProviderKind::Codex, &slot_1.slot_id)
            .await
            .expect("default slot_1");

        let now = Utc::now();
        let reset_40m = now + chrono::Duration::minutes(40);
        let reset_2h = now + chrono::Duration::hours(2);
        let reset_4h = now + chrono::Duration::hours(4);

        // 1. DefaultSlot strategy: when default (slot_1) is exhausted, automatically skip to ready spare!
        let quotas_default_exhausted = vec![
            ProviderQuotaSnapshot {
                provider: ProviderKind::Codex,
                status: Some(QuotaProbeStatus::Ready),
                account_slot_id: Some(slot_1.slot_id.clone()),
                account_label: Some("p@example.com".into()),
                windows: vec![QuotaWindow {
                    label: "5-Hour Window".into(),
                    used_percent: 100.0,
                    resets_at: Some(reset_40m),
                    unknown: false,
                }],
                credits_remaining: None,
                error: None,
                updated_at: now,
            },
            ProviderQuotaSnapshot {
                provider: ProviderKind::Codex,
                status: Some(QuotaProbeStatus::Ready),
                account_slot_id: Some(slot_2.slot_id.clone()),
                account_label: Some("s@example.com".into()),
                windows: vec![
                    QuotaWindow {
                        label: "5-Hour Window".into(),
                        used_percent: 45.0,
                        resets_at: Some(reset_2h),
                        unknown: false,
                    },
                    QuotaWindow {
                        label: "Weekly Quota".into(),
                        used_percent: 30.0,
                        resets_at: Some(now + chrono::Duration::days(4)),
                        unknown: false,
                    },
                ],
                credits_remaining: None,
                error: None,
                updated_at: now,
            },
            ProviderQuotaSnapshot {
                provider: ProviderKind::Codex,
                status: Some(QuotaProbeStatus::Ready),
                account_slot_id: Some(slot_3.slot_id.clone()),
                account_label: Some("b@example.com".into()),
                windows: vec![
                    QuotaWindow {
                        label: "5-Hour Window".into(),
                        used_percent: 10.0,
                        resets_at: Some(reset_4h),
                        unknown: false,
                    },
                    QuotaWindow {
                        label: "Weekly Quota".into(),
                        used_percent: 10.0,
                        resets_at: Some(now + chrono::Duration::days(6)),
                        unknown: false,
                    },
                ],
                credits_remaining: None,
                error: None,
                updated_at: now,
            },
        ];
        mgr.update_cached_quotas(&quotas_default_exhausted).await;
        assert_eq!(
            mgr.select_slot_for_new_session(ProviderKind::Codex, None)
                .await
                .as_deref(),
            Some(slot_3.slot_id.as_str()),
            "DefaultSlot must skip exhausted default and pick healthiest ready spare"
        );
        // `next_exhausted_slot_reset_at` must find slot_1's 40m reset timestamp.
        assert_eq!(mgr.next_exhausted_slot_reset_at().await, Some(reset_40m));

        // 2. SoonestReset strategy + Standby/Paused roles + concurrency load spread:
        let mut policy = mgr.get_policy().await;
        policy.new_session_strategy = AccountSelectionStrategy::SoonestReset;
        policy.slot_roles.insert(
            account_slot_role_key(ProviderKind::Codex, &slot_3.slot_id),
            AccountSlotSchedulingRole::Standby,
        );
        mgr.set_policy(policy).await.expect("set policy");

        // slot_2 is Auto & resets in 2h (55% remaining >= 15% headroom); slot_3 is Standby.
        assert_eq!(
            mgr.select_slot_for_new_session(ProviderKind::Codex, None)
                .await
                .as_deref(),
            Some(slot_2.slot_id.as_str())
        );

        // When slot_2 is Paused, Standby slot_3 overflows in automatically; Paused slot is excluded from TaskRouter.
        let mut policy = mgr.get_policy().await;
        policy.slot_roles.insert(
            account_slot_role_key(ProviderKind::Codex, &slot_2.slot_id),
            AccountSlotSchedulingRole::Paused,
        );
        mgr.set_policy(policy).await.expect("set policy paused");
        assert_eq!(
            mgr.select_slot_for_new_session(ProviderKind::Codex, None)
                .await
                .as_deref(),
            Some(slot_3.slot_id.as_str()),
            "Paused slot_2 must be excluded so Standby slot_3 handles overflow"
        );
        let routing = mgr
            .routing_slot_availability_for_model(&quotas_default_exhausted, None, true)
            .await;
        assert!(
            routing
                .iter()
                .find(|r| r.slot_id == slot_2.slot_id)
                .is_some_and(|r| !r.ready),
            "Paused slot must not be marked ready for TaskRouter"
        );

        // Restore slot_2 & slot_3 to Auto: concurrency spill when slot_2 already has 2 running sessions.
        let mut policy = mgr.get_policy().await;
        policy.slot_roles.clear();
        mgr.set_policy(policy).await.expect("clear roles");
        let mut load = HashMap::new();
        load.insert((ProviderKind::Codex, slot_2.slot_id.clone()), 2usize);
        assert_eq!(
            mgr.select_slot_for_new_session_with_load(ProviderKind::Codex, None, &load)
                .await
                .as_deref(),
            Some(slot_3.slot_id.as_str()),
            "SoonestReset must spill concurrent subagents to slot_3 once slot_2 reaches 2 running"
        );

        // 3. Self-recovery after reset clears AllExhausted (but preserves PausedPartialTurn).
        let exhaust_signal = QuotaSignal {
            kind: QuotaSignalKind::EntitlementExhausted,
            status_code: Some(429),
            retry_after_secs: None,
            resets_at: Some(reset_40m),
            message: "exhausted".into(),
        };
        // Exhaust all slots in snapshot first to put ag_reset into AllExhausted.
        let all_empty: Vec<ProviderQuotaSnapshot> = [&slot_1, &slot_2, &slot_3]
            .iter()
            .map(|s| ProviderQuotaSnapshot {
                provider: ProviderKind::Codex,
                status: Some(QuotaProbeStatus::Ready),
                account_slot_id: Some(s.slot_id.clone()),
                account_label: None,
                windows: vec![QuotaWindow {
                    label: "5-Hour Window".into(),
                    used_percent: 100.0,
                    resets_at: Some(reset_40m),
                    unknown: false,
                }],
                credits_remaining: None,
                error: None,
                updated_at: now,
            })
            .collect();
        let (_, fstate) = mgr
            .on_quota_signal_for_model(
                "ag_reset_1",
                ProviderKind::Codex,
                None,
                Some(&slot_1.slot_id),
                &exhaust_signal,
                false,
                None,
                &all_empty,
                None,
            )
            .await;
        assert_eq!(fstate.status, ConversationFailoverStatus::AllExhausted);
        let (_, partial_state) = mgr
            .on_quota_signal_for_model(
                "ag_partial_1",
                ProviderKind::Codex,
                None,
                Some(&slot_1.slot_id),
                &exhaust_signal,
                true,
                None,
                &all_empty,
                None,
            )
            .await;
        assert_eq!(
            partial_state.status,
            ConversationFailoverStatus::PausedPartialTurn
        );

        // Now slot_1 resets to 100% remaining.
        mgr.mark_slot_auth_state(
            ProviderKind::Codex,
            &slot_1.slot_id,
            AccountSlotAuthState::Ready,
            None,
        )
        .await;
        let recovered_snap = ProviderQuotaSnapshot {
            provider: ProviderKind::Codex,
            status: Some(QuotaProbeStatus::Ready),
            account_slot_id: Some(slot_1.slot_id.clone()),
            account_label: Some("p@example.com".into()),
            windows: vec![QuotaWindow {
                label: "5-Hour Window".into(),
                used_percent: 0.0,
                resets_at: Some(now + chrono::Duration::hours(5)),
                unknown: false,
            }],
            credits_remaining: None,
            error: None,
            updated_at: Utc::now(),
        };
        let cleared = mgr
            .clear_self_recovered_failovers(std::slice::from_ref(&recovered_snap))
            .await;
        assert_eq!(cleared.len(), 1);
        assert_eq!(cleared[0].0, "ag_reset_1");
        assert_eq!(cleared[0].1.status, ConversationFailoverStatus::Idle);
        assert_eq!(
            mgr.get_failover_state("ag_partial_1")
                .await
                .map(|s| s.status),
            Some(ConversationFailoverStatus::PausedPartialTurn),
            "S3: PausedPartialTurn must never be auto-cleared silently on quota reset"
        );

        // Deleting a slot also cleans up its slot_roles entry.
        let mut policy = mgr.get_policy().await;
        policy.slot_roles.insert(
            account_slot_role_key(ProviderKind::Codex, &slot_3.slot_id),
            AccountSlotSchedulingRole::Standby,
        );
        mgr.set_policy(policy)
            .await
            .expect("set role before delete");
        mgr.delete_slot(ProviderKind::Codex, &slot_3.slot_id)
            .await
            .expect("delete slot_3");
        assert!(
            !mgr.get_policy()
                .await
                .slot_roles
                .contains_key(&account_slot_role_key(ProviderKind::Codex, &slot_3.slot_id))
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn pending_switch_slot_id_lifecycle_and_deleted_slot_cleanup() {
        let dir = std::env::temp_dir().join(format!(
            "orbit_pending_switch_lifecycle_{}",
            Uuid::new_v4().simple()
        ));
        std::fs::create_dir_all(&dir).expect("mkdir");
        let mgr = AccountSlotsManager::open(&dir).expect("open");

        let pending = mgr
            .set_pending_switch_slot(
                "ag_1",
                ProviderKind::Codex,
                Some("default"),
                Some("slot_2"),
                1,
            )
            .await;
        assert_eq!(pending.status, ConversationFailoverStatus::Idle);
        assert_eq!(pending.pending_switch_slot_id.as_deref(), Some("slot_2"));

        // Non-switch turn success must preserve a queued deferred switch.
        mgr.record_turn_succeeded("ag_1").await;
        assert_eq!(
            mgr.get_failover_state("ag_1")
                .await
                .and_then(|s| s.pending_switch_slot_id),
            Some("slot_2".to_string())
        );

        // Deleting the queued target slot clears pending_switch_slot_id even when current != deleted.
        let cleared = mgr
            .clear_failovers_for_deleted_slot(ProviderKind::Codex, "slot_2", Some("default"))
            .await;
        assert_eq!(cleared.len(), 1);
        assert_eq!(cleared[0].pending_switch_slot_id, None);
        assert_eq!(cleared[0].current_slot_id.as_deref(), Some("default"));

        // Completing a switch clears pending_switch_slot_id.
        let _ = mgr
            .set_pending_switch_slot(
                "ag_1",
                ProviderKind::Codex,
                Some("default"),
                Some("slot_3"),
                1,
            )
            .await;
        let done = mgr
            .record_completed_switch("ag_1", ProviderKind::Codex, "slot_3", 2)
            .await;
        assert_eq!(done.pending_switch_slot_id, None);
        assert_eq!(done.current_slot_id.as_deref(), Some("slot_3"));

        let _ = std::fs::remove_dir_all(&dir);
    }
}
