import Foundation

// MARK: - Stage-Level Model-Space Cross-Block Selection & Find Index (`apple-native-client-rfc.md` §5.2)

/// Represents a single selectable text or code block inside `OrbitStageDocumentView`.
public struct OrbitStageSelectableBlock: Equatable, Sendable {
    public let blockKey: String
    public let plainText: String
    public let markdownText: String
    public let utf16Length: Int
    /// Monotonic global UTF-16 start offset across the entire virtualized document (including 1-char newline separators).
    public let globalUtf16Start: Int

    public init(
        blockKey: String,
        plainText: String,
        markdownText: String,
        globalUtf16Start: Int
    ) {
        self.blockKey = blockKey
        self.plainText = plainText
        self.markdownText = markdownText
        self.utf16Length = (plainText as NSString).length
        self.globalUtf16Start = globalUtf16Start
    }

    public var globalUtf16End: Int {
        globalUtf16Start + utf16Length
    }
}

/// Endpoint in model coordinates `(blockKey, utf16Offset)` — immune to row recycling & scroll virtualization.
public struct OrbitStageSelectionPoint: Equatable, Hashable, Sendable {
    public let blockKey: String
    public let utf16Offset: Int

    public init(blockKey: String, utf16Offset: Int) {
        self.blockKey = blockKey
        self.utf16Offset = max(0, utf16Offset)
    }
}

public struct OrbitStageSelectionRange: Equatable, Hashable, Sendable {
    public let anchor: OrbitStageSelectionPoint
    public let focus: OrbitStageSelectionPoint

    public init(anchor: OrbitStageSelectionPoint, focus: OrbitStageSelectionPoint) {
        self.anchor = anchor
        self.focus = focus
    }

    public var isCollapsed: Bool {
        anchor == focus
    }
}

/// Pure, O(log N)-indexed cross-block selection & search engine backing `OrbitStageDocumentView`
/// and `NSTextFinderClient`.
public final class OrbitStageSelectionController {
    public private(set) var blocks: [OrbitStageSelectableBlock] = []
    private var blockIndexByKey: [String: Int] = [:]
    public private(set) var totalGlobalUtf16Length: Int = 0

    public var selection: OrbitStageSelectionRange?

    public init() {}

    /// Rebuilds the block index while preserving any active selection whose endpoints still exist.
    public func updateBlocks(_ entries: [(blockKey: String, plainText: String, markdownText: String)]) {
        var nextBlocks: [OrbitStageSelectableBlock] = []
        nextBlocks.reserveCapacity(entries.count)
        var nextIndex: [String: Int] = [:]
        nextIndex.reserveCapacity(entries.count)

        var cursor = 0
        for (idx, entry) in entries.enumerated() {
            let block = OrbitStageSelectableBlock(
                blockKey: entry.blockKey,
                plainText: entry.plainText,
                markdownText: entry.markdownText,
                globalUtf16Start: cursor
            )
            nextBlocks.append(block)
            nextIndex[entry.blockKey] = idx
            cursor = block.globalUtf16End + 1 // +1 virtual '\n' separator between blocks
        }

        self.blocks = nextBlocks
        self.blockIndexByKey = nextIndex
        self.totalGlobalUtf16Length = max(0, cursor - (entries.isEmpty ? 0 : 1))

        // Clamp or clear selection if endpoints disappeared after a turn reset.
        if let sel = selection {
            guard let aIdx = nextIndex[sel.anchor.blockKey],
                  let fIdx = nextIndex[sel.focus.blockKey] else {
                selection = nil
                return
            }
            let clampedAnchor = OrbitStageSelectionPoint(
                blockKey: sel.anchor.blockKey,
                utf16Offset: min(sel.anchor.utf16Offset, nextBlocks[aIdx].utf16Length)
            )
            let clampedFocus = OrbitStageSelectionPoint(
                blockKey: sel.focus.blockKey,
                utf16Offset: min(sel.focus.utf16Offset, nextBlocks[fIdx].utf16Length)
            )
            selection = OrbitStageSelectionRange(anchor: clampedAnchor, focus: clampedFocus)
        }
    }

    /// `O(1)` streaming tail fast-path: updates only the final block's text & `totalGlobalUtf16Length`
    /// without allocating or scanning `0 ..< count - 1`.
    public func updateTailBlock(blockKey: String, plainText: String, markdownText: String) {
        guard let lastIdx = blocks.indices.last, blocks[lastIdx].blockKey == blockKey else {
            return
        }
        let prevStart = blocks[lastIdx].globalUtf16Start
        let updated = OrbitStageSelectableBlock(
            blockKey: blockKey,
            plainText: plainText,
            markdownText: markdownText,
            globalUtf16Start: prevStart
        )
        blocks[lastIdx] = updated
        totalGlobalUtf16Length = updated.globalUtf16End
        if let sel = selection {
            var anchor = sel.anchor
            var focus = sel.focus
            if anchor.blockKey == blockKey && anchor.utf16Offset > updated.utf16Length {
                anchor = OrbitStageSelectionPoint(blockKey: blockKey, utf16Offset: updated.utf16Length)
            }
            if focus.blockKey == blockKey && focus.utf16Offset > updated.utf16Length {
                focus = OrbitStageSelectionPoint(blockKey: blockKey, utf16Offset: updated.utf16Length)
            }
            selection = OrbitStageSelectionRange(anchor: anchor, focus: focus)
        }
    }

    public func clearSelection() {
        selection = nil
    }

    public func selectAll() {
        guard let first = blocks.first, let last = blocks.last else {
            selection = nil
            return
        }
        selection = OrbitStageSelectionRange(
            anchor: OrbitStageSelectionPoint(blockKey: first.blockKey, utf16Offset: 0),
            focus: OrbitStageSelectionPoint(blockKey: last.blockKey, utf16Offset: last.utf16Length)
        )
    }

    public func beginSelection(at point: OrbitStageSelectionPoint) {
        selection = OrbitStageSelectionRange(anchor: point, focus: point)
    }

    public func extendSelection(to point: OrbitStageSelectionPoint) {
        guard let current = selection else {
            selection = OrbitStageSelectionRange(anchor: point, focus: point)
            return
        }
        selection = OrbitStageSelectionRange(anchor: current.anchor, focus: point)
    }

    /// Returns ordered `(startIndex, startOffset, endIndex, endOffset)` or `nil` if empty/collapsed.
    public func orderedSelectionBounds() -> (startIndex: Int, startOffset: Int, endIndex: Int, endOffset: Int)? {
        guard let sel = selection, !sel.isCollapsed,
              let aIdx = blockIndexByKey[sel.anchor.blockKey],
              let fIdx = blockIndexByKey[sel.focus.blockKey] else {
            return nil
        }
        let aOff = min(sel.anchor.utf16Offset, blocks[aIdx].utf16Length)
        let fOff = min(sel.focus.utf16Offset, blocks[fIdx].utf16Length)
        if aIdx < fIdx || (aIdx == fIdx && aOff <= fOff) {
            return (aIdx, aOff, fIdx, fOff)
        }
        return (fIdx, fOff, aIdx, aOff)
    }

    /// O(1) local UTF-16 `NSRange` selected inside `blockKey`, used during `draw(_:)` highlight rendering.
    public func selectedLocalRange(forBlockKey blockKey: String) -> NSRange? {
        guard let bounds = orderedSelectionBounds(),
              let idx = blockIndexByKey[blockKey],
              idx >= bounds.startIndex, idx <= bounds.endIndex else {
            return nil
        }
        let len = blocks[idx].utf16Length
        if bounds.startIndex == bounds.endIndex {
            let length = max(0, bounds.endOffset - bounds.startOffset)
            return length > 0 ? NSRange(location: bounds.startOffset, length: length) : nil
        }
        if idx == bounds.startIndex {
            let length = max(0, len - bounds.startOffset)
            return length > 0 ? NSRange(location: bounds.startOffset, length: length) : nil
        }
        if idx == bounds.endIndex {
            return bounds.endOffset > 0 ? NSRange(location: 0, length: bounds.endOffset) : nil
        }
        return len > 0 ? NSRange(location: 0, length: len) : nil
    }

    /// Reconstructs clean plaintext across all selected blocks (`⌘C`), snapping UTF-16 endpoints
    /// to composed character boundaries so emoji/CJK surrogate pairs are never split.
    public func selectedPlainText() -> String? {
        guard let bounds = orderedSelectionBounds() else { return nil }
        var pieces: [String] = []
        pieces.reserveCapacity(bounds.endIndex - bounds.startIndex + 1)
        for idx in bounds.startIndex...bounds.endIndex {
            let ns = blocks[idx].plainText as NSString
            let start = (idx == bounds.startIndex) ? bounds.startOffset : 0
            let end = (idx == bounds.endIndex) ? bounds.endOffset : ns.length
            let safeRange = Self.surrogateSafeRange(start: start, end: end, in: ns)
            pieces.append(ns.substring(with: safeRange))
        }
        return pieces.joined(separator: "\n\n")
    }

    /// Reconstructs canonical Markdown when full blocks are selected and crisp partial text on boundary blocks.
    public func selectedMarkdownText() -> String? {
        guard let bounds = orderedSelectionBounds() else { return nil }
        var pieces: [String] = []
        pieces.reserveCapacity(bounds.endIndex - bounds.startIndex + 1)
        for idx in bounds.startIndex...bounds.endIndex {
            let block = blocks[idx]
            let isFullBlock = (idx > bounds.startIndex && idx < bounds.endIndex)
                || (idx == bounds.startIndex && bounds.startOffset == 0 && (idx < bounds.endIndex || bounds.endOffset >= block.utf16Length))
                || (idx == bounds.endIndex && bounds.endOffset >= block.utf16Length && idx > bounds.startIndex)
            if isFullBlock {
                pieces.append(block.markdownText)
            } else {
                let ns = block.plainText as NSString
                let start = (idx == bounds.startIndex) ? bounds.startOffset : 0
                let end = (idx == bounds.endIndex) ? bounds.endOffset : ns.length
                let safeRange = Self.surrogateSafeRange(start: start, end: end, in: ns)
                pieces.append(ns.substring(with: safeRange))
            }
        }
        return pieces.joined(separator: "\n\n")
    }

    public static func surrogateSafeRange(start: Int, end: Int, in ns: NSString) -> NSRange {
        let len = ns.length
        guard len > 0 else { return NSRange(location: 0, length: 0) }
        let clampedStart = min(max(0, start), len)
        let clampedEnd = min(max(clampedStart, end), len)
        guard clampedEnd > clampedStart else { return NSRange(location: clampedStart, length: 0) }

        var safeStart = clampedStart
        if safeStart < len {
            let seq = ns.rangeOfComposedCharacterSequence(at: safeStart)
            if safeStart > seq.location {
                safeStart = seq.location
            }
        }
        var safeEnd = clampedEnd
        if safeEnd < len {
            let seq = ns.rangeOfComposedCharacterSequence(at: safeEnd)
            if safeEnd > seq.location {
                safeEnd = NSMaxRange(seq)
            }
        }
        safeEnd = min(len, max(safeStart, safeEnd))
        return NSRange(location: safeStart, length: safeEnd - safeStart)
    }

    // MARK: - O(log N) Global UTF-16 Mapping for `NSTextFinderClient`

    /// Binary search mapping a global UTF-16 character index to `(blockIndex, localUtf16Offset)`.
    public func blockPosition(forGlobalUtf16Index index: Int) -> (blockIndex: Int, localOffset: Int)? {
        guard !blocks.isEmpty, index >= 0, index <= totalGlobalUtf16Length else { return nil }
        var lo = 0
        var hi = blocks.count - 1
        while lo <= hi {
            let mid = (lo + hi) >> 1
            let block = blocks[mid]
            if index < block.globalUtf16Start {
                hi = mid - 1
            } else if index > block.globalUtf16End {
                lo = mid + 1
            } else {
                return (mid, min(index - block.globalUtf16Start, block.utf16Length))
            }
        }
        let clamped = min(max(0, lo), blocks.count - 1)
        return (clamped, 0)
    }

    /// Returns the string slice & effective global range for `NSTextFinderClient.string(at:effectiveRange:endsWithSearchBoundary:)`.
    public func finderChunk(at globalIndex: Int) -> (string: String, effectiveRange: NSRange, endsWithBoundary: Bool)? {
        guard !blocks.isEmpty, globalIndex >= 0, globalIndex < totalGlobalUtf16Length else {
            return nil
        }
        guard let pos = blockPosition(forGlobalUtf16Index: globalIndex) else {
            return nil
        }
        let block = blocks[pos.blockIndex]
        if globalIndex == block.globalUtf16End && pos.blockIndex < blocks.count - 1 {
            return ("\n", NSRange(location: block.globalUtf16End, length: 1), true)
        }
        return (
            block.plainText,
            NSRange(location: block.globalUtf16Start, length: block.utf16Length),
            true
        )
    }

    /// Converts a global `NSRange` (e.g. from `NSTextFinder`) into model-space `OrbitStageSelectionRange`.
    public func selectGlobalRange(_ range: NSRange) {
        guard range.length > 0,
              let startPos = blockPosition(forGlobalUtf16Index: range.location),
              let endPos = blockPosition(forGlobalUtf16Index: max(range.location, NSMaxRange(range) - 1)) else {
            return
        }
        let endOffset = min(endPos.localOffset + 1, blocks[endPos.blockIndex].utf16Length)
        selection = OrbitStageSelectionRange(
            anchor: OrbitStageSelectionPoint(blockKey: blocks[startPos.blockIndex].blockKey, utf16Offset: startPos.localOffset),
            focus: OrbitStageSelectionPoint(blockKey: blocks[endPos.blockIndex].blockKey, utf16Offset: endOffset)
        )
    }

    public func globalSelectionRange() -> NSRange? {
        guard let bounds = orderedSelectionBounds() else { return nil }
        let startGlobal = blocks[bounds.startIndex].globalUtf16Start + bounds.startOffset
        let endGlobal = blocks[bounds.endIndex].globalUtf16Start + bounds.endOffset
        guard endGlobal > startGlobal else { return nil }
        return NSRange(location: startGlobal, length: endGlobal - startGlobal)
    }

    /// Fast in-memory match scan for custom Find Bar / benchmark assertions.
    public func findAllMatches(for query: String, caseInsensitive: Bool = true) -> [NSRange] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let options: NSString.CompareOptions = caseInsensitive ? [.caseInsensitive] : []
        var matches: [NSRange] = []
        for block in blocks {
            let ns = block.plainText as NSString
            var searchStart = 0
            while searchStart < ns.length {
                let found = ns.range(
                    of: trimmed,
                    options: options,
                    range: NSRange(location: searchStart, length: ns.length - searchStart)
                )
                if found.location == NSNotFound || found.length == 0 {
                    break
                }
                matches.append(NSRange(location: block.globalUtf16Start + found.location, length: found.length))
                searchStart = NSMaxRange(found)
            }
        }
        return matches
    }
}
