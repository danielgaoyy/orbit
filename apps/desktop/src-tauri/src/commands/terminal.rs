//! Multi-slot PTY terminal commands, binary stream subscriptions, and detached terminal windows.

use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use tauri::{
    AppHandle, Emitter, Manager, State, WebviewUrl, WebviewWindow, WebviewWindowBuilder,
    ipc::{Channel, InvokeResponseBody},
};

use crate::commands::core_passthrough;
use crate::{
    DesktopAppState, next_unique_local_tag, remove_window_terminal_subscription, shell_prefs, tray,
    window_state, zoom,
};

pub(crate) const DETACHED_TERMINAL_WINDOW_PREFIX: &str = "orbit-terminal-";
const REATTACH_TERMINAL_EVENT: &str = "orbit://reattach-terminal";
const REATTACH_ACK_TIMEOUT: Duration = Duration::from_secs(5);

#[derive(Debug, Clone, serde::Serialize)]
struct ReattachTerminalPayload {
    request_id: String,
    host_id: String,
    terminal_id: String,
    title: String,
    cwd: String,
    slot: Option<u8>,
}

struct PendingReattachAckGuard<'a> {
    state: &'a DesktopAppState,
    request_id: String,
}

impl Drop for PendingReattachAckGuard<'_> {
    fn drop(&mut self) {
        if let Ok(mut pending) = self.state.pending_terminal_reattach_acks.lock() {
            pending.remove(&self.request_id);
        }
    }
}

fn resolve_reattach_ack(
    state: &DesktopAppState,
    request_id: &str,
    ok: bool,
    error: Option<String>,
) -> bool {
    let sender = state
        .pending_terminal_reattach_acks
        .lock()
        .ok()
        .and_then(|mut pending| pending.remove(request_id));
    let Some(tx) = sender else {
        return false;
    };
    let outcome = if ok {
        Ok(())
    } else {
        let msg = error
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("Main window rejected terminal reattachment")
            .to_string();
        Err(msg)
    };
    tx.send(outcome).is_ok()
}

core_passthrough! {
    start_terminal(host_id: String, cwd: String, cols: u16, rows: u16)
        => |c| c.start_terminal(&host_id, &cwd, cols, rows);
    attach_terminal(host_id: String, terminal_id: String, slot: u8)
        => |c| c.attach_terminal(&host_id, &terminal_id, slot);
    kill_terminal(host_id: String, terminal_id: String)
        => |c| c.kill_terminal(&host_id, &terminal_id);
    resize_terminal_slot(host_id: String, slot: u8, cols: u16, rows: u16)
        => |c| c.resize_terminal_slot(&host_id, slot, cols, rows);
}

async fn send_terminal_input_slot_impl(
    core: &Arc<orbit_client_core::app_core::OrbitAppCore>,
    host_id: &str,
    slot: u8,
    data: &str,
) -> Result<(), String> {
    let trimmed_host = host_id.trim();
    if trimmed_host.is_empty() {
        return Err("host_id is required".into());
    }
    if slot == 0 {
        return Err("terminal slot must be greater than 0".into());
    }
    if data.is_empty() {
        return Ok(());
    }
    core.write_terminal_input_slot_checked(trimmed_host, slot, data.as_bytes())
        .await
}

#[tauri::command]
pub async fn send_terminal_input_slot(
    state: State<'_, DesktopAppState>,
    host_id: String,
    slot: u8,
    data: String,
) -> Result<(), String> {
    send_terminal_input_slot_impl(&state.core, &host_id, slot, &data).await
}

fn subscribe_terminal_binary_impl(
    state: &DesktopAppState,
    window_label: &str,
    host_id: &str,
    terminal_id: &str,
    slot: Option<u8>,
) -> Result<orbit_client_core::app_core::TerminalBinaryReceiver, String> {
    let trimmed_host = host_id.trim();
    if trimmed_host.is_empty() {
        return Err("host_id is required for binary terminal subscription".into());
    }
    let trimmed_tid = terminal_id.trim();
    if trimmed_tid.is_empty() && slot.is_none() {
        return Err("terminal_id or slot is required for binary terminal subscription".into());
    }
    if !trimmed_tid.is_empty() {
        state
            .core
            .ensure_terminal_attached_checked(trimmed_host, trimmed_tid)?;
    }

    let rx = state
        .core
        .subscribe_terminal_binary_with_slot(trimmed_host, trimmed_tid, slot);
    state.register_window_terminal_subscription(window_label, rx.subscription_id());
    Ok(rx)
}

#[tauri::command]
pub fn subscribe_terminal_binary(
    window: WebviewWindow,
    state: State<'_, DesktopAppState>,
    host_id: String,
    terminal_id: String,
    slot: Option<u8>,
    on_chunk: Channel<InvokeResponseBody>,
) -> Result<String, String> {
    let mut rx =
        subscribe_terminal_binary_impl(&state, window.label(), &host_id, &terminal_id, slot)?;
    let subscription_id = rx.subscription_id().to_string();
    let core = Arc::clone(&state.core);
    let window_subs = Arc::clone(&state.window_terminal_subs);
    let sub_id_for_task = subscription_id.clone();

    tauri::async_runtime::spawn(async move {
        while let Some(chunk) = rx.recv().await {
            if chunk.is_empty() {
                continue;
            }
            if on_chunk.send(InvokeResponseBody::Raw(chunk)).is_err() {
                break;
            }
        }
        remove_window_terminal_subscription(&window_subs, &sub_id_for_task);
        core.unsubscribe_terminal_binary(&sub_id_for_task);
    });

    Ok(subscription_id)
}

#[tauri::command]
pub fn unsubscribe_terminal_binary(
    state: State<'_, DesktopAppState>,
    subscription_id: String,
) -> Result<(), String> {
    let trimmed = subscription_id.trim();
    if !trimmed.is_empty() {
        state.unregister_window_terminal_subscription(trimmed);
        state.core.unsubscribe_terminal_binary(trimmed);
    }
    Ok(())
}

#[tauri::command]
pub fn ensure_terminal_slot(
    state: State<'_, DesktopAppState>,
    host_id: String,
    terminal_id: String,
) -> Result<u8, String> {
    let trimmed_host = host_id.trim();
    let trimmed_tid = terminal_id.trim();
    if trimmed_host.is_empty() || trimmed_tid.is_empty() {
        return Err("host_id and terminal_id are required".into());
    }
    state
        .core
        .ensure_terminal_attached_checked(trimmed_host, trimmed_tid)
}

/// Returns `true` ONLY when an initial write failed because the destination terminal was not
/// yet attached. Never returns `true` for `"terminal attachment changed"` (an attachment
/// invalidated mid-write must fail closed rather than silently re-attaching).
fn should_attempt_initial_terminal_attach(err: &str) -> bool {
    err == "terminal not attached"
}

async fn write_terminal_input_impl(
    core: &Arc<orbit_client_core::app_core::OrbitAppCore>,
    host_id: &str,
    terminal_id: &str,
    data: &str,
) -> Result<(), String> {
    let trimmed_host = host_id.trim();
    let trimmed_tid = terminal_id.trim();
    if trimmed_host.is_empty() || trimmed_tid.is_empty() {
        return Err("host_id and terminal_id are required".into());
    }
    if data.is_empty() {
        return Ok(());
    }
    match core
        .write_terminal_input_checked(trimmed_host, trimmed_tid, data.as_bytes())
        .await
    {
        Ok(()) => Ok(()),
        // ONLY attempt initial attachment when the FIRST call reports `"terminal not attached"`.
        // Never re-attach when `"terminal attachment changed"` or any other error occurs.
        Err(err) if should_attempt_initial_terminal_attach(&err) => {
            let known_terminal = core
                .host_detail(trimmed_host)
                .is_some_and(|d| d.terminals.iter().any(|t| t.terminal_id == trimmed_tid));
            if !known_terminal {
                return Err(err);
            }
            core.ensure_terminal_attached_checked(trimmed_host, trimmed_tid)?;
            let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(2);
            loop {
                tokio::time::sleep(std::time::Duration::from_millis(25)).await;
                match core
                    .write_terminal_input_checked(trimmed_host, trimmed_tid, data.as_bytes())
                    .await
                {
                    Ok(()) => return Ok(()),
                    Err(retry_err) if retry_err == "terminal not attached" => {
                        if tokio::time::Instant::now() >= deadline {
                            return Err(retry_err);
                        }
                    }
                    Err(other) => return Err(other),
                }
            }
        }
        Err(err) => Err(err),
    }
}

#[tauri::command]
pub async fn write_terminal_input(
    state: State<'_, DesktopAppState>,
    host_id: String,
    terminal_id: String,
    data: String,
) -> Result<(), String> {
    write_terminal_input_impl(&state.core, &host_id, &terminal_id, &data).await
}

#[tauri::command]
pub fn resize_terminal(
    state: State<'_, DesktopAppState>,
    host_id: String,
    cols: u16,
    rows: u16,
    terminal_id: Option<String>,
) {
    if let Some(tid) = terminal_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        state.core.resize_terminal_by_id(&host_id, tid, cols, rows);
    } else {
        state.core.resize_terminal(&host_id, cols, rows);
    }
}

fn fnv1a_64(parts: &[&[u8]]) -> u64 {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for (idx, part) in parts.iter().enumerate() {
        if idx > 0 {
            hash ^= 0x1f;
            hash = hash.wrapping_mul(0x0100_0000_01b3);
        }
        for &byte in *part {
            hash ^= u64::from(byte);
            hash = hash.wrapping_mul(0x0100_0000_01b3);
        }
    }
    hash
}

/// Deterministic, bounded, Tauri-safe window label (`orbit-terminal-<slug>-<hash16>`, <= 48 chars).
fn detached_terminal_window_label(host_id: &str, terminal_id: &str) -> String {
    let digest = fnv1a_64(&[host_id.trim().as_bytes(), terminal_id.trim().as_bytes()]);
    let slug: String = terminal_id
        .trim()
        .chars()
        .filter(|c| c.is_ascii_alphanumeric())
        .map(|c| c.to_ascii_lowercase())
        .take(12)
        .collect();
    if slug.is_empty() {
        format!("{DETACHED_TERMINAL_WINDOW_PREFIX}{digest:016x}")
    } else {
        format!("{DETACHED_TERMINAL_WINDOW_PREFIX}{slug}-{digest:016x}")
    }
}

fn encode_query_component(raw: &str) -> String {
    const HEX: &[u8; 16] = b"0123456789ABCDEF";
    let mut out = String::with_capacity(raw.len());
    for &b in raw.as_bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            out.push(b as char);
        } else {
            out.push('%');
            out.push(HEX[(b >> 4) as usize] as char);
            out.push(HEX[(b & 0x0f) as usize] as char);
        }
    }
    out
}

fn build_detached_terminal_url(
    host_id: &str,
    terminal_id: &str,
    title: &str,
    cwd: Option<&str>,
) -> String {
    let mut url = format!(
        "index.html?detachedTerminal=1&hostId={}&terminalId={}&title={}",
        encode_query_component(host_id),
        encode_query_component(terminal_id),
        encode_query_component(title),
    );
    if let Some(dir) = cwd.map(str::trim).filter(|s| !s.is_empty()) {
        url.push_str("&cwd=");
        url.push_str(&encode_query_component(dir));
    }
    url
}

fn prepare_detached_terminal(
    state: &DesktopAppState,
    trimmed_host: &str,
    trimmed_tid: &str,
) -> Result<String, String> {
    if trimmed_host.is_empty() || trimmed_tid.is_empty() {
        return Err("host_id and terminal_id are required to detach terminal".into());
    }

    state
        .core
        .ensure_terminal_attached_checked(trimmed_host, trimmed_tid)?;

    Ok(detached_terminal_window_label(trimmed_host, trimmed_tid))
}

#[tauri::command]
pub async fn open_detached_terminal_window(
    app: AppHandle,
    state: State<'_, DesktopAppState>,
    host_id: String,
    terminal_id: String,
    title: String,
    cwd: Option<String>,
) -> Result<String, String> {
    let trimmed_host = host_id.trim();
    let trimmed_tid = terminal_id.trim();
    let label = prepare_detached_terminal(&state, trimmed_host, trimmed_tid)?;
    let clean_title: String = title
        .trim()
        .chars()
        .filter(|c| !c.is_control())
        .take(80)
        .collect();
    let effective_title = if clean_title.is_empty() {
        "Orbit Terminal".to_string()
    } else {
        clean_title
    };

    if let Some(existing) = app.get_webview_window(&label) {
        let _ = existing.unminimize();
        let _ = existing.show();
        existing
            .set_focus()
            .map_err(|e| format!("Failed to focus detached terminal window: {e}"))?;
        return Ok(label);
    }

    let app_url =
        build_detached_terminal_url(trimmed_host, trimmed_tid, &effective_title, cwd.as_deref());
    let explicit_theme = state.window_theme_override();
    let (init_w, init_h) = window_state::detached_terminal_size(&app);
    let mut builder =
        WebviewWindowBuilder::new(&app, &label, WebviewUrl::App(PathBuf::from(app_url)))
            .title(&effective_title)
            .theme(explicit_theme)
            .inner_size(f64::from(init_w), f64::from(init_h))
            .min_inner_size(
                f64::from(window_state::MIN_DETACHED_TERMINAL_WIDTH),
                f64::from(window_state::MIN_DETACHED_TERMINAL_HEIGHT),
            );

    if let Some((x, y)) = window_state::next_cascaded_window_position(
        &app,
        init_w,
        init_h,
        DETACHED_TERMINAL_WINDOW_PREFIX,
    ) {
        builder = builder.position(x, y);
    }

    #[cfg(target_os = "macos")]
    {
        builder = builder
            .title_bar_style(tauri::TitleBarStyle::Overlay)
            .hidden_title(true);
    }

    let window = builder
        .build()
        .map_err(|e| format!("Failed to open detached terminal window: {e}"))?;
    shell_prefs::apply_window_theme_and_background(&window, explicit_theme);
    zoom::inherit(&window);

    let app_for_resize = app.clone();
    let win_for_resize = window.clone();
    window.on_window_event(move |event| {
        if let tauri::WindowEvent::Resized(physical) = event
            && physical.width > 0
            && physical.height > 0
            && !win_for_resize.is_minimized().unwrap_or(false)
            && !win_for_resize.is_maximized().unwrap_or(false)
        {
            let scale = win_for_resize.scale_factor().unwrap_or(1.0);
            let safe_scale = if scale.is_finite() && scale > 0.0 {
                scale
            } else {
                1.0
            };
            let logical: tauri::LogicalSize<f64> = physical.to_logical(safe_scale);
            let w = logical.width.round().max(0.0) as u32;
            let h = logical.height.round().max(0.0) as u32;
            if w >= window_state::MIN_DETACHED_TERMINAL_WIDTH
                && h >= window_state::MIN_DETACHED_TERMINAL_HEIGHT
            {
                window_state::record_detached_terminal_size(&app_for_resize, w, h);
            }
        }
    });

    Ok(label)
}

struct ReattachTarget<'a> {
    window_label: &'a str,
    host_id: &'a str,
    terminal_id: &'a str,
    ack_timeout: Duration,
}

async fn reattach_detached_terminal_impl(
    state: &DesktopAppState,
    target: ReattachTarget<'_>,
    deliver: impl FnOnce(u8, &str) -> Result<(), String>,
    focus_main: impl FnOnce(),
    close: impl FnOnce() -> Result<(), String>,
) -> Result<(), String> {
    let slot = state
        .core
        .ensure_terminal_attached_checked(target.host_id, target.terminal_id)?;
    let request_id = next_unique_local_tag("reattach");
    let (tx, rx) = tokio::sync::oneshot::channel();
    {
        let mut pending = state
            .pending_terminal_reattach_acks
            .lock()
            .map_err(|_| "Failed to record terminal reattachment request".to_string())?;
        pending.insert(request_id.clone(), tx);
    }
    let _guard = PendingReattachAckGuard {
        state,
        request_id: request_id.clone(),
    };

    deliver(slot, &request_id)?;

    match tokio::time::timeout(target.ack_timeout, rx).await {
        Ok(Ok(Ok(()))) => {}
        Ok(Ok(Err(reason))) => return Err(reason),
        Ok(Err(_)) => {
            return Err("Main window dropped terminal reattachment acknowledgement".into());
        }
        Err(_) => {
            return Err("Timed out waiting for main window to accept terminal reattachment".into());
        }
    }

    focus_main();
    if target.window_label != "main" {
        // Defer subscription cleanup to `WindowEvent::Destroyed` so a failed or vetoed close
        // never strands an open detached terminal window without its live PTY stream.
        close().map_err(|e| format!("Failed to close detached terminal window: {e}"))?;
    }
    Ok(())
}

#[tauri::command]
pub fn ack_terminal_reattach(
    window: WebviewWindow,
    state: State<'_, DesktopAppState>,
    request_id: String,
    ok: bool,
    error: Option<String>,
) {
    if window.label() != "main" {
        return;
    }
    let trimmed = request_id.trim();
    if !trimmed.is_empty() {
        resolve_reattach_ack(&state, trimmed, ok, error);
    }
}

#[tauri::command]
pub async fn reattach_detached_terminal(
    app: AppHandle,
    window: WebviewWindow,
    state: State<'_, DesktopAppState>,
    host_id: String,
    terminal_id: String,
    title: String,
    cwd: Option<String>,
) -> Result<(), String> {
    let trimmed_host = host_id.trim();
    let trimmed_tid = terminal_id.trim();
    reattach_detached_terminal_impl(
        &state,
        ReattachTarget {
            window_label: window.label(),
            host_id: trimmed_host,
            terminal_id: trimmed_tid,
            ack_timeout: REATTACH_ACK_TIMEOUT,
        },
        |slot, request_id| {
            if app.get_webview_window("main").is_none() {
                return Err("main window unavailable".into());
            }
            let payload = ReattachTerminalPayload {
                request_id: request_id.to_string(),
                host_id: trimmed_host.into(),
                terminal_id: trimmed_tid.into(),
                title: title.trim().to_string(),
                cwd: cwd.unwrap_or_default().trim().to_string(),
                slot: Some(slot),
            };
            app.emit_to("main", REATTACH_TERMINAL_EVENT, payload)
                .map_err(|e| format!("Failed to deliver terminal reattachment: {e}"))?;
            Ok(())
        },
        || {
            let _ = tray::focus_main_window_impl(&app);
        },
        || window.close().map_err(|e| e.to_string()),
    )
    .await
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::commands::desktop_ops::decode_percent_utf8;

    #[test]
    fn exhaustion_and_delivery_errors_propagate_before_window_or_subscription_changes() {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_time()
            .build()
            .expect("rt");
        let core = orbit_client_core::app_core::OrbitAppCore::open_in_memory_with_discovery(false)
            .expect("core");
        let offer = orbit_crypto::PairingOffer {
            host_id: "host".into(),
            hostname: "host".into(),
            label: None,
            daemon_pubkey_b64: String::new(),
            direct_endpoints: vec![],
            relay_url: None,
            pairing_secret: String::new(),
        };
        core.pair_host(&offer.to_qr_uri().expect("offer"))
            .expect("pair");
        for slot in 1..=250 {
            assert_eq!(
                core.ensure_terminal_attached_checked("host", &format!("term-{slot}")),
                Ok(slot)
            );
        }
        let state = DesktopAppState::new(core);
        let rx = subscribe_terminal_binary_impl(&state, "detached", "host", "term-1", None)
            .expect("existing binding");
        let exhausted = "no available terminal slot";
        assert_eq!(
            subscribe_terminal_binary_impl(&state, "detached", "host", "extra", None)
                .err()
                .as_deref(),
            Some(exhausted)
        );
        assert_eq!(
            prepare_detached_terminal(&state, "host", "extra"),
            Err(exhausted.into())
        );

        rt.block_on(async {
            // 1. Slot exhaustion and emit failure preserve window and subscriptions.
            for (tid, expected) in [("extra", exhausted), ("term-1", "emit failed")] {
                let mut delivered = false;
                let mut focused = false;
                let mut closed = false;
                let result = reattach_detached_terminal_impl(
                    &state,
                    ReattachTarget {
                        window_label: "detached",
                        host_id: "host",
                        terminal_id: tid,
                        ack_timeout: Duration::from_millis(50),
                    },
                    |_, _| {
                        delivered = true;
                        Err("emit failed".into())
                    },
                    || focused = true,
                    || {
                        closed = true;
                        Ok(())
                    },
                )
                .await;
                assert_eq!(result, Err(expected.into()));
                assert_eq!(delivered, tid == "term-1");
                assert!(!focused);
                assert!(!closed);
                let subs = state.window_terminal_subs.lock().expect("subscriptions");
                assert_eq!(
                    subs.get("detached").expect("retained"),
                    &[rx.subscription_id()]
                );
                assert!(
                    state
                        .pending_terminal_reattach_acks
                        .lock()
                        .expect("acks")
                        .is_empty()
                );
            }

            // 2. Successful emit followed by main-window rejection preserves window and subscriptions.
            {
                let mut focused = false;
                let mut closed = false;
                let result = reattach_detached_terminal_impl(
                    &state,
                    ReattachTarget {
                        window_label: "detached",
                        host_id: "host",
                        terminal_id: "term-1",
                        ack_timeout: Duration::from_millis(200),
                    },
                    |_, req_id| {
                        assert!(resolve_reattach_ack(
                            &state,
                            req_id,
                            false,
                            Some("ownership changed".into())
                        ));
                        Ok(())
                    },
                    || focused = true,
                    || {
                        closed = true;
                        Ok(())
                    },
                )
                .await;
                assert_eq!(result, Err("ownership changed".into()));
                assert!(!focused);
                assert!(!closed);
                assert_eq!(
                    state
                        .window_terminal_subs
                        .lock()
                        .expect("subscriptions")
                        .get("detached")
                        .expect("retained"),
                    &[rx.subscription_id()]
                );
            }

            // 3. Successful emit with zero listeners times out cleanly without closing window.
            {
                let mut focused = false;
                let mut closed = false;
                let result = reattach_detached_terminal_impl(
                    &state,
                    ReattachTarget {
                        window_label: "detached",
                        host_id: "host",
                        terminal_id: "term-1",
                        ack_timeout: Duration::from_millis(25),
                    },
                    |_, _| Ok(()),
                    || focused = true,
                    || {
                        closed = true;
                        Ok(())
                    },
                )
                .await;
                assert!(
                    result
                        .as_ref()
                        .is_err_and(|e| e.contains("Timed out waiting for main window"))
                );
                assert!(!focused);
                assert!(!closed);
                assert!(
                    state
                        .pending_terminal_reattach_acks
                        .lock()
                        .expect("acks")
                        .is_empty()
                );
            }

            // 4. Confirmed ack + close failure propagates error and retains subscriptions.
            {
                let mut focused = false;
                let result = reattach_detached_terminal_impl(
                    &state,
                    ReattachTarget {
                        window_label: "detached",
                        host_id: "host",
                        terminal_id: "term-1",
                        ack_timeout: Duration::from_millis(200),
                    },
                    |_, req_id| {
                        assert!(resolve_reattach_ack(&state, req_id, true, None));
                        Ok(())
                    },
                    || focused = true,
                    || Err("window busy".into()),
                )
                .await;
                assert_eq!(
                    result,
                    Err("Failed to close detached terminal window: window busy".into())
                );
                assert!(focused);
                assert_eq!(
                    state
                        .window_terminal_subs
                        .lock()
                        .expect("subscriptions")
                        .get("detached")
                        .expect("retained"),
                    &[rx.subscription_id()]
                );
            }

            // 5. Confirmed ack + close success returns Ok and defers cleanup to WindowEvent::Destroyed.
            {
                let mut focused = false;
                let mut closed = false;
                let result = reattach_detached_terminal_impl(
                    &state,
                    ReattachTarget {
                        window_label: "detached",
                        host_id: "host",
                        terminal_id: "term-1",
                        ack_timeout: Duration::from_millis(200),
                    },
                    |_, req_id| {
                        assert!(resolve_reattach_ack(&state, req_id, true, None));
                        Ok(())
                    },
                    || focused = true,
                    || {
                        closed = true;
                        Ok(())
                    },
                )
                .await;
                assert_eq!(result, Ok(()));
                assert!(focused);
                assert!(closed);
                assert_eq!(
                    state
                        .window_terminal_subs
                        .lock()
                        .expect("subscriptions")
                        .get("detached")
                        .expect("deferred to Destroyed"),
                    &[rx.subscription_id()]
                );
            }
        });
    }

    #[test]
    fn detached_terminal_window_label_is_bounded_sanitized_and_deterministic() {
        let label_a = detached_terminal_window_label("host-1", "term_abc/123");
        let label_a_again = detached_terminal_window_label("host-1", "term_abc/123");
        let label_b = detached_terminal_window_label("host-1", "term_abc/456");
        let label_other_host = detached_terminal_window_label("host-2", "term_abc/123");
        let label_long = detached_terminal_window_label(
            &"h".repeat(200),
            &format!("../../weird space 🚀 {}", "x".repeat(300)),
        );
        let label_symbols = detached_terminal_window_label("h1", "///!!!");

        assert_eq!(label_a, label_a_again);
        assert_ne!(label_a, label_b);
        assert_ne!(label_a, label_other_host);

        for lbl in [
            &label_a,
            &label_b,
            &label_other_host,
            &label_long,
            &label_symbols,
        ] {
            assert!(
                lbl.starts_with(DETACHED_TERMINAL_WINDOW_PREFIX),
                "unexpected prefix in {lbl}"
            );
            assert!(lbl.len() <= 48, "label exceeded 48 chars: {lbl}");
            assert!(
                lbl.bytes()
                    .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-'),
                "unsafe chars in label: {lbl}"
            );
        }
    }

    #[test]
    fn detached_terminal_url_encodes_and_roundtrips_components() {
        let url = build_detached_terminal_url(
            "host/alpha?1",
            "term#42&ok",
            "Build & Test 🚀",
            Some("/Users/dev/my repo"),
        );
        assert!(url.starts_with("index.html?detachedTerminal=1&hostId="));
        assert!(!url.contains(' '));
        assert!(!url.contains('#'));

        let encoded = encode_query_component("Build & Test 🚀 /a?b=c");
        assert_eq!(decode_percent_utf8(&encoded), "Build & Test 🚀 /a?b=c");
    }

    #[test]
    fn write_terminal_input_rejects_unattached_or_unknown_host() {
        let core = orbit_client_core::app_core::OrbitAppCore::open_in_memory_with_discovery(false)
            .expect("core");
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .expect("rt");
        let err = rt
            .block_on(write_terminal_input_impl(
                &core,
                "missing-host",
                "term-1",
                "ls\r",
            ))
            .expect_err("unknown host must fail");
        assert!(err.contains("unknown host"), "unexpected error: {err}");
        assert!(
            rt.block_on(write_terminal_input_impl(&core, "", "term-1", "ls\r"))
                .is_err()
        );
        assert!(
            rt.block_on(send_terminal_input_slot_impl(
                &core,
                "missing-host",
                1,
                "ls\r"
            ))
            .is_err()
        );
        let zero_slot_err = rt
            .block_on(send_terminal_input_slot_impl(&core, "any-host", 0, "ls\r"))
            .expect_err("slot 0 must be rejected");
        assert!(
            zero_slot_err.contains("greater than 0"),
            "unexpected slot 0 error: {zero_slot_err}"
        );

        // Initial auto-attach is strictly limited to `"terminal not attached"` and MUST NOT
        // fire when `"terminal attachment changed"` or any other error occurs.
        assert!(should_attempt_initial_terminal_attach(
            "terminal not attached"
        ));
        assert!(!should_attempt_initial_terminal_attach(
            "terminal attachment changed"
        ));
        assert!(!should_attempt_initial_terminal_attach("host disconnected"));
        assert!(!should_attempt_initial_terminal_attach(
            "terminal slot unavailable"
        ));
    }
}
