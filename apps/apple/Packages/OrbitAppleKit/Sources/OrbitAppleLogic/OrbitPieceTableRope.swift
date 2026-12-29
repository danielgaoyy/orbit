import Foundation

// MARK: - Chunked Rope / Piece-Table Buffer for TextKit 2 & Incremental `orbit-syntax` (RFC §4.1)

/// Dual-indexed (UTF-8 & UTF-16 & newline count) chunked Rope buffer backing TextKit 2
/// `OrbitRopeTextContentStorage` and incremental `orbit_syntax_highlight_utf8` line-state lexing.
///
/// Maintains `<= 2 KiB` UTF-8 leaves so keystrokes inside 100k-line source files splice only 1–2
/// tiny leaf chunks (`O(K_chunks)` with SIMD-friendly contiguous summary arrays) and convert
/// `line <-> UTF-16 <-> UTF-8` offsets without `O(N)` full-document string scans.
public struct OrbitPieceTableRope: Equatable, Sendable {
    public static let targetChunkUtf8Bytes: Int = 2048

    public struct Chunk: Equatable, Sendable {
        public let text: String
        public let utf8Length: Int
        public let utf16Length: Int
        /// Relative UTF-16 offsets right AFTER each `\n` inside `text`.
        public let newlineUtf16Ends: [Int]

        public init(_ text: String) {
            self.text = text
            self.utf8Length = text.utf8.count
            self.utf16Length = text.utf16.count
            var ends: [Int] = []
            var u16Pos = 0
            for unit in text.utf16 {
                u16Pos += 1
                if unit == 0x000A {
                    ends.append(u16Pos)
                }
            }
            self.newlineUtf16Ends = ends
        }
    }

    public private(set) var chunks: [Chunk]
    public private(set) var totalUtf8Length: Int
    public private(set) var totalUtf16Length: Int
    public private(set) var totalNewlineCount: Int

    public init(_ initialText: String = "") {
        self.chunks = []
        self.totalUtf8Length = 0
        self.totalUtf16Length = 0
        self.totalNewlineCount = 0
        replaceAll(with: initialText)
    }

    public var lineCount: Int {
        totalNewlineCount + 1
    }

    public var fullString: String {
        if chunks.isEmpty { return "" }
        if chunks.count == 1 { return chunks[0].text }
        var out = ""
        out.reserveCapacity(totalUtf8Length)
        for chunk in chunks {
            out.append(chunk.text)
        }
        return out
    }

    public mutating func replaceAll(with text: String) {
        guard !text.isEmpty else {
            chunks = []
            totalUtf8Length = 0
            totalUtf16Length = 0
            totalNewlineCount = 0
            return
        }
        let split = Self.splitIntoChunks(text)
        chunks = split
        recomputeTotals()
    }

    /// Replaces the UTF-16 range `[utf16Location ..< utf16Location + utf16Length]` with `replacement`,
    /// automatically snapping surrogate pairs so multi-scalar CJK/emoji sequences are never torn.
    /// Returns the 0-based `(firstTouchedLine, newEndLine)` range for incremental syntax re-lexing.
    @discardableResult
    public mutating func replaceUtf16Range(
        location utf16Location: Int,
        length utf16Length: Int,
        with replacement: String
    ) -> (firstLine: Int, lastLine: Int) {
        let clampedStart = min(max(0, utf16Location), totalUtf16Length)
        let clampedEnd = min(max(clampedStart, utf16Location + max(0, utf16Length)), totalUtf16Length)

        if chunks.isEmpty {
            replaceAll(with: replacement)
            return (0, max(0, lineCount - 1))
        }

        let startLine = zeroBasedLine(atUtf16Offset: clampedStart)
        let startLoc = locateChunk(forUtf16Offset: clampedStart)
        let endLoc = locateChunk(forUtf16Offset: clampedEnd)

        let prefixStr = Self.utf16Prefix(of: chunks[startLoc.chunkIndex].text, count: startLoc.localUtf16)
        let suffixStr = Self.utf16Suffix(of: chunks[endLoc.chunkIndex].text, from: endLoc.localUtf16)
        let merged = prefixStr + replacement + suffixStr
        let replacementChunks = Self.splitIntoChunks(merged)

        chunks.replaceSubrange(startLoc.chunkIndex...endLoc.chunkIndex, with: replacementChunks)
        recomputeTotals()

        let newEndUtf16 = min(totalUtf16Length, clampedStart + replacement.utf16.count)
        let endLine = zeroBasedLine(atUtf16Offset: newEndUtf16)
        return (startLine, max(startLine, endLine))
    }

    /// Extracts a substring for any UTF-16 range `[location ..< location + length]` touching only intersecting chunks.
    public func substring(utf16Location: Int, utf16Length: Int) -> String {
        guard !chunks.isEmpty, utf16Length > 0 else { return "" }
        let start = min(max(0, utf16Location), totalUtf16Length)
        let end = min(max(start, start + utf16Length), totalUtf16Length)
        guard end > start else { return "" }

        let sLoc = locateChunk(forUtf16Offset: start)
        let eLoc = locateChunk(forUtf16Offset: end)
        if sLoc.chunkIndex == eLoc.chunkIndex {
            return Self.utf16Slice(chunks[sLoc.chunkIndex].text, from: sLoc.localUtf16, to: eLoc.localUtf16)
        }
        var out = Self.utf16Suffix(of: chunks[sLoc.chunkIndex].text, from: sLoc.localUtf16)
        if eLoc.chunkIndex > sLoc.chunkIndex + 1 {
            for idx in (sLoc.chunkIndex + 1)..<eLoc.chunkIndex {
                out.append(chunks[idx].text)
            }
        }
        out.append(Self.utf16Prefix(of: chunks[eLoc.chunkIndex].text, count: eLoc.localUtf16))
        return out
    }

    /// Converts a UTF-16 document offset into its exact UTF-8 byte offset without materializing `fullString`.
    public func utf8Offset(forUtf16Offset targetUtf16: Int) -> Int {
        guard !chunks.isEmpty else { return 0 }
        let clamped = min(max(0, targetUtf16), totalUtf16Length)
        var accUtf16 = 0
        var accUtf8 = 0
        for chunk in chunks {
            if clamped <= accUtf16 + chunk.utf16Length {
                let local16 = clamped - accUtf16
                let prefix = Self.utf16Prefix(of: chunk.text, count: local16)
                return accUtf8 + prefix.utf8.count
            }
            accUtf16 += chunk.utf16Length
            accUtf8 += chunk.utf8Length
        }
        return totalUtf8Length
    }

    /// Converts a 0-based line index into its starting UTF-16 offset (`0` for line `0`).
    public func utf16LineStartOffset(forZeroBasedLine line: Int) -> Int {
        guard line > 0, !chunks.isEmpty else { return 0 }
        var remainingNewlines = line
        var accUtf16 = 0
        for chunk in chunks {
            if remainingNewlines <= chunk.newlineUtf16Ends.count {
                return accUtf16 + chunk.newlineUtf16Ends[remainingNewlines - 1]
            }
            remainingNewlines -= chunk.newlineUtf16Ends.count
            accUtf16 += chunk.utf16Length
        }
        return totalUtf16Length
    }

    /// Returns the text and UTF-16 start offset of 0-based `line` (excluding trailing `\n`).
    public func lineContent(atZeroBasedLine line: Int) -> (utf16Start: Int, text: String) {
        let clampedLine = min(max(0, line), max(0, lineCount - 1))
        let start = utf16LineStartOffset(forZeroBasedLine: clampedLine)
        let rawEnd = (clampedLine + 1 < lineCount)
            ? max(start, utf16LineStartOffset(forZeroBasedLine: clampedLine + 1) - 1)
            : totalUtf16Length
        return (start, substring(utf16Location: start, utf16Length: rawEnd - start))
    }

    /// Computes all 0-based UTF-16 line-start offsets in a single fast pass over chunk metadata
    /// (compatible with `OrbitCodeEditorGutterRulerView.lineStartOffsets`).
    public func allLineStartUtf16Offsets() -> [Int] {
        var starts: [Int] = [0]
        starts.reserveCapacity(totalNewlineCount + 1)
        var accUtf16 = 0
        for chunk in chunks {
            for relEnd in chunk.newlineUtf16Ends {
                starts.append(accUtf16 + relEnd)
            }
            accUtf16 += chunk.utf16Length
        }
        return starts
    }

    public func zeroBasedLine(atUtf16Offset targetUtf16: Int) -> Int {
        guard !chunks.isEmpty, targetUtf16 > 0 else { return 0 }
        let clamped = min(targetUtf16, totalUtf16Length)
        var accUtf16 = 0
        var linesBefore = 0
        for chunk in chunks {
            if clamped <= accUtf16 + chunk.utf16Length {
                let local = clamped - accUtf16
                // Binary search `newlineUtf16Ends` for count of newlines `<= local`.
                var lo = 0
                var hi = chunk.newlineUtf16Ends.count
                while lo < hi {
                    let mid = (lo + hi) >> 1
                    if chunk.newlineUtf16Ends[mid] <= local {
                        lo = mid + 1
                    } else {
                        hi = mid
                    }
                }
                return linesBefore + lo
            }
            accUtf16 += chunk.utf16Length
            linesBefore += chunk.newlineUtf16Ends.count
        }
        return totalNewlineCount
    }

    // MARK: - Internal Helpers

    private mutating func recomputeTotals() {
        var u8 = 0
        var u16 = 0
        var nl = 0
        for chunk in chunks {
            u8 += chunk.utf8Length
            u16 += chunk.utf16Length
            nl += chunk.newlineUtf16Ends.count
        }
        totalUtf8Length = u8
        totalUtf16Length = u16
        totalNewlineCount = nl
    }

    private func locateChunk(forUtf16Offset target: Int) -> (chunkIndex: Int, localUtf16: Int) {
        var acc = 0
        for (idx, chunk) in chunks.enumerated() {
            if target <= acc + chunk.utf16Length || idx == chunks.count - 1 {
                return (idx, min(max(0, target - acc), chunk.utf16Length))
            }
            acc += chunk.utf16Length
        }
        return (max(0, chunks.count - 1), chunks.last?.utf16Length ?? 0)
    }

    private static func splitIntoChunks(_ text: String) -> [Chunk] {
        guard !text.isEmpty else { return [] }
        if text.utf8.count <= targetChunkUtf8Bytes {
            return [Chunk(text)]
        }
        var result: [Chunk] = []
        var current = ""
        current.reserveCapacity(targetChunkUtf8Bytes + 128)
        var currentBytes = 0
        for ch in text {
            current.append(ch)
            currentBytes += ch.utf8.count
            if currentBytes >= targetChunkUtf8Bytes && (ch == "\n" || currentBytes >= targetChunkUtf8Bytes + 256) {
                result.append(Chunk(current))
                current = ""
                current.reserveCapacity(targetChunkUtf8Bytes + 128)
                currentBytes = 0
            }
        }
        if !current.isEmpty {
            result.append(Chunk(current))
        }
        return result
    }

    private static func safeUtf16Index(in text: String, utf16Offset: Int) -> String.Index {
        let clamped = min(max(0, utf16Offset), text.utf16.count)
        let rawIdx = text.utf16.index(text.utf16.startIndex, offsetBy: clamped)
        if let exact = rawIdx.samePosition(in: text) {
            return exact
        }
        // `rawIdx` landed on a low surrogate; step back 1 UTF-16 unit to the lead surrogate boundary.
        let prev = text.utf16.index(before: rawIdx)
        return prev.samePosition(in: text) ?? text.startIndex
    }

    private static func utf16Prefix(of text: String, count: Int) -> String {
        let idx = safeUtf16Index(in: text, utf16Offset: count)
        return String(text[..<idx])
    }

    private static func utf16Suffix(of text: String, from offset: Int) -> String {
        let idx = safeUtf16Index(in: text, utf16Offset: offset)
        return String(text[idx...])
    }

    private static func utf16Slice(_ text: String, from start: Int, to end: Int) -> String {
        let sIdx = safeUtf16Index(in: text, utf16Offset: start)
        let eIdx = safeUtf16Index(in: text, utf16Offset: max(start, end))
        return String(text[sIdx..<eIdx])
    }
}
