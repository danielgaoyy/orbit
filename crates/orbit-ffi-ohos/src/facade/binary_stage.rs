//! Pure-Rust HarmonyOS Native v3 Binary Hot-Path Facade (zero N-API crate imports; 100% host-testable).
//!
//! Provides zero-JSON binary channels for:
//! - `OrbitBatchPage` (`32B OrbitPageHeaderC` + `64B OrbitRecordHeaderC` stride) draining
//! - `OVDL` v1 binary vector display list compilation for Mermaid, Graphviz DOT, inline SVG, and 2D TeX Math
//! - `orbit-syntax` flat little-endian UTF-8/UTF-16 incremental syntax highlighting & self-healing Markdown spans

use std::sync::Arc;
use std::sync::atomic::AtomicUsize;

use orbit_client_core::diagram::{DiagramKind, DiagramTheme, RenderDiagramRequest, render_diagram};
use orbit_ffi_c::orbit_abi_version;
use orbit_syntax::{
    OrbitLineLexState, OrbitMarkdownSpanC, OrbitSyntaxLang, OrbitSyntaxTokenC,
    compile_latex_math_to_display_list, compile_svg_to_display_list, highlight_code_into,
    scan_markdown_spans,
};

use super::OhosCoreFacade;
use crate::capi_stage::ScopedDetachedBufferTracker;

const OHOS_SYNTAX_HEADER_BYTES: usize = 8;
const OHOS_SYNTAX_TOKEN_BYTES: usize = 20;
const OHOS_MARKDOWN_HEADER_BYTES: usize = 8;
const OHOS_MARKDOWN_SPAN_BYTES: usize = 28;

fn parse_diagram_kind(raw: &str) -> Result<DiagramKind, String> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "mermaid" | "mmd" => Ok(DiagramKind::Mermaid),
        "graphviz" | "dot" => Ok(DiagramKind::Graphviz),
        "svg" => Ok(DiagramKind::Svg),
        other => Err(format!("unsupported diagram kind `{other}`")),
    }
}

impl OhosCoreFacade {
    pub fn binary_abi_version(&self) -> u32 {
        orbit_abi_version()
    }

    /// Drain at most one ready `OrbitBatchPage` with an RAII detach tracker proving the external
    /// view is detached synchronously before the slab page returns to `OrbitPagePool`.
    pub fn drain_stage_batch_scoped_with_tracker(
        &self,
        detach_counter: Arc<AtomicUsize>,
        mut f: impl FnMut(&[u8]),
    ) -> bool {
        let mut drained = false;
        self.stage_binary_channel.drain_scoped(1, |page| {
            let mut tracker = ScopedDetachedBufferTracker::new(Arc::clone(&detach_counter));
            f(page.as_bytes());
            tracker.detach_now();
            drained = true;
        });
        drained
    }

    /// Drain at most one ready `OrbitBatchPage` into a standalone owned `Vec<u8>` buffer for
    /// ArkTS callers that store a detached snapshot across async ticks.
    pub fn drain_stage_batch_page_owned(&self) -> Option<Vec<u8>> {
        let mut out = None;
        self.stage_binary_channel.drain_scoped(1, |page| {
            out = Some(page.as_bytes().to_vec());
        });
        out
    }

    /// Compile Mermaid, Graphviz DOT, or inline SVG directly into a binary `OVDL` v1 vector
    /// display list with zero JSON serialization and zero temporary `.svg` disk writes.
    pub fn compile_diagram_ovdl_binary(
        &self,
        kind: &str,
        source: &str,
        is_dark: bool,
    ) -> Result<Vec<u8>, String> {
        let parsed_kind = parse_diagram_kind(kind)?;
        let svg_text = match parsed_kind {
            DiagramKind::Svg => source.to_string(),
            DiagramKind::Mermaid | DiagramKind::Graphviz => {
                let theme = if is_dark {
                    DiagramTheme::Dark
                } else {
                    DiagramTheme::Light
                };
                let rendered = render_diagram(&RenderDiagramRequest {
                    kind: parsed_kind,
                    source: source.to_string(),
                    theme,
                });
                if let Some(err) = rendered.error
                    && rendered.svg.is_none()
                {
                    return Err(err);
                }
                rendered
                    .svg
                    .ok_or_else(|| "diagram renderer returned empty SVG".to_string())?
            }
        };
        let dl = compile_svg_to_display_list(&svg_text, is_dark).map_err(|e| e.to_string())?;
        Ok(dl.encode_binary())
    }

    /// Compile 2D TeX / LaTeX Math (`\frac`, `\sqrt`, `\sum`, matrices, sub/superscripts) into an
    /// `OVDL` v1 binary display list (`base_font_milli_pt` in `1/1000 pt`, e.g. `16000 == 16.0pt`).
    pub fn compile_math_ovdl_binary(
        &self,
        latex: &str,
        display_block: bool,
        base_font_milli_pt: u32,
        rgba: u32,
    ) -> Result<Vec<u8>, String> {
        let pt = if base_font_milli_pt == 0 {
            16.0
        } else {
            ((base_font_milli_pt as f32) / 1000.0).clamp(8.0, 96.0)
        };
        let color = if rgba == 0 { 0xE2E8_F0FF } else { rgba };
        let dl = compile_latex_math_to_display_list(latex, display_block, pt, color)
            .map_err(|e| e.to_string())?;
        Ok(dl.encode_binary())
    }

    /// Highlight `code` via `orbit-syntax` into a compact little-endian binary buffer:
    /// `[0..4] end_lex_state: u32`, `[4..8] token_count: u32`, followed by `token_count * 20B`
    /// `OrbitSyntaxTokenC` records (`utf8_start, utf8_end, utf16_start, utf16_end, kind, flags`).
    pub fn highlight_utf8_binary(&self, language: &str, initial_state: u32, code: &str) -> Vec<u8> {
        let lang = OrbitSyntaxLang::detect(language);
        let init = OrbitLineLexState(initial_state);
        let cap = (code.len() / 2).clamp(32, 262_144);
        let mut tokens = vec![OrbitSyntaxTokenC::default(); cap];
        let mut stats = highlight_code_into(lang, code, init, 0, 0, &mut tokens);
        if stats.total_tokens > tokens.len() {
            tokens.resize(stats.total_tokens, OrbitSyntaxTokenC::default());
            stats = highlight_code_into(lang, code, init, 0, 0, &mut tokens);
        }
        let written = stats.written_tokens;
        let mut out =
            Vec::with_capacity(OHOS_SYNTAX_HEADER_BYTES + written * OHOS_SYNTAX_TOKEN_BYTES);
        out.extend_from_slice(&stats.end_state.0.to_le_bytes());
        out.extend_from_slice(&(written as u32).to_le_bytes());
        for tok in &tokens[..written] {
            out.extend_from_slice(&tok.utf8_start.to_le_bytes());
            out.extend_from_slice(&tok.utf8_end.to_le_bytes());
            out.extend_from_slice(&tok.utf16_start.to_le_bytes());
            out.extend_from_slice(&tok.utf16_end.to_le_bytes());
            out.extend_from_slice(&tok.token_kind.to_le_bytes());
            out.extend_from_slice(&tok.flags.to_le_bytes());
        }
        out
    }

    /// Scan streaming Markdown into a compact little-endian binary buffer:
    /// `[0..4] span_count: u32`, `[4..8] healed_tail_flag: u32`, followed by `span_count * 28B`
    /// `OrbitMarkdownSpanC` records.
    pub fn scan_markdown_binary(&self, markdown: &str, is_streaming_tail: bool) -> Vec<u8> {
        let cap = (markdown.len() / 4).clamp(16, 131_072);
        let mut spans = vec![OrbitMarkdownSpanC::default(); cap];
        let mut stats = scan_markdown_spans(markdown, is_streaming_tail, &mut spans);
        if stats.total_spans > spans.len() {
            spans.resize(stats.total_spans, OrbitMarkdownSpanC::default());
            stats = scan_markdown_spans(markdown, is_streaming_tail, &mut spans);
        }
        let written = stats.written_spans;
        let mut out =
            Vec::with_capacity(OHOS_MARKDOWN_HEADER_BYTES + written * OHOS_MARKDOWN_SPAN_BYTES);
        out.extend_from_slice(&(written as u32).to_le_bytes());
        out.extend_from_slice(&u32::from(stats.healed_tail).to_le_bytes());
        for sp in &spans[..written] {
            out.extend_from_slice(&sp.utf8_start.to_le_bytes());
            out.extend_from_slice(&sp.utf8_end.to_le_bytes());
            out.extend_from_slice(&sp.utf16_start.to_le_bytes());
            out.extend_from_slice(&sp.utf16_end.to_le_bytes());
            out.extend_from_slice(&sp.kind.to_le_bytes());
            out.extend_from_slice(&sp.level_or_flags.to_le_bytes());
            out.extend_from_slice(&sp.aux_utf8_start.to_le_bytes());
            out.extend_from_slice(&sp.aux_utf8_end.to_le_bytes());
        }
        out
    }
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::Ordering;

    use orbit_ffi_c::OrbitStreamKind;
    use orbit_protocol::{OrbitAuxCodec, OrbitRecordKind};
    use orbit_syntax::OrbitVectorDisplayList;

    use super::*;

    #[test]
    fn binary_stage_facade_drains_detached_pages_and_compiles_mermaid_and_latex_ovdl() {
        let facade = OhosCoreFacade::open_in_memory().expect("open in-memory facade");
        assert_eq!(facade.binary_abi_version(), 3 << 16);

        facade.stage_binary_channel.push_raw_named_record(
            "host_1",
            "ag_2",
            OrbitStreamKind::Control,
            7,
            1_700_000_000_000,
            1,
            Some("turn_1"),
            OrbitRecordKind::AssistantFull,
            OrbitAuxCodec::Empty,
            0,
            0,
            b"ohos-binary-page",
            b"",
        );

        let detach_count = Arc::new(AtomicUsize::new(0));
        let mut observed_len = 0usize;
        let drained =
            facade.drain_stage_batch_scoped_with_tracker(Arc::clone(&detach_count), |bytes| {
                observed_len = bytes.len();
            });
        assert!(drained);
        assert!(observed_len >= 96);
        assert_eq!(detach_count.load(Ordering::SeqCst), 1);

        let mmd_ovdl = facade
            .compile_diagram_ovdl_binary("mermaid", "flowchart LR\n  A[Start] --> B[Finish]", true)
            .expect("compile mermaid to OVDL");
        let decoded_mmd =
            OrbitVectorDisplayList::decode_binary(&mmd_ovdl).expect("decode mermaid OVDL");
        assert!(decoded_mmd.width_pt > 10.0 && decoded_mmd.commands.len() >= 2);

        let math_ovdl = facade
            .compile_math_ovdl_binary(r"\sum_{k=1}^{n} \frac{1}{k^2}", true, 16_000, 0xE2E8_F0FF)
            .expect("compile math to OVDL");
        let decoded_math =
            OrbitVectorDisplayList::decode_binary(&math_ovdl).expect("decode math OVDL");
        assert!(decoded_math.commands.len() >= 3);

        let hl = facade.highlight_utf8_binary("ets", 0, "const greeting = '鸿蒙🚀';");
        let tok_count = u32::from_le_bytes(hl[4..8].try_into().expect("4B")) as usize;
        assert!(tok_count >= 3);
        assert_eq!(hl.len(), 8 + tok_count * 20);

        let md = facade.scan_markdown_binary("```ts\nconst x = 1;", true);
        let span_count = u32::from_le_bytes(md[0..4].try_into().expect("4B")) as usize;
        let healed = u32::from_le_bytes(md[4..8].try_into().expect("4B"));
        assert!(span_count >= 1);
        assert_eq!(healed, 1);
    }
}
