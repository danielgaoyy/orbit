//! Pure-Rust, Zero-Allocation Syntax, Streaming Markdown, UTF-16 Offset, and Unified Vector Display
//! List Engine for Orbit Native v3 (`#![forbid(unsafe_code)]`).

#![forbid(unsafe_code)]

pub mod highlight;
pub mod markdown;
pub mod utf16;
pub mod vector_display;

pub use highlight::{
    IncrementalSyntaxDocument, IncrementalSyntaxLine, OrbitHighlightStats, OrbitLineLexState,
    OrbitSyntaxLang, OrbitSyntaxTokenC, OrbitSyntaxTokenKind, highlight_code_into,
    highlight_code_into_uninit,
};
pub use markdown::{
    MD_SPAN_FLAG_HEALED_TAIL, OrbitMarkdownScanStats, OrbitMarkdownSpanC, OrbitMarkdownSpanKind,
    extract_fenced_code_body_range, heal_streaming_markdown_tail, scan_markdown_spans,
    scan_markdown_spans_uninit,
};
pub use utf16::{Utf16OffsetTracker, utf8_to_utf16_offset, utf16_to_utf8_offset};
pub use vector_display::{
    OrbitPathSegC, OrbitPathSegOp, OrbitVectorCmdC, OrbitVectorDisplayList, OrbitVectorHeaderC,
    OrbitVectorOp, VEC_STROKE_FLAG_DASHED, VEC_TEXT_ALIGN_CENTER, VEC_TEXT_ALIGN_END,
    VEC_TEXT_ALIGN_START, VEC_TEXT_FLAG_BOLD, VEC_TEXT_FLAG_ITALIC, VEC_TEXT_FLAG_MATH_SERIF,
    VEC_TEXT_FLAG_MONOSPACE, VECTOR_DISPLAY_MAGIC, VECTOR_DISPLAY_VERSION, VectorDisplayError,
    compile_latex_math_to_display_list, compile_svg_to_display_list,
};
