//! Pure-Rust Android Emulator Live Preview & Interactive Control Manager.

use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::Arc;
use std::time::Duration;

use base64::Engine as _;
use chrono::Utc;
use orbit_protocol::{
    AndroidActionRequest, AndroidDeviceSnapshot, AppPlatform, LiveFrameCodec, LiveStreamFrame,
};
use serde_json::{Value, json};
use tokio::io::AsyncReadExt;
use tokio::process::Command;
use tokio::sync::{Mutex, RwLock, mpsc, watch};

const MAX_FRAME_BYTES: usize = 6 * 1024 * 1024;
const ADB_CMD_TIMEOUT: Duration = Duration::from_secs(8);

#[derive(Debug, Clone)]
pub struct AndroidActionOutcome {
    pub status: AndroidDeviceSnapshot,
    pub ui_tree_json: Option<String>,
}

pub struct AndroidManager {
    adb_bin: RwLock<Option<String>>,
    cached_device: RwLock<Option<(String, u32, u32, String)>>,
    action_lock: Mutex<()>,
}

impl AndroidManager {
    pub fn new() -> Arc<Self> {
        let adb_bin = discover_adb_binary();
        Arc::new(Self {
            adb_bin: RwLock::new(adb_bin),
            cached_device: RwLock::new(None),
            action_lock: Mutex::new(()),
        })
    }

    async fn resolve_adb(&self) -> Option<String> {
        if let Some(cur) = self.adb_bin.read().await.clone() {
            return Some(cur);
        }
        let discovered = tokio::task::spawn_blocking(discover_adb_binary)
            .await
            .ok()
            .flatten();
        if let Some(ref p) = discovered {
            *self.adb_bin.write().await = Some(p.clone());
        }
        discovered
    }

    pub async fn status(&self, include_frame: bool) -> AndroidDeviceSnapshot {
        let adb = self.resolve_adb().await;
        let has_emulator_ctl = Path::new("/usr/local/bin/android-emulator").is_file();
        let Some(adb_bin) = adb else {
            return AndroidDeviceSnapshot {
                available: has_emulator_ctl,
                connected: false,
                serial: String::new(),
                width: 720,
                height: 1560,
                top_activity: String::new(),
                frame_mime: None,
                frame_base64: None,
                error: Some("No `adb` binary found on this host".to_string()),
                updated_at_ms: now_ms(),
            };
        };

        let Some(serial) = pick_connected_serial(&adb_bin).await else {
            return AndroidDeviceSnapshot {
                available: true,
                connected: false,
                serial: default_serial_hint(),
                width: 720,
                height: 1560,
                top_activity: String::new(),
                frame_mime: None,
                frame_base64: None,
                error: None,
                updated_at_ms: now_ms(),
            };
        };

        let (width, height) = query_screen_size(&adb_bin, &serial).await;
        let top_activity = query_top_activity(&adb_bin, &serial).await;
        *self.cached_device.write().await =
            Some((serial.clone(), width, height, top_activity.clone()));
        let (frame_mime, frame_base64, error) = if include_frame {
            match capture_device_frame(&adb_bin, &serial).await {
                Ok((mime, b64)) => (Some(mime), Some(b64), None),
                Err(e) => (None, None, Some(e)),
            }
        } else {
            (None, None, None)
        };

        AndroidDeviceSnapshot {
            available: true,
            connected: true,
            serial,
            width,
            height,
            top_activity,
            frame_mime,
            frame_base64,
            error,
            updated_at_ms: now_ms(),
        }
    }

    pub async fn execute_action(
        &self,
        action: AndroidActionRequest,
        include_frame: bool,
    ) -> Result<AndroidActionOutcome, String> {
        let _guard = self.action_lock.lock().await;
        let adb_bin = self
            .resolve_adb()
            .await
            .ok_or_else(|| "No `adb` binary found on this host".to_string())?;

        if matches!(action, AndroidActionRequest::EnsureStarted) {
            ensure_emulator_online(&adb_bin).await?;
            return Ok(AndroidActionOutcome {
                status: self.status(include_frame).await,
                ui_tree_json: None,
            });
        }

        let (serial, width, height, cached_activity) = if !include_frame
            && let Some(cached) = self.cached_device.read().await.clone()
        {
            cached
        } else {
            let serial = match pick_connected_serial(&adb_bin).await {
                Some(s) => s,
                None => {
                    ensure_emulator_online(&adb_bin).await?;
                    pick_connected_serial(&adb_bin)
                        .await
                        .ok_or_else(|| "No online Android device or emulator found".to_string())?
                }
            };
            let (w, h) = query_screen_size(&adb_bin, &serial).await;
            let act = self
                .cached_device
                .read()
                .await
                .as_ref()
                .map(|c| c.3.clone())
                .unwrap_or_default();
            *self.cached_device.write().await = Some((serial.clone(), w, h, act.clone()));
            (serial, w, h, act)
        };
        let mut ui_tree_json: Option<String> = None;

        match action {
            AndroidActionRequest::EnsureStarted | AndroidActionRequest::Screenshot => {}
            AndroidActionRequest::Tap { x, y } => {
                let px_x = norm_to_px(x, width);
                let px_y = norm_to_px(y, height);
                run_adb(
                    &adb_bin,
                    &serial,
                    &["shell", "input", "tap", &px_x.to_string(), &px_y.to_string()],
                    ADB_CMD_TIMEOUT,
                )
                .await?;
            }
            AndroidActionRequest::Swipe {
                x,
                y,
                to_x,
                to_y,
                duration_ms,
            } => {
                let x1 = norm_to_px(x, width);
                let y1 = norm_to_px(y, height);
                let x2 = norm_to_px(to_x, width);
                let y2 = norm_to_px(to_y, height);
                let dur = duration_ms.clamp(60, 3000);
                run_adb(
                    &adb_bin,
                    &serial,
                    &[
                        "shell",
                        "input",
                        "swipe",
                        &x1.to_string(),
                        &y1.to_string(),
                        &x2.to_string(),
                        &y2.to_string(),
                        &dur.to_string(),
                    ],
                    ADB_CMD_TIMEOUT,
                )
                .await?;
            }
            AndroidActionRequest::Wheel { x, y, delta_y } => {
                let cx = norm_to_px(x, width);
                let cy = norm_to_px(y, height) as i32;
                let max_span = (height as i32 * 45) / 100;
                let dist = ((delta_y * 1.4).round() as i32).clamp(-max_span, max_span);
                if dist.abs() >= 12 {
                    let y1 = cy.clamp(80, (height as i32 - 80).max(80));
                    let y2 = (y1 - dist).clamp(40, (height as i32 - 40).max(40));
                    run_adb(
                        &adb_bin,
                        &serial,
                        &[
                            "shell",
                            "input",
                            "swipe",
                            &cx.to_string(),
                            &y1.to_string(),
                            &cx.to_string(),
                            &y2.to_string(),
                            "160",
                        ],
                        ADB_CMD_TIMEOUT,
                    )
                    .await?;
                }
            }
            AndroidActionRequest::TypeText { text, submit } => {
                if text.chars().count() > 2_000 {
                    return Err("Android text input exceeds 2000-character limit".to_string());
                }
                type_text_on_android(&adb_bin, &serial, &text).await?;
                if submit {
                    run_adb(
                        &adb_bin,
                        &serial,
                        &["shell", "input", "keyevent", "66"],
                        ADB_CMD_TIMEOUT,
                    )
                    .await?;
                }
            }
            AndroidActionRequest::PressKey { key } => {
                let normalized = key.trim().to_ascii_uppercase();
                if normalized == "SELECT_ALL" || normalized == "SELECTALL" {
                    let _ = run_adb(
                        &adb_bin,
                        &serial,
                        &["shell", "input", "keycombination", "113", "29"],
                        ADB_CMD_TIMEOUT,
                    )
                    .await;
                } else {
                    let code = match normalized.as_str() {
                        "BACK" | "ANDROIDBACK" => "4",
                        "HOME" | "ANDROIDHOME" => "3",
                        "RECENTS" | "ANDROIDRECENTS" | "APP_SWITCH" => "187",
                        "ENTER" => "66",
                        "BACKSPACE" | "DEL" => "67",
                        "DELETE" | "FORWARD_DEL" => "112",
                        "TAB" => "61",
                        "ESCAPE" | "ESC" => "111",
                        "ARROWUP" | "ARROW_UP" | "UP" => "19",
                        "ARROWDOWN" | "ARROW_DOWN" | "DOWN" => "20",
                        "ARROWLEFT" | "ARROW_LEFT" | "LEFT" => "21",
                        "ARROWRIGHT" | "ARROW_RIGHT" | "RIGHT" => "22",
                        "MOVE_HOME" => "122",
                        "MOVE_END" => "123",
                        _ => return Err(format!("Unsupported Android key `{key}`")),
                    };
                    run_adb(
                        &adb_bin,
                        &serial,
                        &["shell", "input", "keyevent", code],
                        ADB_CMD_TIMEOUT,
                    )
                    .await?;
                }
            }
            AndroidActionRequest::OpenUrl { url } => {
                let resolved = rewrite_emulator_localhost_url(&url, &serial);
                let safe = resolved.replace('\'', "%27");
                let shell_cmd = format!("am start -a android.intent.action.VIEW -d '{safe}'");
                run_adb(&adb_bin, &serial, &["shell", &shell_cmd], ADB_CMD_TIMEOUT).await?;
            }
            AndroidActionRequest::UiTree => {
                ui_tree_json = Some(dump_ui_tree_json(&adb_bin, &serial, width, height).await?);
            }
        }

        if !include_frame && ui_tree_json.is_none() {
            return Ok(AndroidActionOutcome {
                status: AndroidDeviceSnapshot {
                    available: true,
                    connected: true,
                    serial,
                    width,
                    height,
                    top_activity: cached_activity,
                    frame_mime: None,
                    frame_base64: None,
                    error: None,
                    updated_at_ms: now_ms(),
                },
                ui_tree_json: None,
            });
        }

        if include_frame && ui_tree_json.is_none() {
            tokio::time::sleep(Duration::from_millis(90)).await;
        }

        Ok(AndroidActionOutcome {
            status: self.status(include_frame).await,
            ui_tree_json,
        })
    }

    /// Unified APP live video stream (Android H.264 `screenrecord` today; iOS Simulator ready).
    /// Runs until `stop_rx` signals `true` or the client channel closes, then terminates capture immediately.
    pub async fn run_live_stream(
        &self,
        stream_key: String,
        platform: AppPlatform,
        preferred_serial: Option<String>,
        _fps: u8,
        tx: mpsc::Sender<LiveStreamFrame>,
        stop_rx: watch::Receiver<bool>,
    ) {
        match platform {
            AppPlatform::Ios => {
                // Reserved for future macOS iOS Simulator (`xcrun simctl` / ScreenCaptureKit) streaming.
                tracing::debug!(stream_key = %stream_key, "iOS simulator live stream not yet attached on this host");
            }
            AppPlatform::Auto | AppPlatform::Android => {
                self.run_android_h264_stream(stream_key, preferred_serial, tx, stop_rx)
                    .await;
            }
        }
    }

    async fn run_android_h264_stream(
        &self,
        stream_key: String,
        preferred_serial: Option<String>,
        tx: mpsc::Sender<LiveStreamFrame>,
        mut stop_rx: watch::Receiver<bool>,
    ) {
        let Some(adb_bin) = self.resolve_adb().await else {
            return;
        };
        let serial = match preferred_serial
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            Some(s) if is_serial_online(&adb_bin, s).await => s.to_string(),
            _ => match pick_connected_serial(&adb_bin).await {
                Some(s) => s,
                None => return,
            },
        };
        let (width, height) = query_screen_size(&adb_bin, &serial).await;
        let top_activity = query_top_activity(&adb_bin, &serial).await;
        *self.cached_device.write().await =
            Some((serial.clone(), width, height, top_activity.clone()));

        // H.264 encoders require even dimensions; keep crisp resolution with low latency.
        let (enc_w, enc_h) = even_scaled_size(width, height, 1560);
        let size_arg = format!("{enc_w}x{enc_h}");
        let mut seq: u64 = 0;

        while !*stop_rx.borrow() && !tx.is_closed() {
            let mut cmd = Command::new(&adb_bin);
            if !serial.is_empty() {
                cmd.arg("-s").arg(&serial);
            }
            cmd.args([
                "exec-out",
                "screenrecord",
                "--output-format=h264",
                "--bit-rate=3000000",
                "--size",
                &size_arg,
                "-",
            ])
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .kill_on_drop(true);

            let Ok(mut child) = cmd.spawn() else {
                break;
            };
            let Some(mut stdout) = child.stdout.take() else {
                let _ = child.kill().await;
                break;
            };

            let mut buf: Vec<u8> = Vec::with_capacity(128 * 1024);
            let mut tmp = [0u8; 32 * 1024];
            let mut sps: Option<Vec<u8>> = None;
            let mut pps: Option<Vec<u8>> = None;
            let mut stream_closed = false;

            loop {
                tokio::select! {
                    biased;
                    changed = stop_rx.changed() => {
                        if changed.is_err() || *stop_rx.borrow() {
                            stream_closed = true;
                            break;
                        }
                    }
                    read_res = stdout.read(&mut tmp) => {
                        match read_res {
                            Ok(0) => break, // 180s screenrecord cap reached -> respawn seamlessly
                            Ok(n) => {
                                buf.extend_from_slice(&tmp[..n]);
                                let nalus = drain_annex_b_nalus(&mut buf);
                                for nalu in nalus {
                                    let Some(nal_type) = annex_b_nal_type(&nalu) else {
                                        continue;
                                    };
                                    match nal_type {
                                        7 => {
                                            sps = Some(nalu);
                                        }
                                        8 => {
                                            pps = Some(nalu);
                                        }
                                        5 => {
                                            // Keyframe (IDR): bundle SPS + PPS + IDR so WebCodecs VideoDecoder can decode immediately
                                            let mut au = Vec::with_capacity(
                                                sps.as_ref().map_or(0, Vec::len)
                                                    + pps.as_ref().map_or(0, Vec::len)
                                                    + nalu.len(),
                                            );
                                            if let Some(ref s) = sps {
                                                au.extend_from_slice(s);
                                            }
                                            if let Some(ref p) = pps {
                                                au.extend_from_slice(p);
                                            }
                                            au.extend_from_slice(&nalu);
                                            seq += 1;
                                            let frame = LiveStreamFrame {
                                                stream_key: stream_key.clone(),
                                                codec: LiveFrameCodec::H264AnnexB,
                                                width: enc_w,
                                                height: enc_h,
                                                seq,
                                                timestamp_ms: now_ms(),
                                                is_keyframe: true,
                                                data_base64: base64::engine::general_purpose::STANDARD.encode(&au),
                                                top_activity: Some(top_activity.clone()),
                                                url: None,
                                                platform: Some(AppPlatform::Android),
                                            };
                                            if tx.send(frame).await.is_err() {
                                                stream_closed = true;
                                                break;
                                            }
                                        }
                                        1 => {
                                            // Delta P-frame
                                            seq += 1;
                                            let frame = LiveStreamFrame {
                                                stream_key: stream_key.clone(),
                                                codec: LiveFrameCodec::H264AnnexB,
                                                width: enc_w,
                                                height: enc_h,
                                                seq,
                                                timestamp_ms: now_ms(),
                                                is_keyframe: false,
                                                data_base64: base64::engine::general_purpose::STANDARD.encode(&nalu),
                                                top_activity: None,
                                                url: None,
                                                platform: Some(AppPlatform::Android),
                                            };
                                            if tx.send(frame).await.is_err() {
                                                stream_closed = true;
                                                break;
                                            }
                                        }
                                        _ => {}
                                    }
                                }
                                if stream_closed {
                                    break;
                                }
                            }
                            Err(_) => break,
                        }
                    }
                }
            }

            let _ = child.kill().await;
            let _ = child.wait().await;
            if stream_closed {
                break;
            }
            tokio::time::sleep(Duration::from_millis(120)).await;
        }
    }
}

fn even_scaled_size(w: u32, h: u32, max_h: u32) -> (u32, u32) {
    let (rw, rh) = if h > max_h && h > 0 {
        let scale = f64::from(max_h) / f64::from(h);
        (((f64::from(w) * scale).round() as u32).max(2), max_h)
    } else {
        (w.max(2), h.max(2))
    };
    (rw & !1, rh & !1)
}

fn find_start_code(data: &[u8], from: usize) -> Option<(usize, usize)> {
    let mut i = from;
    while i + 3 < data.len() {
        if data[i] == 0 && data[i + 1] == 0 {
            if data[i + 2] == 1 {
                return Some((i, 3));
            }
            if data[i + 2] == 0 && data[i + 3] == 1 {
                return Some((i, 4));
            }
        }
        i += 1;
    }
    None
}

/// Extract all complete Annex-B NAL units from `buf`, leaving any trailing partial unit in `buf`.
fn drain_annex_b_nalus(buf: &mut Vec<u8>) -> Vec<Vec<u8>> {
    let mut out = Vec::new();
    let Some((first_pos, first_len)) = find_start_code(buf, 0) else {
        if buf.len() > 4 {
            let keep = buf.len() - 4;
            buf.drain(..keep);
        }
        return out;
    };
    let mut cur_start = first_pos;
    let mut search_from = first_pos + first_len;
    while let Some((next_pos, next_len)) = find_start_code(buf, search_from) {
        if next_pos > cur_start {
            out.push(buf[cur_start..next_pos].to_vec());
        }
        cur_start = next_pos;
        search_from = next_pos + next_len;
    }
    if cur_start > 0 {
        buf.drain(..cur_start);
    }
    out
}

fn annex_b_nal_type(nalu: &[u8]) -> Option<u8> {
    if nalu.len() >= 5 && nalu[0] == 0 && nalu[1] == 0 && nalu[2] == 0 && nalu[3] == 1 {
        Some(nalu[4] & 0x1F)
    } else if nalu.len() >= 4 && nalu[0] == 0 && nalu[1] == 0 && nalu[2] == 1 {
        Some(nalu[3] & 0x1F)
    } else {
        None
    }
}

fn now_ms() -> u64 {
    u64::try_from(Utc::now().timestamp_millis()).unwrap_or(0)
}

fn default_serial_hint() -> String {
    std::env::var("ANDROID_SERIAL").unwrap_or_else(|_| "127.0.0.1:5555".to_string())
}

fn norm_to_px(u: f64, limit: u32) -> u32 {
    if !u.is_finite() || limit <= 1 {
        return 0;
    }
    let clamped = u.clamp(0.0, 1.0);
    let max_idx = f64::from(limit.saturating_sub(1));
    (clamped * max_idx).round() as u32
}

fn rewrite_emulator_localhost_url(raw_url: &str, serial: &str) -> String {
    let trimmed = raw_url.trim();
    let is_emulator = serial.starts_with("127.0.0.1:")
        || serial.starts_with("emulator-")
        || serial.contains("android-");
    if !is_emulator {
        return trimmed.to_string();
    }
    for scheme in ["http://", "https://"] {
        if let Some(rest) = trimmed.strip_prefix(scheme) {
            for host in ["localhost", "127.0.0.1"] {
                if let Some(tail) = rest.strip_prefix(host)
                    && (tail.is_empty() || tail.starts_with(':') || tail.starts_with('/'))
                {
                    return format!("{scheme}10.0.2.2{tail}");
                }
            }
        }
    }
    trimmed.to_string()
}

fn discover_adb_binary() -> Option<String> {
    if let Ok(explicit) = std::env::var("ORBIT_ADB_BIN") {
        let p = PathBuf::from(explicit.trim());
        if p.is_file() {
            return Some(p.to_string_lossy().into_owned());
        }
    }
    let mut candidates = vec![
        PathBuf::from("/usr/bin/adb"),
        PathBuf::from("/opt/android-sdk/platform-tools/adb"),
        PathBuf::from("/usr/local/bin/adb"),
        PathBuf::from("/opt/homebrew/bin/adb"),
    ];
    if let Ok(home) = std::env::var("HOME") {
        let h = PathBuf::from(home);
        candidates.push(h.join("Library/Android/sdk/platform-tools/adb"));
        candidates.push(h.join("Android/Sdk/platform-tools/adb"));
    }
    if let Ok(path_var) = std::env::var("PATH") {
        for dir in std::env::split_paths(&path_var) {
            candidates.push(dir.join("adb"));
        }
    }
    candidates
        .into_iter()
        .find(|p| p.is_file())
        .map(|p| p.to_string_lossy().into_owned())
}

async fn run_adb(
    adb_bin: &str,
    serial: &str,
    args: &[&str],
    timeout: Duration,
) -> Result<Vec<u8>, String> {
    let mut cmd = Command::new(adb_bin);
    if !serial.is_empty() {
        cmd.arg("-s").arg(serial);
    }
    cmd.args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    let output = tokio::time::timeout(timeout, cmd.output())
        .await
        .map_err(|_| format!("adb command timed out: {}", args.join(" ")))?
        .map_err(|e| format!("failed to run adb: {e}"))?;
    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        return Err(format!(
            "adb `{}` exited with {}: {}",
            args.join(" "),
            output.status,
            stderr.trim()
        ));
    }
    Ok(output.stdout)
}

async fn pick_connected_serial(adb_bin: &str) -> Option<String> {
    if let Ok(preferred) = std::env::var("ANDROID_SERIAL")
        && !preferred.trim().is_empty()
        && is_serial_online(adb_bin, preferred.trim()).await
    {
        return Some(preferred.trim().to_string());
    }
    if is_serial_online(adb_bin, "127.0.0.1:5555").await {
        return Some("127.0.0.1:5555".to_string());
    }
    let out = run_adb(adb_bin, "", &["devices"], Duration::from_secs(3))
        .await
        .ok()?;
    let text = String::from_utf8_lossy(&out);
    for line in text.lines().skip(1) {
        let mut parts = line.split_whitespace();
        if let (Some(serial), Some(state)) = (parts.next(), parts.next())
            && state == "device"
        {
            return Some(serial.to_string());
        }
    }
    None
}

async fn is_serial_online(adb_bin: &str, serial: &str) -> bool {
    let Ok(out) = run_adb(adb_bin, serial, &["get-state"], Duration::from_secs(2)).await else {
        return false;
    };
    String::from_utf8_lossy(&out).trim() == "device"
}

async fn ensure_emulator_online(adb_bin: &str) -> Result<(), String> {
    if pick_connected_serial(adb_bin).await.is_some() {
        return Ok(());
    }
    if Path::new("/usr/local/bin/android-emulator").is_file() {
        let _ = tokio::time::timeout(
            Duration::from_secs(25),
            Command::new("/usr/local/bin/android-emulator")
                .arg("ensure")
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .status(),
        )
        .await;
    }
    let _ = run_adb(
        adb_bin,
        "",
        &["connect", "127.0.0.1:5555"],
        Duration::from_secs(4),
    )
    .await;
    if pick_connected_serial(adb_bin).await.is_some() {
        Ok(())
    } else {
        Err("Android emulator is not online yet; start an emulator or connect an ADB device".to_string())
    }
}

async fn query_screen_size(adb_bin: &str, serial: &str) -> (u32, u32) {
    let Ok(out) = run_adb(
        adb_bin,
        serial,
        &["shell", "wm", "size"],
        Duration::from_secs(3),
    )
    .await
    else {
        return (720, 1560);
    };
    let text = String::from_utf8_lossy(&out);
    for token in text.split_whitespace().rev() {
        if let Some((w_str, h_str)) = token.split_once('x')
            && let (Ok(w), Ok(h)) = (w_str.parse::<u32>(), h_str.parse::<u32>())
            && w > 0
            && h > 0
        {
            return (w, h);
        }
    }
    (720, 1560)
}

async fn query_top_activity(adb_bin: &str, serial: &str) -> String {
    let Ok(out) = run_adb(
        adb_bin,
        serial,
        &[
            "shell",
            "dumpsys activity activities | grep -E 'ResumedActivity|topResumedActivity' | head -n 1",
        ],
        Duration::from_secs(3),
    )
    .await
    else {
        return "Android Emulator".to_string();
    };
    let text = String::from_utf8_lossy(&out);
    for part in text.split_whitespace() {
        if part.contains('/') && part.chars().any(|c| c.is_ascii_alphabetic()) {
            let cleaned = part.trim_matches(|c: char| c == '}' || c == '{' || c == ',');
            return cleaned.to_string();
        }
    }
    "Android Emulator".to_string()
}

async fn capture_device_frame(adb_bin: &str, serial: &str) -> Result<(String, String), String> {
    // Fast-path: if Python3 + Pillow helper `android_bridge.py` is installed in the sandbox, capture
    // a compact ~30KB scaled JPEG in ~25ms instead of a ~300KB PNG.
    if let Ok(home) = std::env::var("HOME") {
        let helper = PathBuf::from(home).join(".local/share/sandbox-gui/android_bridge.py");
        if helper.is_file()
            && let Ok(Ok(out)) = tokio::time::timeout(
                Duration::from_secs(4),
                Command::new("python3")
                    .arg("-c")
                    .arg(
                        "import base64, importlib.util, sys; \
                         spec = importlib.util.spec_from_file_location('ab', sys.argv[1]); \
                         m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m); \
                         m.SERIAL = sys.argv[2]; \
                         _, _, _, _, jpg = m.capture_raw_jpeg(1080, 70); \
                         sys.stdout.write(base64.b64encode(jpg).decode('ascii'))",
                    )
                    .arg(&helper)
                    .arg(serial)
                    .stdin(Stdio::null())
                    .stdout(Stdio::piped())
                    .stderr(Stdio::null())
                    .output(),
            )
            .await
            && out.status.success()
            && !out.stdout.is_empty()
            && out.stdout.len() <= MAX_FRAME_BYTES * 4 / 3
        {
            return Ok((
                "image/jpeg".to_string(),
                String::from_utf8_lossy(&out.stdout).trim().to_string(),
            ));
        }
    }

    let png_bytes = run_adb(
        adb_bin,
        serial,
        &["exec-out", "screencap", "-p"],
        Duration::from_secs(6),
    )
    .await?;
    if png_bytes.len() < 24 {
        return Err("Android screencap returned empty image".to_string());
    }
    if png_bytes.len() > MAX_FRAME_BYTES {
        return Err("Android screencap exceeds 6 MiB limit".to_string());
    }
    let b64 = base64::engine::general_purpose::STANDARD.encode(&png_bytes);
    Ok(("image/png".to_string(), b64))
}

async fn type_text_on_android(adb_bin: &str, serial: &str, text: &str) -> Result<(), String> {
    let has_non_ascii = text.chars().any(|c| (c as u32) > 126 || (c as u32) < 32);
    if has_non_ascii {
        let cur_ime = run_adb(
            adb_bin,
            serial,
            &["shell", "settings", "get", "secure", "default_input_method"],
            Duration::from_secs(3),
        )
        .await
        .map(|b| String::from_utf8_lossy(&b).trim().to_string())
        .unwrap_or_default();

        let mut active_adb_ime = cur_ime == "com.android.adbkeyboard/.AdbIME";
        if !active_adb_ime {
            let imes = run_adb(
                adb_bin,
                serial,
                &["shell", "ime", "list", "-a"],
                Duration::from_secs(3),
            )
            .await
            .map(|b| String::from_utf8_lossy(&b).into_owned())
            .unwrap_or_default();
            if imes.contains("com.android.adbkeyboard/.AdbIME") {
                let _ = run_adb(
                    adb_bin,
                    serial,
                    &["shell", "ime", "enable", "com.android.adbkeyboard/.AdbIME"],
                    Duration::from_secs(3),
                )
                .await;
                let _ = run_adb(
                    adb_bin,
                    serial,
                    &["shell", "ime", "set", "com.android.adbkeyboard/.AdbIME"],
                    Duration::from_secs(3),
                )
                .await;
                tokio::time::sleep(Duration::from_millis(450)).await;
                active_adb_ime = true;
            }
        }
        if active_adb_ime {
            let b64 = base64::engine::general_purpose::STANDARD.encode(text.as_bytes());
            let cmd = format!(
                "am broadcast -p com.android.adbkeyboard -a ADB_INPUT_B64 --es msg '{b64}'"
            );
            run_adb(adb_bin, serial, &["shell", &cmd], ADB_CMD_TIMEOUT).await?;
            return Ok(());
        }
        return Err(
            "Non-ASCII / Chinese input requires ADBKeyBoard (`com.android.adbkeyboard`) installed on the emulator"
                .to_string(),
        );
    }

    let parts: Vec<&str> = text.split('\n').collect();
    for (idx, part) in parts.iter().enumerate() {
        if !part.is_empty() {
            let mut escaped = String::with_capacity(part.len() * 2);
            for ch in part.chars() {
                if ch == ' ' {
                    escaped.push_str("%s");
                } else if "\\\"`$&|;<>()*?!#[]{}~'".contains(ch) {
                    escaped.push('\\');
                    escaped.push(ch);
                } else {
                    escaped.push(ch);
                }
            }
            let cmd = format!("input text \"{escaped}\"");
            run_adb(adb_bin, serial, &["shell", &cmd], ADB_CMD_TIMEOUT).await?;
        }
        if idx + 1 < parts.len() {
            run_adb(
                adb_bin,
                serial,
                &["shell", "input", "keyevent", "66"],
                ADB_CMD_TIMEOUT,
            )
            .await?;
        }
    }
    Ok(())
}

async fn dump_ui_tree_json(
    adb_bin: &str,
    serial: &str,
    width: u32,
    height: u32,
) -> Result<String, String> {
    run_adb(
        adb_bin,
        serial,
        &["shell", "uiautomator", "dump", "/sdcard/orbit_ui_dump.xml"],
        Duration::from_secs(8),
    )
    .await?;
    let xml_bytes = run_adb(
        adb_bin,
        serial,
        &["exec-out", "cat", "/sdcard/orbit_ui_dump.xml"],
        Duration::from_secs(5),
    )
    .await?;
    let xml_text = String::from_utf8_lossy(&xml_bytes);
    let mut elements: Vec<Value> = Vec::new();
    for chunk in xml_text.split("<node ").skip(1) {
        let Some(end_idx) = chunk.find('>') else {
            continue;
        };
        let attrs = &chunk[..end_idx];
        let text = extract_xml_attr(attrs, "text").unwrap_or_default();
        let desc = extract_xml_attr(attrs, "content-desc").unwrap_or_default();
        let rid = extract_xml_attr(attrs, "resource-id").unwrap_or_default();
        let clickable = extract_xml_attr(attrs, "clickable").as_deref() == Some("true");
        let focused = extract_xml_attr(attrs, "focused").as_deref() == Some("true");
        if text.is_empty() && desc.is_empty() && rid.is_empty() && !clickable && !focused {
            continue;
        }
        let Some(bounds_str) = extract_xml_attr(attrs, "bounds") else {
            continue;
        };
        let Some((x1, y1, x2, y2)) = parse_android_bounds(&bounds_str) else {
            continue;
        };
        let cx = (x1 + x2) / 2;
        let cy = (y1 + y2) / 2;
        let norm_x = f64::from(cx) / f64::from(width.saturating_sub(1).max(1));
        let norm_y = f64::from(cy) / f64::from(height.saturating_sub(1).max(1));
        let class_short = extract_xml_attr(attrs, "class")
            .unwrap_or_default()
            .rsplit('.')
            .next()
            .unwrap_or("")
            .to_string();
        elements.push(json!({
            "class": class_short,
            "text": text,
            "content_desc": desc,
            "resource_id": rid,
            "clickable": clickable,
            "focused": focused,
            "bounds": [x1, y1, x2, y2],
            "norm_center": [(norm_x * 10000.0).round() / 10000.0, (norm_y * 10000.0).round() / 10000.0],
        }));
        if elements.len() >= 120 {
            break;
        }
    }
    serde_json::to_string(&json!({
        "width": width,
        "height": height,
        "elements": elements,
    }))
    .map_err(|e| format!("failed to serialize Android UI tree: {e}"))
}

fn extract_xml_attr(attrs: &str, name: &str) -> Option<String> {
    let needle = format!("{name}=\"");
    let start = attrs.find(&needle)? + needle.len();
    let rest = &attrs[start..];
    let end = rest.find('"')?;
    Some(
        rest[..end]
            .replace("&quot;", "\"")
            .replace("&amp;", "&")
            .replace("&lt;", "<")
            .replace("&gt;", ">"),
    )
}

fn parse_android_bounds(s: &str) -> Option<(u32, u32, u32, u32)> {
    // Format: [x1,y1][x2,y2]
    let trimmed = s.strip_prefix('[')?.strip_suffix(']')?;
    let (left, right) = trimmed.split_once("][")?;
    let (x1, y1) = left.split_once(',')?;
    let (x2, y2) = right.split_once(',')?;
    Some((
        x1.parse().ok()?,
        y1.parse().ok()?,
        x2.parse().ok()?,
        y2.parse().ok()?,
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn localhost_url_rewrites_to_android_host_alias_for_emulators() {
        assert_eq!(
            rewrite_emulator_localhost_url("http://localhost:5173/login?a=1", "127.0.0.1:5555"),
            "http://10.0.2.2:5173/login?a=1"
        );
        assert_eq!(
            rewrite_emulator_localhost_url("http://127.0.0.1:8080", "emulator-5554"),
            "http://10.0.2.2:8080"
        );
        assert_eq!(
            rewrite_emulator_localhost_url("https://example.com", "127.0.0.1:5555"),
            "https://example.com"
        );
        assert_eq!(
            rewrite_emulator_localhost_url("http://localhost:3000", "R58M123456"),
            "http://localhost:3000"
        );
    }

    #[test]
    fn parses_uiautomator_bounds_and_normalized_pixels() {
        assert_eq!(
            parse_android_bounds("[48,320][672,434]"),
            Some((48, 320, 672, 434))
        );
        assert_eq!(norm_to_px(0.5, 721), 360);
        assert_eq!(norm_to_px(0.0, 720), 0);
        assert_eq!(norm_to_px(1.0, 1560), 1559);
    }
}
