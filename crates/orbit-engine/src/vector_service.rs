//! Unified Cross-Platform Diagram & Math Vector Display List Service (`#![forbid(unsafe_code)]`).
//!
//! Eliminates offscreen `WKWebView` / WebView2 / Android `WebView` processes by compiling:
//! - Mermaid, Graphviz DOT, and standalone SVGs (via `orbit_client_core::diagram::render_diagram`
//!   + `orbit_syntax::compile_svg_to_display_list`)
//! - 2D TeX / LaTeX Math (via `orbit_syntax::compile_latex_math_to_display_list`)
//!
//! into flat binary [`OrbitVectorDisplayList`] buffers ready for native GPU/2D replay.

use orbit_client_core::diagram::{DiagramKind, DiagramTheme, RenderDiagramRequest, render_diagram};
use orbit_syntax::{
    OrbitVectorDisplayList, VectorDisplayError, compile_latex_math_to_display_list,
    compile_svg_to_display_list,
};

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum EngineVectorError {
    #[error("diagram render error: {0}")]
    Diagram(String),
    #[error("vector display list compile error: {0}")]
    Compile(#[from] VectorDisplayError),
}

/// Render a Mermaid, Graphviz DOT, or standalone SVG diagram directly into a binary-ready
/// [`OrbitVectorDisplayList`].
pub fn render_diagram_to_display_list(
    kind: DiagramKind,
    source: &str,
    dark_mode: bool,
) -> Result<OrbitVectorDisplayList, EngineVectorError> {
    let theme = if dark_mode {
        DiagramTheme::Dark
    } else {
        DiagramTheme::Light
    };
    let rendered = render_diagram(&RenderDiagramRequest {
        kind,
        source: source.to_owned(),
        theme,
    });
    if let Some(err) = rendered.error {
        return Err(EngineVectorError::Diagram(err));
    }
    let svg = rendered
        .svg
        .ok_or_else(|| EngineVectorError::Diagram("renderer produced empty SVG".into()))?;
    Ok(compile_svg_to_display_list(&svg, dark_mode)?)
}

/// Render an inline (`$...$`) or display (`$$...$$`) LaTeX math expression into a 2D positioned
/// [`OrbitVectorDisplayList`].
pub fn render_math_to_display_list(
    latex: &str,
    display_mode: bool,
    base_font_size: f32,
    dark_mode: bool,
) -> Result<OrbitVectorDisplayList, EngineVectorError> {
    let rgba = if dark_mode { 0xE2E8_F0FF } else { 0x1E29_3BFF };
    Ok(compile_latex_math_to_display_list(
        latex,
        display_mode,
        base_font_size,
        rgba,
    )?)
}
