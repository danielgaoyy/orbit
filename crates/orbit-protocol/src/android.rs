//! Wire types for Pure-Rust Android Emulator Live Preview & Interactive Control.

use serde::{Deserialize, Serialize};

fn default_swipe_duration_ms() -> u32 {
    220
}

/// Live snapshot of an Android emulator / ADB device attached to an Orbit host.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AndroidDeviceSnapshot {
    pub available: bool,
    pub connected: bool,
    #[serde(default)]
    pub serial: String,
    pub width: u32,
    pub height: u32,
    #[serde(default)]
    pub top_activity: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub frame_mime: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub frame_base64: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    pub updated_at_ms: u64,
}

/// Typed interactive or automation action executed against the host Android emulator.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum AndroidActionRequest {
    EnsureStarted,
    Screenshot,
    Tap {
        x: f64,
        y: f64,
    },
    Swipe {
        x: f64,
        y: f64,
        to_x: f64,
        to_y: f64,
        #[serde(default = "default_swipe_duration_ms")]
        duration_ms: u32,
    },
    Wheel {
        x: f64,
        y: f64,
        delta_y: f64,
    },
    TypeText {
        text: String,
        #[serde(default)]
        submit: bool,
    },
    PressKey {
        key: String,
    },
    OpenUrl {
        url: String,
    },
    UiTree,
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::WireMessage;
    use uuid::Uuid;

    #[test]
    fn android_wire_messages_zstd_roundtrip() {
        let status = AndroidDeviceSnapshot {
            available: true,
            connected: true,
            serial: "127.0.0.1:5555".to_string(),
            width: 720,
            height: 1560,
            top_activity: "Android 14 · org.chromium.webview_shell/.WebViewBrowserActivity"
                .to_string(),
            frame_mime: Some("image/jpeg".to_string()),
            frame_base64: Some("ZGF0YQ==".to_string()),
            error: None,
            updated_at_ms: 1_760_000_000_000,
        };
        let samples = vec![
            WireMessage::GetAndroidStatus {
                request_id: Uuid::new_v4(),
                include_frame: true,
            },
            WireMessage::AndroidStatusSnapshot {
                request_id: Uuid::new_v4(),
                status: status.clone(),
            },
            WireMessage::ExecuteAndroidAction {
                request_id: Uuid::new_v4(),
                action: AndroidActionRequest::Tap { x: 0.5, y: 0.25 },
                include_frame: true,
            },
            WireMessage::ExecuteAndroidAction {
                request_id: Uuid::new_v4(),
                action: AndroidActionRequest::TypeText {
                    text: "测试中文_2026".to_string(),
                    submit: false,
                },
                include_frame: true,
            },
            WireMessage::AndroidActionResponse {
                request_id: Uuid::new_v4(),
                status,
                ui_tree_json: None,
            },
        ];
        for msg in samples {
            let encoded = msg.encode_zstd(3).expect("encode android wire msg");
            let decoded = WireMessage::decode_zstd(&encoded).expect("decode android wire msg");
            assert_eq!(
                serde_json::to_value(&msg).expect("msg json"),
                serde_json::to_value(&decoded).expect("decoded json")
            );
        }
    }
}
