//! Account-independent discovery for previously paired Quick Tunnel hosts.
//! Hints are untrusted until the normal end-to-end handshake has completed.
use crate::cloud_sync::{now_unix_ms, resolve_cloud_sync_server_url};
use crate::{HostRouteMode, SavedHostProfile};
use orbit_crypto::route::{RouteKey, SealedRoute};
use orbit_relay_transport::{is_quick_tunnel_host, quick_tunnel_parts};
use std::collections::HashMap;
use std::sync::{Arc, LazyLock, Mutex, OnceLock};
use std::time::{Duration, Instant};
use tokio::sync::OnceCell;

const MAX_BODY: usize = 384;
const MAX_SLOTS: usize = 128;
const RETRY: Duration = Duration::from_secs(30);

struct Lookup {
    at: Instant,
    result: OnceCell<Option<String>>,
}

static LOOKUPS: LazyLock<Mutex<HashMap<String, Arc<Lookup>>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
static PERMITS: tokio::sync::Semaphore = tokio::sync::Semaphore::const_new(6);

fn directory() -> Option<String> {
    let override_url = std::env::var("ORBIT_RELAY_DIRECTORY_URL").ok();
    if override_url.as_deref() == Some("off") {
        return None;
    }
    let base = resolve_cloud_sync_server_url(override_url.as_deref(), None).ok()?;
    let url = reqwest::Url::parse(&base).ok()?;
    if url.query().is_some() || url.fragment().is_some() {
        return None;
    }
    Some(format!("{base}/v1/relay-routes"))
}

pub fn enabled() -> bool {
    directory().is_some()
}

fn client() -> Option<&'static reqwest::Client> {
    static HTTP: OnceLock<Option<reqwest::Client>> = OnceLock::new();
    HTTP.get_or_init(|| {
        reqwest::Client::builder()
            .user_agent(concat!("Orbit-RelayDiscovery/", env!("CARGO_PKG_VERSION")))
            .redirect(reqwest::redirect::Policy::none())
            .timeout(Duration::from_secs(4))
            .pool_max_idle_per_host(2)
            .pool_idle_timeout(Duration::from_secs(30))
            .build()
            .ok()
    })
    .as_ref()
}

// The pairing slot survives many intermediate rotations, including a device
// that was asleep for the entire incident. Bind it to the existing fleet too.
fn pairing_key(pk: &str, secret: &str, token: &str) -> Option<RouteKey> {
    let pk = orbit_crypto::decode_key_32(pk).ok()?;
    let mut context = b"paired-host/v1\0".to_vec();
    context.extend_from_slice(&pk);
    context.extend_from_slice(orbit_crypto::sha256_hex_bytes(token.as_bytes()).as_bytes());
    RouteKey::new(secret, &context)
}

// A relay can serve multiple hosts, and the same fleet may have multiple
// relays. A relay is only allowed to redirect its own recorded predecessors.
fn previous_key(old: &str, token: &str) -> Option<RouteKey> {
    if !is_quick_tunnel_host(old) {
        return None;
    }
    RouteKey::new(token, format!("quick-tunnel/v1\0{old}").as_bytes())
}

async fn put(base: &str, key: &RouteKey, host: &str) -> Option<()> {
    if !is_quick_tunnel_host(host) {
        return None;
    }
    let body = key.seal(host, now_unix_ms())?;
    let response = client()?
        .put(format!("{base}/{}", key.slot()))
        .bearer_auth(key.write_capability())
        .json(&body)
        .send()
        .await
        .ok()?;
    (response.status() == reqwest::StatusCode::NO_CONTENT).then_some(())
}

pub async fn publish_pair(url: &str, pk: &str, secret: &str) -> bool {
    let Some((host, token)) = quick_tunnel_parts(url) else {
        return false;
    };
    let (Some(base), Some(key)) = (directory(), pairing_key(pk, secret, token)) else {
        return false;
    };
    put(&base, &key, host).await.is_some()
}

pub async fn publish_successor(old: &str, next: &str, token: &str) -> bool {
    if old == next {
        return false;
    }
    let (Some(base), Some(key)) = (directory(), previous_key(old, token)) else {
        return false;
    };
    put(&base, &key, next).await.is_some()
}

async fn get(base: &str, key: &RouteKey) -> Option<String> {
    let _permit = tokio::time::timeout(Duration::from_secs(1), PERMITS.acquire())
        .await
        .ok()?
        .ok()?;
    let mut response = client()?
        .get(format!("{base}/{}", key.slot()))
        .send()
        .await
        .ok()?;
    if response.status() != reqwest::StatusCode::OK {
        return None;
    }
    let mut buf = Vec::new();
    while let Some(chunk) = response.chunk().await.ok()? {
        if chunk.len() > MAX_BODY - buf.len() {
            return None;
        }
        buf.extend_from_slice(&chunk);
    }
    let record: SealedRoute = serde_json::from_slice(&buf).ok()?;
    key.open(&record, now_unix_ms())
        .filter(|h| is_quick_tunnel_host(h))
}

async fn lookup(base: &str, key: &RouteKey) -> Option<String> {
    let slot = format!("{base}/{}", key.slot());
    let entry = {
        let mut cache = LOOKUPS.lock().ok()?;
        cache.retain(|_, v| v.at.elapsed() < RETRY);
        if cache.len() >= MAX_SLOTS && !cache.contains_key(&slot) {
            return None;
        }
        Arc::clone(cache.entry(slot).or_insert_with(|| {
            Arc::new(Lookup {
                at: Instant::now(),
                result: OnceCell::new(),
            })
        }))
    };
    entry.result.get_or_init(|| get(base, key)).await.clone()
}

fn successor(old: &str, token: &str, host: String) -> Option<String> {
    (host != old && is_quick_tunnel_host(&host)).then(|| format!("wss://{host}?ft={token}"))
}

pub async fn discover_successor(current: &str) -> Option<String> {
    let (old, token) = quick_tunnel_parts(current)?;
    let key = previous_key(old, token)?;
    successor(old, token, lookup(&directory()?, &key).await?)
}

// The daemon and supervisor publish independently. During consecutive
// rotations one of them may still point to the previous, expired tunnel.
fn recovery_candidates(paired: Option<String>, rotated: Option<String>) -> Option<Vec<String>> {
    let mut candidates: Vec<_> = paired.into_iter().chain(rotated).collect();
    candidates.dedup();
    (!candidates.is_empty()).then_some(candidates)
}

pub(crate) async fn discover_paired(profile: &SavedHostProfile) -> Option<Vec<String>> {
    if !matches!(
        profile.route_mode,
        HostRouteMode::Auto | HostRouteMode::RelayOnly
    ) {
        return None;
    }
    let current = profile.relay_url.as_deref()?;
    let (old, token) = quick_tunnel_parts(current)?;
    let key = pairing_key(&profile.daemon_pubkey_b64, &profile.pairing_secret, token)?;
    let base = directory()?;
    // The predecessor slot also works before a remote daemon is upgraded.
    let (paired, rotated) = tokio::join!(lookup(&base, &key), discover_successor(current));
    recovery_candidates(paired.and_then(|h| successor(old, token, h)), rotated)
}

#[cfg(test)]
mod tests {
    use super::*;
    use orbit_crypto::generate_pairing_secret;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    const OLD: &str = "expired.trycloudflare.com";
    const NEW: &str = "verified.trycloudflare.com";

    #[test]
    fn paired_and_predecessor_slots_are_distinct_and_scoped() {
        let pk = generate_pairing_secret();
        let secret = generate_pairing_secret();
        let token = generate_pairing_secret();
        let paired = pairing_key(&pk, &secret, &token).expect("paired");
        let hint = paired.seal(NEW, 1).expect("seal");
        for other in [
            pairing_key(&generate_pairing_secret(), &secret, &token),
            pairing_key(&pk, &generate_pairing_secret(), &token),
            pairing_key(&pk, &secret, &generate_pairing_secret()),
            previous_key(OLD, &token),
        ] {
            let key = other.expect("key");
            assert_ne!(key.slot(), paired.slot());
            assert!(key.open(&hint, 2).is_none());
        }
        let first = previous_key(OLD, &token).expect("old");
        let second = previous_key(NEW, &token).expect("new");
        assert_ne!(first.slot(), second.slot());
        assert!(previous_key("elsewhere.invalid", &token).is_none());
        assert!(previous_key(OLD, "short_token").is_none());
        assert!(pairing_key(&pk, "", &token).is_none());
        assert!(successor(OLD, &token, OLD.to_owned()).is_none());
        assert!(successor(OLD, &token, "bad.trycloudflare.com.attacker.test".into()).is_none());
        assert_eq!(
            successor(OLD, &token, NEW.into()),
            Some(format!("wss://{NEW}?ft={token}"))
        );
    }

    #[test]
    fn consecutive_rotations_keep_both_distinct_hints_and_deduplicate_matches() {
        let first = || Some("previous".to_owned());
        let next = || Some("newest".to_owned());
        assert_eq!(
            recovery_candidates(first(), next()),
            Some(vec!["previous".into(), "newest".into()])
        );
        assert_eq!(
            recovery_candidates(next(), next()),
            Some(vec!["newest".into()])
        );
        assert_eq!(
            recovery_candidates(None, next()),
            Some(vec!["newest".into()])
        );
        assert_eq!(
            recovery_candidates(first(), None),
            Some(vec!["previous".into()])
        );
        assert_eq!(recovery_candidates(None, None), None);
    }

    async fn serve_once(
        key: &RouteKey,
        status: &str,
        body: &str,
    ) -> (String, tokio::task::JoinHandle<String>) {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("test server");
        let base = format!(
            "http://{}/v1/relay-routes",
            listener.local_addr().expect("address")
        );
        let response = format!(
            "HTTP/1.1 {status}\r\nConnection: close\r\nContent-Length: {}\r\n\r\n{body}",
            body.len()
        );
        let expected = format!("GET /v1/relay-routes/{} HTTP/1.1", key.slot());
        let task = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.expect("read");
            let mut data = [0u8; 2048];
            let n = stream.read(&mut data).await.expect("request");
            let req = String::from_utf8_lossy(&data[..n]).to_string();
            assert!(req.starts_with(&expected));
            stream
                .write_all(response.as_bytes())
                .await
                .expect("response");
            req
        });
        (base, task)
    }

    #[tokio::test]
    async fn concurrent_reads_are_coalesced_and_fail_closed() {
        let token = generate_pairing_secret();
        let key = previous_key(OLD, &token).expect("slot");
        let record = |host| {
            serde_json::to_string(&key.seal(host, now_unix_ms()).expect("seal")).expect("encode")
        };
        let (base, task) = serve_once(&key, "200 OK", &record(NEW)).await;
        let (a, b) = tokio::join!(lookup(&base, &key), lookup(&base, &key));
        assert_eq!(a.as_deref(), Some(NEW));
        assert_eq!(b, a);
        assert_eq!(lookup(&base, &key).await, a);
        let request = task.await.expect("server");
        for private in [&token, OLD, NEW, key.write_capability(), "Authorization:"] {
            assert!(!request.contains(private));
        }
        for (status, body) in [
            ("200 OK", "x".repeat(MAX_BODY + 1)),
            ("200 OK", record("untrusted.invalid")),
            ("200 OK", "{}".to_owned()),
            ("404 Not Found", record(NEW)),
            ("302 Found", record(NEW)),
        ] {
            let (base, task) = serve_once(&key, status, &body).await;
            assert!(get(&base, &key).await.is_none());
            task.await.expect("server");
        }
    }
}
