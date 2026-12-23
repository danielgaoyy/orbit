//! Own exactly one Quick Tunnel child per Orbit home. A live process may have
//! lost its edge registration permanently, so exit status alone isn't health.
use super::relay_recovery::{self, valid_host};
use anyhow::{Context, ensure};
use std::path::Path;
use std::process::Stdio;
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncReadExt, BufReader};
use tokio::process::Command;
use tokio::time::{Instant, sleep};

const LOCK_FILE: &str = "orbit-quick-tunnel.lock";
const INTERVAL: Duration = Duration::from_secs(15);
const DNS_GRACE: Duration = Duration::from_secs(6);
const MAX_BACKOFF: Duration = Duration::from_secs(300);
const MAX_LINE: u64 = 4096;
const MAX_BODY: usize = 1024;
pub(super) const READY_FILE: &str = "quick-tunnel.ready";
pub(super) const PID_FILE: &str = "orbit-quick-tunnel.pid";

struct SupervisorLock(std::fs::File);

impl SupervisorLock {
    fn acquire(home: &Path) -> anyhow::Result<Self> {
        let lock = std::fs::OpenOptions::new()
            .create(true)
            .truncate(false)
            .write(true)
            .open(home.join(LOCK_FILE))?;
        lock.try_lock().context("Quick Tunnel already supervised")?;
        Ok(Self(lock))
    }
}

impl Drop for SupervisorLock {
    fn drop(&mut self) {
        // A concurrent fork can briefly retain a duplicate descriptor until
        // exec. Release ownership now, independently of that descriptor.
        let _ = self.0.unlock();
    }
}

#[derive(Default)]
struct Health {
    failures: u8,
    lost: bool,
}

impl Health {
    // Local relay outages, isolated DNS failures and transient uplink loss
    // must never rotate an otherwise functioning fleet's public address.
    fn restart(&mut self, origin: bool, edge: bool, public: bool, expired: bool) -> bool {
        if !origin || public {
            self.failures = 0;
            self.lost = false;
        } else if !edge || expired {
            self.failures = self.failures.saturating_add(1);
        } else {
            self.failures = 0;
        }
        self.failures >= 3 && (self.lost || expired)
    }
}

async fn small_json(response: reqwest::Response) -> Option<serde_json::Value> {
    let mut response = response;
    let mut body = Vec::new();
    while let Some(chunk) = response.chunk().await.ok()? {
        if chunk.len() > MAX_BODY - body.len() {
            return None;
        }
        body.extend_from_slice(&chunk);
    }
    serde_json::from_slice(&body).ok()
}

async fn instance(http: &reqwest::Client, url: &str) -> (Option<String>, bool) {
    let Ok(resp) = http.get(url).send().await else {
        return (None, false);
    };
    let expired = resp.status().as_u16() == 530;
    let tag = resp
        .status()
        .is_success()
        .then(|| resp.headers().get("x-orbit-instance"))
        .flatten()
        .and_then(|v| v.to_str().ok())
        .filter(|s| s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit()))
        .map(str::to_owned);
    (tag, expired)
}

// Do not send loopback traffic through an HTTP proxy. For the public
// name, retry via the explicitly configured HTTPS proxy after a DNS miss.
async fn public_instance(http: &reqwest::Client, url: &str) -> (Option<String>, bool) {
    let direct = instance(http, url).await;
    if direct.0.is_some() || direct.1 {
        return direct;
    }
    static PROXY: std::sync::OnceLock<Option<reqwest::Client>> = std::sync::OnceLock::new();
    let proxy = PROXY.get_or_init(|| {
        let raw = std::env::var("HTTPS_PROXY")
            .or_else(|_| std::env::var("https_proxy"))
            .ok()?;
        let proxy = reqwest::Proxy::https(raw)
            .ok()?
            .no_proxy(reqwest::NoProxy::from_env());
        reqwest::Client::builder()
            .proxy(proxy)
            .redirect(reqwest::redirect::Policy::none())
            .timeout(Duration::from_secs(5))
            .pool_idle_timeout(Duration::from_secs(25))
            .build()
            .ok()
    });
    if let Some(client) = proxy {
        instance(client, url).await
    } else {
        direct
    }
}

/// Independent from loopback liveness. A stale readiness file after a hard
/// shutdown must never be sufficient to claim that a public route works.
pub(super) async fn public_status(home: &Path, listen: std::net::SocketAddr) -> Option<bool> {
    if !listen.ip().is_loopback() {
        return None;
    }
    let lock = std::fs::OpenOptions::new()
        .write(true)
        .open(home.join(LOCK_FILE))
        .ok()?;
    match lock.try_lock() {
        Ok(()) => {
            let _ = lock.unlock();
            return None;
        }
        Err(std::fs::TryLockError::WouldBlock) => {}
        Err(std::fs::TryLockError::Error(_)) => return None,
    }
    let Ok(host) = std::fs::read_to_string(home.join(READY_FILE)) else {
        return Some(false);
    };
    if !valid_host(&host) {
        return Some(false);
    }
    let http = super::connection::loopback_http_client().ok()?;
    let result = tokio::time::timeout(Duration::from_secs(7), async {
        let (local, _) = instance(http, &format!("http://{listen}/healthz")).await;
        if local.is_none() {
            return false;
        }
        let (remote, _) = public_instance(http, &format!("https://{host}/healthz")).await;
        local == remote
    })
    .await;
    Some(matches!(result, Ok(true)))
}

async fn metrics(http: &reqwest::Client, base: &str) -> (Option<String>, bool) {
    let ready = match http.get(format!("{base}/ready")).send().await {
        Ok(resp) if resp.status().is_success() => small_json(resp)
            .await
            .and_then(|v| v["readyConnections"].as_u64())
            .is_some_and(|n| n > 0),
        _ => false,
    };
    let host = match http.get(format!("{base}/quicktunnel")).send().await {
        Ok(resp) if resp.status().is_success() => small_json(resp).await.and_then(|v| {
            v["hostname"]
                .as_str()
                .filter(|h| valid_host(h))
                .map(str::to_owned)
        }),
        _ => None,
    };
    (host, ready)
}

async fn drain_logs(stderr: impl AsyncRead + Unpin, lost: tokio::sync::watch::Sender<bool>) {
    let mut reader = BufReader::new(stderr);
    let mut buf = Vec::new();
    loop {
        buf.clear();
        match (&mut reader)
            .take(MAX_LINE)
            .read_until(b'\n', &mut buf)
            .await
        {
            Ok(0) | Err(_) => break,
            _ => {
                if String::from_utf8_lossy(&buf).contains("Unauthorized: Tunnel not found") {
                    lost.send_replace(true);
                }
            }
        }
    }
    // A closed log stream isn't evidence of a failed edge connection.
    std::future::pending::<()>().await;
}

async fn monitor(
    home: &Path,
    port: u16,
    base: &str,
    http: &reqwest::Client,
    mut lost: tokio::sync::watch::Receiver<bool>,
    attach: bool,
) -> anyhow::Result<()> {
    let mut health = Health::default();
    let mut advertised = None;
    let started = Instant::now();
    let mut next_publish = started;
    let mut next_directory = started;
    let mut directory_delay = Duration::from_secs(15);
    let mut publish_delay = Duration::from_secs(15);
    loop {
        let (host, edge) = metrics(http, base).await;
        let (local, _) = instance(http, &format!("http://127.0.0.1:{port}/healthz")).await;
        let (remote, expired) = if let Some(h) = host.as_deref()
            && started.elapsed() >= DNS_GRACE
        {
            public_instance(http, &format!("https://{h}/healthz")).await
        } else {
            (None, false)
        };
        let same = local.is_some() && remote == local;
        if lost.has_changed().unwrap_or(false) && *lost.borrow_and_update() {
            health.lost = true;
        }
        if health.restart(local.is_some(), edge, same, expired)
            && (health.lost || advertised.is_some() || started.elapsed() >= Duration::from_secs(60))
        {
            anyhow::bail!("Quick Tunnel registration expired");
        }
        if let Some(host) = host.filter(|_| same && edge) {
            if advertised.as_ref() != Some(&host) {
                relay_recovery::record(home, &host, attach)?;
                advertised = Some(host);
                next_publish = Instant::now();
                next_directory = Instant::now();
            }
            if Instant::now() >= next_directory {
                if relay_recovery::publish_predecessors(home).await {
                    next_directory = Instant::now() + relay_recovery::REFRESH;
                    directory_delay = Duration::from_secs(15);
                } else {
                    next_directory = Instant::now() + directory_delay;
                    directory_delay = (directory_delay * 2).min(MAX_BACKOFF);
                }
            }
            if Instant::now() >= next_publish {
                let published = relay_recovery::publish(home).await;
                publish_delay = if published {
                    Duration::from_secs(900)
                } else {
                    (publish_delay * 2).min(MAX_BACKOFF)
                };
                next_publish = Instant::now() + publish_delay;
            }
        }
        // No diagnostic line is guaranteed across cloudflared versions.
        // Only recycle a persistently unregistered connector when the edge
        // API is independently reachable. Never restart on DNS alone.
        if health.failures >= 8
            && !edge
            && started.elapsed() >= Duration::from_secs(120)
            && http
                .get("https://api.trycloudflare.com/")
                .send()
                .await
                .is_ok_and(|r| !r.status().is_server_error())
        {
            anyhow::bail!("Quick Tunnel lost all edge connections");
        }
        sleep(
            if advertised.is_none() && started.elapsed() < Duration::from_secs(90) {
                Duration::from_secs(2)
            } else {
                INTERVAL
            },
        )
        .await;
    }
}

pub(super) async fn run(home: &Path, bin: &Path, port: u16, attach: bool) -> anyhow::Result<()> {
    let _owner = SupervisorLock::acquire(home)?;
    let http = reqwest::Client::builder()
        .redirect(reqwest::redirect::Policy::none())
        .no_proxy()
        .timeout(Duration::from_secs(5))
        .pool_max_idle_per_host(1)
        .pool_idle_timeout(Duration::from_secs(25))
        .build()?;
    let mut delay = Duration::from_secs(3);
    let shutdown = orbit_daemon::wait_daemon_shutdown_signal();
    tokio::pin!(shutdown);
    loop {
        let cfg = orbit_relay::RelayPersistedConfig::load_strict(home)?
            .context("missing relay config")?;
        ensure!(
            cfg.listen_addr == std::net::SocketAddr::from(([127, 0, 0, 1], port))
                && cfg
                    .fleet_token
                    .as_deref()
                    .is_some_and(relay_recovery::valid_token),
            "Quick Tunnel requires an authenticated loopback relay"
        );
        let _ = std::fs::remove_file(home.join(READY_FILE));
        let addr = std::net::TcpListener::bind("127.0.0.1:0")?.local_addr()?;
        let mut child = Command::new(bin)
            .args([
                "tunnel",
                "--no-autoupdate",
                "--metrics",
                &addr.to_string(),
                "--url",
                &format!("http://127.0.0.1:{port}"),
            ])
            .env_remove("TUNNEL_TOKEN")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .kill_on_drop(true)
            .spawn()?;
        let stderr = child.stderr.take().context("missing cloudflared stderr")?;
        let (tx, rx) = tokio::sync::watch::channel(false);
        let start = Instant::now();
        let metrics_base = format!("http://{addr}");
        let stop = tokio::select! {
            ()=&mut shutdown=>true,
            result=child.wait()=>{result?;false},
            ()=drain_logs(stderr,tx)=>false,
            result=monitor(home,port,&metrics_base,&http,rx,attach)=>{
                if let Err(e)=result {tracing::warn!("Tunnel monitor: {e}");} false
            }
        };
        let _ = std::fs::remove_file(home.join(READY_FILE));
        if child.try_wait()?.is_none() {
            child.kill().await?;
        }
        if stop {
            return Ok(());
        }
        if start.elapsed() > MAX_BACKOFF {
            delay = Duration::from_secs(3);
        }
        tracing::warn!(retry_seconds = delay.as_secs(), "Restarting Quick Tunnel");
        tokio::select! {()=&mut shutdown=>return Ok(()),()=sleep(delay)=>{}}
        delay = (delay * 2).min(MAX_BACKOFF);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::{Json, Router, routing::get};
    use serde_json::json;

    #[test]
    fn quick_tunnel_requires_correlated_failures_and_resets_on_recovery() {
        let mut h = Health::default();
        for _ in 0..1000 {
            assert!(!h.restart(true, true, false, false)); // DNS failure alone
            assert!(!h.restart(false, false, false, true)); // relay is down
        }
        for _ in 0..2 {
            assert!(!h.restart(true, false, false, true));
        }
        assert!(!h.restart(true, true, true, false));
        assert!(!h.restart(true, false, false, true));
        assert!(!h.restart(true, false, false, true));
        assert!(h.restart(true, false, false, true));
        assert!(!h.restart(true, true, true, false));
        h.lost = true;
        for _ in 0..2 {
            assert!(!h.restart(true, false, false, false));
        }
        assert!(h.restart(true, false, false, false));
        assert!(!h.restart(true, true, true, false));
        for _ in 0..1000 {
            assert!(!h.restart(true, false, false, false));
        }
        assert_eq!(h.failures, u8::MAX);
        assert!(!h.lost);
    }

    #[test]
    fn quick_tunnel_rejects_untrusted_hosts_and_ambiguous_tokens() {
        use orbit_relay_transport::quick_tunnel_parts;
        for invalid in [
            "bad.trycloudflare.com.attacker.test",
            "nested.bad.trycloudflare.com",
            "a@b.trycloudflare.com",
            "bad-.trycloudflare.com",
            "-bad.trycloudflare.com",
            "a.trycloudflare.com:443",
            "a.trycloudflare.com/path",
            "a?.trycloudflare.com",
        ] {
            assert!(!valid_host(invalid));
        }
        let url = "wss://abc-123.trycloudflare.com?ft=sample_fleet_secret";
        assert!(quick_tunnel_parts(url).is_some());
        for x in [
            url.replace("wss:", "ws:"),
            url.replace("sample_fleet_secret", "short"),
            format!("{url}&ft=duplicate"),
            format!("{url}#anchor"),
        ] {
            assert!(quick_tunnel_parts(&x).is_none());
        }
    }

    #[tokio::test]
    async fn quick_tunnel_drains_bounded_logs_and_detects_registration_loss() {
        let (tx, mut rx) = tokio::sync::watch::channel(false);
        let mut line = vec![b'x'; 1024 * 1024];
        line.extend_from_slice(b"\nUnauthorized: Tunnel not found\n");
        tokio::select! {
            ()=drain_logs(line.as_slice(),tx)=>panic!("premature exit"),
            result=rx.changed()=>result.expect("notification"),
            ()=tokio::time::sleep(Duration::from_secs(3))=>panic!("missing diagnostic"),
        };
        assert!(*rx.borrow_and_update());
    }

    #[tokio::test]
    async fn quick_tunnel_status_distinguishes_off_recovering_and_stale() {
        let home = tempfile::tempdir().expect("home");
        let path = home.path();
        let listen = std::net::SocketAddr::from(([127, 0, 0, 1], 7878));
        assert_eq!(public_status(path, listen).await, None);
        let owner = SupervisorLock::acquire(path).expect("owner");
        assert!(SupervisorLock::acquire(path).is_err());
        #[cfg(unix)]
        let _duplicate = owner.0.try_clone().expect("concurrent fork");
        assert_eq!(public_status(path, listen).await, Some(false));
        std::fs::write(path.join(READY_FILE), "stale.trycloudflare.com").expect("ready");
        drop(owner);
        assert_eq!(public_status(path, listen).await, None);
        let _next = SupervisorLock::acquire(path).expect("next supervisor");
    }

    #[tokio::test]
    async fn quick_tunnel_checks_metrics_and_rejects_oversized_responses() {
        let app = Router::new()
            .route(
                "/ready",
                get(|| async { Json(json!({"readyConnections":1})) }),
            )
            .route(
                "/quicktunnel",
                get(|| async { Json(json!({"hostname":"good.trycloudflare.com"})) }),
            )
            .route(
                "/bad/ready",
                get(|| async { Json(json!({"readyConnections":0})) }),
            )
            .route(
                "/bad/quicktunnel",
                get(|| async {
                    Json(json!({"hostname":"bad.trycloudflare.com","data":"x".repeat(MAX_BODY)}))
                }),
            )
            .route(
                "/healthz",
                get(|| async { ([("x-orbit-instance", "b".repeat(64))], "ok") }),
            )
            .route(
                "/expired",
                get(|| async { axum::http::StatusCode::from_u16(530).expect("status") }),
            );
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("listen");
        let base = format!("http://{}", listener.local_addr().expect("address"));
        let server = tokio::spawn(async move { axum::serve(listener, app).await });
        let http = reqwest::Client::builder()
            .no_proxy()
            .build()
            .expect("client");
        assert_eq!(
            metrics(&http, &base).await,
            (Some("good.trycloudflare.com".into()), true)
        );
        assert_eq!(metrics(&http, &format!("{base}/bad")).await, (None, false));
        assert_eq!(
            instance(&http, &format!("{base}/healthz")).await,
            (Some("b".repeat(64)), false)
        );
        assert_eq!(
            instance(&http, &format!("{base}/expired")).await,
            (None, true)
        );
        server.abort();
    }
}
