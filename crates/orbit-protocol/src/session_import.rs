//! Wire types for importing native coding-agent sessions (Claude Code, Codex, Antigravity)
//! that were started outside Orbit on the same host.

use serde::{Deserialize, Serialize};

use crate::ProviderKind;

/// Label stamped on agents created by [`crate::WireMessage::ImportExternalSession`]
/// (`<provider_slug>:<native_session_id>`) so re-imports are idempotent.
pub const LABEL_IMPORTED_SESSION: &str = "orbit.imported_session";

/// Lightweight summary of a native provider session discovered on a host.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ExternalSessionSummary {
    pub provider: ProviderKind,
    pub session_id: String,
    pub title: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cwd: Option<String>,
    pub updated_at_ms: i64,
    /// Orbit agent already created from this native session (if previously imported).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub imported_agent_id: Option<String>,
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::WireMessage;
    use uuid::Uuid;

    #[test]
    fn session_import_wire_messages_zstd_roundtrip() {
        let summary = ExternalSessionSummary {
            provider: ProviderKind::Antigravity,
            session_id: "36f0d3c1-8c89-4df4-bc17-b435fe795b2d".into(),
            title: "短剧-火锅".into(),
            cwd: Some("/home/user/project".into()),
            updated_at_ms: 1_764_000_000_000,
            imported_agent_id: None,
        };
        let samples = vec![
            WireMessage::ListExternalSessions {
                request_id: Uuid::new_v4(),
                providers: vec![ProviderKind::Codex, ProviderKind::ClaudeCode],
                query: Some("火锅".into()),
                limit: Some(200),
            },
            WireMessage::ExternalSessionsSnapshot {
                request_id: Uuid::new_v4(),
                sessions: vec![summary],
            },
            WireMessage::ImportExternalSession {
                request_id: Uuid::new_v4(),
                provider: ProviderKind::Codex,
                session_id: "01a22a54-6f3c-78d0-84bc-2975bf5511ab".into(),
                cwd: "/workspace".into(),
                title: None,
            },
        ];
        for msg in samples {
            let encoded = msg.encode_zstd(3).expect("encode");
            let decoded = WireMessage::decode_zstd(&encoded).expect("decode");
            assert_eq!(
                serde_json::to_value(&msg).expect("json"),
                serde_json::to_value(&decoded).expect("json")
            );
        }
    }
}
