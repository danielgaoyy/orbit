//! Desktop native shell preferences, CLI PATH integration, window reveal watchdog,
//! fullscreen toggle, microphone settings deep-link, and Windows WebView2 hardening.

use std::fs;
use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};

use orbit_client_core::desktop_ops::resolve_orbit_home_dir;
use serde::{Deserialize, Serialize};
use tauri::{AppHandle, Manager, WebviewWindow};
use tauri_plugin_autostart::ManagerExt as _;

use crate::updater::{ensure_bundled_sidecar_installed, resolve_user_home_dir};

pub const SHELL_PREFS_FILENAME: &str = "desktop-shell-prefs.json";
#[cfg(target_os = "windows")]
const WINDOWS_REVEAL_WATCHDOG_MS: u64 = 1200;

static APP_QUITTING: AtomicBool = AtomicBool::new(false);
static MAIN_WINDOW_REVEALED: AtomicBool = AtomicBool::new(false);
static NEXT_PREFS_TMP_SEQ: AtomicU64 = AtomicU64::new(1);

/// Marks the desktop process as explicitly quitting (from tray Quit or self-updater)
/// so `WindowEvent::CloseRequested` does not intercept and hide to tray.
pub fn mark_app_quitting() {
    APP_QUITTING.store(true, Ordering::SeqCst);
}

pub fn is_app_quitting() -> bool {
    APP_QUITTING.load(Ordering::SeqCst)
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DesktopShellPrefs {
    pub close_to_tray: bool,
    pub launch_at_login: bool,
    pub cli_on_path: bool,
    pub platform: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
struct PersistedShellPrefs {
    #[serde(default = "default_close_to_tray")]
    close_to_tray: bool,
    #[serde(default)]
    launch_at_login: bool,
}

impl Default for PersistedShellPrefs {
    fn default() -> Self {
        Self {
            close_to_tray: default_close_to_tray(),
            launch_at_login: false,
        }
    }
}

pub fn default_close_to_tray() -> bool {
    !cfg!(target_os = "macos")
}

pub fn current_platform_name() -> &'static str {
    if cfg!(target_os = "macos") {
        "macos"
    } else if cfg!(target_os = "windows") {
        "windows"
    } else {
        "linux"
    }
}

pub struct ShellPrefsState {
    close_to_tray: AtomicBool,
}

impl ShellPrefsState {
    pub fn load_default() -> Self {
        let persisted = default_shell_prefs_path()
            .and_then(|p| load_persisted_shell_prefs(&p))
            .unwrap_or_default();
        Self {
            close_to_tray: AtomicBool::new(persisted.close_to_tray),
        }
    }

    pub fn close_to_tray(&self) -> bool {
        self.close_to_tray.load(Ordering::Relaxed)
    }

    pub fn set_close_to_tray(&self, enabled: bool) {
        self.close_to_tray.store(enabled, Ordering::Relaxed);
    }
}

pub fn should_close_to_tray(app: &AppHandle) -> bool {
    app.try_state::<ShellPrefsState>()
        .map(|s| s.close_to_tray())
        .unwrap_or_else(default_close_to_tray)
}

pub fn default_shell_prefs_path() -> Option<PathBuf> {
    resolve_orbit_home_dir().map(|dir| dir.join(SHELL_PREFS_FILENAME))
}

fn load_persisted_shell_prefs(path: &Path) -> Option<PersistedShellPrefs> {
    let raw = fs::read_to_string(path).ok()?;
    serde_json::from_str(&raw).ok()
}

fn save_persisted_shell_prefs(path: &Path, prefs: PersistedShellPrefs) -> Result<(), String> {
    if let Some(parent) = path.parent()
        && !parent.as_os_str().is_empty()
    {
        fs::create_dir_all(parent)
            .map_err(|e| format!("Failed to create {}: {e}", parent.display()))?;
    }
    let payload = serde_json::to_vec_pretty(&prefs)
        .map_err(|e| format!("Failed to serialize desktop shell prefs: {e}"))?;
    let seq = NEXT_PREFS_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp_path = path.with_file_name(format!(
        ".desktop-shell-prefs.tmp.{}.{seq}",
        std::process::id()
    ));

    let write_res = (|| -> Result<(), String> {
        let mut opts = fs::OpenOptions::new();
        opts.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
        }
        let mut file = opts
            .open(&tmp_path)
            .map_err(|e| format!("Failed to create temp shell prefs file: {e}"))?;
        file.write_all(&payload)
            .map_err(|e| format!("Failed to write temp shell prefs file: {e}"))?;
        file.sync_all()
            .map_err(|e| format!("Failed to sync temp shell prefs file: {e}"))?;
        drop(file);
        fs::rename(&tmp_path, path)
            .map_err(|e| format!("Failed to persist desktop shell prefs: {e}"))?;
        Ok(())
    })();

    if write_res.is_err() {
        let _ = fs::remove_file(&tmp_path);
    }
    write_res
}

fn local_cli_bin_dir() -> Option<PathBuf> {
    resolve_user_home_dir().map(|h| h.join(".local").join("bin"))
}

fn local_cli_binary_path() -> Option<PathBuf> {
    let exe_name = if cfg!(windows) { "orbit.exe" } else { "orbit" };
    local_cli_bin_dir().map(|dir| dir.join(exe_name))
}

fn normalize_path_entry(raw: &str, is_windows: bool) -> String {
    let trimmed = raw.trim().trim_matches('"');
    if is_windows {
        let replaced = trimmed.replace('/', "\\");
        let without_trailing = replaced.trim_end_matches('\\');
        if without_trailing.len() == 2 && without_trailing.ends_with(':') {
            format!("{without_trailing}\\").to_ascii_lowercase()
        } else {
            without_trailing.to_ascii_lowercase()
        }
    } else if trimmed == "/" {
        "/".to_string()
    } else {
        trimmed.trim_end_matches('/').to_string()
    }
}

pub fn path_entries_contain_dir(path_env: &str, target_dir: &Path, is_windows: bool) -> bool {
    let sep = if is_windows { ';' } else { ':' };
    let target_norm = normalize_path_entry(&target_dir.to_string_lossy(), is_windows);
    if target_norm.is_empty() {
        return false;
    }
    path_env
        .split(sep)
        .any(|entry| normalize_path_entry(entry, is_windows) == target_norm)
}

/// Appends `target_dir` to a PATH string if not already present (case-insensitive on Windows,
/// ignoring trailing slashes and quotes). Returns `(updated_path, was_added)`.
#[cfg(any(target_os = "windows", test))]
pub fn append_dir_to_path_value(
    existing: &str,
    target_dir: &Path,
    is_windows: bool,
) -> (String, bool) {
    let sep = if is_windows { ';' } else { ':' };
    let target_str = target_dir.to_string_lossy();
    let target_clean = target_str.trim();
    if target_clean.is_empty() {
        return (existing.to_string(), false);
    }
    if path_entries_contain_dir(existing, target_dir, is_windows) {
        return (existing.to_string(), false);
    }

    let mut entries: Vec<&str> = existing
        .split(sep)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .collect();
    entries.push(target_clean);
    (entries.join(&sep.to_string()), true)
}

#[cfg(target_os = "windows")]
fn read_windows_user_path_registry() -> Option<String> {
    use winreg::RegKey;
    use winreg::enums::HKEY_CURRENT_USER;

    let hkcu = RegKey::predef(HKEY_CURRENT_USER);
    let env_key = hkcu.open_subkey("Environment").ok()?;
    env_key.get_value::<String, _>("Path").ok()
}

pub fn is_cli_on_path() -> bool {
    let Some(bin_path) = local_cli_binary_path() else {
        return false;
    };
    if !bin_path.is_file() {
        return false;
    }
    let Some(bin_dir) = bin_path.parent() else {
        return false;
    };

    #[cfg(target_os = "windows")]
    {
        if let Some(reg_path) = read_windows_user_path_registry()
            && path_entries_contain_dir(&reg_path, bin_dir, true)
        {
            return true;
        }
        std::env::var("PATH")
            .ok()
            .is_some_and(|p| path_entries_contain_dir(&p, bin_dir, true))
    }

    #[cfg(not(target_os = "windows"))]
    {
        if std::env::var("PATH")
            .ok()
            .is_some_and(|p| path_entries_contain_dir(&p, bin_dir, false))
        {
            return true;
        }
        // GUI apps launched from Finder/Spotlight/desktop launchers inherit a minimal PATH;
        // also check `/usr/local/bin/orbit`, `/opt/homebrew/bin/orbit`, and the user's cached
        // login-shell PATH so already-installed CLIs are accurately recognized.
        if Path::new("/usr/local/bin/orbit").is_file()
            || Path::new("/opt/homebrew/bin/orbit").is_file()
            || Path::new("/usr/bin/orbit").is_file()
        {
            return true;
        }
        orbit_providers::shell_snapshot::cached_login_shell_path_dirs()
            .iter()
            .any(|dir| {
                normalize_path_entry(&dir.to_string_lossy(), false)
                    == normalize_path_entry(&bin_dir.to_string_lossy(), false)
            })
    }
}

#[cfg(target_os = "windows")]
fn add_dir_to_windows_user_path(bin_dir: &Path) -> Result<bool, String> {
    use std::process::Stdio;
    use winreg::enums::{HKEY_CURRENT_USER, KEY_READ, KEY_WRITE, REG_EXPAND_SZ, REG_SZ};
    use winreg::{RegKey, RegValue};

    let hkcu = RegKey::predef(HKEY_CURRENT_USER);
    let (env_key, _) = hkcu
        .create_subkey_with_flags("Environment", KEY_READ | KEY_WRITE)
        .map_err(|e| format!("Failed to open HKCU\\Environment: {e}"))?;

    let (existing, reg_type) = match env_key.get_raw_value("Path") {
        Ok(raw) => {
            let val = env_key.get_value::<String, _>("Path").unwrap_or_default();
            let vtype = if raw.vtype == REG_EXPAND_SZ {
                REG_EXPAND_SZ
            } else {
                REG_SZ
            };
            (val, vtype)
        }
        Err(_) => (String::new(), REG_EXPAND_SZ),
    };

    let (updated, added) = append_dir_to_path_value(&existing, bin_dir, true);
    if !added {
        return Ok(false);
    }

    if reg_type == REG_EXPAND_SZ {
        let mut wide: Vec<u16> = updated.encode_utf16().collect();
        wide.push(0);
        let bytes: Vec<u8> = wide.into_iter().flat_map(|u| u.to_le_bytes()).collect();
        let reg_val = RegValue {
            bytes: std::borrow::Cow::Owned(bytes),
            vtype: REG_EXPAND_SZ,
        };
        env_key
            .set_raw_value("Path", &reg_val)
            .map_err(|e| format!("Failed to update HKCU\\Environment\\Path: {e}"))?;
    } else {
        env_key
            .set_value("Path", &updated)
            .map_err(|e| format!("Failed to update HKCU\\Environment\\Path: {e}"))?;
    }

    // Broadcast WM_SETTINGCHANGE ("Environment") via .NET BCL without Add-Type/csc.exe
    // and without altering Path's REG_EXPAND_SZ registry value type.
    let _ = orbit_client_core::windows_acl::powershell5_command()
        .args([
            "-NoProfile",
            "-NonInteractive",
            "-WindowStyle",
            "Hidden",
            "-Command",
            "[Environment]::SetEnvironmentVariable('ORBIT_PATH_SYNC_PING','1','User'); [Environment]::SetEnvironmentVariable('ORBIT_PATH_SYNC_PING',$null,'User')",
        ])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();

    Ok(true)
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct InstallCliResult {
    /// "installed_and_added_to_path" | "already_on_path" | "installed_manual_path_required"
    pub status: String,
    pub installed_path: String,
    pub bin_dir: String,
    pub added_to_path: bool,
    pub already_on_path: bool,
    pub restart_shell_required: bool,
    pub message: String,
}

pub fn build_install_cli_result(
    bin_path: &Path,
    bin_dir: &Path,
    is_windows: bool,
    added_to_path: bool,
    already_on_path: bool,
) -> InstallCliResult {
    let installed_path = bin_path.display().to_string();
    let bin_dir_str = bin_dir.display().to_string();
    if is_windows {
        if added_to_path {
            InstallCliResult {
                status: "installed_and_added_to_path".to_string(),
                message: format!(
                    "Installed orbit CLI at {installed_path} and added {bin_dir_str} to user PATH (open a new terminal to use `orbit`)."
                ),
                installed_path,
                bin_dir: bin_dir_str,
                added_to_path: true,
                already_on_path: false,
                restart_shell_required: true,
            }
        } else {
            InstallCliResult {
                status: "already_on_path".to_string(),
                message: format!(
                    "Orbit CLI is ready at {installed_path} and {bin_dir_str} is already on user PATH."
                ),
                installed_path,
                bin_dir: bin_dir_str,
                added_to_path: false,
                already_on_path: true,
                restart_shell_required: false,
            }
        }
    } else if already_on_path {
        InstallCliResult {
            status: "already_on_path".to_string(),
            message: format!("Orbit CLI is installed at {installed_path} and already on PATH."),
            installed_path,
            bin_dir: bin_dir_str,
            added_to_path: false,
            already_on_path: true,
            restart_shell_required: false,
        }
    } else {
        InstallCliResult {
            status: "installed_manual_path_required".to_string(),
            message: format!(
                "Installed orbit CLI at {installed_path}. Add `export PATH=\"$HOME/.local/bin:$PATH\"` to your shell profile if not already present."
            ),
            installed_path,
            bin_dir: bin_dir_str,
            added_to_path: false,
            already_on_path: false,
            restart_shell_required: false,
        }
    }
}

#[tauri::command]
pub async fn install_cli_to_path() -> Result<InstallCliResult, String> {
    tokio::task::spawn_blocking(move || -> Result<InstallCliResult, String> {
        ensure_bundled_sidecar_installed()?;
        let bin_path = local_cli_binary_path()
            .ok_or_else(|| "Unable to resolve user home directory for orbit CLI".to_string())?;
        if !bin_path.is_file() {
            return Err(format!(
                "Orbit CLI binary was not found at {} and no bundled sidecar is available in this build.",
                bin_path.display()
            ));
        }
        let bin_dir = bin_path
            .parent()
            .ok_or_else(|| "Unable to determine orbit CLI directory".to_string())?;

        #[cfg(target_os = "windows")]
        {
            let added = add_dir_to_windows_user_path(bin_dir)?;
            Ok(build_install_cli_result(
                &bin_path, bin_dir, true, added, !added,
            ))
        }

        #[cfg(not(target_os = "windows"))]
        {
            let on_path = std::env::var("PATH")
                .ok()
                .is_some_and(|p| path_entries_contain_dir(&p, bin_dir, false));
            Ok(build_install_cli_result(
                &bin_path, bin_dir, false, false, on_path,
            ))
        }
    })
    .await
    .map_err(|e| format!("install_cli_to_path worker failed: {e}"))?
}

fn read_autostart_enabled(app: &AppHandle, fallback: bool) -> bool {
    app.autolaunch().is_enabled().unwrap_or(fallback)
}

#[tauri::command]
pub fn get_desktop_shell_prefs(app: AppHandle) -> Result<DesktopShellPrefs, String> {
    let persisted = default_shell_prefs_path()
        .and_then(|p| load_persisted_shell_prefs(&p))
        .unwrap_or_default();
    if let Some(state) = app.try_state::<ShellPrefsState>() {
        state.set_close_to_tray(persisted.close_to_tray);
    }
    let launch_at_login = read_autostart_enabled(&app, persisted.launch_at_login);
    Ok(DesktopShellPrefs {
        close_to_tray: persisted.close_to_tray,
        launch_at_login,
        cli_on_path: is_cli_on_path(),
        platform: current_platform_name().to_string(),
    })
}

#[tauri::command]
pub fn set_desktop_shell_prefs(
    app: AppHandle,
    close_to_tray: Option<bool>,
    launch_at_login: Option<bool>,
) -> Result<DesktopShellPrefs, String> {
    let path = default_shell_prefs_path()
        .ok_or_else(|| "Unable to resolve ORBIT_HOME for desktop shell preferences".to_string())?;
    let mut persisted = load_persisted_shell_prefs(&path).unwrap_or_default();

    if let Some(enabled) = close_to_tray {
        persisted.close_to_tray = enabled;
        if let Some(state) = app.try_state::<ShellPrefsState>() {
            state.set_close_to_tray(enabled);
        }
    }

    if let Some(enabled) = launch_at_login {
        let manager = app.autolaunch();
        if enabled {
            manager
                .enable()
                .map_err(|e| format!("Failed to enable launch at login: {e}"))?;
        } else {
            manager
                .disable()
                .map_err(|e| format!("Failed to disable launch at login: {e}"))?;
        }
        persisted.launch_at_login = enabled;
    }

    save_persisted_shell_prefs(&path, persisted)?;

    let effective_autostart = read_autostart_enabled(&app, persisted.launch_at_login);
    Ok(DesktopShellPrefs {
        close_to_tray: persisted.close_to_tray,
        launch_at_login: effective_autostart,
        cli_on_path: is_cli_on_path(),
        platform: current_platform_name().to_string(),
    })
}

/// Apply a matching initial background color and DWM theme before showing the main window
/// so Windows cold startup avoids a white/dark flash (`W-P1-08`).
pub fn apply_window_theme_and_background(window: &WebviewWindow, theme: Option<tauri::Theme>) {
    let _ = window.set_theme(theme);
    let resolved_dark = match theme {
        Some(tauri::Theme::Dark) => true,
        Some(tauri::Theme::Light) => false,
        _ => window
            .theme()
            .map(|t| t == tauri::Theme::Dark)
            .unwrap_or(true),
    };
    let bg = if resolved_dark {
        tauri::window::Color(18, 19, 24, 255)
    } else {
        tauri::window::Color(250, 250, 251, 255)
    };
    let _ = window.set_background_color(Some(bg));
}

pub fn reveal_main_window_impl(app: &AppHandle) -> Result<(), String> {
    MAIN_WINDOW_REVEALED.store(true, Ordering::SeqCst);
    let win = app
        .get_webview_window("main")
        .ok_or_else(|| "main window not found".to_string())?;
    let _ = win.show();
    let _ = win.set_focus();
    Ok(())
}

/// Spawns a 1200ms watchdog on Windows that guarantees the main window always reveals
/// even if frontend bootstrap stalls or skips calling `reveal_main_window`.
#[cfg(target_os = "windows")]
pub fn schedule_windows_reveal_watchdog(app: &AppHandle) {
    let handle = app.clone();
    tauri::async_runtime::spawn(async move {
        tokio::time::sleep(std::time::Duration::from_millis(WINDOWS_REVEAL_WATCHDOG_MS)).await;
        if !MAIN_WINDOW_REVEALED.load(Ordering::SeqCst) {
            tracing::debug!("Windows main window reveal watchdog triggered");
            let _ = reveal_main_window_impl(&handle);
        }
    });
}

#[tauri::command]
pub fn reveal_main_window(app: AppHandle) -> Result<(), String> {
    reveal_main_window_impl(&app)
}

#[tauri::command]
pub fn toggle_window_fullscreen(window: WebviewWindow) -> Result<bool, String> {
    let is_full = window
        .is_fullscreen()
        .map_err(|e| format!("Failed to read fullscreen state: {e}"))?;
    let next = !is_full;
    window
        .set_fullscreen(next)
        .map_err(|e| format!("Failed to update fullscreen state: {e}"))?;
    Ok(next)
}

#[tauri::command]
pub async fn open_system_microphone_settings() -> Result<(), String> {
    tokio::task::spawn_blocking(move || -> Result<(), String> {
        #[cfg(target_os = "windows")]
        {
            use std::os::windows::process::CommandExt;
            use std::process::{Command, Stdio};
            const CREATE_NO_WINDOW: u32 = 0x0800_0000;
            Command::new("explorer.exe")
                .arg("ms-settings:privacy-microphone")
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .creation_flags(CREATE_NO_WINDOW)
                .spawn()
                .map_err(|e| format!("Failed to open Windows microphone privacy settings: {e}"))?;
            Ok(())
        }
        #[cfg(target_os = "macos")]
        {
            use std::process::{Command, Stdio};
            Command::new("open")
                .arg("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()
                .map_err(|e| format!("Failed to open macOS microphone privacy settings: {e}"))?;
            Ok(())
        }
        #[cfg(all(not(target_os = "windows"), not(target_os = "macos")))]
        {
            use std::process::{Command, Stdio};
            let candidates: [(&str, &[&str]); 3] = [
                ("gnome-control-center", &["sound"]),
                ("systemsettings", &["kcm_pulseaudio"]),
                ("pavucontrol", &[]),
            ];
            for (bin, args) in candidates {
                if Command::new(bin)
                    .args(args)
                    .stdin(Stdio::null())
                    .stdout(Stdio::null())
                    .stderr(Stdio::null())
                    .spawn()
                    .is_ok()
                {
                    return Ok(());
                }
            }
            Err(
                "Could not locate system audio settings automatically. Please open your desktop environment's Sound / Microphone settings."
                    .to_string(),
            )
        }
    })
    .await
    .map_err(|e| format!("open_system_microphone_settings worker failed: {e}"))?
}

/// Safe document-creation init script injected on Windows release builds (`W-P1-12`)
/// to block WebView2 browser defaults (`F5`/`F7`/`Ctrl+R`/`Ctrl+U`/`Ctrl+P`/`Alt+Left/Right`
/// and non-editable browser context menus) before React boots, without requiring `unsafe` COM.
#[cfg(any(all(target_os = "windows", not(debug_assertions)), test))]
pub fn windows_webview2_hardening_init_script() -> &'static str {
    r#"(function(){
  if (window.__orbitWebView2Hardened) return;
  var proto = window.location && window.location.protocol;
  var host = window.location && window.location.hostname;
  var isOrbitUi = proto === 'tauri:' || host === 'tauri.localhost' || host === 'localhost' || host === '127.0.0.1';
  if (!isOrbitUi) return;
  window.__orbitWebView2Hardened = true;

  window.addEventListener('keydown', function(e) {
    var key = e.key || '';
    if (e.isComposing || key === 'Process' || e.keyCode === 229) return;
    var lower = key.toLowerCase();
    var ctrlOnly = e.ctrlKey && !e.altKey && !e.metaKey && !e.shiftKey;
    var altOnly = e.altKey && !e.ctrlKey && !e.metaKey && !e.shiftKey;
    var target = e.target;
    var inXterm = target && target.nodeType === 1 && typeof target.closest === 'function' && !!target.closest('.xterm');

    if (
      key === 'F5' ||
      key === 'F7' ||
      key === 'BrowserBack' ||
      key === 'BrowserForward' ||
      key === 'BrowserRefresh' ||
      (ctrlOnly && lower === 'u') ||
      (ctrlOnly && lower === 'r' && !inXterm) ||
      (ctrlOnly && lower === 'p' && !inXterm && !window.__orbitDesktopGuardsActive) ||
      (altOnly && (key === 'ArrowLeft' || key === 'ArrowRight'))
    ) {
      e.preventDefault();
    }
  }, true);

  window.addEventListener('contextmenu', function(e) {
    var target = e.target;
    if (target && target.nodeType === 1) {
      var el = target;
      if (
        el.isContentEditable ||
        (typeof el.closest === 'function' && el.closest('input, textarea, [contenteditable="true"], [contenteditable=""], .xterm, [data-orbit-context-menu]'))
      ) {
        return;
      }
    }
    e.preventDefault();
  }, true);
})();"#
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn windows_path_deduplication_is_case_and_slash_insensitive() {
        let dir = Path::new(r"C:\Users\Alice\.local\bin");
        assert!(path_entries_contain_dir(
            r"C:\Windows\System32;c:\users\alice\.local\bin\;C:\Tools",
            dir,
            true
        ));
        assert!(path_entries_contain_dir(
            r#"C:\Windows;"C:/Users/Alice/.local/bin""#,
            dir,
            true
        ));
        assert!(!path_entries_contain_dir(
            r"C:\Windows\System32;C:\Users\Alice\.cargo\bin",
            dir,
            true
        ));

        let (updated, added) = append_dir_to_path_value(r"C:\Windows\System32;C:\Tools", dir, true);
        assert!(added);
        assert_eq!(
            updated,
            r"C:\Windows\System32;C:\Tools;C:\Users\Alice\.local\bin"
        );

        let (unchanged, added_again) = append_dir_to_path_value(&updated, dir, true);
        assert!(!added_again);
        assert_eq!(unchanged, updated);
    }

    #[test]
    fn posix_path_deduplication_handles_trailing_slash() {
        let dir = Path::new("/home/alice/.local/bin");
        assert!(path_entries_contain_dir(
            "/usr/bin:/home/alice/.local/bin/:/bin",
            dir,
            false
        ));
        let (updated, added) = append_dir_to_path_value("/usr/bin:/bin", dir, false);
        assert!(added);
        assert_eq!(updated, "/usr/bin:/bin:/home/alice/.local/bin");
    }

    #[test]
    fn persisted_shell_prefs_roundtrip_atomically() {
        let dir = std::env::temp_dir().join(format!(
            "orbit-shell-prefs-test-{}-{}",
            std::process::id(),
            NEXT_PREFS_TMP_SEQ.fetch_add(1, Ordering::Relaxed)
        ));
        let path = dir.join(SHELL_PREFS_FILENAME);
        let prefs = PersistedShellPrefs {
            close_to_tray: false,
            launch_at_login: true,
        };
        save_persisted_shell_prefs(&path, prefs).expect("save prefs");
        assert_eq!(load_persisted_shell_prefs(&path), Some(prefs));
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn webview2_hardening_script_blocks_browser_defaults() {
        let js = windows_webview2_hardening_init_script();
        for token in [
            "e.isComposing",
            "key === 'Process'",
            "e.keyCode === 229",
            "e.ctrlKey && !e.altKey && !e.metaKey && !e.shiftKey",
            "e.altKey && !e.ctrlKey && !e.metaKey && !e.shiftKey",
            "__orbitDesktopGuardsActive",
            "F5",
            "F7",
            "ArrowLeft",
            "ArrowRight",
            "contextmenu",
            "isContentEditable",
        ] {
            assert!(
                js.contains(token),
                "hardening script missing guard for {token}"
            );
        }
    }

    #[test]
    fn install_cli_result_emits_structured_status_for_all_variants() {
        let win_bin = Path::new(r"C:\Users\Alice\.local\bin\orbit.exe");
        let win_dir = Path::new(r"C:\Users\Alice\.local\bin");
        let win_added = build_install_cli_result(win_bin, win_dir, true, true, false);
        assert_eq!(win_added.status, "installed_and_added_to_path");
        assert!(win_added.added_to_path);
        assert!(!win_added.already_on_path);
        assert!(win_added.restart_shell_required);
        assert_eq!(win_added.installed_path, win_bin.display().to_string());
        assert_eq!(win_added.bin_dir, win_dir.display().to_string());
        assert!(!win_added.message.is_empty());

        let win_already = build_install_cli_result(win_bin, win_dir, true, false, true);
        assert_eq!(win_already.status, "already_on_path");
        assert!(!win_already.added_to_path);
        assert!(win_already.already_on_path);
        assert!(!win_already.restart_shell_required);

        let unix_bin = Path::new("/home/alice/.local/bin/orbit");
        let unix_dir = Path::new("/home/alice/.local/bin");
        let unix_already = build_install_cli_result(unix_bin, unix_dir, false, false, true);
        assert_eq!(unix_already.status, "already_on_path");
        assert!(!unix_already.added_to_path);
        assert!(unix_already.already_on_path);
        assert!(!unix_already.restart_shell_required);

        let unix_manual = build_install_cli_result(unix_bin, unix_dir, false, false, false);
        assert_eq!(unix_manual.status, "installed_manual_path_required");
        assert!(!unix_manual.added_to_path);
        assert!(!unix_manual.already_on_path);
        assert!(!unix_manual.restart_shell_required);
        assert_eq!(unix_manual.installed_path, "/home/alice/.local/bin/orbit");
        assert_eq!(unix_manual.bin_dir, "/home/alice/.local/bin");

        let json = serde_json::to_value(&unix_manual).expect("serialize InstallCliResult");
        for key in [
            "status",
            "installed_path",
            "bin_dir",
            "added_to_path",
            "already_on_path",
            "restart_shell_required",
            "message",
        ] {
            assert!(json.get(key).is_some(), "missing JSON field {key}");
        }
    }
}
