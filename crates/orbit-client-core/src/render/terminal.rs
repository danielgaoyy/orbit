//! Pure-Rust VT100/ANSI terminal grid emulator with incremental dirty-row deltas.

use serde::{Deserialize, Serialize};

use super::fnv1a_64;

// --- Pure-Rust VT100 Terminal Grid State for Native 120Hz Canvases ---

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TerminalSpanView {
    pub text: String,
    pub fg_hex: String,
    pub bg_hex: Option<String>,
    pub bold: bool,
    #[serde(default)]
    pub underline: bool,
    #[serde(default)]
    pub inverse: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TerminalRowView {
    pub row_index: u16,
    pub spans: Vec<TerminalSpanView>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TerminalScreenView {
    pub cols: u16,
    pub rows: u16,
    pub cursor_row: u16,
    pub cursor_col: u16,
    pub rows_data: Vec<TerminalRowView>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub scrollback_lines: Vec<String>,
}

/// Incremental dirty-row delta for terminal screens so clients only patch modified rows.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TerminalScreenDeltaView {
    pub revision: u64,
    pub slot: u8,
    pub reset: bool,
    pub cols: u16,
    pub rows: u16,
    pub cursor_row: u16,
    pub cursor_col: u16,
    pub changed_rows: Vec<TerminalRowView>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub scrollback_lines: Option<Vec<String>>,
}

fn hash_terminal_row(row: &TerminalRowView) -> u64 {
    let mut buf = Vec::with_capacity(64);
    buf.extend_from_slice(&row.row_index.to_le_bytes());
    for span in &row.spans {
        buf.extend_from_slice(&(span.text.len() as u32).to_le_bytes());
        buf.extend_from_slice(span.text.as_bytes());
        buf.extend_from_slice(&(span.fg_hex.len() as u32).to_le_bytes());
        buf.extend_from_slice(span.fg_hex.as_bytes());
        match &span.bg_hex {
            Some(bg) => {
                buf.push(1);
                buf.extend_from_slice(&(bg.len() as u32).to_le_bytes());
                buf.extend_from_slice(bg.as_bytes());
            }
            None => buf.push(0),
        }
        let flags =
            u8::from(span.bold) | (u8::from(span.underline) << 1) | (u8::from(span.inverse) << 2);
        buf.push(flags);
    }
    fnv1a_64(&buf)
}

#[derive(Debug, Clone, Copy, Default)]
enum AnsiClearState {
    #[default]
    Ground,
    Esc,
    EscIntermediate,
    Csi {
        params: [u8; 32],
        len: usize,
        overflow: bool,
        has_intermediate: bool,
    },
}

/// Stateful streaming scanner that detects full-screen erase / terminal reset sequences
/// (`CSI 2 J`, `CSI 3 J`, `ESC c`) even when split across arbitrary PTY byte chunks.
#[derive(Debug, Clone, Default)]
struct AnsiClearScanner {
    state: AnsiClearState,
}

impl AnsiClearScanner {
    fn reset(&mut self) {
        self.state = AnsiClearState::Ground;
    }

    fn csi_params_include_full_erase(params: &[u8]) -> bool {
        // ECMA-48 / VT100 `CSI Ps J` (ED) only evaluates the FIRST parameter (defaulting to 0 when
        // omitted). Multi-parameter forms like `CSI 0;2 J` execute ED(0) (erase below cursor),
        // NOT full-screen erase (`2` or `3`).
        let Some(first) = params.split(|&b| b == b';').next() else {
            return false;
        };
        if first.is_empty() || !first.iter().all(|b| b.is_ascii_digit()) {
            return false;
        }
        let mut val: u32 = 0;
        for &d in first {
            val = val.saturating_mul(10).saturating_add(u32::from(d - b'0'));
        }
        val == 2 || val == 3
    }

    fn feed(&mut self, bytes: &[u8]) -> bool {
        let mut saw_clear = false;
        for &b in bytes {
            match self.state {
                AnsiClearState::Ground => {
                    if b == 0x1B {
                        self.state = AnsiClearState::Esc;
                    }
                }
                AnsiClearState::Esc => match b {
                    b'[' => {
                        self.state = AnsiClearState::Csi {
                            params: [0u8; 32],
                            len: 0,
                            overflow: false,
                            has_intermediate: false,
                        };
                    }
                    b'c' => {
                        saw_clear = true;
                        self.state = AnsiClearState::Ground;
                    }
                    0x1B => {
                        self.state = AnsiClearState::Esc;
                    }
                    0x20..=0x2F => {
                        self.state = AnsiClearState::EscIntermediate;
                    }
                    0x00..=0x17 | 0x19 | 0x1C..=0x1F => {}
                    _ => {
                        self.state = AnsiClearState::Ground;
                    }
                },
                AnsiClearState::EscIntermediate => match b {
                    0x1B => {
                        self.state = AnsiClearState::Esc;
                    }
                    0x20..=0x2F | 0x00..=0x17 | 0x19 | 0x1C..=0x1F => {}
                    _ => {
                        self.state = AnsiClearState::Ground;
                    }
                },
                AnsiClearState::Csi {
                    mut params,
                    mut len,
                    mut overflow,
                    mut has_intermediate,
                } => match b {
                    0x1B => {
                        self.state = AnsiClearState::Esc;
                    }
                    0x18 | 0x1A => {
                        self.state = AnsiClearState::Ground;
                    }
                    0x00..=0x17 | 0x19 | 0x1C..=0x1F => {}
                    0x30..=0x3F => {
                        if !has_intermediate {
                            if len < params.len() {
                                params[len] = b;
                                len += 1;
                            } else {
                                overflow = true;
                            }
                        }
                        self.state = AnsiClearState::Csi {
                            params,
                            len,
                            overflow,
                            has_intermediate,
                        };
                    }
                    0x20..=0x2F => {
                        has_intermediate = true;
                        self.state = AnsiClearState::Csi {
                            params,
                            len,
                            overflow,
                            has_intermediate,
                        };
                    }
                    0x40..=0x7E => {
                        if b == b'J'
                            && !has_intermediate
                            && !overflow
                            && Self::csi_params_include_full_erase(&params[..len])
                        {
                            saw_clear = true;
                        }
                        self.state = AnsiClearState::Ground;
                    }
                    _ => {
                        self.state = AnsiClearState::Ground;
                    }
                },
            }
        }
        saw_clear
    }
}

pub struct TerminalGridEmulator {
    parser: vt100::Parser,
    clear_scanner: AnsiClearScanner,
    scrollback_lines: Vec<String>,
    revision: u64,
    reset_revision: u64,
    last_cols: u16,
    last_rows: u16,
    last_cursor_row: u16,
    last_cursor_col: u16,
    row_hashes: Vec<u64>,
    row_revisions: Vec<u64>,
}

impl TerminalGridEmulator {
    pub fn new(cols: u16, rows: u16) -> Self {
        let r = std::num::NonZeroU16::new(rows.max(4)).unwrap_or(std::num::NonZeroU16::MIN);
        let c = std::num::NonZeroU16::new(cols.max(20)).unwrap_or(std::num::NonZeroU16::MIN);
        let mut emu = Self {
            parser: vt100::Parser::new(r, c, 2000),
            clear_scanner: AnsiClearScanner::default(),
            scrollback_lines: Vec::new(),
            revision: 1,
            reset_revision: 1,
            last_cols: c.get(),
            last_rows: r.get(),
            last_cursor_row: 0,
            last_cursor_col: 0,
            row_hashes: Vec::new(),
            row_revisions: Vec::new(),
        };
        let snap = emu.snapshot();
        emu.row_hashes = snap.rows_data.iter().map(hash_terminal_row).collect();
        emu.row_revisions = vec![1; snap.rows_data.len()];
        emu
    }

    pub fn revision(&self) -> u64 {
        self.revision
    }

    fn sync_delta_state(&mut self, force_reset: bool) {
        let snap = self.snapshot();
        let dims_changed = snap.cols != self.last_cols
            || snap.rows != self.last_rows
            || self.row_hashes.len() != snap.rows_data.len();

        if force_reset || dims_changed {
            self.revision = self.revision.saturating_add(1);
            self.reset_revision = self.revision;
            self.last_cols = snap.cols;
            self.last_rows = snap.rows;
            self.last_cursor_row = snap.cursor_row;
            self.last_cursor_col = snap.cursor_col;
            self.row_hashes = snap.rows_data.iter().map(hash_terminal_row).collect();
            self.row_revisions = vec![self.revision; snap.rows_data.len()];
            return;
        }

        let mut dirty_rows: Vec<(usize, u64)> = Vec::new();
        for (idx, row) in snap.rows_data.iter().enumerate() {
            let new_hash = hash_terminal_row(row);
            if self.row_hashes.get(idx).copied() != Some(new_hash) {
                dirty_rows.push((idx, new_hash));
            }
        }
        let cursor_changed =
            snap.cursor_row != self.last_cursor_row || snap.cursor_col != self.last_cursor_col;
        if !dirty_rows.is_empty() || cursor_changed {
            self.revision = self.revision.saturating_add(1);
            self.last_cursor_row = snap.cursor_row;
            self.last_cursor_col = snap.cursor_col;
            for (idx, new_hash) in dirty_rows {
                if let Some(slot_hash) = self.row_hashes.get_mut(idx) {
                    *slot_hash = new_hash;
                }
                if let Some(slot_rev) = self.row_revisions.get_mut(idx) {
                    *slot_rev = self.revision;
                }
            }
        }
    }

    pub fn process(&mut self, bytes: &[u8]) {
        let saw_clear = self.clear_scanner.feed(bytes);
        self.parser.process(bytes);
        self.refresh_scrollback_cache();
        self.sync_delta_state(saw_clear);
    }

    pub fn resize(&mut self, cols: u16, rows: u16) {
        let r = std::num::NonZeroU16::new(rows.max(4)).unwrap_or(std::num::NonZeroU16::MIN);
        let c = std::num::NonZeroU16::new(cols.max(20)).unwrap_or(std::num::NonZeroU16::MIN);
        if self.parser.screen().size() != (r, c) {
            self.parser.screen_mut().set_size(r, c);
            self.refresh_scrollback_cache();
            self.sync_delta_state(true);
        }
    }

    pub fn clear(&mut self) {
        let (rows, cols) = self.parser.screen().size();
        self.parser = vt100::Parser::new(rows, cols, 2000);
        self.clear_scanner.reset();
        self.scrollback_lines.clear();
        self.sync_delta_state(true);
    }

    pub fn snapshot_with_delta(&mut self, prev_revision: u64) -> TerminalScreenDeltaView {
        self.snapshot_with_delta_for_slot(1, prev_revision)
    }

    pub fn snapshot_with_delta_for_slot(
        &mut self,
        slot: u8,
        prev_revision: u64,
    ) -> TerminalScreenDeltaView {
        let mut snap = self.snapshot();
        if snap.cols != self.last_cols
            || snap.rows != self.last_rows
            || self.row_hashes.len() != snap.rows_data.len()
        {
            self.sync_delta_state(true);
            snap = self.snapshot();
        }
        let normalized_slot = slot.max(1);
        let reset = prev_revision == 0
            || prev_revision > self.revision
            || prev_revision < self.reset_revision;
        let changed_rows = if reset {
            snap.rows_data
        } else if prev_revision == self.revision {
            Vec::new()
        } else {
            snap.rows_data
                .into_iter()
                .enumerate()
                .filter(|(idx, _)| {
                    self.row_revisions
                        .get(*idx)
                        .copied()
                        .unwrap_or(self.revision)
                        > prev_revision
                })
                .map(|(_, row)| row)
                .collect()
        };
        let scrollback_lines = if reset || prev_revision != self.revision {
            Some(snap.scrollback_lines)
        } else {
            None
        };
        TerminalScreenDeltaView {
            revision: self.revision,
            slot: normalized_slot,
            reset,
            cols: snap.cols,
            rows: snap.rows,
            cursor_row: snap.cursor_row,
            cursor_col: snap.cursor_col,
            changed_rows,
            scrollback_lines,
        }
    }

    pub fn scrollback_lines(&self) -> &[String] {
        &self.scrollback_lines
    }

    fn refresh_scrollback_cache(&mut self) {
        let screen = self.parser.screen_mut();
        let (rows_nz, cols_nz) = screen.size();
        let rows = usize::from(rows_nz.get());
        let cols = cols_nz.get();
        screen.set_scrollback(usize::MAX);
        let depth = screen.scrollback();
        if depth == 0 {
            screen.set_scrollback(0);
            self.scrollback_lines.clear();
            return;
        }
        let mut lines = Vec::with_capacity(depth);
        let mut remaining = depth;
        while remaining > 0 {
            screen.set_scrollback(remaining);
            let take = remaining.min(rows);
            for line in screen.rows(0, cols).take(take) {
                lines.push(line.trim_end_matches(' ').to_string());
            }
            remaining -= take;
        }
        screen.set_scrollback(0);
        self.scrollback_lines = lines;
    }

    /// Render a clean, self-contained ANSI reset + full screen state resync sequence from the
    /// current emulator grid so consumers recovering from queue overflow never observe mid-UTF-8
    /// or mid-escape sequence corruption.
    pub fn render_resync_bytes(&self) -> Vec<u8> {
        let formatted = self.parser.screen().state_formatted();
        let mut out = Vec::with_capacity(12 + formatted.len());
        out.extend_from_slice(b"\x1b[0m\x1b[2J\x1b[H");
        out.extend_from_slice(formatted.as_bytes());
        out
    }

    pub fn snapshot(&self) -> TerminalScreenView {
        let screen = self.parser.screen();
        let (rows_nz, cols_nz) = screen.size();
        let rows = rows_nz.get();
        let cols = cols_nz.get();
        let (cursor_row, cursor_col) = screen.cursor_position();
        let mut rows_data = Vec::with_capacity(usize::from(rows));

        for r in 0..rows {
            let mut spans: Vec<TerminalSpanView> = Vec::new();
            for c in 0..cols {
                let Some(cell) = screen.cell(r, c) else {
                    continue;
                };
                if cell.is_wide_continuation() {
                    continue;
                }
                let ch_str = cell.contents();
                let rendered = if ch_str.is_empty() { " " } else { ch_str };

                let (raw_fg, raw_bg) = if cell.inverse() {
                    (
                        vt_color_to_hex(cell.bgcolor(), false),
                        Some(vt_color_to_hex(cell.fgcolor(), true)),
                    )
                } else {
                    let fg = vt_color_to_hex(cell.fgcolor(), true);
                    let bg = match cell.bgcolor() {
                        vt100::Color::Default => None,
                        other => Some(vt_color_to_hex(other, false)),
                    };
                    (fg, bg)
                };
                let bold = cell.bold();
                let underline = cell.underline();
                let inverse = cell.inverse();

                if let Some(last) = spans.last_mut()
                    && last.fg_hex == raw_fg
                    && last.bg_hex == raw_bg
                    && last.bold == bold
                    && last.underline == underline
                    && last.inverse == inverse
                {
                    last.text.push_str(rendered);
                } else {
                    spans.push(TerminalSpanView {
                        text: rendered.to_string(),
                        fg_hex: raw_fg,
                        bg_hex: raw_bg,
                        bold,
                        underline,
                        inverse,
                    });
                }
            }

            // Trim trailing default-background whitespace for lean native layout
            if let Some(last) = spans.last_mut()
                && last.bg_hex.is_none()
                && !last.underline
                && !last.inverse
            {
                let trimmed_len = last.text.trim_end_matches(' ').len();
                last.text.truncate(trimmed_len);
                if last.text.is_empty() {
                    spans.pop();
                }
            }

            rows_data.push(TerminalRowView {
                row_index: r,
                spans,
            });
        }

        const MAX_SNAPSHOT_SCROLLBACK_LINES: usize = 600;
        let sb_start = self
            .scrollback_lines
            .len()
            .saturating_sub(MAX_SNAPSHOT_SCROLLBACK_LINES);
        let scrollback_lines = self.scrollback_lines[sb_start..].to_vec();

        TerminalScreenView {
            cols,
            rows,
            cursor_row,
            cursor_col,
            rows_data,
            scrollback_lines,
        }
    }
}

fn vt_color_to_hex(color: vt100::Color, is_fg: bool) -> String {
    match color {
        vt100::Color::Default => {
            if is_fg {
                "#E2E8F0".to_string()
            } else {
                "#090D16".to_string()
            }
        }
        vt100::Color::Rgb(r, g, b) => format!("#{:02X}{:02X}{:02X}", r, g, b),
        vt100::Color::Idx(idx) => ansi_idx_to_hex(idx),
    }
}

fn ansi_idx_to_hex(idx: u8) -> String {
    const ANSI_16: [&str; 16] = [
        "#1E293B", "#F87171", "#4ADE80", "#FACC15", "#60A5FA", "#C084FC", "#22D3EE", "#E2E8F0",
        "#64748B", "#FCA5A5", "#86EFAC", "#FDE047", "#93C5FD", "#D8B4FE", "#67E8F9", "#F8FAFC",
    ];
    if let Some(named) = ANSI_16.get(usize::from(idx)) {
        return (*named).to_string();
    }
    if idx < 232 {
        let cube = idx - 16;
        let r = (cube / 36) % 6;
        let g = (cube / 6) % 6;
        let b = cube % 6;
        let map_c = |v: u8| if v == 0 { 0 } else { 55 + v * 40 };
        return format!("#{:02X}{:02X}{:02X}", map_c(r), map_c(g), map_c(b));
    }
    let gray = 8 + (idx - 232) * 10;
    format!("#{:02X}{:02X}{:02X}", gray, gray, gray)
}
