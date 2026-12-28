//! Embedded Multi-Host Rust Client Core for Tauri Desktop, iOS (SwiftUI), Android (Compose), HarmonyOS 7+ (ArkUI), Web (WASM/PWA), and `orbit` CLI.
//!
//! Provides:
//! - Concurrent Multi-Host fleet management (Devbox, Linux workstation, Mac mini)
//! - Happy-Eyeballs + Dedicated SSH Tunnel + Noise NK E2EE Relay smart routing with 10s Ping keepalive
//! - Zstd wire compression + zero-copy binary terminal framing
//! - `0ms` instant-open local SQLite WAL replica cache with monotonic `since_seq` catch-up
//! - Pure-Rust streaming Markdown AST, `syntect` syntax highlighting, Git diff model, and VT100 terminal grid

#![cfg_attr(not(feature = "app-core"), allow(dead_code))]

pub mod accounts_projection;
#[cfg(feature = "app-core")]
pub mod app_core;
pub mod catalog;
#[cfg(feature = "native")]
pub mod cloud_sync;
pub mod composer;
pub mod contract;
#[cfg(feature = "native")]
pub mod desktop_ops;
#[cfg(feature = "diagram-renderer")]
pub mod diagram;
pub mod safety;
#[cfg(not(feature = "diagram-renderer"))]
pub mod diagram {
    use serde::{Deserialize, Serialize};

    #[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
    #[serde(rename_all = "snake_case")]
    pub enum DiagramKind {
        Mermaid,
        Svg,
        Graphviz,
    }

    #[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
    #[serde(rename_all = "snake_case")]
    pub enum DiagramTheme {
        Light,
        Dark,
    }

    #[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
    pub struct RenderDiagramRequest {
        pub kind: DiagramKind,
        pub source: String,
        pub theme: DiagramTheme,
    }

    #[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
    pub struct RenderDiagramView {
        pub kind: DiagramKind,
        pub theme: DiagramTheme,
        pub svg: Option<String>,
        pub width: f32,
        pub height: f32,
        pub error: Option<String>,
        pub diagram_type_label: Option<String>,
    }

    fn starts_with_ascii_ci(haystack: &str, needle: &str) -> bool {
        haystack.len() >= needle.len()
            && haystack.as_bytes()[..needle.len()].eq_ignore_ascii_case(needle.as_bytes())
    }

    fn looks_like_standalone_svg(source: &str) -> bool {
        let mut rest = source.trim_start_matches('\u{feff}').trim_start();
        loop {
            if rest.starts_with("<?") {
                let Some(end) = rest.find("?>") else {
                    return false;
                };
                rest = rest[end + 2..].trim_start();
            } else if rest.starts_with("<!--") {
                let Some(end) = rest.find("-->") else {
                    return false;
                };
                rest = rest[end + 3..].trim_start();
            } else if starts_with_ascii_ci(rest, "<!doctype") {
                let Some(end) = rest.find('>') else {
                    return false;
                };
                rest = rest[end + 1..].trim_start();
            } else {
                break;
            }
        }
        if !starts_with_ascii_ci(rest, "<svg") {
            return false;
        }
        matches!(
            rest.as_bytes().get(4).copied(),
            Some(b'>') | Some(b' ') | Some(b'\n') | Some(b'\r') | Some(b'\t')
        )
    }

    pub fn detect_diagram_kind(language: &str, source: &str) -> Option<DiagramKind> {
        let lang = language.trim().to_ascii_lowercase();
        match lang.as_str() {
            "mermaid" | "mmd" => Some(DiagramKind::Mermaid),
            "svg" => Some(DiagramKind::Svg),
            "dot" | "graphviz" => Some(DiagramKind::Graphviz),
            "xml" | "html" if looks_like_standalone_svg(source) => Some(DiagramKind::Svg),
            _ => None,
        }
    }

    pub fn clear_diagram_render_cache() {}

    pub fn render_diagram(req: &RenderDiagramRequest) -> RenderDiagramView {
        RenderDiagramView {
            kind: req.kind,
            theme: req.theme,
            svg: None,
            width: 0.0,
            height: 0.0,
            error: Some("Diagram renderer feature disabled in CLI build".into()),
            diagram_type_label: None,
        }
    }
}
pub mod export;
pub mod links;
#[cfg(feature = "native")]
pub mod local_daemon;
#[cfg(feature = "native")]
pub mod logging;
pub mod math;
#[cfg(feature = "app-core")]
pub(crate) mod media_server;
pub mod personal_agent;
#[cfg(feature = "native")]
pub mod relay_discovery;
pub mod render;
pub mod side_question;
pub mod sidebar;
pub mod stage;
pub mod subagents;
#[cfg(all(unix, feature = "native"))]
pub mod term_relay;

pub mod viewmodel;
pub use viewmodel::{HostConnectionState, HostRouteMode, SavedHostProfile};
pub mod workbench;

#[cfg(feature = "native")]
mod native;
#[cfg(feature = "app-core")]
pub(crate) use native::OutboxSendError;
#[cfg(feature = "native")]
pub use native::*;

#[cfg(all(windows, feature = "native"))]
pub mod windows_acl;
