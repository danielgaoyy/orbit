//! Pure-Rust 120Hz client rendering pipeline:
//! - Streaming CommonMark/GFM parser (`pulldown-cmark`) with unclosed-fence healing
//! - Zero-C-dependency syntax highlighting (`syntect` pure-Rust `default-fancy`)
//! - Unified & inline Git diff structural model (`similar`)
//! - Run-length coalesced VT100/ANSI terminal grid (`vt100`) for native mobile/desktop canvases

use std::borrow::Cow;
use std::collections::{HashMap, VecDeque};
use std::fmt;
use std::ops::Deref;
#[cfg(feature = "app-core")]
use std::sync::RwLock;
use std::sync::{Arc, Mutex, OnceLock};

use pulldown_cmark::{Alignment, CodeBlockKind, Event, HeadingLevel, Options, Parser, Tag, TagEnd};
use serde::{Deserialize, Serialize};
#[cfg(feature = "app-core")]
use syntect::highlighting::{
    FontStyle, HighlightIterator, HighlightState, Highlighter, Style, Theme, ThemeSet,
};
#[cfg(feature = "app-core")]
use syntect::parsing::{ParseState, ScopeStack, SyntaxSet};

mod diff;
mod streaming;
mod terminal;
#[cfg(all(test, feature = "app-core"))]
mod tests;

pub use diff::*;
pub use streaming::STREAMING_PENDING_LINK_URL;
pub use terminal::*;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct InlineSpanView {
    pub text: String,
    pub bold: bool,
    pub italic: bool,
    pub strikethrough: bool,
    pub inline_code: bool,
    pub link_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub math_ml: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub math_unicode: Option<String>,
    #[serde(default)]
    pub math_complex: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TableAlignmentView {
    None,
    Left,
    Center,
    Right,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TableCellView {
    pub spans: Vec<InlineSpanView>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TableRowView {
    pub cells: Vec<TableCellView>,
}

pub const DARK_PLAIN_FG_HEX: &str = "#E2E8F0";
pub const LIGHT_PLAIN_FG_HEX: &str = "#24292F";

/// Compact 8-byte inline `#RRGGBB` color string (`Copy`, zero heap allocation, `Deref<Target = str>`).
/// Eliminates two heap `String` allocations per `HighlightedTokenView` while preserving exact
/// `"#RRGGBB"` JSON wire serialization across Desktop, Apple, Android, and HarmonyOS clients.
#[derive(Clone, Copy, PartialEq, Eq, Hash)]
pub struct HexColor {
    bytes: [u8; 7],
    len: u8,
}

impl HexColor {
    pub const EMPTY: Self = Self {
        bytes: [0; 7],
        len: 0,
    };

    pub const DARK_PLAIN: Self = Self::from_static_hex(DARK_PLAIN_FG_HEX);
    pub const LIGHT_PLAIN: Self = Self::from_static_hex(LIGHT_PLAIN_FG_HEX);

    pub const fn from_static_hex(s: &'static str) -> Self {
        let src = s.as_bytes();
        let n = if src.len() <= 7 { src.len() } else { 7 };
        let mut bytes = [0u8; 7];
        let mut i = 0;
        while i < n {
            bytes[i] = src[i];
            i += 1;
        }
        Self {
            bytes,
            len: n as u8,
        }
    }

    #[inline]
    pub const fn from_rgb(r: u8, g: u8, b: u8) -> Self {
        Self {
            bytes: [
                b'#',
                HEX_DIGITS[(r >> 4) as usize],
                HEX_DIGITS[(r & 0x0F) as usize],
                HEX_DIGITS[(g >> 4) as usize],
                HEX_DIGITS[(g & 0x0F) as usize],
                HEX_DIGITS[(b >> 4) as usize],
                HEX_DIGITS[(b & 0x0F) as usize],
            ],
            len: 7,
        }
    }

    #[inline]
    pub fn from_str_lossy(s: &str) -> Self {
        let raw = s.as_bytes();
        if raw.is_empty() || raw.len() > 7 || !s.is_ascii() {
            return Self::EMPTY;
        }
        let mut bytes = [0u8; 7];
        bytes[..raw.len()].copy_from_slice(raw);
        Self {
            bytes,
            len: raw.len() as u8,
        }
    }

    #[inline]
    pub fn as_str(&self) -> &str {
        let len = usize::from(self.len).min(7);
        std::str::from_utf8(&self.bytes[..len]).unwrap_or("")
    }

    #[inline]
    pub fn is_empty(&self) -> bool {
        self.len == 0
    }

    #[inline]
    const fn hex_nibble(b: u8) -> Option<u8> {
        match b {
            b'0'..=b'9' => Some(b - b'0'),
            b'a'..=b'f' => Some(b - b'a' + 10),
            b'A'..=b'F' => Some(b - b'A' + 10),
            _ => None,
        }
    }

    /// Packs a `#RRGGBB` color into `0x01RRGGBB` (`0` when empty or non-6-digit hex) so FFI
    /// bridges transfer token colors in 4 bytes with zero heap `String` allocations while
    /// distinguishing pure black (`0x0100_0000`) from absent (`0`).
    #[inline]
    pub const fn to_packed_rgb_u32(self) -> u32 {
        if self.len != 7 || self.bytes[0] != b'#' {
            return 0;
        }
        let (Some(r1), Some(r0), Some(g1), Some(g0), Some(b1), Some(b0)) = (
            Self::hex_nibble(self.bytes[1]),
            Self::hex_nibble(self.bytes[2]),
            Self::hex_nibble(self.bytes[3]),
            Self::hex_nibble(self.bytes[4]),
            Self::hex_nibble(self.bytes[5]),
            Self::hex_nibble(self.bytes[6]),
        ) else {
            return 0;
        };
        let r = ((r1 as u32) << 4) | (r0 as u32);
        let g = ((g1 as u32) << 4) | (g0 as u32);
        let b = ((b1 as u32) << 4) | (b0 as u32);
        0x0100_0000 | (r << 16) | (g << 8) | b
    }

    #[inline]
    pub const fn from_packed_rgb_u32(packed: u32) -> Self {
        if (packed & 0xFF00_0000) == 0 {
            return Self::EMPTY;
        }
        let r = ((packed >> 16) & 0xFF) as u8;
        let g = ((packed >> 8) & 0xFF) as u8;
        let b = (packed & 0xFF) as u8;
        Self::from_rgb(r, g, b)
    }
}

impl Default for HexColor {
    fn default() -> Self {
        Self::EMPTY
    }
}

impl Deref for HexColor {
    type Target = str;

    #[inline]
    fn deref(&self) -> &Self::Target {
        self.as_str()
    }
}

impl AsRef<str> for HexColor {
    #[inline]
    fn as_ref(&self) -> &str {
        self.as_str()
    }
}

impl fmt::Debug for HexColor {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Debug::fmt(self.as_str(), f)
    }
}

impl fmt::Display for HexColor {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

impl From<&str> for HexColor {
    #[inline]
    fn from(s: &str) -> Self {
        Self::from_str_lossy(s)
    }
}

impl From<String> for HexColor {
    #[inline]
    fn from(s: String) -> Self {
        Self::from_str_lossy(&s)
    }
}

impl From<HexColor> for String {
    #[inline]
    fn from(c: HexColor) -> Self {
        c.as_str().to_string()
    }
}

impl PartialEq<&str> for HexColor {
    #[inline]
    fn eq(&self, other: &&str) -> bool {
        self.as_str() == *other
    }
}

impl PartialEq<str> for HexColor {
    #[inline]
    fn eq(&self, other: &str) -> bool {
        self.as_str() == other
    }
}

impl PartialEq<String> for HexColor {
    #[inline]
    fn eq(&self, other: &String) -> bool {
        self.as_str() == other.as_str()
    }
}

impl Serialize for HexColor {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(self.as_str())
    }
}

impl<'de> Deserialize<'de> for HexColor {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let s = Cow::<'de, str>::deserialize(deserializer)?;
        Ok(Self::from_str_lossy(&s))
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SyntaxThemeKind {
    Dark,
    Light,
}

fn default_light_fg_hex_color() -> HexColor {
    HexColor::LIGHT_PLAIN
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HighlightedTokenView {
    pub text: String,
    pub fg_hex: HexColor,
    #[serde(default = "default_light_fg_hex_color")]
    pub light_fg_hex: HexColor,
    pub bold: bool,
    pub italic: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HighlightedLineView {
    pub line_number: u32,
    pub tokens: Vec<HighlightedTokenView>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum RichBlockView {
    Heading {
        level: u8,
        spans: Vec<InlineSpanView>,
        #[serde(default, skip_serializing_if = "String::is_empty")]
        content_hash: String,
    },
    Paragraph {
        spans: Vec<InlineSpanView>,
        #[serde(default, skip_serializing_if = "String::is_empty")]
        content_hash: String,
    },
    CodeBlock {
        language: String,
        raw_code: String,
        lines: Arc<Vec<HighlightedLineView>>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        diagram_kind: Option<String>,
        #[serde(default, skip_serializing_if = "String::is_empty")]
        content_hash: String,
    },
    ListItem {
        ordered: bool,
        index: u32,
        checked: Option<bool>,
        #[serde(default)]
        depth: u8,
        spans: Vec<InlineSpanView>,
        #[serde(default, skip_serializing_if = "String::is_empty")]
        content_hash: String,
    },
    BlockQuote {
        spans: Vec<InlineSpanView>,
        #[serde(default, skip_serializing_if = "String::is_empty")]
        content_hash: String,
    },
    Table {
        alignments: Vec<TableAlignmentView>,
        headers: Vec<TableCellView>,
        rows: Vec<TableRowView>,
        #[serde(default, skip_serializing_if = "String::is_empty")]
        content_hash: String,
    },
    MathBlock {
        tex: String,
        math_ml: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        unicode_fallback: Option<String>,
        #[serde(default, skip_serializing_if = "String::is_empty")]
        content_hash: String,
    },
    /// First-class inline multimodal block (Markdown `![alt](url)`, HTML `<img/video/audio>`).
    Media {
        url: String,
        #[serde(default, skip_serializing_if = "String::is_empty")]
        alt: String,
        /// `"image"` | `"video"` | `"audio"`
        media_kind: String,
        #[serde(default, skip_serializing_if = "String::is_empty")]
        content_hash: String,
    },
    HorizontalRule,
}

#[cfg(feature = "app-core")]
fn syntax_set_slot() -> &'static RwLock<Option<Arc<SyntaxSet>>> {
    static PS: OnceLock<RwLock<Option<Arc<SyntaxSet>>>> = OnceLock::new();
    PS.get_or_init(|| RwLock::new(None))
}

#[cfg(feature = "app-core")]
fn syntax_set_arc() -> Arc<SyntaxSet> {
    if let Ok(guard) = syntax_set_slot().read()
        && let Some(existing) = guard.as_ref()
    {
        return Arc::clone(existing);
    }
    if let Ok(mut guard) = syntax_set_slot().write() {
        if let Some(existing) = guard.as_ref() {
            return Arc::clone(existing);
        }
        let loaded = Arc::new(SyntaxSet::load_defaults_newlines());
        *guard = Some(Arc::clone(&loaded));
        return loaded;
    }
    Arc::new(SyntaxSet::load_defaults_newlines())
}

/// Releases the lazily-loaded `syntect` `SyntaxSet` and all compiled `fancy-regex` grammar
/// engines so idle / memory-pressured clients can return 40–90 MiB to the OS and re-load on demand.
/// Returns `true` if a loaded `SyntaxSet` was evicted.
#[cfg(feature = "app-core")]
pub fn clear_syntax_set_cache() -> bool {
    let evicted = if let Ok(mut guard) = syntax_set_slot().write() {
        guard.take()
    } else {
        None
    };
    if let Some(ref old_ps) = evicted
        && let Ok(mut streaming_guard) = streaming_code_highlight_cache().lock()
    {
        streaming_guard.entries.retain(|entry| {
            entry
                .engine
                .as_ref()
                .is_none_or(|eng| !Arc::ptr_eq(&eng.ps, old_ps))
        });
    }
    evicted.is_some()
}

#[cfg(not(feature = "app-core"))]
pub fn clear_syntax_set_cache() -> bool {
    false
}

#[cfg(feature = "app-core")]
fn bundled_theme_set() -> &'static ThemeSet {
    static TS: OnceLock<ThemeSet> = OnceLock::new();
    TS.get_or_init(ThemeSet::load_defaults)
}

#[cfg(feature = "app-core")]
fn default_dark_theme() -> Option<&'static Theme> {
    let ts = bundled_theme_set();
    ts.themes
        .get("base16-ocean.dark")
        .or_else(|| ts.themes.values().next())
}

#[cfg(feature = "app-core")]
fn default_light_theme() -> Option<&'static Theme> {
    let ts = bundled_theme_set();
    ts.themes
        .get("InspiredGitHub")
        .or_else(|| ts.themes.get("Solarized (light)"))
        .or_else(|| ts.themes.values().next())
}

/// Resolve the bundled `syntect` theme for the given appearance mode.
#[cfg(feature = "app-core")]
pub fn syntax_theme(kind: SyntaxThemeKind) -> Option<&'static Theme> {
    match kind {
        SyntaxThemeKind::Dark => default_dark_theme(),
        SyntaxThemeKind::Light => default_light_theme(),
    }
}

/// Default plain-text token foreground color for the given appearance mode.
pub fn default_plain_fg_hex(kind: SyntaxThemeKind) -> &'static str {
    match kind {
        SyntaxThemeKind::Dark => DARK_PLAIN_FG_HEX,
        SyntaxThemeKind::Light => LIGHT_PLAIN_FG_HEX,
    }
}

/// Fast plain-token code line builder used when syntax highlighting is disabled or for single
/// actively typing partial lines.
fn plain_code_lines(code: &str) -> Vec<HighlightedLineView> {
    let mut out: Vec<HighlightedLineView> = code
        .split_inclusive('\n')
        .enumerate()
        .map(|(idx, line)| HighlightedLineView {
            line_number: (idx + 1) as u32,
            tokens: vec![HighlightedTokenView {
                text: line.trim_end_matches(&['\r', '\n'][..]).to_string(),
                fg_hex: HexColor::DARK_PLAIN,
                light_fg_hex: HexColor::LIGHT_PLAIN,
                bold: false,
                italic: false,
            }],
        })
        .collect();
    if out.is_empty() && !code.is_empty() {
        out.push(HighlightedLineView {
            line_number: 1,
            tokens: vec![HighlightedTokenView {
                text: code.to_string(),
                fg_hex: HexColor::DARK_PLAIN,
                light_fg_hex: HexColor::LIGHT_PLAIN,
                bold: false,
                italic: false,
            }],
        });
    }
    out
}

/// Map a file path or filename to a canonical syntax highlighting token for `syntect`.
pub fn detect_language_for_path(path: &str) -> &'static str {
    let basename = path.rsplit(['/', '\\']).next().unwrap_or(path);
    if basename.eq_ignore_ascii_case("dockerfile") {
        return "dockerfile";
    }
    if basename.eq_ignore_ascii_case("makefile") || basename.eq_ignore_ascii_case("gnumakefile") {
        return "makefile";
    }
    if basename.eq_ignore_ascii_case("cargo.toml")
        || basename.eq_ignore_ascii_case("pyproject.toml")
        || basename.eq_ignore_ascii_case("cargo.lock")
    {
        return "toml";
    }
    if basename.eq_ignore_ascii_case(".gitignore")
        || basename.eq_ignore_ascii_case(".env")
        || basename.eq_ignore_ascii_case(".env.local")
        || basename.eq_ignore_ascii_case(".env.example")
    {
        return "sh";
    }
    let Some((_, ext)) = basename.rsplit_once('.') else {
        return "text";
    };
    if ext.len() > 10 || !ext.is_ascii() {
        return "text";
    }
    let mut lower_buf = [0u8; 10];
    for (dst, &b) in lower_buf.iter_mut().zip(ext.as_bytes().iter()) {
        *dst = b.to_ascii_lowercase();
    }
    let lower_ext = std::str::from_utf8(&lower_buf[..ext.len()]).unwrap_or("");
    match lower_ext {
        "rs" => "rs",
        "ts" | "mts" | "cts" => "ts",
        "tsx" => "tsx",
        "js" | "mjs" | "cjs" => "js",
        "jsx" => "jsx",
        "json" | "jsonc" | "json5" => "json",
        "toml" => "toml",
        "yaml" | "yml" => "yaml",
        "md" | "mdx" | "markdown" => "markdown",
        "py" | "pyi" => "py",
        "go" => "go",
        "swift" => "swift",
        "kt" | "kts" => "kotlin",
        "java" => "java",
        "c" | "h" => "c",
        "cc" | "cpp" | "cxx" | "hpp" | "hh" => "cpp",
        "cs" => "cs",
        "rb" => "rb",
        "php" => "php",
        "sh" | "bash" | "zsh" => "sh",
        "fish" => "sh",
        "css" => "css",
        "scss" | "sass" => "scss",
        "svg" => "svg",
        "html" | "htm" | "xml" => "html",
        "sql" => "sql",
        "graphql" | "gql" => "graphql",
        "lua" => "lua",
        "zig" => "zig",
        "ets" => "ts",
        "diff" | "patch" => "diff",
        "ini" | "conf" | "cfg" => "ini",
        _ => "text",
    }
}

/// Highlight a code snippet into 24-bit `#RRGGBB` styled token lines in pure Rust.
pub fn highlight_code_lines(language: &str, code: &str) -> Vec<HighlightedLineView> {
    highlight_code_lines_capped(language, code, usize::MAX)
}

const CODE_HIGHLIGHT_CACHE_CAP: usize = 256;
const CODE_HIGHLIGHT_CACHE_MAX_BYTES: usize = 16 * 1024 * 1024;
const CODE_HIGHLIGHT_MAX_CACHE_BYTES: usize = 128 * 1024;

fn estimate_highlighted_entry_bytes(
    lang_token: &str,
    code: &str,
    lines: &[HighlightedLineView],
) -> usize {
    let mut total = lang_token.len().saturating_add(code.len()).saturating_add(
        lines
            .len()
            .saturating_mul(std::mem::size_of::<HighlightedLineView>()),
    );
    for line in lines {
        total = total.saturating_add(
            line.tokens
                .capacity()
                .saturating_mul(std::mem::size_of::<HighlightedTokenView>()),
        );
        for tok in &line.tokens {
            total = total.saturating_add(tok.text.capacity());
        }
    }
    total.max(64)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
struct CodeHighlightCacheKey {
    lang_hash: u64,
    content_hash: u64,
    content_len: usize,
    max_highlighted_lines: usize,
}

struct CodeHighlightBucketEntry {
    id: u64,
    last_used_gen: u64,
    lang_token: Box<str>,
    raw_code: Arc<str>,
    lines: Arc<Vec<HighlightedLineView>>,
    estimated_bytes: usize,
}

/// True LRU cache for dual-theme syntax-highlighted code blocks bounded by BOTH entry count
/// and estimated heap bytes.
///
/// Tracks recency via monotonic `gen` stamps in a `VecDeque` with lazy stale-skipping
/// and bounded compaction so `get()` promotes hits to MRU in amortized O(1) time
/// and returns `Arc<Vec<HighlightedLineView>>` with zero deep cloning.
struct CodeHighlightLruCache {
    order: VecDeque<(CodeHighlightCacheKey, u64, u64)>,
    entries: HashMap<CodeHighlightCacheKey, Vec<CodeHighlightBucketEntry>>,
    total_entries: usize,
    total_bytes: usize,
    next_id: u64,
    gen_counter: u64,
    capacity: usize,
    max_bytes: usize,
}

impl CodeHighlightLruCache {
    fn new() -> Self {
        Self::with_limits(CODE_HIGHLIGHT_CACHE_CAP, CODE_HIGHLIGHT_CACHE_MAX_BYTES)
    }

    #[cfg(test)]
    fn with_capacity(capacity: usize) -> Self {
        Self::with_limits(capacity, usize::MAX)
    }

    fn with_limits(capacity: usize, max_bytes: usize) -> Self {
        Self {
            order: VecDeque::new(),
            entries: HashMap::new(),
            total_entries: 0,
            total_bytes: 0,
            next_id: 1,
            gen_counter: 0,
            capacity: capacity.max(1),
            max_bytes: max_bytes.max(1),
        }
    }

    fn next_gen(&mut self) -> u64 {
        self.gen_counter = self.gen_counter.wrapping_add(1);
        self.gen_counter
    }

    fn compact_order_if_needed(&mut self) {
        if self.order.len() <= self.capacity.saturating_mul(4) {
            return;
        }
        let entries = &self.entries;
        self.order.retain(|(k, id, stamp)| {
            entries.get(k).is_some_and(|bucket| {
                bucket
                    .iter()
                    .any(|e| e.id == *id && e.last_used_gen == *stamp)
            })
        });
    }

    fn get(
        &mut self,
        key: CodeHighlightCacheKey,
        lang_token: &str,
        code: &str,
    ) -> Option<Arc<Vec<HighlightedLineView>>> {
        let new_gen = self.next_gen();
        let (entry_id, lines) = {
            let bucket = self.entries.get_mut(&key)?;
            let hit = bucket.iter_mut().find(|entry| {
                entry.lang_token.as_ref() == lang_token && entry.raw_code.as_ref() == code
            })?;
            hit.last_used_gen = new_gen;
            (hit.id, Arc::clone(&hit.lines))
        };
        self.order.push_back((key, entry_id, new_gen));
        self.compact_order_if_needed();
        Some(lines)
    }

    fn insert(
        &mut self,
        key: CodeHighlightCacheKey,
        lang_token: &str,
        code: &str,
        lines: Arc<Vec<HighlightedLineView>>,
    ) {
        let new_gen = self.next_gen();
        let estimated_bytes = estimate_highlighted_entry_bytes(lang_token, code, &lines);
        if let Some(bucket) = self.entries.get_mut(&key) {
            if let Some(existing) = bucket
                .iter_mut()
                .find(|e| e.lang_token.as_ref() == lang_token && e.raw_code.as_ref() == code)
            {
                self.total_bytes = self
                    .total_bytes
                    .saturating_sub(existing.estimated_bytes)
                    .saturating_add(estimated_bytes);
                existing.lines = lines;
                existing.estimated_bytes = estimated_bytes;
                existing.last_used_gen = new_gen;
                let entry_id = existing.id;
                self.order.push_back((key, entry_id, new_gen));
                self.evict_excess();
                self.compact_order_if_needed();
                return;
            }
            let entry_id = self.next_id;
            self.next_id = self.next_id.wrapping_add(1);
            bucket.push(CodeHighlightBucketEntry {
                id: entry_id,
                last_used_gen: new_gen,
                lang_token: Box::from(lang_token),
                raw_code: Arc::from(code),
                lines,
                estimated_bytes,
            });
            self.order.push_back((key, entry_id, new_gen));
            self.total_entries += 1;
            self.total_bytes = self.total_bytes.saturating_add(estimated_bytes);
        } else {
            let entry_id = self.next_id;
            self.next_id = self.next_id.wrapping_add(1);
            self.entries.insert(
                key,
                vec![CodeHighlightBucketEntry {
                    id: entry_id,
                    last_used_gen: new_gen,
                    lang_token: Box::from(lang_token),
                    raw_code: Arc::from(code),
                    lines,
                    estimated_bytes,
                }],
            );
            self.order.push_back((key, entry_id, new_gen));
            self.total_entries += 1;
            self.total_bytes = self.total_bytes.saturating_add(estimated_bytes);
        }

        self.evict_excess();
        self.compact_order_if_needed();
    }

    fn evict_excess(&mut self) {
        while self.total_entries > self.capacity
            || (self.total_bytes > self.max_bytes && self.total_entries > 1)
        {
            let Some((old_key, old_id, old_gen)) = self.order.pop_front() else {
                break;
            };
            let mut remove_bucket = false;
            if let Some(bucket) = self.entries.get_mut(&old_key)
                && let Some(pos) = bucket
                    .iter()
                    .position(|e| e.id == old_id && e.last_used_gen == old_gen)
            {
                let removed = bucket.swap_remove(pos);
                self.total_entries = self.total_entries.saturating_sub(1);
                self.total_bytes = self.total_bytes.saturating_sub(removed.estimated_bytes);
                remove_bucket = bucket.is_empty();
            }
            if remove_bucket {
                self.entries.remove(&old_key);
            }
        }
    }
}

pub(super) struct Fnv1a64Hasher(u64);

impl Fnv1a64Hasher {
    pub(super) const fn new() -> Self {
        Self(0xcbf29ce484222325)
    }

    #[inline]
    pub(super) fn write_bytes(&mut self, bytes: &[u8]) {
        for &b in bytes {
            self.0 ^= u64::from(b);
            self.0 = self.0.wrapping_mul(0x100000001b3);
        }
    }

    #[inline]
    pub(super) fn finish(self) -> u64 {
        self.0
    }

    #[inline]
    fn sep(&mut self) {
        self.write_bytes(&[0x1f]);
    }

    #[inline]
    fn write_str(&mut self, s: &str) {
        self.write_bytes(s.as_bytes());
        self.sep();
    }

    #[inline]
    fn write_u64(&mut self, n: u64) {
        self.write_bytes(&n.to_le_bytes());
        self.sep();
    }

    fn write_spans(&mut self, spans: &[InlineSpanView]) {
        self.write_u64(spans.len() as u64);
        for sp in spans {
            self.write_str(&sp.text);
            let flags = (u8::from(sp.bold))
                | (u8::from(sp.italic) << 1)
                | (u8::from(sp.strikethrough) << 2)
                | (u8::from(sp.inline_code) << 3)
                | (u8::from(sp.math_complex) << 4);
            self.write_bytes(&[flags]);
            if let Some(url) = sp.link_url.as_deref() {
                self.write_str(url);
            } else {
                self.sep();
            }
            if let Some(uni) = sp.math_unicode.as_deref() {
                self.write_str(uni);
            } else {
                self.sep();
            }
            if let Some(ml) = sp.math_ml.as_deref() {
                self.write_str(ml);
            } else {
                self.sep();
            }
        }
    }

    fn finish_hex(self) -> String {
        const LOWER_HEX: &[u8; 16] = b"0123456789abcdef";
        let mut out = [0u8; 16];
        for (i, slot) in out.iter_mut().enumerate() {
            let shift = 60 - (i * 4);
            *slot = LOWER_HEX[((self.0 >> shift) & 0x0F) as usize];
        }
        std::str::from_utf8(&out).unwrap_or("").to_string()
    }
}

/// Compute a deterministic 64-bit hex content signature for a `RichBlockView` so native clients
/// can diff streaming blocks in O(1) without hashing tokens in JS/Swift/Kotlin.
pub fn compute_rich_block_content_hash(block: &RichBlockView) -> String {
    let mut h = Fnv1a64Hasher::new();
    match block {
        RichBlockView::Heading { level, spans, .. } => {
            h.write_str("heading");
            h.write_u64(u64::from(*level));
            h.write_spans(spans);
        }
        RichBlockView::Paragraph { spans, .. } => {
            h.write_str("paragraph");
            h.write_spans(spans);
        }
        RichBlockView::CodeBlock {
            language,
            raw_code,
            lines,
            diagram_kind,
            ..
        } => {
            h.write_str("code_block");
            h.write_str(language);
            h.write_str(raw_code);
            if let Some(dk) = diagram_kind.as_deref() {
                h.write_str(dk);
            } else {
                h.sep();
            }
            h.write_u64(lines.len() as u64);
            for line in lines.iter() {
                h.write_u64(u64::from(line.line_number));
                h.write_u64(line.tokens.len() as u64);
                for tok in &line.tokens {
                    h.write_str(&tok.fg_hex);
                    h.write_bytes(&[(u8::from(tok.bold)) | (u8::from(tok.italic) << 1)]);
                }
            }
        }
        RichBlockView::ListItem {
            ordered,
            index,
            checked,
            depth,
            spans,
            ..
        } => {
            h.write_str("list_item");
            let chk_byte = match checked {
                Some(true) => 2u8,
                Some(false) => 1u8,
                None => 0u8,
            };
            h.write_bytes(&[u8::from(*ordered), chk_byte, *depth]);
            h.write_u64(u64::from(*index));
            h.write_spans(spans);
        }
        RichBlockView::BlockQuote { spans, .. } => {
            h.write_str("block_quote");
            h.write_spans(spans);
        }
        RichBlockView::Table {
            alignments,
            headers,
            rows,
            ..
        } => {
            h.write_str("table");
            h.write_u64(alignments.len() as u64);
            for a in alignments {
                let code = match a {
                    TableAlignmentView::None => 0u8,
                    TableAlignmentView::Left => 1u8,
                    TableAlignmentView::Center => 2u8,
                    TableAlignmentView::Right => 3u8,
                };
                h.write_bytes(&[code]);
            }
            h.write_u64(headers.len() as u64);
            for cell in headers {
                h.write_spans(&cell.spans);
            }
            h.write_u64(rows.len() as u64);
            for row in rows {
                h.write_u64(row.cells.len() as u64);
                for cell in &row.cells {
                    h.write_spans(&cell.spans);
                }
            }
        }
        RichBlockView::MathBlock {
            tex,
            math_ml,
            unicode_fallback,
            ..
        } => {
            h.write_str("math_block");
            h.write_str(tex);
            h.write_str(math_ml);
            if let Some(uni) = unicode_fallback.as_deref() {
                h.write_str(uni);
            }
        }
        RichBlockView::Media {
            url,
            alt,
            media_kind,
            ..
        } => {
            h.write_str("media");
            h.write_str(media_kind);
            h.write_str(url);
            h.write_str(alt);
        }
        RichBlockView::HorizontalRule => {
            h.write_str("horizontal_rule");
        }
    }
    h.finish_hex()
}

fn populate_rich_block_hashes(blocks: &mut [RichBlockView]) {
    for block in blocks.iter_mut() {
        let hash = compute_rich_block_content_hash(block);
        match block {
            RichBlockView::Heading { content_hash, .. }
            | RichBlockView::Paragraph { content_hash, .. }
            | RichBlockView::CodeBlock { content_hash, .. }
            | RichBlockView::ListItem { content_hash, .. }
            | RichBlockView::BlockQuote { content_hash, .. }
            | RichBlockView::Table { content_hash, .. }
            | RichBlockView::MathBlock { content_hash, .. }
            | RichBlockView::Media { content_hash, .. } => {
                *content_hash = hash;
            }
            RichBlockView::HorizontalRule => {}
        }
    }
}

pub(crate) fn fnv1a_64_continue(mut hash: u64, bytes: &[u8]) -> u64 {
    for &b in bytes {
        hash ^= u64::from(b);
        hash = hash.wrapping_mul(0x100000001b3);
    }
    hash
}

pub(crate) fn fnv1a_64(bytes: &[u8]) -> u64 {
    fnv1a_64_continue(0xcbf29ce484222325, bytes)
}

fn code_highlight_cache() -> &'static Mutex<CodeHighlightLruCache> {
    static CACHE: OnceLock<Mutex<CodeHighlightLruCache>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(CodeHighlightLruCache::new()))
}

const STREAMING_CODE_HIGHLIGHT_CACHE_CAP: usize = 8;

struct StreamingCodeHighlightEntry {
    lang_token: String,
    max_lines: usize,
    highlighted_prefix_len: usize,
    highlighted_prefix_hash: u64,
    highlighted_bytes_used: usize,
    lines: Vec<HighlightedLineView>,
    engine: Option<DualThemeLineHighlighter<'static>>,
    last_used: u64,
}

#[derive(Default)]
struct StreamingCodeHighlightCache {
    entries: Vec<StreamingCodeHighlightEntry>,
    tick: u64,
}

impl StreamingCodeHighlightCache {
    fn highlight_completed_prefix(
        &mut self,
        lang_token: &str,
        completed_with_nl: &str,
        max_lines: usize,
    ) -> Vec<HighlightedLineView> {
        self.tick = self.tick.wrapping_add(1);
        let now = self.tick;
        let prefix_bytes = completed_with_nl.as_bytes();

        // Check existing entries for exact hit or strict prefix append hit (O(new lines)).
        if let Some(entry) = self.entries.iter_mut().find(|e| {
            e.lang_token == lang_token
                && e.max_lines == max_lines
                && completed_with_nl.len() >= e.highlighted_prefix_len
                && completed_with_nl.is_char_boundary(e.highlighted_prefix_len)
                && fnv1a_64(&prefix_bytes[..e.highlighted_prefix_len]) == e.highlighted_prefix_hash
        }) {
            entry.last_used = now;
            if completed_with_nl.len() > entry.highlighted_prefix_len {
                let delta = &completed_with_nl[entry.highlighted_prefix_len..];
                Self::append_lines_to_entry(entry, delta);
                entry.highlighted_prefix_hash =
                    fnv1a_64_continue(entry.highlighted_prefix_hash, delta.as_bytes());
                entry.highlighted_prefix_len = completed_with_nl.len();
            }
            return entry.lines.clone();
        }

        let mut entry = StreamingCodeHighlightEntry {
            lang_token: lang_token.to_string(),
            max_lines,
            highlighted_prefix_len: 0,
            highlighted_prefix_hash: 0xcbf29ce484222325,
            highlighted_bytes_used: 0,
            lines: Vec::with_capacity(32),
            engine: DualThemeLineHighlighter::new(lang_token),
            last_used: now,
        };
        Self::append_lines_to_entry(&mut entry, completed_with_nl);
        entry.highlighted_prefix_len = completed_with_nl.len();
        entry.highlighted_prefix_hash = fnv1a_64(prefix_bytes);
        let result = entry.lines.clone();

        if self.entries.len() >= STREAMING_CODE_HIGHLIGHT_CACHE_CAP
            && let Some((oldest_idx, _)) = self
                .entries
                .iter()
                .enumerate()
                .min_by_key(|(_, e)| e.last_used)
        {
            self.entries.swap_remove(oldest_idx);
        }
        self.entries.push(entry);
        result
    }

    fn append_lines_to_entry(entry: &mut StreamingCodeHighlightEntry, delta: &str) {
        for raw_line in delta.split_inclusive('\n') {
            let line_num = u32::try_from(entry.lines.len().saturating_add(1)).unwrap_or(u32::MAX);
            let trimmed = raw_line.trim_end_matches(&['\r', '\n'][..]);
            let can_highlight = entry.lines.len() < entry.max_lines
                && raw_line.len() <= MAX_HIGHLIGHT_LINE_BYTES
                && entry.highlighted_bytes_used.saturating_add(raw_line.len())
                    <= MAX_HIGHLIGHT_TOTAL_BYTES;
            let tokens = if can_highlight {
                entry.highlighted_bytes_used =
                    entry.highlighted_bytes_used.saturating_add(raw_line.len());
                if let Some(engine) = entry.engine.as_mut() {
                    let hl = engine.highlight_line(raw_line, trimmed);
                    if hl.is_empty() {
                        plain_line_tokens(trimmed)
                    } else {
                        hl
                    }
                } else {
                    plain_line_tokens(trimmed)
                }
            } else {
                plain_line_tokens(trimmed)
            };
            entry.lines.push(HighlightedLineView {
                line_number: line_num,
                tokens,
            });
        }
    }
}

fn streaming_code_highlight_cache() -> &'static Mutex<StreamingCodeHighlightCache> {
    static CACHE: OnceLock<Mutex<StreamingCodeHighlightCache>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(StreamingCodeHighlightCache::default()))
}

/// Incrementally highlights completed (newline-terminated) lines of an actively streaming code
/// block using a dedicated 8-slot stateful `syntect` cache (O(1) on same-line tokens, O(1 line)
/// on newline, zero pollution of settled `CODE_HIGHLIGHT_CACHE`), while rendering only the
/// currently typing trailing line in plain color.
fn highlight_streaming_code_lines(
    language: &str,
    raw_code: &str,
    max_lines: usize,
) -> Vec<HighlightedLineView> {
    if max_lines == 0 || raw_code.is_empty() {
        return plain_code_lines(raw_code);
    }
    let Some(last_nl) = raw_code.rfind('\n') else {
        return plain_code_lines(raw_code);
    };
    let completed_with_nl = &raw_code[..=last_nl];
    let trailing_line = &raw_code[last_nl + 1..];
    let lang_token = language.trim();

    let mut lines = match streaming_code_highlight_cache().lock() {
        Ok(mut guard) => guard.highlight_completed_prefix(lang_token, completed_with_nl, max_lines),
        Err(poisoned) => poisoned.into_inner().highlight_completed_prefix(
            lang_token,
            completed_with_nl,
            max_lines,
        ),
    };

    if !trailing_line.is_empty() {
        let next_num = u32::try_from(lines.len().saturating_add(1)).unwrap_or(u32::MAX);
        lines.push(HighlightedLineView {
            line_number: next_num,
            tokens: plain_line_tokens(trailing_line.trim_end_matches('\r')),
        });
    }
    lines
}

/// Clear the global `syntect` highlight LRU cache (invoked on memory pressure / idle trim).
pub fn clear_code_highlight_cache() {
    if let Ok(mut guard) = code_highlight_cache().lock() {
        guard.entries.clear();
        guard.order.clear();
        guard.total_entries = 0;
        guard.total_bytes = 0;
    }
    if let Ok(mut guard) = streaming_code_highlight_cache().lock() {
        guard.entries.clear();
    }
}

#[cfg(test)]
pub(crate) fn code_highlight_cache_len() -> usize {
    code_highlight_cache()
        .lock()
        .map(|g| g.total_entries)
        .unwrap_or(0)
}

#[cfg(test)]
pub(crate) fn code_highlight_cache_contains(lang: &str, code: &str) -> bool {
    let lang_token = lang.trim();
    let key = CodeHighlightCacheKey {
        lang_hash: fnv1a_64(lang_token.as_bytes()),
        content_hash: fnv1a_64(code.as_bytes()),
        content_len: code.len(),
        max_highlighted_lines: usize::MAX,
    };
    code_highlight_cache().lock().ok().is_some_and(|g| {
        g.entries.get(&key).is_some_and(|bucket| {
            bucket
                .iter()
                .any(|e| e.lang_token.as_ref() == lang_token && e.raw_code.as_ref() == code)
        })
    })
}

/// Hard upper bound for workspace file preview syntax highlighting on mobile/HarmonyOS clients.
pub const MAX_WORKSPACE_HIGHLIGHT_LINES: usize = 250;
/// Maximum byte length of a single line passed to `syntect` regex grammar parsing.
/// Longer lines (e.g. minified JS/JSON bundles) gracefully fall back to a plain-text span in O(1) time.
pub const MAX_HIGHLIGHT_LINE_BYTES: usize = 2_048;
/// Strict per-line regex budget for `syntect` inside bounded preview highlighting so 4 KiB
/// minified/long-identifier lines never trigger 10–100 ms regex backtracking.
pub const MAX_SYNTECT_REGEX_LINE_BYTES: usize = 1_024;
/// Maximum cumulative source bytes passed through `syntect` per highlight call.
pub const MAX_HIGHLIGHT_TOTAL_BYTES: usize = 64 * 1024;
/// Maximum UTF-8 bytes materialized per line in `highlight_workspace_code_capped` so huge
/// single-line minified inputs never explode synchronous FFI JSON serialization size.
pub const MAX_WORKSPACE_HIGHLIGHT_LINE_PREVIEW_BYTES: usize = 4_096;

/// UTF-8 safe prefix truncation returning `(slice, was_truncated)` with byte length `<= max_bytes`.
fn truncate_utf8_floor(text: &str, max_bytes: usize) -> (&str, bool) {
    if text.len() <= max_bytes {
        return (text, false);
    }
    let mut end = max_bytes;
    while end > 0 && !text.is_char_boundary(end) {
        end -= 1;
    }
    (text.get(..end).unwrap_or(""), true)
}

/// Fast safe SWAR byte-level newline counter (`0x0A`) — 8 bytes per step, zero `unsafe`.
fn count_newlines(bytes: &[u8]) -> usize {
    const LF_MASK: u64 = 0x0A0A_0A0A_0A0A_0A0A;
    const LO_BITS: u64 = 0x0101_0101_0101_0101;
    const HI_BITS: u64 = 0x8080_8080_8080_8080;
    let mut total = 0usize;
    let (chunks, rem) = bytes.as_chunks::<8>();
    for chunk in chunks {
        let word = u64::from_ne_bytes(*chunk);
        let xored = word ^ LF_MASK;
        let has_lf = xored.wrapping_sub(LO_BITS) & !xored & HI_BITS;
        total += has_lf.count_ones() as usize;
    }
    for &b in rem {
        if b == b'\n' {
            total += 1;
        }
    }
    total
}

/// Fast safe SWAR index of the first `\n` (`0x0A`) in `bytes`.
fn find_newline(bytes: &[u8]) -> Option<usize> {
    const LF_MASK: u64 = 0x0A0A_0A0A_0A0A_0A0A;
    const LO_BITS: u64 = 0x0101_0101_0101_0101;
    const HI_BITS: u64 = 0x8080_8080_8080_8080;
    let mut offset = 0usize;
    let (chunks, rem) = bytes.as_chunks::<8>();
    for chunk in chunks {
        let word = u64::from_ne_bytes(*chunk);
        let xored = word ^ LF_MASK;
        let has_lf = xored.wrapping_sub(LO_BITS) & !xored & HI_BITS;
        if has_lf != 0 {
            for (i, &b) in chunk.iter().enumerate() {
                if b == b'\n' {
                    return Some(offset + i);
                }
            }
        }
        offset += 8;
    }
    for (i, &b) in rem.iter().enumerate() {
        if b == b'\n' {
            return Some(offset + i);
        }
    }
    None
}

/// Fast byte-level line count matching `LinesWithEndings::from(code).count()` for non-empty inputs.
fn fast_count_lines(code: &str) -> usize {
    if code.is_empty() {
        return 0;
    }
    let newlines = count_newlines(code.as_bytes());
    if code.ends_with('\n') {
        newlines
    } else {
        newlines.saturating_add(1)
    }
}

fn default_total_lines_exact() -> bool {
    true
}

/// Highlighted workspace file preview with hard line-cap truncation metadata.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HighlightedCodeView {
    pub language: String,
    pub lines: Vec<HighlightedLineView>,
    pub total_lines: u32,
    /// `true` when `total_lines` reflects the exact line count of the source buffer;
    /// `false` when a synchronous bounded scan hit its prefix window and `total_lines`
    /// is only a lower bound (`R4-P1-2`).
    #[serde(default = "default_total_lines_exact")]
    pub total_lines_exact: bool,
    pub truncated: bool,
}

/// Highlight up to `max_lines` (capped at [`MAX_WORKSPACE_HIGHLIGHT_LINES`] = 250) lines while
/// enforcing per-line (`MAX_WORKSPACE_HIGHLIGHT_LINE_PREVIEW_BYTES` = 4 KiB) and total syntax
/// parse (`MAX_HIGHLIGHT_TOTAL_BYTES` = 64 KiB) budgets BEFORE allocating line strings.
/// Returns `(lines, was_truncated_by_lines_or_bytes)` so both sync `highlight_workspace_code_json`
/// and async `read_workspace_file_json` share the exact same bounded preview budget.
const HEX_DIGITS: &[u8; 16] = b"0123456789ABCDEF";

#[inline]
pub(super) fn rgb_to_hex(r: u8, g: u8, b: u8, fallback: &str) -> String {
    let bytes = [
        b'#',
        HEX_DIGITS[(r >> 4) as usize],
        HEX_DIGITS[(r & 0x0F) as usize],
        HEX_DIGITS[(g >> 4) as usize],
        HEX_DIGITS[(g & 0x0F) as usize],
        HEX_DIGITS[(b >> 4) as usize],
        HEX_DIGITS[(b & 0x0F) as usize],
    ];
    std::str::from_utf8(&bytes).unwrap_or(fallback).to_string()
}

#[inline]
fn plain_line_tokens(trimmed_line: &str) -> Vec<HighlightedTokenView> {
    vec![HighlightedTokenView {
        text: trimmed_line.to_string(),
        fg_hex: HexColor::DARK_PLAIN,
        light_fg_hex: HexColor::LIGHT_PLAIN,
        bold: false,
        italic: false,
    }]
}

#[cfg(feature = "app-core")]
fn resolve_syntax_for_lang<'a>(
    ps: &'a SyntaxSet,
    lang_token: &str,
) -> &'a syntect::parsing::SyntaxReference {
    if lang_token.is_empty() {
        ps.find_syntax_plain_text()
    } else {
        ps.find_syntax_by_token(lang_token)
            .or_else(|| match lang_token {
                "ts" | "tsx" => ps.find_syntax_by_token("js"),
                "toml" => ps.find_syntax_by_token("ini"),
                _ => None,
            })
            .unwrap_or_else(|| ps.find_syntax_plain_text())
    }
}

#[cfg(feature = "app-core")]
type DualThemeStyleKey = ((u8, u8, u8), (u8, u8, u8), bool, bool);

/// Stream-merge dual-theme `syntect` token iterators into coalesced [`HighlightedTokenView`] spans
/// with zero intermediate `Vec<(Style, &str)>` allocations. Compares `(dark_rgb, light_rgb, bold, italic)`
/// tuples BEFORE formatting hex strings so adjacent identical-style runs perform zero hex allocations.
#[cfg(feature = "app-core")]
fn merge_dual_theme_iters<'a>(
    mut dark_iter: impl Iterator<Item = (Style, &'a str)>,
    mut light_iter: impl Iterator<Item = (Style, &'a str)>,
) -> Vec<HighlightedTokenView> {
    let mut coalesced: Vec<HighlightedTokenView> = Vec::new();
    let mut prev_style: Option<DualThemeStyleKey> = None;
    let mut cur_dark = dark_iter.next();
    let mut doff = 0usize;
    let mut cur_light = light_iter.next();
    let mut loff = 0usize;

    while let (Some((d_style, d_str)), Some((l_style, l_str))) = (cur_dark, cur_light) {
        let d_rem = d_str.get(doff..).unwrap_or("");
        let l_rem = l_str.get(loff..).unwrap_or("");

        if d_rem.is_empty() {
            cur_dark = dark_iter.next();
            doff = 0;
            continue;
        }
        if l_rem.is_empty() {
            cur_light = light_iter.next();
            loff = 0;
            continue;
        }

        let take = d_rem.len().min(l_rem.len());
        if let Some(piece) = d_rem.get(..take) {
            let clean = piece.trim_end_matches(&['\r', '\n'][..]);
            if !clean.is_empty() {
                let d_rgb = (
                    d_style.foreground.r,
                    d_style.foreground.g,
                    d_style.foreground.b,
                );
                let l_rgb = (
                    l_style.foreground.r,
                    l_style.foreground.g,
                    l_style.foreground.b,
                );
                let bold = d_style.font_style.contains(FontStyle::BOLD);
                let italic = d_style.font_style.contains(FontStyle::ITALIC);
                let style_key = (d_rgb, l_rgb, bold, italic);

                if prev_style == Some(style_key)
                    && let Some(prev) = coalesced.last_mut()
                {
                    prev.text.push_str(clean);
                } else {
                    prev_style = Some(style_key);
                    coalesced.push(HighlightedTokenView {
                        text: clean.to_string(),
                        fg_hex: HexColor::from_rgb(d_rgb.0, d_rgb.1, d_rgb.2),
                        light_fg_hex: HexColor::from_rgb(l_rgb.0, l_rgb.1, l_rgb.2),
                        bold,
                        italic,
                    });
                }
            }
        }

        doff += take;
        if doff >= d_str.len() {
            cur_dark = dark_iter.next();
            doff = 0;
        }
        loff += take;
        if loff >= l_str.len() {
            cur_light = light_iter.next();
            loff = 0;
        }
    }
    coalesced.shrink_to_fit();
    coalesced
}

/// Shared single-grammar, dual-theme (`base16-ocean.dark` + `InspiredGitHub`) `syntect` line highlighter.
#[cfg(feature = "app-core")]
struct DualThemeLineHighlighter<'a> {
    ps: Arc<SyntaxSet>,
    parse_state: ParseState,
    dark_hl: Highlighter<'a>,
    light_hl: Highlighter<'a>,
    dark_state: HighlightState,
    light_state: HighlightState,
}

#[cfg(feature = "app-core")]
impl<'a> DualThemeLineHighlighter<'a> {
    fn new(lang_token: &str) -> Option<Self> {
        let (dark_theme, light_theme) = default_dark_theme().zip(default_light_theme())?;
        let ps = syntax_set_arc();
        let parse_state = ParseState::new(resolve_syntax_for_lang(&ps, lang_token));
        let dark_hl = Highlighter::new(dark_theme);
        let light_hl = Highlighter::new(light_theme);
        let dark_state = HighlightState::new(&dark_hl, ScopeStack::new());
        let light_state = HighlightState::new(&light_hl, ScopeStack::new());
        Some(Self {
            ps,
            parse_state,
            dark_hl,
            light_hl,
            dark_state,
            light_state,
        })
    }

    fn highlight_line(&mut self, raw_line: &str, trimmed_line: &str) -> Vec<HighlightedTokenView> {
        match self.parse_state.parse_line(raw_line, &self.ps) {
            Ok(ops) => {
                let dark_iter =
                    HighlightIterator::new(&mut self.dark_state, &ops, raw_line, &self.dark_hl);
                let light_iter =
                    HighlightIterator::new(&mut self.light_state, &ops, raw_line, &self.light_hl);
                merge_dual_theme_iters(dark_iter, light_iter)
            }
            Err(_) => plain_line_tokens(trimmed_line),
        }
    }
}

#[cfg(not(feature = "app-core"))]
struct DualThemeLineHighlighter<'a>(std::marker::PhantomData<&'a ()>);

#[cfg(not(feature = "app-core"))]
impl<'a> DualThemeLineHighlighter<'a> {
    fn new(_lang_token: &str) -> Option<Self> {
        None
    }

    fn highlight_line(&mut self, _raw_line: &str, trimmed_line: &str) -> Vec<HighlightedTokenView> {
        plain_line_tokens(trimmed_line)
    }
}

/// Highlight up to `max_lines` (capped at [`MAX_WORKSPACE_HIGHLIGHT_LINES`] = 250) lines while
/// enforcing per-line (`MAX_WORKSPACE_HIGHLIGHT_LINE_PREVIEW_BYTES` = 4 KiB) and total syntax
/// parse (`MAX_HIGHLIGHT_TOTAL_BYTES` = 64 KiB) budgets BEFORE allocating line strings.
/// Returns `(lines, was_truncated_by_lines_or_bytes)` so both sync `highlight_workspace_code_json`
/// and async `read_workspace_file_json` share the exact same bounded preview budget.
pub fn highlight_code_lines_prefix_bounded(
    language: &str,
    code: &str,
    max_lines: usize,
) -> (Vec<HighlightedLineView>, bool) {
    highlight_code_lines_prefix_bounded_with_plain_lines(language, code, max_lines, &[])
}

/// Bounded prefix highlighter with optional caller-provided 1-based `plain_line_numbers`
/// (e.g. lines already clipped from >4 KiB source lines on the client before FFI serialization).
/// Any pre-clipped line or line exceeding [`MAX_SYNTECT_REGEX_LINE_BYTES`] bypasses `syntect`
/// regex parsing in O(1) time and emits a single bounded plain-text span.
pub fn highlight_code_lines_prefix_bounded_with_plain_lines(
    language: &str,
    code: &str,
    max_lines: usize,
    plain_line_numbers: &[u32],
) -> (Vec<HighlightedLineView>, bool) {
    let effective_cap = max_lines.min(MAX_WORKSPACE_HIGHLIGHT_LINES);
    if code.is_empty() {
        return (Vec::new(), false);
    }
    if effective_cap == 0 {
        return (Vec::new(), true);
    }

    let lang_token = language.trim();
    let mut engine = DualThemeLineHighlighter::new(lang_token);

    let mut out = Vec::with_capacity(effective_cap.min(64));
    let mut cursor = 0usize;
    let mut highlighted_bytes = 0usize;
    let mut truncated = false;
    let bytes = code.as_bytes();

    while cursor < code.len() && out.len() < effective_cap {
        let rest = &bytes[cursor..];
        let (line_end, next_cursor) = match find_newline(rest) {
            Some(rel_nl) => (cursor + rel_nl + 1, cursor + rel_nl + 1),
            None => (code.len(), code.len()),
        };
        let raw_line = code.get(cursor..line_end).unwrap_or("");
        let trimmed_line = raw_line.trim_end_matches(&['\r', '\n'][..]);
        let line_number = (out.len() + 1) as u32;

        let is_caller_clipped = plain_line_numbers.contains(&line_number);
        let line_over_preview =
            is_caller_clipped || trimmed_line.len() > MAX_WORKSPACE_HIGHLIGHT_LINE_PREVIEW_BYTES;
        if line_over_preview {
            truncated = true;
            let (clipped, _) =
                truncate_utf8_floor(trimmed_line, MAX_WORKSPACE_HIGHLIGHT_LINE_PREVIEW_BYTES);
            out.push(HighlightedLineView {
                line_number,
                tokens: if clipped.is_empty() {
                    Vec::new()
                } else {
                    plain_line_tokens(clipped)
                },
            });
            cursor = next_cursor;
            continue;
        }

        let within_syntax_budget = raw_line.len() <= MAX_SYNTECT_REGEX_LINE_BYTES
            && raw_line.len() < MAX_HIGHLIGHT_LINE_BYTES
            && highlighted_bytes.saturating_add(raw_line.len()) <= MAX_HIGHLIGHT_TOTAL_BYTES;
        let tokens = if within_syntax_budget && let Some(highlighter) = engine.as_mut() {
            highlighted_bytes = highlighted_bytes.saturating_add(raw_line.len());
            highlighter.highlight_line(raw_line, trimmed_line)
        } else {
            plain_line_tokens(trimmed_line)
        };

        out.push(HighlightedLineView {
            line_number,
            tokens,
        });
        cursor = next_cursor;
    }

    if cursor < code.len() {
        truncated = true;
    }
    (out, truncated)
}

/// Highlight up to `max_lines` (hard-capped at [`MAX_WORKSPACE_HIGHLIGHT_LINES`] = 250) lines
/// of workspace code using `syntect` with UTF-8 boundary safety, per-line/total byte budgets,
/// and graceful plain-text fallback on unknown languages or minified single-line bundles.
pub fn highlight_workspace_code_capped(
    language: &str,
    code: &str,
    max_lines: usize,
) -> HighlightedCodeView {
    highlight_workspace_code_capped_with_plain_lines(language, code, max_lines, &[])
}

/// Variant of [`highlight_workspace_code_capped`] accepting caller-supplied 1-based line numbers
/// that were pre-clipped from oversized source lines before FFI transfer (`R3-P1-3`).
pub fn highlight_workspace_code_capped_with_plain_lines(
    language: &str,
    code: &str,
    max_lines: usize,
    plain_line_numbers: &[u32],
) -> HighlightedCodeView {
    let lang_token = language.trim();
    let effective_cap = max_lines.min(MAX_WORKSPACE_HIGHLIGHT_LINES);
    if code.is_empty() {
        return HighlightedCodeView {
            language: lang_token.to_string(),
            lines: Vec::new(),
            total_lines: 0,
            total_lines_exact: true,
            truncated: false,
        };
    }
    let total_lines_usize = fast_count_lines(code);
    let total_lines = u32::try_from(total_lines_usize).unwrap_or(u32::MAX);
    let (lines, preview_truncated) = highlight_code_lines_prefix_bounded_with_plain_lines(
        lang_token,
        code,
        effective_cap,
        plain_line_numbers,
    );
    let truncated = preview_truncated || total_lines_usize > effective_cap;
    HighlightedCodeView {
        language: lang_token.to_string(),
        lines,
        total_lines,
        total_lines_exact: true,
        truncated,
    }
}

/// Highlight only the first `max_highlighted_lines` lines with `syntect` without materializing
/// plain fallback wrappers for trailing lines. Ideal for virtualized viewers that render
/// off-screen lines directly from raw content and lazily highlight deeper chunks on scroll.
pub fn highlight_code_lines_prefix(
    language: &str,
    code: &str,
    max_highlighted_lines: usize,
) -> Vec<HighlightedLineView> {
    if max_highlighted_lines == 0 || code.is_empty() {
        return Vec::new();
    }
    let mut lines_seen = 0usize;
    let mut end_byte = code.len();
    for (idx, b) in code.bytes().enumerate() {
        if b == b'\n' {
            lines_seen += 1;
            if lines_seen >= max_highlighted_lines {
                end_byte = idx + 1;
                break;
            }
        }
    }
    let prefix = code.get(..end_byte).unwrap_or(code);
    highlight_code_lines_capped(language, prefix, max_highlighted_lines)
}

/// Shared `Arc`-backed variant of [`highlight_code_lines_capped`] that returns a cached
/// `Arc<Vec<HighlightedLineView>>` directly without deep-cloning on every cache hit.
pub(crate) fn highlight_code_lines_capped_arc(
    language: &str,
    code: &str,
    max_highlighted_lines: usize,
) -> Arc<Vec<HighlightedLineView>> {
    let lang_token = language.trim();
    let cacheable = code.len() <= CODE_HIGHLIGHT_MAX_CACHE_BYTES;
    let total_lines = count_newlines(code.as_bytes()).saturating_add(1);
    let cache_cap = if total_lines <= max_highlighted_lines {
        usize::MAX
    } else {
        max_highlighted_lines
    };
    let cache_key = if cacheable {
        let key = CodeHighlightCacheKey {
            lang_hash: fnv1a_64(lang_token.as_bytes()),
            content_hash: fnv1a_64(code.as_bytes()),
            content_len: code.len(),
            max_highlighted_lines: cache_cap,
        };
        if let Ok(mut guard) = code_highlight_cache().lock()
            && let Some(cached) = guard.get(key, lang_token, code)
        {
            return cached;
        }
        Some(key)
    } else {
        None
    };

    let Some(mut engine) = DualThemeLineHighlighter::new(lang_token) else {
        let plain: Vec<HighlightedLineView> = code
            .lines()
            .enumerate()
            .map(|(idx, line)| HighlightedLineView {
                line_number: (idx + 1) as u32,
                tokens: plain_line_tokens(line),
            })
            .collect();
        return Arc::new(plain);
    };

    let mut out = Vec::with_capacity(total_lines);

    let mut highlighted_bytes: usize = 0;
    for (idx, line) in code.split_inclusive('\n').enumerate() {
        let trimmed = line.trim_end_matches(&['\r', '\n'][..]);
        let within_budget = idx < max_highlighted_lines
            && line.len() <= MAX_HIGHLIGHT_LINE_BYTES
            && highlighted_bytes.saturating_add(line.len()) <= MAX_HIGHLIGHT_TOTAL_BYTES;
        let tokens = if within_budget {
            highlighted_bytes = highlighted_bytes.saturating_add(line.len());
            engine.highlight_line(line, trimmed)
        } else {
            plain_line_tokens(trimmed)
        };

        out.push(HighlightedLineView {
            line_number: (idx + 1) as u32,
            tokens,
        });
    }

    if out.is_empty() && !code.is_empty() {
        out.push(HighlightedLineView {
            line_number: 1,
            tokens: plain_line_tokens(code),
        });
    }

    let arc = Arc::new(out);
    if let Some(key) = cache_key
        && let Ok(mut guard) = code_highlight_cache().lock()
    {
        guard.insert(key, lang_token, code, Arc::clone(&arc));
    }
    arc
}

/// Highlight up to `max_highlighted_lines` with `syntect`, emitting fast plain-styled lines beyond the cap.
pub fn highlight_code_lines_capped(
    language: &str,
    code: &str,
    max_highlighted_lines: usize,
) -> Vec<HighlightedLineView> {
    let arc = highlight_code_lines_capped_arc(language, code, max_highlighted_lines);
    Arc::try_unwrap(arc).unwrap_or_else(|shared| (*shared).clone())
}

/// Shared `pulldown_cmark` options used by both stage rich-block parsing and HTML/code export.
pub(crate) fn markdown_parser_options(enable_math: bool) -> Options {
    let mut options = Options::empty();
    options
        .insert(Options::ENABLE_TABLES | Options::ENABLE_STRIKETHROUGH | Options::ENABLE_TASKLISTS);
    if enable_math {
        options.insert(Options::ENABLE_MATH);
    }
    options
}

/// Extract the primary language identifier from a fenced code block info string (splitting on
/// whitespace or comma).
pub(crate) fn parse_fenced_code_lang(info: &str) -> &str {
    info.trim()
        .split(|c: char| c.is_whitespace() || c == ',')
        .next()
        .unwrap_or("")
        .trim()
}

/// Extract all fenced code blocks `(language, code)` from Markdown without invoking `syntect`.
pub(crate) fn extract_fenced_code_blocks(markdown: &str) -> Vec<(String, String)> {
    let parser = Parser::new_ext(markdown, markdown_parser_options(false));
    let mut blocks = Vec::new();
    let mut active_fenced: Option<(String, String)> = None;

    for event in parser {
        match event {
            Event::Start(Tag::CodeBlock(CodeBlockKind::Fenced(info))) => {
                let lang_token = parse_fenced_code_lang(&info);
                let lang = if lang_token.is_empty() {
                    "text".to_string()
                } else {
                    lang_token.to_string()
                };
                active_fenced = Some((lang, String::new()));
            }
            Event::Text(chunk) => {
                if let Some((_, ref mut buf)) = active_fenced {
                    buf.push_str(&chunk);
                }
            }
            Event::End(TagEnd::CodeBlock) => {
                if let Some((lang, mut code)) = active_fenced.take() {
                    if code.ends_with('\n') {
                        code.pop();
                        if code.ends_with('\r') {
                            code.pop();
                        }
                    }
                    blocks.push((lang, code));
                }
            }
            _ => {}
        }
    }

    if let Some((lang, mut code)) = active_fenced {
        if code.ends_with('\n') {
            code.pop();
            if code.ends_with('\r') {
                code.pop();
            }
        }
        blocks.push((lang, code));
    }

    blocks
}

fn map_table_alignment(align: Alignment) -> TableAlignmentView {
    match align {
        Alignment::None => TableAlignmentView::None,
        Alignment::Left => TableAlignmentView::Left,
        Alignment::Center => TableAlignmentView::Center,
        Alignment::Right => TableAlignmentView::Right,
    }
}

fn is_self_closing_html_tag(tag_lower: &str, name: &str) -> bool {
    let Some(rest) = tag_lower
        .strip_prefix('<')
        .and_then(|s| s.strip_suffix('>'))
    else {
        return false;
    };
    let rest = rest.trim();
    if !rest.starts_with(name) {
        return false;
    }
    let after_name = &rest[name.len()..];
    after_name.is_empty()
        || after_name
            .chars()
            .all(|c| c.is_ascii_whitespace() || c == '/')
}

fn matches_open_html_tag(tag_lower: &str, name: &str) -> bool {
    let Some(rest) = tag_lower
        .strip_prefix('<')
        .and_then(|s| s.strip_suffix('>'))
    else {
        return false;
    };
    let rest = rest.trim();
    if !rest.starts_with(name) || rest.ends_with('/') {
        return false;
    }
    let after = &rest[name.len()..];
    after.is_empty() || after.starts_with(|c: char| c.is_ascii_whitespace())
}

fn matches_close_html_tag(tag_lower: &str, name: &str) -> bool {
    let Some(rest) = tag_lower
        .strip_prefix("</")
        .and_then(|s| s.strip_suffix('>'))
    else {
        return false;
    };
    rest.trim() == name
}

fn push_inline_span(
    spans: &mut Vec<InlineSpanView>,
    text: &str,
    bold: bool,
    italic: bool,
    strikethrough: bool,
    inline_code: bool,
    link_url: &Option<String>,
) {
    if text.is_empty() {
        return;
    }
    if let Some(last) = spans.last_mut()
        && last.math_ml.is_none()
        && last.bold == bold
        && last.italic == italic
        && last.strikethrough == strikethrough
        && last.inline_code == inline_code
        && &last.link_url == link_url
    {
        last.text.push_str(text);
        return;
    }
    spans.push(InlineSpanView {
        text: text.to_string(),
        bold,
        italic,
        strikethrough,
        inline_code,
        link_url: link_url.clone(),
        math_ml: None,
        math_unicode: None,
        math_complex: false,
    });
}

fn push_inline_math_span(
    spans: &mut Vec<InlineSpanView>,
    tex: &str,
    display: crate::math::MathDisplay,
    bold: bool,
    italic: bool,
    strikethrough: bool,
    link_url: &Option<String>,
) {
    let trimmed = tex.trim();
    if trimmed.is_empty() {
        return;
    }
    let math_ml = crate::math::render_latex_to_mathml(trimmed, display);
    let fallback = crate::math::latex_to_unicode_fallback(trimmed);
    spans.push(InlineSpanView {
        text: trimmed.to_string(),
        bold,
        italic,
        strikethrough,
        inline_code: false,
        link_url: link_url.clone(),
        math_ml: Some(math_ml),
        math_unicode: Some(fallback.text),
        math_complex: fallback.complex,
    });
}

fn spans_have_visible_content(spans: &[InlineSpanView]) -> bool {
    spans
        .iter()
        .any(|s| s.math_ml.is_some() || !s.text.trim().is_empty())
}

fn trim_edge_breaks(spans: &mut Vec<InlineSpanView>) {
    while let Some(first) = spans.first_mut() {
        if first.math_ml.is_some() || first.inline_code {
            break;
        }
        let trimmed = first.text.trim_start_matches('\n');
        if trimmed.len() != first.text.len() {
            first.text = trimmed.to_string();
        }
        if first.text.is_empty() {
            spans.remove(0);
        } else {
            break;
        }
    }
    while let Some(last) = spans.last_mut() {
        if last.math_ml.is_some() || last.inline_code {
            break;
        }
        let trimmed_len = last.text.trim_end_matches('\n').len();
        if trimmed_len != last.text.len() {
            last.text.truncate(trimmed_len);
        }
        if last.text.is_empty() {
            spans.pop();
        } else {
            break;
        }
    }
}

fn flush_active_list_item_prefix(
    blocks: &mut Vec<RichBlockView>,
    cur_spans: &mut Vec<InlineSpanView>,
    list_stack: &mut [Option<u64>],
    list_item_stack: &mut [(Option<bool>, bool)],
) {
    if let Some((checked, already_flushed)) = list_item_stack.last_mut()
        && !*already_flushed
        && !cur_spans.is_empty()
    {
        let (ordered, idx) = match list_stack.last_mut() {
            Some(Some(counter)) => {
                let cur = *counter as u32;
                *counter += 1;
                (true, cur)
            }
            _ => (false, 0),
        };
        let depth = u8::try_from(list_stack.len().saturating_sub(1)).unwrap_or(u8::MAX);
        blocks.push(RichBlockView::ListItem {
            ordered,
            index: idx,
            checked: checked.take(),
            depth,
            spans: std::mem::take(cur_spans),
            content_hash: String::new(),
        });
        *already_flushed = true;
    }
}

/// Maximum lines of `syntect` syntax highlighting per Markdown fenced code block in recent turns
/// (aligned with Workspace File Viewer's 250-line prefix cap).
pub const DEFAULT_MARKDOWN_CODE_HIGHLIGHT_LINES: usize = 250;
/// Tighter `syntect` line cap for historical Markdown code blocks outside the recent tail window
/// so paginating upward through long code-heavy transcripts stays instant on mobile CPUs.
pub const HISTORICAL_MARKDOWN_CODE_HIGHLIGHT_LINES: usize = 40;

/// Parse streaming or completed Markdown into platform-agnostic native render blocks.
pub fn parse_markdown_blocks(markdown: &str, streaming: bool) -> Vec<RichBlockView> {
    parse_markdown_blocks_with_options(
        markdown,
        streaming,
        true,
        DEFAULT_MARKDOWN_CODE_HIGHLIGHT_LINES,
    )
}

/// Parse Markdown into native render blocks with explicit control over `$...$` / `$$...$$` math.
pub fn parse_markdown_blocks_with_math(
    markdown: &str,
    streaming: bool,
    enable_math: bool,
) -> Vec<RichBlockView> {
    parse_markdown_blocks_with_options(
        markdown,
        streaming,
        enable_math,
        DEFAULT_MARKDOWN_CODE_HIGHLIGHT_LINES,
    )
}

/// Parse Markdown into native render blocks with explicit math and code-highlighting caps.
pub fn parse_markdown_blocks_with_options(
    markdown: &str,
    streaming: bool,
    enable_math: bool,
    max_code_highlight_lines: usize,
) -> Vec<RichBlockView> {
    let (normalized, had_unclosed_fence) = if streaming {
        let res = streaming::normalize_streaming_markdown(markdown);
        (res.text, res.had_unclosed_code_fence)
    } else {
        (Cow::Borrowed(markdown), false)
    };
    let preprocessed: Cow<'_, str> = if enable_math {
        crate::math::preprocess_markdown_math_cow(&normalized)
    } else {
        normalized
    };

    let options = markdown_parser_options(enable_math);
    let parser = Parser::new_ext(&preprocessed, options).into_offset_iter();

    let mut blocks = Vec::new();
    let mut cur_spans: Vec<InlineSpanView> = Vec::new();
    let mut bold_depth: u32 = 0;
    let mut italic_depth: u32 = 0;
    let mut strike_depth: u32 = 0;
    let mut html_code_depth: u32 = 0;
    let mut active_html_media_container: Option<&'static str> = None;
    let mut current_link: Option<String> = None;
    let mut active_image: Option<(String, String)> = None;

    let mut in_heading: Option<u8> = None;
    let mut in_blockquote = false;
    let mut list_stack: Vec<Option<u64>> = Vec::new();
    let mut list_item_stack: Vec<(Option<bool>, bool)> = Vec::new();

    let mut in_table = false;
    let mut in_table_head = false;
    let mut in_table_cell = false;
    let mut table_alignments: Vec<TableAlignmentView> = Vec::new();
    let mut table_headers: Vec<TableCellView> = Vec::new();
    let mut table_rows: Vec<TableRowView> = Vec::new();
    let mut cur_table_row: Vec<TableCellView> = Vec::new();

    let mut in_code_block: Option<String> = None;
    let mut code_buf = String::new();
    let preprocessed_len = preprocessed.len();

    for (event, range) in parser {
        match event {
            Event::Start(tag) => match tag {
                Tag::Heading { level, .. } => {
                    cur_spans.clear();
                    in_heading = Some(heading_level_u8(level));
                }
                Tag::Paragraph => {
                    if list_item_stack.is_empty() && !in_blockquote && !in_table_cell {
                        cur_spans.clear();
                    } else if !cur_spans.is_empty() {
                        push_inline_span(&mut cur_spans, "\n", false, false, false, false, &None);
                    }
                }
                Tag::CodeBlock(kind) => {
                    flush_active_list_item_prefix(
                        &mut blocks,
                        &mut cur_spans,
                        &mut list_stack,
                        &mut list_item_stack,
                    );
                    let lang = match kind {
                        CodeBlockKind::Fenced(info) => info
                            .split_whitespace()
                            .next()
                            .unwrap_or_default()
                            .to_string(),
                        CodeBlockKind::Indented => String::new(),
                    };
                    in_code_block = Some(lang);
                    code_buf.clear();
                }
                Tag::List(start_idx) => {
                    flush_active_list_item_prefix(
                        &mut blocks,
                        &mut cur_spans,
                        &mut list_stack,
                        &mut list_item_stack,
                    );
                    list_stack.push(start_idx);
                }
                Tag::Item => {
                    cur_spans.clear();
                    list_item_stack.push((None, false));
                }
                Tag::BlockQuote(_) => {
                    flush_active_list_item_prefix(
                        &mut blocks,
                        &mut cur_spans,
                        &mut list_stack,
                        &mut list_item_stack,
                    );
                    cur_spans.clear();
                    in_blockquote = true;
                }
                Tag::Table(aligns) => {
                    flush_active_list_item_prefix(
                        &mut blocks,
                        &mut cur_spans,
                        &mut list_stack,
                        &mut list_item_stack,
                    );
                    if !cur_spans.is_empty() {
                        blocks.push(RichBlockView::Paragraph {
                            spans: std::mem::take(&mut cur_spans),
                            content_hash: String::new(),
                        });
                    }
                    in_table = true;
                    in_table_head = false;
                    in_table_cell = false;
                    table_alignments = aligns.into_iter().map(map_table_alignment).collect();
                    table_headers.clear();
                    table_rows.clear();
                    cur_table_row.clear();
                }
                Tag::TableHead => {
                    in_table_head = true;
                    cur_table_row.clear();
                }
                Tag::TableRow => {
                    cur_table_row.clear();
                }
                Tag::TableCell => {
                    in_table_cell = true;
                    cur_spans.clear();
                }
                Tag::Strong => bold_depth += 1,
                Tag::Emphasis => italic_depth += 1,
                Tag::Strikethrough => strike_depth += 1,
                Tag::Link { dest_url, .. } => {
                    current_link = Some(dest_url.to_string());
                }
                Tag::Image {
                    dest_url, title, ..
                } => {
                    let url = dest_url.trim().to_string();
                    let initial_alt = title.trim().to_string();
                    active_image = Some((url, initial_alt));
                }
                _ => {}
            },
            Event::End(tag_end) => match tag_end {
                TagEnd::Heading(_) => {
                    let level = in_heading.take().unwrap_or(2);
                    if !cur_spans.is_empty() {
                        blocks.push(RichBlockView::Heading {
                            level,
                            spans: std::mem::take(&mut cur_spans),
                            content_hash: String::new(),
                        });
                    }
                }
                TagEnd::Paragraph => {
                    if list_item_stack.is_empty() && !in_blockquote && !in_table_cell {
                        trim_edge_breaks(&mut cur_spans);
                        if spans_have_visible_content(&cur_spans) {
                            blocks.push(RichBlockView::Paragraph {
                                spans: std::mem::take(&mut cur_spans),
                                content_hash: String::new(),
                            });
                        } else {
                            cur_spans.clear();
                        }
                    }
                }
                TagEnd::CodeBlock => {
                    let language = in_code_block.take().unwrap_or_default();
                    let raw_code = code_buf.trim_end_matches('\n').to_string();
                    let is_streaming_tail = had_unclosed_fence && range.end >= preprocessed_len;
                    if !is_streaming_tail
                        && crate::math::is_math_code_fence_lang(&language, &raw_code)
                        && !raw_code.trim().is_empty()
                    {
                        let tex = raw_code.trim().to_string();
                        let math_ml = crate::math::render_latex_to_mathml(
                            &tex,
                            crate::math::MathDisplay::Block,
                        );
                        let fallback = crate::math::latex_to_unicode_fallback(&tex);
                        let unicode_fallback = (!fallback.complex && !fallback.text.is_empty())
                            .then_some(fallback.text);
                        blocks.push(RichBlockView::MathBlock {
                            tex,
                            math_ml,
                            unicode_fallback,
                            content_hash: String::new(),
                        });
                    } else {
                        let lines = if max_code_highlight_lines == 0 {
                            Arc::new(plain_code_lines(&raw_code))
                        } else if is_streaming_tail {
                            Arc::new(highlight_streaming_code_lines(
                                &language,
                                &raw_code,
                                max_code_highlight_lines,
                            ))
                        } else {
                            highlight_code_lines_capped_arc(
                                &language,
                                &raw_code,
                                max_code_highlight_lines,
                            )
                        };
                        let diagram_kind =
                            crate::diagram::detect_diagram_kind(&language, &raw_code).map(|kind| {
                                match kind {
                                    crate::diagram::DiagramKind::Mermaid => "mermaid".to_string(),
                                    crate::diagram::DiagramKind::Svg => "svg".to_string(),
                                    crate::diagram::DiagramKind::Graphviz => "graphviz".to_string(),
                                }
                            });
                        blocks.push(RichBlockView::CodeBlock {
                            language,
                            raw_code,
                            lines,
                            diagram_kind,
                            content_hash: String::new(),
                        });
                    }
                    code_buf.clear();
                }
                TagEnd::Item => {
                    if let Some((checked, already_flushed)) = list_item_stack.pop() {
                        if !already_flushed {
                            let (ordered, idx) = match list_stack.last_mut() {
                                Some(Some(counter)) => {
                                    let cur = *counter as u32;
                                    *counter += 1;
                                    (true, cur)
                                }
                                _ => (false, 0),
                            };
                            if !cur_spans.is_empty() {
                                let depth = u8::try_from(list_stack.len().saturating_sub(1))
                                    .unwrap_or(u8::MAX);
                                blocks.push(RichBlockView::ListItem {
                                    ordered,
                                    index: idx,
                                    checked,
                                    depth,
                                    spans: std::mem::take(&mut cur_spans),
                                    content_hash: String::new(),
                                });
                            }
                        } else if !cur_spans.is_empty() {
                            blocks.push(RichBlockView::Paragraph {
                                spans: std::mem::take(&mut cur_spans),
                                content_hash: String::new(),
                            });
                        }
                    }
                }
                TagEnd::List(_) => {
                    list_stack.pop();
                }
                TagEnd::BlockQuote(_) => {
                    in_blockquote = false;
                    if !cur_spans.is_empty() {
                        blocks.push(RichBlockView::BlockQuote {
                            spans: std::mem::take(&mut cur_spans),
                            content_hash: String::new(),
                        });
                    }
                }
                TagEnd::Strong => bold_depth = bold_depth.saturating_sub(1),
                TagEnd::Emphasis => italic_depth = italic_depth.saturating_sub(1),
                TagEnd::Strikethrough => strike_depth = strike_depth.saturating_sub(1),
                TagEnd::Link => current_link = None,
                TagEnd::TableCell => {
                    in_table_cell = false;
                    cur_table_row.push(TableCellView {
                        spans: std::mem::take(&mut cur_spans),
                    });
                }
                TagEnd::TableHead => {
                    in_table_head = false;
                    table_headers = std::mem::take(&mut cur_table_row);
                }
                TagEnd::TableRow => {
                    let mut cells = std::mem::take(&mut cur_table_row);
                    if streaming && cells.len() < table_headers.len() {
                        cells.resize_with(table_headers.len(), || TableCellView {
                            spans: Vec::new(),
                        });
                    }
                    table_rows.push(TableRowView { cells });
                }
                TagEnd::Table => {
                    in_table = false;
                    in_table_head = false;
                    in_table_cell = false;
                    if !table_headers.is_empty() || !table_rows.is_empty() {
                        blocks.push(RichBlockView::Table {
                            alignments: std::mem::take(&mut table_alignments),
                            headers: std::mem::take(&mut table_headers),
                            rows: std::mem::take(&mut table_rows),
                            content_hash: String::new(),
                        });
                    }
                }
                TagEnd::Image => {
                    if let Some((url, alt)) = active_image.take()
                        && !url.is_empty()
                    {
                        let media_kind = classify_markdown_media_kind(&url, "image");
                        if in_table_cell {
                            let label = if alt.is_empty() {
                                url.rsplit(['/', '\\']).next().unwrap_or(&url).to_string()
                            } else {
                                alt
                            };
                            push_inline_span(
                                &mut cur_spans,
                                &label,
                                bold_depth > 0,
                                italic_depth > 0,
                                strike_depth > 0,
                                false,
                                &Some(url),
                            );
                        } else {
                            if !cur_spans.is_empty()
                                && in_heading.is_none()
                                && !in_blockquote
                                && list_item_stack.is_empty()
                            {
                                trim_edge_breaks(&mut cur_spans);
                                if spans_have_visible_content(&cur_spans) {
                                    blocks.push(RichBlockView::Paragraph {
                                        spans: std::mem::take(&mut cur_spans),
                                        content_hash: String::new(),
                                    });
                                } else {
                                    cur_spans.clear();
                                }
                            } else if !list_item_stack.is_empty() {
                                flush_active_list_item_prefix(
                                    &mut blocks,
                                    &mut cur_spans,
                                    &mut list_stack,
                                    &mut list_item_stack,
                                );
                            }
                            blocks.push(RichBlockView::Media {
                                url,
                                alt,
                                media_kind: media_kind.to_string(),
                                content_hash: String::new(),
                            });
                        }
                    }
                }
                _ => {}
            },
            Event::Text(text) => {
                if in_code_block.is_some() {
                    code_buf.push_str(&text);
                } else if let Some((_, ref mut alt_buf)) = active_image {
                    if !alt_buf.is_empty() && !alt_buf.ends_with(' ') && !text.starts_with(' ') {
                        alt_buf.push(' ');
                    }
                    alt_buf.push_str(text.trim());
                } else {
                    push_inline_span(
                        &mut cur_spans,
                        &text,
                        bold_depth > 0,
                        italic_depth > 0,
                        strike_depth > 0,
                        html_code_depth > 0,
                        &current_link,
                    );
                }
            }
            Event::Code(code) => {
                if let Some((_, ref mut alt_buf)) = active_image {
                    if !alt_buf.is_empty() {
                        alt_buf.push(' ');
                    }
                    alt_buf.push_str(code.trim());
                } else {
                    push_inline_span(
                        &mut cur_spans,
                        &code,
                        bold_depth > 0,
                        italic_depth > 0,
                        strike_depth > 0,
                        true,
                        &current_link,
                    );
                }
            }
            Event::InlineHtml(html) | Event::Html(html) => {
                if in_code_block.is_some() {
                    code_buf.push_str(&html);
                } else {
                    let lower = html.trim().to_ascii_lowercase();
                    if is_self_closing_html_tag(&lower, "br") {
                        push_inline_span(&mut cur_spans, "\n", false, false, false, false, &None);
                    } else if is_self_closing_html_tag(&lower, "hr") {
                        if in_table_cell {
                            push_inline_span(
                                &mut cur_spans,
                                "\n",
                                false,
                                false,
                                false,
                                false,
                                &None,
                            );
                        } else {
                            if !cur_spans.is_empty()
                                && in_heading.is_none()
                                && !in_blockquote
                                && list_item_stack.is_empty()
                            {
                                blocks.push(RichBlockView::Paragraph {
                                    spans: std::mem::take(&mut cur_spans),
                                    content_hash: String::new(),
                                });
                            }
                            blocks.push(RichBlockView::HorizontalRule);
                        }
                    } else if matches_open_html_tag(&lower, "b")
                        || matches_open_html_tag(&lower, "strong")
                    {
                        bold_depth += 1;
                    } else if matches_close_html_tag(&lower, "b")
                        || matches_close_html_tag(&lower, "strong")
                    {
                        bold_depth = bold_depth.saturating_sub(1);
                    } else if matches_open_html_tag(&lower, "i")
                        || matches_open_html_tag(&lower, "em")
                    {
                        italic_depth += 1;
                    } else if matches_close_html_tag(&lower, "i")
                        || matches_close_html_tag(&lower, "em")
                    {
                        italic_depth = italic_depth.saturating_sub(1);
                    } else if matches_open_html_tag(&lower, "s")
                        || matches_open_html_tag(&lower, "del")
                        || matches_open_html_tag(&lower, "strike")
                    {
                        strike_depth += 1;
                    } else if matches_close_html_tag(&lower, "s")
                        || matches_close_html_tag(&lower, "del")
                        || matches_close_html_tag(&lower, "strike")
                    {
                        strike_depth = strike_depth.saturating_sub(1);
                    } else if matches_open_html_tag(&lower, "code") {
                        html_code_depth += 1;
                    } else if matches_close_html_tag(&lower, "code") {
                        html_code_depth = html_code_depth.saturating_sub(1);
                    } else if matches_close_html_tag(&lower, "video")
                        || matches_close_html_tag(&lower, "audio")
                    {
                        active_html_media_container = None;
                    } else if let Some((url, alt, media_kind)) =
                        parse_html_media_tag_with_context(&html, active_html_media_container)
                    {
                        if in_table_cell {
                            let label = if alt.is_empty() {
                                url.rsplit(['/', '\\']).next().unwrap_or(&url).to_string()
                            } else {
                                alt
                            };
                            push_inline_span(
                                &mut cur_spans,
                                &label,
                                bold_depth > 0,
                                italic_depth > 0,
                                strike_depth > 0,
                                false,
                                &Some(url),
                            );
                        } else {
                            if !cur_spans.is_empty()
                                && in_heading.is_none()
                                && !in_blockquote
                                && list_item_stack.is_empty()
                            {
                                trim_edge_breaks(&mut cur_spans);
                                if spans_have_visible_content(&cur_spans) {
                                    blocks.push(RichBlockView::Paragraph {
                                        spans: std::mem::take(&mut cur_spans),
                                        content_hash: String::new(),
                                    });
                                } else {
                                    cur_spans.clear();
                                }
                            } else if !list_item_stack.is_empty() {
                                flush_active_list_item_prefix(
                                    &mut blocks,
                                    &mut cur_spans,
                                    &mut list_stack,
                                    &mut list_item_stack,
                                );
                            }
                            blocks.push(RichBlockView::Media {
                                url,
                                alt,
                                media_kind: media_kind.to_string(),
                                content_hash: String::new(),
                            });
                        }
                    } else if matches_open_html_tag(&lower, "video") {
                        active_html_media_container = Some("video");
                    } else if matches_open_html_tag(&lower, "audio") {
                        active_html_media_container = Some("audio");
                    }
                }
            }
            Event::SoftBreak | Event::HardBreak => {
                if in_code_block.is_some() {
                    code_buf.push('\n');
                } else {
                    push_inline_span(&mut cur_spans, "\n", false, false, false, false, &None);
                }
            }
            Event::TaskListMarker(checked) => {
                if let Some((chk, _)) = list_item_stack.last_mut() {
                    *chk = Some(checked);
                }
            }
            Event::InlineMath(tex) => {
                if in_code_block.is_some() {
                    code_buf.push_str(&tex);
                } else {
                    push_inline_math_span(
                        &mut cur_spans,
                        &tex,
                        crate::math::MathDisplay::Inline,
                        bold_depth > 0,
                        italic_depth > 0,
                        strike_depth > 0,
                        &current_link,
                    );
                }
            }
            Event::DisplayMath(tex) => {
                if in_code_block.is_some() {
                    code_buf.push_str(&tex);
                } else if in_table_cell || in_heading.is_some() || in_blockquote {
                    push_inline_math_span(
                        &mut cur_spans,
                        &tex,
                        crate::math::MathDisplay::Block,
                        bold_depth > 0,
                        italic_depth > 0,
                        strike_depth > 0,
                        &current_link,
                    );
                } else {
                    if !list_item_stack.is_empty() {
                        flush_active_list_item_prefix(
                            &mut blocks,
                            &mut cur_spans,
                            &mut list_stack,
                            &mut list_item_stack,
                        );
                    }
                    trim_edge_breaks(&mut cur_spans);
                    if spans_have_visible_content(&cur_spans) {
                        blocks.push(RichBlockView::Paragraph {
                            spans: std::mem::take(&mut cur_spans),
                            content_hash: String::new(),
                        });
                    } else {
                        cur_spans.clear();
                    }
                    let trimmed = tex.trim();
                    if !trimmed.is_empty() {
                        let math_ml = crate::math::render_latex_to_mathml(
                            trimmed,
                            crate::math::MathDisplay::Block,
                        );
                        let fallback = crate::math::latex_to_unicode_fallback(trimmed);
                        let unicode_fallback = (!fallback.complex && !fallback.text.is_empty())
                            .then_some(fallback.text);
                        blocks.push(RichBlockView::MathBlock {
                            tex: trimmed.to_string(),
                            math_ml,
                            unicode_fallback,
                            content_hash: String::new(),
                        });
                    }
                }
            }
            Event::Rule => {
                blocks.push(RichBlockView::HorizontalRule);
            }
            _ => {}
        }
    }

    if in_table {
        if in_table_cell {
            cur_table_row.push(TableCellView {
                spans: std::mem::take(&mut cur_spans),
            });
        }
        if !cur_table_row.is_empty() {
            if in_table_head && table_headers.is_empty() {
                table_headers = std::mem::take(&mut cur_table_row);
            } else {
                table_rows.push(TableRowView {
                    cells: std::mem::take(&mut cur_table_row),
                });
            }
        }
        if !table_headers.is_empty() || !table_rows.is_empty() {
            blocks.push(RichBlockView::Table {
                alignments: table_alignments,
                headers: table_headers,
                rows: table_rows,
                content_hash: String::new(),
            });
        }
    } else if !cur_spans.is_empty() {
        blocks.push(RichBlockView::Paragraph {
            spans: cur_spans,
            content_hash: String::new(),
        });
    }

    populate_rich_block_hashes(&mut blocks);
    blocks
}

pub(crate) fn heading_level_u8(level: HeadingLevel) -> u8 {
    match level {
        HeadingLevel::H1 => 1,
        HeadingLevel::H2 => 2,
        HeadingLevel::H3 => 3,
        HeadingLevel::H4 => 4,
        HeadingLevel::H5 => 5,
        HeadingLevel::H6 => 6,
    }
}

fn classify_markdown_media_kind(url: &str, default_kind: &'static str) -> &'static str {
    match orbit_protocol::media::infer_media_from_path_hint(url).map(|m| m.modality) {
        Some(orbit_protocol::media::AttachmentModality::Video) => "video",
        Some(orbit_protocol::media::AttachmentModality::Audio) => "audio",
        Some(orbit_protocol::media::AttachmentModality::Image) => "image",
        _ => default_kind,
    }
}

fn extract_html_attr(tag: &str, attr_name: &str) -> Option<String> {
    let lower = tag.to_ascii_lowercase();
    let bytes = lower.as_bytes();
    let needle = attr_name.as_bytes();
    let mut i = 0usize;
    while i + needle.len() < bytes.len() {
        if &bytes[i..i + needle.len()] == needle
            && (i == 0 || bytes[i - 1].is_ascii_whitespace() || bytes[i - 1] == b'<')
        {
            let mut j = i + needle.len();
            while j < bytes.len() && bytes[j].is_ascii_whitespace() {
                j += 1;
            }
            if j < bytes.len() && bytes[j] == b'=' {
                j += 1;
                while j < bytes.len() && bytes[j].is_ascii_whitespace() {
                    j += 1;
                }
                if j >= bytes.len() {
                    return None;
                }
                let quote = bytes[j];
                if quote == b'"' || quote == b'\'' {
                    let start = j + 1;
                    if let Some(rel_end) = tag[start..].find(quote as char) {
                        let val = tag[start..start + rel_end].trim();
                        if !val.is_empty() {
                            return Some(val.to_string());
                        }
                    }
                    return None;
                } else {
                    let start = j;
                    let mut end = start;
                    while end < bytes.len()
                        && !bytes[end].is_ascii_whitespace()
                        && bytes[end] != b'>'
                        && bytes[end] != b'/'
                    {
                        end += 1;
                    }
                    let val = tag[start..end].trim();
                    if !val.is_empty() {
                        return Some(val.to_string());
                    }
                    return None;
                }
            }
        }
        i += 1;
    }
    None
}

fn parse_html_media_tag_with_context(
    html: &str,
    active_container: Option<&'static str>,
) -> Option<(String, String, &'static str)> {
    let trimmed = html.trim();
    if !trimmed.starts_with('<') {
        return None;
    }
    let lower = trimmed.to_ascii_lowercase();
    let default_kind =
        if lower.starts_with("<img ") || lower.starts_with("<img\t") || lower.starts_with("<img\n")
        {
            "image"
        } else if lower.starts_with("<video ")
            || lower.starts_with("<video\t")
            || lower.starts_with("<video\n")
            || lower.starts_with("<video>")
        {
            "video"
        } else if lower.starts_with("<audio ")
            || lower.starts_with("<audio\t")
            || lower.starts_with("<audio\n")
            || lower.starts_with("<audio>")
        {
            "audio"
        } else if (lower.starts_with("<source ")
            || lower.starts_with("<source\t")
            || lower.starts_with("<source\n"))
            && let Some(container_kind) = active_container
        {
            container_kind
        } else {
            return None;
        };
    let src = extract_html_attr(trimmed, "src")?;
    let alt = extract_html_attr(trimmed, "alt")
        .or_else(|| extract_html_attr(trimmed, "title"))
        .unwrap_or_default();
    let kind = classify_markdown_media_kind(&src, default_kind);
    Some((src, alt, kind))
}

#[cfg(all(test, not(feature = "app-core")))]
mod no_app_core_tests {
    use super::*;

    #[test]
    fn markdown_and_plain_code_fallback_work_without_app_core_syntect() {
        assert!(!clear_syntax_set_cache());
        let blocks = parse_markdown_blocks("Hello\n\n```rust\nfn main() {}\n```\n", false);
        assert_eq!(blocks.len(), 2);
        let highlighted = highlight_workspace_code_capped("rust", "fn main() {}\nlet x = 1;\n", 10);
        assert_eq!(highlighted.total_lines, 2);
        assert_eq!(highlighted.lines.len(), 2);
        assert_eq!(highlighted.lines[0].tokens[0].text, "fn main() {}");
    }
}
