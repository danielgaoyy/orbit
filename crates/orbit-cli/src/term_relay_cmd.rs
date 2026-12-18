//! Hidden internal `orbit term-relay` helper for native `libghostty` terminals (RFC §5.3 Option A).
//!
//! Configured strictly via environment variables (NEVER `argv`, preserving Invariant #4):
//! - `ORBIT_TERM_RELAY_SOCK`: `0600` local Unix socket opened by `OrbitAppCore::open_term_relay`
//! - `ORBIT_TERM_RELAY_TOKEN`: base64url-encoded 32-byte one-time handshake secret
//!
//! Puts its inherited Ghostty PTY into raw mode (`rustix::termios`, zero `unsafe`), forwards
//! `SIGWINCH` viewport resizes, emits `ESC c` on lossy overflow resyncs, and bridges raw PTY bytes
//! cleanly while preserving Zero-Downtime Shim Isolation.

use std::io::{self, IsTerminal, Read, Write};
use std::path::PathBuf;

use anyhow::{Context, Result, bail};
use orbit_client_core::term_relay::{
    HANDSHAKE_ACK, HANDSHAKE_TIMEOUT, TAG_CLOSED, TAG_DETACH, TAG_RESIZE, TAG_RESYNC_RESET,
    TAG_STDIN, TAG_STDOUT, TERM_RELAY_SOCK_ENV, TERM_RELAY_TOKEN_ENV, decode_secret_b64,
    encode_handshake, encode_resize, read_frame, validate_socket_before_connect, write_frame,
};
use rustix::termios::{OptionalActions, Termios, tcgetattr, tcgetwinsize, tcsetattr};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::UnixStream;
use tokio::signal::unix::{SignalKind, signal};
use tokio::sync::mpsc;

/// RAII guard restoring the inherited PTY's original `Termios` on any exit path.
struct RawModeGuard {
    original: Termios,
}

impl RawModeGuard {
    fn enter_if_tty() -> Result<Option<Self>> {
        let stdin = io::stdin();
        if !stdin.is_terminal() {
            return Ok(None);
        }
        let original = tcgetattr(&stdin).context("tcgetattr(stdin) failed")?;
        let mut raw = original.clone();
        raw.make_raw();
        tcsetattr(&stdin, OptionalActions::Now, &raw).context("tcsetattr(raw) failed")?;
        Ok(Some(Self { original }))
    }
}

impl Drop for RawModeGuard {
    fn drop(&mut self) {
        let stdin = io::stdin();
        let _ = tcsetattr(&stdin, OptionalActions::Now, &self.original);
    }
}

fn current_tty_size() -> Option<(u16, u16)> {
    let stdin = io::stdin();
    if !stdin.is_terminal() {
        return None;
    }
    let ws = tcgetwinsize(&stdin).ok()?;
    if ws.ws_col == 0 || ws.ws_row == 0 {
        return None;
    }
    Some((ws.ws_col, ws.ws_row))
}

pub async fn cmd_term_relay() -> Result<()> {
    let sock_raw = std::env::var(TERM_RELAY_SOCK_ENV)
        .with_context(|| format!("missing required environment variable {TERM_RELAY_SOCK_ENV}"))?;
    let token_raw = std::env::var(TERM_RELAY_TOKEN_ENV)
        .with_context(|| format!("missing required environment variable {TERM_RELAY_TOKEN_ENV}"))?;

    let sock_path = PathBuf::from(sock_raw.trim());
    let secret = decode_secret_b64(&token_raw).map_err(anyhow::Error::msg)?;
    let sock_uid = validate_socket_before_connect(&sock_path).map_err(anyhow::Error::msg)?;
    let my_uid = rustix::process::geteuid().as_raw();
    if sock_uid != my_uid {
        bail!(
            "refusing term-relay socket owned by UID {} (expected {})",
            sock_uid,
            my_uid
        );
    }

    let mut stream = tokio::time::timeout(HANDSHAKE_TIMEOUT, UnixStream::connect(&sock_path))
        .await
        .context("timed out connecting to term-relay socket")?
        .with_context(|| format!("failed to connect to {}", sock_path.display()))?;

    let handshake = encode_handshake(&secret);
    tokio::time::timeout(HANDSHAKE_TIMEOUT, stream.write_all(&handshake))
        .await
        .context("timed out writing term-relay handshake")?
        .context("failed to write term-relay handshake")?;
    stream.flush().await.context("failed to flush handshake")?;

    let mut ack = [0u8; 2];
    tokio::time::timeout(HANDSHAKE_TIMEOUT, stream.read_exact(&mut ack))
        .await
        .context("timed out awaiting term-relay ack")?
        .context("failed to read term-relay ack")?;
    if &ack != HANDSHAKE_ACK {
        bail!("term-relay server rejected handshake");
    }

    let _raw_guard = RawModeGuard::enter_if_tty()?;
    let (mut sock_read, mut sock_write) = stream.into_split();

    if let Some((cols, rows)) = current_tty_size() {
        let payload = encode_resize(cols, rows);
        write_frame(&mut sock_write, TAG_RESIZE, &payload)
            .await
            .map_err(anyhow::Error::msg)?;
    }

    let (stdin_tx, mut stdin_rx) = mpsc::channel::<Vec<u8>>(64);
    std::thread::Builder::new()
        .name("orbit-term-relay-stdin".to_string())
        .spawn(move || {
            let mut stdin = io::stdin().lock();
            let mut buf = [0u8; 16 * 1024];
            loop {
                match stdin.read(&mut buf) {
                    Ok(0) => break,
                    Ok(n) => {
                        if stdin_tx.blocking_send(buf[..n].to_vec()).is_err() {
                            break;
                        }
                    }
                    Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                    Err(_) => break,
                }
            }
        })
        .context("failed to spawn stdin reader thread")?;

    let mut sigwinch = signal(SignalKind::window_change()).ok();
    let mut sigterm = signal(SignalKind::terminate()).ok();
    let mut stdout = io::stdout();

    loop {
        tokio::select! {
            maybe_in = stdin_rx.recv() => {
                match maybe_in {
                    Some(bytes) => {
                        if write_frame(&mut sock_write, TAG_STDIN, &bytes).await.is_err() {
                            break;
                        }
                    }
                    None => {
                        let _ = write_frame(&mut sock_write, TAG_DETACH, &[]).await;
                        break;
                    }
                }
            }
            frame = read_frame(&mut sock_read) => {
                match frame {
                    Ok(Some((TAG_STDOUT, bytes))) => {
                        if !bytes.is_empty() && (stdout.write_all(&bytes).is_err() || stdout.flush().is_err()) {
                            break;
                        }
                    }
                    Ok(Some((TAG_RESYNC_RESET, _))) => {
                        // Emit full VT reset (`ESC c`) to cleanly exit alt-screen on overflow resync.
                        if stdout.write_all(b"\x1bc").is_err() || stdout.flush().is_err() {
                            break;
                        }
                    }
                    Ok(Some((TAG_CLOSED, _))) | Ok(None) | Err(_) => {
                        break;
                    }
                    Ok(Some((_unknown, _))) => {}
                }
            }
            _ = async {
                match sigwinch.as_mut() {
                    Some(sig) => {
                        let _ = sig.recv().await;
                    }
                    None => std::future::pending::<()>().await,
                }
            } => {
                if let Some((cols, rows)) = current_tty_size() {
                    let payload = encode_resize(cols, rows);
                    if write_frame(&mut sock_write, TAG_RESIZE, &payload).await.is_err() {
                        break;
                    }
                }
            }
            _ = async {
                match sigterm.as_mut() {
                    Some(sig) => {
                        let _ = sig.recv().await;
                    }
                    None => std::future::pending::<()>().await,
                }
            } => {
                let _ = write_frame(&mut sock_write, TAG_DETACH, &[]).await;
                break;
            }
        }
    }

    Ok(())
}
