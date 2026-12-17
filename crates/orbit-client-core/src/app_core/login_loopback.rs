//! Automatic client-side loopback OAuth callback relay for remote hosts.
//!
//! When a user authenticates a provider on a remote Orbit host (such as Hermes `google-ai-ultra`,
//! `openrouter` OAuth, `openai-codex` browser flow, or Claude Code) whose OAuth flow binds an
//! RFC 8252 loopback HTTP listener (`http://127.0.0.1:<port><path>` or
//! `http://localhost:<port><path>`) on the remote host, the local browser cannot reach the remote
//! host's loopback interface directly and would otherwise hit `ERR_CONNECTION_REFUSED`.
//!
//! For native clients running `OrbitAppCore`, this module synchronously binds a short-lived local
//! loopback-only listener on the matching port before the UI opens the browser, captures the
//! redirect GET request, forwards the canonical callback URL over Orbit's encrypted Noise session
//! via `SubmitAccountSlotLoginCode`, and returns a clean completion HTML page to the browser.
//!
//! Security & Privacy Invariants:
//! - Binds strictly to literal loopback (`127.0.0.1` and, for `localhost`, best-effort `::1`)
//!   with unprivileged ports (`>= 1024`) only.
//! - Only activates for remote hosts (`!state.is_local`) and HTTPS `auth_url`s carrying an
//!   explicit loopback `redirect_uri` or `callback_url`.
//! - Never logs OAuth codes, states, query strings, or tokens, and never reflects query parameters
//!   into HTML responses (zero reflected XSS, strict CSP `default-src 'none'`).
//! - Bounded request header reads (`16 KiB`), bounded concurrent connections (`16`), bounded
//!   relays per host (`4`), and RAII abort-on-drop cleanup on completion, cancel, or disconnect.

use std::net::{Ipv4Addr, Ipv6Addr};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use orbit_protocol::{AccountLoginSession, AccountLoginSessionStatus, ProviderKind};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{Semaphore, watch};

use super::state::HostMemoryState;
use super::{OrbitAppCore, unix_ms_now};

const LOGIN_LOOPBACK_TIMEOUT: Duration = Duration::from_secs(600);
const LOGIN_LOOPBACK_CONN_READ_TIMEOUT: Duration = Duration::from_secs(15);
const MAX_LOGIN_LOOPBACK_REQUEST_BYTES: usize = 16 * 1024;
const MAX_LOGIN_LOOPBACK_CONCURRENT_CONNS: usize = 16;
const MAX_LOGIN_LOOPBACK_RELAYS_PER_HOST: usize = 4;

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct LoginLoopbackTarget {
    pub(super) bind_ipv6_too: bool,
    pub(super) port: u16,
    pub(super) path: String,
}

pub(super) struct AbortLoginRelayOnDrop(tokio::task::JoinHandle<()>);

impl AbortLoginRelayOnDrop {
    pub(super) fn is_finished(&self) -> bool {
        self.0.is_finished()
    }
}

impl Drop for AbortLoginRelayOnDrop {
    fn drop(&mut self) {
        self.0.abort();
    }
}

pub(super) struct ActiveLoginLoopbackRelay {
    pub(super) session_gen: u64,
    pub(super) created_at_ms: u64,
    pub(super) relayed: Arc<AtomicBool>,
    pub(super) task: AbortLoginRelayOnDrop,
}

/// Extract an RFC 8252 loopback HTTP callback target from an HTTPS OAuth authorize URL.
pub(super) fn extract_login_loopback_target(auth_url: &str) -> Option<LoginLoopbackTarget> {
    let parsed = reqwest::Url::parse(auth_url.trim()).ok()?;
    if parsed.scheme() != "https" {
        return None;
    }
    for (key, value) in parsed.query_pairs() {
        if !matches!(key.as_ref(), "redirect_uri" | "callback_url") {
            continue;
        }
        let Ok(callback) = reqwest::Url::parse(value.as_ref().trim()) else {
            continue;
        };
        if callback.scheme() != "http" {
            continue;
        }
        let bind_ipv6_too = match callback.host_str() {
            Some("127.0.0.1") => false,
            Some("localhost") => true,
            _ => continue,
        };
        let Some(port) = callback.port() else {
            continue;
        };
        if port < 1024 {
            continue;
        }
        let path = callback.path();
        if path.is_empty() || !path.starts_with('/') {
            continue;
        }
        return Some(LoginLoopbackTarget {
            bind_ipv6_too,
            port,
            path: path.to_string(),
        });
    }
    None
}

/// Determine whether a remote login session supports daemon-side loopback callback relay via
/// `SubmitAccountSlotLoginCode`.
///
/// - `ProviderKind::Acp` (Hermes) has supported loopback callback relay since `v0.15.39`.
/// - `ProviderKind::ClaudeCode` signals daemon loopback relay support via `needs_code_input = true`
///   alongside a loopback `redirect_uri` (older daemons leave `needs_code_input = false` and write
///   `SubmitAccountSlotLoginCode` to stdin instead, so gating on `needs_code_input` preserves
///   backward compatibility).
pub(super) fn should_auto_relay_login_session(session: &AccountLoginSession) -> bool {
    if !matches!(
        session.status,
        AccountLoginSessionStatus::Starting | AccountLoginSessionStatus::WaitingForBrowser
    ) {
        return false;
    }
    match session.provider {
        ProviderKind::Acp => true,
        ProviderKind::ClaudeCode => session.needs_code_input,
        _ => false,
    }
}

fn bind_loopback_listeners(
    target: &LoginLoopbackTarget,
) -> std::io::Result<(std::net::TcpListener, Option<std::net::TcpListener>)> {
    let v4 = std::net::TcpListener::bind((Ipv4Addr::LOCALHOST, target.port))?;
    v4.set_nonblocking(true)?;
    let v6 = if target.bind_ipv6_too {
        match std::net::TcpListener::bind((Ipv6Addr::LOCALHOST, target.port)) {
            Ok(listener) => listener.set_nonblocking(true).ok().map(|()| listener),
            Err(_) => None,
        }
    } else {
        None
    };
    Ok((v4, v6))
}

impl OrbitAppCore {
    /// Synchronously reconcile the local loopback OAuth callback relay for an inbound
    /// `AccountLoginSession` while `self.hosts` is write-locked.
    ///
    /// Binding `std::net::TcpListener` synchronously guarantees the OS socket is already in
    /// `LISTEN` state before the UI receives `auth_url` and launches the system browser.
    pub(super) fn reconcile_login_loopback_relay_locked(
        self: &Arc<Self>,
        host_id: &str,
        state: &mut HostMemoryState,
        session: &mut AccountLoginSession,
    ) {
        if state.is_local {
            return;
        }
        if !matches!(
            session.status,
            AccountLoginSessionStatus::Starting | AccountLoginSessionStatus::WaitingForBrowser
        ) {
            state
                .active_login_loopback_relays
                .remove(&session.session_id);
            return;
        }

        if let Some(existing) = state.active_login_loopback_relays.get(&session.session_id)
            && existing.session_gen == state.session_gen
            && !existing.task.is_finished()
        {
            session.needs_code_input = false;
            if !existing.relayed.load(Ordering::Acquire) {
                session.detail = None;
            }
            return;
        }

        if !should_auto_relay_login_session(session) {
            return;
        }
        let Some(target) = session
            .auth_url
            .as_deref()
            .and_then(extract_login_loopback_target)
        else {
            return;
        };

        let (std_v4, std_v6) = match bind_loopback_listeners(&target) {
            Ok(bound) => bound,
            Err(err) => {
                tracing::debug!(
                    session_id = %session.session_id,
                    port = target.port,
                    "local OAuth loopback relay unavailable ({err}); keeping manual paste fallback"
                );
                return;
            }
        };

        if state.active_login_loopback_relays.len() >= MAX_LOGIN_LOOPBACK_RELAYS_PER_HOST
            && let Some(oldest_id) = state
                .active_login_loopback_relays
                .iter()
                .min_by_key(|(_, relay)| relay.created_at_ms)
                .map(|(id, _)| id.clone())
        {
            state.active_login_loopback_relays.remove(&oldest_id);
        }

        let relayed = Arc::new(AtomicBool::new(false));
        let core = Arc::clone(self);
        let host_id_owned = host_id.to_string();
        let session_id_owned = session.session_id.clone();
        let session_gen = state.session_gen;
        let relayed_bg = Arc::clone(&relayed);
        let handle = self.runtime.spawn(async move {
            run_login_loopback_relay(
                core,
                host_id_owned,
                session_id_owned,
                session_gen,
                target,
                std_v4,
                std_v6,
                relayed_bg,
            )
            .await;
        });

        state.active_login_loopback_relays.insert(
            session.session_id.clone(),
            ActiveLoginLoopbackRelay {
                session_gen,
                created_at_ms: unix_ms_now(),
                relayed,
                task: AbortLoginRelayOnDrop(handle),
            },
        );
        session.needs_code_input = false;
        session.detail = None;
    }

    /// Immediately stop and release any local loopback relay bound for `(host_id, session_id)`.
    pub(super) fn stop_login_loopback_relay(&self, host_id: &str, session_id: &str) {
        if let Ok(mut guard) = self.hosts.write()
            && let Some(state) = guard.get_mut(host_id)
        {
            state.active_login_loopback_relays.remove(session_id);
        }
    }
}

#[allow(clippy::too_many_arguments)]
async fn run_login_loopback_relay(
    core: Arc<OrbitAppCore>,
    host_id: String,
    session_id: String,
    session_gen: u64,
    target: LoginLoopbackTarget,
    std_v4: std::net::TcpListener,
    std_v6: Option<std::net::TcpListener>,
    relayed: Arc<AtomicBool>,
) {
    let Ok(v4) = TcpListener::from_std(std_v4) else {
        remove_relay_if_matching(&core, &host_id, &session_id, session_gen);
        return;
    };
    let v6 = std_v6.and_then(|l| TcpListener::from_std(l).ok());

    let (shutdown_tx, mut shutdown_rx) = watch::channel(false);
    let claimed = Arc::new(AtomicBool::new(false));
    let conn_sem = Arc::new(Semaphore::new(MAX_LOGIN_LOOPBACK_CONCURRENT_CONNS));
    let deadline = tokio::time::sleep(LOGIN_LOOPBACK_TIMEOUT);
    tokio::pin!(deadline);

    loop {
        let accepted = tokio::select! {
            biased;
            _ = shutdown_rx.changed() => {
                if *shutdown_rx.borrow() {
                    break;
                }
                continue;
            }
            _ = &mut deadline => {
                break;
            }
            res = v4.accept() => res,
            res = accept_optional_v6(v6.as_ref()) => res,
        };

        let Ok((stream, _peer)) = accepted else {
            continue;
        };

        let Ok(permit) = Arc::clone(&conn_sem).try_acquire_owned() else {
            let mut stream = stream;
            let _ = write_http_response(
                &mut stream,
                "503 Service Unavailable",
                "text/plain; charset=utf-8",
                "Busy",
            )
            .await;
            continue;
        };

        let core_c = Arc::clone(&core);
        let host_c = host_id.clone();
        let sid_c = session_id.clone();
        let target_c = target.clone();
        let claimed_c = Arc::clone(&claimed);
        let relayed_c = Arc::clone(&relayed);
        let shutdown_c = shutdown_tx.clone();
        tokio::spawn(async move {
            let _permit = permit;
            handle_loopback_connection(
                stream,
                core_c,
                host_c,
                sid_c,
                session_gen,
                target_c,
                claimed_c,
                relayed_c,
                shutdown_c,
            )
            .await;
        });
    }

    remove_relay_if_matching(&core, &host_id, &session_id, session_gen);
}

async fn accept_optional_v6(
    listener: Option<&TcpListener>,
) -> std::io::Result<(TcpStream, std::net::SocketAddr)> {
    match listener {
        Some(l) => l.accept().await,
        None => std::future::pending().await,
    }
}

fn remove_relay_if_matching(
    core: &OrbitAppCore,
    host_id: &str,
    session_id: &str,
    session_gen: u64,
) {
    if let Ok(mut guard) = core.hosts.write()
        && let Some(state) = guard.get_mut(host_id)
        && state
            .active_login_loopback_relays
            .get(session_id)
            .is_some_and(|r| r.session_gen == session_gen)
    {
        state.active_login_loopback_relays.remove(session_id);
    }
}

enum ParsedRequestTarget<'a> {
    Get { path: &'a str, query: &'a str },
    MethodNotAllowed,
    BadRequest,
}

fn parse_http_request_line(head: &str) -> ParsedRequestTarget<'_> {
    let Some(first_line) = head.lines().next() else {
        return ParsedRequestTarget::BadRequest;
    };
    let mut parts = first_line.trim_end_matches('\r').split(' ');
    let Some(method) = parts.next() else {
        return ParsedRequestTarget::BadRequest;
    };
    let Some(raw_target) = parts.next() else {
        return ParsedRequestTarget::BadRequest;
    };
    let Some(version) = parts.next() else {
        return ParsedRequestTarget::BadRequest;
    };
    if parts.next().is_some() || !version.starts_with("HTTP/") {
        return ParsedRequestTarget::BadRequest;
    }
    if method != "GET" {
        return ParsedRequestTarget::MethodNotAllowed;
    }
    if raw_target.is_empty()
        || !raw_target.starts_with('/')
        || raw_target.chars().any(char::is_control)
    {
        return ParsedRequestTarget::BadRequest;
    }
    let without_fragment = raw_target.split('#').next().unwrap_or(raw_target);
    let (path, query) = match without_fragment.split_once('?') {
        Some((p, q)) => (p, q),
        None => (without_fragment, ""),
    };
    ParsedRequestTarget::Get { path, query }
}

async fn read_http_request_head(stream: &mut TcpStream) -> Option<String> {
    let mut buf = Vec::with_capacity(1024);
    let mut chunk = [0u8; 1024];
    loop {
        if buf.len() >= MAX_LOGIN_LOOPBACK_REQUEST_BYTES {
            return None;
        }
        let n = match stream.read(&mut chunk).await {
            Ok(0) => break,
            Ok(n) => n,
            Err(_) => return None,
        };
        let remaining = MAX_LOGIN_LOOPBACK_REQUEST_BYTES.saturating_sub(buf.len());
        buf.extend_from_slice(&chunk[..n.min(remaining)]);
        if buf.windows(4).any(|w| w == b"\r\n\r\n") || buf.windows(2).any(|w| w == b"\n\n") {
            break;
        }
    }
    if buf.is_empty() {
        return None;
    }
    std::str::from_utf8(&buf).ok().map(ToOwned::to_owned)
}

#[allow(clippy::too_many_arguments)]
async fn handle_loopback_connection(
    mut stream: TcpStream,
    core: Arc<OrbitAppCore>,
    host_id: String,
    session_id: String,
    session_gen: u64,
    target: LoginLoopbackTarget,
    claimed: Arc<AtomicBool>,
    relayed: Arc<AtomicBool>,
    shutdown_tx: watch::Sender<bool>,
) {
    let head = match tokio::time::timeout(
        LOGIN_LOOPBACK_CONN_READ_TIMEOUT,
        read_http_request_head(&mut stream),
    )
    .await
    {
        Ok(Some(head)) => head,
        _ => return,
    };

    let query = match parse_http_request_line(&head) {
        ParsedRequestTarget::Get { path, query } => {
            if path != target.path {
                let _ = write_http_response(
                    &mut stream,
                    "404 Not Found",
                    "text/plain; charset=utf-8",
                    "Not found.",
                )
                .await;
                return;
            }
            if query.is_empty() {
                let _ = write_http_response(
                    &mut stream,
                    "400 Bad Request",
                    "text/plain; charset=utf-8",
                    "Missing OAuth callback parameters.",
                )
                .await;
                return;
            }
            query.to_string()
        }
        ParsedRequestTarget::MethodNotAllowed => {
            let _ = write_http_response(
                &mut stream,
                "405 Method Not Allowed",
                "text/plain; charset=utf-8",
                "Method not allowed.",
            )
            .await;
            return;
        }
        ParsedRequestTarget::BadRequest => {
            let _ = write_http_response(
                &mut stream,
                "400 Bad Request",
                "text/plain; charset=utf-8",
                "Invalid request.",
            )
            .await;
            return;
        }
    };

    if claimed
        .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
        .is_err()
    {
        let body = render_callback_html(
            CallbackPageState::Success,
            "Sign-in already received",
            "You can close this tab and return to Orbit.",
        );
        let _ = write_http_response(&mut stream, "200 OK", "text/html; charset=utf-8", &body).await;
        return;
    }

    let callback_url = format!("http://127.0.0.1:{}{}?{}", target.port, target.path, query);
    let has_oauth_error = reqwest::Url::parse(&callback_url).ok().is_some_and(|u| {
        u.query_pairs()
            .any(|(k, v)| k == "error" && !v.trim().is_empty())
    });

    match core
        .submit_account_slot_login_code_on_host(&host_id, &session_id, &callback_url)
        .await
    {
        Ok(_) => {
            relayed.store(true, Ordering::Release);
            let body = if has_oauth_error {
                render_callback_html(
                    CallbackPageState::Canceled,
                    "Authorization canceled",
                    "Sign-in was not completed. You can close this tab and return to Orbit.",
                )
            } else {
                render_callback_html(
                    CallbackPageState::Success,
                    "Sign-in received",
                    "Completing authorization on your remote host. You can close this tab and return to Orbit.",
                )
            };
            let _ =
                write_http_response(&mut stream, "200 OK", "text/html; charset=utf-8", &body).await;
            let _ = shutdown_tx.send(true);
            remove_relay_if_matching(&core, &host_id, &session_id, session_gen);
        }
        Err(err) => {
            tracing::warn!(
                session_id = %session_id,
                "failed to relay OAuth loopback callback to remote host: {err}"
            );
            claimed.store(false, Ordering::Release);
            let body = render_callback_html(
                CallbackPageState::Error,
                "Could not forward sign-in",
                "Orbit could not reach the remote host. Refresh this page to retry, or copy the full URL from your address bar and paste it into Orbit.",
            );
            let _ = write_http_response(
                &mut stream,
                "502 Bad Gateway",
                "text/html; charset=utf-8",
                &body,
            )
            .await;
        }
    }
}

#[derive(Clone, Copy)]
enum CallbackPageState {
    Success,
    Canceled,
    Error,
}

fn render_callback_html(state: CallbackPageState, heading: &str, detail: &str) -> String {
    let (accent, glyph) = match state {
        CallbackPageState::Success => (
            "#0f7b55",
            r#"<svg width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M20 6 9 17l-5-5"/></svg>"#,
        ),
        CallbackPageState::Canceled => (
            "#b45309",
            r#"<svg width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><circle cx="12" cy="12" r="9"/><path d="M12 8v5"/><path d="M12 16h.01"/></svg>"#,
        ),
        CallbackPageState::Error => (
            "#c8283b",
            r#"<svg width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="m18 6-12 12"/><path d="m6 6 12 12"/></svg>"#,
        ),
    };
    format!(
        r#"<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="referrer" content="no-referrer">
<title>Orbit · {heading}</title>
<style>
:root{{color-scheme:light dark;--bg:#fcfcfe;--card:#ffffff;--border:#e4e6ee;--ink:#14161d;--muted:#5a6072}}
@media(prefers-color-scheme:dark){{:root{{--bg:#121318;--card:#1b1d25;--border:#2b2e3a;--ink:#f1f2f7;--muted:#a2a7ba}}}}
*{{box-sizing:border-box}}
body{{margin:0;min-height:100vh;display:grid;place-items:center;padding:24px;background:var(--bg);color:var(--ink);font:14px/1.55 -apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,sans-serif}}
main{{width:100%;max-width:420px;padding:24px;border-radius:14px;background:var(--card);border:1px solid var(--border);display:flex;flex-direction:column;gap:12px}}
.badge{{width:36px;height:36px;border-radius:10px;display:grid;place-items:center;color:{accent};background:color-mix(in srgb,{accent} 14%,transparent)}}
h1{{margin:0;font-size:17px;font-weight:600;letter-spacing:-.01em}}
p{{margin:0;font-size:13px;color:var(--muted)}}
</style>
</head>
<body>
<main>
<div class="badge">{glyph}</div>
<h1>{heading}</h1>
<p>{detail}</p>
</main>
</body>
</html>"#
    )
}

async fn write_http_response(
    stream: &mut TcpStream,
    status: &str,
    content_type: &str,
    body: &str,
) -> std::io::Result<()> {
    let header = format!(
        "HTTP/1.1 {status}\r\n\
         Content-Type: {content_type}\r\n\
         Content-Length: {}\r\n\
         Cache-Control: no-store\r\n\
         Referrer-Policy: no-referrer\r\n\
         X-Content-Type-Options: nosniff\r\n\
         Content-Security-Policy: default-src 'none'; style-src 'unsafe-inline'\r\n\
         Connection: close\r\n\
         \r\n",
        body.len()
    );
    stream.write_all(header.as_bytes()).await?;
    stream.write_all(body.as_bytes()).await?;
    stream.flush().await?;
    let _ = stream.shutdown().await;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn extracts_loopback_targets_only_from_valid_https_oauth_urls() {
        assert_eq!(
            extract_login_loopback_target(
                "https://accounts.google.com/o/oauth2/v2/auth?client_id=abc&redirect_uri=http%3A%2F%2F127.0.0.1%3A42823%2Foauth2callback&state=xyz"
            ),
            Some(LoginLoopbackTarget {
                bind_ipv6_too: false,
                port: 42823,
                path: "/oauth2callback".into(),
            })
        );
        assert_eq!(
            extract_login_loopback_target(
                "https://openrouter.ai/auth?callback_url=http%3A%2F%2F127.0.0.1%3A40467%2Fcallback%2Fnonce123&code_challenge=abc"
            ),
            Some(LoginLoopbackTarget {
                bind_ipv6_too: false,
                port: 40467,
                path: "/callback/nonce123".into(),
            })
        );
        assert_eq!(
            extract_login_loopback_target(
                "https://auth.openai.com/oauth/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A1455%2Fauth%2Fcallback&state=1"
            ),
            Some(LoginLoopbackTarget {
                bind_ipv6_too: true,
                port: 1455,
                path: "/auth/callback".into(),
            })
        );

        // Non-HTTPS authorize URL, non-loopback redirect, privileged port, or HTTPS redirect -> None
        for rejected in [
            "http://accounts.google.com/o/oauth2/v2/auth?redirect_uri=http%3A%2F%2F127.0.0.1%3A42823%2Foauth2callback",
            "https://claude.ai/oauth/authorize?redirect_uri=https%3A%2F%2Fconsole.anthropic.com%2Foauth%2Fcode%2Fcallback",
            "https://accounts.google.com/o/oauth2/v2/auth?redirect_uri=http%3A%2F%2F169.254.169.254%3A8080%2Fcb",
            "https://accounts.google.com/o/oauth2/v2/auth?redirect_uri=http%3A%2F%2F127.0.0.1%3A80%2Fcb",
            "https://accounts.google.com/o/oauth2/v2/auth?redirect_uri=https%3A%2F%2F127.0.0.1%3A42823%2Fcb",
            "https://auth.openai.com/codex/device",
        ] {
            assert_eq!(
                extract_login_loopback_target(rejected),
                None,
                "must reject `{rejected}`"
            );
        }
    }

    #[test]
    fn parses_http_request_lines_strictly() {
        match parse_http_request_line(
            "GET /oauth2callback?code=abc&state=xyz HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
        ) {
            ParsedRequestTarget::Get { path, query } => {
                assert_eq!(path, "/oauth2callback");
                assert_eq!(query, "code=abc&state=xyz");
            }
            _ => panic!("expected GET target"),
        }
        assert!(matches!(
            parse_http_request_line("POST /oauth2callback?code=abc HTTP/1.1\r\n\r\n"),
            ParsedRequestTarget::MethodNotAllowed
        ));
        assert!(matches!(
            parse_http_request_line("GET http://evil.test/cb HTTP/1.1\r\n\r\n"),
            ParsedRequestTarget::BadRequest
        ));
    }

    #[test]
    fn auto_relay_eligibility_preserves_provider_boundaries() {
        let base = AccountLoginSession {
            session_id: "s1".into(),
            provider: ProviderKind::Acp,
            slot_id: "hermes:google-ai-ultra".into(),
            status: AccountLoginSessionStatus::WaitingForBrowser,
            auth_url: Some("https://accounts.google.com/o/oauth2/v2/auth?redirect_uri=http%3A%2F%2F127.0.0.1%3A42823%2Foauth2callback".into()),
            device_code: None,
            needs_code_input: false,
            account_email: None,
            duplicate_of_slot_id: None,
            detail: None,
            error: None,
            updated_at: chrono::Utc::now(),
        };
        assert!(should_auto_relay_login_session(&base));

        let mut claude_old = base.clone();
        claude_old.provider = ProviderKind::ClaudeCode;
        claude_old.needs_code_input = false;
        assert!(!should_auto_relay_login_session(&claude_old));

        let mut claude_new = claude_old;
        claude_new.needs_code_input = true;
        assert!(should_auto_relay_login_session(&claude_new));

        let mut agy = base.clone();
        agy.provider = ProviderKind::Antigravity;
        agy.needs_code_input = true;
        assert!(!should_auto_relay_login_session(&agy));

        let mut completed = base;
        completed.status = AccountLoginSessionStatus::Completed;
        assert!(!should_auto_relay_login_session(&completed));
    }

    fn make_test_core_with_host(
        host_id: &str,
        is_local: bool,
    ) -> (
        Arc<OrbitAppCore>,
        crate::HostSessionHandle,
        tokio::sync::mpsc::Receiver<crate::OutboundPayload>,
    ) {
        let core = OrbitAppCore::open_in_memory_with_discovery(false).expect("core");
        let mut state = HostMemoryState::new(crate::viewmodel::SavedHostProfile {
            host_id: host_id.into(),
            hostname: host_id.into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: crate::viewmodel::HostRouteMode::Auto,
            remote_daemon_port: 6868,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: "test-key".into(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: "paired".into(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: crate::viewmodel::HostConnectionState::OnlineDirect,
        });
        state.is_local = is_local;
        let (session, out_rx) = crate::HostSessionHandle::new_test_channel();
        state.session = Some(session.clone());
        core.hosts
            .write()
            .expect("hosts")
            .insert(host_id.into(), state);
        (core, session, out_rx)
    }

    fn pick_free_loopback_port() -> u16 {
        let listener = std::net::TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).expect("ephemeral");
        listener.local_addr().expect("addr").port()
    }

    #[tokio::test]
    async fn remote_hermes_loopback_relay_captures_browser_redirect_and_forwards_over_wire() {
        use crate::OutboundPayload;
        use orbit_protocol::WireMessage;

        const HOST: &str = "remote-hermes-host";
        let (core, _sess, mut out_rx) = make_test_core_with_host(HOST, false);
        let port = pick_free_loopback_port();
        let auth_url = format!(
            "https://accounts.google.com/o/oauth2/v2/auth?client_id=test&redirect_uri=http%3A%2F%2F127.0.0.1%3A{port}%2Foauth2callback&state=st_xyz"
        );

        // 1. start_account_slot_login_on_host must force remote_mode=true for remote hosts even
        //    when the caller passes remote_mode=false.
        let core_start = Arc::clone(&core);
        let start_fut = async move {
            core_start
                .start_account_slot_login_on_host(
                    HOST,
                    ProviderKind::Acp,
                    Some("hermes:google-ai-ultra".into()),
                    None,
                    Some(orbit_protocol::AccountIsolationKind::EnvDir),
                    false,
                )
                .await
        };
        let core_daemon = Arc::clone(&core);
        let auth_url_daemon = auth_url.clone();
        let daemon_start = async move {
            let OutboundPayload::Wire(WireMessage::StartAccountSlotLogin {
                request_id,
                remote_mode,
                ..
            }) = out_rx.recv().await.expect("start wire")
            else {
                panic!("expected StartAccountSlotLogin");
            };
            assert!(
                remote_mode,
                "remote hosts must always request remote_mode=true"
            );
            core_daemon.handle_inbound_wire_for_gen(
                HOST,
                None,
                WireMessage::AccountLoginSessionUpdated {
                    request_id: Some(request_id),
                    session: Box::new(AccountLoginSession {
                        session_id: "alogin_remote_1".into(),
                        provider: ProviderKind::Acp,
                        slot_id: "hermes:google-ai-ultra".into(),
                        status: AccountLoginSessionStatus::WaitingForBrowser,
                        auth_url: Some(auth_url_daemon),
                        device_code: None,
                        needs_code_input: true,
                        account_email: None,
                        duplicate_of_slot_id: None,
                        detail: Some("Complete sign-in in your browser, then paste...".into()),
                        error: None,
                        updated_at: chrono::Utc::now(),
                    }),
                },
            );
            out_rx
        };
        let (started, mut out_rx) = tokio::join!(start_fut, daemon_start);
        let started = started.expect("start login");
        assert!(
            !started.needs_code_input,
            "bound local loopback relay should clear manual paste prompt"
        );
        assert!(started.detail.is_none());

        // 2. Unrelated paths like /favicon.ico return 404 without terminating the relay.
        let http = reqwest::Client::builder()
            .no_proxy()
            .timeout(Duration::from_secs(5))
            .build()
            .expect("http");
        let fav = http
            .get(format!("http://127.0.0.1:{port}/favicon.ico"))
            .send()
            .await
            .expect("favicon");
        assert_eq!(fav.status(), reqwest::StatusCode::NOT_FOUND);

        // 3. Browser OAuth redirect hits local listener -> relays SubmitAccountSlotLoginCode ->
        //    returns clean hardened HTML page and closes listener.
        let browser_fut = http
            .get(format!(
                "http://127.0.0.1:{port}/oauth2callback?code=secret_code_123&state=st_xyz"
            ))
            .send();
        let core_relay = Arc::clone(&core);
        let daemon_relay = async move {
            let OutboundPayload::Wire(WireMessage::SubmitAccountSlotLoginCode {
                request_id,
                session_id,
                code,
            }) = out_rx.recv().await.expect("submit wire")
            else {
                panic!("expected SubmitAccountSlotLoginCode");
            };
            assert_eq!(session_id, "alogin_remote_1");
            assert_eq!(
                code,
                format!("http://127.0.0.1:{port}/oauth2callback?code=secret_code_123&state=st_xyz")
            );
            core_relay.handle_inbound_wire_for_gen(
                HOST,
                None,
                WireMessage::AccountLoginSessionUpdated {
                    request_id: Some(request_id),
                    session: Box::new(AccountLoginSession {
                        session_id: "alogin_remote_1".into(),
                        provider: ProviderKind::Acp,
                        slot_id: "hermes:google-ai-ultra".into(),
                        status: AccountLoginSessionStatus::WaitingForBrowser,
                        auth_url: Some(auth_url),
                        device_code: None,
                        needs_code_input: false,
                        account_email: None,
                        duplicate_of_slot_id: None,
                        detail: Some("Callback received. Completing sign-in…".into()),
                        error: None,
                        updated_at: chrono::Utc::now(),
                    }),
                },
            );
        };
        let (resp, ()) = tokio::join!(browser_fut, daemon_relay);
        let resp = resp.expect("callback response");
        assert_eq!(resp.status(), reqwest::StatusCode::OK);
        assert_eq!(
            resp.headers()
                .get("content-security-policy")
                .and_then(|v| v.to_str().ok()),
            Some("default-src 'none'; style-src 'unsafe-inline'")
        );
        let body = resp.text().await.expect("body");
        assert!(body.contains("Sign-in received"), "unexpected html: {body}");
        assert!(
            !body.contains("secret_code_123"),
            "callback HTML must never reflect query parameters"
        );

        tokio::time::sleep(Duration::from_millis(50)).await;
        assert!(
            core.hosts
                .read()
                .expect("hosts")
                .get(HOST)
                .expect("host")
                .active_login_loopback_relays
                .is_empty(),
            "relay must clean up immediately after forwarding callback"
        );
    }

    #[tokio::test]
    async fn local_host_skips_relay_and_port_collision_falls_back_to_manual_paste() {
        use orbit_protocol::WireMessage;

        // 1. Local host must NEVER bind the loopback port (the local CLI owns it).
        let (local_core, _s1, _rx1) = make_test_core_with_host("local-host", true);
        let local_port = pick_free_loopback_port();
        local_core.handle_inbound_wire_for_gen(
            "local-host",
            None,
            WireMessage::AccountLoginSessionUpdated {
                request_id: None,
                session: Box::new(AccountLoginSession {
                    session_id: "alogin_local".into(),
                    provider: ProviderKind::Acp,
                    slot_id: "hermes:google-ai-ultra".into(),
                    status: AccountLoginSessionStatus::WaitingForBrowser,
                    auth_url: Some(format!(
                        "https://accounts.google.com/o/oauth2/v2/auth?redirect_uri=http%3A%2F%2F127.0.0.1%3A{local_port}%2Foauth2callback"
                    )),
                    device_code: None,
                    needs_code_input: false,
                    account_email: None,
                    duplicate_of_slot_id: None,
                    detail: None,
                    error: None,
                    updated_at: chrono::Utc::now(),
                }),
            },
        );
        assert!(
            local_core
                .hosts
                .read()
                .expect("hosts")
                .get("local-host")
                .expect("host")
                .active_login_loopback_relays
                .is_empty()
        );

        // 2. Remote host when local port is already occupied must preserve needs_code_input=true.
        let occupied = std::net::TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).expect("occupy");
        let busy_port = occupied.local_addr().expect("addr").port();
        let (remote_core, _s2, _rx2) = make_test_core_with_host("remote-busy", false);
        remote_core.handle_inbound_wire_for_gen(
            "remote-busy",
            None,
            WireMessage::AccountLoginSessionUpdated {
                request_id: None,
                session: Box::new(AccountLoginSession {
                    session_id: "alogin_busy".into(),
                    provider: ProviderKind::Acp,
                    slot_id: "hermes:google-ai-ultra".into(),
                    status: AccountLoginSessionStatus::WaitingForBrowser,
                    auth_url: Some(format!(
                        "https://accounts.google.com/o/oauth2/v2/auth?redirect_uri=http%3A%2F%2F127.0.0.1%3A{busy_port}%2Foauth2callback"
                    )),
                    device_code: None,
                    needs_code_input: true,
                    account_email: None,
                    duplicate_of_slot_id: None,
                    detail: Some("paste callback".into()),
                    error: None,
                    updated_at: chrono::Utc::now(),
                }),
            },
        );
        let guard = remote_core.hosts.read().expect("hosts");
        let host = guard.get("remote-busy").expect("host");
        assert!(host.active_login_loopback_relays.is_empty());
        assert!(host.active_account_logins[0].needs_code_input);
        drop(occupied);
    }

    #[tokio::test]
    async fn cancel_and_oauth_error_clean_up_loopback_relay_safely() {
        use crate::OutboundPayload;
        use orbit_protocol::WireMessage;

        const HOST: &str = "remote-cancel-host";
        let (core, _sess, mut out_rx) = make_test_core_with_host(HOST, false);
        let port = pick_free_loopback_port();
        core.handle_inbound_wire_for_gen(
            HOST,
            None,
            WireMessage::AccountLoginSessionUpdated {
                request_id: None,
                session: Box::new(AccountLoginSession {
                    session_id: "alogin_cancel".into(),
                    provider: ProviderKind::Acp,
                    slot_id: "hermes:openrouter".into(),
                    status: AccountLoginSessionStatus::WaitingForBrowser,
                    auth_url: Some(format!(
                        "https://openrouter.ai/auth?callback_url=http%3A%2F%2F127.0.0.1%3A{port}%2Fcallback%2Fnonce1"
                    )),
                    device_code: None,
                    needs_code_input: true,
                    account_email: None,
                    duplicate_of_slot_id: None,
                    detail: None,
                    error: None,
                    updated_at: chrono::Utc::now(),
                }),
            },
        );
        assert_eq!(
            core.hosts
                .read()
                .expect("hosts")
                .get(HOST)
                .expect("host")
                .active_login_loopback_relays
                .len(),
            1
        );

        // Cancel immediately drops the relay before even waiting for the daemon reply.
        let core_cancel = Arc::clone(&core);
        let cancel_fut = async move {
            core_cancel
                .cancel_account_slot_login_on_host(HOST, "alogin_cancel")
                .await
        };
        let core_reply = Arc::clone(&core);
        let daemon_cancel = async move {
            let OutboundPayload::Wire(WireMessage::CancelAccountSlotLogin {
                request_id,
                session_id,
            }) = out_rx.recv().await.expect("cancel wire")
            else {
                panic!("expected CancelAccountSlotLogin");
            };
            assert_eq!(session_id, "alogin_cancel");
            core_reply.handle_inbound_wire_for_gen(
                HOST,
                None,
                WireMessage::AccountLoginSessionUpdated {
                    request_id: Some(request_id),
                    session: Box::new(AccountLoginSession {
                        session_id,
                        provider: ProviderKind::Acp,
                        slot_id: "hermes:openrouter".into(),
                        status: AccountLoginSessionStatus::Cancelled,
                        auth_url: None,
                        device_code: None,
                        needs_code_input: false,
                        account_email: None,
                        duplicate_of_slot_id: None,
                        detail: None,
                        error: None,
                        updated_at: chrono::Utc::now(),
                    }),
                },
            );
            out_rx
        };
        let (res, mut out_rx) = tokio::join!(cancel_fut, daemon_cancel);
        assert_eq!(
            res.expect("cancel").status,
            AccountLoginSessionStatus::Cancelled
        );
        assert!(
            core.hosts
                .read()
                .expect("hosts")
                .get(HOST)
                .expect("host")
                .active_login_loopback_relays
                .is_empty()
        );

        // OAuth access_denied error callback renders neutral canceled page with zero reflection.
        let port2 = pick_free_loopback_port();
        core.handle_inbound_wire_for_gen(
            HOST,
            None,
            WireMessage::AccountLoginSessionUpdated {
                request_id: None,
                session: Box::new(AccountLoginSession {
                    session_id: "alogin_denied".into(),
                    provider: ProviderKind::ClaudeCode,
                    slot_id: "slot_1".into(),
                    status: AccountLoginSessionStatus::WaitingForBrowser,
                    auth_url: Some(format!(
                        "https://claude.ai/oauth/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A{port2}%2Fcallback&state=st2"
                    )),
                    device_code: None,
                    needs_code_input: true,
                    account_email: None,
                    duplicate_of_slot_id: None,
                    detail: None,
                    error: None,
                    updated_at: chrono::Utc::now(),
                }),
            },
        );
        let http = reqwest::Client::builder()
            .no_proxy()
            .timeout(Duration::from_secs(5))
            .build()
            .expect("http");
        let browser_fut = http
            .get(format!(
                "http://127.0.0.1:{port2}/callback?error=access_denied&error_description=%3Cscript%3Ealert(1)%3C%2Fscript%3E&state=st2"
            ))
            .send();
        let core_reply2 = Arc::clone(&core);
        let daemon_err = async move {
            let OutboundPayload::Wire(WireMessage::SubmitAccountSlotLoginCode {
                request_id,
                session_id,
                ..
            }) = out_rx.recv().await.expect("submit error wire")
            else {
                panic!("expected SubmitAccountSlotLoginCode");
            };
            core_reply2.handle_inbound_wire_for_gen(
                HOST,
                None,
                WireMessage::AccountLoginSessionUpdated {
                    request_id: Some(request_id),
                    session: Box::new(AccountLoginSession {
                        session_id,
                        provider: ProviderKind::ClaudeCode,
                        slot_id: "slot_1".into(),
                        status: AccountLoginSessionStatus::WaitingForBrowser,
                        auth_url: None,
                        device_code: None,
                        needs_code_input: false,
                        account_email: None,
                        duplicate_of_slot_id: None,
                        detail: None,
                        error: None,
                        updated_at: chrono::Utc::now(),
                    }),
                },
            );
        };
        let (resp, ()) = tokio::join!(browser_fut, daemon_err);
        let body = resp.expect("denied resp").text().await.expect("body");
        assert!(body.contains("Authorization canceled"));
        assert!(!body.contains("<script>"));
    }
}
