//! Single-pass UTF-8 <-> UTF-16 dual offset conversion (`#![forbid(unsafe_code)]`).
//!
//! Eliminates UTF-16 surrogate-pair drift across Apple CoreText/TextKit 2 (`NSRange`),
//! Windows DirectWrite/TSF (`ITfTextStoreACP`), Android `Spannable`/`PrecomputedTextCompat`,
//! and HarmonyOS ArkTS/C-UI.

/// Monotonic forward cursor mapping monotonically non-decreasing UTF-8 byte offsets within a `&str`
/// to exact UTF-16 code unit offsets in a single $O(N)$ pass across the entire scan.
pub struct Utf16OffsetTracker<'a> {
    bytes: &'a [u8],
    utf8_pos: usize,
    utf16_pos: u32,
}

impl<'a> Utf16OffsetTracker<'a> {
    #[inline]
    pub const fn new(text: &'a str) -> Self {
        Self {
            bytes: text.as_bytes(),
            utf8_pos: 0,
            utf16_pos: 0,
        }
    }

    /// Convert `target_utf8` (clamped to `text.len()`) to its exact UTF-16 code-unit offset.
    ///
    /// Fast path ($O(\Delta)$): when `target_utf8 >= self.utf8_pos`, scans only the delta bytes
    /// since the previous lookup. If a caller queries backwards (`target_utf8 < self.utf8_pos`),
    /// resets cleanly to `0` so results remain 100% exact.
    #[inline]
    pub fn offset_for_utf8(&mut self, target_utf8: usize) -> u32 {
        let clamped = target_utf8.min(self.bytes.len());
        if clamped < self.utf8_pos {
            self.utf8_pos = 0;
            self.utf16_pos = 0;
        }
        let mut i = self.utf8_pos;
        let mut u16_acc = self.utf16_pos;
        let b = self.bytes;

        while i < clamped {
            // Re-enter 8-byte SWAR ASCII skip on every ASCII stretch (including after emojis/CJK).
            while i + 8 <= clamped {
                let chunk = u64::from_ne_bytes([
                    b[i],
                    b[i + 1],
                    b[i + 2],
                    b[i + 3],
                    b[i + 4],
                    b[i + 5],
                    b[i + 6],
                    b[i + 7],
                ]);
                if (chunk & 0x8080_8080_8080_8080) == 0 {
                    i += 8;
                    u16_acc = u16_acc.saturating_add(8);
                } else {
                    break;
                }
            }
            if i >= clamped {
                break;
            }
            let lead = b[i];
            if lead < 0x80 {
                i += 1;
                u16_acc = u16_acc.saturating_add(1);
            } else if (lead & 0b1110_0000) == 0b1100_0000 {
                i = (i + 2).min(clamped);
                u16_acc = u16_acc.saturating_add(1);
            } else if (lead & 0b1111_0000) == 0b1110_0000 {
                i = (i + 3).min(clamped);
                u16_acc = u16_acc.saturating_add(1);
            } else if (lead & 0b1111_1000) == 0b1111_0000 {
                // 4-byte UTF-8 (`U+10000..=U+10FFFF`) encodes as a UTF-16 surrogate pair (2 units)!
                i = (i + 4).min(clamped);
                u16_acc = u16_acc.saturating_add(2);
            } else {
                // Continuation byte if caller passed a mid-codepoint index
                i += 1;
            }
        }

        self.utf8_pos = i;
        self.utf16_pos = u16_acc;
        u16_acc
    }
}

/// One-shot conversion from a UTF-8 byte index in `text` to its UTF-16 code unit index.
#[inline]
pub fn utf8_to_utf16_offset(text: &str, utf8_offset: usize) -> u32 {
    let mut tracker = Utf16OffsetTracker::new(text);
    tracker.offset_for_utf8(utf8_offset)
}

/// Convert a UTF-16 code-unit index back to the nearest valid UTF-8 char-boundary byte offset.
/// If `utf16_offset` lands inside the low surrogate of a 4-byte emoji, snaps cleanly to the start
/// of that scalar value so `&text[offset..]` never panics.
pub fn utf16_to_utf8_offset(text: &str, utf16_offset: u32) -> usize {
    let mut u16_seen = 0u32;
    for (byte_idx, ch) in text.char_indices() {
        if u16_seen >= utf16_offset {
            return byte_idx;
        }
        let w = ch.len_utf16() as u32;
        if u16_seen + w > utf16_offset {
            return byte_idx;
        }
        u16_seen += w;
    }
    text.len()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn utf16_tracker_handles_ascii_cjk_and_surrogate_pair_emojis_identically_to_std_encode_utf16() {
        let sample = "fn main() { let s = \"你好🚀👨‍💻World\"; }\n// 结束🎯!";
        let mut tracker = Utf16OffsetTracker::new(sample);

        for (byte_idx, _) in sample.char_indices() {
            let expected = sample[..byte_idx].encode_utf16().count() as u32;
            let actual = tracker.offset_for_utf8(byte_idx);
            assert_eq!(actual, expected, "UTF-16 mismatch at byte {byte_idx}");
            assert_eq!(
                utf16_to_utf8_offset(sample, expected),
                byte_idx,
                "reverse UTF-16 -> UTF-8 mismatch at u16={expected}"
            );
        }
        let total_expected = sample.encode_utf16().count() as u32;
        assert_eq!(tracker.offset_for_utf8(sample.len()), total_expected);
        assert_eq!(utf16_to_utf8_offset(sample, total_expected), sample.len());
    }
}
