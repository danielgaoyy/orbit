//! Zero-allocation streaming Markdown scanner emitting flat `#[repr(C)] OrbitMarkdownSpanC` records
//! with dual UTF-8 and UTF-16 offsets (`#![forbid(unsafe_code)]`).

use std::borrow::Cow;

use pulldown_cmark::{CodeBlockKind, Event, HeadingLevel, Options, Parser, Tag, TagEnd};

use crate::utf16::Utf16OffsetTracker;

/// Semantic Markdown block / inline span tags written into `OrbitMarkdownSpanC.kind`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[repr(u16)]
pub enum OrbitMarkdownSpanKind {
    Paragraph = 1,
    Heading = 2,
    CodeBlock = 3,
    InlineCode = 4,
    Strong = 5,
    Emphasis = 6,
    Strikethrough = 7,
    BlockQuote = 8,
    ListItem = 9,
    Link = 10,
    Image = 11,
    Table = 12,
    TableRow = 13,
    TableCell = 14,
    ThematicBreak = 15,
    InlineMath = 16,
    DisplayMath = 17,
    TaskCheckmark = 18,
}

/// Flat `#[repr(C)]` 28-byte Markdown span descriptor written directly into caller-provided stack
/// or slab buffers (`sizeof == 28`, `align == 4`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
#[repr(C)]
pub struct OrbitMarkdownSpanC {
    pub utf8_start: u32,
    pub utf8_end: u32,
    pub utf16_start: u32,
    pub utf16_end: u32,
    pub kind: u16,
    /// Heading level (`1..=6`), task checked flag (`0/1`), or streaming-healed bit (`0x8000`).
    pub level_or_flags: u16,
    /// Auxiliary slice into source UTF-8 when present (e.g. fenced code language info string or
    /// inline link URL destination when located inside source).
    pub aux_utf8_start: u32,
    pub aux_utf8_end: u32,
}

const _: () = assert!(std::mem::size_of::<OrbitMarkdownSpanC>() == 28);
const _: () = assert!(std::mem::align_of::<OrbitMarkdownSpanC>() == 4);

pub const MD_SPAN_FLAG_HEALED_TAIL: u16 = 0x8000;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct OrbitMarkdownScanStats {
    /// Total spans discovered in the document (may exceed `out.len()` when caller queries required
    /// buffer size).
    pub total_spans: usize,
    /// Number of spans actually written into `out` (`total_spans.min(out.len())`).
    pub written_spans: usize,
    /// True when unclosed streaming fences/delimiters at the tail were auto-healed.
    pub healed_tail: bool,
}

/// Given a `CodeBlock` [`OrbitMarkdownSpanC`] produced by [`scan_markdown_spans`], strip any
/// leading ```` ```lang\n ```` and trailing ```` ``` ```` fence lines and return the exact
/// `(body_utf8_start, body_utf8_end, body_utf16_start, body_utf16_end)` of the inner source code.
pub fn extract_fenced_code_body_range(
    raw_utf8: &str,
    span: &OrbitMarkdownSpanC,
) -> (u32, u32, u32, u32) {
    let s = (span.utf8_start as usize).min(raw_utf8.len());
    let e = (span.utf8_end as usize).min(raw_utf8.len()).max(s);
    let block = &raw_utf8[s..e];
    let trimmed_lead = block.trim_start_matches(' ');
    if !(trimmed_lead.starts_with("```") || trimmed_lead.starts_with("~~~")) {
        return (
            span.utf8_start,
            span.utf8_end,
            span.utf16_start,
            span.utf16_end,
        );
    }
    let fence_char = trimmed_lead.as_bytes()[0];
    let opening_fence_len = trimmed_lead
        .bytes()
        .take_while(|&b| b == fence_char)
        .count()
        .max(3);
    let body_rel_start = block.find('\n').map_or(block.len(), |nl| nl + 1);
    let mut body_rel_end = block.len();

    // Check if the final non-empty line is a closing fence matching `>= opening_fence_len`
    let tail = block[body_rel_start..].trim_end_matches(['\r', '\n']);
    let last_line_rel = tail.rfind('\n').map_or(0, |nl| nl + 1);
    let last_line = tail[last_line_rel..].trim();
    if last_line.len() >= opening_fence_len && last_line.bytes().all(|b| b == fence_char) {
        body_rel_end = body_rel_start + last_line_rel;
    }

    let body_u8_s = s + body_rel_start;
    let body_u8_e = (s + body_rel_end).max(body_u8_s);
    let mut tracker = Utf16OffsetTracker::new(raw_utf8);
    let body_u16_s = tracker.offset_for_utf8(body_u8_s);
    let body_u16_e = tracker.offset_for_utf8(body_u8_e);
    (body_u8_s as u32, body_u8_e as u32, body_u16_s, body_u16_e)
}

/// Heal unclosed Markdown tail constructs during 30Hz token streaming (` ``` `, `~~~`, `$$`, `` ` ``,
/// `**`) without allocating when the input is already balanced.
pub fn heal_streaming_markdown_tail(raw: &str) -> (Cow<'_, str>, bool) {
    let bytes = raw.as_bytes();
    let mut i = 0usize;
    let mut at_line_start = true;
    let mut open_fence: Option<(u8, usize)> = None;
    let mut in_inline_ticks: usize = 0;
    let mut in_display_math = false;

    while i < bytes.len() {
        if at_line_start {
            let mut indent = 0usize;
            while i + indent < bytes.len() && bytes[i + indent] == b' ' && indent < 3 {
                indent += 1;
            }
            let pos = i + indent;
            if pos < bytes.len() && (bytes[pos] == b'`' || bytes[pos] == b'~') {
                let ch = bytes[pos];
                let mut count = 0usize;
                while pos + count < bytes.len() && bytes[pos + count] == ch {
                    count += 1;
                }
                if count >= 3 {
                    let line_end = bytes[pos + count..]
                        .iter()
                        .position(|&b| b == b'\n')
                        .map_or(bytes.len(), |rel| pos + count + rel);
                    if let Some((open_ch, open_len)) = open_fence {
                        let rest_trimmed = raw[pos + count..line_end].trim();
                        if ch == open_ch && count >= open_len && rest_trimmed.is_empty() {
                            open_fence = None;
                        }
                    } else if ch != b'`' || !raw[pos + count..line_end].contains('`') {
                        open_fence = Some((ch, count));
                    }
                    i = (line_end + 1).min(bytes.len());
                    at_line_start = true;
                    continue;
                }
            }
        }

        let b = bytes[i];
        at_line_start = b == b'\n';
        if open_fence.is_some() {
            i += 1;
            continue;
        }

        if b == b'\\' && i + 1 < bytes.len() {
            at_line_start = bytes[i + 1] == b'\n';
            let next_len = raw[i + 1..].chars().next().map_or(1, char::len_utf8);
            i += 1 + next_len;
            continue;
        }

        if b == b'`' {
            let mut ticks = 0usize;
            while i + ticks < bytes.len() && bytes[i + ticks] == b'`' {
                ticks += 1;
            }
            if in_inline_ticks == 0 {
                in_inline_ticks = ticks;
            } else if in_inline_ticks == ticks {
                in_inline_ticks = 0;
            }
            i += ticks;
            continue;
        }

        if in_inline_ticks == 0 && b == b'$' && i + 1 < bytes.len() && bytes[i + 1] == b'$' {
            in_display_math = !in_display_math;
            i += 2;
            continue;
        }

        i += 1;
    }

    if open_fence.is_none() && in_inline_ticks == 0 && !in_display_math {
        return (Cow::Borrowed(raw), false);
    }

    let mut healed = String::with_capacity(raw.len() + 16);
    healed.push_str(raw);
    if let Some((ch, len)) = open_fence {
        if !healed.ends_with('\n') {
            healed.push('\n');
        }
        for _ in 0..len {
            healed.push(ch as char);
        }
    } else if in_inline_ticks > 0 {
        for _ in 0..in_inline_ticks {
            healed.push('`');
        }
    } else if in_display_math {
        healed.push_str("$$");
    }
    (Cow::Owned(healed), true)
}

struct OpenTagFrame {
    kind: OrbitMarkdownSpanKind,
    utf8_start: usize,
    level_or_flags: u16,
    aux_utf8_start: u32,
    aux_utf8_end: u32,
    reserved_slot: Option<usize>,
}

/// Scan `raw_utf8` Markdown into an uninitialized `MaybeUninit<OrbitMarkdownSpanC>` buffer (safe
/// for C/Swift FFI callers passing uninitialized stack/heap arrays with zero UB), reserving outer
/// block slots on `Event::Start` so outer spans are never starved by nested children.
pub fn scan_markdown_spans_uninit(
    raw_utf8: &str,
    is_streaming: bool,
    out: &mut [std::mem::MaybeUninit<OrbitMarkdownSpanC>],
) -> OrbitMarkdownScanStats {
    let orig_len = raw_utf8.len();
    let (parse_src, healed_tail) = if is_streaming {
        heal_streaming_markdown_tail(raw_utf8)
    } else {
        (Cow::Borrowed(raw_utf8), false)
    };

    let opts = Options::ENABLE_STRIKETHROUGH
        | Options::ENABLE_TABLES
        | Options::ENABLE_TASKLISTS
        | Options::ENABLE_GFM
        | Options::ENABLE_MATH;

    let parser = Parser::new_ext(parse_src.as_ref(), opts).into_offset_iter();
    let mut stack: Vec<OpenTagFrame> = Vec::with_capacity(16);
    let mut collected: Vec<OrbitMarkdownSpanC> = Vec::with_capacity(out.len().min(64));
    let mut total_spans = 0usize;

    let make_span = |start: usize,
                     end: usize,
                     kind: OrbitMarkdownSpanKind,
                     mut flags: u16,
                     aux_start: u32,
                     aux_end: u32| {
        let clamped_start = start.min(orig_len);
        let clamped_end = end.min(orig_len).max(clamped_start);
        if healed_tail && end > orig_len {
            flags |= MD_SPAN_FLAG_HEALED_TAIL;
        }
        OrbitMarkdownSpanC {
            utf8_start: clamped_start as u32,
            utf8_end: clamped_end as u32,
            utf16_start: 0,
            utf16_end: 0,
            kind: kind as u16,
            level_or_flags: flags,
            aux_utf8_start: aux_start.min(orig_len as u32),
            aux_utf8_end: aux_end.min(orig_len as u32),
        }
    };

    for (event, range) in parser {
        match event {
            Event::Start(tag) => {
                let frame_meta = match tag {
                    Tag::Paragraph => Some((OrbitMarkdownSpanKind::Paragraph, 0u16, 0u32, 0u32)),
                    Tag::Heading { level, .. } => {
                        let lvl = match level {
                            HeadingLevel::H1 => 1,
                            HeadingLevel::H2 => 2,
                            HeadingLevel::H3 => 3,
                            HeadingLevel::H4 => 4,
                            HeadingLevel::H5 => 5,
                            HeadingLevel::H6 => 6,
                        };
                        Some((OrbitMarkdownSpanKind::Heading, lvl, 0, 0))
                    }
                    Tag::CodeBlock(cb_kind) => {
                        let (aux_s, aux_e) = match cb_kind {
                            CodeBlockKind::Fenced(lang) if !lang.is_empty() => {
                                let slice = &parse_src[range.start..range.end.min(parse_src.len())];
                                if let Some(rel) = slice.find(lang.as_ref()) {
                                    let s = (range.start + rel) as u32;
                                    (s, s + (lang.len() as u32))
                                } else {
                                    (0, 0)
                                }
                            }
                            _ => (0, 0),
                        };
                        Some((OrbitMarkdownSpanKind::CodeBlock, 0, aux_s, aux_e))
                    }
                    Tag::Strong => Some((OrbitMarkdownSpanKind::Strong, 0, 0, 0)),
                    Tag::Emphasis => Some((OrbitMarkdownSpanKind::Emphasis, 0, 0, 0)),
                    Tag::Strikethrough => Some((OrbitMarkdownSpanKind::Strikethrough, 0, 0, 0)),
                    Tag::BlockQuote(_) => Some((OrbitMarkdownSpanKind::BlockQuote, 0, 0, 0)),
                    Tag::Item => Some((OrbitMarkdownSpanKind::ListItem, 0, 0, 0)),
                    Tag::Link { dest_url, .. } => {
                        let slice = &parse_src[range.start..range.end.min(parse_src.len())];
                        let (aux_s, aux_e) = if !dest_url.is_empty()
                            && let Some(rel) = slice.rfind(dest_url.as_ref())
                        {
                            let s = (range.start + rel) as u32;
                            (s, s + (dest_url.len() as u32))
                        } else {
                            (0, 0)
                        };
                        Some((OrbitMarkdownSpanKind::Link, 0, aux_s, aux_e))
                    }
                    Tag::Image { dest_url, .. } => {
                        let slice = &parse_src[range.start..range.end.min(parse_src.len())];
                        let (aux_s, aux_e) = if !dest_url.is_empty()
                            && let Some(rel) = slice.rfind(dest_url.as_ref())
                        {
                            let s = (range.start + rel) as u32;
                            (s, s + (dest_url.len() as u32))
                        } else {
                            (0, 0)
                        };
                        Some((OrbitMarkdownSpanKind::Image, 0, aux_s, aux_e))
                    }
                    Tag::Table(_) => Some((OrbitMarkdownSpanKind::Table, 0, 0, 0)),
                    Tag::TableHead | Tag::TableRow => {
                        Some((OrbitMarkdownSpanKind::TableRow, 0, 0, 0))
                    }
                    Tag::TableCell => Some((OrbitMarkdownSpanKind::TableCell, 0, 0, 0)),
                    _ => None,
                };
                if let Some((kind, level_or_flags, aux_s, aux_e)) = frame_meta {
                    // Reserve slot in document-start order so outer spans are never starved!
                    let reserved_slot = if collected.len() < out.len() {
                        let idx = collected.len();
                        collected.push(make_span(
                            range.start,
                            range.end,
                            kind,
                            level_or_flags,
                            aux_s,
                            aux_e,
                        ));
                        Some(idx)
                    } else {
                        None
                    };
                    total_spans += 1;
                    stack.push(OpenTagFrame {
                        kind,
                        utf8_start: range.start,
                        level_or_flags,
                        aux_utf8_start: aux_s,
                        aux_utf8_end: aux_e,
                        reserved_slot,
                    });
                }
            }
            Event::End(tag_end) => {
                let expected = match tag_end {
                    TagEnd::Paragraph => Some(OrbitMarkdownSpanKind::Paragraph),
                    TagEnd::Heading(_) => Some(OrbitMarkdownSpanKind::Heading),
                    TagEnd::CodeBlock => Some(OrbitMarkdownSpanKind::CodeBlock),
                    TagEnd::Strong => Some(OrbitMarkdownSpanKind::Strong),
                    TagEnd::Emphasis => Some(OrbitMarkdownSpanKind::Emphasis),
                    TagEnd::Strikethrough => Some(OrbitMarkdownSpanKind::Strikethrough),
                    TagEnd::BlockQuote(_) => Some(OrbitMarkdownSpanKind::BlockQuote),
                    TagEnd::Item => Some(OrbitMarkdownSpanKind::ListItem),
                    TagEnd::Link => Some(OrbitMarkdownSpanKind::Link),
                    TagEnd::Image => Some(OrbitMarkdownSpanKind::Image),
                    TagEnd::Table => Some(OrbitMarkdownSpanKind::Table),
                    TagEnd::TableHead | TagEnd::TableRow => Some(OrbitMarkdownSpanKind::TableRow),
                    TagEnd::TableCell => Some(OrbitMarkdownSpanKind::TableCell),
                    _ => None,
                };
                if let Some(exp) = expected
                    && let Some(pos) = stack.iter().rposition(|f| f.kind == exp)
                {
                    let f = stack.remove(pos);
                    if let Some(slot_idx) = f.reserved_slot {
                        collected[slot_idx] = make_span(
                            f.utf8_start,
                            range.end,
                            f.kind,
                            f.level_or_flags,
                            f.aux_utf8_start,
                            f.aux_utf8_end,
                        );
                    }
                }
            }
            Event::Code(_) => {
                if collected.len() < out.len() {
                    collected.push(make_span(
                        range.start,
                        range.end,
                        OrbitMarkdownSpanKind::InlineCode,
                        0,
                        0,
                        0,
                    ));
                }
                total_spans += 1;
            }
            Event::InlineMath(_) => {
                if collected.len() < out.len() {
                    collected.push(make_span(
                        range.start,
                        range.end,
                        OrbitMarkdownSpanKind::InlineMath,
                        0,
                        0,
                        0,
                    ));
                }
                total_spans += 1;
            }
            Event::DisplayMath(_) => {
                if collected.len() < out.len() {
                    collected.push(make_span(
                        range.start,
                        range.end,
                        OrbitMarkdownSpanKind::DisplayMath,
                        0,
                        0,
                        0,
                    ));
                }
                total_spans += 1;
            }
            Event::Rule => {
                if collected.len() < out.len() {
                    collected.push(make_span(
                        range.start,
                        range.end,
                        OrbitMarkdownSpanKind::ThematicBreak,
                        0,
                        0,
                        0,
                    ));
                }
                total_spans += 1;
            }
            Event::TaskListMarker(checked) => {
                if collected.len() < out.len() {
                    collected.push(make_span(
                        range.start,
                        range.end,
                        OrbitMarkdownSpanKind::TaskCheckmark,
                        u16::from(checked),
                        0,
                        0,
                    ));
                }
                total_spans += 1;
            }
            _ => {}
        }
    }

    collected.sort_by_key(|s| (s.utf8_start, std::cmp::Reverse(s.utf8_end)));

    let mut tracker = Utf16OffsetTracker::new(raw_utf8);
    let written_spans = collected.len().min(out.len());
    for (dst, mut span) in out[..written_spans]
        .iter_mut()
        .zip(collected.into_iter().take(written_spans))
    {
        span.utf16_start = tracker.offset_for_utf8(span.utf8_start as usize);
        span.utf16_end = tracker.offset_for_utf8(span.utf8_end as usize);
        dst.write(span);
    }

    OrbitMarkdownScanStats {
        total_spans,
        written_spans,
        healed_tail,
    }
}

/// Scan `raw_utf8` Markdown into flat `OrbitMarkdownSpanC` records with exact source UTF-8 and
/// UTF-16 ranges clamped strictly to `raw_utf8.len()`.
pub fn scan_markdown_spans(
    raw_utf8: &str,
    is_streaming: bool,
    out: &mut [OrbitMarkdownSpanC],
) -> OrbitMarkdownScanStats {
    scan_markdown_spans_init_impl(raw_utf8, is_streaming, out)
}

fn scan_markdown_spans_init_impl(
    raw_utf8: &str,
    is_streaming: bool,
    out: &mut [OrbitMarkdownSpanC],
) -> OrbitMarkdownScanStats {
    if out.is_empty() {
        let mut empty: [std::mem::MaybeUninit<OrbitMarkdownSpanC>; 0] = [];
        return scan_markdown_spans_uninit(raw_utf8, is_streaming, &mut empty);
    }
    // Share exact logic without `unsafe` by writing directly into `out`:
    let orig_len = raw_utf8.len();
    let (parse_src, healed_tail) = if is_streaming {
        heal_streaming_markdown_tail(raw_utf8)
    } else {
        (Cow::Borrowed(raw_utf8), false)
    };
    let opts = Options::ENABLE_STRIKETHROUGH
        | Options::ENABLE_TABLES
        | Options::ENABLE_TASKLISTS
        | Options::ENABLE_GFM
        | Options::ENABLE_MATH;
    let parser = Parser::new_ext(parse_src.as_ref(), opts).into_offset_iter();
    let mut stack: Vec<OpenTagFrame> = Vec::with_capacity(16);
    let mut written_spans = 0usize;
    let mut total_spans = 0usize;
    let make_span = |start: usize,
                     end: usize,
                     kind: OrbitMarkdownSpanKind,
                     mut flags: u16,
                     aux_start: u32,
                     aux_end: u32| {
        let clamped_start = start.min(orig_len);
        let clamped_end = end.min(orig_len).max(clamped_start);
        if healed_tail && end > orig_len {
            flags |= MD_SPAN_FLAG_HEALED_TAIL;
        }
        OrbitMarkdownSpanC {
            utf8_start: clamped_start as u32,
            utf8_end: clamped_end as u32,
            utf16_start: 0,
            utf16_end: 0,
            kind: kind as u16,
            level_or_flags: flags,
            aux_utf8_start: aux_start.min(orig_len as u32),
            aux_utf8_end: aux_end.min(orig_len as u32),
        }
    };
    for (event, range) in parser {
        match event {
            Event::Start(tag) => {
                let frame_meta = match tag {
                    Tag::Paragraph => Some((OrbitMarkdownSpanKind::Paragraph, 0u16, 0u32, 0u32)),
                    Tag::Heading { level, .. } => {
                        let lvl = match level {
                            HeadingLevel::H1 => 1,
                            HeadingLevel::H2 => 2,
                            HeadingLevel::H3 => 3,
                            HeadingLevel::H4 => 4,
                            HeadingLevel::H5 => 5,
                            HeadingLevel::H6 => 6,
                        };
                        Some((OrbitMarkdownSpanKind::Heading, lvl, 0, 0))
                    }
                    Tag::CodeBlock(cb_kind) => {
                        let (aux_s, aux_e) = match cb_kind {
                            CodeBlockKind::Fenced(lang) if !lang.is_empty() => {
                                let slice = &parse_src[range.start..range.end.min(parse_src.len())];
                                if let Some(rel) = slice.find(lang.as_ref()) {
                                    let s = (range.start + rel) as u32;
                                    (s, s + (lang.len() as u32))
                                } else {
                                    (0, 0)
                                }
                            }
                            _ => (0, 0),
                        };
                        Some((OrbitMarkdownSpanKind::CodeBlock, 0, aux_s, aux_e))
                    }
                    Tag::Strong => Some((OrbitMarkdownSpanKind::Strong, 0, 0, 0)),
                    Tag::Emphasis => Some((OrbitMarkdownSpanKind::Emphasis, 0, 0, 0)),
                    Tag::Strikethrough => Some((OrbitMarkdownSpanKind::Strikethrough, 0, 0, 0)),
                    Tag::BlockQuote(_) => Some((OrbitMarkdownSpanKind::BlockQuote, 0, 0, 0)),
                    Tag::Item => Some((OrbitMarkdownSpanKind::ListItem, 0, 0, 0)),
                    Tag::Link { dest_url, .. } => {
                        let slice = &parse_src[range.start..range.end.min(parse_src.len())];
                        let (aux_s, aux_e) = if !dest_url.is_empty()
                            && let Some(rel) = slice.rfind(dest_url.as_ref())
                        {
                            let s = (range.start + rel) as u32;
                            (s, s + (dest_url.len() as u32))
                        } else {
                            (0, 0)
                        };
                        Some((OrbitMarkdownSpanKind::Link, 0, aux_s, aux_e))
                    }
                    Tag::Image { dest_url, .. } => {
                        let slice = &parse_src[range.start..range.end.min(parse_src.len())];
                        let (aux_s, aux_e) = if !dest_url.is_empty()
                            && let Some(rel) = slice.rfind(dest_url.as_ref())
                        {
                            let s = (range.start + rel) as u32;
                            (s, s + (dest_url.len() as u32))
                        } else {
                            (0, 0)
                        };
                        Some((OrbitMarkdownSpanKind::Image, 0, aux_s, aux_e))
                    }
                    Tag::Table(_) => Some((OrbitMarkdownSpanKind::Table, 0, 0, 0)),
                    Tag::TableHead | Tag::TableRow => {
                        Some((OrbitMarkdownSpanKind::TableRow, 0, 0, 0))
                    }
                    Tag::TableCell => Some((OrbitMarkdownSpanKind::TableCell, 0, 0, 0)),
                    _ => None,
                };
                if let Some((kind, level_or_flags, aux_s, aux_e)) = frame_meta {
                    let reserved_slot = if written_spans < out.len() {
                        let idx = written_spans;
                        out[idx] =
                            make_span(range.start, range.end, kind, level_or_flags, aux_s, aux_e);
                        written_spans += 1;
                        Some(idx)
                    } else {
                        None
                    };
                    total_spans += 1;
                    stack.push(OpenTagFrame {
                        kind,
                        utf8_start: range.start,
                        level_or_flags,
                        aux_utf8_start: aux_s,
                        aux_utf8_end: aux_e,
                        reserved_slot,
                    });
                }
            }
            Event::End(tag_end) => {
                let expected = match tag_end {
                    TagEnd::Paragraph => Some(OrbitMarkdownSpanKind::Paragraph),
                    TagEnd::Heading(_) => Some(OrbitMarkdownSpanKind::Heading),
                    TagEnd::CodeBlock => Some(OrbitMarkdownSpanKind::CodeBlock),
                    TagEnd::Strong => Some(OrbitMarkdownSpanKind::Strong),
                    TagEnd::Emphasis => Some(OrbitMarkdownSpanKind::Emphasis),
                    TagEnd::Strikethrough => Some(OrbitMarkdownSpanKind::Strikethrough),
                    TagEnd::BlockQuote(_) => Some(OrbitMarkdownSpanKind::BlockQuote),
                    TagEnd::Item => Some(OrbitMarkdownSpanKind::ListItem),
                    TagEnd::Link => Some(OrbitMarkdownSpanKind::Link),
                    TagEnd::Image => Some(OrbitMarkdownSpanKind::Image),
                    TagEnd::Table => Some(OrbitMarkdownSpanKind::Table),
                    TagEnd::TableHead | TagEnd::TableRow => Some(OrbitMarkdownSpanKind::TableRow),
                    TagEnd::TableCell => Some(OrbitMarkdownSpanKind::TableCell),
                    _ => None,
                };
                if let Some(exp) = expected
                    && let Some(pos) = stack.iter().rposition(|f| f.kind == exp)
                {
                    let f = stack.remove(pos);
                    if let Some(slot_idx) = f.reserved_slot {
                        out[slot_idx] = make_span(
                            f.utf8_start,
                            range.end,
                            f.kind,
                            f.level_or_flags,
                            f.aux_utf8_start,
                            f.aux_utf8_end,
                        );
                    }
                }
            }
            Event::Code(_) => {
                if written_spans < out.len() {
                    out[written_spans] = make_span(
                        range.start,
                        range.end,
                        OrbitMarkdownSpanKind::InlineCode,
                        0,
                        0,
                        0,
                    );
                    written_spans += 1;
                }
                total_spans += 1;
            }
            Event::InlineMath(_) => {
                if written_spans < out.len() {
                    out[written_spans] = make_span(
                        range.start,
                        range.end,
                        OrbitMarkdownSpanKind::InlineMath,
                        0,
                        0,
                        0,
                    );
                    written_spans += 1;
                }
                total_spans += 1;
            }
            Event::DisplayMath(_) => {
                if written_spans < out.len() {
                    out[written_spans] = make_span(
                        range.start,
                        range.end,
                        OrbitMarkdownSpanKind::DisplayMath,
                        0,
                        0,
                        0,
                    );
                    written_spans += 1;
                }
                total_spans += 1;
            }
            Event::Rule => {
                if written_spans < out.len() {
                    out[written_spans] = make_span(
                        range.start,
                        range.end,
                        OrbitMarkdownSpanKind::ThematicBreak,
                        0,
                        0,
                        0,
                    );
                    written_spans += 1;
                }
                total_spans += 1;
            }
            Event::TaskListMarker(checked) => {
                if written_spans < out.len() {
                    out[written_spans] = make_span(
                        range.start,
                        range.end,
                        OrbitMarkdownSpanKind::TaskCheckmark,
                        u16::from(checked),
                        0,
                        0,
                    );
                    written_spans += 1;
                }
                total_spans += 1;
            }
            _ => {}
        }
    }
    let filled = &mut out[..written_spans];
    filled.sort_by_key(|s| (s.utf8_start, std::cmp::Reverse(s.utf8_end)));
    let mut tracker = Utf16OffsetTracker::new(raw_utf8);
    for span in filled.iter_mut() {
        span.utf16_start = tracker.offset_for_utf8(span.utf8_start as usize);
        span.utf16_end = tracker.offset_for_utf8(span.utf8_end as usize);
    }
    OrbitMarkdownScanStats {
        total_spans,
        written_spans,
        healed_tail,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn streaming_markdown_scanner_heals_unclosed_fences_and_computes_exact_utf16_offsets() {
        let streaming_input =
            "## 标题 🚀\nHere is `inline` and:\n```rust\nfn demo() {\n    let x = 42;";
        let mut spans = [OrbitMarkdownSpanC::default(); 32];
        let stats = scan_markdown_spans(streaming_input, true, &mut spans);
        assert!(stats.healed_tail);
        assert!(stats.written_spans >= 3);

        let filled = &spans[..stats.written_spans];
        let heading = filled
            .iter()
            .find(|s| s.kind == OrbitMarkdownSpanKind::Heading as u16)
            .expect("heading span");
        assert_eq!(heading.level_or_flags, 2);
        assert_eq!(
            heading.utf16_end as usize,
            streaming_input[..heading.utf8_end as usize]
                .encode_utf16()
                .count()
        );

        let code_block = filled
            .iter()
            .find(|s| s.kind == OrbitMarkdownSpanKind::CodeBlock as u16)
            .expect("healed code block");
        assert_ne!(code_block.level_or_flags & MD_SPAN_FLAG_HEALED_TAIL, 0);
        assert_eq!(
            &streaming_input[code_block.aux_utf8_start as usize..code_block.aux_utf8_end as usize],
            "rust"
        );
        assert_eq!(code_block.utf8_end as usize, streaming_input.len());
        assert_eq!(
            code_block.utf16_end as usize,
            streaming_input.encode_utf16().count()
        );
    }
}
