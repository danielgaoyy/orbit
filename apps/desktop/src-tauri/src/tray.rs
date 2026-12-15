//! Native menu bar / system tray integration for Orbit Desktop.

use std::path::PathBuf;
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};

use tauri::menu::{Menu, MenuItem, PredefinedMenuItem};
use tauri::tray::TrayIconBuilder;
#[cfg(not(target_os = "macos"))]
use tauri::tray::{MouseButton, MouseButtonState, TrayIconEvent};
use tauri::{App, AppHandle, Emitter, Manager, WebviewUrl, WebviewWindowBuilder, Wry};

use crate::{DesktopAppState, shell_prefs, updater, zoom};

pub const TRAY_ID: &str = "orbit-main-tray";
pub const TRAY_NEW_CONVERSATION_EVENT: &str = "orbit://tray-new-conversation";
pub const TRAY_CHECK_UPDATES_EVENT: &str = "orbit://tray-check-updates";

static TRAY_AVAILABLE: AtomicBool = AtomicBool::new(false);

/// Returns `true` only when `setup_system_tray` successfully built a native tray icon.
/// Used by `WindowEvent::CloseRequested` so close-to-tray never hides the window without a
/// live tray restore path (`R1-#24`).
pub fn is_tray_available() -> bool {
    TRAY_AVAILABLE.load(Ordering::Acquire)
}

#[cfg(test)]
pub(crate) fn set_tray_available_for_test(available: bool) {
    TRAY_AVAILABLE.store(available, Ordering::Release);
}

#[cfg(target_os = "macos")]
const MACOS_TRAY_TEMPLATE_ICON: tauri::image::Image<'static> =
    tauri::include_image!("./icons/tray-template@2x.png");

#[cfg(target_os = "windows")]
const WIN_TRAY_ICON_DARK: tauri::image::Image<'static> =
    tauri::include_image!("./icons/tray-win-dark.png");

#[cfg(target_os = "windows")]
const WIN_TRAY_ICON_LIGHT: tauri::image::Image<'static> =
    tauri::include_image!("./icons/tray-win-light.png");

const MENU_ID_STATUS: &str = "tray_status";
const MENU_ID_SHOW: &str = "tray_show";
const MENU_ID_NEW_CONVERSATION: &str = "tray_new_conversation";
const MENU_ID_CHECK_UPDATES: &str = "tray_check_updates";
const MENU_ID_RESTART_DAEMON: &str = "tray_restart_daemon";
const MENU_ID_QUIT: &str = "tray_quit";

#[derive(Default)]
pub struct TrayMenuState {
    status_item: Mutex<Option<MenuItem<Wry>>>,
    last_pending_approvals: AtomicU32,
}

/// Format a concise, restrained status summary for the native system tray label & tooltip.
pub fn format_tray_status_label(running_count: u32, pending_approvals: u32) -> String {
    match (running_count, pending_approvals) {
        (0, 0) => "Orbit — Idle".to_string(),
        (0, 1) => "Orbit — 1 approval needed".to_string(),
        (0, p) => format!("Orbit — {p} approvals needed"),
        (1, 0) => "Orbit — 1 agent running".to_string(),
        (r, 0) => format!("Orbit — {r} agents running"),
        (r, 1) => format!("Orbit — {r} running · 1 approval"),
        (r, p) => format!("Orbit — {r} running · {p} approvals"),
    }
}

/// Detect whether the Windows taskbar uses a light theme (`SystemUsesLightTheme == 1`).
/// Defaults to `false` (dark taskbar → white tray glyph) if unreadable.
#[cfg(target_os = "windows")]
fn windows_taskbar_uses_light_theme() -> bool {
    use winreg::RegKey;
    use winreg::enums::HKEY_CURRENT_USER;

    let hkcu = RegKey::predef(HKEY_CURRENT_USER);
    let Ok(key) = hkcu.open_subkey(r"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize")
    else {
        return false;
    };
    key.get_value::<u32, _>("SystemUsesLightTheme")
        .map(|v| v != 0)
        .unwrap_or(false)
}

#[cfg(target_os = "windows")]
fn windows_tray_icon_for_light_taskbar(light_taskbar: bool) -> tauri::image::Image<'static> {
    if light_taskbar {
        WIN_TRAY_ICON_LIGHT.clone()
    } else {
        WIN_TRAY_ICON_DARK.clone()
    }
}

/// Update the Windows system tray icon when the taskbar/system theme changes (`W-P2-09`).
#[cfg(target_os = "windows")]
pub fn sync_windows_tray_icon_theme(app: &AppHandle, _window_theme: Option<tauri::Theme>) {
    if let Some(tray) = app.tray_by_id(TRAY_ID) {
        let light_taskbar = windows_taskbar_uses_light_theme();
        let _ = tray.set_icon(Some(windows_tray_icon_for_light_taskbar(light_taskbar)));
    }
}

#[cfg(not(target_os = "windows"))]
pub fn sync_windows_tray_icon_theme(_app: &AppHandle, _window_theme: Option<tauri::Theme>) {}

/// Recreate `"main"` if it was previously closed while detached windows kept the app alive (`W-P1-11`).
fn recreate_main_window(app: &AppHandle) -> Result<tauri::WebviewWindow, String> {
    let explicit_theme = app
        .try_state::<DesktopAppState>()
        .and_then(|s| s.window_theme_override());

    #[cfg_attr(not(target_os = "macos"), allow(unused_mut))]
    let mut builder =
        WebviewWindowBuilder::new(app, "main", WebviewUrl::App(PathBuf::from("index.html")))
            .title("Orbit")
            .theme(explicit_theme)
            .inner_size(1400.0, 900.0)
            .min_inner_size(680.0, 560.0)
            .disable_drag_drop_handler();

    #[cfg(target_os = "macos")]
    {
        builder = builder
            .title_bar_style(tauri::TitleBarStyle::Overlay)
            .hidden_title(true)
            .traffic_light_position(tauri::LogicalPosition::new(15.0, 23.0));
    }

    let window = builder
        .build()
        .map_err(|e| format!("failed to recreate main window: {e}"))?;
    shell_prefs::apply_window_theme_and_background(&window, explicit_theme);
    zoom::inherit(&window);
    Ok(window)
}

/// Unminimize, show, and focus the primary Orbit Desktop window.
/// Recreates `"main"` if it was closed while detached windows remained open, and handles
/// Windows foreground-lock timeout via a transient always-on-top pulse (`W-P3-02`).
pub fn focus_main_window_impl(app: &AppHandle) -> Result<(), String> {
    let win = match app.get_webview_window("main") {
        Some(existing) => existing,
        None => recreate_main_window(app)?,
    };
    let _ = win.unminimize();
    let _ = win.show();

    #[cfg(target_os = "windows")]
    {
        // Overcome Win32 foreground lock timeout when waking from tray/notification/single-instance.
        let _ = win.set_always_on_top(true);
        let focus_res = win.set_focus();
        let _ = win.set_always_on_top(false);
        focus_res.map_err(|e| format!("failed to focus window: {e}"))?;
    }

    #[cfg(not(target_os = "windows"))]
    {
        win.set_focus()
            .map_err(|e| format!("failed to focus window: {e}"))?;
    }
    Ok(())
}

/// Initialize the native menu bar / system tray icon without ever panicking if the host
/// environment lacks a tray daemon or bundled icon.
pub fn setup_system_tray(app: &App) {
    TRAY_AVAILABLE.store(false, Ordering::Release);
    let initial_label = format_tray_status_label(0, 0);

    let Ok(status_item) =
        MenuItem::with_id(app, MENU_ID_STATUS, &initial_label, false, None::<&str>)
    else {
        tracing::warn!("Failed to create Orbit tray status item; skipping system tray");
        return;
    };
    let Ok(sep_top) = PredefinedMenuItem::separator(app) else {
        return;
    };
    let Ok(show_item) = MenuItem::with_id(app, MENU_ID_SHOW, "Show Orbit", true, None::<&str>)
    else {
        return;
    };
    let Ok(new_conv_item) = MenuItem::with_id(
        app,
        MENU_ID_NEW_CONVERSATION,
        "New Conversation",
        true,
        None::<&str>,
    ) else {
        return;
    };
    let Ok(sep_ops) = PredefinedMenuItem::separator(app) else {
        return;
    };
    let Ok(check_updates_item) = MenuItem::with_id(
        app,
        MENU_ID_CHECK_UPDATES,
        "Check for Updates",
        true,
        None::<&str>,
    ) else {
        return;
    };
    let Ok(restart_daemon_item) = MenuItem::with_id(
        app,
        MENU_ID_RESTART_DAEMON,
        "Restart Local Daemon",
        true,
        None::<&str>,
    ) else {
        return;
    };
    let Ok(sep_bottom) = PredefinedMenuItem::separator(app) else {
        return;
    };
    let Ok(quit_item) = MenuItem::with_id(app, MENU_ID_QUIT, "Quit", true, None::<&str>) else {
        return;
    };

    let Ok(menu) = Menu::with_items(
        app,
        &[
            &status_item,
            &sep_top,
            &show_item,
            &new_conv_item,
            &sep_ops,
            &check_updates_item,
            &restart_daemon_item,
            &sep_bottom,
            &quit_item,
        ],
    ) else {
        tracing::warn!("Failed to build Orbit tray menu; skipping system tray");
        return;
    };

    let mut builder = TrayIconBuilder::with_id(TRAY_ID)
        .menu(&menu)
        .tooltip(&initial_label)
        .show_menu_on_left_click(cfg!(target_os = "macos"))
        .on_menu_event(|app, event| match event.id.as_ref() {
            MENU_ID_SHOW => {
                let _ = focus_main_window_impl(app);
            }
            MENU_ID_NEW_CONVERSATION => {
                let _ = focus_main_window_impl(app);
                let _ = app.emit(TRAY_NEW_CONVERSATION_EVENT, ());
            }
            MENU_ID_CHECK_UPDATES => {
                let _ = focus_main_window_impl(app);
                let _ = app.emit(TRAY_CHECK_UPDATES_EVENT, ());
            }
            MENU_ID_RESTART_DAEMON => {
                tauri::async_runtime::spawn(async move {
                    match updater::sync_local_daemon(true).await {
                        Ok(res) => tracing::info!(
                            status = %res.status,
                            source = %res.source,
                            "Local daemon restarted from system tray"
                        ),
                        Err(err) => tracing::warn!(
                            error = %err,
                            "Failed to restart local daemon from system tray"
                        ),
                    }
                });
            }
            MENU_ID_QUIT => {
                shell_prefs::mark_app_quitting();
                app.exit(0);
            }
            _ => {}
        });

    #[cfg(not(target_os = "macos"))]
    {
        builder = builder.on_tray_icon_event(|tray, event| {
            if let TrayIconEvent::Click {
                button: MouseButton::Left,
                button_state: MouseButtonState::Up,
                ..
            } = event
            {
                let _ = focus_main_window_impl(tray.app_handle());
            }
        });
    }

    #[cfg(target_os = "macos")]
    {
        // Monochrome template glyph (black + alpha, 36px tall = 18pt @2x); AppKit tints it
        // for light/dark menu bars and the highlighted state. Source: docs/assets/brand/.
        builder = builder
            .icon(MACOS_TRAY_TEMPLATE_ICON)
            .icon_as_template(true);
    }
    #[cfg(target_os = "windows")]
    {
        // High-contrast full-bleed monochrome glyph matched to Windows taskbar theme (`W-P2-09`).
        let light_taskbar = windows_taskbar_uses_light_theme();
        builder = builder.icon(windows_tray_icon_for_light_taskbar(light_taskbar));
    }
    #[cfg(not(any(target_os = "macos", target_os = "windows")))]
    if let Some(icon) = app.default_window_icon().cloned() {
        builder = builder.icon(icon);
    } else {
        tracing::warn!("Default window icon unavailable; skipping system tray icon");
        return;
    }

    match builder.build(app) {
        Ok(_tray) => {
            TRAY_AVAILABLE.store(true, Ordering::Release);
            if let Some(tray_state) = app.try_state::<TrayMenuState>()
                && let Ok(mut guard) = tray_state.status_item.lock()
            {
                *guard = Some(status_item);
            }
        }
        Err(err) => {
            TRAY_AVAILABLE.store(false, Ordering::Release);
            tracing::warn!(error = %err, "Failed to initialize native system tray; continuing without tray");
        }
    }
}

/// 5x7 crisp bitmap glyphs for 16x16 Windows taskbar approval overlay badges (`W-P2-08`).
#[cfg(any(target_os = "windows", test))]
const DIGIT_GLYPHS_5X7: [[u8; 7]; 10] = [
    [
        0b01110, 0b10001, 0b10011, 0b10101, 0b11001, 0b10001, 0b01110,
    ], // 0
    [
        0b00100, 0b01100, 0b00100, 0b00100, 0b00100, 0b00100, 0b01110,
    ], // 1
    [
        0b01110, 0b10001, 0b00001, 0b00110, 0b01000, 0b10000, 0b11111,
    ], // 2
    [
        0b11110, 0b00001, 0b00001, 0b01110, 0b00001, 0b00001, 0b11110,
    ], // 3
    [
        0b00010, 0b00110, 0b01010, 0b10010, 0b11111, 0b00010, 0b00010,
    ], // 4
    [
        0b11111, 0b10000, 0b11110, 0b00001, 0b00001, 0b10001, 0b01110,
    ], // 5
    [
        0b01110, 0b10000, 0b11110, 0b10001, 0b10001, 0b10001, 0b01110,
    ], // 6
    [
        0b11111, 0b00001, 0b00010, 0b00100, 0b01000, 0b01000, 0b01000,
    ], // 7
    [
        0b01110, 0b10001, 0b10001, 0b01110, 0b10001, 0b10001, 0b01110,
    ], // 8
    [
        0b01110, 0b10001, 0b10001, 0b01111, 0b00001, 0b00010, 0b01100,
    ], // 9
];
#[cfg(any(target_os = "windows", test))]
const PLUS_GLYPH_3X5: [u8; 5] = [0b000, 0b010, 0b111, 0b010, 0b000];

/// Render a 16x16 RGBA circular numeric approval badge (`1`..`9`, `9+`) for Windows
/// `WebviewWindow::set_overlay_icon`.
#[cfg(any(target_os = "windows", test))]
pub fn render_taskbar_badge_rgba(count: u32) -> Vec<u8> {
    const SIZE: usize = 16;
    let mut buf = vec![0u8; SIZE * SIZE * 4];
    if count == 0 {
        return buf;
    }

    // Draw crisp circular red badge (#E5484D) centered at (7.5, 7.5), radius 7.5
    let cx = 7.5_f32;
    let cy = 7.5_f32;
    let radius = 7.4_f32;
    for y in 0..SIZE {
        for x in 0..SIZE {
            let dx = x as f32 - cx;
            let dy = y as f32 - cy;
            let dist = (dx * dx + dy * dy).sqrt();
            if dist <= radius + 0.5 {
                let alpha = ((radius + 0.5 - dist).clamp(0.0, 1.0) * 255.0).round() as u8;
                let idx = (y * SIZE + x) * 4;
                buf[idx] = 0xE5;
                buf[idx + 1] = 0x48;
                buf[idx + 2] = 0x4D;
                buf[idx + 3] = alpha;
            }
        }
    }

    let set_white = |buf: &mut [u8], x: usize, y: usize| {
        if x < SIZE && y < SIZE {
            let idx = (y * SIZE + x) * 4;
            buf[idx] = 255;
            buf[idx + 1] = 255;
            buf[idx + 2] = 255;
            buf[idx + 3] = 255;
        }
    };

    if count <= 9 {
        let glyph = DIGIT_GLYPHS_5X7[count as usize];
        let ox = 5;
        let oy = 4;
        for (row, &bits) in glyph.iter().enumerate() {
            for col in 0..5 {
                if (bits & (1 << (4 - col))) != 0 {
                    set_white(&mut buf, ox + col, oy + row);
                }
            }
        }
    } else {
        // Render "9+" cleanly inside the 16x16 circle
        let glyph = DIGIT_GLYPHS_5X7[9];
        let ox = 3;
        let oy = 4;
        for (row, &bits) in glyph.iter().enumerate() {
            for col in 0..5 {
                if (bits & (1 << (4 - col))) != 0 {
                    set_white(&mut buf, ox + col, oy + row);
                }
            }
        }
        let px = 9;
        let py = 5;
        for (row, &bits) in PLUS_GLYPH_3X5.iter().enumerate() {
            for col in 0..3 {
                if (bits & (1 << (2 - col))) != 0 {
                    set_white(&mut buf, px + col, py + row);
                }
            }
        }
    }

    buf
}

/// Update the live system tray tooltip, status menu item, and (on Windows) taskbar
/// attention flash + numeric approval overlay badge (`W-P2-08`).
pub fn update_tray_status_impl(
    app: &AppHandle,
    tray_state: &TrayMenuState,
    running_count: u32,
    pending_approvals: u32,
) -> Result<(), String> {
    let label = format_tray_status_label(running_count, pending_approvals);

    if let Ok(guard) = tray_state.status_item.lock()
        && let Some(item) = guard.as_ref()
    {
        let _ = item.set_text(&label);
    }

    if let Some(tray) = app.tray_by_id(TRAY_ID) {
        let _ = tray.set_tooltip(Some(&label));
    }

    let prev_approvals = tray_state
        .last_pending_approvals
        .swap(pending_approvals, Ordering::Relaxed);

    #[cfg(target_os = "windows")]
    if let Some(win) = app.get_webview_window("main") {
        if pending_approvals > 0 {
            if prev_approvals == 0 && !win.is_focused().unwrap_or(false) {
                let _ = win.request_user_attention(Some(tauri::UserAttentionType::Informational));
            }
            let rgba = render_taskbar_badge_rgba(pending_approvals);
            let icon = tauri::image::Image::new_owned(rgba, 16, 16);
            let _ = win.set_overlay_icon(Some(icon));
        } else if prev_approvals > 0 {
            let _ = win.set_overlay_icon(None);
        }
    }

    #[cfg(not(target_os = "windows"))]
    let _ = prev_approvals;

    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn formats_restrained_tray_status_labels() {
        assert_eq!(format_tray_status_label(0, 0), "Orbit — Idle");
        assert_eq!(format_tray_status_label(1, 0), "Orbit — 1 agent running");
        assert_eq!(format_tray_status_label(3, 0), "Orbit — 3 agents running");
        assert_eq!(format_tray_status_label(0, 1), "Orbit — 1 approval needed");
        assert_eq!(format_tray_status_label(0, 2), "Orbit — 2 approvals needed");
        assert_eq!(
            format_tray_status_label(2, 1),
            "Orbit — 2 running · 1 approval"
        );
        assert_eq!(
            format_tray_status_label(2, 4),
            "Orbit — 2 running · 4 approvals"
        );
    }

    #[test]
    fn renders_distinct_16x16_taskbar_approval_badges() {
        let zero = render_taskbar_badge_rgba(0);
        assert_eq!(zero.len(), 16 * 16 * 4);
        assert!(zero.iter().all(|&b| b == 0));

        let one = render_taskbar_badge_rgba(1);
        let two = render_taskbar_badge_rgba(2);
        let overflow = render_taskbar_badge_rgba(15);

        assert_eq!(one.len(), 16 * 16 * 4);
        assert_eq!(two.len(), 16 * 16 * 4);
        assert_eq!(overflow.len(), 16 * 16 * 4);
        assert_ne!(one, two);
        assert_ne!(two, overflow);
        // Must contain both red background pixels and crisp white glyph pixels.
        assert!(one.as_chunks::<4>().0.contains(&[255, 255, 255, 255]));
        assert!(
            one.as_chunks::<4>()
                .0
                .iter()
                .any(|&px| px[0] == 0xE5 && px[3] > 200)
        );
    }
}
