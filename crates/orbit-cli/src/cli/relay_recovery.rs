//! Relay discovery uses the existing encrypted vault. The tunnel child never
//! receives a vault key or fleet credential, and the daemon never needs SSH.
use anyhow::{Context, ensure};
use futures_util::{StreamExt, stream};
use orbit_client_core::cloud_sync::{OrbitCloudClient, load_cli_sync_config, now_unix_ms};
use orbit_client_core::relay_discovery;
use orbit_crypto::{DerivedVaultKey, decrypt_vault_json, encrypt_vault_json, sha256_hex_bytes};
use orbit_daemon::{DaemonPersistedConfig, DaemonRuntime};
use orbit_relay::RelayPersistedConfig;
use orbit_relay_transport::quick_tunnel_parts;
pub(super) use orbit_relay_transport::{
    is_quick_tunnel_host as valid_host, is_quick_tunnel_token as valid_token,
};
use serde_json::{Value, json};
use std::{io::Write, path::Path, sync::Arc, time::Duration};
use tokio::time::{Instant, sleep, timeout};

use super::quick_tunnel::READY_FILE;

const STATE_FILE: &str = "quick-tunnel.json";
pub(super) const REFRESH: Duration = Duration::from_secs(12 * 3600);
const MAX_HISTORY: usize = 16;
const MAX_DELAY: Duration = Duration::from_secs(300);

fn write_atomic(home: &Path, name: &str, bytes: &[u8]) -> anyhow::Result<()> {
    let mut tmp = tempfile::NamedTempFile::new_in(home)?;
    tmp.write_all(bytes)?;
    tmp.persist(home.join(name))?;
    Ok(())
}

fn state(home: &Path) -> Option<Value> {
    let bytes = std::fs::read(home.join(STATE_FILE)).ok()?;
    serde_json::from_slice(&bytes).ok()
}

fn token(home: &Path) -> anyhow::Result<String> {
    RelayPersistedConfig::load_strict(home)?
        .and_then(|cfg| cfg.fleet_token)
        .filter(|t| valid_token(t))
        .context("missing fleet admission token")
}

pub(super) fn record(home: &Path, host: &str, attach: bool) -> anyhow::Result<()> {
    ensure!(valid_host(host), "invalid Quick Tunnel hostname");
    let token = token(home)?;
    let tag = sha256_hex_bytes(token.as_bytes());
    let mut previous = Vec::new();
    let mut add = |name: &str| {
        if valid_host(name)
            && name != host
            && previous.len() < MAX_HISTORY
            && !previous.iter().any(|v| v == name)
        {
            previous.push(name.to_owned());
        }
    };
    if let Some(old) = state(home).filter(|s| s["fleet"] == tag) {
        if let Some(last) = old["host"].as_str() {
            add(last);
        }
        for name in old["previous"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(Value::as_str)
        {
            add(name);
        }
    } else if attach
        && let Some(url) = DaemonPersistedConfig::load(home).relay_url
        && let Some((name, t)) = quick_tunnel_parts(&url)
        && t == token
    {
        // First migration from the legacy service on this same relay host.
        add(name);
    }
    let state = json!({"host":host,"previous":previous,"fleet":tag,"attach":attach});
    write_atomic(home, STATE_FILE, &serde_json::to_vec(&state)?)?;
    write_atomic(home, READY_FILE, host.as_bytes())
}

fn replacement(state: &Value, old: &str) -> Option<String> {
    let (host, token) = quick_tunnel_parts(old)?;
    let next = state["host"].as_str()?;
    if valid_host(next)
        && host != next
        && state["fleet"] == sha256_hex_bytes(token.as_bytes())
        && state["previous"].as_array()?.iter().any(|p| p == host)
    {
        Some(format!("wss://{next}?ft={token}"))
    } else {
        None
    }
}

fn eligible(entry: &Value) -> bool {
    entry["deleted_at_ms"].is_null()
        && matches!(
            entry["route_mode"].as_str(),
            None | Some("auto" | "relay_only")
        )
}

fn touch(obj: &mut Value, now: i64) {
    obj["updated_at_ms"] = now
        .max(
            obj["updated_at_ms"]
                .as_i64()
                .unwrap_or_default()
                .saturating_add(1),
        )
        .into();
}

// Edit the decrypted JSON in place to preserve fields introduced by newer
// clients. Only the exact former primary and its managed predecessors move.
fn rotate(vault: &mut Value, state: &Value, now: i64) -> Option<()> {
    if vault["schema_version"] != 1 {
        return None;
    }
    let net = vault.get_mut("fleet_network")?.as_object_mut()?;
    let new = replacement(state, net.get("primary_relay_url")?.as_str()?)?;
    net.insert("primary_relay_url".into(), new.clone().into());
    if let Some(urls) = net.get_mut("relay_urls").and_then(Value::as_array_mut) {
        urls.retain(|u| u != &new && u.as_str().and_then(|s| replacement(state, s)).is_none());
        urls.insert(0, new.clone().into());
    }
    touch(&mut vault["fleet_network"], now);
    for entry in vault
        .get_mut("hosts")
        .and_then(Value::as_object_mut)
        .into_iter()
        .flat_map(|o| o.values_mut())
    {
        if eligible(entry)
            && entry["relay_url"]
                .as_str()
                .and_then(|u| replacement(state, u))
                .is_some()
        {
            entry["relay_url"] = new.clone().into();
            touch(entry, now);
        }
    }
    touch(vault, now);
    Some(())
}

struct Cloud {
    client: OrbitCloudClient,
    base: String,
    session: String,
    key: DerivedVaultKey,
}

impl Cloud {
    fn load(home: &Path) -> Option<Self> {
        let cfg = load_cli_sync_config(home);
        if !cfg.auto_sync_enabled || !cfg.is_signed_in() {
            return None;
        }
        let client = OrbitCloudClient::new();
        let base = client
            .resolve_base_url(None, cfg.server_url.as_deref())
            .ok()?;
        Some(Self {
            client,
            base,
            key: cfg.derived_key()?,
            session: cfg.session_token?,
        })
    }

    async fn fetch(&self) -> anyhow::Result<(Value, u64, String)> {
        let remote = self
            .client
            .fetch_vault(&self.base, &self.session)
            .await?
            .context("missing cloud vault")?;
        ensure!(
            self.key.matches_envelope(&remote.envelope),
            "vault unlock required"
        );
        let payload = decrypt_vault_json(&self.key, &remote.envelope)?;
        Ok((
            payload,
            remote.revision,
            remote.etag.context("vault requires ETag")?,
        ))
    }

    async fn publish(&self, home: &Path, state: &Value) -> anyhow::Result<()> {
        let (mut payload, rev, etag) = self.fetch().await?;
        if rotate(&mut payload, state, now_unix_ms()).is_none() {
            return Ok(());
        }
        let revision = rev
            .max(payload["revision"].as_u64().unwrap_or_default())
            .checked_add(1)
            .context("vault revision overflow")?;
        payload["revision"] = revision.into();
        let envelope = encrypt_vault_json(&self.key, &payload, now_unix_ms())?;
        ensure!(
            state["fleet"] == sha256_hex_bytes(token(home)?.as_bytes())
                && std::fs::read_to_string(home.join(READY_FILE))? == state["host"],
            "superseded tunnel"
        );
        self.client
            .save_vault_conditionally(&self.base, &self.session, revision, &envelope, Some(&etag))
            .await?;
        Ok(())
    }
}

/// The directory has no dependency on account sign-in or vault configuration.
/// Each predecessor is a separate opaque slot so two relays sharing the same
/// admission token cannot redirect one another.
pub(super) async fn publish_predecessors(home: &Path) -> bool {
    let Some(state) = state(home) else {
        return false;
    };
    let (Some(current), Some(history), Ok(token)) = (
        state["host"].as_str(),
        state["previous"].as_array(),
        token(home),
    ) else {
        return false;
    };
    if state["fleet"] != sha256_hex_bytes(token.as_bytes())
        || std::fs::read_to_string(home.join(READY_FILE))
            .ok()
            .as_deref()
            != Some(current)
    {
        return false;
    }
    let results = stream::iter(history.iter().take(MAX_HISTORY).filter_map(Value::as_str))
        .map(|old| relay_discovery::publish_successor(old, current, &token))
        .buffer_unordered(4)
        .collect::<Vec<_>>()
        .await;
    results.into_iter().all(|published| published)
}

pub(super) async fn publish(home: &Path) -> bool {
    let Some(state) = state(home) else {
        return false;
    };
    if state["previous"].as_array().is_none_or(Vec::is_empty) {
        return true;
    }
    let Some(cloud) = Cloud::load(home) else {
        return false;
    };
    matches!(
        timeout(Duration::from_secs(15), cloud.publish(home, &state)).await,
        Ok(Ok(()))
    )
}

fn cloud_candidate(payload: &Value, current: &str, id: &str, pk: &str) -> Option<String> {
    let entry = payload.get("hosts")?.get(id)?;
    let url = entry["relay_url"].as_str()?;
    if payload["schema_version"] == 1
        && eligible(entry)
        && entry["host_id"] == id
        && entry["daemon_pubkey_b64"] == pk
        && payload["fleet_network"]["primary_relay_url"] == url
        && current != url
        && quick_tunnel_parts(current)?.1 == quick_tunnel_parts(url)?.1
    {
        Some(url.to_owned())
    } else {
        None
    }
}

fn local_candidate(home: &Path, current: &str) -> Option<String> {
    let state = state(home)?;
    if state["attach"] != true
        || state["host"] != std::fs::read_to_string(home.join(READY_FILE)).ok()?
    {
        return None;
    }
    let url = replacement(&state, current)?;
    (quick_tunnel_parts(&url)?.1 == token(home).ok()?).then_some(url)
}

async fn probe(next: &str, pk: &str) -> anyhow::Result<()> {
    let (host, token) = quick_tunnel_parts(next).context("not a Quick Tunnel")?;
    let mut response = super::connection::http_client_no_redirect()?
        .get(format!("https://{host}/v1/daemon/probe"))
        .query(&[("pubkey", pk)])
        .bearer_auth(token)
        .timeout(Duration::from_secs(6))
        .send()
        .await?;
    ensure!(response.status().as_u16() == 200, "relay rejected host");
    let mut body = Vec::new();
    while let Some(chunk) = response.chunk().await? {
        ensure!(body.len() + chunk.len() <= 128, "invalid probe response");
        body.extend_from_slice(&chunk);
    }
    ensure!(
        body == orbit_relay::RELAY_PROBE_OK_BODY.as_bytes(),
        "unexpected probe response"
    );
    Ok(())
}

async fn cloud_replacement(home: &Path, current: &str, id: &str, pk: &str) -> Option<String> {
    let cloud = Cloud::load(home)?;
    let (vault, _, _) = timeout(Duration::from_secs(15), cloud.fetch())
        .await
        .ok()?
        .ok()?;
    cloud_candidate(&vault, current, id, pk)
}

#[derive(Default)]
struct PairPublisher {
    identity: Option<(String, String)>,
    refresh: Option<Instant>,
}

impl PairPublisher {
    async fn announce(&mut self, runtime: &DaemonRuntime, current: &str, pk: &str) {
        if !relay_discovery::enabled() {
            return;
        }
        let Some(secret) = runtime.active_pairing_secret() else {
            return;
        };
        let tag = (
            sha256_hex_bytes(current.as_bytes()),
            sha256_hex_bytes(secret.as_bytes()),
        );
        if self.identity.as_ref() == Some(&tag)
            && self.refresh.is_some_and(|at| Instant::now() < at)
        {
            return;
        }
        // A loopback hairpin alone is insufficient proof of public health.
        let ready = probe(current, pk).await.is_ok()
            && runtime.is_relay_connected()
            && runtime.relay_url.read().await.as_deref() == Some(current);
        let published = ready && relay_discovery::publish_pair(current, pk, &secret).await;
        self.identity = Some(tag);
        self.refresh = Some(Instant::now() + if published { REFRESH } else { MAX_DELAY });
    }
}

/// One cancellable loop per CLI daemon. A connected loopback hairpin may hide
/// a broken public route, so local supervisor changes are checked independently.
pub(crate) async fn maintain(runtime: Arc<DaemonRuntime>) {
    let mut publisher = PairPublisher::default();
    let mut retry = Instant::now();
    let mut delay = Duration::from_secs(15);
    loop {
        sleep(Duration::from_secs(15)).await;
        let current = runtime.relay_url.read().await.clone();
        let Some(current) = current.filter(|s| quick_tunnel_parts(s).is_some()) else {
            continue;
        };
        let home = &runtime.home_dir;
        let pk = &runtime.host_info.public_key_b64;
        let local = local_candidate(home, &current);
        let next = if let Some(next) = local {
            Some(next)
        } else if runtime.is_relay_connected() {
            publisher.announce(&runtime, &current, pk).await;
            retry = Instant::now();
            delay = Duration::from_secs(15);
            continue;
        } else if retry <= Instant::now() {
            retry = Instant::now() + delay;
            delay = (delay * 2).min(MAX_DELAY);
            let candidate = match relay_discovery::discover_successor(&current).await {
                Some(next) => Some(next),
                None => cloud_replacement(home, &current, &runtime.host_info.host_id, pk).await,
            };
            if runtime.is_relay_connected() {
                continue;
            }
            candidate
        } else {
            continue;
        };
        if let Some(next) = next
            && probe(&next, pk).await.is_ok()
            && runtime
                .replace_outbound_relay_if_current(&current, next)
                .await
                .is_ok()
        {
            delay = Duration::from_secs(15);
            retry = Instant::now() + delay;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const TOKEN: &str = "test_admission_token_123456";
    const OLD: &str = "old.trycloudflare.com";
    const NEW: &str = "new.trycloudflare.com";

    fn url(host: &str) -> String {
        format!("wss://{host}?ft={TOKEN}")
    }

    fn relay_home() -> tempfile::TempDir {
        let home = tempfile::tempdir().expect("home");
        RelayPersistedConfig {
            fleet_token: Some(TOKEN.into()),
            ..Default::default()
        }
        .save(home.path())
        .expect("relay");
        home
    }

    fn rotated() -> Value {
        json!({"fleet":sha256_hex_bytes(TOKEN.as_bytes()),"host":NEW,"previous":[OLD],"attach":true})
    }

    fn vault() -> Value {
        let old = url(OLD);
        json!({
            "schema_version":1,"revision":17,"updated_at_ms":100,"other":{"version":17},
            "fleet_network":{"primary_relay_url":old,"updated_at_ms":101,"relay_urls":[old,"wss://private.example"]},
            "hosts":{
                "A":{"host_id":"A","daemon_pubkey_b64":"public","relay_url":old,"updated_at_ms":102,"route_mode":"auto","unknown":"keep"},
                "B":{"relay_url":old,"deleted_at_ms":20},
                "C":{"relay_url":old,"route_mode":"direct_only"},
                "D":{"relay_url":old,"route_mode":"ssh_tunnel"},
                "E":{"relay_url":url("custom.trycloudflare.com")},
                "F":{"relay_url":"ssh+relay://my-host"},
                "G":{"relay_url":format!("wss://{OLD}?ft=other_admission_token")},
                "H":{"relay_url":old,"route_mode":"relay_only"}
            }
        })
    }

    #[test]
    fn recovery_only_rotates_exact_predecessors_without_touching_user_overrides() {
        let mut v = vault();
        let before = v.clone();
        rotate(&mut v, &rotated(), 10).expect("rotate");
        assert_eq!(
            v["fleet_network"]["relay_urls"],
            json!([url(NEW), "wss://private.example"])
        );
        assert_eq!(v["hosts"]["A"]["updated_at_ms"], 103);
        assert_eq!(v["hosts"]["A"]["unknown"], "keep");
        assert_eq!(v["hosts"]["H"]["relay_url"], url(NEW));
        for id in ["B", "C", "D", "E", "F", "G"] {
            assert_eq!(v["hosts"][id], before["hosts"][id]);
        }
        assert_eq!(v["other"], before["other"]);
        let after = v.clone();
        assert!(rotate(&mut v, &rotated(), 300).is_none());
        assert_eq!(v, after);
        for primary in [
            Value::Null,
            json!("wss://new.example"),
            json!(url("custom.trycloudflare.com")),
        ] {
            let mut cleared = before.clone();
            cleared["fleet_network"]["primary_relay_url"] = primary;
            let original = cleared.clone();
            assert!(rotate(&mut cleared, &rotated(), 300).is_none());
            assert_eq!(cleared, original);
        }
    }

    #[test]
    fn recovery_matches_current_identity_mode_token_and_primary() {
        let mut v = vault();
        rotate(&mut v, &rotated(), 500).expect("rotate");
        let candidate = |v: &Value| cloud_candidate(v, &url(OLD), "A", "public");
        assert_eq!(candidate(&v), Some(url(NEW)));
        assert!(cloud_candidate(&v, &url(OLD), "A", "wrong").is_none());
        assert!(cloud_candidate(&v, &url(OLD), "other", "public").is_none());
        assert!(
            cloud_candidate(
                &v,
                &url(OLD).replace(TOKEN, "different_fleet_secret"),
                "A",
                "public"
            )
            .is_none()
        );
        for (field, value) in [
            ("route_mode", json!("direct_only")),
            ("route_mode", json!("ssh_tunnel")),
            ("deleted_at_ms", json!(10)),
            ("host_id", json!("B")),
            ("relay_url", json!(url("custom.trycloudflare.com"))),
        ] {
            let mut changed = v.clone();
            changed["hosts"]["A"][field] = value;
            assert!(candidate(&changed).is_none());
        }
        v["fleet_network"]["primary_relay_url"] = Value::Null;
        assert!(candidate(&v).is_none());
    }

    #[test]
    fn recovery_state_is_bounded_token_free_and_respects_opt_out() {
        let tmp = relay_home();
        let home = tmp.path();
        DaemonPersistedConfig::update(home, |c| c.relay_url = Some(url(OLD))).expect("legacy");
        record(home, NEW, true).expect("record");
        assert_eq!(local_candidate(home, &url(OLD)), Some(url(NEW)));
        record(home, NEW, false).expect("detach");
        assert!(local_candidate(home, &url(OLD)).is_none());
        for n in 0..100 {
            record(home, &format!("t{n}.trycloudflare.com"), true).expect("rotate");
        }
        let s = state(home).expect("read");
        assert_eq!(
            s["previous"].as_array().expect("previous").len(),
            MAX_HISTORY
        );
        assert!(!s.to_string().contains(TOKEN));
        assert!(local_candidate(home, &url(OLD)).is_none());
        let last = url("t98.trycloudflare.com");
        assert_eq!(
            local_candidate(home, &last),
            Some(url("t99.trycloudflare.com"))
        );
        std::fs::remove_file(home.join(READY_FILE)).expect("stop");
        assert!(local_candidate(home, &last).is_none());
    }

    #[tokio::test]
    async fn recovery_cannot_overwrite_newer_live_or_persisted_choices() {
        let tmp = tempfile::tempdir().expect("home");
        let home = tmp.path();
        let rt = DaemonRuntime::bootstrap(home).await.expect("bootstrap");
        let a = "ws://127.0.0.1:1";
        let b = "ws://127.0.0.1:2";
        rt.set_outbound_relay(Some(a.into()), true)
            .await
            .expect("install");
        DaemonPersistedConfig::update(home, |cfg| cfg.relay_url = None).expect("user clear");
        rt.replace_outbound_relay_if_current(a, b.into())
            .await
            .expect("stale");
        assert!(DaemonPersistedConfig::load(home).relay_url.is_none());
        assert_eq!(rt.relay_url.read().await.as_deref(), Some(a));
        rt.set_outbound_relay(None, true).await.expect("stop");
        rt.replace_outbound_relay_if_current(a, b.into())
            .await
            .expect("stale");
        assert!(rt.relay_url.read().await.is_none());
    }
}
