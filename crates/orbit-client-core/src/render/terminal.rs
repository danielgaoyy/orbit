//! Pure-Rust VT100/ANSI terminal grid emulator with incremental dirty-row deltas.

use serde::{Deserialize, Serialize};

#[cfg(feature = "app-core")]
use super::{DARK_PLAIN_FG_HEX, Fnv1a64Hasher, rgb_to_hex};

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

#[cfg(feature = "app-core")]
pub use emulator::TerminalGridEmulator;

#[cfg(feature = "app-core")]
mod emulator {
    use super::*;

    const TERMINAL_SCROLLBACK_CAPACITY: usize = 2000;
    const MAX_SNAPSHOT_SCROLLBACK_LINES: usize = 600;
    const DEFAULT_BG_HEX: &str = "#090D16";

    type TerminalRgb = (u8, u8, u8);
    type TerminalCellStyleKey = (TerminalRgb, Option<TerminalRgb>, bool, bool, bool);

    #[inline]
    fn resolve_cell_style(cell: &vt100::Cell) -> TerminalCellStyleKey {
        let inverse = cell.inverse();
        let (fg_rgb, bg_rgb) = if inverse {
            (
                vt_color_rgb(cell.bgcolor(), false),
                Some(vt_color_rgb(cell.fgcolor(), true)),
            )
        } else {
            let fg = vt_color_rgb(cell.fgcolor(), true);
            let bg = match cell.bgcolor() {
                vt100::Color::Default => None,
                other => Some(vt_color_rgb(other, false)),
            };
            (fg, bg)
        };
        (fg_rgb, bg_rgb, cell.bold(), cell.underline(), inverse)
    }

    /// Zero-allocation streaming FNV-1a-64 hash of a single terminal screen row directly from
    /// `vt100::Screen` cells, avoiding span & `#RRGGBB` string allocations during `process()`.
    fn hash_screen_row(screen: &vt100::Screen, row_idx: u16, cols: u16) -> u64 {
        let mut hasher = Fnv1a64Hasher::new();
        hasher.write_bytes(&row_idx.to_le_bytes());
        for c in 0..cols {
            let Some(cell) = screen.cell(row_idx, c) else {
                continue;
            };
            if cell.is_wide_continuation() {
                continue;
            }
            let ch_str = cell.contents();
            let rendered = if ch_str.is_empty() { " " } else { ch_str };
            let (fg_rgb, bg_rgb, bold, underline, inverse) = resolve_cell_style(cell);
            hasher.write_bytes(&(rendered.len() as u32).to_le_bytes());
            hasher.write_bytes(rendered.as_bytes());
            hasher.write_bytes(&[fg_rgb.0, fg_rgb.1, fg_rgb.2]);
            match bg_rgb {
                Some((r, g, b)) => hasher.write_bytes(&[1, r, g, b]),
                None => hasher.write_bytes(&[0]),
            }
            let flags = u8::from(bold) | (u8::from(underline) << 1) | (u8::from(inverse) << 2);
            hasher.write_bytes(&[flags]);
        }
        hasher.finish()
    }

    fn render_screen_row(screen: &vt100::Screen, row_idx: u16, cols: u16) -> TerminalRowView {
        let mut spans: Vec<TerminalSpanView> = Vec::new();
        let mut prev_style: Option<TerminalCellStyleKey> = None;

        for c in 0..cols {
            let Some(cell) = screen.cell(row_idx, c) else {
                continue;
            };
            if cell.is_wide_continuation() {
                continue;
            }
            let ch_str = cell.contents();
            let rendered = if ch_str.is_empty() { " " } else { ch_str };
            let style = resolve_cell_style(cell);

            if prev_style == Some(style)
                && let Some(last) = spans.last_mut()
            {
                last.text.push_str(rendered);
            } else {
                prev_style = Some(style);
                let (fg_rgb, bg_rgb, bold, underline, inverse) = style;
                spans.push(TerminalSpanView {
                    text: rendered.to_string(),
                    fg_hex: rgb_to_hex(fg_rgb.0, fg_rgb.1, fg_rgb.2, DARK_PLAIN_FG_HEX),
                    bg_hex: bg_rgb.map(|(r, g, b)| rgb_to_hex(r, g, b, DEFAULT_BG_HEX)),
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

        TerminalRowView {
            row_index: row_idx,
            spans,
        }
    }

    #[derive(Debug, Default)]
    struct ScrollbackCallbackTracker {
        evicted_primary_scrollback: usize,
    }

    impl vt100::Callbacks for ScrollbackCallbackTracker {
        fn on_scroll(
            &mut self,
            _contents: vt100::capture::RowContents<'_>,
            alternate_screen: bool,
        ) {
            if !alternate_screen {
                self.evicted_primary_scrollback = self.evicted_primary_scrollback.saturating_add(1);
            }
        }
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
        parser: vt100::Parser<ScrollbackCallbackTracker>,
        clear_scanner: AnsiClearScanner,
        scrollback_lines: Vec<String>,
        revision: u64,
        reset_revision: u64,
        scrollback_revision: u64,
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
            let parser = vt100::Parser::new_with_callbacks(
                r,
                c,
                TERMINAL_SCROLLBACK_CAPACITY,
                ScrollbackCallbackTracker::default(),
            );
            let screen = parser.screen();
            let row_count = usize::from(r.get());
            let mut row_hashes = Vec::with_capacity(row_count);
            for row_idx in 0..r.get() {
                row_hashes.push(hash_screen_row(screen, row_idx, c.get()));
            }
            Self {
                parser,
                clear_scanner: AnsiClearScanner::default(),
                scrollback_lines: Vec::new(),
                revision: 1,
                reset_revision: 1,
                scrollback_revision: 1,
                last_cols: c.get(),
                last_rows: r.get(),
                last_cursor_row: 0,
                last_cursor_col: 0,
                row_hashes,
                row_revisions: vec![1; row_count],
            }
        }

        pub fn revision(&self) -> u64 {
            self.revision
        }

        fn sync_delta_state(&mut self, force_reset: bool, scrollback_changed: bool) {
            let screen = self.parser.screen();
            let (rows_nz, cols_nz) = screen.size();
            let rows = rows_nz.get();
            let cols = cols_nz.get();
            let row_count = usize::from(rows);
            let (cursor_row, cursor_col) = screen.cursor_position();

            let dims_changed = cols != self.last_cols
                || rows != self.last_rows
                || self.row_hashes.len() != row_count;

            if force_reset || dims_changed {
                self.revision = self.revision.saturating_add(1);
                self.reset_revision = self.revision;
                self.scrollback_revision = self.revision;
                self.last_cols = cols;
                self.last_rows = rows;
                self.last_cursor_row = cursor_row;
                self.last_cursor_col = cursor_col;
                self.row_hashes.clear();
                self.row_hashes.reserve(row_count);
                for r in 0..rows {
                    self.row_hashes.push(hash_screen_row(screen, r, cols));
                }
                self.row_revisions.clear();
                self.row_revisions.resize(row_count, self.revision);
                return;
            }

            let next_rev = self.revision.saturating_add(1);
            let mut any_dirty = false;
            for r in 0..rows {
                let idx = usize::from(r);
                let new_hash = hash_screen_row(screen, r, cols);
                if self.row_hashes.get(idx).copied() != Some(new_hash) {
                    any_dirty = true;
                    if let Some(slot_hash) = self.row_hashes.get_mut(idx) {
                        *slot_hash = new_hash;
                    }
                    if let Some(slot_rev) = self.row_revisions.get_mut(idx) {
                        *slot_rev = next_rev;
                    }
                }
            }
            let cursor_changed =
                cursor_row != self.last_cursor_row || cursor_col != self.last_cursor_col;
            if any_dirty || cursor_changed || scrollback_changed {
                self.revision = next_rev;
                self.last_cursor_row = cursor_row;
                self.last_cursor_col = cursor_col;
                if scrollback_changed {
                    self.scrollback_revision = next_rev;
                }
            }
        }

        pub fn process(&mut self, bytes: &[u8]) {
            let saw_clear = self.clear_scanner.feed(bytes);
            let prev_sb_len = self.parser.screen().scrollback_len();
            let prev_alt = self.parser.screen().alternate_screen();
            self.parser.callbacks_mut().evicted_primary_scrollback = 0;

            self.parser.process(bytes);

            let evicted = self.parser.callbacks().evicted_primary_scrollback;
            let scrollback_changed = self.refresh_scrollback_cache_incremental(
                prev_sb_len,
                prev_alt,
                evicted,
                saw_clear,
            );
            self.sync_delta_state(saw_clear, scrollback_changed);
        }

        pub fn resize(&mut self, cols: u16, rows: u16) {
            let r = std::num::NonZeroU16::new(rows.max(4)).unwrap_or(std::num::NonZeroU16::MIN);
            let c = std::num::NonZeroU16::new(cols.max(20)).unwrap_or(std::num::NonZeroU16::MIN);
            if self.parser.screen().size() != (r, c) {
                self.parser.set_size(r, c);
                self.refresh_scrollback_cache_full();
                self.sync_delta_state(true, true);
            }
        }

        pub fn clear(&mut self) {
            let (rows, cols) = self.parser.screen().size();
            self.parser = vt100::Parser::new_with_callbacks(
                rows,
                cols,
                TERMINAL_SCROLLBACK_CAPACITY,
                ScrollbackCallbackTracker::default(),
            );
            self.clear_scanner.reset();
            self.scrollback_lines.clear();
            self.sync_delta_state(true, true);
        }

        pub fn snapshot_with_delta(&mut self, prev_revision: u64) -> TerminalScreenDeltaView {
            self.snapshot_with_delta_for_slot(1, prev_revision)
        }

        fn snapshot_scrollback_tail(&self) -> Vec<String> {
            let sb_start = self
                .scrollback_lines
                .len()
                .saturating_sub(MAX_SNAPSHOT_SCROLLBACK_LINES);
            self.scrollback_lines[sb_start..].to_vec()
        }

        pub fn snapshot_with_delta_for_slot(
            &mut self,
            slot: u8,
            prev_revision: u64,
        ) -> TerminalScreenDeltaView {
            let (rows, cols) = {
                let (rows_nz, cols_nz) = self.parser.screen().size();
                (rows_nz.get(), cols_nz.get())
            };
            if cols != self.last_cols
                || rows != self.last_rows
                || self.row_hashes.len() != usize::from(rows)
            {
                self.sync_delta_state(true, true);
            }

            let screen = self.parser.screen();
            let (cursor_row, cursor_col) = screen.cursor_position();
            let normalized_slot = slot.max(1);
            let reset = prev_revision == 0
                || prev_revision > self.revision
                || prev_revision < self.reset_revision;

            if !reset && prev_revision == self.revision {
                return TerminalScreenDeltaView {
                    revision: self.revision,
                    slot: normalized_slot,
                    reset: false,
                    cols,
                    rows,
                    cursor_row,
                    cursor_col,
                    changed_rows: Vec::new(),
                    scrollback_lines: None,
                };
            }

            let changed_rows = if reset {
                let mut all_rows = Vec::with_capacity(usize::from(rows));
                for r in 0..rows {
                    all_rows.push(render_screen_row(screen, r, cols));
                }
                all_rows
            } else {
                let mut dirty = Vec::new();
                for r in 0..rows {
                    let row_rev = self
                        .row_revisions
                        .get(usize::from(r))
                        .copied()
                        .unwrap_or(self.revision);
                    if row_rev > prev_revision {
                        dirty.push(render_screen_row(screen, r, cols));
                    }
                }
                dirty
            };

            let scrollback_lines = if reset || self.scrollback_revision > prev_revision {
                Some(self.snapshot_scrollback_tail())
            } else {
                None
            };

            TerminalScreenDeltaView {
                revision: self.revision,
                slot: normalized_slot,
                reset,
                cols,
                rows,
                cursor_row,
                cursor_col,
                changed_rows,
                scrollback_lines,
            }
        }

        pub fn scrollback_lines(&self) -> &[String] {
            &self.scrollback_lines
        }

        /// Incrementally updates `scrollback_lines` by reading only the newly scrolled-off rows when
        /// possible (O(added) instead of O(scrollback_capacity)), falling back to a full rebuild on
        /// screen clears, alternate-screen switches, or bulk flushes that replace the whole buffer.
        fn refresh_scrollback_cache_incremental(
            &mut self,
            prev_len: usize,
            prev_alt: bool,
            evicted: usize,
            saw_clear: bool,
        ) -> bool {
            let new_len = self.parser.screen().scrollback_len();
            let new_alt = self.parser.screen().alternate_screen();

            if new_len == 0 {
                let changed = !self.scrollback_lines.is_empty();
                self.scrollback_lines.clear();
                return changed;
            }

            let can_incremental = !saw_clear
                && !prev_alt
                && !new_alt
                && self.scrollback_lines.len() == prev_len
                && evicted <= prev_len
                && new_len.saturating_add(evicted) >= prev_len;

            if can_incremental {
                let added = new_len + evicted - prev_len;
                if evicted == 0 && added == 0 {
                    return false;
                }
                if added < new_len {
                    if evicted > 0 {
                        self.scrollback_lines.drain(..evicted);
                    }
                    if added > 0 {
                        let screen = self.parser.screen_mut();
                        let (rows_nz, cols_nz) = screen.size();
                        let rows = usize::from(rows_nz.get());
                        let cols = cols_nz.get();
                        self.scrollback_lines.reserve(added);
                        let mut remaining = added;
                        while remaining > 0 {
                            screen.set_scrollback(remaining);
                            let take = remaining.min(rows);
                            for line in screen.rows(0, cols).take(take) {
                                self.scrollback_lines
                                    .push(line.trim_end_matches(' ').to_string());
                            }
                            remaining -= take;
                        }
                        screen.set_scrollback(0);
                    }
                    return true;
                }
            }

            self.refresh_scrollback_cache_full();
            true
        }

        fn refresh_scrollback_cache_full(&mut self) {
            let screen = self.parser.screen_mut();
            let (rows_nz, cols_nz) = screen.size();
            let rows = usize::from(rows_nz.get());
            let cols = cols_nz.get();
            let depth = screen.scrollback_len();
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
                rows_data.push(render_screen_row(screen, r, cols));
            }

            TerminalScreenView {
                cols,
                rows,
                cursor_row,
                cursor_col,
                rows_data,
                scrollback_lines: self.snapshot_scrollback_tail(),
            }
        }
    }

    #[inline]
    fn vt_color_rgb(color: vt100::Color, is_fg: bool) -> TerminalRgb {
        match color {
            vt100::Color::Default => {
                if is_fg {
                    (0xE2, 0xE8, 0xF0)
                } else {
                    (0x09, 0x0D, 0x16)
                }
            }
            vt100::Color::Rgb(r, g, b) => (r, g, b),
            vt100::Color::Idx(idx) => ansi_idx_to_rgb(idx),
        }
    }

    #[inline]
    fn ansi_idx_to_rgb(idx: u8) -> TerminalRgb {
        const ANSI_16: [TerminalRgb; 16] = [
            (0x1E, 0x29, 0x3B),
            (0xF8, 0x71, 0x71),
            (0x4A, 0xDE, 0x80),
            (0xFA, 0xCC, 0x15),
            (0x60, 0xA5, 0xFA),
            (0xC0, 0x84, 0xFC),
            (0x22, 0xD3, 0xEE),
            (0xE2, 0xE8, 0xF0),
            (0x64, 0x74, 0x8B),
            (0xFC, 0xA5, 0xA5),
            (0x86, 0xEF, 0xAC),
            (0xFD, 0xE0, 0x47),
            (0x93, 0xC5, 0xFD),
            (0xD8, 0xB4, 0xFE),
            (0x67, 0xE8, 0xF9),
            (0xF8, 0xFA, 0xFC),
        ];
        if let Some(&rgb) = ANSI_16.get(usize::from(idx)) {
            return rgb;
        }
        if idx < 232 {
            let cube = idx - 16;
            let r = (cube / 36) % 6;
            let g = (cube / 6) % 6;
            let b = cube % 6;
            let map_c = |v: u8| if v == 0 { 0 } else { 55 + v * 40 };
            return (map_c(r), map_c(g), map_c(b));
        }
        let gray = 8 + (idx - 232) * 10;
        (gray, gray, gray)
    }
}
