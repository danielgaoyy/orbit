//! Persistent TTL-cached provider model catalog (`$ORBIT_HOME/model-catalog-cache.json`).
//!
//! Eliminates the 80-`execve` / 658 MB `VmPeak` cold probe storm on daemon restarts while
//! automatically invalidating whenever installed provider binary paths, mtimes, file sizes, or
//! the Orbit daemon version change, or when the 6-hour TTL expires.

use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use orbit_protocol::ProviderModelCatalog;
use orbit_providers::discover_installed_providers;
use serde::{Deserialize, Serialize};
use tracing::debug;
use uuid::Uuid;

pub(crate) const MODEL_CATALOG_CACHE_FILENAME: &str = "model-catalog-cache.json";
pub(crate) const MODEL_CATALOG_CACHE_TTL: Duration = Duration::from_secs(6 * 3600);

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct ProviderBinaryFingerprint {
    pub(crate) provider: String,
    pub(crate) path: String,
    pub(crate) mtime_secs: u64,
    pub(crate) len: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
struct ModelCatalogCacheFile {
    schema_version: u32,
    daemon_version: String,
    cached_at_unix_secs: u64,
    binaries: Vec<ProviderBinaryFingerprint>,
    auth_fingerprints: orbit_providers::ProviderAuthFingerprints,
    catalogs: Vec<ProviderModelCatalog>,
}

const MODEL_CATALOG_CACHE_SCHEMA_VERSION: u32 = 2;

fn now_unix_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

pub(crate) fn compute_installed_provider_fingerprints() -> Vec<ProviderBinaryFingerprint> {
    let stat_file = |path: &Path| -> (u64, u64) {
        std::fs::metadata(path)
            .map(|m| {
                let mtime = m
                    .modified()
                    .ok()
                    .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                    .map(|d| d.as_secs())
                    .unwrap_or(0);
                (mtime, m.len())
            })
            .unwrap_or((0, 0))
    };

    let mut fps: Vec<ProviderBinaryFingerprint> = Vec::new();
    for p in discover_installed_providers() {
        let (mtime_secs, len) = stat_file(&p.executable_path);
        fps.push(ProviderBinaryFingerprint {
            provider: p.kind.slug().to_string(),
            path: p.executable_path.to_string_lossy().into_owned(),
            mtime_secs,
            len,
        });
        if p.kind == orbit_protocol::ProviderKind::Dsh {
            for cfg_path in
                orbit_providers::resolve_dsh_config_fingerprint_paths(Some(&p.executable_path))
            {
                let (cfg_mtime, cfg_len) = stat_file(&cfg_path);
                fps.push(ProviderBinaryFingerprint {
                    provider: "dsh:config".to_string(),
                    path: cfg_path.to_string_lossy().into_owned(),
                    mtime_secs: cfg_mtime,
                    len: cfg_len,
                });
            }
        }
    }
    fps.sort_by(|a, b| {
        a.provider
            .cmp(&b.provider)
            .then_with(|| a.path.cmp(&b.path))
    });
    fps
}

/// Load a fresh, fingerprint-matching persisted model catalog cache from
/// `$ORBIT_HOME/model-catalog-cache.json`, returning `None` on miss, TTL expiry, or binary change.
pub(crate) fn load_fresh_model_catalog_cache(home_dir: &Path) -> Option<Vec<ProviderModelCatalog>> {
    load_fresh_model_catalog_cache_with(
        home_dir,
        env!("CARGO_PKG_VERSION"),
        now_unix_secs(),
        MODEL_CATALOG_CACHE_TTL,
        compute_installed_provider_fingerprints(),
        &orbit_providers::resolve_default_provider_auth_fingerprints(),
    )
}

fn load_fresh_model_catalog_cache_with(
    home_dir: &Path,
    daemon_version: &str,
    now_secs: u64,
    ttl: Duration,
    current_binaries: Vec<ProviderBinaryFingerprint>,
    current_auth_fp: &orbit_providers::ProviderAuthFingerprints,
) -> Option<Vec<ProviderModelCatalog>> {
    let path = home_dir.join(MODEL_CATALOG_CACHE_FILENAME);
    let raw = std::fs::read_to_string(&path).ok()?;
    let parsed: ModelCatalogCacheFile = serde_json::from_str(&raw).ok()?;
    if parsed.schema_version != MODEL_CATALOG_CACHE_SCHEMA_VERSION {
        return None;
    }
    if parsed.daemon_version != daemon_version {
        return None;
    }
    if parsed.catalogs.is_empty() {
        return None;
    }
    if now_secs.saturating_sub(parsed.cached_at_unix_secs) >= ttl.as_secs() {
        return None;
    }
    if parsed.binaries != current_binaries {
        return None;
    }
    if &parsed.auth_fingerprints != current_auth_fp {
        return None;
    }
    debug!(
        catalogs = parsed.catalogs.len(),
        age_secs = now_secs.saturating_sub(parsed.cached_at_unix_secs),
        "Hydrated provider model catalogs from disk cache (0 provider probes executed)"
    );
    Some(parsed.catalogs)
}

/// Atomically persist probed provider model catalogs to `$ORBIT_HOME/model-catalog-cache.json` (`0600`).
pub(crate) fn save_model_catalog_cache(home_dir: &Path, catalogs: &[ProviderModelCatalog]) {
    if catalogs.is_empty() {
        return;
    }
    let payload = ModelCatalogCacheFile {
        schema_version: MODEL_CATALOG_CACHE_SCHEMA_VERSION,
        daemon_version: env!("CARGO_PKG_VERSION").to_string(),
        cached_at_unix_secs: now_unix_secs(),
        binaries: compute_installed_provider_fingerprints(),
        auth_fingerprints: orbit_providers::resolve_default_provider_auth_fingerprints(),
        catalogs: catalogs.to_vec(),
    };
    let Ok(bytes) = serde_json::to_vec(&payload) else {
        return;
    };
    let target = home_dir.join(MODEL_CATALOG_CACHE_FILENAME);
    let tmp_path: PathBuf = home_dir.join(format!(
        ".{MODEL_CATALOG_CACHE_FILENAME}.tmp.{}",
        Uuid::new_v4().simple()
    ));
    let write_res = (|| -> std::io::Result<()> {
        use std::io::Write;
        let mut opts = std::fs::OpenOptions::new();
        opts.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
        }
        let mut file = opts.open(&tmp_path)?;
        file.write_all(&bytes)?;
        file.sync_all()?;
        drop(file);
        #[cfg(unix)]
        crate::server::auth::enforce_unix_permissions(&tmp_path, 0o600)?;
        std::fs::rename(&tmp_path, &target)?;
        Ok(())
    })();
    if write_res.is_err() {
        let _ = std::fs::remove_file(&tmp_path);
    }
}

/// Delete `$ORBIT_HOME/model-catalog-cache.json` on external credential changes so subsequent
/// probes never hydrate a stale account's model catalog.
pub(crate) fn remove_model_catalog_cache(home_dir: &Path) {
    let _ = std::fs::remove_file(home_dir.join(MODEL_CATALOG_CACHE_FILENAME));
}

#[cfg(test)]
mod tests {
    use super::*;
    use orbit_protocol::{ProviderKind, ProviderModelSpec};

    #[test]
    fn model_catalog_disk_cache_roundtrip_ttl_and_fingerprint_invalidation() {
        let home = std::env::temp_dir().join(format!("orbit_cat_cache_{}", Uuid::new_v4()));
        std::fs::create_dir_all(&home).expect("mkdir");

        let fp = vec![ProviderBinaryFingerprint {
            provider: "claude".into(),
            path: "/usr/local/bin/claude".into(),
            mtime_secs: 1_700_000_000,
            len: 42_000,
        }];
        let catalogs = vec![ProviderModelCatalog {
            provider: ProviderKind::ClaudeCode,
            configured_default_model: Some("claude-sonnet-4".into()),
            configured_default_effort: None,
            models: vec![ProviderModelSpec {
                id: "claude-sonnet-4".into(),
                label: "Claude Sonnet 4".into(),
                description: String::new(),
                is_default: true,
                default_effort: None,
                thinking_options: Vec::new(),
                supports_fast_mode: false,
            }],
        }];

        let auth_fp = orbit_providers::ProviderAuthFingerprints {
            antigravity: Some("sha256:agy_a".into()),
            codex: Some("sha256:codex_a".into()),
            claude_code: None,
        };
        let cache_file = ModelCatalogCacheFile {
            schema_version: MODEL_CATALOG_CACHE_SCHEMA_VERSION,
            daemon_version: "0.14.9".into(),
            cached_at_unix_secs: 1_800_000_000,
            binaries: fp.clone(),
            auth_fingerprints: auth_fp.clone(),
            catalogs: catalogs.clone(),
        };
        std::fs::write(
            home.join(MODEL_CATALOG_CACHE_FILENAME),
            serde_json::to_vec(&cache_file).expect("serialize cache"),
        )
        .expect("write cache");

        // 1. Fresh hit within TTL and matching binary + auth fingerprints
        let hit = load_fresh_model_catalog_cache_with(
            &home,
            "0.14.9",
            1_800_000_100,
            MODEL_CATALOG_CACHE_TTL,
            fp.clone(),
            &auth_fp,
        );
        assert_eq!(hit.as_deref(), Some(catalogs.as_slice()));

        // 2. Expired TTL -> miss
        let expired = load_fresh_model_catalog_cache_with(
            &home,
            "0.14.9",
            1_800_000_000 + MODEL_CATALOG_CACHE_TTL.as_secs(),
            MODEL_CATALOG_CACHE_TTL,
            fp.clone(),
            &auth_fp,
        );
        assert!(expired.is_none());

        // 3. Daemon version bump -> miss
        let version_mismatch = load_fresh_model_catalog_cache_with(
            &home,
            "0.15.0",
            1_800_000_100,
            MODEL_CATALOG_CACHE_TTL,
            fp.clone(),
            &auth_fp,
        );
        assert!(version_mismatch.is_none());

        // 4. Provider binary mtime changed -> miss
        let mut changed_fp = fp.clone();
        changed_fp[0].mtime_secs += 1;
        let binary_changed = load_fresh_model_catalog_cache_with(
            &home,
            "0.14.9",
            1_800_000_100,
            MODEL_CATALOG_CACHE_TTL,
            changed_fp,
            &auth_fp,
        );
        assert!(binary_changed.is_none());

        // 5. Account credential switch -> miss
        let mut switched_auth = auth_fp;
        switched_auth.antigravity = Some("sha256:agy_b".into());
        let auth_changed = load_fresh_model_catalog_cache_with(
            &home,
            "0.14.9",
            1_800_000_100,
            MODEL_CATALOG_CACHE_TTL,
            fp,
            &switched_auth,
        );
        assert!(auth_changed.is_none());

        remove_model_catalog_cache(&home);
        assert!(!home.join(MODEL_CATALOG_CACHE_FILENAME).exists());

        let _ = std::fs::remove_dir_all(&home);
    }
}
