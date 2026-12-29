//! Cross-platform Binary Vector Display List (`ORB3VDL1`, `#![forbid(unsafe_code)]`) for
//! zero-WebView native GPU/2D rendering of:
//! 1. Mermaid, Graphviz DOT, and inline SVG diagrams (`compile_svg_to_display_list`)
//! 2. 2D TeX / LaTeX Math (`\frac`, `^`, `_`, `\sqrt`, `\sum`, stretchy `\left...\right`, matrices)
//!    (`compile_latex_math_to_display_list`)
//!
//! Replayed directly by macOS/iOS `CGContext`, Android `Canvas`, and HarmonyOS
//! `CanvasRenderingContext2D` / `OH_Drawing_Canvas`, eliminating offscreen `WKWebView` /
//! Chromium `WebView` processes.

use std::collections::HashMap;
use std::f32::consts::PI;

pub const VECTOR_DISPLAY_MAGIC: [u8; 4] = *b"OVDL";
pub const VECTOR_DISPLAY_VERSION: u32 = 1;

/// Drawing opcodes in `OrbitVectorCmdC.op`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[repr(u16)]
pub enum OrbitVectorOp {
    FillRect = 1,
    StrokeRect = 2,
    DrawLine = 3,
    FillPath = 4,
    StrokePath = 5,
    DrawTextRun = 6,
    PushClipRect = 7,
    PopClip = 8,
}

impl OrbitVectorOp {
    pub const fn from_u16(raw: u16) -> Option<Self> {
        match raw {
            1 => Some(Self::FillRect),
            2 => Some(Self::StrokeRect),
            3 => Some(Self::DrawLine),
            4 => Some(Self::FillPath),
            5 => Some(Self::StrokePath),
            6 => Some(Self::DrawTextRun),
            7 => Some(Self::PushClipRect),
            8 => Some(Self::PopClip),
            _ => None,
        }
    }
}

/// Text & stroke style flags in `OrbitVectorCmdC.flags`.
pub const VEC_TEXT_ALIGN_START: u16 = 0;
pub const VEC_TEXT_ALIGN_CENTER: u16 = 1;
pub const VEC_TEXT_ALIGN_END: u16 = 2;
pub const VEC_TEXT_FLAG_BOLD: u16 = 1 << 4;
pub const VEC_TEXT_FLAG_ITALIC: u16 = 1 << 5;
pub const VEC_TEXT_FLAG_MONOSPACE: u16 = 1 << 6;
pub const VEC_TEXT_FLAG_MATH_SERIF: u16 = 1 << 7;
pub const VEC_STROKE_FLAG_DASHED: u16 = 1 << 8;

/// Path segment opcodes in `OrbitPathSegC.seg_op`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[repr(u32)]
pub enum OrbitPathSegOp {
    MoveTo = 1,
    LineTo = 2,
    QuadTo = 3,
    CubicTo = 4,
    Close = 5,
}

impl OrbitPathSegOp {
    pub const fn from_u32(raw: u32) -> Option<Self> {
        match raw {
            1 => Some(Self::MoveTo),
            2 => Some(Self::LineTo),
            3 => Some(Self::QuadTo),
            4 => Some(Self::CubicTo),
            5 => Some(Self::Close),
            _ => None,
        }
    }
}

/// 28-byte `#[repr(C)]` vector path segment (`sizeof == 28`, `align == 4`).
#[derive(Debug, Clone, Copy, PartialEq, Default)]
#[repr(C)]
pub struct OrbitPathSegC {
    pub seg_op: u32,
    pub p: [f32; 6],
}

const _: () = assert!(std::mem::size_of::<OrbitPathSegC>() == 28);
const _: () = assert!(std::mem::align_of::<OrbitPathSegC>() == 4);

/// 36-byte `#[repr(C)]` flat vector draw command (`sizeof == 36`, `align == 4`).
#[derive(Debug, Clone, Copy, PartialEq, Default)]
#[repr(C)]
pub struct OrbitVectorCmdC {
    pub op: u16,
    pub flags: u16,
    /// Packed `0xRRGGBBAA` sRGB color.
    pub rgba: u32,
    pub x: f32,
    pub y: f32,
    pub w: f32,
    pub h: f32,
    /// Stroke width (for strokes/lines), corner radius (`FillRect`), or font size (`DrawTextRun`).
    pub param_a: f32,
    /// Start index into `segments` (for `*Path`) or byte offset into `utf8_pool` (for `DrawTextRun`).
    pub aux_offset: u32,
    /// Segment count (for `*Path`) or byte length in `utf8_pool` (for `DrawTextRun`).
    pub aux_count: u32,
}

const _: () = assert!(std::mem::size_of::<OrbitVectorCmdC>() == 36);
const _: () = assert!(std::mem::align_of::<OrbitVectorCmdC>() == 4);

/// 32-byte `#[repr(C)]` binary header for serialized Vector Display Lists (`OVDL` v1).
#[derive(Debug, Clone, Copy, PartialEq, Default)]
#[repr(C)]
pub struct OrbitVectorHeaderC {
    pub magic: u32,
    pub version: u32,
    pub width_pt: f32,
    pub height_pt: f32,
    pub baseline_pt: f32,
    pub cmd_count: u32,
    pub seg_count: u32,
    pub utf8_byte_len: u32,
}

const _: () = assert!(std::mem::size_of::<OrbitVectorHeaderC>() == 32);

const MAX_SVG_INPUT_BYTES: usize = 4 * 1024 * 1024;
const MAX_VECTOR_COMMANDS: usize = 65_536;
const MAX_PATH_SEGMENTS: usize = 262_144;
const MAX_SVG_TREE_DEPTH: usize = 96;

#[derive(Debug, Clone, PartialEq, Default)]
pub struct OrbitVectorDisplayList {
    pub width_pt: f32,
    pub height_pt: f32,
    pub baseline_pt: f32,
    pub commands: Vec<OrbitVectorCmdC>,
    pub segments: Vec<OrbitPathSegC>,
    pub utf8_pool: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum VectorDisplayError {
    #[error("empty SVG or math input")]
    EmptyInput,
    #[error("malformed binary vector display list")]
    MalformedBinary,
}

impl OrbitVectorDisplayList {
    pub fn push_text(&mut self, text: &str, x: f32, y: f32, font_size: f32, rgba: u32, flags: u16) {
        if text.is_empty() {
            return;
        }
        let offset = self.utf8_pool.len() as u32;
        let bytes = text.as_bytes();
        self.utf8_pool.extend_from_slice(bytes);
        self.commands.push(OrbitVectorCmdC {
            op: OrbitVectorOp::DrawTextRun as u16,
            flags,
            rgba,
            x,
            y,
            w: 0.0,
            h: 0.0,
            param_a: font_size,
            aux_offset: offset,
            aux_count: bytes.len() as u32,
        });
    }

    pub fn text_for_cmd(&self, cmd: &OrbitVectorCmdC) -> Option<&str> {
        let start = cmd.aux_offset as usize;
        let end = start.checked_add(cmd.aux_count as usize)?;
        std::str::from_utf8(self.utf8_pool.get(start..end)?).ok()
    }

    /// Encode into a flat little-endian binary buffer suitable for C-ABI / JNI / N-API zero-JSON
    /// transfer.
    pub fn encode_binary(&self) -> Vec<u8> {
        let total = 32 + self.commands.len() * 36 + self.segments.len() * 28 + self.utf8_pool.len();
        let mut out = Vec::with_capacity(total);
        out.extend_from_slice(&VECTOR_DISPLAY_MAGIC);
        out.extend_from_slice(&VECTOR_DISPLAY_VERSION.to_le_bytes());
        out.extend_from_slice(&self.width_pt.to_bits().to_le_bytes());
        out.extend_from_slice(&self.height_pt.to_bits().to_le_bytes());
        out.extend_from_slice(&self.baseline_pt.to_bits().to_le_bytes());
        out.extend_from_slice(&(self.commands.len() as u32).to_le_bytes());
        out.extend_from_slice(&(self.segments.len() as u32).to_le_bytes());
        out.extend_from_slice(&(self.utf8_pool.len() as u32).to_le_bytes());

        for cmd in &self.commands {
            out.extend_from_slice(&cmd.op.to_le_bytes());
            out.extend_from_slice(&cmd.flags.to_le_bytes());
            out.extend_from_slice(&cmd.rgba.to_le_bytes());
            out.extend_from_slice(&cmd.x.to_bits().to_le_bytes());
            out.extend_from_slice(&cmd.y.to_bits().to_le_bytes());
            out.extend_from_slice(&cmd.w.to_bits().to_le_bytes());
            out.extend_from_slice(&cmd.h.to_bits().to_le_bytes());
            out.extend_from_slice(&cmd.param_a.to_bits().to_le_bytes());
            out.extend_from_slice(&cmd.aux_offset.to_le_bytes());
            out.extend_from_slice(&cmd.aux_count.to_le_bytes());
        }
        for seg in &self.segments {
            out.extend_from_slice(&seg.seg_op.to_le_bytes());
            for v in seg.p {
                out.extend_from_slice(&v.to_bits().to_le_bytes());
            }
        }
        out.extend_from_slice(&self.utf8_pool);
        out
    }

    pub fn decode_binary(bytes: &[u8]) -> Result<Self, VectorDisplayError> {
        if bytes.len() < 32 || bytes[..4] != VECTOR_DISPLAY_MAGIC {
            return Err(VectorDisplayError::MalformedBinary);
        }
        let rd_u32 = |off: usize| -> Result<u32, VectorDisplayError> {
            let s = bytes
                .get(off..off + 4)
                .ok_or(VectorDisplayError::MalformedBinary)?;
            Ok(u32::from_le_bytes([s[0], s[1], s[2], s[3]]))
        };
        let rd_u16 = |off: usize| -> Result<u16, VectorDisplayError> {
            let s = bytes
                .get(off..off + 2)
                .ok_or(VectorDisplayError::MalformedBinary)?;
            Ok(u16::from_le_bytes([s[0], s[1]]))
        };
        let rd_f32 = |off: usize| -> Result<f32, VectorDisplayError> {
            let v = f32::from_bits(rd_u32(off)?);
            if !v.is_finite() {
                return Err(VectorDisplayError::MalformedBinary);
            }
            Ok(v)
        };

        if rd_u32(4)? != VECTOR_DISPLAY_VERSION {
            return Err(VectorDisplayError::MalformedBinary);
        }
        let width_pt = rd_f32(8)?;
        let height_pt = rd_f32(12)?;
        let baseline_pt = rd_f32(16)?;
        if width_pt < 0.0 || height_pt < 0.0 {
            return Err(VectorDisplayError::MalformedBinary);
        }
        let cmd_count = rd_u32(20)? as usize;
        let seg_count = rd_u32(24)? as usize;
        let utf8_len = rd_u32(28)? as usize;
        if cmd_count > MAX_VECTOR_COMMANDS || seg_count > MAX_PATH_SEGMENTS {
            return Err(VectorDisplayError::MalformedBinary);
        }

        let expected = 32usize
            .checked_add(
                cmd_count
                    .checked_mul(36)
                    .ok_or(VectorDisplayError::MalformedBinary)?,
            )
            .and_then(|v| v.checked_add(seg_count.checked_mul(28)?))
            .and_then(|v| v.checked_add(utf8_len))
            .ok_or(VectorDisplayError::MalformedBinary)?;
        if bytes.len() != expected {
            return Err(VectorDisplayError::MalformedBinary);
        }

        let mut pos = 32usize;
        let mut commands = Vec::with_capacity(cmd_count);
        for _ in 0..cmd_count {
            let op = rd_u16(pos)?;
            let aux_offset = rd_u32(pos + 28)?;
            let aux_count = rd_u32(pos + 32)?;
            let aux_end = (aux_offset as usize)
                .checked_add(aux_count as usize)
                .ok_or(VectorDisplayError::MalformedBinary)?;
            match op {
                x if x == OrbitVectorOp::FillRect as u16
                    || x == OrbitVectorOp::StrokeRect as u16
                    || x == OrbitVectorOp::DrawLine as u16
                    || x == OrbitVectorOp::PushClipRect as u16
                    || x == OrbitVectorOp::PopClip as u16 => {}
                x if x == OrbitVectorOp::FillPath as u16
                    || x == OrbitVectorOp::StrokePath as u16 =>
                {
                    if aux_end > seg_count {
                        return Err(VectorDisplayError::MalformedBinary);
                    }
                }
                x if x == OrbitVectorOp::DrawTextRun as u16 => {
                    if aux_end > utf8_len {
                        return Err(VectorDisplayError::MalformedBinary);
                    }
                }
                _ => return Err(VectorDisplayError::MalformedBinary),
            }
            commands.push(OrbitVectorCmdC {
                op,
                flags: rd_u16(pos + 2)?,
                rgba: rd_u32(pos + 4)?,
                x: rd_f32(pos + 8)?,
                y: rd_f32(pos + 12)?,
                w: rd_f32(pos + 16)?,
                h: rd_f32(pos + 20)?,
                param_a: rd_f32(pos + 24)?,
                aux_offset,
                aux_count,
            });
            pos += 36;
        }
        let mut segments = Vec::with_capacity(seg_count);
        for _ in 0..seg_count {
            let seg_op = rd_u32(pos)?;
            if !matches!(seg_op, 1..=5) {
                return Err(VectorDisplayError::MalformedBinary);
            }
            segments.push(OrbitPathSegC {
                seg_op,
                p: [
                    rd_f32(pos + 4)?,
                    rd_f32(pos + 8)?,
                    rd_f32(pos + 12)?,
                    rd_f32(pos + 16)?,
                    rd_f32(pos + 20)?,
                    rd_f32(pos + 24)?,
                ],
            });
            pos += 28;
        }
        let utf8_slice = &bytes[pos..pos + utf8_len];
        if std::str::from_utf8(utf8_slice).is_err() {
            return Err(VectorDisplayError::MalformedBinary);
        }
        let utf8_pool = utf8_slice.to_vec();
        Ok(Self {
            width_pt,
            height_pt,
            baseline_pt,
            commands,
            segments,
            utf8_pool,
        })
    }
}

// ---------------------------------------------------------------------------
// 1. Pure-Rust SVG (Mermaid / Graphviz DOT / Inline SVG) -> Vector Display List
// ---------------------------------------------------------------------------

#[derive(Clone, Copy)]
struct Affine2D {
    // [a c e; b d f; 0 0 1]
    a: f32,
    b: f32,
    c: f32,
    d: f32,
    e: f32,
    f: f32,
}

impl Default for Affine2D {
    fn default() -> Self {
        Self {
            a: 1.0,
            b: 0.0,
            c: 0.0,
            d: 1.0,
            e: 0.0,
            f: 0.0,
        }
    }
}

impl Affine2D {
    fn apply(self, x: f32, y: f32) -> (f32, f32) {
        (
            self.a * x + self.c * y + self.e,
            self.b * x + self.d * y + self.f,
        )
    }

    fn scale_factor(self) -> f32 {
        (self.a * self.a + self.b * self.b).sqrt().max(0.01)
    }

    fn then(self, rhs: Self) -> Self {
        Self {
            a: self.a * rhs.a + self.c * rhs.b,
            b: self.b * rhs.a + self.d * rhs.b,
            c: self.a * rhs.c + self.c * rhs.d,
            d: self.b * rhs.c + self.d * rhs.d,
            e: self.a * rhs.e + self.c * rhs.f + self.e,
            f: self.b * rhs.e + self.d * rhs.f + self.f,
        }
    }
}

#[derive(Clone, Default)]
struct SvgStyleProps {
    fill: Option<Option<u32>>,
    stroke: Option<Option<u32>>,
    stroke_width: Option<f32>,
    font_size: Option<f32>,
    text_anchor: Option<u16>,
    bold: bool,
    monospace: bool,
    dashed: bool,
    opacity: Option<f32>,
}

impl SvgStyleProps {
    fn merge_over(&self, child: &Self) -> Self {
        Self {
            fill: child.fill.or(self.fill),
            stroke: child.stroke.or(self.stroke),
            stroke_width: child.stroke_width.or(self.stroke_width),
            font_size: child.font_size.or(self.font_size),
            text_anchor: child.text_anchor.or(self.text_anchor),
            bold: child.bold || self.bold,
            monospace: child.monospace || self.monospace,
            dashed: child.dashed || self.dashed,
            opacity: match (self.opacity, child.opacity) {
                (Some(a), Some(b)) => Some(a * b),
                (None, b) => b,
                (a, None) => a,
            },
        }
    }
}

/// Compile a Mermaid, Graphviz DOT, or standalone SVG document (including `<style>` CSS classes,
/// `<g transform>`, `<path d="... A ...">`, `<rect>`, `<circle>`, `<line>`, `<polygon>`, and
/// `<text>`/`<tspan>`) into an [`OrbitVectorDisplayList`].
pub fn compile_svg_to_display_list(
    svg: &str,
    dark_mode: bool,
) -> Result<OrbitVectorDisplayList, VectorDisplayError> {
    let trimmed = svg.trim();
    if trimmed.is_empty() {
        return Err(VectorDisplayError::EmptyInput);
    }
    if trimmed.len() > MAX_SVG_INPUT_BYTES {
        return Err(VectorDisplayError::MalformedBinary);
    }

    let default_fg = if dark_mode { 0xE2E8_F0FF } else { 0x1E29_3BFF };
    let mut dl = OrbitVectorDisplayList {
        width_pt: 640.0,
        height_pt: 360.0,
        baseline_pt: 360.0,
        ..Default::default()
    };

    // 1. Pre-scan `<style>` blocks and `<linearGradient>` / `<marker>` defs
    let mut css_rules: HashMap<String, SvgStyleProps> = HashMap::new();
    let mut gradients: HashMap<String, u32> = HashMap::new();
    extract_svg_styles_and_gradients(trimmed, &mut css_rules, &mut gradients);

    let mut transform_stack = vec![Affine2D::default()];
    let mut style_stack = vec![SvgStyleProps {
        fill: Some(Some(default_fg)),
        stroke: Some(None),
        stroke_width: Some(1.0),
        font_size: Some(13.0),
        text_anchor: Some(VEC_TEXT_ALIGN_START),
        ..Default::default()
    }];
    let mut tag_stack: Vec<String> = Vec::new();
    let mut class_stack: Vec<Vec<String>> = Vec::new();
    let mut in_defs_depth = 0usize;
    let mut in_style_depth = 0usize;
    let mut active_text_pos: Option<(f32, f32, SvgStyleProps)> = None;

    let bytes = trimmed.as_bytes();
    let mut pos = 0usize;
    while pos < bytes.len() {
        if dl.commands.len() >= MAX_VECTOR_COMMANDS
            || dl.segments.len() >= MAX_PATH_SEGMENTS
            || tag_stack.len() > MAX_SVG_TREE_DEPTH
        {
            break;
        }
        let Some(lt_rel) = bytes[pos..].iter().position(|&b| b == b'<') else {
            if in_defs_depth == 0
                && in_style_depth == 0
                && let Some((tx, ty, ref st)) = active_text_pos
            {
                let text = decode_xml_entities(&trimmed[pos..]);
                let clean = text.trim();
                if !clean.is_empty() {
                    emit_svg_text(&mut dl, clean, tx, ty, st, default_fg);
                }
            }
            break;
        };
        if lt_rel > 0
            && in_defs_depth == 0
            && in_style_depth == 0
            && let Some((tx, ty, ref st)) = active_text_pos
        {
            let text = decode_xml_entities(&trimmed[pos..pos + lt_rel]);
            let clean = text.trim();
            if !clean.is_empty() {
                emit_svg_text(&mut dl, clean, tx, ty, st, default_fg);
            }
        }
        pos += lt_rel;

        if trimmed[pos..].starts_with("<!--") {
            pos = trimmed[pos..]
                .find("-->")
                .map_or(bytes.len(), |e| pos + e + 3);
            continue;
        }
        if trimmed[pos..].starts_with("<?") {
            pos = trimmed[pos..]
                .find("?>")
                .map_or(bytes.len(), |e| pos + e + 2);
            continue;
        }
        if trimmed[pos..].starts_with("<!") {
            pos = trimmed[pos..]
                .find('>')
                .map_or(bytes.len(), |e| pos + e + 1);
            continue;
        }

        let Some(gt_rel) = trimmed[pos..].find('>') else {
            break;
        };
        let tag_inner = trimmed[pos + 1..pos + gt_rel].trim();
        pos += gt_rel + 1;

        if let Some(closing_name) = tag_inner.strip_prefix('/') {
            let cname = closing_name.trim().to_ascii_lowercase();
            if matches!(cname.as_str(), "defs" | "marker" | "clippath") {
                in_defs_depth = in_defs_depth.saturating_sub(1);
            } else if matches!(cname.as_str(), "style" | "title" | "desc") {
                in_style_depth = in_style_depth.saturating_sub(1);
            } else if cname == "text" {
                active_text_pos = None;
            }
            if tag_stack.last().is_some_and(|t| t == &cname) {
                tag_stack.pop();
                class_stack.pop();
                if transform_stack.len() > 1 {
                    transform_stack.pop();
                }
                if style_stack.len() > 1 {
                    style_stack.pop();
                }
            }
            continue;
        }

        let self_closing = tag_inner.ends_with('/');
        let clean_tag = tag_inner.trim_end_matches('/').trim();
        let mut parts = clean_tag.splitn(2, char::is_whitespace);
        let tag_name = parts.next().unwrap_or("").to_ascii_lowercase();
        let attr_str = parts.next().unwrap_or("");
        let attrs = parse_xml_attrs(attr_str);

        if matches!(tag_name.as_str(), "defs" | "marker" | "clippath") {
            if !self_closing {
                in_defs_depth += 1;
            }
            continue;
        }
        if matches!(tag_name.as_str(), "style" | "title" | "desc") {
            if !self_closing {
                in_style_depth += 1;
            }
            continue;
        }

        let parent_xf = *transform_stack.last().unwrap_or(&Affine2D::default());
        let local_xf = attrs
            .get("transform")
            .map(|s| parse_svg_transform(s))
            .unwrap_or_default();
        let mut cur_xf = parent_xf.then(local_xf);

        if tag_name == "svg" {
            let w_attr = attrs.get("width").and_then(|v| parse_svg_num(v));
            let h_attr = attrs.get("height").and_then(|v| parse_svg_num(v));
            if let Some(vb) = attrs.get("viewbox") {
                let nums = collect_svg_numbers(vb);
                if nums.len() == 4 && nums[2] > 0.0 && nums[3] > 0.0 {
                    dl.width_pt = w_attr.unwrap_or(nums[2]).max(1.0);
                    dl.height_pt = h_attr.unwrap_or(nums[3]).max(1.0);
                    dl.baseline_pt = dl.height_pt;
                    let sx = dl.width_pt / nums[2];
                    let sy = dl.height_pt / nums[3];
                    cur_xf = cur_xf.then(Affine2D {
                        a: sx,
                        b: 0.0,
                        c: 0.0,
                        d: sy,
                        e: -nums[0] * sx,
                        f: -nums[1] * sy,
                    });
                }
            } else {
                if let Some(w) = w_attr {
                    dl.width_pt = w.max(1.0);
                }
                if let Some(h) = h_attr {
                    dl.height_pt = h.max(1.0);
                    dl.baseline_pt = dl.height_pt;
                }
            }
        }

        let parent_style = style_stack.last().cloned().unwrap_or_default();
        let elem_style =
            resolve_element_style(&tag_name, &attrs, &class_stack, &css_rules, &gradients);
        let cur_style = parent_style.merge_over(&elem_style);

        if in_defs_depth == 0 && in_style_depth == 0 {
            match tag_name.as_str() {
                "rect" => {
                    let x = attrs.get("x").and_then(|v| parse_svg_num(v)).unwrap_or(0.0);
                    let y = attrs.get("y").and_then(|v| parse_svg_num(v)).unwrap_or(0.0);
                    let w = attrs
                        .get("width")
                        .and_then(|v| parse_svg_num(v))
                        .unwrap_or(0.0);
                    let h = attrs
                        .get("height")
                        .and_then(|v| parse_svg_num(v))
                        .unwrap_or(0.0);
                    let rx = attrs
                        .get("rx")
                        .or_else(|| attrs.get("ry"))
                        .and_then(|v| parse_svg_num(v))
                        .unwrap_or(0.0);
                    if w > 0.0 && h > 0.0 {
                        let (p0x, p0y) = cur_xf.apply(x, y);
                        let (p1x, p1y) = cur_xf.apply(x + w, y + h);
                        let rx_scaled = rx * cur_xf.scale_factor();
                        let rw = (p1x - p0x).abs();
                        let rh = (p1y - p0y).abs();
                        let rx0 = p0x.min(p1x);
                        let ry0 = p0y.min(p1y);
                        if let Some(Some(fill_rgba)) = cur_style.fill {
                            dl.commands.push(OrbitVectorCmdC {
                                op: OrbitVectorOp::FillRect as u16,
                                flags: 0,
                                rgba: apply_opacity(fill_rgba, cur_style.opacity),
                                x: rx0,
                                y: ry0,
                                w: rw,
                                h: rh,
                                param_a: rx_scaled,
                                aux_offset: 0,
                                aux_count: 0,
                            });
                        }
                        if let Some(Some(stroke_rgba)) = cur_style.stroke {
                            dl.commands.push(OrbitVectorCmdC {
                                op: OrbitVectorOp::StrokeRect as u16,
                                flags: if cur_style.dashed {
                                    VEC_STROKE_FLAG_DASHED
                                } else {
                                    0
                                },
                                rgba: apply_opacity(stroke_rgba, cur_style.opacity),
                                x: rx0,
                                y: ry0,
                                w: rw,
                                h: rh,
                                param_a: cur_style.stroke_width.unwrap_or(1.0)
                                    * cur_xf.scale_factor(),
                                aux_offset: (rx_scaled * 100.0) as u32,
                                aux_count: 0,
                            });
                        }
                    }
                }
                "circle" | "ellipse" => {
                    let cx = attrs
                        .get("cx")
                        .and_then(|v| parse_svg_num(v))
                        .unwrap_or(0.0);
                    let cy = attrs
                        .get("cy")
                        .and_then(|v| parse_svg_num(v))
                        .unwrap_or(0.0);
                    let (rx, ry) = if tag_name == "circle" {
                        let r = attrs.get("r").and_then(|v| parse_svg_num(v)).unwrap_or(0.0);
                        (r, r)
                    } else {
                        (
                            attrs
                                .get("rx")
                                .and_then(|v| parse_svg_num(v))
                                .unwrap_or(0.0),
                            attrs
                                .get("ry")
                                .and_then(|v| parse_svg_num(v))
                                .unwrap_or(0.0),
                        )
                    };
                    if rx > 0.0 && ry > 0.0 {
                        let seg_start = dl.segments.len() as u32;
                        push_ellipse_bezier_segments(&mut dl.segments, cx, cy, rx, ry, cur_xf);
                        let seg_count = (dl.segments.len() as u32) - seg_start;
                        emit_path_cmds(&mut dl, seg_start, seg_count, &cur_style, cur_xf);
                    }
                }
                "line" => {
                    let x1 = attrs
                        .get("x1")
                        .and_then(|v| parse_svg_num(v))
                        .unwrap_or(0.0);
                    let y1 = attrs
                        .get("y1")
                        .and_then(|v| parse_svg_num(v))
                        .unwrap_or(0.0);
                    let x2 = attrs
                        .get("x2")
                        .and_then(|v| parse_svg_num(v))
                        .unwrap_or(0.0);
                    let y2 = attrs
                        .get("y2")
                        .and_then(|v| parse_svg_num(v))
                        .unwrap_or(0.0);
                    if let Some(Some(stroke_rgba)) = cur_style.stroke.or(Some(Some(default_fg))) {
                        let (ax, ay) = cur_xf.apply(x1, y1);
                        let (bx, by) = cur_xf.apply(x2, y2);
                        let sw = cur_style.stroke_width.unwrap_or(1.0) * cur_xf.scale_factor();
                        dl.commands.push(OrbitVectorCmdC {
                            op: OrbitVectorOp::DrawLine as u16,
                            flags: if cur_style.dashed {
                                VEC_STROKE_FLAG_DASHED
                            } else {
                                0
                            },
                            rgba: apply_opacity(stroke_rgba, cur_style.opacity),
                            x: ax,
                            y: ay,
                            w: bx,
                            h: by,
                            param_a: sw,
                            aux_offset: 0,
                            aux_count: 0,
                        });
                        if attrs.contains_key("marker-end") {
                            emit_arrowhead(&mut dl, ax, ay, bx, by, sw, stroke_rgba);
                        }
                    }
                }
                "polyline" | "polygon" => {
                    if let Some(pts_raw) = attrs.get("points") {
                        let nums = collect_svg_numbers(pts_raw);
                        if nums.len() >= 4 {
                            let seg_start = dl.segments.len() as u32;
                            let (x0, y0) = cur_xf.apply(nums[0], nums[1]);
                            dl.segments.push(OrbitPathSegC {
                                seg_op: OrbitPathSegOp::MoveTo as u32,
                                p: [x0, y0, 0.0, 0.0, 0.0, 0.0],
                            });
                            let mut prev = (x0, y0);
                            let mut last = (x0, y0);
                            let mut idx = 2usize;
                            while idx + 1 < nums.len() {
                                prev = last;
                                last = cur_xf.apply(nums[idx], nums[idx + 1]);
                                dl.segments.push(OrbitPathSegC {
                                    seg_op: OrbitPathSegOp::LineTo as u32,
                                    p: [last.0, last.1, 0.0, 0.0, 0.0, 0.0],
                                });
                                idx += 2;
                            }
                            if tag_name == "polygon" {
                                dl.segments.push(OrbitPathSegC {
                                    seg_op: OrbitPathSegOp::Close as u32,
                                    p: [0.0; 6],
                                });
                            }
                            let seg_count = (dl.segments.len() as u32) - seg_start;
                            let mut poly_style = cur_style.clone();
                            if tag_name == "polyline" && elem_style.fill.is_none() {
                                poly_style.fill = Some(None);
                            }
                            emit_path_cmds(&mut dl, seg_start, seg_count, &poly_style, cur_xf);
                            if attrs.contains_key("marker-end")
                                && let Some(Some(sc)) = poly_style.stroke
                            {
                                emit_arrowhead(
                                    &mut dl,
                                    prev.0,
                                    prev.1,
                                    last.0,
                                    last.1,
                                    poly_style.stroke_width.unwrap_or(1.2) * cur_xf.scale_factor(),
                                    sc,
                                );
                            }
                        }
                    }
                }
                "path" => {
                    if let Some(d_attr) = attrs.get("d") {
                        let seg_start = dl.segments.len() as u32;
                        let tail_dir = parse_svg_path_data(d_attr, cur_xf, &mut dl.segments);
                        let seg_count = (dl.segments.len() as u32) - seg_start;
                        if seg_count > 0 {
                            emit_path_cmds(&mut dl, seg_start, seg_count, &cur_style, cur_xf);
                            if attrs.contains_key("marker-end")
                                && let (Some((px, py, lx, ly)), Some(Some(sc))) =
                                    (tail_dir, cur_style.stroke)
                            {
                                emit_arrowhead(
                                    &mut dl,
                                    px,
                                    py,
                                    lx,
                                    ly,
                                    cur_style.stroke_width.unwrap_or(1.2) * cur_xf.scale_factor(),
                                    sc,
                                );
                            }
                        }
                    }
                }
                "text" | "tspan" => {
                    let base = active_text_pos
                        .as_ref()
                        .map_or((0.0, 0.0), |(bx, by, _)| (*bx, *by));
                    let x = attrs
                        .get("x")
                        .and_then(|v| parse_svg_num(v))
                        .unwrap_or(base.0)
                        + attrs
                            .get("dx")
                            .and_then(|v| parse_svg_num(v))
                            .unwrap_or(0.0);
                    let y = attrs
                        .get("y")
                        .and_then(|v| parse_svg_num(v))
                        .unwrap_or(base.1)
                        + attrs
                            .get("dy")
                            .and_then(|v| parse_svg_num(v))
                            .unwrap_or(0.0);
                    let (tx, ty) =
                        if tag_name == "text" || attrs.contains_key("x") || attrs.contains_key("y")
                        {
                            cur_xf.apply(x, y)
                        } else {
                            (x, y)
                        };
                    if !self_closing {
                        let mut scaled_st = cur_style.clone();
                        scaled_st.font_size =
                            Some(cur_style.font_size.unwrap_or(13.0) * cur_xf.scale_factor());
                        active_text_pos = Some((tx, ty, scaled_st));
                    }
                }
                _ => {}
            }
        }

        if !self_closing {
            tag_stack.push(tag_name);
            let own_classes = attrs
                .get("class")
                .map(|c| c.split_whitespace().map(ToOwned::to_owned).collect())
                .unwrap_or_default();
            class_stack.push(own_classes);
            transform_stack.push(cur_xf);
            style_stack.push(cur_style);
        }
    }

    Ok(dl)
}

fn emit_svg_text(
    dl: &mut OrbitVectorDisplayList,
    text: &str,
    x: f32,
    y: f32,
    st: &SvgStyleProps,
    default_fg: u32,
) {
    let rgba = apply_opacity(st.fill.flatten().unwrap_or(default_fg), st.opacity);
    let mut flags = st.text_anchor.unwrap_or(VEC_TEXT_ALIGN_START);
    if st.bold {
        flags |= VEC_TEXT_FLAG_BOLD;
    }
    if st.monospace {
        flags |= VEC_TEXT_FLAG_MONOSPACE;
    }
    dl.push_text(text, x, y, st.font_size.unwrap_or(13.0), rgba, flags);
}

fn emit_path_cmds(
    dl: &mut OrbitVectorDisplayList,
    seg_start: u32,
    seg_count: u32,
    st: &SvgStyleProps,
    xf: Affine2D,
) {
    if let Some(Some(fill_rgba)) = st.fill {
        dl.commands.push(OrbitVectorCmdC {
            op: OrbitVectorOp::FillPath as u16,
            flags: 0,
            rgba: apply_opacity(fill_rgba, st.opacity),
            x: 0.0,
            y: 0.0,
            w: 0.0,
            h: 0.0,
            param_a: 0.0,
            aux_offset: seg_start,
            aux_count: seg_count,
        });
    }
    if let Some(Some(stroke_rgba)) = st.stroke {
        dl.commands.push(OrbitVectorCmdC {
            op: OrbitVectorOp::StrokePath as u16,
            flags: if st.dashed { VEC_STROKE_FLAG_DASHED } else { 0 },
            rgba: apply_opacity(stroke_rgba, st.opacity),
            x: 0.0,
            y: 0.0,
            w: 0.0,
            h: 0.0,
            param_a: st.stroke_width.unwrap_or(1.0) * xf.scale_factor(),
            aux_offset: seg_start,
            aux_count: seg_count,
        });
    }
}

fn emit_arrowhead(
    dl: &mut OrbitVectorDisplayList,
    x1: f32,
    y1: f32,
    x2: f32,
    y2: f32,
    sw: f32,
    rgba: u32,
) {
    let dx = x2 - x1;
    let dy = y2 - y1;
    let dist = (dx * dx + dy * dy).sqrt();
    if dist < 0.5 {
        return;
    }
    let ux = dx / dist;
    let uy = dy / dist;
    let head_len = (5.5 * sw).clamp(5.5, 11.0);
    let head_half_w = head_len * 0.52;
    let bx = x2 - ux * head_len;
    let by = y2 - uy * head_len;
    let lx = bx - uy * head_half_w;
    let ly = by + ux * head_half_w;
    let rx = bx + uy * head_half_w;
    let ry = by - ux * head_half_w;

    let seg_start = dl.segments.len() as u32;
    dl.segments.push(OrbitPathSegC {
        seg_op: OrbitPathSegOp::MoveTo as u32,
        p: [x2, y2, 0.0, 0.0, 0.0, 0.0],
    });
    dl.segments.push(OrbitPathSegC {
        seg_op: OrbitPathSegOp::LineTo as u32,
        p: [lx, ly, 0.0, 0.0, 0.0, 0.0],
    });
    dl.segments.push(OrbitPathSegC {
        seg_op: OrbitPathSegOp::LineTo as u32,
        p: [rx, ry, 0.0, 0.0, 0.0, 0.0],
    });
    dl.segments.push(OrbitPathSegC {
        seg_op: OrbitPathSegOp::Close as u32,
        p: [0.0; 6],
    });
    dl.commands.push(OrbitVectorCmdC {
        op: OrbitVectorOp::FillPath as u16,
        flags: 0,
        rgba,
        x: 0.0,
        y: 0.0,
        w: 0.0,
        h: 0.0,
        param_a: 0.0,
        aux_offset: seg_start,
        aux_count: 4,
    });
}

fn push_ellipse_bezier_segments(
    segs: &mut Vec<OrbitPathSegC>,
    cx: f32,
    cy: f32,
    rx: f32,
    ry: f32,
    xf: Affine2D,
) {
    const K: f32 = 0.552_284_8;
    let kx = rx * K;
    let ky = ry * K;
    let (p0x, p0y) = xf.apply(cx + rx, cy);
    segs.push(OrbitPathSegC {
        seg_op: OrbitPathSegOp::MoveTo as u32,
        p: [p0x, p0y, 0.0, 0.0, 0.0, 0.0],
    });
    let quads = [
        (cx + rx, cy + ky, cx + kx, cy + ry, cx, cy + ry),
        (cx - kx, cy + ry, cx - rx, cy + ky, cx - rx, cy),
        (cx - rx, cy - ky, cx - kx, cy - ry, cx, cy - ry),
        (cx + kx, cy - ry, cx + rx, cy - ky, cx + rx, cy),
    ];
    for (c1x, c1y, c2x, c2y, ex, ey) in quads {
        let (a1, b1) = xf.apply(c1x, c1y);
        let (a2, b2) = xf.apply(c2x, c2y);
        let (a3, b3) = xf.apply(ex, ey);
        segs.push(OrbitPathSegC {
            seg_op: OrbitPathSegOp::CubicTo as u32,
            p: [a1, b1, a2, b2, a3, b3],
        });
    }
    segs.push(OrbitPathSegC {
        seg_op: OrbitPathSegOp::Close as u32,
        p: [0.0; 6],
    });
}

fn parse_svg_path_data(
    d: &str,
    xf: Affine2D,
    segs: &mut Vec<OrbitPathSegC>,
) -> Option<(f32, f32, f32, f32)> {
    let mut cur = (0.0f32, 0.0f32);
    let mut subpath_start = (0.0f32, 0.0f32);
    let mut prev_ctrl: Option<(f32, f32)> = None;
    let mut last_dir: Option<(f32, f32, f32, f32)> = None;

    let bytes = d.as_bytes();
    let mut i = 0usize;
    let mut cmd = b'M';

    let next_num = |idx: &mut usize| -> Option<f32> {
        while *idx < bytes.len() && (bytes[*idx].is_ascii_whitespace() || bytes[*idx] == b',') {
            *idx += 1;
        }
        if *idx >= bytes.len() {
            return None;
        }
        let start = *idx;
        if bytes[*idx] == b'+' || bytes[*idx] == b'-' {
            *idx += 1;
        }
        let mut saw_digit = false;
        let mut saw_dot = false;
        while *idx < bytes.len() {
            let c = bytes[*idx];
            if c.is_ascii_digit() {
                saw_digit = true;
                *idx += 1;
            } else if c == b'.' && !saw_dot {
                saw_dot = true;
                *idx += 1;
            } else if (c == b'e' || c == b'E') && saw_digit {
                *idx += 1;
                if *idx < bytes.len() && (bytes[*idx] == b'+' || bytes[*idx] == b'-') {
                    *idx += 1;
                }
            } else {
                break;
            }
        }
        if !saw_digit {
            *idx = start;
            return None;
        }
        d[start..*idx].parse::<f32>().ok().filter(|v| v.is_finite())
    };

    let next_flag = |idx: &mut usize| -> Option<bool> {
        while *idx < bytes.len() && (bytes[*idx].is_ascii_whitespace() || bytes[*idx] == b',') {
            *idx += 1;
        }
        match bytes.get(*idx).copied() {
            Some(b'0') => {
                *idx += 1;
                Some(false)
            }
            Some(b'1') => {
                *idx += 1;
                Some(true)
            }
            _ => None,
        }
    };

    while i < bytes.len() {
        if segs.len() >= MAX_PATH_SEGMENTS {
            break;
        }
        while i < bytes.len() && (bytes[i].is_ascii_whitespace() || bytes[i] == b',') {
            i += 1;
        }
        if i >= bytes.len() {
            break;
        }
        if bytes[i].is_ascii_alphabetic() {
            cmd = bytes[i];
            i += 1;
        }
        let is_rel = cmd.is_ascii_lowercase();
        match cmd.to_ascii_uppercase() {
            b'M' => {
                let (Some(mut x), Some(mut y)) = (next_num(&mut i), next_num(&mut i)) else {
                    break;
                };
                if is_rel {
                    x += cur.0;
                    y += cur.1;
                }
                cur = (x, y);
                subpath_start = cur;
                let (tx, ty) = xf.apply(x, y);
                segs.push(OrbitPathSegC {
                    seg_op: OrbitPathSegOp::MoveTo as u32,
                    p: [tx, ty, 0.0, 0.0, 0.0, 0.0],
                });
                prev_ctrl = None;
                cmd = if is_rel { b'l' } else { b'L' };
            }
            b'L' => {
                let (Some(mut x), Some(mut y)) = (next_num(&mut i), next_num(&mut i)) else {
                    break;
                };
                if is_rel {
                    x += cur.0;
                    y += cur.1;
                }
                let (p0x, p0y) = xf.apply(cur.0, cur.1);
                let (p1x, p1y) = xf.apply(x, y);
                last_dir = Some((p0x, p0y, p1x, p1y));
                cur = (x, y);
                segs.push(OrbitPathSegC {
                    seg_op: OrbitPathSegOp::LineTo as u32,
                    p: [p1x, p1y, 0.0, 0.0, 0.0, 0.0],
                });
                prev_ctrl = None;
            }
            b'H' => {
                let Some(mut x) = next_num(&mut i) else {
                    break;
                };
                if is_rel {
                    x += cur.0;
                }
                let (p0x, p0y) = xf.apply(cur.0, cur.1);
                let (p1x, p1y) = xf.apply(x, cur.1);
                last_dir = Some((p0x, p0y, p1x, p1y));
                cur.0 = x;
                segs.push(OrbitPathSegC {
                    seg_op: OrbitPathSegOp::LineTo as u32,
                    p: [p1x, p1y, 0.0, 0.0, 0.0, 0.0],
                });
                prev_ctrl = None;
            }
            b'V' => {
                let Some(mut y) = next_num(&mut i) else {
                    break;
                };
                if is_rel {
                    y += cur.1;
                }
                let (p0x, p0y) = xf.apply(cur.0, cur.1);
                let (p1x, p1y) = xf.apply(cur.0, y);
                last_dir = Some((p0x, p0y, p1x, p1y));
                cur.1 = y;
                segs.push(OrbitPathSegC {
                    seg_op: OrbitPathSegOp::LineTo as u32,
                    p: [p1x, p1y, 0.0, 0.0, 0.0, 0.0],
                });
                prev_ctrl = None;
            }
            b'C' => {
                let (
                    Some(mut x1),
                    Some(mut y1),
                    Some(mut x2),
                    Some(mut y2),
                    Some(mut x),
                    Some(mut y),
                ) = (
                    next_num(&mut i),
                    next_num(&mut i),
                    next_num(&mut i),
                    next_num(&mut i),
                    next_num(&mut i),
                    next_num(&mut i),
                )
                else {
                    break;
                };
                if is_rel {
                    x1 += cur.0;
                    y1 += cur.1;
                    x2 += cur.0;
                    y2 += cur.1;
                    x += cur.0;
                    y += cur.1;
                }
                let (a1, b1) = xf.apply(x1, y1);
                let (a2, b2) = xf.apply(x2, y2);
                let (a3, b3) = xf.apply(x, y);
                last_dir = Some((a2, b2, a3, b3));
                cur = (x, y);
                prev_ctrl = Some((x2, y2));
                segs.push(OrbitPathSegC {
                    seg_op: OrbitPathSegOp::CubicTo as u32,
                    p: [a1, b1, a2, b2, a3, b3],
                });
            }
            b'S' => {
                let (Some(mut x2), Some(mut y2), Some(mut x), Some(mut y)) = (
                    next_num(&mut i),
                    next_num(&mut i),
                    next_num(&mut i),
                    next_num(&mut i),
                ) else {
                    break;
                };
                if is_rel {
                    x2 += cur.0;
                    y2 += cur.1;
                    x += cur.0;
                    y += cur.1;
                }
                let (x1, y1) = match prev_ctrl {
                    Some((px, py)) => (2.0 * cur.0 - px, 2.0 * cur.1 - py),
                    None => cur,
                };
                let (a1, b1) = xf.apply(x1, y1);
                let (a2, b2) = xf.apply(x2, y2);
                let (a3, b3) = xf.apply(x, y);
                last_dir = Some((a2, b2, a3, b3));
                cur = (x, y);
                prev_ctrl = Some((x2, y2));
                segs.push(OrbitPathSegC {
                    seg_op: OrbitPathSegOp::CubicTo as u32,
                    p: [a1, b1, a2, b2, a3, b3],
                });
            }
            b'Q' => {
                let (Some(mut x1), Some(mut y1), Some(mut x), Some(mut y)) = (
                    next_num(&mut i),
                    next_num(&mut i),
                    next_num(&mut i),
                    next_num(&mut i),
                ) else {
                    break;
                };
                if is_rel {
                    x1 += cur.0;
                    y1 += cur.1;
                    x += cur.0;
                    y += cur.1;
                }
                let (a1, b1) = xf.apply(x1, y1);
                let (a2, b2) = xf.apply(x, y);
                last_dir = Some((a1, b1, a2, b2));
                cur = (x, y);
                prev_ctrl = Some((x1, y1));
                segs.push(OrbitPathSegC {
                    seg_op: OrbitPathSegOp::QuadTo as u32,
                    p: [a1, b1, a2, b2, 0.0, 0.0],
                });
            }
            b'T' => {
                let (Some(mut x), Some(mut y)) = (next_num(&mut i), next_num(&mut i)) else {
                    break;
                };
                if is_rel {
                    x += cur.0;
                    y += cur.1;
                }
                let (x1, y1) = match prev_ctrl {
                    Some((px, py)) => (2.0 * cur.0 - px, 2.0 * cur.1 - py),
                    None => cur,
                };
                let (a1, b1) = xf.apply(x1, y1);
                let (a2, b2) = xf.apply(x, y);
                last_dir = Some((a1, b1, a2, b2));
                cur = (x, y);
                prev_ctrl = Some((x1, y1));
                segs.push(OrbitPathSegC {
                    seg_op: OrbitPathSegOp::QuadTo as u32,
                    p: [a1, b1, a2, b2, 0.0, 0.0],
                });
            }
            b'A' => {
                let (
                    Some(rx),
                    Some(ry),
                    Some(x_rot_deg),
                    Some(large_arc),
                    Some(sweep),
                    Some(mut x),
                    Some(mut y),
                ) = (
                    next_num(&mut i),
                    next_num(&mut i),
                    next_num(&mut i),
                    next_flag(&mut i),
                    next_flag(&mut i),
                    next_num(&mut i),
                    next_num(&mut i),
                )
                else {
                    break;
                };
                if is_rel {
                    x += cur.0;
                    y += cur.1;
                }
                let prev_pt = xf.apply(cur.0, cur.1);
                svg_arc_to_cubics(
                    cur.0, cur.1, rx, ry, x_rot_deg, large_arc, sweep, x, y, xf, segs,
                );
                let end_pt = xf.apply(x, y);
                last_dir = Some((prev_pt.0, prev_pt.1, end_pt.0, end_pt.1));
                cur = (x, y);
                prev_ctrl = None;
            }
            b'Z' => {
                cur = subpath_start;
                prev_ctrl = None;
                segs.push(OrbitPathSegC {
                    seg_op: OrbitPathSegOp::Close as u32,
                    p: [0.0; 6],
                });
                // `Z`/`z` takes zero arguments and cannot implicitly repeat!
                cmd = 0;
            }
            _ => break,
        }
    }
    last_dir
}

/// Convert SVG 1.1 F.6.5 endpoint-parameterized elliptical arc into exact cubic Bézier segments.
#[allow(clippy::too_many_arguments)]
fn svg_arc_to_cubics(
    x1: f32,
    y1: f32,
    mut rx: f32,
    mut ry: f32,
    phi_deg: f32,
    large_arc: bool,
    sweep: bool,
    x2: f32,
    y2: f32,
    xf: Affine2D,
    segs: &mut Vec<OrbitPathSegC>,
) {
    if !x1.is_finite()
        || !y1.is_finite()
        || !rx.is_finite()
        || !ry.is_finite()
        || !phi_deg.is_finite()
        || !x2.is_finite()
        || !y2.is_finite()
    {
        return;
    }
    if (x1 - x2).abs() < 1e-5 && (y1 - y2).abs() < 1e-5 {
        return;
    }
    rx = rx.abs();
    ry = ry.abs();
    if rx < 1e-5 || ry < 1e-5 || rx > 1e7 || ry > 1e7 {
        let (tx, ty) = xf.apply(x2, y2);
        segs.push(OrbitPathSegC {
            seg_op: OrbitPathSegOp::LineTo as u32,
            p: [tx, ty, 0.0, 0.0, 0.0, 0.0],
        });
        return;
    }
    let phi = phi_deg.to_radians();
    let (sin_phi, cos_phi) = phi.sin_cos();
    let dx2 = (x1 - x2) * 0.5;
    let dy2 = (y1 - y2) * 0.5;
    let x1p = cos_phi * dx2 + sin_phi * dy2;
    let y1p = -sin_phi * dx2 + cos_phi * dy2;

    let lambda = (x1p * x1p) / (rx * rx) + (y1p * y1p) / (ry * ry);
    if lambda > 1.0 {
        let root = lambda.sqrt();
        rx *= root;
        ry *= root;
    }

    let rx2 = rx * rx;
    let ry2 = ry * ry;
    let x1p2 = x1p * x1p;
    let y1p2 = y1p * y1p;
    let denom = rx2 * y1p2 + ry2 * x1p2;
    let num = (rx2 * ry2 - denom).max(0.0);
    let sign = if large_arc == sweep { -1.0 } else { 1.0 };
    let coef = if denom > 1e-9 {
        sign * (num / denom).sqrt()
    } else {
        0.0
    };
    let cxp = coef * (rx * y1p / ry);
    let cyp = coef * (-ry * x1p / rx);
    let cx = cos_phi * cxp - sin_phi * cyp + (x1 + x2) * 0.5;
    let cy = sin_phi * cxp + cos_phi * cyp + (y1 + y2) * 0.5;

    let vec_angle = |ux: f32, uy: f32, vx: f32, vy: f32| -> f32 {
        let dot = ux * vx + uy * vy;
        let len = ((ux * ux + uy * uy) * (vx * vx + vy * vy)).sqrt().max(1e-9);
        let a = (dot / len).clamp(-1.0, 1.0).acos();
        if ux * vy - uy * vx < 0.0 { -a } else { a }
    };

    let ux = (x1p - cxp) / rx;
    let uy = (y1p - cyp) / ry;
    let vx = (-x1p - cxp) / rx;
    let vy = (-y1p - cyp) / ry;
    let theta1 = vec_angle(1.0, 0.0, ux, uy);
    let mut dtheta = vec_angle(ux, uy, vx, vy);
    if !sweep && dtheta > 0.0 {
        dtheta -= 2.0 * PI;
    } else if sweep && dtheta < 0.0 {
        dtheta += 2.0 * PI;
    }

    let steps = ((dtheta.abs() / (PI * 0.5)).ceil() as usize).clamp(1, 8);
    let step_angle = dtheta / (steps as f32);
    let alpha = (4.0 / 3.0) * (step_angle * 0.25).tan();

    let eval_pt = |ang: f32| -> (f32, f32, f32, f32) {
        let (s, c) = ang.sin_cos();
        let px = cx + cos_phi * rx * c - sin_phi * ry * s;
        let py = cy + sin_phi * rx * c + cos_phi * ry * s;
        let dx = -cos_phi * rx * s - sin_phi * ry * c;
        let dy = -sin_phi * rx * s + cos_phi * ry * c;
        (px, py, dx, dy)
    };

    let mut t = theta1;
    let (mut px, mut py, mut dx1, mut dy1) = eval_pt(t);
    for _ in 0..steps {
        t += step_angle;
        let (nx, ny, dx2_d, dy2_d) = eval_pt(t);
        let (a1, b1) = xf.apply(px + alpha * dx1, py + alpha * dy1);
        let (a2, b2) = xf.apply(nx - alpha * dx2_d, ny - alpha * dy2_d);
        let (a3, b3) = xf.apply(nx, ny);
        segs.push(OrbitPathSegC {
            seg_op: OrbitPathSegOp::CubicTo as u32,
            p: [a1, b1, a2, b2, a3, b3],
        });
        px = nx;
        py = ny;
        dx1 = dx2_d;
        dy1 = dy2_d;
    }
}

fn extract_svg_styles_and_gradients(
    svg: &str,
    css_rules: &mut HashMap<String, SvgStyleProps>,
    gradients: &mut HashMap<String, u32>,
) {
    let lower = svg.to_ascii_lowercase();
    let mut cursor = 0usize;
    while let Some(s_rel) = lower[cursor..].find("<style") {
        let open_end = match lower[cursor + s_rel..].find('>') {
            Some(g) => cursor + s_rel + g + 1,
            None => break,
        };
        let close_start = match lower[open_end..].find("</style>") {
            Some(c) => open_end + c,
            None => break,
        };
        parse_css_stylesheet(&svg[open_end..close_start], css_rules);
        cursor = close_start + 8;
    }

    let mut g_cur = 0usize;
    while let Some(g_rel) = lower[g_cur..].find("<lineargradient") {
        let start = g_cur + g_rel;
        let Some(end_rel) = lower[start..].find("</lineargradient>") else {
            break;
        };
        let block = &svg[start..start + end_rel];
        if let Some(gt) = block.find('>') {
            let attrs = parse_xml_attrs(&block[15..gt]);
            if let Some(id) = attrs.get("id")
                && let Some(stop_idx) = block.to_ascii_lowercase().find("stop-color")
            {
                let tail = &block[stop_idx..];
                if let Some(color_val) = tail
                    .split([':', '=', '"', '\'', ';', '>'])
                    .nth(1)
                    .or_else(|| tail.split([':', '=', '"', '\'', ';', '>']).nth(2))
                    .and_then(parse_svg_color)
                {
                    gradients.insert(id.clone(), color_val);
                }
            }
        }
        g_cur = start + end_rel + 17;
    }
}

fn parse_css_stylesheet(css: &str, rules: &mut HashMap<String, SvgStyleProps>) {
    let mut rest = css;
    while let Some(brace_open) = rest.find('{') {
        let selectors = &rest[..brace_open];
        let after_open = &rest[brace_open + 1..];
        let Some(brace_close) = after_open.find('}') else {
            break;
        };
        let body = &after_open[..brace_close];
        rest = &after_open[brace_close + 1..];

        let mut props = SvgStyleProps::default();
        apply_inline_style_str(body, &mut props, &HashMap::new());
        for sel in selectors.split(',') {
            let clean = sel.trim();
            if clean.is_empty() {
                continue;
            }
            // Index by final class/tag token (e.g. `.node rect` -> `.node rect` and `.node` / `rect`)
            let entry = rules.entry(clean.to_string()).or_default();
            *entry = entry.merge_over(&props);
            if let Some(last_tok) = clean.split_whitespace().last()
                && last_tok.starts_with('.')
            {
                let e2 = rules.entry(last_tok.to_string()).or_default();
                *e2 = e2.merge_over(&props);
            }
        }
    }
}

fn resolve_element_style(
    tag_name: &str,
    attrs: &HashMap<String, String>,
    ancestor_classes: &[Vec<String>],
    css_rules: &HashMap<String, SvgStyleProps>,
    gradients: &HashMap<String, u32>,
) -> SvgStyleProps {
    let mut out = SvgStyleProps::default();
    if let Some(rule) = css_rules.get(tag_name) {
        out = out.merge_over(rule);
    }
    // Match descendant selectors from ancestor `<g class="node">` (e.g. `.node rect`, `.edgePath path`)
    for anc_list in ancestor_classes {
        for anc_cls in anc_list {
            let desc_tag = format!(".{anc_cls} {tag_name}");
            if let Some(rule) = css_rules.get(&desc_tag) {
                out = out.merge_over(rule);
            }
        }
    }
    if let Some(classes) = attrs.get("class") {
        for cls in classes.split_whitespace() {
            let dot_cls = format!(".{cls}");
            if let Some(rule) = css_rules.get(&dot_cls) {
                out = out.merge_over(rule);
            }
            let compound = format!(".{cls} {tag_name}");
            if let Some(rule) = css_rules.get(&compound) {
                out = out.merge_over(rule);
            }
            for anc_list in ancestor_classes {
                for anc_cls in anc_list {
                    let desc_cls = format!(".{anc_cls} .{cls}");
                    if let Some(rule) = css_rules.get(&desc_cls) {
                        out = out.merge_over(rule);
                    }
                }
            }
        }
    }
    for (k, v) in attrs {
        apply_style_kv(k, v, &mut out, gradients);
    }
    if let Some(inline) = attrs.get("style") {
        apply_inline_style_str(inline, &mut out, gradients);
    }
    out
}

fn apply_inline_style_str(style: &str, out: &mut SvgStyleProps, gradients: &HashMap<String, u32>) {
    for decl in style.split(';') {
        if let Some((k, v)) = decl.split_once(':') {
            apply_style_kv(k.trim(), v.trim(), out, gradients);
        }
    }
}

fn apply_style_kv(key: &str, val: &str, out: &mut SvgStyleProps, gradients: &HashMap<String, u32>) {
    let v = val.trim().trim_end_matches("!important").trim();
    match key.to_ascii_lowercase().as_str() {
        "fill" => {
            if v.eq_ignore_ascii_case("none") || v.eq_ignore_ascii_case("transparent") {
                out.fill = Some(None);
            } else if let Some(url_id) = v.strip_prefix("url(#").and_then(|s| s.strip_suffix(')'))
                && let Some(&grad_c) = gradients.get(url_id)
            {
                out.fill = Some(Some(grad_c));
            } else if let Some(c) = parse_svg_color(v) {
                out.fill = Some(Some(c));
            }
        }
        "stroke" => {
            if v.eq_ignore_ascii_case("none") || v.eq_ignore_ascii_case("transparent") {
                out.stroke = Some(None);
            } else if let Some(c) = parse_svg_color(v) {
                out.stroke = Some(Some(c));
            }
        }
        "stroke-width" => {
            if let Some(w) = parse_svg_num(v) {
                out.stroke_width = Some(w.max(0.0));
            }
        }
        "stroke-dasharray" => {
            out.dashed = !v.eq_ignore_ascii_case("none") && v != "0";
        }
        "font-size" => {
            if let Some(fs) = parse_svg_num(v) {
                out.font_size = Some(fs.max(6.0));
            }
        }
        "font-weight" => {
            if v.eq_ignore_ascii_case("bold") || v.parse::<u32>().is_ok_and(|w| w >= 600) {
                out.bold = true;
            }
        }
        "font-family" => {
            let vl = v.to_ascii_lowercase();
            if vl.contains("mono") || vl.contains("consolas") || vl.contains("courier") {
                out.monospace = true;
            }
        }
        "text-anchor" => {
            out.text_anchor = Some(match v.to_ascii_lowercase().as_str() {
                "middle" => VEC_TEXT_ALIGN_CENTER,
                "end" => VEC_TEXT_ALIGN_END,
                _ => VEC_TEXT_ALIGN_START,
            });
        }
        "opacity" | "fill-opacity" => {
            if let Some(op) = parse_svg_num(v) {
                out.opacity = Some(op.clamp(0.0, 1.0));
            }
        }
        _ => {}
    }
}

fn apply_opacity(rgba: u32, opacity: Option<f32>) -> u32 {
    let Some(op) = opacity else {
        return rgba;
    };
    let a = ((rgba & 0xFF) as f32 * op).round().clamp(0.0, 255.0) as u32;
    (rgba & 0xFFFF_FF00) | a
}

fn parse_svg_color(raw: &str) -> Option<u32> {
    let s = raw.trim();
    if let Some(hex) = s.strip_prefix('#') {
        if !hex.is_ascii() {
            return None;
        }
        return match hex.len() {
            3 => {
                let r = u8::from_str_radix(&hex[0..1], 16).ok()? * 17;
                let g = u8::from_str_radix(&hex[1..2], 16).ok()? * 17;
                let b = u8::from_str_radix(&hex[2..3], 16).ok()? * 17;
                Some(u32::from_be_bytes([r, g, b, 0xFF]))
            }
            6 => {
                let rgb = u32::from_str_radix(hex, 16).ok()?;
                Some((rgb << 8) | 0xFF)
            }
            8 => u32::from_str_radix(hex, 16).ok(),
            _ => None,
        };
    }
    let lower = s.to_ascii_lowercase();
    if let Some(inner) = lower
        .strip_prefix("rgba(")
        .or_else(|| lower.strip_prefix("rgb("))
        .and_then(|t| t.strip_suffix(')'))
    {
        let nums = collect_svg_numbers(inner);
        if nums.len() >= 3 {
            let r = nums[0].clamp(0.0, 255.0) as u8;
            let g = nums[1].clamp(0.0, 255.0) as u8;
            let b = nums[2].clamp(0.0, 255.0) as u8;
            let a = if nums.len() >= 4 {
                (nums[3].clamp(0.0, 1.0) * 255.0).round() as u8
            } else {
                255
            };
            return Some(u32::from_be_bytes([r, g, b, a]));
        }
    }
    match lower.as_str() {
        "black" => Some(0x0000_00FF),
        "white" => Some(0xFFFF_FFFF),
        "gray" | "grey" => Some(0x8080_80FF),
        "red" => Some(0xEF44_44FF),
        "green" => Some(0x22C5_5EFF),
        "blue" => Some(0x3B82_F6FF),
        "yellow" => Some(0xEAB3_08FF),
        "cyan" => Some(0x06B6_D4FF),
        "magenta" | "purple" => Some(0xA855_F7FF),
        "orange" => Some(0xF973_16FF),
        _ => None,
    }
}

fn parse_svg_transform(raw: &str) -> Affine2D {
    let mut xf = Affine2D::default();
    let mut rest = raw.trim().trim_start_matches(',').trim();
    while let Some(open) = rest.find('(') {
        let name = rest[..open]
            .trim()
            .trim_start_matches(',')
            .trim()
            .to_ascii_lowercase();
        let after = &rest[open + 1..];
        let Some(close) = after.find(')') else {
            break;
        };
        let nums = collect_svg_numbers(&after[..close]);
        rest = after[close + 1..].trim().trim_start_matches(',').trim();
        let step = match name.as_str() {
            "translate" if !nums.is_empty() => Affine2D {
                e: nums[0],
                f: nums.get(1).copied().unwrap_or(0.0),
                ..Default::default()
            },
            "scale" if !nums.is_empty() => {
                let sx = nums[0];
                let sy = nums.get(1).copied().unwrap_or(sx);
                Affine2D {
                    a: sx,
                    d: sy,
                    ..Default::default()
                }
            }
            "rotate" if !nums.is_empty() => {
                let (s, c) = nums[0].to_radians().sin_cos();
                if nums.len() >= 3 {
                    let (cx, cy) = (nums[1], nums[2]);
                    Affine2D {
                        e: cx,
                        f: cy,
                        ..Default::default()
                    }
                    .then(Affine2D {
                        a: c,
                        b: s,
                        c: -s,
                        d: c,
                        e: 0.0,
                        f: 0.0,
                    })
                    .then(Affine2D {
                        e: -cx,
                        f: -cy,
                        ..Default::default()
                    })
                } else {
                    Affine2D {
                        a: c,
                        b: s,
                        c: -s,
                        d: c,
                        e: 0.0,
                        f: 0.0,
                    }
                }
            }
            "matrix" if nums.len() == 6 => Affine2D {
                a: nums[0],
                b: nums[1],
                c: nums[2],
                d: nums[3],
                e: nums[4],
                f: nums[5],
            },
            _ => Affine2D::default(),
        };
        xf = xf.then(step);
    }
    xf
}

fn parse_svg_num(raw: &str) -> Option<f32> {
    let clean = raw
        .trim()
        .trim_end_matches("px")
        .trim_end_matches("pt")
        .trim_end_matches("em")
        .trim_end_matches('%')
        .trim();
    clean.parse::<f32>().ok().filter(|v| v.is_finite())
}

fn collect_svg_numbers(raw: &str) -> Vec<f32> {
    raw.split(|c: char| c.is_ascii_whitespace() || c == ',')
        .filter(|s| !s.is_empty())
        .filter_map(parse_svg_num)
        .collect()
}

fn parse_xml_attrs(raw: &str) -> HashMap<String, String> {
    let mut map = HashMap::new();
    let bytes = raw.as_bytes();
    let mut i = 0usize;
    while i < bytes.len() {
        while i < bytes.len() && bytes[i].is_ascii_whitespace() {
            i += 1;
        }
        let k_start = i;
        while i < bytes.len() && bytes[i] != b'=' && !bytes[i].is_ascii_whitespace() {
            i += 1;
        }
        if k_start == i {
            i += 1;
            continue;
        }
        let key = raw[k_start..i].to_ascii_lowercase();
        while i < bytes.len() && bytes[i].is_ascii_whitespace() {
            i += 1;
        }
        if i >= bytes.len() || bytes[i] != b'=' {
            continue;
        }
        i += 1;
        while i < bytes.len() && bytes[i].is_ascii_whitespace() {
            i += 1;
        }
        if i >= bytes.len() {
            break;
        }
        let quote = bytes[i];
        if quote == b'"' || quote == b'\'' {
            i += 1;
            let v_start = i;
            while i < bytes.len() && bytes[i] != quote {
                i += 1;
            }
            map.insert(key, decode_xml_entities(&raw[v_start..i]));
            if i < bytes.len() {
                i += 1;
            }
        } else {
            let v_start = i;
            while i < bytes.len() && !bytes[i].is_ascii_whitespace() {
                i += 1;
            }
            map.insert(key, decode_xml_entities(&raw[v_start..i]));
        }
    }
    map
}

fn decode_xml_entities(raw: &str) -> String {
    if !raw.contains('&') {
        return raw.to_string();
    }
    raw.replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
        .replace("&apos;", "'")
        .replace("&#39;", "'")
        .replace("&nbsp;", " ")
        .replace("&amp;", "&")
}

// ---------------------------------------------------------------------------
// 2. Pure-Rust 2D TeX / LaTeX Math Box-and-Glue Layout -> Vector Display List
// ---------------------------------------------------------------------------

#[derive(Clone)]
enum MathAst {
    Text {
        text: String,
        italic: bool,
        bold: bool,
        op_space: bool,
    },
    Row(Vec<MathAst>),
    Frac {
        num: Box<MathAst>,
        den: Box<MathAst>,
        has_bar: bool,
    },
    Scripts {
        base: Box<MathAst>,
        sub: Option<Box<MathAst>>,
        sup: Option<Box<MathAst>>,
        big_op: bool,
    },
    Sqrt {
        index: Option<Box<MathAst>>,
        body: Box<MathAst>,
    },
    Accent {
        kind: &'static str,
        body: Box<MathAst>,
    },
    Delimited {
        left: char,
        right: char,
        body: Box<MathAst>,
    },
    Matrix {
        left: Option<char>,
        right: Option<char>,
        rows: Vec<Vec<MathAst>>,
    },
    Space(f32),
}

struct MathBox {
    width: f32,
    ascent: f32,
    descent: f32,
    items: Vec<MathDrawItem>,
}

enum MathDrawItem {
    Text {
        x: f32,
        baseline_y: f32,
        font_size: f32,
        text: String,
        flags: u16,
    },
    Line {
        x1: f32,
        y1: f32,
        x2: f32,
        y2: f32,
        sw: f32,
    },
    Path(Vec<OrbitPathSegC>, f32),
}

const MAX_MATH_PARSE_DEPTH: usize = 48;

/// Compile a LaTeX math expression (`\frac`, `\binom`, `^`, `_`, `\sqrt`, `\sum_{i=1}^n`,
/// `\left( \begin{pmatrix} ... \end{pmatrix} \right)`) into a 2D positioned [`OrbitVectorDisplayList`].
pub fn compile_latex_math_to_display_list(
    latex: &str,
    display_mode: bool,
    base_font_size: f32,
    rgba: u32,
) -> Result<OrbitVectorDisplayList, VectorDisplayError> {
    let trimmed = latex
        .trim()
        .strip_prefix("$$")
        .and_then(|s| s.strip_suffix("$$"))
        .or_else(|| {
            latex
                .trim()
                .strip_prefix('$')
                .and_then(|s| s.strip_suffix('$'))
        })
        .unwrap_or(latex.trim())
        .trim();
    if trimmed.is_empty() {
        return Err(VectorDisplayError::EmptyInput);
    }

    let mut parser = LatexMathParser {
        src: trimmed,
        pos: 0,
    };
    let ast = parser.parse_sequence(None, 0);
    let safe_base = if base_font_size.is_finite() {
        base_font_size
    } else {
        15.0
    };
    let font_pt = safe_base.clamp(9.0, 48.0);
    let root_box = layout_math_box(&ast, font_pt, display_mode, 0);

    let pad_x = if display_mode { 6.0 } else { 1.5 };
    let pad_y = if display_mode { 5.0 } else { 1.5 };
    let baseline_y = pad_y + root_box.ascent;
    let total_w = (root_box.width + pad_x * 2.0).max(4.0);
    let total_h = (root_box.ascent + root_box.descent + pad_y * 2.0).max(font_pt);

    let mut dl = OrbitVectorDisplayList {
        width_pt: total_w,
        height_pt: total_h,
        baseline_pt: baseline_y,
        ..Default::default()
    };

    for item in root_box.items {
        match item {
            MathDrawItem::Text {
                x,
                baseline_y: by,
                font_size,
                text,
                flags,
            } => {
                dl.push_text(
                    &text,
                    pad_x + x,
                    baseline_y + by,
                    font_size,
                    rgba,
                    flags | VEC_TEXT_FLAG_MATH_SERIF,
                );
            }
            MathDrawItem::Line { x1, y1, x2, y2, sw } => {
                dl.commands.push(OrbitVectorCmdC {
                    op: OrbitVectorOp::DrawLine as u16,
                    flags: 0,
                    rgba,
                    x: pad_x + x1,
                    y: baseline_y + y1,
                    w: pad_x + x2,
                    h: baseline_y + y2,
                    param_a: sw,
                    aux_offset: 0,
                    aux_count: 0,
                });
            }
            MathDrawItem::Path(segs, sw) => {
                let start = dl.segments.len() as u32;
                for mut seg in segs {
                    seg.p[0] += pad_x;
                    seg.p[1] += baseline_y;
                    if seg.seg_op == OrbitPathSegOp::QuadTo as u32
                        || seg.seg_op == OrbitPathSegOp::CubicTo as u32
                    {
                        seg.p[2] += pad_x;
                        seg.p[3] += baseline_y;
                    }
                    if seg.seg_op == OrbitPathSegOp::CubicTo as u32 {
                        seg.p[4] += pad_x;
                        seg.p[5] += baseline_y;
                    }
                    dl.segments.push(seg);
                }
                let count = (dl.segments.len() as u32) - start;
                dl.commands.push(OrbitVectorCmdC {
                    op: OrbitVectorOp::StrokePath as u16,
                    flags: 0,
                    rgba,
                    x: 0.0,
                    y: 0.0,
                    w: 0.0,
                    h: 0.0,
                    param_a: sw,
                    aux_offset: start,
                    aux_count: count,
                });
            }
        }
    }

    Ok(dl)
}

struct LatexMathParser<'a> {
    src: &'a str,
    pos: usize,
}

impl<'a> LatexMathParser<'a> {
    fn skip_ws(&mut self) {
        let b = self.src.as_bytes();
        while self.pos < b.len() && b[self.pos].is_ascii_whitespace() {
            self.pos += 1;
        }
    }

    fn peek_char(&self) -> Option<char> {
        self.src[self.pos..].chars().next()
    }

    fn next_char(&mut self) -> Option<char> {
        let ch = self.peek_char()?;
        self.pos += ch.len_utf8();
        Some(ch)
    }

    fn read_command_name(&mut self) -> &'a str {
        let start = self.pos;
        let b = self.src.as_bytes();
        if self.pos < b.len() && !b[self.pos].is_ascii_alphabetic() {
            let ch_len = self.src[self.pos..]
                .chars()
                .next()
                .map_or(1, char::len_utf8);
            self.pos += ch_len;
            return &self.src[start..self.pos];
        }
        while self.pos < b.len() && b[self.pos].is_ascii_alphabetic() {
            self.pos += 1;
        }
        &self.src[start..self.pos]
    }

    fn parse_group_or_atom(&mut self, depth: usize) -> MathAst {
        if depth > MAX_MATH_PARSE_DEPTH {
            return MathAst::Text {
                text: "…".into(),
                italic: false,
                bold: false,
                op_space: false,
            };
        }
        self.skip_ws();
        if self.peek_char() == Some('{') {
            self.next_char();
            self.parse_sequence(Some('}'), depth + 1)
        } else {
            self.parse_primary_atom(depth + 1)
        }
    }

    fn parse_sequence(&mut self, stop_char: Option<char>, depth: usize) -> MathAst {
        if depth > MAX_MATH_PARSE_DEPTH {
            if let Some(sc) = stop_char
                && let Some(rel) = self.src[self.pos..].find(sc)
            {
                self.pos += rel + sc.len_utf8();
            } else {
                self.pos = self.src.len();
            }
            return MathAst::Text {
                text: "…".into(),
                italic: false,
                bold: false,
                op_space: false,
            };
        }
        let mut nodes = Vec::new();
        while self.pos < self.src.len() {
            self.skip_ws();
            let Some(ch) = self.peek_char() else {
                break;
            };
            if Some(ch) == stop_char {
                self.next_char();
                break;
            }
            if ch == '}' {
                break;
            }
            if self.src[self.pos..].starts_with("\\right") {
                break;
            }
            if self.src[self.pos..].starts_with("\\end") {
                break;
            }
            let atom = self.parse_scripted_atom(depth + 1);
            nodes.push(atom);
        }
        if nodes.len() == 1 {
            nodes.pop().unwrap_or_else(|| MathAst::Row(Vec::new()))
        } else {
            MathAst::Row(nodes)
        }
    }

    fn parse_scripted_atom(&mut self, depth: usize) -> MathAst {
        let base = self.parse_primary_atom(depth);
        let big_op = matches!(
            &base,
            MathAst::Text { text, .. }
                if matches!(
                    text.as_str(),
                    "∑" | "∏" | "∫" | "∮" | "⋃" | "⋂" | "lim" | "max" | "min" | "sup" | "inf"
                )
        );
        let mut sub: Option<Box<MathAst>> = None;
        let mut sup: Option<Box<MathAst>> = None;
        loop {
            self.skip_ws();
            match self.peek_char() {
                Some('_') if sub.is_none() => {
                    self.next_char();
                    sub = Some(Box::new(self.parse_group_or_atom(depth + 1)));
                }
                Some('^') if sup.is_none() => {
                    self.next_char();
                    sup = Some(Box::new(self.parse_group_or_atom(depth + 1)));
                }
                Some('\'') if sup.is_none() => {
                    self.next_char();
                    sup = Some(Box::new(MathAst::Text {
                        text: "′".into(),
                        italic: false,
                        bold: false,
                        op_space: false,
                    }));
                }
                _ => break,
            }
        }
        if sub.is_some() || sup.is_some() {
            MathAst::Scripts {
                base: Box::new(base),
                sub,
                sup,
                big_op,
            }
        } else {
            base
        }
    }

    fn parse_primary_atom(&mut self, depth: usize) -> MathAst {
        if depth > MAX_MATH_PARSE_DEPTH {
            self.pos = self.src.len();
            return MathAst::Text {
                text: "…".into(),
                italic: false,
                bold: false,
                op_space: false,
            };
        }
        self.skip_ws();
        let Some(ch) = self.next_char() else {
            return MathAst::Row(Vec::new());
        };
        if ch == '{' {
            return self.parse_sequence(Some('}'), depth + 1);
        }
        if ch != '\\' {
            let is_alpha = ch.is_ascii_alphabetic();
            let is_op = matches!(ch, '+' | '-' | '=' | '<' | '>');
            let rendered = if ch == '-' { '−' } else { ch };
            return MathAst::Text {
                text: rendered.to_string(),
                italic: is_alpha,
                bold: false,
                op_space: is_op,
            };
        }

        let cmd = self.read_command_name();
        match cmd {
            "frac" | "dfrac" | "tfrac" => {
                let num = self.parse_group_or_atom(depth + 1);
                let den = self.parse_group_or_atom(depth + 1);
                MathAst::Frac {
                    num: Box::new(num),
                    den: Box::new(den),
                    has_bar: true,
                }
            }
            "binom" => {
                let num = self.parse_group_or_atom(depth + 1);
                let den = self.parse_group_or_atom(depth + 1);
                MathAst::Delimited {
                    left: '(',
                    right: ')',
                    body: Box::new(MathAst::Frac {
                        num: Box::new(num),
                        den: Box::new(den),
                        has_bar: false,
                    }),
                }
            }
            "sqrt" => {
                self.skip_ws();
                let index = if self.peek_char() == Some('[') {
                    self.next_char();
                    Some(Box::new(self.parse_sequence(Some(']'), depth + 1)))
                } else {
                    None
                };
                let body = self.parse_group_or_atom(depth + 1);
                MathAst::Sqrt {
                    index,
                    body: Box::new(body),
                }
            }
            "left" => {
                self.skip_ws();
                let lch = self.read_delimiter_char();
                let body = self.parse_sequence(None, depth + 1);
                self.skip_ws();
                let rch = if self.src[self.pos..].starts_with("\\right") {
                    self.pos += 6;
                    self.skip_ws();
                    self.read_delimiter_char()
                } else {
                    ')'
                };
                MathAst::Delimited {
                    left: lch,
                    right: rch,
                    body: Box::new(body),
                }
            }
            "begin" => self.parse_environment(depth + 1),
            "text" | "mathrm" | "operatorname" => {
                let raw = self.read_raw_brace_text();
                MathAst::Text {
                    text: raw,
                    italic: false,
                    bold: false,
                    op_space: false,
                }
            }
            "mathbf" | "boldsymbol" => {
                let raw = self.read_raw_brace_text();
                MathAst::Text {
                    text: raw,
                    italic: false,
                    bold: true,
                    op_space: false,
                }
            }
            "hat" | "bar" | "overline" | "underline" | "vec" | "tilde" => {
                let kind = match cmd {
                    "hat" => "hat",
                    "bar" | "overline" => "bar",
                    "underline" => "underline",
                    "vec" => "vec",
                    _ => "tilde",
                };
                MathAst::Accent {
                    kind,
                    body: Box::new(self.parse_group_or_atom(depth + 1)),
                }
            }
            "," | ";" => MathAst::Space(0.22),
            "quad" => MathAst::Space(1.0),
            "qquad" => MathAst::Space(2.0),
            "!" => MathAst::Space(-0.12),
            other => {
                let (sym, op_space) = resolve_tex_symbol(other);
                MathAst::Text {
                    text: sym.to_string(),
                    italic: false,
                    bold: false,
                    op_space,
                }
            }
        }
    }

    fn read_delimiter_char(&mut self) -> char {
        let Some(ch) = self.next_char() else {
            return '.';
        };
        if ch == '\\' {
            match self.read_command_name() {
                "{" | "lbrace" => '{',
                "}" | "rbrace" => '}',
                "|" | "Vert" => '‖',
                "langle" => '⟨',
                "rangle" => '⟩',
                _ => '|',
            }
        } else {
            ch
        }
    }

    fn read_raw_brace_text(&mut self) -> String {
        self.skip_ws();
        if self.peek_char() != Some('{') {
            return self.next_char().map(|c| c.to_string()).unwrap_or_default();
        }
        self.next_char();
        let start = self.pos;
        let mut depth = 1i32;
        while let Some(c) = self.next_char() {
            if c == '{' {
                depth += 1;
            } else if c == '}' {
                depth -= 1;
                if depth == 0 {
                    return self.src[start..self.pos - 1].to_string();
                }
            }
        }
        self.src[start..].to_string()
    }

    fn parse_environment(&mut self, depth: usize) -> MathAst {
        if depth > MAX_MATH_PARSE_DEPTH {
            self.pos = self.src.len();
            return MathAst::Text {
                text: "…".into(),
                italic: false,
                bold: false,
                op_space: false,
            };
        }
        let env_name = self.read_raw_brace_text();
        let (left, right) = match env_name.as_str() {
            "pmatrix" => (Some('('), Some(')')),
            "bmatrix" => (Some('['), Some(']')),
            "Bmatrix" => (Some('{'), Some('}')),
            "vmatrix" => (Some('|'), Some('|')),
            "cases" => (Some('{'), Some('.')),
            _ => (None, None),
        };
        let end_marker = format!("\\end{{{env_name}}}");
        let end_pos = self.src[self.pos..]
            .find(&end_marker)
            .map_or(self.src.len(), |rel| self.pos + rel);
        let inner = &self.src[self.pos..end_pos];
        self.pos = (end_pos + end_marker.len()).min(self.src.len());

        let mut rows = Vec::new();
        for raw_row in inner.split("\\\\") {
            let trimmed_row = raw_row.trim();
            if trimmed_row.is_empty() {
                continue;
            }
            let mut cols = Vec::new();
            for raw_col in trimmed_row.split('&') {
                let mut sub_p = LatexMathParser {
                    src: raw_col.trim(),
                    pos: 0,
                };
                cols.push(sub_p.parse_sequence(None, depth + 1));
            }
            rows.push(cols);
        }
        MathAst::Matrix { left, right, rows }
    }
}

fn layout_math_box(node: &MathAst, font_pt: f32, display_mode: bool, depth: usize) -> MathBox {
    if depth > MAX_MATH_PARSE_DEPTH + 8 {
        return MathBox {
            width: font_pt * 0.5,
            ascent: font_pt * 0.6,
            descent: font_pt * 0.2,
            items: Vec::new(),
        };
    }
    let axis_h = font_pt * 0.28; // TeX math axis above baseline
    let rule_sw = (font_pt * 0.055).max(0.8);

    match node {
        MathAst::Space(em) => MathBox {
            width: (em * font_pt).max(0.0),
            ascent: font_pt * 0.5,
            descent: 0.0,
            items: Vec::new(),
        },
        MathAst::Text {
            text,
            italic,
            bold,
            op_space,
        } => {
            let char_w: f32 = text
                .chars()
                .map(|c| {
                    if c.is_ascii() {
                        font_pt * 0.54
                    } else if matches!(c, '∑' | '∏' | '∫' | '∮') {
                        font_pt * if display_mode { 1.15 } else { 0.85 }
                    } else {
                        font_pt * 0.68
                    }
                })
                .sum();
            let pad = if *op_space { font_pt * 0.20 } else { 0.0 };
            let effective_pt = if display_mode && matches!(text.as_str(), "∑" | "∏" | "∫" | "∮")
            {
                font_pt * 1.35
            } else {
                font_pt
            };
            let mut flags = VEC_TEXT_ALIGN_START;
            if *italic {
                flags |= VEC_TEXT_FLAG_ITALIC;
            }
            if *bold {
                flags |= VEC_TEXT_FLAG_BOLD;
            }
            MathBox {
                width: char_w + pad * 2.0,
                ascent: effective_pt * 0.78,
                descent: effective_pt * 0.24,
                items: vec![MathDrawItem::Text {
                    x: pad,
                    baseline_y: 0.0,
                    font_size: effective_pt,
                    text: text.clone(),
                    flags,
                }],
            }
        }
        MathAst::Row(children) => {
            let mut x = 0.0f32;
            let mut ascent = font_pt * 0.6;
            let mut descent = font_pt * 0.2;
            let mut items = Vec::new();
            for ch in children {
                let mut cb = layout_math_box(ch, font_pt, display_mode, depth + 1);
                ascent = ascent.max(cb.ascent);
                descent = descent.max(cb.descent);
                translate_math_items(&mut cb.items, x, 0.0);
                items.extend(cb.items);
                x += cb.width;
            }
            MathBox {
                width: x,
                ascent,
                descent,
                items,
            }
        }
        MathAst::Frac { num, den, has_bar } => {
            let child_pt = if display_mode {
                font_pt * 0.90
            } else {
                (font_pt * 0.74).max(8.5)
            };
            let mut nb = layout_math_box(num, child_pt, false, depth + 1);
            let mut db = layout_math_box(den, child_pt, false, depth + 1);
            let pad = font_pt * 0.16;
            let w = nb.width.max(db.width) + pad * 2.0;
            let gap = font_pt * 0.18;

            // Numerator sits above `-axis_h`; denominator sits below `-axis_h`
            let num_baseline = -axis_h - gap - nb.descent;
            let den_baseline = -axis_h + gap + db.ascent;
            translate_math_items(&mut nb.items, (w - nb.width) * 0.5, num_baseline);
            translate_math_items(&mut db.items, (w - db.width) * 0.5, den_baseline);

            let mut items = Vec::with_capacity(nb.items.len() + db.items.len() + 1);
            items.extend(nb.items);
            items.extend(db.items);
            if *has_bar {
                items.push(MathDrawItem::Line {
                    x1: pad * 0.4,
                    y1: -axis_h,
                    x2: w - pad * 0.4,
                    y2: -axis_h,
                    sw: rule_sw,
                });
            }
            MathBox {
                width: w,
                ascent: (-num_baseline + nb.ascent).max(font_pt * 0.75),
                descent: (den_baseline + db.descent).max(font_pt * 0.25),
                items,
            }
        }
        MathAst::Scripts {
            base,
            sub,
            sup,
            big_op,
        } => {
            let mut bb = layout_math_box(base, font_pt, display_mode, depth + 1);
            let script_pt = (font_pt * 0.70).max(8.0);
            if *big_op && display_mode {
                // Display limits centered above and below big operator!
                let sup_b = sup
                    .as_ref()
                    .map(|s| layout_math_box(s, script_pt, false, depth + 1));
                let sub_b = sub
                    .as_ref()
                    .map(|s| layout_math_box(s, script_pt, false, depth + 1));
                let w = bb
                    .width
                    .max(sup_b.as_ref().map_or(0.0, |b| b.width))
                    .max(sub_b.as_ref().map_or(0.0, |b| b.width));
                translate_math_items(&mut bb.items, (w - bb.width) * 0.5, 0.0);
                let mut ascent = bb.ascent;
                let mut descent = bb.descent;
                let mut items = bb.items;
                if let Some(mut sp) = sup_b {
                    let y = -bb.ascent - font_pt * 0.12 - sp.descent;
                    translate_math_items(&mut sp.items, (w - sp.width) * 0.5, y);
                    ascent = ascent.max(-y + sp.ascent);
                    items.extend(sp.items);
                }
                if let Some(mut sb) = sub_b {
                    let y = bb.descent + font_pt * 0.14 + sb.ascent;
                    translate_math_items(&mut sb.items, (w - sb.width) * 0.5, y);
                    descent = descent.max(y + sb.descent);
                    items.extend(sb.items);
                }
                MathBox {
                    width: w + font_pt * 0.12,
                    ascent,
                    descent,
                    items,
                }
            } else {
                let mut ascent = bb.ascent;
                let mut descent = bb.descent;
                let mut script_w = 0.0f32;
                let base_w = bb.width;
                let mut items = bb.items;
                if let Some(s) = sup {
                    let mut sp = layout_math_box(s, script_pt, false, depth + 1);
                    let y = -(bb.ascent * 0.55).max(font_pt * 0.36);
                    script_w = script_w.max(sp.width);
                    ascent = ascent.max(-y + sp.ascent);
                    translate_math_items(&mut sp.items, base_w + font_pt * 0.04, y);
                    items.extend(sp.items);
                }
                if let Some(s) = sub {
                    let mut sb = layout_math_box(s, script_pt, false, depth + 1);
                    let y = (bb.descent * 0.65).max(font_pt * 0.22);
                    script_w = script_w.max(sb.width);
                    descent = descent.max(y + sb.descent);
                    translate_math_items(&mut sb.items, base_w + font_pt * 0.04, y);
                    items.extend(sb.items);
                }
                MathBox {
                    width: base_w + script_w + font_pt * 0.08,
                    ascent,
                    descent,
                    items,
                }
            }
        }
        MathAst::Sqrt { index, body } => {
            let mut inner = layout_math_box(body, font_pt, display_mode, depth + 1);
            let gap = font_pt * 0.15;
            let overbar_y = -inner.ascent - gap;
            let hook_w = font_pt * 0.55;
            let mut offset_x = hook_w;
            let mut items = Vec::new();
            let mut ascent = -overbar_y + rule_sw;

            if let Some(idx_ast) = index {
                let mut ib = layout_math_box(idx_ast, (font_pt * 0.60).max(7.5), false, depth + 1);
                let idx_x = 0.0;
                let idx_y = -inner.ascent * 0.45;
                offset_x = (ib.width * 0.75 + hook_w).max(hook_w);
                ascent = ascent.max(-idx_y + ib.ascent);
                translate_math_items(&mut ib.items, idx_x, idx_y);
                items.extend(ib.items);
            }

            let left_x = offset_x - hook_w;
            let bottom_y = inner.descent + gap * 0.5;
            let rad_segs = vec![
                OrbitPathSegC {
                    seg_op: OrbitPathSegOp::MoveTo as u32,
                    p: [left_x, -inner.ascent * 0.35, 0.0, 0.0, 0.0, 0.0],
                },
                OrbitPathSegC {
                    seg_op: OrbitPathSegOp::LineTo as u32,
                    p: [left_x + hook_w * 0.38, bottom_y, 0.0, 0.0, 0.0, 0.0],
                },
                OrbitPathSegC {
                    seg_op: OrbitPathSegOp::LineTo as u32,
                    p: [offset_x, overbar_y, 0.0, 0.0, 0.0, 0.0],
                },
                OrbitPathSegC {
                    seg_op: OrbitPathSegOp::LineTo as u32,
                    p: [offset_x + inner.width + gap, overbar_y, 0.0, 0.0, 0.0, 0.0],
                },
            ];
            items.push(MathDrawItem::Path(rad_segs, rule_sw));
            translate_math_items(&mut inner.items, offset_x + gap * 0.4, 0.0);
            items.extend(inner.items);
            MathBox {
                width: offset_x + inner.width + gap * 1.4,
                ascent,
                descent: bottom_y,
                items,
            }
        }
        MathAst::Accent { kind, body } => {
            let mut inner = layout_math_box(body, font_pt, display_mode, depth + 1);
            let top_y = -inner.ascent - font_pt * 0.10;
            match *kind {
                "underline" => {
                    let uy = inner.descent + font_pt * 0.10;
                    inner.items.push(MathDrawItem::Line {
                        x1: 0.0,
                        y1: uy,
                        x2: inner.width,
                        y2: uy,
                        sw: rule_sw,
                    });
                    inner.descent = uy + rule_sw;
                }
                "hat" => {
                    let mid = inner.width * 0.5;
                    inner.items.push(MathDrawItem::Path(
                        vec![
                            OrbitPathSegC {
                                seg_op: OrbitPathSegOp::MoveTo as u32,
                                p: [inner.width * 0.15, top_y, 0.0, 0.0, 0.0, 0.0],
                            },
                            OrbitPathSegC {
                                seg_op: OrbitPathSegOp::LineTo as u32,
                                p: [mid, top_y - font_pt * 0.16, 0.0, 0.0, 0.0, 0.0],
                            },
                            OrbitPathSegC {
                                seg_op: OrbitPathSegOp::LineTo as u32,
                                p: [inner.width * 0.85, top_y, 0.0, 0.0, 0.0, 0.0],
                            },
                        ],
                        rule_sw,
                    ));
                    inner.ascent += font_pt * 0.28;
                }
                _ => {
                    inner.items.push(MathDrawItem::Line {
                        x1: 0.0,
                        y1: top_y,
                        x2: inner.width,
                        y2: top_y,
                        sw: rule_sw,
                    });
                    inner.ascent += font_pt * 0.18;
                }
            }
            inner
        }
        MathAst::Delimited { left, right, body } => {
            let inner = layout_math_box(body, font_pt, display_mode, depth + 1);
            wrap_stretchy_delimiters(inner, Some(*left), Some(*right), font_pt, rule_sw)
        }
        MathAst::Matrix { left, right, rows } => {
            if rows.is_empty() {
                return MathBox {
                    width: 0.0,
                    ascent: font_pt * 0.5,
                    descent: 0.0,
                    items: Vec::new(),
                };
            }
            let cell_pt = (font_pt * 0.90).max(9.0);
            let col_count = rows.iter().map(Vec::len).max().unwrap_or(1).max(1);
            let mut col_widths = vec![0.0f32; col_count];
            let mut row_ascent = vec![cell_pt * 0.6; rows.len()];
            let mut row_descent = vec![cell_pt * 0.2; rows.len()];
            let mut laid_rows: Vec<Vec<MathBox>> = Vec::with_capacity(rows.len());

            for (ri, r) in rows.iter().enumerate() {
                let mut row_boxes = Vec::with_capacity(r.len());
                for (ci, cell) in r.iter().enumerate() {
                    let cb = layout_math_box(cell, cell_pt, false, depth + 1);
                    col_widths[ci] = col_widths[ci].max(cb.width);
                    row_ascent[ri] = row_ascent[ri].max(cb.ascent);
                    row_descent[ri] = row_descent[ri].max(cb.descent);
                    row_boxes.push(cb);
                }
                laid_rows.push(row_boxes);
            }

            let col_gap = font_pt * 0.55;
            let row_gap = font_pt * 0.30;
            let grid_w: f32 =
                col_widths.iter().sum::<f32>() + col_gap * (col_count.saturating_sub(1) as f32);
            let grid_h: f32 = row_ascent.iter().sum::<f32>()
                + row_descent.iter().sum::<f32>()
                + row_gap * (rows.len().saturating_sub(1) as f32);
            let top_y = -axis_h - grid_h * 0.5;

            let mut items = Vec::new();
            let mut cur_y = top_y;
            for (ri, row_boxes) in laid_rows.into_iter().enumerate() {
                let baseline = cur_y + row_ascent[ri];
                let mut cur_x = 0.0f32;
                for (ci, mut cb) in row_boxes.into_iter().enumerate() {
                    let cell_x = cur_x + (col_widths[ci] - cb.width) * 0.5;
                    translate_math_items(&mut cb.items, cell_x, baseline);
                    items.extend(cb.items);
                    cur_x += col_widths[ci] + col_gap;
                }
                cur_y = baseline + row_descent[ri] + row_gap;
            }
            let grid_box = MathBox {
                width: grid_w,
                ascent: (-top_y).max(font_pt * 0.6),
                descent: (top_y + grid_h).max(font_pt * 0.2),
                items,
            };
            wrap_stretchy_delimiters(grid_box, *left, *right, font_pt, rule_sw)
        }
    }
}

fn wrap_stretchy_delimiters(
    mut inner: MathBox,
    left: Option<char>,
    right: Option<char>,
    font_pt: f32,
    sw: f32,
) -> MathBox {
    let delim_w = font_pt * 0.38;
    let pad = font_pt * 0.12;
    let top_y = -inner.ascent - font_pt * 0.06;
    let bot_y = inner.descent + font_pt * 0.06;
    let mut items = Vec::new();
    let mut x_cursor = 0.0f32;

    if let Some(lch) = left.filter(|&c| c != '.') {
        if let Some(segs) =
            build_stretchy_delimiter_path(lch, true, x_cursor, top_y, bot_y, delim_w)
        {
            items.push(MathDrawItem::Path(segs, sw));
        }
        x_cursor += delim_w + pad;
    }
    translate_math_items(&mut inner.items, x_cursor, 0.0);
    items.extend(inner.items);
    x_cursor += inner.width;

    if let Some(rch) = right.filter(|&c| c != '.') {
        x_cursor += pad;
        if let Some(segs) =
            build_stretchy_delimiter_path(rch, false, x_cursor, top_y, bot_y, delim_w)
        {
            items.push(MathDrawItem::Path(segs, sw));
        }
        x_cursor += delim_w;
    }

    MathBox {
        width: x_cursor,
        ascent: -top_y,
        descent: bot_y,
        items,
    }
}

fn build_stretchy_delimiter_path(
    ch: char,
    is_left: bool,
    x: f32,
    top_y: f32,
    bot_y: f32,
    w: f32,
) -> Option<Vec<OrbitPathSegC>> {
    let mid_y = (top_y + bot_y) * 0.5;
    let edge_x = if is_left { x + w * 0.85 } else { x + w * 0.15 };
    let bow_x = if is_left { x + w * 0.05 } else { x + w * 0.95 };
    match ch {
        '(' | ')' => Some(vec![
            OrbitPathSegC {
                seg_op: OrbitPathSegOp::MoveTo as u32,
                p: [edge_x, top_y, 0.0, 0.0, 0.0, 0.0],
            },
            OrbitPathSegC {
                seg_op: OrbitPathSegOp::QuadTo as u32,
                p: [bow_x, mid_y, edge_x, bot_y, 0.0, 0.0],
            },
        ]),
        '[' | ']' => {
            let spine_x = if is_left { x + w * 0.2 } else { x + w * 0.8 };
            Some(vec![
                OrbitPathSegC {
                    seg_op: OrbitPathSegOp::MoveTo as u32,
                    p: [edge_x, top_y, 0.0, 0.0, 0.0, 0.0],
                },
                OrbitPathSegC {
                    seg_op: OrbitPathSegOp::LineTo as u32,
                    p: [spine_x, top_y, 0.0, 0.0, 0.0, 0.0],
                },
                OrbitPathSegC {
                    seg_op: OrbitPathSegOp::LineTo as u32,
                    p: [spine_x, bot_y, 0.0, 0.0, 0.0, 0.0],
                },
                OrbitPathSegC {
                    seg_op: OrbitPathSegOp::LineTo as u32,
                    p: [edge_x, bot_y, 0.0, 0.0, 0.0, 0.0],
                },
            ])
        }
        '{' | '}' => {
            let spine_x = (edge_x + bow_x) * 0.5;
            Some(vec![
                OrbitPathSegC {
                    seg_op: OrbitPathSegOp::MoveTo as u32,
                    p: [edge_x, top_y, 0.0, 0.0, 0.0, 0.0],
                },
                OrbitPathSegC {
                    seg_op: OrbitPathSegOp::QuadTo as u32,
                    p: [spine_x, top_y, spine_x, (top_y + mid_y) * 0.5, 0.0, 0.0],
                },
                OrbitPathSegC {
                    seg_op: OrbitPathSegOp::LineTo as u32,
                    p: [bow_x, mid_y, 0.0, 0.0, 0.0, 0.0],
                },
                OrbitPathSegC {
                    seg_op: OrbitPathSegOp::LineTo as u32,
                    p: [spine_x, (mid_y + bot_y) * 0.5, 0.0, 0.0, 0.0, 0.0],
                },
                OrbitPathSegC {
                    seg_op: OrbitPathSegOp::QuadTo as u32,
                    p: [spine_x, bot_y, edge_x, bot_y, 0.0, 0.0],
                },
            ])
        }
        '|' => {
            let cx = x + w * 0.5;
            Some(vec![
                OrbitPathSegC {
                    seg_op: OrbitPathSegOp::MoveTo as u32,
                    p: [cx, top_y, 0.0, 0.0, 0.0, 0.0],
                },
                OrbitPathSegC {
                    seg_op: OrbitPathSegOp::LineTo as u32,
                    p: [cx, bot_y, 0.0, 0.0, 0.0, 0.0],
                },
            ])
        }
        '‖' => Some(vec![
            OrbitPathSegC {
                seg_op: OrbitPathSegOp::MoveTo as u32,
                p: [x + w * 0.3, top_y, 0.0, 0.0, 0.0, 0.0],
            },
            OrbitPathSegC {
                seg_op: OrbitPathSegOp::LineTo as u32,
                p: [x + w * 0.3, bot_y, 0.0, 0.0, 0.0, 0.0],
            },
            OrbitPathSegC {
                seg_op: OrbitPathSegOp::MoveTo as u32,
                p: [x + w * 0.7, top_y, 0.0, 0.0, 0.0, 0.0],
            },
            OrbitPathSegC {
                seg_op: OrbitPathSegOp::LineTo as u32,
                p: [x + w * 0.7, bot_y, 0.0, 0.0, 0.0, 0.0],
            },
        ]),
        '⟨' | '⟩' => Some(vec![
            OrbitPathSegC {
                seg_op: OrbitPathSegOp::MoveTo as u32,
                p: [edge_x, top_y, 0.0, 0.0, 0.0, 0.0],
            },
            OrbitPathSegC {
                seg_op: OrbitPathSegOp::LineTo as u32,
                p: [bow_x, mid_y, 0.0, 0.0, 0.0, 0.0],
            },
            OrbitPathSegC {
                seg_op: OrbitPathSegOp::LineTo as u32,
                p: [edge_x, bot_y, 0.0, 0.0, 0.0, 0.0],
            },
        ]),
        _ => None,
    }
}

fn translate_math_items(items: &mut [MathDrawItem], dx: f32, dy: f32) {
    if dx == 0.0 && dy == 0.0 {
        return;
    }
    for item in items {
        match item {
            MathDrawItem::Text { x, baseline_y, .. } => {
                *x += dx;
                *baseline_y += dy;
            }
            MathDrawItem::Line { x1, y1, x2, y2, .. } => {
                *x1 += dx;
                *y1 += dy;
                *x2 += dx;
                *y2 += dy;
            }
            MathDrawItem::Path(segs, _) => {
                for s in segs {
                    s.p[0] += dx;
                    s.p[1] += dy;
                    if s.seg_op == OrbitPathSegOp::QuadTo as u32
                        || s.seg_op == OrbitPathSegOp::CubicTo as u32
                    {
                        s.p[2] += dx;
                        s.p[3] += dy;
                    }
                    if s.seg_op == OrbitPathSegOp::CubicTo as u32 {
                        s.p[4] += dx;
                        s.p[5] += dy;
                    }
                }
            }
        }
    }
}

fn resolve_tex_symbol(cmd: &str) -> (&'static str, bool) {
    match cmd {
        "alpha" => ("α", false),
        "beta" => ("β", false),
        "gamma" => ("γ", false),
        "Gamma" => ("Γ", false),
        "delta" => ("δ", false),
        "Delta" => ("Δ", false),
        "epsilon" | "varepsilon" => ("ε", false),
        "zeta" => ("ζ", false),
        "eta" => ("η", false),
        "theta" | "vartheta" => ("θ", false),
        "Theta" => ("Θ", false),
        "kappa" => ("κ", false),
        "lambda" => ("λ", false),
        "Lambda" => ("Λ", false),
        "mu" => ("μ", false),
        "nu" => ("ν", false),
        "xi" => ("ξ", false),
        "Xi" => ("Ξ", false),
        "pi" => ("π", false),
        "Pi" => ("Π", false),
        "rho" => ("ρ", false),
        "sigma" => ("σ", false),
        "Sigma" => ("Σ", false),
        "tau" => ("τ", false),
        "phi" | "varphi" => ("φ", false),
        "Phi" => ("Φ", false),
        "chi" => ("χ", false),
        "psi" => ("ψ", false),
        "Psi" => ("Ψ", false),
        "omega" => ("ω", false),
        "Omega" => ("Ω", false),
        "sum" => ("∑", false),
        "prod" => ("∏", false),
        "int" => ("∫", false),
        "oint" => ("∮", false),
        "infty" => ("∞", false),
        "partial" => ("∂", false),
        "nabla" => ("∇", false),
        "forall" => ("∀", false),
        "exists" => ("∃", false),
        "in" => ("∈", true),
        "notin" => ("∉", true),
        "subset" => ("⊂", true),
        "subseteq" => ("⊆", true),
        "cup" => ("∪", true),
        "cap" => ("∩", true),
        "pm" => ("±", true),
        "mp" => ("∓", true),
        "times" => ("×", true),
        "div" => ("÷", true),
        "cdot" => ("·", true),
        "leq" | "le" => ("≤", true),
        "geq" | "ge" => ("≥", true),
        "neq" | "ne" => ("≠", true),
        "approx" => ("≈", true),
        "equiv" => ("≡", true),
        "sim" => ("∼", true),
        "to" | "rightarrow" => ("→", true),
        "leftarrow" => ("←", true),
        "Rightarrow" => ("⇒", true),
        "Leftarrow" => ("⇐", true),
        "leftrightarrow" => ("↔", true),
        "iff" | "Leftrightarrow" => ("⇔", true),
        "mapsto" => ("↦", true),
        "ldots" | "dots" => ("…", false),
        "cdots" => ("⋯", false),
        "lim" => ("lim", false),
        "max" => ("max", false),
        "min" => ("min", false),
        "sup" => ("sup", false),
        "inf" => ("inf", false),
        "sin" => ("sin", false),
        "cos" => ("cos", false),
        "tan" => ("tan", false),
        "log" => ("log", false),
        "ln" => ("ln", false),
        "exp" => ("exp", false),
        "{" => ("{", false),
        "}" => ("}", false),
        _ => ("?", false),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mermaid_like_svg_with_style_classes_arcs_and_text_compiles_and_roundtrips_binary() {
        let svg = r##"
        <svg viewBox="0 0 320 140" width="320" height="140">
          <style>
            .node rect { fill: #1e293b; stroke: #38bdf8; stroke-width: 2px; }
            .label { fill: #f8fafc; font-weight: bold; font-size: 14px; text-anchor: middle; }
          </style>
          <defs><marker id="arrow"></marker></defs>
          <g class="node" transform="translate(20, 30)">
            <rect x="0" y="0" width="120" height="48" rx="8" />
            <text class="label" x="60" y="29">OrbitEngine</text>
          </g>
          <path d="M 140 54 A 40 40 0 0 1 220 54 L 260 54" stroke="#94a3b8" stroke-width="1.5" fill="none" marker-end="url(#arrow)" />
        </svg>
        "##;

        let dl = compile_svg_to_display_list(svg, true).expect("compile svg");
        assert_eq!(dl.width_pt, 320.0);
        assert_eq!(dl.height_pt, 140.0);
        assert!(
            dl.commands
                .iter()
                .any(|c| c.op == OrbitVectorOp::FillRect as u16 && c.rgba == 0x1E29_3BFF),
            "must resolve CSS `.node rect` fill color"
        );
        assert!(
            dl.commands
                .iter()
                .any(|c| c.op == OrbitVectorOp::StrokePath as u16),
            "must compile SVG arc path into cubic Bezier segments"
        );
        let text_cmd = dl
            .commands
            .iter()
            .find(|c| c.op == OrbitVectorOp::DrawTextRun as u16)
            .expect("must emit text run");
        assert_eq!(dl.text_for_cmd(text_cmd), Some("OrbitEngine"));
        assert_eq!(text_cmd.x, 80.0); // translate(20, 30) + x=60

        let encoded = dl.encode_binary();
        let decoded = OrbitVectorDisplayList::decode_binary(&encoded).expect("decode binary");
        assert_eq!(dl, decoded);
    }

    #[test]
    fn latex_2d_math_layouts_fractions_radicals_limits_and_matrices_without_webview() {
        let expr = r"$$\sum_{i=1}^{n} \frac{-b \pm \sqrt{b^2 - 4ac}}{2a} = \begin{pmatrix} \alpha & \beta \\ \gamma & \delta \end{pmatrix}$$";
        let dl = compile_latex_math_to_display_list(expr, true, 16.0, 0xE2E8_F0FF)
            .expect("compile latex math");
        assert!(dl.width_pt > 120.0);
        assert!(dl.height_pt > 32.0);
        // Must contain fraction horizontal bar (`DrawLine`), radical + matrix parens (`StrokePath`), and glyphs (`DrawTextRun`)
        assert!(
            dl.commands
                .iter()
                .any(|c| c.op == OrbitVectorOp::DrawLine as u16)
        );
        assert!(
            dl.commands
                .iter()
                .filter(|c| c.op == OrbitVectorOp::StrokePath as u16)
                .count()
                >= 3,
            "expected radical + left/right stretchy matrix parentheses"
        );
        let all_texts: Vec<&str> = dl
            .commands
            .iter()
            .filter(|c| c.op == OrbitVectorOp::DrawTextRun as u16)
            .filter_map(|c| dl.text_for_cmd(c))
            .collect();
        assert!(all_texts.contains(&"∑"));
        assert!(all_texts.contains(&"±"));
        assert!(all_texts.contains(&"α"));
        assert!(all_texts.contains(&"δ"));
    }

    #[test]
    fn ovdl_rejects_path_z_infinite_loop_non_ascii_hex_deep_latex_and_nan_poisoning() {
        // 1. `<path d="Z 1"/>` + non-ASCII `fill="#中"` + comma-separated `transform` must never loop or panic!
        let tricky_svg = r##"<svg viewBox="0 0 100 100">
            <g transform="translate(10, 20), scale(2)">
                <rect x="0" y="0" width="10" height="10" fill="#中" />
                <path d="M 0 0 L 10 10 Z 1" stroke="#38bdf8" />
            </g>
        </svg>"##;
        let dl = compile_svg_to_display_list(tricky_svg, true).expect("tricky svg must compile");
        assert!(dl.segments.len() <= 4);
        let rect_cmd = dl
            .commands
            .iter()
            .find(|c| c.op == OrbitVectorOp::FillRect as u16)
            .expect("rect");
        assert_eq!(rect_cmd.w, 20.0, "comma-separated scale(2) must apply");

        // 2. 5,000 nested LaTeX braces & `\left(` + `NaN` font size must clamp safely without stack overflow!
        let mut deep_latex = String::with_capacity(10_100);
        for _ in 0..5_000 {
            deep_latex.push('{');
        }
        deep_latex.push('x');
        for _ in 0..5_000 {
            deep_latex.push('}');
        }
        let math_dl = compile_latex_math_to_display_list(&deep_latex, true, f32::NAN, 0xFFFF_FFFF)
            .expect("deep latex must terminate without stack overflow");
        assert!(math_dl.width_pt.is_finite() && math_dl.height_pt.is_finite());

        // 3. `OrbitVectorHeaderC` is strictly 32 bytes matching the wire header, and `decode_binary` rejects NaN!
        assert_eq!(std::mem::size_of::<OrbitVectorHeaderC>(), 32);
        let mut poisoned = dl.encode_binary();
        poisoned[8..12].copy_from_slice(&f32::NAN.to_bits().to_le_bytes());
        assert_eq!(
            OrbitVectorDisplayList::decode_binary(&poisoned),
            Err(VectorDisplayError::MalformedBinary)
        );
    }
}
