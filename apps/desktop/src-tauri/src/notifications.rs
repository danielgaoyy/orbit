#![cfg_attr(not(target_os = "macos"), allow(dead_code))]
//! Native OS interactive notifications for Orbit Desktop (macOS, Linux, Windows).
//!
//! Safety invariants:
//! - `unsafe_code = "deny"` across all platforms.
//! - `PlanApproval`, `human_only`, and high/critical risk gates NEVER expose a blind Approve
//!   button — they expose only `"Open to Review"` and route to focusing the window in-app.
//! - Standard approval/deny actions invoke `OrbitAppCore::resolve_permission` directly without
//!   stealing window focus from the user's current application.
//! - Untrusted title/body text is strictly sanitized and passed via safe argument/env channels
//!   (never interpolated into shell strings).

use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use orbit_client_core::app_core::OrbitAppCore;
use serde::{Deserialize, Serialize};
use tauri::{AppHandle, Emitter, Manager};

pub const NATIVE_NOTIFICATION_OPEN_EVENT: &str = "orbit://notification-open";
pub const NATIVE_NOTIFICATION_RESOLVED_EVENT: &str = "orbit://notification-action-resolved";

const ORBIT_DESKTOP_BUNDLE_ID: &str = "dev.orbit.desktop";
const NOTIFICATION_ICON_PNG: &[u8] = include_bytes!("../icons/128x128@2x.png");
const NOTIFICATION_ICON_FILENAME: &str = "orbit-notification-icon.png";

static CACHED_NOTIFICATION_ICON_PATH: tokio::sync::OnceCell<Option<PathBuf>> =
    tokio::sync::OnceCell::const_new();
#[cfg(target_os = "linux")]
static NOTIFY_SEND_SUPPORTS_WAIT: tokio::sync::OnceCell<bool> = tokio::sync::OnceCell::const_new();
#[cfg(target_os = "macos")]
static NOTIFICATION_SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);

/// Materialize Orbit's PNG app icon inside a user-private cache directory (never shared `/tmp`),
/// validating against symlink redirection and atomically replacing via `create_new` + `rename`.
pub fn ensure_cached_notification_icon_png(base_dir: &Path) -> Option<PathBuf> {
    if std::fs::symlink_metadata(base_dir)
        .is_ok_and(|meta| meta.file_type().is_symlink() || !meta.is_dir())
    {
        return None;
    }
    let dir = base_dir.join("orbit-icons");
    let mut dir_builder = std::fs::DirBuilder::new();
    dir_builder.recursive(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        dir_builder.mode(0o700);
    }
    if dir_builder.create(&dir).is_err() {
        return None;
    }
    let dir_meta = std::fs::symlink_metadata(&dir).ok()?;
    if dir_meta.file_type().is_symlink() || !dir_meta.is_dir() {
        return None;
    }

    let path = dir.join(NOTIFICATION_ICON_FILENAME);
    if let Ok(meta) = std::fs::symlink_metadata(&path)
        && !meta.file_type().is_symlink()
        && meta.is_file()
        && meta.len() == NOTIFICATION_ICON_PNG.len() as u64
    {
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            if dir_meta.uid() == meta.uid() {
                return Some(path);
            }
        }
        #[cfg(not(unix))]
        {
            return Some(path);
        }
    }

    // Write via unique `create_new(true)` sibling + atomic rename so symlink TOCTOU is impossible.
    let tmp_path = dir.join(format!(".orbit-icon-tmp-{}", std::process::id()));
    let _ = std::fs::remove_file(&tmp_path);
    let mut open_opts = std::fs::OpenOptions::new();
    open_opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        open_opts.mode(0o600);
    }
    let mut file = open_opts.open(&tmp_path).ok()?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        let Ok(tmp_meta) = file.metadata() else {
            drop(file);
            let _ = std::fs::remove_file(&tmp_path);
            return None;
        };
        if dir_meta.uid() != tmp_meta.uid() {
            drop(file);
            let _ = std::fs::remove_file(&tmp_path);
            return None;
        }
    }
    if file.write_all(NOTIFICATION_ICON_PNG).is_err() || file.flush().is_err() {
        drop(file);
        let _ = std::fs::remove_file(&tmp_path);
        return None;
    }
    drop(file);
    if std::fs::rename(&tmp_path, &path).is_err() {
        let _ = std::fs::remove_file(&tmp_path);
        return None;
    }
    Some(path)
}

async fn cached_notification_icon_png(app: &AppHandle) -> Option<PathBuf> {
    let app_handle = app.clone();
    CACHED_NOTIFICATION_ICON_PATH
        .get_or_init(|| async move {
            let cache_dir = app_handle.path().app_cache_dir().ok()?;
            tokio::task::spawn_blocking(move || ensure_cached_notification_icon_png(&cache_dir))
                .await
                .ok()
                .flatten()
        })
        .await
        .clone()
}

#[derive(Debug, Clone, Deserialize)]
pub struct NativeApprovalNotificationRequest {
    pub host_id: String,
    pub agent_id: String,
    #[serde(default)]
    pub permission_request_id: Option<String>,
    pub title: String,
    pub body: String,
    #[serde(default)]
    pub is_plan_approval: bool,
    #[serde(default)]
    pub human_only: bool,
    #[serde(default)]
    pub risk_level: Option<String>,
    #[serde(default)]
    pub allow_decision: Option<String>,
    #[serde(default)]
    pub deny_decision: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct NativeNotificationDispatchResult {
    pub delivered: bool,
    pub interactive: bool,
    pub actions_mode: String,
    pub backend: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct NativeNotificationOpenPayload {
    pub host_id: String,
    pub agent_id: String,
    pub permission_request_id: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct NativeNotificationResolvedPayload {
    pub host_id: String,
    pub agent_id: String,
    pub permission_request_id: String,
    pub decision: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NativeNotificationActions {
    /// Standard permission gate: exposes inline Approve / Deny + Open without stealing focus.
    ApproveDenyOpen,
    /// Plan review, `human_only`, or high-risk gates: strictly forbids blind Approve.
    OpenToReviewOnly,
}

impl NativeNotificationActions {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::ApproveDenyOpen => "approve_deny_open",
            Self::OpenToReviewOnly => "open_to_review_only",
        }
    }
}

/// Authoritative server-side policy deciding which OS notification actions are permitted.
pub fn resolve_notification_actions(
    req: &NativeApprovalNotificationRequest,
) -> NativeNotificationActions {
    let has_perm_id = req
        .permission_request_id
        .as_deref()
        .map(str::trim)
        .is_some_and(|s| !s.is_empty());
    let is_high_risk = req.risk_level.as_deref().is_some_and(|r| {
        let lower = r.trim().to_ascii_lowercase();
        lower == "high" || lower == "critical"
    });
    if !has_perm_id || req.is_plan_approval || req.human_only || is_high_risk {
        NativeNotificationActions::OpenToReviewOnly
    } else {
        NativeNotificationActions::ApproveDenyOpen
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ParsedNotificationAction {
    Approve,
    Deny,
    Open,
    Dismissed,
}

pub fn parse_action_token(raw: &str) -> ParsedNotificationAction {
    let normalized = raw.trim().to_ascii_lowercase();
    match normalized.as_str() {
        "approve" | "allow" => ParsedNotificationAction::Approve,
        "deny" | "reject" => ParsedNotificationAction::Deny,
        "open" | "review" | "open to review" | "@contentclicked" | "default" => {
            ParsedNotificationAction::Open
        }
        _ => ParsedNotificationAction::Dismissed,
    }
}

/// Sanitize arbitrary notification text: strip control characters and enforce a safe byte bound.
pub fn sanitize_notification_text(raw: &str, max_chars: usize) -> String {
    let cleaned: String = raw
        .chars()
        .map(|c| if c.is_control() { ' ' } else { c })
        .collect();
    let trimmed = cleaned.trim();
    if trimmed.chars().count() <= max_chars {
        trimmed.to_string()
    } else {
        let mut out: String = trimmed.chars().take(max_chars.saturating_sub(1)).collect();
        out.push('…');
        out
    }
}

#[cfg(any(target_os = "macos", test))]
pub fn escape_applescript_string(input: &str) -> String {
    input
        .replace('\\', "\\\\")
        .replace('"', "\\\"")
        .replace(['\n', '\r'], " ")
}

#[cfg(any(target_os = "windows", test))]
pub fn escape_xml_text(input: &str) -> String {
    input
        .replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
        .replace('\'', "&apos;")
}

#[cfg(any(target_os = "windows", test))]
pub fn windows_toast_action_buttons(
    actions: NativeNotificationActions,
) -> &'static [(&'static str, &'static str)] {
    match actions {
        NativeNotificationActions::ApproveDenyOpen => {
            &[("Approve", "approve"), ("Deny", "deny"), ("Open", "open")]
        }
        NativeNotificationActions::OpenToReviewOnly => &[("Open to Review", "open")],
    }
}

#[cfg(any(target_os = "windows", test))]
pub fn parse_windows_toast_activation(arg: Option<&str>) -> ParsedNotificationAction {
    match arg.map(str::trim).filter(|s| !s.is_empty()) {
        None => ParsedNotificationAction::Open,
        Some(token) => parse_action_token(token),
    }
}

#[cfg(any(target_os = "windows", test))]
pub fn build_windows_toast_xml_with_actions(
    title: &str,
    body: &str,
    icon_path: Option<&Path>,
    actions: NativeNotificationActions,
) -> String {
    let xml_title = escape_xml_text(title);
    let xml_body = escape_xml_text(body);
    let logo_xml = icon_path
        .map(|path| {
            let raw = path.to_string_lossy().replace('\\', "/");
            let trimmed = raw.trim_start_matches('/');
            let uri = escape_xml_text(&format!("file:///{trimmed}"));
            format!(r#"<image placement="appLogoOverride" hint-crop="circle" src="{uri}"/>"#)
        })
        .unwrap_or_default();
    let mut actions_xml = String::from("<actions>");
    for (label, arg) in windows_toast_action_buttons(actions) {
        let esc_label = escape_xml_text(label);
        let esc_arg = escape_xml_text(arg);
        actions_xml.push_str(&format!(
            r#"<action content="{esc_label}" arguments="{esc_arg}"/>"#
        ));
    }
    actions_xml.push_str("</actions>");
    format!(
        "<toast><visual><binding template=\"ToastGeneric\">{logo_xml}<text>{xml_title}</text><text>{xml_body}</text></binding></visual>{actions_xml}</toast>"
    )
}

#[cfg(any(target_os = "windows", test))]
pub fn build_windows_toast_xml(title: &str, body: &str, icon_path: Option<&Path>) -> String {
    let xml_title = escape_xml_text(title);
    let xml_body = escape_xml_text(body);
    let logo_xml = icon_path
        .map(|path| {
            let raw = path.to_string_lossy().replace('\\', "/");
            let trimmed = raw.trim_start_matches('/');
            let uri = escape_xml_text(&format!("file:///{trimmed}"));
            format!(r#"<image placement="appLogoOverride" hint-crop="circle" src="{uri}"/>"#)
        })
        .unwrap_or_default();
    format!(
        "<toast><visual><binding template=\"ToastGeneric\">{logo_xml}<text>{xml_title}</text><text>{xml_body}</text></binding></visual></toast>"
    )
}

/// Execute the user's clicked OS notification action safely against `OrbitAppCore`.
/// Returns `true` if a permission was resolved in-place without focusing the window.
pub fn handle_native_notification_action(
    app: Option<&AppHandle>,
    core: &Arc<OrbitAppCore>,
    req: &NativeApprovalNotificationRequest,
    action: ParsedNotificationAction,
) -> bool {
    let policy = resolve_notification_actions(req);

    match action {
        ParsedNotificationAction::Approve => {
            // Hard safety invariant: NEVER blind-approve PlanApproval, human_only, or high-risk gates.
            if policy != NativeNotificationActions::ApproveDenyOpen {
                focus_and_emit_open(app, req);
                return false;
            }
            if let Some(perm_id) = req
                .permission_request_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                let decision = req
                    .allow_decision
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or("allow");
                core.resolve_permission(&req.host_id, &req.agent_id, perm_id, decision);
                if let Some(handle) = app {
                    let _ = handle.emit(
                        NATIVE_NOTIFICATION_RESOLVED_EVENT,
                        NativeNotificationResolvedPayload {
                            host_id: req.host_id.clone(),
                            agent_id: req.agent_id.clone(),
                            permission_request_id: perm_id.to_string(),
                            decision: decision.to_string(),
                        },
                    );
                }
                return true;
            }
            false
        }
        ParsedNotificationAction::Deny => {
            if policy != NativeNotificationActions::ApproveDenyOpen {
                focus_and_emit_open(app, req);
                return false;
            }
            if let Some(perm_id) = req
                .permission_request_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                let decision = req
                    .deny_decision
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or("deny");
                core.resolve_permission(&req.host_id, &req.agent_id, perm_id, decision);
                if let Some(handle) = app {
                    let _ = handle.emit(
                        NATIVE_NOTIFICATION_RESOLVED_EVENT,
                        NativeNotificationResolvedPayload {
                            host_id: req.host_id.clone(),
                            agent_id: req.agent_id.clone(),
                            permission_request_id: perm_id.to_string(),
                            decision: decision.to_string(),
                        },
                    );
                }
                return true;
            }
            false
        }
        ParsedNotificationAction::Open => {
            focus_and_emit_open(app, req);
            false
        }
        ParsedNotificationAction::Dismissed => false,
    }
}

fn focus_and_emit_open(app: Option<&AppHandle>, req: &NativeApprovalNotificationRequest) {
    if let Some(handle) = app {
        let _ = crate::tray::focus_main_window_impl(handle);
        let _ = handle.emit(
            NATIVE_NOTIFICATION_OPEN_EVENT,
            NativeNotificationOpenPayload {
                host_id: req.host_id.clone(),
                agent_id: req.agent_id.clone(),
                permission_request_id: req.permission_request_id.clone(),
            },
        );
    }
}

/// Dispatch an OS-native notification and spawn an asynchronous action listener (when interactive)
/// so clicking Approve/Deny resolves directly in Rust without stealing focus.
pub async fn dispatch_native_approval_notification(
    app: AppHandle,
    core: Arc<OrbitAppCore>,
    req: NativeApprovalNotificationRequest,
) -> NativeNotificationDispatchResult {
    let actions = resolve_notification_actions(&req);
    let title = sanitize_notification_text(&req.title, 120);
    let body = sanitize_notification_text(&req.body, 280);

    #[cfg(target_os = "macos")]
    {
        dispatch_macos(app, core, req, actions, title, body).await
    }

    #[cfg(target_os = "linux")]
    {
        dispatch_linux(app, core, req, actions, title, body).await
    }

    #[cfg(target_os = "windows")]
    {
        dispatch_windows(app, core, req, actions, title, body).await
    }

    #[cfg(not(any(target_os = "macos", target_os = "linux", target_os = "windows")))]
    {
        let _ = (app, core, req, title, body);
        NativeNotificationDispatchResult {
            delivered: false,
            interactive: false,
            actions_mode: actions.as_str().to_string(),
            backend: "unsupported".to_string(),
        }
    }
}

#[cfg(target_os = "macos")]
pub fn has_macos_app_bundle() -> bool {
    let bundle = objc2_foundation::NSBundle::mainBundle();
    let Some(bundle_id) = bundle.bundleIdentifier() else {
        return false;
    };
    if bundle_id.to_string().trim().is_empty() {
        return false;
    }
    bundle
        .bundleURL()
        .path()
        .map(|path| path.to_string().ends_with(".app"))
        .unwrap_or(false)
}

#[cfg(target_os = "macos")]
async fn dispatch_macos_user_notification(title: &str, body: &str, thread_id: &str) -> bool {
    if !has_macos_app_bundle() {
        return false;
    }

    let (auth_tx, auth_rx) = tokio::sync::oneshot::channel::<bool>();
    {
        let center =
            objc2_user_notifications::UNUserNotificationCenter::currentNotificationCenter();
        let options = objc2_user_notifications::UNAuthorizationOptions::Alert
            | objc2_user_notifications::UNAuthorizationOptions::Sound
            | objc2_user_notifications::UNAuthorizationOptions::Badge;

        let auth_tx = Arc::new(std::sync::Mutex::new(Some(auth_tx)));
        let auth_tx_c = Arc::clone(&auth_tx);
        let auth_block = block2::RcBlock::new(
            move |granted: objc2::runtime::Bool, err: *mut objc2_foundation::NSError| {
                let ok = granted.as_bool() && err.is_null();
                if let Ok(mut guard) = auth_tx_c.lock()
                    && let Some(tx) = guard.take()
                {
                    let _ = tx.send(ok);
                }
            },
        );
        center.requestAuthorizationWithOptions_completionHandler(options, &auth_block);
    }

    let granted = tokio::time::timeout(std::time::Duration::from_secs(10), auth_rx)
        .await
        .ok()
        .and_then(Result::ok)
        .unwrap_or(false);
    if !granted {
        return false;
    }

    let (add_tx, add_rx) = tokio::sync::oneshot::channel::<bool>();
    {
        let center =
            objc2_user_notifications::UNUserNotificationCenter::currentNotificationCenter();
        let content = objc2_user_notifications::UNMutableNotificationContent::new();
        let ns_title = objc2_foundation::NSString::from_str(title);
        let ns_body = objc2_foundation::NSString::from_str(body);
        content.setTitle(&ns_title);
        content.setBody(&ns_body);
        if !thread_id.trim().is_empty() {
            let ns_thread = objc2_foundation::NSString::from_str(thread_id.trim());
            content.setThreadIdentifier(&ns_thread);
        }

        let identifier = format!(
            "orbit-{}-{}",
            std::process::id(),
            NOTIFICATION_SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed)
        );
        let ns_id = objc2_foundation::NSString::from_str(&identifier);
        let request =
            objc2_user_notifications::UNNotificationRequest::requestWithIdentifier_content_trigger(
                &ns_id, &content, None,
            );

        let add_tx = Arc::new(std::sync::Mutex::new(Some(add_tx)));
        let add_tx_c = Arc::clone(&add_tx);
        let add_block = block2::RcBlock::new(move |err: *mut objc2_foundation::NSError| {
            let ok = err.is_null();
            if let Ok(mut guard) = add_tx_c.lock()
                && let Some(tx) = guard.take()
            {
                let _ = tx.send(ok);
            }
        });
        center.addNotificationRequest_withCompletionHandler(&request, Some(&add_block));
    }

    tokio::time::timeout(std::time::Duration::from_secs(5), add_rx)
        .await
        .ok()
        .and_then(Result::ok)
        .unwrap_or(false)
}

#[cfg(target_os = "macos")]
struct MacosNotifierContext<'a> {
    app: &'a AppHandle,
    core: &'a Arc<OrbitAppCore>,
    req: &'a NativeApprovalNotificationRequest,
    actions: NativeNotificationActions,
    title: &'a str,
    body: &'a str,
    icon_path: Option<&'a Path>,
}

#[cfg(target_os = "macos")]
fn spawn_macos_cli_notifier(
    candidates: &[&str],
    interactive_alerter: bool,
    ctx: &MacosNotifierContext<'_>,
) -> Option<NativeNotificationDispatchResult> {
    for bin in candidates {
        let mut cmd = tokio::process::Command::new(bin);
        cmd.args([
            "-title",
            ctx.title,
            "-message",
            ctx.body,
            "-sender",
            ORBIT_DESKTOP_BUNDLE_ID,
        ]);
        if let Some(icon) = ctx.icon_path {
            cmd.arg("-appIcon").arg(icon);
        }
        if interactive_alerter {
            cmd.args(["-timeout", "120"]);
            match ctx.actions {
                NativeNotificationActions::ApproveDenyOpen => {
                    cmd.args(["-actions", "Approve,Deny", "-dropdownLabel", "Action"]);
                }
                NativeNotificationActions::OpenToReviewOnly => {
                    cmd.args(["-actions", "Open to Review"]);
                }
            }
            cmd.stdout(std::process::Stdio::piped())
                .stderr(std::process::Stdio::null());
        } else {
            cmd.args(["-activate", ORBIT_DESKTOP_BUNDLE_ID]);
            cmd.stdout(std::process::Stdio::null())
                .stderr(std::process::Stdio::null());
        }

        if let Ok(mut child) = cmd.spawn() {
            if interactive_alerter {
                let app_c = ctx.app.clone();
                let core_c = Arc::clone(ctx.core);
                let req_c = ctx.req.clone();
                tokio::spawn(async move {
                    if let Ok(output) = child.wait_with_output().await {
                        let clicked = String::from_utf8_lossy(&output.stdout);
                        let parsed = parse_action_token(&clicked);
                        handle_native_notification_action(Some(&app_c), &core_c, &req_c, parsed);
                    }
                });
            } else {
                tokio::spawn(async move {
                    let _ = child.wait().await;
                });
            }
            return Some(NativeNotificationDispatchResult {
                delivered: true,
                interactive: interactive_alerter,
                actions_mode: ctx.actions.as_str().to_string(),
                backend: if interactive_alerter {
                    "macos_alerter".to_string()
                } else {
                    "macos_terminal_notifier".to_string()
                },
            });
        }
    }
    None
}

#[cfg(target_os = "macos")]
async fn dispatch_macos(
    app: AppHandle,
    core: Arc<OrbitAppCore>,
    req: NativeApprovalNotificationRequest,
    actions: NativeNotificationActions,
    title: String,
    body: String,
) -> NativeNotificationDispatchResult {
    let icon_path = cached_notification_icon_png(&app).await;
    let alerter_candidates = [
        "alerter",
        "/opt/homebrew/bin/alerter",
        "/usr/local/bin/alerter",
    ];
    let bundled = has_macos_app_bundle();
    let notifier_ctx = MacosNotifierContext {
        app: &app,
        core: &core,
        req: &req,
        actions,
        title: &title,
        body: &body,
        icon_path: icon_path.as_deref(),
    };

    // 1. In bundled `.app` builds, prefer `alerter` only when inline Approve/Deny actions are
    //    needed; otherwise dispatch natively via `UNUserNotificationCenter` so macOS uses Orbit's
    //    real `.icns` bundle icon with zero external tool dependency.
    if (actions == NativeNotificationActions::ApproveDenyOpen || !bundled)
        && let Some(res) = spawn_macos_cli_notifier(&alerter_candidates, true, &notifier_ctx)
    {
        return res;
    }

    if bundled {
        let thread_id = format!("{}:{}", req.host_id, req.agent_id);
        let delivered = dispatch_macos_user_notification(&title, &body, &thread_id).await;
        return NativeNotificationDispatchResult {
            delivered,
            interactive: false,
            actions_mode: actions.as_str().to_string(),
            backend: "macos_user_notifications".to_string(),
        };
    }

    // 2. Unbundled (`tauri dev`): try `terminal-notifier` with `-sender` / `-appIcon` before
    //    falling back to `osascript`.
    let terminal_notifier_candidates = [
        "terminal-notifier",
        "/opt/homebrew/bin/terminal-notifier",
        "/usr/local/bin/terminal-notifier",
    ];
    if let Some(res) = spawn_macos_cli_notifier(&terminal_notifier_candidates, false, &notifier_ctx)
    {
        return res;
    }

    // 3. Last-resort unbundled fallback: built-in macOS `osascript` `display notification`.
    let escaped_body = escape_applescript_string(&body);
    let escaped_title = escape_applescript_string(&title);
    let script = format!("display notification \"{escaped_body}\" with title \"{escaped_title}\"");
    let status = tokio::process::Command::new("osascript")
        .args(["-e", &script])
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .status()
        .await;

    NativeNotificationDispatchResult {
        delivered: status.is_ok_and(|s| s.success()),
        interactive: false,
        actions_mode: actions.as_str().to_string(),
        backend: "macos_osascript".to_string(),
    }
}

#[cfg(target_os = "linux")]
async fn notify_send_supports_interactive() -> bool {
    *NOTIFY_SEND_SUPPORTS_WAIT
        .get_or_init(|| async {
            let mut probe = tokio::process::Command::new("notify-send");
            probe
                .arg("--help")
                .stdout(std::process::Stdio::piped())
                .stderr(std::process::Stdio::null());
            let Ok(Ok(out)) =
                tokio::time::timeout(std::time::Duration::from_secs(2), probe.output()).await
            else {
                return false;
            };
            let text = String::from_utf8_lossy(&out.stdout);
            text.contains("--wait") && text.contains("--action")
        })
        .await
}

#[cfg(target_os = "linux")]
async fn dispatch_linux(
    app: AppHandle,
    core: Arc<OrbitAppCore>,
    req: NativeApprovalNotificationRequest,
    actions: NativeNotificationActions,
    title: String,
    body: String,
) -> NativeNotificationDispatchResult {
    let icon_arg = cached_notification_icon_png(&app)
        .await
        .map(|path| format!("--icon={}", path.display()));

    // libnotify >= 0.8 `notify-send --action=... --wait` prints the chosen action token to stdout.
    if notify_send_supports_interactive().await {
        let mut cmd = tokio::process::Command::new("notify-send");
        cmd.args(["--app-name=Orbit", "--wait"]);
        if let Some(icon) = icon_arg.as_deref() {
            cmd.arg(icon);
        }
        match actions {
            NativeNotificationActions::ApproveDenyOpen => {
                cmd.args([
                    "--action=approve=Approve",
                    "--action=deny=Deny",
                    "--action=open=Open",
                ]);
            }
            NativeNotificationActions::OpenToReviewOnly => {
                cmd.args(["--action=open=Open to Review"]);
            }
        }
        cmd.arg("--").arg(&title).arg(&body);
        cmd.stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::null())
            .kill_on_drop(true);

        if let Ok(child) = cmd.spawn() {
            let app_c = app.clone();
            let core_c = Arc::clone(&core);
            let req_c = req.clone();
            tokio::spawn(async move {
                if let Ok(Ok(output)) = tokio::time::timeout(
                    std::time::Duration::from_secs(120),
                    child.wait_with_output(),
                )
                .await
                    && output.status.success()
                {
                    let clicked = String::from_utf8_lossy(&output.stdout);
                    let parsed = parse_action_token(&clicked);
                    handle_native_notification_action(Some(&app_c), &core_c, &req_c, parsed);
                }
            });
            return NativeNotificationDispatchResult {
                delivered: true,
                interactive: true,
                actions_mode: actions.as_str().to_string(),
                backend: "linux_notify_send".to_string(),
            };
        }
    }

    // Fallback to plain non-interactive `notify-send`
    let mut basic = tokio::process::Command::new("notify-send");
    basic.arg("--app-name=Orbit");
    if let Some(icon) = icon_arg.as_deref() {
        basic.arg(icon);
    }
    let status = basic
        .arg("--")
        .arg(&title)
        .arg(&body)
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .status()
        .await;

    NativeNotificationDispatchResult {
        delivered: status.is_ok_and(|s| s.success()),
        interactive: false,
        actions_mode: actions.as_str().to_string(),
        backend: "linux_notify_send_basic".to_string(),
    }
}

/// Register `HKCU\Software\Classes\AppUserModelId\dev.orbit.desktop` on Windows startup
/// so in-process WinRT interactive toast notifications deliver reliably even in dev/MSI builds (`W-P0-10`).
#[cfg(target_os = "windows")]
pub fn register_windows_aumid(app: &AppHandle) -> bool {
    let icon_path = app
        .path()
        .app_cache_dir()
        .ok()
        .and_then(|dir| ensure_cached_notification_icon_png(&dir));
    register_windows_aumid_with_icon(icon_path.as_deref())
}

#[cfg(not(target_os = "windows"))]
pub fn register_windows_aumid(_app: &AppHandle) -> bool {
    false
}

#[cfg(target_os = "windows")]
fn register_windows_aumid_with_icon(icon_path: Option<&Path>) -> bool {
    use winreg::RegKey;
    use winreg::enums::HKEY_CURRENT_USER;

    let hkcu = RegKey::predef(HKEY_CURRENT_USER);
    let key_path = format!(r"Software\Classes\AppUserModelId\{ORBIT_DESKTOP_BUNDLE_ID}");
    let Ok((key, _)) = hkcu.create_subkey(&key_path) else {
        tracing::warn!(%key_path, "Failed to register Windows AppUserModelId for notifications");
        return false;
    };
    if let Err(err) = key.set_value("DisplayName", &"Orbit") {
        tracing::warn!(error = %err, "Failed to set Windows AUMID DisplayName");
        return false;
    }
    if let Some(icon) = icon_path {
        let icon_str = icon.to_string_lossy().into_owned();
        let _ = key.set_value("IconUri", &icon_str);
    }
    true
}

#[cfg(target_os = "windows")]
async fn dispatch_windows(
    app: AppHandle,
    core: Arc<OrbitAppCore>,
    req: NativeApprovalNotificationRequest,
    actions: NativeNotificationActions,
    title: String,
    body: String,
) -> NativeNotificationDispatchResult {
    let icon_path = cached_notification_icon_png(&app).await;
    let icon_for_reg = icon_path.clone();
    let aumid_ok = tokio::task::spawn_blocking(move || {
        register_windows_aumid_with_icon(icon_for_reg.as_deref())
    })
    .await
    .unwrap_or(false);

    if !aumid_ok {
        return NativeNotificationDispatchResult {
            delivered: false,
            interactive: false,
            actions_mode: actions.as_str().to_string(),
            backend: "windows_winrt_toast".to_string(),
        };
    }

    let app_c = app.clone();
    let core_c = Arc::clone(&core);
    let req_c = req.clone();
    let show_res = tokio::task::spawn_blocking(move || {
        use tauri_winrt_notification::{Duration as ToastDuration, IconCrop, Toast};

        let mut toast = Toast::new(ORBIT_DESKTOP_BUNDLE_ID)
            .title(&title)
            .text1(&body)
            .duration(ToastDuration::Long);

        if let Some(ref icon) = icon_path {
            toast = toast.icon(icon, IconCrop::Circular, "Orbit");
        }

        for (label, arg) in windows_toast_action_buttons(actions) {
            toast = toast.add_button(label, arg);
        }

        toast = toast.on_activated(move |arg| {
            let parsed = parse_windows_toast_activation(arg.as_deref());
            handle_native_notification_action(Some(&app_c), &core_c, &req_c, parsed);
            Ok(())
        });

        toast.show()
    })
    .await;

    match show_res {
        Ok(Ok(())) => NativeNotificationDispatchResult {
            delivered: true,
            interactive: true,
            actions_mode: actions.as_str().to_string(),
            backend: "windows_winrt_toast".to_string(),
        },
        Ok(Err(err)) => {
            tracing::warn!(error = %err, "Failed to dispatch Windows WinRT toast notification");
            NativeNotificationDispatchResult {
                delivered: false,
                interactive: false,
                actions_mode: actions.as_str().to_string(),
                backend: "windows_winrt_toast".to_string(),
            }
        }
        Err(err) => {
            tracing::warn!(error = %err, "Windows WinRT toast worker panicked");
            NativeNotificationDispatchResult {
                delivered: false,
                interactive: false,
                actions_mode: actions.as_str().to_string(),
                backend: "windows_winrt_toast".to_string(),
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_req() -> NativeApprovalNotificationRequest {
        NativeApprovalNotificationRequest {
            host_id: "h1".into(),
            agent_id: "ag1".into(),
            permission_request_id: Some("perm_1".into()),
            title: "Orbit · MacBook".into(),
            body: "Run cargo test".into(),
            is_plan_approval: false,
            human_only: false,
            risk_level: Some("low".into()),
            allow_decision: Some("allow".into()),
            deny_decision: Some("deny".into()),
        }
    }

    #[test]
    fn enforces_open_to_review_only_for_plan_approval_human_only_and_high_risk() {
        let std_req = sample_req();
        assert_eq!(
            resolve_notification_actions(&std_req),
            NativeNotificationActions::ApproveDenyOpen
        );

        let mut plan_req = sample_req();
        plan_req.is_plan_approval = true;
        assert_eq!(
            resolve_notification_actions(&plan_req),
            NativeNotificationActions::OpenToReviewOnly
        );

        let mut human_req = sample_req();
        human_req.human_only = true;
        assert_eq!(
            resolve_notification_actions(&human_req),
            NativeNotificationActions::OpenToReviewOnly
        );

        let mut high_risk_req = sample_req();
        high_risk_req.risk_level = Some("HIGH".into());
        assert_eq!(
            resolve_notification_actions(&high_risk_req),
            NativeNotificationActions::OpenToReviewOnly
        );

        let mut no_perm_req = sample_req();
        no_perm_req.permission_request_id = None;
        assert_eq!(
            resolve_notification_actions(&no_perm_req),
            NativeNotificationActions::OpenToReviewOnly
        );
    }

    #[test]
    fn handler_refuses_blind_approve_on_plan_and_human_only_requests() {
        let core = OrbitAppCore::open_in_memory().expect("open core");

        let mut plan_req = sample_req();
        plan_req.is_plan_approval = true;
        assert!(
            !handle_native_notification_action(
                None,
                &core,
                &plan_req,
                ParsedNotificationAction::Approve
            ),
            "PlanApproval must NEVER resolve silently on Approve"
        );

        let mut human_req = sample_req();
        human_req.human_only = true;
        assert!(
            !handle_native_notification_action(
                None,
                &core,
                &human_req,
                ParsedNotificationAction::Approve
            ),
            "human_only request must NEVER resolve silently on Approve"
        );

        let std_req = sample_req();
        assert!(
            handle_native_notification_action(
                None,
                &core,
                &std_req,
                ParsedNotificationAction::Approve
            ),
            "standard permission request resolves directly without stealing focus"
        );
    }

    #[test]
    fn sanitizes_and_escapes_notification_strings() {
        assert_eq!(
            sanitize_notification_text("hello\n\tworld\0!", 50),
            "hello  world !"
        );
        assert_eq!(
            escape_applescript_string(r#"say "hi" \ok"#),
            r#"say \"hi\" \\ok"#
        );
        assert_eq!(
            escape_xml_text("<tag attr=\"x\">&'y'"),
            "&lt;tag attr=&quot;x&quot;&gt;&amp;&apos;y&apos;"
        );
        assert_eq!(
            parse_action_token("Approve"),
            ParsedNotificationAction::Approve
        );
        assert_eq!(parse_action_token("Deny"), ParsedNotificationAction::Deny);
        assert_eq!(
            parse_action_token("Open to Review"),
            ParsedNotificationAction::Open
        );
    }

    #[test]
    fn caches_notification_icon_png_safely_and_idempotently() {
        let base = std::env::temp_dir().join(format!("orbit_notif_icon_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&base);
        std::fs::create_dir_all(&base).expect("create test base dir");

        let path1 = ensure_cached_notification_icon_png(&base).expect("write notification icon");
        let bytes1 = std::fs::read(&path1).expect("read written icon");
        assert!(bytes1.starts_with(b"\x89PNG\r\n\x1a\n"));
        assert_eq!(bytes1, NOTIFICATION_ICON_PNG);

        let path2 = ensure_cached_notification_icon_png(&base).expect("reuse cached icon");
        assert_eq!(path1, path2);

        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn builds_windows_toast_xml_with_escaped_app_logo_override() {
        let icon = Path::new(r"C:\Users\Orbit&Test\orbit-notification-icon.png");
        let xml = build_windows_toast_xml("Orbit <Alert>", "Approve & run", Some(icon));
        assert!(xml.contains(
            r#"<image placement="appLogoOverride" hint-crop="circle" src="file:///C:/Users/Orbit&amp;Test/orbit-notification-icon.png"/>"#
        ));
        assert!(xml.contains("<text>Orbit &lt;Alert&gt;</text>"));
        assert!(xml.contains("<text>Approve &amp; run</text>"));
        assert!(!xml.contains("<actions>"));
    }

    #[test]
    fn windows_toast_actions_and_activation_enforce_approval_safety_policy() {
        let std_buttons = windows_toast_action_buttons(NativeNotificationActions::ApproveDenyOpen);
        assert_eq!(
            std_buttons,
            &[("Approve", "approve"), ("Deny", "deny"), ("Open", "open")]
        );

        let review_buttons =
            windows_toast_action_buttons(NativeNotificationActions::OpenToReviewOnly);
        assert_eq!(review_buttons, &[("Open to Review", "open")]);

        let xml_review = build_windows_toast_xml_with_actions(
            "Orbit",
            "Review plan",
            None,
            NativeNotificationActions::OpenToReviewOnly,
        );
        assert!(xml_review.contains(r#"<action content="Open to Review" arguments="open"/>"#));
        assert!(!xml_review.contains("approve"));

        assert_eq!(
            parse_windows_toast_activation(None),
            ParsedNotificationAction::Open
        );
        assert_eq!(
            parse_windows_toast_activation(Some("")),
            ParsedNotificationAction::Open
        );
        assert_eq!(
            parse_windows_toast_activation(Some("approve")),
            ParsedNotificationAction::Approve
        );
        assert_eq!(
            parse_windows_toast_activation(Some("deny")),
            ParsedNotificationAction::Deny
        );
        assert_eq!(
            parse_windows_toast_activation(Some("open")),
            ParsedNotificationAction::Open
        );
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn macos_app_bundle_check_is_false_in_test_binary() {
        assert!(!has_macos_app_bundle());
    }
}
