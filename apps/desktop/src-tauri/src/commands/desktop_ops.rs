//! Desktop OS operations: external editors, file pickers, external URLs, browser popout,
//! clipboard images, attachments, window theme/tray, QR/diagram/markdown rendering,
//! local diagnostics/readiness, sandbox/audit/IDE migration, and system audio inputs.

use orbit_client_core::contract::{AuditChainExportView, RenderDiagramRequest, RenderDiagramView};
use orbit_client_core::desktop_ops::{
    ExternalEditorInfo, ExternalEditorKind, LocalMachineInfo, SshHostItem, StagedAttachmentInfo,
    detect_installed_editors, discover_user_ssh_hosts, inspect_local_machine_info,
    open_external_url, open_in_external_editor, open_local_file_externally as open_local_file_os,
    pick_local_directory,
};
use orbit_client_core::render::{RichBlockView, parse_markdown_blocks};
use orbit_protocol::{AuditChainVerification, MigrationConflict, SandboxPolicy};
use orbit_providers::{
    ProviderReadinessInfo, probe_local_provider_readiness as run_local_provider_readiness_probe,
};
use tauri::{AppHandle, Manager, State, Url, WebviewUrl, WebviewWindowBuilder};

use crate::commands::{core_async, core_blocking_try, run_blocking, run_blocking_try};
use crate::{DesktopAppState, next_unique_local_tag, qr, tray, zoom};

// --- Window Theme & System Tray ---

#[tauri::command]
pub fn set_window_theme(app: AppHandle, state: State<'_, DesktopAppState>, theme: Option<String>) {
    let target = match theme.as_deref() {
        Some("dark") => Some(tauri::Theme::Dark),
        Some("light") => Some(tauri::Theme::Light),
        _ => None,
    };
    state.set_window_theme_override(target);
    for win in app.webview_windows().values() {
        let _ = win.set_theme(target);
    }
}

#[tauri::command]
pub fn focus_main_window(app: AppHandle) -> Result<(), String> {
    tray::focus_main_window_impl(&app)
}

#[tauri::command]
pub fn update_tray_status(
    app: AppHandle,
    tray_state: State<'_, tray::TrayMenuState>,
    running_count: u32,
    pending_approvals: u32,
) -> Result<(), String> {
    tray::update_tray_status_impl(&app, &tray_state, running_count, pending_approvals)
}

// --- Local OS Discovery, External Open & File Picker ---

#[tauri::command]
pub async fn get_local_machine_info() -> Result<LocalMachineInfo, String> {
    run_blocking("get_local_machine_info", inspect_local_machine_info).await
}

#[tauri::command]
pub async fn probe_local_provider_readiness() -> Result<Vec<ProviderReadinessInfo>, String> {
    run_blocking(
        "probe_local_provider_readiness",
        run_local_provider_readiness_probe,
    )
    .await
}

#[tauri::command]
pub async fn list_ssh_hosts() -> Result<Vec<SshHostItem>, String> {
    run_blocking("list_ssh_hosts", discover_user_ssh_hosts).await
}

#[tauri::command]
pub async fn list_external_editors() -> Result<Vec<ExternalEditorInfo>, String> {
    run_blocking("list_external_editors", detect_installed_editors).await
}

#[tauri::command]
pub async fn open_in_editor(
    editor: ExternalEditorKind,
    cwd: String,
    ssh_target: Option<String>,
) -> Result<(), String> {
    run_blocking_try("open_in_editor", move || {
        open_in_external_editor(editor, &cwd, ssh_target.as_deref())
    })
    .await
}

#[tauri::command]
pub async fn pick_project_folder(initial_dir: Option<String>) -> Result<Option<String>, String> {
    run_blocking_try("pick_project_folder", move || {
        pick_local_directory(initial_dir.as_deref())
    })
    .await
}

/// Async command to avoid Windows WebView2 deadlocks when building a secondary window.
/// Applies explicit window theme override and invokes `zoom::inherit` (which excludes
/// `orbit-browser-*` windows from Orbit UI zoom sync per `docs/design/desktop-design-system.md`).
#[tauri::command]
pub async fn open_browser_popout_window(
    app: AppHandle,
    state: State<'_, DesktopAppState>,
    url: String,
    title: Option<String>,
) -> Result<(), String> {
    let trimmed = url.trim();
    let parsed = Url::parse(trimmed).map_err(|e| format!("Invalid URL `{trimmed}`: {e}"))?;
    if !matches!(parsed.scheme(), "http" | "https") {
        return Err("Only http:// and https:// URLs are supported".into());
    }

    let label = next_unique_local_tag("orbit-browser");
    let win_title = title
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(trimmed);
    let explicit_theme = state.window_theme_override();

    let window = WebviewWindowBuilder::new(&app, label, WebviewUrl::External(parsed))
        .title(win_title)
        .theme(explicit_theme)
        .inner_size(1120.0, 760.0)
        .min_inner_size(420.0, 360.0)
        .on_navigation(|target| matches!(target.scheme(), "http" | "https" | "about"))
        .build()
        .map_err(|e| format!("Failed to open browser window: {e}"))?;
    zoom::inherit(&window);

    Ok(())
}

#[tauri::command]
pub async fn open_external_browser_url(url: String) -> Result<(), String> {
    let trimmed = url.trim();
    let parsed = Url::parse(trimmed).map_err(|e| format!("Invalid URL `{trimmed}`: {e}"))?;
    if !matches!(parsed.scheme(), "http" | "https") {
        return Err("Only http:// and https:// URLs can be opened externally".into());
    }
    let url_str = parsed.into();
    run_blocking_try("open_external_browser_url", move || {
        let target: String = url_str;
        open_external_url(&target)
    })
    .await
}

core_blocking_try! {
    open_local_file_externally(host_id: String, cwd: String, path: String) -> () => |c| {
        if !c.is_local_host(&host_id) {
            return Err("Only files on the local host can be opened externally".to_string());
        }
        let authorized_cwd =
            c.resolve_registered_local_cwd_for_external_open(&host_id, &cwd, &path);
        open_local_file_os(authorized_cwd.as_deref(), &path)
    };
}

// --- Pure-Rust Rendering & QR ---

#[tauri::command]
pub async fn render_qr_svg(content: String) -> Result<String, String> {
    run_blocking_try("render_qr_svg", move || qr::render_qr_svg_string(&content)).await
}

#[tauri::command]
pub async fn render_diagram(req: RenderDiagramRequest) -> RenderDiagramView {
    let kind = req.kind;
    let theme = req.theme;
    match tokio::task::spawn_blocking(move || orbit_client_core::diagram::render_diagram(&req))
        .await
    {
        Ok(view) => view,
        Err(err) => RenderDiagramView {
            kind,
            theme,
            svg: None,
            width: 0.0,
            height: 0.0,
            error: Some(err.to_string()),
            diagram_type_label: None,
        },
    }
}

#[tauri::command]
pub async fn parse_markdown_preview(
    markdown: String,
    streaming: bool,
) -> Result<Vec<RichBlockView>, String> {
    run_blocking("parse_markdown_preview", move || {
        parse_markdown_blocks(&markdown, streaming)
    })
    .await
}

// --- Clipboard Images & Binary Attachment Uploads ---

pub(crate) fn decode_percent_utf8(raw: &str) -> String {
    let bytes = raw.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%'
            && i + 2 < bytes.len()
            && let (Some(hi), Some(lo)) = (
                char::from(bytes[i + 1]).to_digit(16),
                char::from(bytes[i + 2]).to_digit(16),
            )
        {
            out.push(((hi << 4) | lo) as u8);
            i += 3;
            continue;
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8(out).unwrap_or_else(|e| String::from_utf8_lossy(e.as_bytes()).into_owned())
}

#[derive(Debug, Clone, serde::Serialize)]
pub struct ClipboardImagePayload {
    pub filename: String,
    pub mime_type: String,
    pub data_b64: String,
}

#[cfg(target_os = "linux")]
const MAX_CLIPBOARD_IMAGE_BYTES: usize = 25 * 1024 * 1024;
#[cfg(target_os = "linux")]
const MAX_CLIPBOARD_URI_IMAGES: usize = 10;

#[cfg(target_os = "linux")]
fn image_mime_for_extension(ext_lower: &str) -> Option<&'static str> {
    match ext_lower {
        "png" => Some("image/png"),
        "jpg" | "jpeg" => Some("image/jpeg"),
        "webp" => Some("image/webp"),
        "gif" => Some("image/gif"),
        "bmp" => Some("image/bmp"),
        "svg" => Some("image/svg+xml"),
        "avif" => Some("image/avif"),
        "ico" => Some("image/x-icon"),
        _ => None,
    }
}

#[cfg(target_os = "linux")]
fn read_linux_gtk_clipboard_images() -> Vec<ClipboardImagePayload> {
    use std::fs;

    use base64::Engine as _;

    let clipboard = gtk::Clipboard::get(&gdk::SELECTION_CLIPBOARD);
    let Some(targets) = clipboard.wait_for_targets() else {
        return Vec::new();
    };
    let target_names: Vec<String> = targets.iter().map(|a| a.name().to_string()).collect();

    // 1. Prefer raw encoded image MIME targets directly so PNG/JPEG/WebP/GIF bytes are preserved verbatim.
    const PREFERRED_MIMES: [(&str, &str); 5] = [
        ("image/png", "png"),
        ("image/jpeg", "jpg"),
        ("image/webp", "webp"),
        ("image/gif", "gif"),
        ("image/bmp", "bmp"),
    ];
    for (mime, ext) in PREFERRED_MIMES {
        if target_names
            .iter()
            .any(|name| name.eq_ignore_ascii_case(mime))
        {
            let atom = gdk::Atom::intern(mime);
            if let Some(sel) = clipboard.wait_for_contents(&atom) {
                let bytes = sel.data();
                if !bytes.is_empty() && bytes.len() <= MAX_CLIPBOARD_IMAGE_BYTES {
                    return vec![ClipboardImagePayload {
                        filename: format!("clipboard-image.{ext}"),
                        mime_type: mime.to_string(),
                        data_b64: base64::engine::general_purpose::STANDARD.encode(bytes),
                    }];
                }
            }
        }
    }

    // 2. Fallback to GdkPixbuf conversion (e.g., TIFF / X11 pixmap / BMP variants) -> PNG.
    let has_any_image_target = target_names
        .iter()
        .any(|name| name.to_ascii_lowercase().starts_with("image/"));
    if has_any_image_target
        && let Some(pixbuf) = clipboard.wait_for_image()
        && let Ok(bytes) = pixbuf.save_to_bufferv("png", &[])
        && !bytes.is_empty()
        && bytes.len() <= MAX_CLIPBOARD_IMAGE_BYTES
    {
        return vec![ClipboardImagePayload {
            filename: "clipboard-image.png".to_string(),
            mime_type: "image/png".to_string(),
            data_b64: base64::engine::general_purpose::STANDARD.encode(bytes),
        }];
    }

    // 3. Support image files copied from Linux file managers (`text/uri-list` / `x-special/gnome-copied-files`).
    let has_uri_target = target_names.iter().any(|name| {
        name.eq_ignore_ascii_case("text/uri-list")
            || name.eq_ignore_ascii_case("x-special/gnome-copied-files")
    });
    if has_uri_target {
        let mut out = Vec::new();
        for uri in clipboard.wait_for_uris() {
            if out.len() >= MAX_CLIPBOARD_URI_IMAGES {
                break;
            }
            let raw_uri = uri.trim();
            let Some(encoded_path) = raw_uri.strip_prefix("file://") else {
                continue;
            };
            // Strip optional `localhost` authority (`file://localhost/path`)
            let encoded_path = encoded_path
                .strip_prefix("localhost/")
                .map(|rest| format!("/{rest}"))
                .unwrap_or_else(|| encoded_path.to_string());
            let decoded_path = decode_percent_utf8(&encoded_path);
            let path = std::path::Path::new(&decoded_path);
            let Ok(meta) = fs::metadata(path) else {
                continue;
            };
            if !meta.is_file() || meta.len() == 0 || meta.len() > MAX_CLIPBOARD_IMAGE_BYTES as u64 {
                continue;
            }
            let Some(ext) = path
                .extension()
                .and_then(|e| e.to_str())
                .map(|e| e.to_ascii_lowercase())
            else {
                continue;
            };
            let Some(mime) = image_mime_for_extension(&ext) else {
                continue;
            };
            let Ok(bytes) = fs::read(path) else {
                continue;
            };
            if bytes.is_empty() || bytes.len() > MAX_CLIPBOARD_IMAGE_BYTES {
                continue;
            }
            let filename = path
                .file_name()
                .and_then(|n| n.to_str())
                .filter(|n| !n.trim().is_empty())
                .map(ToOwned::to_owned)
                .unwrap_or_else(|| format!("clipboard-image.{ext}"));
            out.push(ClipboardImagePayload {
                filename,
                mime_type: mime.to_string(),
                data_b64: base64::engine::general_purpose::STANDARD.encode(bytes),
            });
        }
        return out;
    }

    Vec::new()
}

/// Reads images from the native Linux GTK clipboard, bypassing WebKitGTK's `DataTransfer::allowsFileAccess()`
/// restriction (CVE-2025-13947 regression) that leaves `e.clipboardData.items` empty for pasted images.
#[tauri::command]
pub async fn read_clipboard_images(app: AppHandle) -> Result<Vec<ClipboardImagePayload>, String> {
    #[cfg(target_os = "linux")]
    {
        let (tx, rx) = tokio::sync::oneshot::channel();
        app.run_on_main_thread(move || {
            let images = read_linux_gtk_clipboard_images();
            let _ = tx.send(images);
        })
        .map_err(|e| format!("Failed to dispatch GTK clipboard read: {e}"))?;

        match tokio::time::timeout(std::time::Duration::from_secs(3), rx).await {
            Ok(Ok(images)) => Ok(images),
            Ok(Err(_)) => Err("Clipboard reader channel closed".into()),
            Err(_) => Err("Timed out reading Linux clipboard".into()),
        }
    }
    #[cfg(not(target_os = "linux"))]
    {
        let _ = app;
        Ok(Vec::new())
    }
}

#[tauri::command]
pub async fn stage_host_attachment_bytes(
    request: tauri::ipc::Request<'_>,
    state: State<'_, DesktopAppState>,
) -> Result<StagedAttachmentInfo, String> {
    let bytes = match request.body() {
        tauri::ipc::InvokeBody::Raw(raw) => raw.clone(),
        tauri::ipc::InvokeBody::Json(_) => {
            return Err("Expected raw binary body for attachment upload".into());
        }
    };
    let host_id = request
        .headers()
        .get("x-orbit-host-id")
        .and_then(|v| v.to_str().ok())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| "Missing x-orbit-host-id header".to_string())?
        .to_string();
    let filename = request
        .headers()
        .get("x-orbit-filename")
        .and_then(|v| v.to_str().ok())
        .map(decode_percent_utf8)
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "attachment.bin".to_string());
    state
        .core
        .stage_attachment_on_host(&host_id, &filename, bytes)
        .await
}

// --- M3 Security, Audit Chain, Diagnostics & IDE Migration ---

core_async! {
    get_sandbox_config(host_id: String) -> Option<SandboxPolicy>
        => |c| c.get_sandbox_config(&host_id);
    update_sandbox_config(host_id: String, sandbox_policy: Option<SandboxPolicy>) -> Option<SandboxPolicy>
        => |c| c.update_sandbox_config(&host_id, sandbox_policy);
    get_audit_chain_status(host_id: String) -> AuditChainVerification
        => |c| c.get_audit_chain_status(&host_id);
    export_audit_chain(host_id: String, after_seq: Option<u64>) -> AuditChainExportView
        => |c| c.export_audit_chain(&host_id, after_seq.unwrap_or(0));
    export_diagnostic_bundle(host_id: String) -> serde_json::Value
        => |c| c.export_diagnostic_bundle(&host_id);
    inspect_external_ide_migration(
        host_id: String,
        source: Option<String>,
        cwd: Option<String>,
        conflict: Option<MigrationConflict>
    ) -> serde_json::Value => |c| c.inspect_external_ide_migration(&host_id, source, cwd, conflict.unwrap_or_default());
    execute_external_ide_migration(
        host_id: String,
        source: Option<String>,
        cwd: Option<String>,
        conflict: Option<MigrationConflict>
    ) -> serde_json::Value => |c| c.execute_external_ide_migration(&host_id, source, cwd, conflict.unwrap_or_default());
}

// --- System Audio Input Discovery ---

#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize)]
pub struct SystemAudioInputDevice {
    pub name: String,
    pub is_default: bool,
    pub transport: Option<String>,
}

#[cfg(any(target_os = "macos", test))]
fn normalize_macos_audio_transport(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    let stripped = trimmed
        .strip_prefix("coreaudio_device_type_")
        .unwrap_or(trimmed);
    if stripped.is_empty() {
        None
    } else {
        Some(stripped.to_string())
    }
}

#[cfg(any(target_os = "macos", test))]
fn parse_macos_audio_inputs(json: &str) -> Vec<SystemAudioInputDevice> {
    let Ok(root) = serde_json::from_str::<serde_json::Value>(json) else {
        return Vec::new();
    };
    let Some(groups) = root.get("SPAudioDataType").and_then(|v| v.as_array()) else {
        return Vec::new();
    };

    let mut out: Vec<SystemAudioInputDevice> = Vec::new();
    for group in groups {
        let Some(items) = group.get("_items").and_then(|v| v.as_array()) else {
            continue;
        };
        for item in items {
            let has_input = item
                .get("coreaudio_device_input")
                .and_then(|v| v.as_u64().or_else(|| v.as_f64().map(|n| n as u64)))
                .is_some_and(|channels| channels > 0);
            if !has_input {
                continue;
            }
            let Some(name) = item
                .get("_name")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
            else {
                continue;
            };
            let is_default = item
                .get("coreaudio_default_audio_input_device")
                .and_then(|v| v.as_str())
                .is_some_and(|v| v.eq_ignore_ascii_case("spaudio_yes"));
            let transport = item
                .get("coreaudio_device_transport")
                .and_then(|v| v.as_str())
                .and_then(normalize_macos_audio_transport);

            if let Some(existing) = out
                .iter_mut()
                .find(|entry| entry.name.eq_ignore_ascii_case(name))
            {
                existing.is_default |= is_default;
                if existing.transport.is_none() {
                    existing.transport = transport;
                }
            } else {
                out.push(SystemAudioInputDevice {
                    name: name.to_string(),
                    is_default,
                    transport,
                });
            }
        }
    }

    out
}

#[tauri::command]
pub async fn list_system_audio_inputs() -> Vec<SystemAudioInputDevice> {
    #[cfg(target_os = "macos")]
    {
        let output = tokio::time::timeout(
            std::time::Duration::from_secs(3),
            tokio::process::Command::new("/usr/sbin/system_profiler")
                .args(["SPAudioDataType", "-json"])
                .output(),
        )
        .await;
        match output {
            Ok(Ok(out)) if out.status.success() => {
                let text = String::from_utf8_lossy(&out.stdout);
                parse_macos_audio_inputs(&text)
            }
            _ => Vec::new(),
        }
    }
    #[cfg(not(target_os = "macos"))]
    {
        Vec::new()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_macos_audio_inputs_extracts_bluetooth_and_builtin_mics_only() {
        let sample = r#"{
          "SPAudioDataType": [
            {
              "_items": [
                {
                  "_name": "DELL S2721DGF",
                  "coreaudio_device_output": 2,
                  "coreaudio_device_transport": "coreaudio_device_type_hdmi"
                },
                {
                  "_name": "MacBook Pro麦克风",
                  "coreaudio_device_input": 1,
                  "coreaudio_device_transport": "coreaudio_device_type_builtin"
                },
                {
                  "_name": "Xiaomi Buds 6",
                  "coreaudio_default_audio_input_device": "spaudio_yes",
                  "coreaudio_device_input": 1,
                  "coreaudio_device_transport": "coreaudio_device_type_bluetooth"
                },
                {
                  "_name": "Xiaomi Buds 6",
                  "coreaudio_default_audio_output_device": "spaudio_yes",
                  "coreaudio_device_output": 2,
                  "coreaudio_device_transport": "coreaudio_device_type_bluetooth"
                }
              ]
            }
          ]
        }"#;
        let parsed = parse_macos_audio_inputs(sample);
        assert_eq!(
            parsed,
            vec![
                SystemAudioInputDevice {
                    name: "MacBook Pro麦克风".to_string(),
                    is_default: false,
                    transport: Some("builtin".to_string()),
                },
                SystemAudioInputDevice {
                    name: "Xiaomi Buds 6".to_string(),
                    is_default: true,
                    transport: Some("bluetooth".to_string()),
                },
            ]
        );
        assert!(parse_macos_audio_inputs("not json").is_empty());
    }
}
