import AppKit
import Foundation
import SwiftUI

// MARK: - Side-by-Side Diff Pairing Engine (Pure Logic, Unit Tested by `OrbitMacTests`)

public struct OrbitSideBySideDiffRow: Identifiable, Equatable, Sendable {
    public let id: Int
    public let isHunkHeader: Bool
    public let headerText: String?
    public let leftLine: FfiDiffLine?
    public let rightLine: FfiDiffLine?
    public let sourceLineIndex: Int
    public let leftSourceIndex: Int?
    public let rightSourceIndex: Int?

    public init(
        id: Int,
        isHunkHeader: Bool = false,
        headerText: String? = nil,
        leftLine: FfiDiffLine? = nil,
        rightLine: FfiDiffLine? = nil,
        sourceLineIndex: Int = -1,
        leftSourceIndex: Int? = nil,
        rightSourceIndex: Int? = nil
    ) {
        self.id = id
        self.isHunkHeader = isHunkHeader
        self.headerText = headerText
        self.leftLine = leftLine
        self.rightLine = rightLine
        self.sourceLineIndex = sourceLineIndex
        self.leftSourceIndex = leftSourceIndex
        self.rightSourceIndex = rightSourceIndex
    }
}

public enum OrbitSideBySideDiffBuilder {
    /// Pairs consecutive `.removed` and `.added` lines into aligned left/right columns while
    /// preserving `.hunkHeader`, `.meta`, and `.context` lines deterministically with exact
    /// source line indices.
    public static func buildRows(from lines: [FfiDiffLine]) -> [OrbitSideBySideDiffRow] {
        var rows: [OrbitSideBySideDiffRow] = []
        rows.reserveCapacity(lines.count)
        var i = 0
        var rowId = 0

        while i < lines.count {
            let line = lines[i]
            switch line.kind {
            case .meta, .hunkHeader:
                rows.append(
                    OrbitSideBySideDiffRow(
                        id: rowId,
                        isHunkHeader: true,
                        headerText: line.content,
                        sourceLineIndex: i,
                        leftSourceIndex: nil,
                        rightSourceIndex: nil
                    )
                )
                rowId += 1
                i += 1

            case .context:
                rows.append(
                    OrbitSideBySideDiffRow(
                        id: rowId,
                        leftLine: line,
                        rightLine: line,
                        sourceLineIndex: i,
                        leftSourceIndex: i,
                        rightSourceIndex: i
                    )
                )
                rowId += 1
                i += 1

            case .removed, .added:
                var removedBlock: [(index: Int, line: FfiDiffLine)] = []
                var addedBlock: [(index: Int, line: FfiDiffLine)] = []
                while i < lines.count && lines[i].kind == .removed {
                    removedBlock.append((i, lines[i]))
                    i += 1
                }
                while i < lines.count && lines[i].kind == .added {
                    addedBlock.append((i, lines[i]))
                    i += 1
                }
                let pairCount = max(removedBlock.count, addedBlock.count)
                for p in 0..<pairCount {
                    let leftEntry = p < removedBlock.count ? removedBlock[p] : nil
                    let rightEntry = p < addedBlock.count ? addedBlock[p] : nil
                    rows.append(
                        OrbitSideBySideDiffRow(
                            id: rowId,
                            leftLine: leftEntry?.line,
                            rightLine: rightEntry?.line,
                            sourceLineIndex: leftEntry?.index ?? rightEntry?.index ?? -1,
                            leftSourceIndex: leftEntry?.index,
                            rightSourceIndex: rightEntry?.index
                        )
                    )
                    rowId += 1
                }
            }
        }
        return rows
    }
}

// MARK: - Pure Intraline Word-Diff Engine (M4.3, Unit Testable)

public struct OrbitDiffIntralineSpan: Equatable, Hashable, Sendable {
    /// Character offset range `[start, end)` within a line's Swift `Character` sequence.
    public let start: Int
    public let end: Int

    public init(start: Int, end: Int) {
        self.start = start
        self.end = end
    }

    public var isEmpty: Bool { end <= start }
}

public struct OrbitDiffIntralinePairResult: Equatable, Hashable, Sendable {
    public let removedSpans: [OrbitDiffIntralineSpan]
    public let addedSpans: [OrbitDiffIntralineSpan]

    public init(
        removedSpans: [OrbitDiffIntralineSpan],
        addedSpans: [OrbitDiffIntralineSpan]
    ) {
        self.removedSpans = removedSpans
        self.addedSpans = addedSpans
    }
}

public enum OrbitDiffIntralineLogic {
    private static let maxDetailedLineChars = 1_500
    private static let maxTokenMatrixCells = 4_096

    private struct DiffToken {
        let text: String
        let start: Int
        let end: Int
    }

    /// Computes precise changed character spans between a paired removed line and added line
    /// using common prefix/suffix trimming followed by token-level LCS diffing inside the
    /// changed window.
    public static func computeChangedSpans(
        oldLine: String,
        newLine: String
    ) -> OrbitDiffIntralinePairResult {
        if oldLine == newLine {
            return OrbitDiffIntralinePairResult(removedSpans: [], addedSpans: [])
        }
        let oldChars = Array(oldLine)
        let newChars = Array(newLine)
        if oldChars.isEmpty {
            return OrbitDiffIntralinePairResult(
                removedSpans: [],
                addedSpans: [OrbitDiffIntralineSpan(start: 0, end: newChars.count)]
            )
        }
        if newChars.isEmpty {
            return OrbitDiffIntralinePairResult(
                removedSpans: [OrbitDiffIntralineSpan(start: 0, end: oldChars.count)],
                addedSpans: []
            )
        }

        // Step 1: Trim shared prefix and suffix in O(N).
        let minLen = min(oldChars.count, newChars.count)
        var prefixLen = 0
        while prefixLen < minLen && oldChars[prefixLen] == newChars[prefixLen] {
            prefixLen += 1
        }
        var suffixLen = 0
        while suffixLen < (minLen - prefixLen)
            && oldChars[oldChars.count - 1 - suffixLen] == newChars[newChars.count - 1 - suffixLen]
        {
            suffixLen += 1
        }

        let oldMidStart = prefixLen
        let oldMidEnd = oldChars.count - suffixLen
        let newMidStart = prefixLen
        let newMidEnd = newChars.count - suffixLen

        if oldMidStart >= oldMidEnd {
            let added = newMidEnd > newMidStart ? [OrbitDiffIntralineSpan(start: newMidStart, end: newMidEnd)] : []
            return OrbitDiffIntralinePairResult(removedSpans: [], addedSpans: added)
        }
        if newMidStart >= newMidEnd {
            let removed = oldMidEnd > oldMidStart ? [OrbitDiffIntralineSpan(start: oldMidStart, end: oldMidEnd)] : []
            return OrbitDiffIntralinePairResult(removedSpans: removed, addedSpans: [])
        }

        // Fast fallback for huge/minified lines.
        if (oldMidEnd - oldMidStart) > maxDetailedLineChars || (newMidEnd - newMidStart) > maxDetailedLineChars {
            return OrbitDiffIntralinePairResult(
                removedSpans: [OrbitDiffIntralineSpan(start: oldMidStart, end: oldMidEnd)],
                addedSpans: [OrbitDiffIntralineSpan(start: newMidStart, end: newMidEnd)]
            )
        }

        // Step 2: Token-level LCS within the changed middle window.
        let oldTokens = tokenize(oldChars, from: oldMidStart, to: oldMidEnd)
        let newTokens = tokenize(newChars, from: newMidStart, to: newMidEnd)

        if oldTokens.count <= 1 || newTokens.count <= 1 || (oldTokens.count * newTokens.count > maxTokenMatrixCells) {
            return OrbitDiffIntralinePairResult(
                removedSpans: [OrbitDiffIntralineSpan(start: oldMidStart, end: oldMidEnd)],
                addedSpans: [OrbitDiffIntralineSpan(start: newMidStart, end: newMidEnd)]
            )
        }

        let m = oldTokens.count
        let n = newTokens.count
        var dp = Array(repeating: Array(repeating: 0, count: n + 1), count: m + 1)
        for i in stride(from: m - 1, through: 0, by: -1) {
            for j in stride(from: n - 1, through: 0, by: -1) {
                if oldTokens[i].text == newTokens[j].text {
                    dp[i][j] = dp[i + 1][j + 1] + 1
                } else {
                    dp[i][j] = max(dp[i + 1][j], dp[i][j + 1])
                }
            }
        }

        var oldMatched = Array(repeating: false, count: m)
        var newMatched = Array(repeating: false, count: n)
        var i = 0
        var j = 0
        while i < m && j < n {
            if oldTokens[i].text == newTokens[j].text {
                oldMatched[i] = true
                newMatched[j] = true
                i += 1
                j += 1
            } else if dp[i + 1][j] >= dp[i][j + 1] {
                i += 1
            } else {
                j += 1
            }
        }

        let removedSpans = mergeChangedTokens(tokens: oldTokens, matched: oldMatched)
        let addedSpans = mergeChangedTokens(tokens: newTokens, matched: newMatched)
        return OrbitDiffIntralinePairResult(removedSpans: removedSpans, addedSpans: addedSpans)
    }

    /// Converts UTF-8 byte-offset `FfiInlineDiffSpan` ranges (produced by Rust `orbit-client-core`)
    /// into safe Swift `Character` index spans without splitting Unicode scalars or graphemes.
    public static func convertUtf8Spans(
        _ utf8Spans: [FfiInlineDiffSpan],
        in content: String
    ) -> [OrbitDiffIntralineSpan] {
        guard !utf8Spans.isEmpty, !content.isEmpty else { return [] }
        let utf8View = content.utf8
        let totalBytes = utf8View.count

        // Map UTF-8 byte offset -> Character index cleanly in one O(N) pass.
        var byteToChar: [Int: Int] = [:]
        byteToChar.reserveCapacity(content.count + 1)
        var charIdx = 0
        var idx = content.startIndex
        while idx < content.endIndex {
            let byteOffset = utf8View.distance(from: utf8View.startIndex, to: idx.samePosition(in: utf8View) ?? utf8View.endIndex)
            byteToChar[byteOffset] = charIdx
            idx = content.index(after: idx)
            charIdx += 1
        }
        byteToChar[totalBytes] = charIdx

        var out: [OrbitDiffIntralineSpan] = []
        out.reserveCapacity(utf8Spans.count)
        for span in utf8Spans {
            let loByte = min(max(0, Int(span.start)), totalBytes)
            let hiByte = min(max(loByte, Int(span.end)), totalBytes)
            guard hiByte > loByte else { continue }
            let loChar = resolveCharIndex(forByteOffset: loByte, in: content, cache: byteToChar, totalChars: charIdx)
            let hiChar = resolveCharIndex(forByteOffset: hiByte, in: content, cache: byteToChar, totalChars: charIdx)
            if hiChar > loChar {
                out.append(OrbitDiffIntralineSpan(start: loChar, end: hiChar))
            }
        }
        return normalizeSpans(out)
    }

    /// Pairs consecutive `.removed` and `.added` lines in a diff file and returns a map of
    /// `lineIndex -> [OrbitDiffIntralineSpan]`, preferring pre-computed FFI spans when available
    /// and falling back to `computeChangedSpans(oldLine:newLine:)`.
    public static func pairIntralineSpans(for lines: [FfiDiffLine]) -> [Int: [OrbitDiffIntralineSpan]] {
        var result: [Int: [OrbitDiffIntralineSpan]] = [:]
        var i = 0
        while i < lines.count {
            let kind = lines[i].kind
            if kind != .removed && kind != .added {
                i += 1
                continue
            }
            let remStart = i
            while i < lines.count && lines[i].kind == .removed {
                i += 1
            }
            let remEnd = i
            let addStart = i
            while i < lines.count && lines[i].kind == .added {
                i += 1
            }
            let addEnd = i

            let pairCount = min(remEnd - remStart, addEnd - addStart)
            for k in 0..<pairCount {
                let remIdx = remStart + k
                let addIdx = addStart + k
                let oldLine = lines[remIdx]
                let newLine = lines[addIdx]

                if !oldLine.inlineChanges.isEmpty || !newLine.inlineChanges.isEmpty {
                    let oldConverted = convertUtf8Spans(oldLine.inlineChanges, in: oldLine.content)
                    let newConverted = convertUtf8Spans(newLine.inlineChanges, in: newLine.content)
                    if !oldConverted.isEmpty { result[remIdx] = oldConverted }
                    if !newConverted.isEmpty { result[addIdx] = newConverted }
                } else {
                    let computed = computeChangedSpans(oldLine: oldLine.content, newLine: newLine.content)
                    if !computed.removedSpans.isEmpty { result[remIdx] = computed.removedSpans }
                    if !computed.addedSpans.isEmpty { result[addIdx] = computed.addedSpans }
                }
            }
        }
        return result
    }

    private static func resolveCharIndex(
        forByteOffset targetByte: Int,
        in content: String,
        cache: [Int: Int],
        totalChars: Int
    ) -> Int {
        if let exact = cache[targetByte] { return exact }
        let utf8 = content.utf8
        guard let utf8Idx = utf8.index(utf8.startIndex, offsetBy: targetByte, limitedBy: utf8.endIndex) else {
            return totalChars
        }
        var probe = utf8Idx
        while probe > utf8.startIndex {
            if let strIdx = probe.samePosition(in: content) {
                return content.distance(from: content.startIndex, to: strIdx)
            }
            probe = utf8.index(before: probe)
        }
        return 0
    }

    private static func tokenize(_ chars: [Character], from start: Int, to end: Int) -> [DiffToken] {
        var tokens: [DiffToken] = []
        var idx = start
        while idx < end {
            let c = chars[idx]
            let tokStart = idx
            if c.isLetter || c.isNumber || c == "_" {
                idx += 1
                while idx < end && (chars[idx].isLetter || chars[idx].isNumber || chars[idx] == "_") {
                    idx += 1
                }
            } else if c.isWhitespace {
                idx += 1
                while idx < end && chars[idx].isWhitespace {
                    idx += 1
                }
            } else {
                idx += 1
            }
            tokens.append(DiffToken(text: String(chars[tokStart..<idx]), start: tokStart, end: idx))
        }
        return tokens
    }

    private static func mergeChangedTokens(tokens: [DiffToken], matched: [Bool]) -> [OrbitDiffIntralineSpan] {
        var spans: [OrbitDiffIntralineSpan] = []
        for idx in tokens.indices where !matched[idx] {
            let tok = tokens[idx]
            if let last = spans.last, last.end == tok.start {
                spans[spans.count - 1] = OrbitDiffIntralineSpan(start: last.start, end: tok.end)
            } else {
                spans.append(OrbitDiffIntralineSpan(start: tok.start, end: tok.end))
            }
        }
        return spans
    }

    private static func normalizeSpans(_ spans: [OrbitDiffIntralineSpan]) -> [OrbitDiffIntralineSpan] {
        let sorted = spans.filter { !$0.isEmpty }.sorted { $0.start < $1.start }
        var merged: [OrbitDiffIntralineSpan] = []
        for span in sorted {
            if let last = merged.last, span.start <= last.end {
                merged[merged.count - 1] = OrbitDiffIntralineSpan(start: last.start, end: max(last.end, span.end))
            } else {
                merged.append(span)
            }
        }
        return merged
    }
}

// MARK: - Lightweight Monochrome-Compatible Syntax Lexer (M4.3)

public enum OrbitDiffSyntaxTokenKind: Equatable, Hashable, Sendable {
    case plain
    case keyword
    case typeName
    case string
    case number
    case comment
    case attribute
}

public struct OrbitDiffSyntaxSpan: Equatable, Hashable, Sendable {
    public let start: Int
    public let end: Int
    public let kind: OrbitDiffSyntaxTokenKind

    public init(start: Int, end: Int, kind: OrbitDiffSyntaxTokenKind) {
        self.start = start
        self.end = end
        self.kind = kind
    }
}

public enum OrbitDiffLightweightSyntaxLexer {
    private static let maxTokenizedChars = 1_500
    private static let keywords: Set<String> = [
        "func", "fn", "def", "class", "struct", "enum", "protocol", "trait", "impl",
        "interface", "type", "let", "var", "const", "mut", "static", "public", "private",
        "internal", "fileprivate", "open", "pub", "export", "import", "from", "use", "mod",
        "return", "if", "else", "elif", "switch", "match", "case", "default", "for", "while",
        "loop", "in", "break", "continue", "guard", "defer", "async", "await", "try", "catch",
        "throw", "throws", "rethrows", "do", "where", "as", "is", "new", "true", "false",
        "nil", "null", "none", "None", "True", "False", "self", "Self", "super", "this",
        "package", "go", "chan", "select", "range", "unsafe", "final", "override", "init",
        "deinit", "extension", "associatedtype", "typealias", "some", "any", "inout", "ref",
        "move", "extern", "crate", "yield", "lambda", "with", "pass", "raise", "finally",
    ]

    /// Fast single-pass monochrome-respecting syntax tokenizer for diff lines when pre-tokenized
    /// FFI spans are not present.
    public static func tokenize(line: String, fileExtension: String) -> [OrbitDiffSyntaxSpan] {
        guard !line.isEmpty else { return [] }
        let chars = Array(line)
        guard chars.count <= maxTokenizedChars else { return [] }

        let ext = fileExtension.lowercased()
        let hashComments = ext == "py" || ext == "sh" || ext == "zsh" || ext == "bash"
            || ext == "yaml" || ext == "yml" || ext == "toml" || ext == "rb"
        let dashComments = ext == "sql" || ext == "lua" || ext == "hs"

        var spans: [OrbitDiffSyntaxSpan] = []
        var i = 0
        let count = chars.count

        while i < count {
            let c = chars[i]

            // Line comments: //, #, --
            if c == "/" && i + 1 < count && chars[i + 1] == "/" {
                spans.append(OrbitDiffSyntaxSpan(start: i, end: count, kind: .comment))
                break
            }
            if c == "#" && hashComments {
                spans.append(OrbitDiffSyntaxSpan(start: i, end: count, kind: .comment))
                break
            }
            if c == "-" && dashComments && i + 1 < count && chars[i + 1] == "-" {
                spans.append(OrbitDiffSyntaxSpan(start: i, end: count, kind: .comment))
                break
            }
            // Inline block comment /* ... */
            if c == "/" && i + 1 < count && chars[i + 1] == "*" {
                let start = i
                i += 2
                while i + 1 < count && !(chars[i] == "*" && chars[i + 1] == "/") {
                    i += 1
                }
                i = (i + 1 < count) ? (i + 2) : count
                spans.append(OrbitDiffSyntaxSpan(start: start, end: i, kind: .comment))
                continue
            }

            // String literals ("...", '...', `...`)
            if c == "\"" || c == "'" || c == "`" {
                let quote = c
                let start = i
                i += 1
                while i < count {
                    if chars[i] == "\\" && i + 1 < count {
                        i += 2
                        continue
                    }
                    if chars[i] == quote {
                        i += 1
                        break
                    }
                    i += 1
                }
                spans.append(OrbitDiffSyntaxSpan(start: start, end: i, kind: .string))
                continue
            }

            // Attributes / annotations / macros (@MainActor, #available)
            if (c == "@" || c == "#") && i + 1 < count && (chars[i + 1].isLetter || chars[i + 1] == "_") {
                let start = i
                i += 1
                while i < count && (chars[i].isLetter || chars[i].isNumber || chars[i] == "_") {
                    i += 1
                }
                spans.append(OrbitDiffSyntaxSpan(start: start, end: i, kind: .attribute))
                continue
            }

            // Numeric literals
            if c.isNumber && (i == 0 || !(chars[i - 1].isLetter || chars[i - 1] == "_")) {
                let start = i
                i += 1
                while i < count && (chars[i].isNumber || chars[i] == "_" || chars[i] == "." || chars[i] == "x" || chars[i] == "X" || ("a"..."f").contains(chars[i]) || ("A"..."F").contains(chars[i])) {
                    i += 1
                }
                spans.append(OrbitDiffSyntaxSpan(start: start, end: i, kind: .number))
                continue
            }

            // Identifiers, keywords, and PascalCase type names
            if c.isLetter || c == "_" {
                let start = i
                i += 1
                while i < count && (chars[i].isLetter || chars[i].isNumber || chars[i] == "_") {
                    i += 1
                }
                let word = String(chars[start..<i])
                if keywords.contains(word) {
                    spans.append(OrbitDiffSyntaxSpan(start: start, end: i, kind: .keyword))
                } else if let first = word.first, first.isUppercase, word.count >= 2,
                          word.contains(where: { $0.isLowercase })
                {
                    spans.append(OrbitDiffSyntaxSpan(start: start, end: i, kind: .typeName))
                }
                continue
            }

            i += 1
        }
        return spans
    }
}

// MARK: - Multi-Line Range Inline Comment Logic (M4.4, Unit Testable)

public struct OrbitInlineCommentAnchor: Equatable, Hashable, Sendable {
    public let path: String
    public let side: OrbitDiffSide
    public let anchorLineIndex: Int
    public let endLineIndex: Int
    public let anchorLineNumber: Int?
    public let endLineNumber: Int?
    public let codeSnippet: String

    public init(
        path: String,
        side: OrbitDiffSide,
        anchorLineIndex: Int,
        endLineIndex: Int,
        anchorLineNumber: Int?,
        endLineNumber: Int?,
        codeSnippet: String
    ) {
        self.path = path
        self.side = side
        self.anchorLineIndex = anchorLineIndex
        self.endLineIndex = endLineIndex
        self.anchorLineNumber = anchorLineNumber
        self.endLineNumber = endLineNumber
        self.codeSnippet = codeSnippet
    }

    public var minLineIndex: Int { min(anchorLineIndex, endLineIndex) }
    public var maxLineIndex: Int { max(anchorLineIndex, endLineIndex) }

    public var startLine: Int? {
        switch (anchorLineNumber, endLineNumber) {
        case let (a?, b?): return min(a, b)
        case let (a?, nil): return a
        case let (nil, b?): return b
        case (nil, nil): return nil
        }
    }

    public var endLine: Int? {
        switch (anchorLineNumber, endLineNumber) {
        case let (a?, b?): return max(a, b)
        case let (a?, nil): return a
        case let (nil, b?): return b
        case (nil, nil): return nil
        }
    }

    public var lineCount: Int {
        if let s = startLine, let e = endLine {
            return max(1, e - s + 1)
        }
        return max(1, maxLineIndex - minLineIndex + 1)
    }

    public var isMultiLine: Bool {
        if let s = startLine, let e = endLine {
            return e > s
        }
        return maxLineIndex > minLineIndex
    }

    public func contains(path: String, side: OrbitDiffSide, lineIndex: Int) -> Bool {
        guard self.path == path, self.side == side else { return false }
        return lineIndex >= minLineIndex && lineIndex <= maxLineIndex
    }
}

public enum OrbitDiffCommentRangeLogic {
    /// Updates or starts an inline comment anchor. When `isShiftHeld` is true and an anchor
    /// already exists on the same file & side, extends the range to `min(anchor, target)...max(anchor, target)`
    /// and builds a multi-line code snippet from the matching diff lines.
    public static func selectLine(
        existing: OrbitInlineCommentAnchor?,
        filePath: String,
        lines: [FfiDiffLine],
        lineIndex: Int,
        side: OrbitDiffSide,
        lineNumber: Int?,
        isShiftHeld: Bool
    ) -> OrbitInlineCommentAnchor {
        if isShiftHeld,
           let existing,
           existing.path == filePath,
           existing.side == side
        {
            let snippet = extractSnippet(
                lines: lines,
                fromIndex: min(existing.anchorLineIndex, lineIndex),
                toIndex: max(existing.anchorLineIndex, lineIndex),
                side: side
            )
            return OrbitInlineCommentAnchor(
                path: filePath,
                side: side,
                anchorLineIndex: existing.anchorLineIndex,
                endLineIndex: lineIndex,
                anchorLineNumber: existing.anchorLineNumber,
                endLineNumber: lineNumber,
                codeSnippet: snippet
            )
        }

        let singleContent = lines.indices.contains(lineIndex) ? lines[lineIndex].content : ""
        return OrbitInlineCommentAnchor(
            path: filePath,
            side: side,
            anchorLineIndex: lineIndex,
            endLineIndex: lineIndex,
            anchorLineNumber: lineNumber,
            endLineNumber: lineNumber,
            codeSnippet: singleContent
        )
    }

    public static func extractSnippet(
        lines: [FfiDiffLine],
        fromIndex: Int,
        toIndex: Int,
        side: OrbitDiffSide,
        maxLines: Int = 60
    ) -> String {
        guard !lines.isEmpty else { return "" }
        let lo = max(0, min(fromIndex, toIndex))
        let hi = min(lines.count - 1, max(fromIndex, toIndex))
        guard lo <= hi else { return "" }
        var collected: [String] = []
        for idx in lo...hi {
            let line = lines[idx]
            switch line.kind {
            case .hunkHeader, .meta:
                continue
            case .removed:
                if side == .old { collected.append(line.content) }
            case .added:
                if side == .new { collected.append(line.content) }
            case .context:
                collected.append(line.content)
            }
            if collected.count >= maxLines { break }
        }
        return collected.joined(separator: "\n")
    }
}

// MARK: - Find-in-Diff Logic (M4.5, Unit Testable)

public struct OrbitDiffFindMatch: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let filePath: String
    public let lineIndex: Int
    public let rowAnchorId: String
    /// Character range `[start, end)` inside `FfiDiffLine.content`.
    public let start: Int
    public let end: Int

    public init(
        id: String,
        filePath: String,
        lineIndex: Int,
        rowAnchorId: String,
        start: Int,
        end: Int
    ) {
        self.id = id
        self.filePath = filePath
        self.lineIndex = lineIndex
        self.rowAnchorId = rowAnchorId
        self.start = start
        self.end = end
    }
}

public enum OrbitDiffFindLogic {
    public static func unifiedRowAnchorId(filePath: String, lineIndex: Int) -> String {
        "uni::\(filePath)::\(lineIndex)"
    }

    public static func sideBySideRowAnchorId(filePath: String, rowId: Int) -> String {
        "sbs::\(filePath)::\(rowId)"
    }

    public static func fileHeaderAnchorId(filePath: String) -> String {
        "file::\(filePath)"
    }

    /// Finds all occurrences of `query` across `files` with exact character offset ranges and
    /// scroll anchor identifiers.
    public static func findMatches(
        in files: [FfiDiffFile],
        query: String,
        caseSensitive: Bool = false,
        rowAnchorResolver: ((String, Int) -> String)? = nil
    ) -> [OrbitDiffFindMatch] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return [] }
        let needleChars = Array(caseSensitive ? needle : needle.lowercased())
        let needleCount = needleChars.count
        guard needleCount > 0 else { return [] }

        var matches: [OrbitDiffFindMatch] = []
        for file in files {
            for (lineIdx, line) in file.lines.enumerated() where line.kind != .meta {
                let haystack = caseSensitive ? line.content : line.content.lowercased()
                guard haystack.count >= needleCount else { continue }
                let hayChars = Array(haystack)
                var pos = 0
                var occurrence = 0
                while pos + needleCount <= hayChars.count {
                    var matched = true
                    for offset in 0..<needleCount {
                        if hayChars[pos + offset] != needleChars[offset] {
                            matched = false
                            break
                        }
                    }
                    if matched {
                        let anchor = rowAnchorResolver?(file.path, lineIdx)
                            ?? unifiedRowAnchorId(filePath: file.path, lineIndex: lineIdx)
                        matches.append(
                            OrbitDiffFindMatch(
                                id: "\(file.path)::\(lineIdx)::\(occurrence)",
                                filePath: file.path,
                                lineIndex: lineIdx,
                                rowAnchorId: anchor,
                                start: pos,
                                end: pos + needleCount
                            )
                        )
                        occurrence += 1
                        pos += needleCount
                    } else {
                        pos += 1
                    }
                }
            }
        }
        return matches
    }

    public static func wrappedIndex(current: Int, delta: Int, total: Int) -> Int {
        guard total > 0 else { return 0 }
        let raw = (current + delta) % total
        return raw < 0 ? (raw + total) : raw
    }

    public static func indexByFileAndLine(_ matches: [OrbitDiffFindMatch]) -> [String: [OrbitDiffFindMatch]] {
        var map: [String: [OrbitDiffFindMatch]] = [:]
        map.reserveCapacity(matches.count)
        for match in matches {
            let key = "\(match.filePath)::\(match.lineIndex)"
            map[key, default: []].append(match)
        }
        return map
    }
}

// MARK: - Hidden Context Gaps Between Hunks Logic (M4.5, Unit Testable)

public struct OrbitDiffContextGap: Equatable, Hashable, Sendable {
    public let hunkIndex: Int
    public let headerLineIndex: Int
    public let isLeadingGap: Bool
    public let oldStart: Int
    public let newStart: Int
    public let totalHiddenLines: Int

    public init(
        hunkIndex: Int,
        headerLineIndex: Int,
        isLeadingGap: Bool,
        oldStart: Int,
        newStart: Int,
        totalHiddenLines: Int
    ) {
        self.hunkIndex = hunkIndex
        self.headerLineIndex = headerLineIndex
        self.isLeadingGap = isLeadingGap
        self.oldStart = oldStart
        self.newStart = newStart
        self.totalHiddenLines = totalHiddenLines
    }
}

public enum OrbitDiffContextGapLogic {
    /// Computes hidden context gaps preceding each hunk (both leading gap before hunk 0 and
    /// inter-hunk gaps between consecutive hunks), keyed by `hunk.headerLineIndex`.
    public static func computeGaps(for hunks: [OrbitDiffHunk]) -> [Int: OrbitDiffContextGap] {
        guard !hunks.isEmpty else { return [:] }
        let sorted = hunks.sorted { $0.headerLineIndex < $1.headerLineIndex }
        var gaps: [Int: OrbitDiffContextGap] = [:]

        for idx in sorted.indices {
            let cur = sorted[idx]
            if cur.isNewFile || cur.isDeletedFile { continue }
            if idx == 0 {
                let hidden = cur.newStart - 1
                if hidden > 0 {
                    gaps[cur.headerLineIndex] = OrbitDiffContextGap(
                        hunkIndex: cur.hunkIndex,
                        headerLineIndex: cur.headerLineIndex,
                        isLeadingGap: true,
                        oldStart: 1,
                        newStart: 1,
                        totalHiddenLines: hidden
                    )
                }
            } else {
                let prev = sorted[idx - 1]
                let prevNewEnd = prev.lines.last(where: { $0.newLine != nil })?.newLine
                    ?? (prev.newStart + max(0, prev.newCount - 1))
                let prevOldEnd = prev.lines.last(where: { $0.oldLine != nil })?.oldLine
                    ?? (prev.oldStart + max(0, prev.oldCount - 1))
                let gapNewStart = prevNewEnd + 1
                let gapOldStart = prevOldEnd + 1
                let hidden = cur.newStart - gapNewStart
                if hidden > 0 {
                    gaps[cur.headerLineIndex] = OrbitDiffContextGap(
                        hunkIndex: cur.hunkIndex,
                        headerLineIndex: cur.headerLineIndex,
                        isLeadingGap: false,
                        oldStart: max(1, gapOldStart),
                        newStart: max(1, gapNewStart),
                        totalHiddenLines: hidden
                    )
                }
            }
        }
        return gaps
    }

    /// Splits raw workspace file text into 1-based lines cleanly (normalizing CRLF and dropping
    /// a single trailing newline sentinel).
    public static func splitWorkspaceFileLines(_ text: String) -> [String] {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        var lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.last == "" && normalized.hasSuffix("\n") {
            lines.removeLast()
        }
        return lines
    }

    /// Slices the revealed portion of `gap` from `fullFileLines` as `.context` `FfiDiffLine` items.
    /// For a leading gap (above hunk 0), reveals the lines immediately preceding hunk 0;
    /// for inter-hunk gaps, reveals downward from the previous hunk.
    public static func sliceRevealedLines(
        gap: OrbitDiffContextGap,
        revealedCount: Int,
        fullFileLines: [String]
    ) -> [FfiDiffLine] {
        let clampedReveal = min(max(0, revealedCount), gap.totalHiddenLines)
        guard clampedReveal > 0, !fullFileLines.isEmpty else { return [] }

        let startOffset = gap.isLeadingGap ? (gap.totalHiddenLines - clampedReveal) : 0
        var out: [FfiDiffLine] = []
        out.reserveCapacity(clampedReveal)
        for i in 0..<clampedReveal {
            let offset = startOffset + i
            let newLineNum = gap.newStart + offset
            let oldLineNum = gap.oldStart + offset
            let zeroBased = newLineNum - 1
            guard fullFileLines.indices.contains(zeroBased) else { continue }
            out.append(
                FfiDiffLine(
                    kind: .context,
                    oldLine: UInt32(max(1, oldLineNum)),
                    newLine: UInt32(max(1, newLineNum)),
                    content: fullFileLines[zeroBased]
                )
            )
        }
        return out
    }
}

// MARK: - O(1) Inline Comment & Patrol Finding Indexers (M4.6 & M4.8, Unit Testable)

public enum OrbitDiffInlineIndexing {
    public static func normalizedRelPath(_ raw: String) -> String {
        var normalized = OrbitPathLogic.normalizePath(raw)
        while normalized.hasPrefix("./") {
            normalized = String(normalized.dropFirst(2))
        }
        return normalized
    }

    public static func commentLineKey(path: String, side: OrbitDiffSide, lineNumber: Int) -> String {
        "\(normalizedRelPath(path))::\(side.rawValue)::\(lineNumber)"
    }

    /// Pre-indexes inline review comments in O(M) so every diff row lookup is O(1).
    /// Multi-line comments anchor beneath their ending line (`endLine ?? lineNumber ?? startLine`).
    public static func indexComments(_ comments: [OrbitReviewCommentDraft]) -> [String: [OrbitReviewCommentDraft]] {
        var map: [String: [OrbitReviewCommentDraft]] = [:]
        map.reserveCapacity(comments.count)
        for comment in comments {
            guard let anchorLine = comment.endLine ?? comment.lineNumber ?? comment.startLine else { continue }
            let key = commentLineKey(path: comment.path, side: comment.side, lineNumber: anchorLine)
            map[key, default: []].append(comment)
        }
        return map
    }

    public static func patrolLineKey(path: String, line: Int) -> String {
        "\(normalizedRelPath(path))::\(max(1, line))"
    }

    /// Pre-indexes Patrol findings by canonical `filePath::line` in O(F) for O(1) lookup.
    public static func indexPatrolFindings(_ findings: [OrbitPatrolFinding]) -> [String: [OrbitPatrolFinding]] {
        var map: [String: [OrbitPatrolFinding]] = [:]
        map.reserveCapacity(findings.count)
        for finding in findings {
            let key = patrolLineKey(path: finding.filePath, line: max(1, finding.startLine))
            map[key, default: []].append(finding)
        }
        return map
    }

    /// Maps all Patrol findings for `file` onto exact diff line indices in O(lines + findings) so
    /// multi-line findings whose `startLine` precedes a hunk still surface on the first visible
    /// overlapping diff line without duplicating across side-by-side cells.
    public static func indexPatrolFindingsByLineIndex(
        _ findings: [OrbitPatrolFinding],
        for file: FfiDiffFile
    ) -> [Int: [OrbitPatrolFinding]] {
        let targetPath = normalizedRelPath(file.path)
        let relevant = findings.filter { normalizedRelPath($0.filePath) == targetPath }
        guard !relevant.isEmpty else { return [:] }

        var newLineToIdx: [Int: Int] = [:]
        var oldLineToIdx: [Int: Int] = [:]
        newLineToIdx.reserveCapacity(file.lines.count)
        for (idx, line) in file.lines.enumerated() where line.kind != .meta && line.kind != .hunkHeader {
            if let n = line.newLine {
                let ln = Int(n)
                if newLineToIdx[ln] == nil { newLineToIdx[ln] = idx }
            }
            if let o = line.oldLine {
                let ln = Int(o)
                if oldLineToIdx[ln] == nil { oldLineToIdx[ln] = idx }
            }
        }

        var byLineIdx: [Int: [OrbitPatrolFinding]] = [:]
        for finding in relevant {
            let s = max(1, finding.startLine)
            let e = max(s, finding.endLine)
            if let exact = newLineToIdx[s] {
                byLineIdx[exact, default: []].append(finding)
            } else if let overlapped = (s...e).compactMap({ newLineToIdx[$0] }).first {
                byLineIdx[overlapped, default: []].append(finding)
            } else if let oldMatch = oldLineToIdx[s] {
                byLineIdx[oldMatch, default: []].append(finding)
            }
        }
        return byLineIdx
    }
}

// MARK: - Conflict "Ask Agent" Prompt Formatter (M4.7, Unit Testable)

public enum OrbitGitConflictPromptLogic {
    public static func formatResolveConflictsPrompt(
        conflicts: [GitConflictFile],
        rebaseStatus: GitRebaseStatus?
    ) -> String {
        var lines: [String] = []
        let operationLabel: String = {
            if rebaseStatus?.inProgress == true {
                let branchPart = rebaseStatus?.headName.map { " on `\($0)`" } ?? ""
                let ontoPart = rebaseStatus?.onto.map { " onto `\($0.prefix(12))`" } ?? ""
                let stepPart: String = {
                    if let cur = rebaseStatus?.currentStep, let total = rebaseStatus?.totalSteps {
                        return " (step \(cur)/\(total))"
                    }
                    return ""
                }()
                return "rebase\(branchPart)\(ontoPart)\(stepPart)"
            }
            if rebaseStatus?.mergeInProgress == true { return "merge" }
            if rebaseStatus?.cherryPickInProgress == true { return "cherry-pick" }
            return "Git"
        }()

        let fileCount = max(conflicts.count, rebaseStatus?.conflictedFiles.count ?? 0)
        lines.append("Please resolve the \(operationLabel) conflicts across \(fileCount) file(s):")

        if let stopped = rebaseStatus?.stoppedMessage?.trimmingCharacters(in: .whitespacesAndNewlines),
           !stopped.isEmpty
        {
            lines.append("- Stopped commit: \(stopped)")
        }
        lines.append("")

        if conflicts.isEmpty {
            for path in (rebaseStatus?.conflictedFiles ?? []).prefix(20) {
                lines.append("- `\(path)`")
            }
        } else {
            for file in conflicts.prefix(12) {
                if file.isBinary {
                    lines.append("### `\(file.path)` (binary conflict)")
                    lines.append("")
                    continue
                }
                lines.append("### `\(file.path)` (\(file.totalBlocks) conflict block(s))")
                for block in file.blocks.prefix(6) {
                    lines.append("- **Conflict #\(block.index + 1) (`L\(block.startLine)-L\(block.endLine)`)**")
                    lines.append("  OURS (`\(block.oursLabel)`):")
                    lines.append("  ```")
                    lines.append(boundedSnippet(block.ours))
                    lines.append("  ```")
                    if let base = block.base, !base.isEmpty {
                        lines.append("  BASE (`\(block.baseLabel ?? "ancestor")`):")
                        lines.append("  ```")
                        lines.append(boundedSnippet(base))
                        lines.append("  ```")
                    }
                    lines.append("  THEIRS (`\(block.theirsLabel)`):")
                    lines.append("  ```")
                    lines.append(boundedSnippet(block.theirs))
                    lines.append("  ```")
                }
                if file.blocks.count > 6 {
                    lines.append("- *(+\(file.blocks.count - 6) additional conflict block(s) in this file)*")
                }
                lines.append("")
            }
        }

        lines.append(
            "Carefully reconcile both sides while preserving intended functionality, remove all conflict markers, stage the resolved files, and run relevant build/test checks to verify."
        )
        return lines.joined(separator: "\n")
    }

    private static func boundedSnippet(_ raw: String, maxLines: Int = 30) -> String {
        let split = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        if split.count <= maxLines {
            return split.joined(separator: "\n")
        }
        let head = split.prefix(maxLines).joined(separator: "\n")
        return "\(head)\n… (\(split.count - maxLines) more lines omitted)"
    }
}

// MARK: - Hunk / File Keyboard Navigation Logic (`[` / `]`, M4.8, Unit Testable)

public struct OrbitDiffJumpTarget: Equatable, Hashable, Sendable {
    public let filePath: String
    public let headerLineIndex: Int
    public let anchorId: String

    public init(filePath: String, headerLineIndex: Int, anchorId: String) {
        self.filePath = filePath
        self.headerLineIndex = headerLineIndex
        self.anchorId = anchorId
    }
}

public enum OrbitDiffNavigationLogic {
    public static func buildJumpTargets(
        files: [FfiDiffFile],
        isSplitMode: Bool,
        rowsByPath: [String: [OrbitSideBySideDiffRow]] = [:]
    ) -> [OrbitDiffJumpTarget] {
        var targets: [OrbitDiffJumpTarget] = []
        for file in files {
            var foundHunk = false
            for (idx, line) in file.lines.enumerated() where line.kind == .hunkHeader {
                foundHunk = true
                let anchor: String
                if isSplitMode,
                   let sbsRow = rowsByPath[file.path]?.first(where: { $0.isHunkHeader && $0.sourceLineIndex == idx })
                {
                    anchor = OrbitDiffFindLogic.sideBySideRowAnchorId(filePath: file.path, rowId: sbsRow.id)
                } else {
                    anchor = OrbitDiffFindLogic.unifiedRowAnchorId(filePath: file.path, lineIndex: idx)
                }
                targets.append(OrbitDiffJumpTarget(filePath: file.path, headerLineIndex: idx, anchorId: anchor))
            }
            if !foundHunk {
                targets.append(
                    OrbitDiffJumpTarget(
                        filePath: file.path,
                        headerLineIndex: 0,
                        anchorId: OrbitDiffFindLogic.fileHeaderAnchorId(filePath: file.path)
                    )
                )
            }
        }
        return targets
    }

    public static func nextTargetIndex(current: Int?, delta: Int, count: Int) -> Int? {
        guard count > 0 else { return nil }
        guard let current else {
            return delta >= 0 ? 0 : (count - 1)
        }
        let raw = (current + delta) % count
        return raw < 0 ? (raw + count) : raw
    }
}

// MARK: - Bounded LRU Diff Render Cache (Hunks, Side-by-Side, Intraline, Styled AttributedStrings, File Slices)

@MainActor
private final class OrbitReviewDiffRenderCache {
    private static let maxFileEntries = 48
    private static let maxFileTextEntries = 24
    private static let maxStyledLineEntries = 512

    private var hunksByKey: [String: [Int: OrbitDiffHunk]] = [:]
    private var hunkOrder: [String] = []
    private var hunkListByKey: [String: [OrbitDiffHunk]] = [:]
    private var gapsByKey: [String: [Int: OrbitDiffContextGap]] = [:]

    private var sideBySideByKey: [String: [OrbitSideBySideDiffRow]] = [:]
    private var sideBySideOrder: [String] = []
    private var sideBySideLineToRowIdByKey: [String: [Int: Int]] = [:]

    private var intralineByKey: [String: [Int: [OrbitDiffIntralineSpan]]] = [:]
    private var intralineOrder: [String] = []

    private var maxLineCharsByKey: [String: Int] = [:]
    private var maxLineCharsOrder: [String] = []

    private var workspaceFileLinesByKey: [String: [String]] = [:]
    private var workspaceFileLinesOrder: [String] = []

    private var attributedLineByKey: [String: AttributedString] = [:]
    private var attributedLineOrder: [String] = []

    func cachedHunks(forKey key: String) -> [Int: OrbitDiffHunk]? {
        hunksByKey[key]
    }

    func cachedHunkList(forKey key: String) -> [OrbitDiffHunk]? {
        hunkListByKey[key]
    }

    func cachedGaps(forKey key: String) -> [Int: OrbitDiffContextGap] {
        gapsByKey[key] ?? [:]
    }

    func storeHunks(_ hunks: [OrbitDiffHunk], forKey key: String) {
        var map: [Int: OrbitDiffHunk] = [:]
        map.reserveCapacity(hunks.count)
        for hunk in hunks {
            map[hunk.headerLineIndex] = hunk
        }
        hunksByKey[key] = map
        hunkListByKey[key] = hunks
        gapsByKey[key] = OrbitDiffContextGapLogic.computeGaps(for: hunks)
        touch(key, order: &hunkOrder, limit: Self.maxFileEntries) { evicted in
            self.hunksByKey.removeValue(forKey: evicted)
            self.hunkListByKey.removeValue(forKey: evicted)
            self.gapsByKey.removeValue(forKey: evicted)
        }
    }

    func cachedSideBySideRows(forKey key: String) -> [OrbitSideBySideDiffRow]? {
        sideBySideByKey[key]
    }

    func cachedSideBySideRowId(forKey key: String, sourceLineIndex: Int) -> Int? {
        sideBySideLineToRowIdByKey[key]?[sourceLineIndex]
    }

    func storeSideBySideRows(_ rows: [OrbitSideBySideDiffRow], forKey key: String) {
        sideBySideByKey[key] = rows
        var lineMap: [Int: Int] = [:]
        lineMap.reserveCapacity(rows.count * 2)
        for row in rows {
            if let lIdx = row.leftSourceIndex { lineMap[lIdx] = row.id }
            if let rIdx = row.rightSourceIndex { lineMap[rIdx] = row.id }
            if row.isHunkHeader && row.sourceLineIndex >= 0 {
                lineMap[row.sourceLineIndex] = row.id
            }
        }
        sideBySideLineToRowIdByKey[key] = lineMap
        touch(key, order: &sideBySideOrder, limit: Self.maxFileEntries) { evicted in
            self.sideBySideByKey.removeValue(forKey: evicted)
            self.sideBySideLineToRowIdByKey.removeValue(forKey: evicted)
        }
    }

    func cachedIntralineSpans(forKey key: String) -> [Int: [OrbitDiffIntralineSpan]]? {
        intralineByKey[key]
    }

    func storeIntralineSpans(_ spans: [Int: [OrbitDiffIntralineSpan]], forKey key: String) {
        intralineByKey[key] = spans
        touch(key, order: &intralineOrder, limit: Self.maxFileEntries) { evicted in
            self.intralineByKey.removeValue(forKey: evicted)
        }
    }

    func cachedMaxLineChars(forKey key: String) -> Int? {
        maxLineCharsByKey[key]
    }

    func storeMaxLineChars(_ count: Int, forKey key: String) {
        maxLineCharsByKey[key] = count
        touch(key, order: &maxLineCharsOrder, limit: Self.maxFileEntries) { evicted in
            self.maxLineCharsByKey.removeValue(forKey: evicted)
        }
    }

    func cachedWorkspaceFileLines(forKey key: String) -> [String]? {
        workspaceFileLinesByKey[key]
    }

    func storeWorkspaceFileLines(_ lines: [String], forKey key: String) {
        workspaceFileLinesByKey[key] = lines
        touch(key, order: &workspaceFileLinesOrder, limit: Self.maxFileTextEntries) { evicted in
            self.workspaceFileLinesByKey.removeValue(forKey: evicted)
        }
    }

    func styledAttributedLine(
        fileCacheKey: String,
        lineIndex: Int,
        line: FfiDiffLine,
        fileExtension: String,
        prefix: String,
        intralineSpans: [OrbitDiffIntralineSpan],
        findMatches: [OrbitDiffFindMatch],
        activeFindMatchId: String?,
        codeFontSize: CGFloat,
        palette: OrbitPalette
    ) -> AttributedString {
        // When there are active find highlights on this line, compute dynamically without polluting LRU.
        if !findMatches.isEmpty {
            return Self.buildStyledLine(
                line: line,
                fileExtension: fileExtension,
                prefix: prefix,
                intralineSpans: intralineSpans,
                findMatches: findMatches,
                activeFindMatchId: activeFindMatchId,
                codeFontSize: codeFontSize,
                palette: palette
            )
        }

        let fontInt = Int(codeFontSize.rounded())
        let cacheKey = "\(fileCacheKey)::\(lineIndex)::\(palette.isDark ? 1 : 0)::\(fontInt)::\(prefix.isEmpty ? 0 : 1)::\(intralineSpans.count)"
        if let cached = attributedLineByKey[cacheKey] {
            return cached
        }
        let built = Self.buildStyledLine(
            line: line,
            fileExtension: fileExtension,
            prefix: prefix,
            intralineSpans: intralineSpans,
            findMatches: [],
            activeFindMatchId: nil,
            codeFontSize: codeFontSize,
            palette: palette
        )
        attributedLineByKey[cacheKey] = built
        touch(cacheKey, order: &attributedLineOrder, limit: Self.maxStyledLineEntries) { evicted in
            self.attributedLineByKey.removeValue(forKey: evicted)
        }
        return built
    }

    private static func buildStyledLine(
        line: FfiDiffLine,
        fileExtension: String,
        prefix: String,
        intralineSpans: [OrbitDiffIntralineSpan],
        findMatches: [OrbitDiffFindMatch],
        activeFindMatchId: String?,
        codeFontSize: CGFloat,
        palette: OrbitPalette
    ) -> AttributedString {
        let regularFont = Font.system(size: codeFontSize, weight: .regular, design: .monospaced)
        let boldFont = Font.system(size: codeFontSize, weight: .semibold, design: .monospaced)
        let italicFont = Font.system(size: codeFontSize, weight: .regular, design: .monospaced).italic()
        let boldItalicFont = Font.system(size: codeFontSize, weight: .semibold, design: .monospaced).italic()

        var output = AttributedString()
        if !prefix.isEmpty {
            var prefixAttr = AttributedString(prefix)
            prefixAttr.swiftUI.font = regularFont
            switch line.kind {
            case .added: prefixAttr.swiftUI.foregroundColor = palette.added
            case .removed: prefixAttr.swiftUI.foregroundColor = palette.removed
            case .hunkHeader: prefixAttr.swiftUI.foregroundColor = palette.accentSky
            case .meta, .context: prefixAttr.swiftUI.foregroundColor = palette.fgFaint
            }
            output.append(prefixAttr)
        }

        let chars = Array(line.content)
        let count = chars.count
        guard count > 0 else { return output }

        // Resolve per-character style array from either FFI pre-tokenized spans or lightweight lexer.
        var fgColors = Array(repeating: defaultLineForeground(for: line.kind, palette: palette), count: count)
        var isBold = Array(repeating: false, count: count)
        var isItalic = Array(repeating: false, count: count)

        if !line.tokens.isEmpty {
            var cursor = 0
            for token in line.tokens {
                let tokLen = token.text.count
                guard tokLen > 0, cursor < count else { continue }
                let end = min(count, cursor + tokLen)
                let resolvedColor: Color
                if let hex = OrbitSyntaxHighlightRenderer.resolveTokenHex(OrbitSyntaxToken(ffi: token), palette: palette),
                   OrbitTimeLogic.parseHexColor(hex) != nil
                {
                    resolvedColor = Color(hex: hex)
                } else {
                    resolvedColor = defaultLineForeground(for: line.kind, palette: palette)
                }
                for pos in cursor..<end {
                    fgColors[pos] = resolvedColor
                    isBold[pos] = token.bold
                    isItalic[pos] = token.italic
                }
                cursor = end
            }
        } else if line.kind != .meta && line.kind != .hunkHeader {
            let syntaxSpans = OrbitDiffLightweightSyntaxLexer.tokenize(line: line.content, fileExtension: fileExtension)
            for span in syntaxSpans {
                let lo = max(0, min(span.start, count))
                let hi = max(lo, min(span.end, count))
                guard hi > lo else { continue }
                let color = syntaxColor(for: span.kind, lineKind: line.kind, palette: palette)
                let bold = span.kind == .keyword
                let italic = span.kind == .comment
                for pos in lo..<hi {
                    fgColors[pos] = color
                    isBold[pos] = bold
                    isItalic[pos] = italic
                }
            }
        }

        // Layer intraline word-diff highlight backgrounds.
        var bgColors = Array<Color?>(repeating: nil, count: count)
        if !intralineSpans.isEmpty {
            let pillBg: Color = {
                switch line.kind {
                case .added:
                    return palette.added.opacity(palette.isDark ? 0.30 : 0.22)
                case .removed:
                    return palette.removed.opacity(palette.isDark ? 0.32 : 0.22)
                default:
                    return palette.accentSky.opacity(0.18)
                }
            }()
            for span in intralineSpans {
                let lo = max(0, min(span.start, count))
                let hi = max(lo, min(span.end, count))
                guard hi > lo else { continue }
                for pos in lo..<hi {
                    bgColors[pos] = pillBg
                    isBold[pos] = true
                }
            }
        }

        // Layer Find-in-Diff highlight spans on top.
        for match in findMatches {
            let lo = max(0, min(match.start, count))
            let hi = max(lo, min(match.end, count))
            guard hi > lo else { continue }
            let isActive = match.id == activeFindMatchId
            let matchBg = palette.warning.opacity(isActive ? 0.62 : 0.32)
            for pos in lo..<hi {
                bgColors[pos] = matchBg
                fgColors[pos] = palette.fgPrimary
                if isActive { isBold[pos] = true }
            }
        }

        // Coalesce contiguous runs with identical visual styling into minimal AttributedString runs.
        var runStart = 0
        while runStart < count {
            var runEnd = runStart + 1
            let refFg = fgColors[runStart]
            let refBg = bgColors[runStart]
            let refBold = isBold[runStart]
            let refItalic = isItalic[runStart]
            while runEnd < count
                && fgColors[runEnd] == refFg
                && bgColors[runEnd] == refBg
                && isBold[runEnd] == refBold
                && isItalic[runEnd] == refItalic
            {
                runEnd += 1
            }

            var piece = AttributedString(String(chars[runStart..<runEnd]))
            piece.swiftUI.foregroundColor = refFg
            if let refBg {
                piece.swiftUI.backgroundColor = refBg
            }
            if refBold && refItalic {
                piece.swiftUI.font = boldItalicFont
            } else if refBold {
                piece.swiftUI.font = boldFont
            } else if refItalic {
                piece.swiftUI.font = italicFont
            } else {
                piece.swiftUI.font = regularFont
            }
            output.append(piece)
            runStart = runEnd
        }
        return output
    }

    private static func defaultLineForeground(for kind: FfiDiffLineKind, palette: OrbitPalette) -> Color {
        switch kind {
        case .added: return palette.fgPrimary
        case .removed: return palette.fgPrimary
        case .hunkHeader: return palette.accentSky
        case .meta: return palette.fgMuted
        case .context: return palette.fgPrimary
        }
    }

    private static func syntaxColor(
        for tokenKind: OrbitDiffSyntaxTokenKind,
        lineKind: FfiDiffLineKind,
        palette: OrbitPalette
    ) -> Color {
        switch tokenKind {
        case .plain:
            return defaultLineForeground(for: lineKind, palette: palette)
        case .keyword:
            return palette.accentViolet
        case .typeName:
            return palette.accentSky
        case .string:
            return lineKind == .removed ? palette.fgSecondary : palette.direct
        case .number:
            return palette.warning
        case .comment:
            return palette.fgFaint
        case .attribute:
            return palette.accentSky.opacity(0.85)
        }
    }

    private func touch(_ key: String, order: inout [String], limit: Int, evict: (String) -> Void) {
        if let idx = order.firstIndex(of: key) {
            order.remove(at: idx)
        }
        order.append(key)
        while order.count > limit {
            let removed = order.removeFirst()
            evict(removed)
        }
    }
}

// MARK: - Synchronized Horizontal Scroll Capture for Side-by-Side Unwrapped Mode (M4.2)

private final class OrbitHorizontalScrollCaptureNSView: NSView {
    var isCaptureEnabled: Bool = false
    var onHorizontalDelta: ((CGFloat) -> Void)?
    private var monitor: Any?

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            installMonitorIfNeeded()
        } else {
            removeMonitor()
        }
    }

    private func installMonitorIfNeeded() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self,
                      self.isCaptureEnabled,
                      let targetWindow = self.window,
                      event.window === targetWindow
                else {
                    return event
                }
                let localPoint = self.convert(event.locationInWindow, from: nil)
                guard self.bounds.contains(localPoint) else {
                    return event
                }

                let rawDx = event.hasPreciseScrollingDeltas ? event.scrollingDeltaX : (event.scrollingDeltaX * 14)
                let rawDy = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : (event.scrollingDeltaY * 14)
                let effectiveDx: CGFloat
                if event.modifierFlags.contains(.shift), abs(rawDx) < 0.5, abs(rawDy) > 0.5 {
                    effectiveDx = rawDy
                } else if abs(rawDx) > abs(rawDy), abs(rawDx) > 0.25 {
                    effectiveDx = rawDx
                } else {
                    return event
                }

                self.onHorizontalDelta?(effectiveDx)
                return nil
            }
        }
    }

    func removeMonitor() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }
}

private struct OrbitHorizontalScrollWheelCaptureView: NSViewRepresentable {
    let isEnabled: Bool
    let onHorizontalDelta: (CGFloat) -> Void

    func makeNSView(context: Context) -> OrbitHorizontalScrollCaptureNSView {
        let view = OrbitHorizontalScrollCaptureNSView()
        view.isCaptureEnabled = isEnabled
        view.onHorizontalDelta = onHorizontalDelta
        return view
    }

    func updateNSView(_ nsView: OrbitHorizontalScrollCaptureNSView, context: Context) {
        nsView.isCaptureEnabled = isEnabled
        nsView.onHorizontalDelta = onHorizontalDelta
    }

    static func dismantleNSView(_ nsView: OrbitHorizontalScrollCaptureNSView, coordinator: ()) {
        nsView.removeMonitor()
    }
}

// MARK: - Pure Review Adapters (FFI <-> OrbitWorkbenchParityLogic)

private enum OrbitReviewAdapters {
    static func toGitDiffLines(_ lines: [FfiDiffLine]) -> [OrbitGitDiffLine] {
        lines.map { line in
            let kind: OrbitGitDiffLineKind
            switch line.kind {
            case .context: kind = .context
            case .added: kind = .added
            case .removed: kind = .removed
            case .hunkHeader: kind = .hunkHeader
            case .meta: kind = .meta
            }
            return OrbitGitDiffLine(
                kind: kind,
                oldLine: line.oldLine.map(Int.init),
                newLine: line.newLine.map(Int.init),
                content: line.content
            )
        }
    }

    static func hunkTextSnippet(filePath: String, hunk: OrbitDiffHunk) -> String {
        var out: [String] = [
            "\(filePath) \(hunk.header ?? "@@ -\(hunk.oldStart),\(hunk.oldCount) +\(hunk.newStart),\(hunk.newCount) @@")",
        ]
        for line in hunk.lines.prefix(40) {
            let prefix: String
            switch line.kind {
            case .added: prefix = "+"
            case .removed: prefix = "-"
            case .context: prefix = " "
            case .hunkHeader, .meta: prefix = ""
            }
            out.append(prefix + line.content)
        }
        return out.joined(separator: "\n")
    }

    static func toPrStatusSummary(_ pr: GitPrStatus) -> OrbitPrStatusSummary {
        let checks = pr.checks.map { item -> OrbitPrCheckItem in
            let state: OrbitPrCheckState
            switch item.state {
            case .passing: state = .passing
            case .failing: state = .failing
            case .pending: state = .pending
            case .neutral: state = .skipped
            }
            return OrbitPrCheckItem(
                name: item.name,
                state: state,
                workflow: item.workflow,
                rawConclusion: item.rawConclusion,
                detailsUrl: item.detailsUrl
            )
        }
        let comments = pr.reviewComments.map { c -> OrbitPrReviewCommentItem in
            let kind: OrbitPrReviewCommentKind
            switch c.kind.lowercased() {
            case "review_summary": kind = .reviewSummary
            case "issue_comment": kind = .issueComment
            default: kind = .reviewThread
            }
            return OrbitPrReviewCommentItem(
                author: c.author,
                kind: kind,
                body: c.body,
                path: c.path,
                startLine: c.startLine.map(Int.init),
                line: c.line.map(Int.init),
                isResolved: c.isResolved,
                isOutdated: c.isOutdated
            )
        }
        return OrbitPrStatusSummary(
            number: pr.number.map(Int.init),
            title: pr.title,
            url: pr.url,
            headRef: pr.headRef,
            baseRef: pr.baseRef,
            checks: checks,
            reviewComments: comments
        )
    }
}

private enum OrbitDiffRowAction {
    case comment(filePath: String, lineIndex: Int, side: OrbitDiffSide, lineNumber: Int?, isShift: Bool)
    case quote(filePath: String, lineNumber: Int?, prefix: String, content: String)
    case askBtw(filePath: String, lineNumber: Int?, prefix: String, content: String)
}

// MARK: - Full Native Git Review Workbench (Module M4)

struct OrbitMacReviewWorkbenchView: View {
    enum ReviewScope: String, CaseIterable {
        case workingTree
        case sessionTurns
    }

    typealias DiffLayoutMode = OrbitMacWindowPreferences.DiffLayoutMode

    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let initialSelectedPath: String?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // Per-scope persisted state (`OrbitReviewScopeViewState`)
    @State private var reviewScope: ReviewScope = .workingTree
    @State private var showStaged: Bool = false
    @State private var wrapLines: Bool = false
    @State private var showAllFiles: Bool = false
    @State private var selectedFilePath: String?
    @State private var fileFilterQuery: String = ""
    @State private var collapsedFilePaths: Set<String> = []
    @State private var commitDrawerExpanded: Bool = false
    @State private var commitMessageDraft: String = ""
    @State private var amendCommit: Bool = false
    @State private var loadedScopeKey: String? = nil
    @State private var lastAppliedInitialPath: String? = nil

    // Popovers, Panels, Sheets & Confirmation Dialogs
    @State private var showBranchPopover: Bool = false
    @State private var showStashPopover: Bool = false
    @State private var showPatrolPanel: Bool = false
    @State private var showCreatePrSheet: Bool = false
    @State private var showConflictSheet: Bool = false
    @State private var isMutating: Bool = false
    @State private var pendingDiscardFile: (path: String, isUntracked: Bool)?
    @State private var pendingDiscardHunk: (path: String, hunk: OrbitDiffHunk)?
    @State private var pendingRebaseActionConfirm: String?

    // Multi-line inline comments (`M4.4`)
    @State private var activeCommentAnchor: OrbitInlineCommentAnchor?
    @State private var inlineCommentDraftText: String = ""

    // Floating Find-in-Diff bar (`M4.5`)
    @State private var showFindBar: Bool = false
    @State private var findQuery: String = ""
    @State private var findCaseSensitive: Bool = false
    @State private var activeFindMatchIndex: Int = 0
    @State private var findFocusNonce: UInt64 = 0

    // Expandable hidden context gaps (`M4.5`)
    @State private var expandedGapLinesById: [String: Int] = [:]
    @State private var loadingGapIds: Set<String> = []

    // Inline Patrol expanded cards (`M4.6`)
    @State private var expandedPatrolFindingIds: Set<String> = []

    // Side-by-side synchronized horizontal scroll (`M4.2`)
    @State private var sbsHorizontalOffset: CGFloat = 0

    // Keyboard `[` / `]` hunk/file cursor (`M4.8`)
    @State private var activeJumpTargetIndex: Int? = nil

    // Bounded LRU diff render cache
    @State private var renderCache = OrbitReviewDiffRenderCache()
    @State private var renderCacheRevision: UInt64 = 0
    @State private var loadingUntrackedPaths: Set<String> = []

    private var currentScopeViewState: OrbitReviewScopeViewState {
        var state = OrbitReviewScopeViewState()
        state.reviewScopeRaw = reviewScope.rawValue
        state.showStaged = showStaged
        state.wrapLines = wrapLines
        state.showAllFiles = showAllFiles
        state.fileFilterQuery = fileFilterQuery
        state.selectedFilePath = selectedFilePath
        state.collapsedFilePaths = collapsedFilePaths
        state.commitDrawerExpanded = commitDrawerExpanded
        state.commitMessageDraft = commitMessageDraft
        state.amendCommit = amendCommit
        return state
    }

    private var isReviewTabCurrentlyVisible: Bool {
        store.sidePanel.activeTab?.kind == .review
            || store.sidePanel.splitSecondaryTab?.kind == .review
    }

    private var diffCodeFontSize: CGFloat {
        max(11, (preferences.density.codeFontSize - 1).rounded())
    }

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let wsKey = store.workspaceStorageKey()
        let scopeKey = store.activeScope?.storageKey ?? wsKey
        let isAppVisible = OrbitMacAppVisibilityState.shared.isVisible
        let review = store.activeGitReview
        let sessionDiffs = store.activeStageStore?.sessionTurnDiffs ?? []
        let workingDiffs = buildWorkingDiffs(review: review, wsKey: wsKey)
        let rawFiles = reviewScope == .workingTree ? workingDiffs : sessionDiffs
        let filteredFiles = filterDiffFiles(rawFiles)
        let activePath = selectedFilePath ?? initialSelectedPath ?? filteredFiles.first?.path
        let activeDiffFile = filteredFiles.first(where: { $0.path == activePath }) ?? filteredFiles.first
        let viewedPaths = store.workbench.viewedDiffPathsByScopeKey[scopeKey] ?? []
        let reviewComments = store.workbench.reviewCommentsByScopeKey[scopeKey] ?? []
        let commentsByLineKey = OrbitDiffInlineIndexing.indexComments(reviewComments)
        let patrolReport = store.ui.patrolReportByWorkspaceKey[wsKey]
        let patrolFindings = patrolReport?.findings ?? []
        let patrolRunning = store.workbench.isPatrolRunningByWorkspaceKey[wsKey] ?? false
        let unstagedCount = store.workbench.gitUnstagedCountByWorkspaceKey[wsKey]
            ?? (review?.changedFiles.filter { !$0.staged || $0.untracked }.count ?? 0)
        let stagedCount = store.workbench.gitStagedCountByWorkspaceKey[wsKey]
            ?? (review?.changedFiles.filter(\.staged).count ?? 0)

        GeometryReader { rootGeo in
            let inspectorWidth = max(300, rootGeo.size.width)

            VStack(spacing: 0) {
                // Row 1: Branch Switcher, Ahead/Behind, Responsive Toolbar & Overflow Menu
                topPrimaryToolbar(
                    palette: palette,
                    review: review,
                    patrolReport: patrolReport,
                    patrolRunning: patrolRunning,
                    activeDiffFile: activeDiffFile,
                    inspectorWidth: inspectorWidth
                )

                OrbitMacHairline()

                // Row 2: Working Tree | Session Turns + Unstaged/Staged + Wrap + Bidirectional Layout Mode
                secondaryControlsToolbar(
                    palette: palette,
                    workingCount: workingDiffs.count,
                    sessionCount: sessionDiffs.count,
                    unstagedCount: unstagedCount,
                    stagedCount: stagedCount,
                    filteredFiles: filteredFiles,
                    inspectorWidth: inspectorWidth
                )

                OrbitMacHairline()

                // PR Status Bar (zero-chrome when no PR exists; visibility-gated 30s CI polling)
                if reviewScope == .workingTree,
                   let prStatus = store.workbench.activeGitPrStatus,
                   prStatus.availability == .available
                {
                    OrbitMacGitPrStatusBarView(
                        store: store,
                        prStatus: prStatus,
                        palette: palette
                    )
                    OrbitMacHairline()
                }

                // Rebase / Merge / Cherry-pick Control Bar + Ask Agent to Resolve Conflicts
                if shouldShowConflictBar {
                    conflictAndRebaseBanner(palette: palette, inspectorWidth: inspectorWidth)
                    OrbitMacHairline()
                }

                // Orbit Patrol Report Panel (with live search TextField)
                if showPatrolPanel {
                    OrbitMacPatrolReportPanelView(
                        store: store,
                        palette: palette,
                        report: patrolReport,
                        metadata: store.workbench.patrolMetadataByWorkspaceKey[wsKey],
                        isRunning: patrolRunning,
                        onJumpToFileLine: { path, startLine, endLine in
                            store.openFileAtLocation(path: path, line: startLine, endLine: endLine)
                        },
                        onClose: { showPatrolPanel = false }
                    )
                    OrbitMacHairline()
                }

                // Main Diff Viewport
                if reviewScope == .sessionTurns || (review?.isGitRepo == true) {
                    if filteredFiles.isEmpty && rawFiles.isEmpty {
                        emptyDiffState(palette: palette)
                    } else {
                        fileStripAndFilterBar(
                            palette: palette,
                            rawFiles: rawFiles,
                            filteredFiles: filteredFiles,
                            activeDiffFile: activeDiffFile,
                            viewedPaths: viewedPaths,
                            changedFiles: review?.changedFiles ?? []
                        )

                        OrbitMacHairline()

                        diffViewportArea(
                            filteredFiles: filteredFiles,
                            activeDiffFile: activeDiffFile,
                            review: review,
                            wsKey: wsKey,
                            scopeKey: scopeKey,
                            viewedPaths: viewedPaths,
                            commentsByLineKey: commentsByLineKey,
                            patrolFindings: patrolFindings,
                            inspectorWidth: inspectorWidth,
                            palette: palette
                        )

                        // Batch Inline Review Comments Dock
                        if !reviewComments.isEmpty {
                            OrbitMacHairline()
                            inlineCommentsBatchBar(
                                comments: reviewComments,
                                scopeKey: scopeKey,
                                palette: palette
                            )
                        }
                    }

                    // Collapsible Commit Drawer (persisted per scope via OrbitReviewScopeViewState)
                    if reviewScope == .workingTree,
                       (stagedCount > 0 || unstagedCount > 0 || (review?.ahead ?? 0) > 0)
                    {
                        OrbitMacHairline()
                        OrbitMacReviewCommitFooter(
                            store: store,
                            palette: palette,
                            wsKey: wsKey,
                            isMutating: $isMutating,
                            isExpanded: $commitDrawerExpanded,
                            commitMessageDraft: $commitMessageDraft,
                            amendLastCommit: $amendCommit,
                            showStaged: showStaged,
                            aheadCount: Int(review?.ahead ?? 0),
                            onStageAll: stageAll,
                            onUnstageAll: unstageAll
                        )
                    }
                } else {
                    Text(OrbitL10n.tr("Not a Git repository"))
                        .font(.system(size: 13))
                        .foregroundStyle(palette.fgMuted)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear {
            restoreScopeState(for: scopeKey, preferSavedSelection: true)
        }
        .onDisappear {
            if let loaded = loadedScopeKey {
                store.workbench.storeReviewViewState(currentScopeViewState, forScopeKey: loaded)
            }
        }
        .onChange(of: scopeKey) { oldKey, newKey in
            if loadedScopeKey == oldKey {
                store.workbench.storeReviewViewState(currentScopeViewState, forScopeKey: oldKey)
            }
            activeCommentAnchor = nil
            inlineCommentDraftText = ""
            sbsHorizontalOffset = 0
            activeJumpTargetIndex = nil
            restoreScopeState(for: newKey, preferSavedSelection: true)
        }
        .onChange(of: currentScopeViewState) { _, next in
            guard loadedScopeKey == scopeKey else { return }
            if store.workbench.reviewViewStateByScopeKey[scopeKey] != next {
                store.workbench.storeReviewViewState(next, forScopeKey: scopeKey)
            }
        }
        .onChange(of: initialSelectedPath) { _, nextPath in
            guard let nextPath, !nextPath.isEmpty, nextPath != lastAppliedInitialPath else { return }
            selectedFilePath = nextPath
            showAllFiles = false
            lastAppliedInitialPath = nextPath
        }
        .onChange(of: store.workbench.inspectorFindFocusNonce) { _, _ in
            guard isReviewTabCurrentlyVisible else { return }
            showFindBar = true
            findFocusNonce &+= 1
        }
        .onChange(of: selectedFilePath) { _, _ in
            sbsHorizontalOffset = 0
            activeJumpTargetIndex = nil
        }
        .onChange(of: wrapLines) { _, _ in
            sbsHorizontalOffset = 0
        }
        .task(id: "\(store.fleet.selectedHostId ?? "")::\(store.activeCwd)::\(showStaged)") {
            await store.refreshGitReview(staged: showStaged)
            await store.refreshGitStashesAndConflicts()
        }
        // Synthesize diff preview on demand when an untracked file is selected in Unstaged mode.
        .task(id: "untracked-diff::\(wsKey)::\(activeDiffFile?.path ?? "")::\(activeDiffFile?.lines.count ?? 0)::\(showStaged)::\(reviewScope.rawValue)") {
            guard reviewScope == .workingTree,
                  !showStaged,
                  let file = activeDiffFile,
                  file.lines.isEmpty,
                  Self.isUntrackedPath(file.path, in: review)
            else { return }
            let targetPath = file.path
            loadingUntrackedPaths.insert(targetPath)
            defer { loadingUntrackedPaths.remove(targetPath) }
            _ = await store.fetchUntrackedFileDiff(path: targetPath)
        }
        // Visibility-gated 30-second PR CI status polling (`M4.8`: zero background polling when occluded/hidden).
        .task(id: "pr-poll::\(store.fleet.selectedHostId ?? "")::\(store.activeCwd)::\(isAppVisible ? 1 : 0)") {
            guard isAppVisible else { return }
            while !Task.isCancelled {
                guard OrbitMacAppVisibilityState.shared.isVisible else { return }
                _ = await store.fetchGitPrStatus()
                do {
                    try await Task.sleep(nanoseconds: 30_000_000_000)
                } catch {
                    return
                }
            }
        }
        .sheet(isPresented: $showCreatePrSheet) {
            OrbitMacCreatePrSheet(
                store: store,
                preferences: preferences,
                currentBranch: review?.branch
            )
        }
        .sheet(isPresented: $showConflictSheet) {
            OrbitMacGitConflictResolverSheet(
                store: store,
                preferences: preferences
            )
        }
        .confirmationDialog(
            OrbitL10n.tr("Discard local changes?"),
            isPresented: Binding(
                get: { pendingDiscardFile != nil },
                set: { if !$0 { pendingDiscardFile = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(OrbitL10n.tr("Discard Changes"), role: .destructive) {
                if let target = pendingDiscardFile {
                    pendingDiscardFile = nil
                    discardFile(path: target.path, includeUntracked: target.isUntracked)
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {
                pendingDiscardFile = nil
            }
        } message: {
            if let target = pendingDiscardFile {
                let suffix = target.isUntracked ? " (\(OrbitL10n.tr("untracked file will be deleted")))" : ""
                Text(OrbitPathLogic.shortPath(target.path) + suffix)
            }
        }
        .confirmationDialog(
            OrbitL10n.tr("Discard this diff hunk?"),
            isPresented: Binding(
                get: { pendingDiscardHunk != nil },
                set: { if !$0 { pendingDiscardHunk = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(OrbitL10n.tr("Discard Hunk"), role: .destructive) {
                if let target = pendingDiscardHunk {
                    pendingDiscardHunk = nil
                    applyHunk(filePath: target.path, hunk: target.hunk, reverse: true, cached: false)
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {
                pendingDiscardHunk = nil
            }
        } message: {
            Text(pendingDiscardHunk.map { OrbitPathLogic.shortPath($0.path) } ?? "")
        }
        .confirmationDialog(
            pendingRebaseActionConfirm == "abort"
                ? OrbitL10n.tr("Abort active rebase?")
                : OrbitL10n.tr("Skip current rebase commit?"),
            isPresented: Binding(
                get: { pendingRebaseActionConfirm != nil },
                set: { if !$0 { pendingRebaseActionConfirm = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(
                pendingRebaseActionConfirm == "abort" ? OrbitL10n.tr("Abort Rebase") : OrbitL10n.tr("Skip Commit"),
                role: .destructive
            ) {
                let action = pendingRebaseActionConfirm
                pendingRebaseActionConfirm = nil
                Task { @MainActor in
                    if action == "abort" {
                        await store.gitContinueOrAbortRebase(abort: true)
                    } else {
                        await store.gitSkipRebaseStep(expectedStep: store.workbench.activeGitRebaseStatus?.currentStep)
                    }
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {
                pendingRebaseActionConfirm = nil
            }
        }
    }

    // MARK: - Per-Scope State Restoration (M4.1)

    private func restoreScopeState(for scopeKey: String, preferSavedSelection: Bool) {
        if let saved = store.workbench.reviewViewStateByScopeKey[scopeKey] {
            reviewScope = ReviewScope(rawValue: saved.reviewScopeRaw) ?? .workingTree
            showStaged = saved.showStaged
            wrapLines = saved.wrapLines
            showAllFiles = saved.showAllFiles
            fileFilterQuery = saved.fileFilterQuery
            selectedFilePath = saved.selectedFilePath
            collapsedFilePaths = saved.collapsedFilePaths
            commitDrawerExpanded = saved.commitDrawerExpanded
            commitMessageDraft = saved.commitMessageDraft
            amendCommit = saved.amendCommit

            if !preferSavedSelection, let target = initialSelectedPath, !target.isEmpty {
                selectedFilePath = target
                showAllFiles = false
                lastAppliedInitialPath = target
            } else if saved.selectedFilePath == nil, let target = initialSelectedPath, !target.isEmpty {
                selectedFilePath = target
                showAllFiles = false
                lastAppliedInitialPath = target
            }
        } else {
            let defaults = OrbitReviewScopeViewState()
            reviewScope = ReviewScope(rawValue: defaults.reviewScopeRaw) ?? .workingTree
            showStaged = defaults.showStaged
            wrapLines = defaults.wrapLines
            showAllFiles = defaults.showAllFiles
            fileFilterQuery = defaults.fileFilterQuery
            collapsedFilePaths = defaults.collapsedFilePaths
            commitDrawerExpanded = defaults.commitDrawerExpanded
            commitMessageDraft = defaults.commitMessageDraft
            amendCommit = defaults.amendCommit
            if let target = initialSelectedPath, !target.isEmpty {
                selectedFilePath = target
                showAllFiles = false
                lastAppliedInitialPath = target
            } else {
                selectedFilePath = nil
            }
        }
        loadedScopeKey = scopeKey
    }

    private func buildWorkingDiffs(review: FfiGitReview?, wsKey: String) -> [FfiDiffFile] {
        let base = review?.diffFiles ?? []
        guard reviewScope == .workingTree, !showStaged, let review else { return base }
        var existingPaths = Set(base.map(\.path))
        var merged = base
        for entry in review.changedFiles where Self.isUntrackedEntry(entry) {
            guard existingPaths.insert(entry.path).inserted else { continue }
            let cacheKey = "\(wsKey)::\(entry.path)"
            if let cached = store.workbench.untrackedFileDiffsByKey[cacheKey] {
                merged.append(cached)
            } else {
                merged.append(FfiDiffFile(path: entry.path, additions: 0, deletions: 0, lines: []))
            }
        }
        return merged
    }

    private func filterDiffFiles(_ rawFiles: [FfiDiffFile]) -> [FfiDiffFile] {
        let q = fileFilterQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return rawFiles }
        return rawFiles.filter { $0.path.localizedCaseInsensitiveContains(q) }
    }

    // MARK: - Responsive Row 1 Toolbar with Native Branch Switcher (M4.7 & M4.8)

    @ViewBuilder
    private func topPrimaryToolbar(
        palette: OrbitPalette,
        review: FfiGitReview?,
        patrolReport: OrbitPatrolReport?,
        patrolRunning: Bool,
        activeDiffFile: FfiDiffFile?,
        inspectorWidth: CGFloat
    ) -> some View {
        let isWide = inspectorWidth >= 560
        let isMedium = inspectorWidth >= 420 && inspectorWidth < 560

        HStack(spacing: 6) {
            // Native Git Branch Switcher Popover Button (M4.7)
            if review?.isGitRepo == true {
                Button {
                    showBranchPopover.toggle()
                    if showBranchPopover {
                        Task { @MainActor in
                            _ = await store.fetchGitBranches()
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.accentSky)
                        Text(review?.branch ?? OrbitL10n.tr("HEAD"))
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(palette.fgFaint)
                    }
                    .padding(.horizontal, 7)
                    .frame(height: 24)
                    .background(
                        showBranchPopover ? palette.activeRowFill : palette.subtleFill.opacity(0.6),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
                .layoutPriority(1)
                .help(OrbitL10n.tr("Switch or create Git branch…"))
                .popover(isPresented: $showBranchPopover, arrowEdge: .bottom) {
                    OrbitMacGitBranchSwitcherPopover(
                        store: store,
                        preferences: preferences,
                        currentBranch: review?.branch
                    ) {
                        showBranchPopover = false
                    }
                }

                if let review, review.ahead > 0 || review.behind > 0 {
                    HStack(spacing: 3) {
                        if review.ahead > 0 {
                            Text("↑\(review.ahead)")
                                .foregroundStyle(palette.direct)
                        }
                        if review.behind > 0 {
                            Text("↓\(review.behind)")
                                .foregroundStyle(palette.warning)
                        }
                    }
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(palette.subtleFill, in: Capsule())
                    .fixedSize()
                }
            } else {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.accentSky)
                    Text(OrbitL10n.tr("Git Review"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                }
                .layoutPriority(1)
            }

            Spacer(minLength: 4)

            if isWide {
                if let scope = store.activeScope, review?.isGitRepo == true {
                    let isWorktree = store.activeAgent?.worktreeBranch?.isEmpty == false
                    Button {
                        store.openWorktreeHandoffSheet(
                            hostId: scope.hostId,
                            agentId: scope.agentId,
                            direction: isWorktree ? .worktreeToLocal : .localToWorktree
                        )
                    } label: {
                        Image(systemName: isWorktree ? "arrow.down.left.circle" : "arrow.up.right.circle")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.fgSecondary)
                            .frame(width: 24, height: 24)
                            .background(palette.subtleFill.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .help(isWorktree ? OrbitL10n.tr("Worktree Handoff: Apply to Local") : OrbitL10n.tr("Move to Isolated Worktree"))
                }

                findToolbarButton(palette: palette)

                stashToolbarButton(palette: palette, compact: false)

                if review?.isGitRepo == true {
                    Button {
                        showCreatePrSheet = true
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.triangle.pull")
                                .font(.system(size: 11, weight: .medium))
                            Text(OrbitL10n.tr("PR"))
                                .font(.system(size: 11, weight: .medium))
                        }
                        .foregroundStyle(palette.fgSecondary)
                        .padding(.horizontal, 7)
                        .frame(height: 24)
                        .background(palette.subtleFill.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Create Pull Request…"))
                }

                patrolToolbarButton(
                    palette: palette,
                    patrolReport: patrolReport,
                    patrolRunning: patrolRunning,
                    compact: false
                )

                if let file = activeDiffFile {
                    Button {
                        askBtwAboutFile(file)
                    } label: {
                        Image(systemName: "bubble.left.and.text.bubble.right")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Ask /btw about this diff"))
                }

                refreshToolbarButton(palette: palette)
            } else if isMedium {
                findToolbarButton(palette: palette)
                stashToolbarButton(palette: palette, compact: true)
                patrolToolbarButton(
                    palette: palette,
                    patrolReport: patrolReport,
                    patrolRunning: patrolRunning,
                    compact: true
                )
                refreshToolbarButton(palette: palette)
                overflowToolbarMenu(
                    palette: palette,
                    review: review,
                    activeDiffFile: activeDiffFile,
                    includeStashAndFind: false
                )
            } else {
                // Narrow Inspector (320–419pt): never clips or crushes the Branch Switcher!
                patrolToolbarButton(
                    palette: palette,
                    patrolReport: patrolReport,
                    patrolRunning: patrolRunning,
                    compact: true
                )
                refreshToolbarButton(palette: palette)
                overflowToolbarMenu(
                    palette: palette,
                    review: review,
                    activeDiffFile: activeDiffFile,
                    includeStashAndFind: true
                )
                .popover(isPresented: $showStashPopover, arrowEdge: .bottom) {
                    OrbitMacGitStashAndRebasePopover(store: store, preferences: preferences) {
                        showStashPopover = false
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(palette.drawer)
    }

    @ViewBuilder
    private func findToolbarButton(palette: OrbitPalette) -> some View {
        Button {
            showFindBar.toggle()
            if showFindBar {
                findFocusNonce &+= 1
            }
        } label: {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(showFindBar ? palette.accentSky : palette.fgMuted)
                .frame(width: 24, height: 24)
                .background(showFindBar ? palette.activeRowFill : Color.clear, in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .help(OrbitL10n.tr("Find in Diff (⌘F)"))
    }

    @ViewBuilder
    private func stashToolbarButton(palette: OrbitPalette, compact: Bool) -> some View {
        Button {
            showStashPopover.toggle()
            if showStashPopover {
                Task { @MainActor in
                    await store.fetchGitStashes()
                    _ = await store.fetchGitBranches()
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "tray.full")
                    .font(.system(size: 11, weight: .medium))
                if !compact {
                    Text(OrbitL10n.tr("Stash"))
                        .font(.system(size: 11, weight: .medium))
                }
                if !store.activeGitStashes.isEmpty {
                    Text("\(store.activeGitStashes.count)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(palette.accentSky.opacity(0.18), in: Capsule())
                        .foregroundStyle(palette.accentSky)
                }
            }
            .foregroundStyle(palette.fgSecondary)
            .padding(.horizontal, compact ? 6 : 7)
            .frame(height: 24)
            .background(showStashPopover ? palette.activeRowFill : palette.subtleFill.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .help(OrbitL10n.tr("Git Stashes & Rebase…"))
        .popover(isPresented: $showStashPopover, arrowEdge: .bottom) {
            OrbitMacGitStashAndRebasePopover(store: store, preferences: preferences) {
                showStashPopover = false
            }
        }
    }

    @ViewBuilder
    private func patrolToolbarButton(
        palette: OrbitPalette,
        patrolReport: OrbitPatrolReport?,
        patrolRunning: Bool,
        compact: Bool
    ) -> some View {
        Button {
            if patrolReport == nil && !patrolRunning {
                showPatrolPanel = true
                Task { @MainActor in
                    _ = await store.runPrPatrolAndStoreReport()
                }
            } else {
                showPatrolPanel.toggle()
            }
        } label: {
            HStack(spacing: 4) {
                if patrolRunning {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: "shield.lefthalf.filled")
                        .font(.system(size: 11, weight: .medium))
                }
                if !compact {
                    Text(OrbitL10n.tr("Patrol"))
                        .font(.system(size: 11, weight: .medium))
                }
                if let count = patrolReport?.findings.count, count > 0 {
                    Text("\(count)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(palette.warning.opacity(0.2), in: Capsule())
                        .foregroundStyle(palette.warning)
                }
            }
            .foregroundStyle(showPatrolPanel ? palette.accentSky : palette.fgSecondary)
            .padding(.horizontal, compact ? 6 : 7)
            .frame(height: 24)
            .background(showPatrolPanel ? palette.activeRowFill : palette.subtleFill.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .help(OrbitL10n.tr("Orbit Patrol AI Code Review"))
    }

    @ViewBuilder
    private func refreshToolbarButton(palette: OrbitPalette) -> some View {
        Button {
            Task { @MainActor in
                await store.refreshGitReview(staged: showStaged)
                await store.refreshGitStashesAndConflicts()
                _ = await store.fetchGitPrStatus()
            }
        } label: {
            Image(systemName: "arrow.clockwise")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.fgMuted)
                .frame(width: 24, height: 24)
        }
        .buttonStyle(.plain)
        .help(OrbitL10n.tr("Refresh Git Review"))
    }

    @ViewBuilder
    private func overflowToolbarMenu(
        palette: OrbitPalette,
        review: FfiGitReview?,
        activeDiffFile: FfiDiffFile?,
        includeStashAndFind: Bool
    ) -> some View {
        Menu {
            if includeStashAndFind {
                Button {
                    showFindBar = true
                    findFocusNonce &+= 1
                } label: {
                    Label(OrbitL10n.tr("Find in Diff (⌘F)"), systemImage: "magnifyingglass")
                }

                Button {
                    showStashPopover = true
                    Task { @MainActor in
                        await store.fetchGitStashes()
                        _ = await store.fetchGitBranches()
                    }
                } label: {
                    let countSuffix = store.activeGitStashes.isEmpty ? "" : " (\(store.activeGitStashes.count))"
                    Label("\(OrbitL10n.tr("Stashes & Rebase"))\(countSuffix)", systemImage: "tray.full")
                }
                Divider()
            }

            if review?.isGitRepo == true {
                Button {
                    showCreatePrSheet = true
                } label: {
                    Label(OrbitL10n.tr("Create Pull Request…"), systemImage: "arrow.triangle.pull")
                }
            }

            if let scope = store.activeScope, review?.isGitRepo == true {
                let isWorktree = store.activeAgent?.worktreeBranch?.isEmpty == false
                Button {
                    store.openWorktreeHandoffSheet(
                        hostId: scope.hostId,
                        agentId: scope.agentId,
                        direction: isWorktree ? .worktreeToLocal : .localToWorktree
                    )
                } label: {
                    Label(
                        isWorktree ? OrbitL10n.tr("Apply Worktree to Local…") : OrbitL10n.tr("Move to Isolated Worktree…"),
                        systemImage: isWorktree ? "arrow.down.left.circle" : "arrow.up.right.circle"
                    )
                }
            }

            if let file = activeDiffFile {
                Button {
                    askBtwAboutFile(file)
                } label: {
                    Label(OrbitL10n.tr("Ask /btw about Current Diff"), systemImage: "bubble.left.and.text.bubble.right")
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(palette.fgSecondary)
                .frame(width: 24, height: 24)
                .background(palette.subtleFill.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(OrbitL10n.tr("More Git Actions"))
    }

    private func askBtwAboutFile(_ file: FfiDiffFile) {
        let snippet = file.lines.prefix(60).map { prefixChar(for: $0.kind) + $0.content }.joined(separator: "\n")
        store.openSideQuestionWithContext(
            title: "/btw",
            contextSnippet: "Diff for \(file.path):\n\(snippet)"
        )
    }

    // MARK: - Responsive Row 2 Controls Toolbar (M4.1 Bidirectional Layout + M4.8 Narrow Layout)

    @ViewBuilder
    private func secondaryControlsToolbar(
        palette: OrbitPalette,
        workingCount: Int,
        sessionCount: Int,
        unstagedCount: Int,
        stagedCount: Int,
        filteredFiles: [FfiDiffFile],
        inspectorWidth: CGFloat
    ) -> some View {
        let isNarrow = inspectorWidth < 480

        HStack(spacing: 6) {
            if isNarrow {
                // Compact scope dropdown so narrow 320-479pt panels never crush segmented labels
                Menu {
                    Button {
                        reviewScope = .workingTree
                    } label: {
                        if reviewScope == .workingTree {
                            Label("\(OrbitL10n.tr("Working Tree")) (\(workingCount))", systemImage: "checkmark")
                        } else {
                            Text("\(OrbitL10n.tr("Working Tree")) (\(workingCount))")
                        }
                    }
                    Button {
                        reviewScope = .sessionTurns
                    } label: {
                        if reviewScope == .sessionTurns {
                            Label("\(OrbitL10n.tr("Session Turns")) (\(sessionCount))", systemImage: "checkmark")
                        } else {
                            Text("\(OrbitL10n.tr("Session Turns")) (\(sessionCount))")
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(
                            reviewScope == .workingTree
                                ? "\(OrbitL10n.tr("Working")) (\(workingCount))"
                                : "\(OrbitL10n.tr("Turns")) (\(sessionCount))"
                        )
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(palette.fgFaint)
                    }
                    .padding(.horizontal, 7)
                    .frame(height: 22)
                    .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()

                if reviewScope == .workingTree {
                    Picker("", selection: $showStaged) {
                        Text("\(OrbitL10n.tr("Unstaged")) (\(unstagedCount))").tag(false)
                        Text("\(OrbitL10n.tr("Staged")) (\(stagedCount))").tag(true)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .frame(maxWidth: 160)
                }
            } else {
                Picker("", selection: $reviewScope) {
                    Text("\(OrbitL10n.tr("Working Tree")) (\(workingCount))").tag(ReviewScope.workingTree)
                    Text("\(OrbitL10n.tr("Session Turns")) (\(sessionCount))").tag(ReviewScope.sessionTurns)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
                .frame(maxWidth: 230)

                if reviewScope == .workingTree {
                    Picker("", selection: $showStaged) {
                        Text("\(OrbitL10n.tr("Unstaged")) (\(unstagedCount))").tag(false)
                        Text("\(OrbitL10n.tr("Staged")) (\(stagedCount))").tag(true)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .frame(maxWidth: 175)
                }
            }

            Spacer(minLength: 4)

            if showAllFiles && filteredFiles.count > 1 {
                let allCollapsed = filteredFiles.allSatisfy { collapsedFilePaths.contains($0.path) }
                Button {
                    if allCollapsed {
                        collapsedFilePaths.removeAll()
                    } else {
                        collapsedFilePaths = Set(filteredFiles.map(\.path))
                    }
                } label: {
                    Image(systemName: allCollapsed ? "arrow.up.and.down.text.horizontal" : "rectangle.compress.vertical")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help(allCollapsed ? OrbitL10n.tr("Expand All Files") : OrbitL10n.tr("Collapse All Files"))
            }

            Button {
                wrapLines.toggle()
            } label: {
                Image(systemName: "text.word.spacing")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(wrapLines ? palette.accentSky : palette.fgMuted)
                    .frame(width: 22, height: 22)
                    .background(wrapLines ? palette.activeRowFill : Color.clear, in: RoundedRectangle(cornerRadius: 5))
            }
            .buttonStyle(.plain)
            .help(OrbitL10n.tr("Toggle Line Wrap"))

            // Bidirectional binding to `preferences.diffLayoutMode` (`M4.1`)
            Picker("", selection: $preferences.diffLayoutMode) {
                Image(systemName: "rectangle.grid.1x2").tag(DiffLayoutMode.unified)
                Image(systemName: "rectangle.split.2x1").tag(DiffLayoutMode.split)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.small)
            .frame(width: 58)
            .help(
                preferences.diffLayoutMode == .unified
                    ? OrbitL10n.tr("Unified Diff (switch to Side-by-Side)")
                    : OrbitL10n.tr("Side-by-Side Diff (switch to Unified)")
            )
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(palette.drawer)
    }

    // MARK: - Conflict / Rebase Banner with "Ask Agent to Resolve Conflicts" (M4.7)

    private var shouldShowConflictBar: Bool {
        if !store.activeGitConflicts.isEmpty { return true }
        if let rebase = store.workbench.activeGitRebaseStatus {
            return rebase.inProgress || rebase.mergeInProgress || rebase.cherryPickInProgress
        }
        return false
    }

    @ViewBuilder
    private func conflictAndRebaseBanner(palette: OrbitPalette, inspectorWidth: CGFloat) -> some View {
        let rebase = store.workbench.activeGitRebaseStatus
        let conflictCount = max(store.activeGitConflicts.count, rebase?.conflictedFiles.count ?? 0)
        let isNarrow = inspectorWidth < 460

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: conflictCount > 0 ? "exclamationmark.triangle.fill" : "arrow.triangle.merge")
                    .font(.system(size: 13))
                    .foregroundStyle(conflictCount > 0 ? palette.danger : palette.warning)

                VStack(alignment: .leading, spacing: 1) {
                    let headline: String = {
                        if let rebase, rebase.inProgress {
                            let stepText = (rebase.currentStep != nil && rebase.totalSteps != nil)
                                ? " (\(rebase.currentStep ?? 0)/\(rebase.totalSteps ?? 0))"
                                : ""
                            let branchText = rebase.headName.map { " \($0)" } ?? ""
                            let ontoText = rebase.onto.map { " → \($0.prefix(12))" } ?? ""
                            return "\(OrbitL10n.tr("Rebase in progress"))\(branchText)\(ontoText)\(stepText)"
                        }
                        if rebase?.mergeInProgress == true {
                            return OrbitL10n.tr("Merge in progress")
                        }
                        if rebase?.cherryPickInProgress == true {
                            return OrbitL10n.tr("Cherry-pick in progress")
                        }
                        return "\(conflictCount) \(OrbitL10n.tr("conflict file(s) detected"))"
                    }()
                    Text(headline)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)

                    if let msg = rebase?.stoppedMessage, !msg.isEmpty {
                        Text(msg)
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)

                if !isNarrow {
                    conflictBannerButtons(conflictCount: conflictCount, rebase: rebase, palette: palette)
                }
            }

            if isNarrow {
                HStack(spacing: 6) {
                    conflictBannerButtons(conflictCount: conflictCount, rebase: rebase, palette: palette)
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background((conflictCount > 0 ? palette.danger : palette.warning).opacity(0.13))
    }

    @ViewBuilder
    private func conflictBannerButtons(
        conflictCount: Int,
        rebase: GitRebaseStatus?,
        palette: OrbitPalette
    ) -> some View {
        if conflictCount > 0 {
            Button {
                let prompt = OrbitGitConflictPromptLogic.formatResolveConflictsPrompt(
                    conflicts: store.activeGitConflicts,
                    rebaseStatus: rebase
                )
                store.sendPromptTextToComposer(prompt, autoSubmit: false)
                store.showToast(OrbitL10n.tr("Sent conflict context to Composer"), style: .info)
            } label: {
                Label(OrbitL10n.tr("Ask Agent"), systemImage: "sparkles")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .help(OrbitL10n.tr("Ask Agent to Resolve Conflicts"))

            Button(OrbitL10n.tr("Resolve…")) {
                showConflictSheet = true
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.mini)
        }

        if rebase?.inProgress == true {
            Button(OrbitL10n.tr("Continue")) {
                Task { @MainActor in await store.gitContinueOrAbortRebase(abort: false) }
            }
            .controlSize(.mini)
            .disabled(conflictCount > 0)

            Button(OrbitL10n.tr("Skip")) {
                pendingRebaseActionConfirm = "skip"
            }
            .controlSize(.mini)

            Button(OrbitL10n.tr("Abort"), role: .destructive) {
                pendingRebaseActionConfirm = "abort"
            }
            .controlSize(.mini)
        }
    }

    // MARK: - File Strip (`All (N)` + Pills + Search Filter)

    @ViewBuilder
    private func fileStripAndFilterBar(
        palette: OrbitPalette,
        rawFiles: [FfiDiffFile],
        filteredFiles: [FfiDiffFile],
        activeDiffFile: FfiDiffFile?,
        viewedPaths: Set<String>,
        changedFiles: [FfiGitFileEntry]
    ) -> some View {
        let untrackedSet = Set(changedFiles.filter { Self.isUntrackedEntry($0) }.map(\.path))

        VStack(spacing: 0) {
            if rawFiles.count > 3 || !fileFilterQuery.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgMuted)
                    TextField(OrbitL10n.tr("Filter changed files…"), text: $fileFilterQuery)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                    if !fileFilterQuery.isEmpty {
                        Button {
                            fileFilterQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(palette.fgFaint)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .frame(height: 30)
                .background(palette.drawer)
                OrbitMacHairline()
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    Button {
                        showAllFiles = true
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "square.stack.3d.up")
                                .font(.system(size: 10))
                            Text("\(OrbitL10n.tr("All")) (\(filteredFiles.count))")
                                .font(.system(size: 11, weight: showAllFiles ? .semibold : .medium))
                        }
                        .foregroundStyle(showAllFiles ? palette.fgPrimary : palette.fgSecondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            showAllFiles ? palette.activeRowFill : palette.elevated,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                    }
                    .buttonStyle(.plain)

                    ForEach(filteredFiles, id: \.path) { file in
                        let isSelected = !showAllFiles && file.path == activeDiffFile?.path
                        let isViewed = viewedPaths.contains(file.path)
                        let isUntracked = untrackedSet.contains(file.path)
                        Button {
                            showAllFiles = false
                            selectedFilePath = file.path
                            if isUntracked && file.lines.isEmpty {
                                let pathToFetch = file.path
                                Task { @MainActor in
                                    _ = await store.fetchUntrackedFileDiff(path: pathToFetch)
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                if isViewed {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.system(size: 10))
                                        .foregroundStyle(palette.direct)
                                } else {
                                    Image(systemName: OrbitFileTreeModel.sfSymbolName(forFilename: OrbitPathLogic.basename(file.path)))
                                        .font(.system(size: 10))
                                        .foregroundStyle(palette.fgMuted)
                                }
                                Text(OrbitPathLogic.basename(file.path))
                                    .font(.system(size: 11, weight: isSelected ? .semibold : .regular, design: .monospaced))
                                    .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgSecondary)
                                if isUntracked {
                                    Text("U")
                                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                                        .foregroundStyle(palette.warning)
                                }
                                Text("+\(file.additions)")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(palette.added)
                                Text("-\(file.deletions)")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(palette.removed)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(
                                isSelected ? palette.activeRowFill : palette.elevated,
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }
            .background(palette.drawer)
        }
    }

    // MARK: - Main Diff Viewport (ScrollViewReader + Liquid Glass Find Bar + `[`/`]` Nav)

    @ViewBuilder
    private func diffViewportArea(
        filteredFiles: [FfiDiffFile],
        activeDiffFile: FfiDiffFile?,
        review: FfiGitReview?,
        wsKey: String,
        scopeKey: String,
        viewedPaths: Set<String>,
        commentsByLineKey: [String: [OrbitReviewCommentDraft]],
        patrolFindings: [OrbitPatrolFinding],
        inspectorWidth: CGFloat,
        palette: OrbitPalette
    ) -> some View {
        let isSplitMode = preferences.diffLayoutMode == .split
        let visibleFiles: [FfiDiffFile] = showAllFiles
            ? filteredFiles
            : (activeDiffFile.map { [$0] } ?? [])

        let findMatches: [OrbitDiffFindMatch] = {
            guard showFindBar, !findQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return []
            }
            return OrbitDiffFindLogic.findMatches(
                in: visibleFiles,
                query: findQuery,
                caseSensitive: findCaseSensitive,
                rowAnchorResolver: { filePath, lineIdx in
                    if isSplitMode,
                       let file = visibleFiles.first(where: { $0.path == filePath })
                    {
                        let key = fileCacheKey(for: file, review: review)
                        if let rowId = renderCache.cachedSideBySideRowId(forKey: key, sourceLineIndex: lineIdx) {
                            return OrbitDiffFindLogic.sideBySideRowAnchorId(filePath: filePath, rowId: rowId)
                        }
                    }
                    return OrbitDiffFindLogic.unifiedRowAnchorId(filePath: filePath, lineIndex: lineIdx)
                }
            )
        }()
        let clampedMatchIndex = findMatches.isEmpty ? 0 : min(max(activeFindMatchIndex, 0), findMatches.count - 1)
        let activeFindMatch = findMatches.indices.contains(clampedMatchIndex) ? findMatches[clampedMatchIndex] : nil
        let findMatchesByFileLine = findMatches.isEmpty ? [:] : OrbitDiffFindLogic.indexByFileAndLine(findMatches)

        ScrollViewReader { scrollProxy in
            ZStack(alignment: .topTrailing) {
                VStack(spacing: 0) {
                    if showAllFiles {
                        stackedAllFilesDiffView(
                            files: filteredFiles,
                            review: review,
                            wsKey: wsKey,
                            scopeKey: scopeKey,
                            viewedPaths: viewedPaths,
                            commentsByLineKey: commentsByLineKey,
                            patrolFindings: patrolFindings,
                            findMatchesByFileLine: findMatchesByFileLine,
                            activeFindMatchId: activeFindMatch?.id,
                            inspectorWidth: inspectorWidth,
                            palette: palette
                        )
                    } else if let file = activeDiffFile {
                        singleFileDiffView(
                            file: file,
                            review: review,
                            wsKey: wsKey,
                            scopeKey: scopeKey,
                            viewedPaths: viewedPaths,
                            commentsByLineKey: commentsByLineKey,
                            patrolFindings: patrolFindings,
                            findMatchesByFileLine: findMatchesByFileLine,
                            activeFindMatchId: activeFindMatch?.id,
                            inspectorWidth: inspectorWidth,
                            palette: palette
                        )
                    } else {
                        Text(OrbitL10n.tr("No files match the current filter."))
                            .font(.system(size: 13))
                            .foregroundStyle(palette.fgMuted)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .focusable()
                .focusEffectDisabled()
                .onKeyPress(characters: CharacterSet(charactersIn: "[]")) { press in
                    guard press.modifiers.isEmpty,
                          !(NSApp.keyWindow?.firstResponder is NSTextView)
                    else {
                        return .ignored
                    }
                    if press.characters == "[" {
                        stepHunkOrFile(
                            delta: -1,
                            files: filteredFiles,
                            activeDiffFile: activeDiffFile,
                            review: review,
                            scrollProxy: scrollProxy
                        )
                        return .handled
                    }
                    if press.characters == "]" {
                        stepHunkOrFile(
                            delta: 1,
                            files: filteredFiles,
                            activeDiffFile: activeDiffFile,
                            review: review,
                            scrollProxy: scrollProxy
                        )
                        return .handled
                    }
                    return .ignored
                }

                // Floating Liquid Glass Find-in-Diff Bar (`M4.5`)
                if showFindBar {
                    OrbitMacDiffFindBar(
                        query: $findQuery,
                        caseSensitive: $findCaseSensitive,
                        activeIndex: clampedMatchIndex,
                        totalMatches: findMatches.count,
                        focusNonce: findFocusNonce,
                        palette: palette,
                        onStep: { delta in
                            guard !findMatches.isEmpty else { return }
                            let next = OrbitDiffFindLogic.wrappedIndex(
                                current: clampedMatchIndex,
                                delta: delta,
                                total: findMatches.count
                            )
                            activeFindMatchIndex = next
                            jumpToFindMatch(findMatches[next], scrollProxy: scrollProxy)
                        },
                        onClose: {
                            showFindBar = false
                            findQuery = ""
                            activeFindMatchIndex = 0
                        }
                    )
                    .padding(.top, 8)
                    .padding(.trailing, 12)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .onChange(of: findQuery) { _, _ in
                activeFindMatchIndex = 0
                if let first = findMatches.first {
                    jumpToFindMatch(first, scrollProxy: scrollProxy)
                }
            }
            .onChange(of: findCaseSensitive) { _, _ in
                activeFindMatchIndex = 0
                if let first = findMatches.first {
                    jumpToFindMatch(first, scrollProxy: scrollProxy)
                }
            }
        }
    }

    private func jumpToFindMatch(_ match: OrbitDiffFindMatch, scrollProxy: ScrollViewProxy) {
        if showAllFiles && collapsedFilePaths.contains(match.filePath) {
            collapsedFilePaths.remove(match.filePath)
        }
        if reduceMotion {
            scrollProxy.scrollTo(match.rowAnchorId, anchor: .center)
        } else {
            withAnimation(.easeOut(duration: 0.16)) {
                scrollProxy.scrollTo(match.rowAnchorId, anchor: .center)
            }
        }
    }

    private func stepHunkOrFile(
        delta: Int,
        files: [FfiDiffFile],
        activeDiffFile: FfiDiffFile?,
        review: FfiGitReview?,
        scrollProxy: ScrollViewProxy
    ) {
        guard !files.isEmpty else { return }
        let isSplit = preferences.diffLayoutMode == .split

        if showAllFiles {
            var rowsByPath: [String: [OrbitSideBySideDiffRow]] = [:]
            if isSplit {
                for file in files {
                    let key = fileCacheKey(for: file, review: review)
                    if let cached = renderCache.cachedSideBySideRows(forKey: key) {
                        rowsByPath[file.path] = cached
                    }
                }
            }
            let targets = OrbitDiffNavigationLogic.buildJumpTargets(
                files: files,
                isSplitMode: isSplit,
                rowsByPath: rowsByPath
            )
            guard let nextIdx = OrbitDiffNavigationLogic.nextTargetIndex(
                current: activeJumpTargetIndex,
                delta: delta,
                count: targets.count
            ) else { return }
            activeJumpTargetIndex = nextIdx
            let target = targets[nextIdx]
            collapsedFilePaths.remove(target.filePath)
            if reduceMotion {
                scrollProxy.scrollTo(target.anchorId, anchor: .top)
            } else {
                withAnimation(.easeOut(duration: 0.16)) {
                    scrollProxy.scrollTo(target.anchorId, anchor: .top)
                }
            }
        } else if let currentFile = activeDiffFile {
            var rowsByPath: [String: [OrbitSideBySideDiffRow]] = [:]
            if isSplit {
                let key = fileCacheKey(for: currentFile, review: review)
                if let cached = renderCache.cachedSideBySideRows(forKey: key) {
                    rowsByPath[currentFile.path] = cached
                }
            }
            let targets = OrbitDiffNavigationLogic.buildJumpTargets(
                files: [currentFile],
                isSplitMode: isSplit,
                rowsByPath: rowsByPath
            )
            let curIdx = activeJumpTargetIndex
            let shouldStepFile: Bool = {
                if targets.count <= 1 { return true }
                if delta > 0, let curIdx, curIdx >= targets.count - 1 { return true }
                if delta < 0, let curIdx, curIdx <= 0 { return true }
                return false
            }()
            if shouldStepFile && files.count > 1,
               let fileIdx = files.firstIndex(where: { $0.path == currentFile.path })
            {
                let nextFileIdx = OrbitDiffFindLogic.wrappedIndex(current: fileIdx, delta: delta, total: files.count)
                selectedFilePath = files[nextFileIdx].path
                activeJumpTargetIndex = 0
                return
            }
            guard let nextIdx = OrbitDiffNavigationLogic.nextTargetIndex(
                current: curIdx,
                delta: delta,
                count: targets.count
            ) else { return }
            activeJumpTargetIndex = nextIdx
            let target = targets[nextIdx]
            if reduceMotion {
                scrollProxy.scrollTo(target.anchorId, anchor: .top)
            } else {
                withAnimation(.easeOut(duration: 0.16)) {
                    scrollProxy.scrollTo(target.anchorId, anchor: .top)
                }
            }
        }
    }

    // MARK: - Single File & Stacked All-Files Diff Views

    private static func isUntrackedEntry(_ entry: FfiGitFileEntry) -> Bool {
        entry.untracked || entry.status == "??" || entry.status.lowercased() == "untracked"
    }

    private static func isUntrackedPath(_ path: String, in review: FfiGitReview?) -> Bool {
        (review?.changedFiles ?? []).contains { $0.path == path && isUntrackedEntry($0) }
    }

    private func fileCacheKey(for file: FfiDiffFile, review: FfiGitReview?) -> String {
        let rev = review?.diffRevision ?? 0
        return "\(review?.hostId ?? "")::\(review?.cwd ?? "")::\(file.path)::\(rev)::\(file.lines.count)::\(file.additions)::\(file.deletions)::\(showStaged ? 1 : 0)::\(reviewScope.rawValue)"
    }

    private func fileTextCacheKey(for file: FfiDiffFile, wsKey: String, review: FfiGitReview?) -> String {
        "\(wsKey)::\(file.path)::\(review?.diffRevision ?? 0)"
    }

    @ViewBuilder
    private func singleFileDiffView(
        file: FfiDiffFile,
        review: FfiGitReview?,
        wsKey: String,
        scopeKey: String,
        viewedPaths: Set<String>,
        commentsByLineKey: [String: [OrbitReviewCommentDraft]],
        patrolFindings: [OrbitPatrolFinding],
        findMatchesByFileLine: [String: [OrbitDiffFindMatch]],
        activeFindMatchId: String?,
        inspectorWidth: CGFloat,
        palette: OrbitPalette
    ) -> some View {
        let cacheKey = fileCacheKey(for: file, review: review)
        let isSplit = preferences.diffLayoutMode == .split
        let columnWidth = max(200, floor((inspectorWidth - 1) / 2))
        let maxOverflow = computeMaxSideBySideOverflow(
            file: file,
            cacheKey: cacheKey,
            columnWidth: columnWidth
        )

        fileActionHeader(
            file: file,
            review: review,
            scopeKey: scopeKey,
            isViewed: viewedPaths.contains(file.path),
            isCollapsible: false,
            isCollapsed: false,
            inspectorWidth: inspectorWidth,
            palette: palette
        )

        OrbitMacHairline()

        VStack(spacing: 0) {
            let needsOuterHorizontalScroll: Bool = {
                if !isSplit { return !wrapLines }
                return inspectorWidth < (columnWidth * 2 + 1)
            }()

            ScrollView(needsOuterHorizontalScroll ? [.vertical, .horizontal] : [.vertical]) {
                if file.lines.isEmpty && Self.isUntrackedPath(file.path, in: review) {
                    untrackedPlaceholderRow(file: file, palette: palette)
                } else if !isSplit {
                    unifiedDiffBody(
                        file: file,
                        review: review,
                        wsKey: wsKey,
                        cacheKey: cacheKey,
                        identityKey: cacheKey,
                        scopeKey: scopeKey,
                        commentsByLineKey: commentsByLineKey,
                        patrolFindings: patrolFindings,
                        findMatchesByFileLine: findMatchesByFileLine,
                        activeFindMatchId: activeFindMatchId,
                        palette: palette
                    )
                } else {
                    sideBySideDiffBody(
                        file: file,
                        review: review,
                        wsKey: wsKey,
                        cacheKey: cacheKey,
                        identityKey: "sbs::\(cacheKey)",
                        scopeKey: scopeKey,
                        commentsByLineKey: commentsByLineKey,
                        patrolFindings: patrolFindings,
                        findMatchesByFileLine: findMatchesByFileLine,
                        activeFindMatchId: activeFindMatchId,
                        columnWidth: columnWidth,
                        horizontalOffset: wrapLines ? 0 : min(maxOverflow, max(0, sbsHorizontalOffset)),
                        palette: palette
                    )
                }
            }
            .background(palette.code)
            .background {
                if isSplit && !wrapLines && maxOverflow > 0 {
                    OrbitHorizontalScrollWheelCaptureView(isEnabled: true) { deltaX in
                        let next = min(maxOverflow, max(0, sbsHorizontalOffset - deltaX))
                        if abs(next - sbsHorizontalOffset) > 0.25 {
                            sbsHorizontalOffset = next
                        }
                    }
                }
            }

            if isSplit && !wrapLines && maxOverflow > 0 {
                OrbitMacHairline()
                sideBySideHorizontalScrollbar(
                    offset: $sbsHorizontalOffset,
                    maxOverflow: maxOverflow,
                    viewportWidth: columnWidth,
                    palette: palette
                )
            }
        }
    }

    @ViewBuilder
    private func stackedAllFilesDiffView(
        files: [FfiDiffFile],
        review: FfiGitReview?,
        wsKey: String,
        scopeKey: String,
        viewedPaths: Set<String>,
        commentsByLineKey: [String: [OrbitReviewCommentDraft]],
        patrolFindings: [OrbitPatrolFinding],
        findMatchesByFileLine: [String: [OrbitDiffFindMatch]],
        activeFindMatchId: String?,
        inspectorWidth: CGFloat,
        palette: OrbitPalette
    ) -> some View {
        let isSplit = preferences.diffLayoutMode == .split
        let columnWidth = max(200, floor((inspectorWidth - 1) / 2))
        let maxOverflow: CGFloat = {
            guard isSplit && !wrapLines else { return 0 }
            var largest: CGFloat = 0
            for file in files where !collapsedFilePaths.contains(file.path) {
                let key = fileCacheKey(for: file, review: review)
                largest = max(largest, computeMaxSideBySideOverflow(file: file, cacheKey: key, columnWidth: columnWidth))
            }
            return largest
        }()
        let needsOuterHorizontalScroll: Bool = {
            if !isSplit { return !wrapLines }
            return inspectorWidth < (columnWidth * 2 + 1)
        }()

        VStack(spacing: 0) {
            ScrollView(needsOuterHorizontalScroll ? [.vertical, .horizontal] : [.vertical]) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(files, id: \.path) { file in
                        let isCollapsed = collapsedFilePaths.contains(file.path)
                        fileActionHeader(
                            file: file,
                            review: review,
                            scopeKey: scopeKey,
                            isViewed: viewedPaths.contains(file.path),
                            isCollapsible: true,
                            isCollapsed: isCollapsed,
                            inspectorWidth: inspectorWidth,
                            palette: palette
                        )
                        .id(OrbitDiffFindLogic.fileHeaderAnchorId(filePath: file.path))

                        OrbitMacHairline()

                        if !isCollapsed {
                            let cacheKey = fileCacheKey(for: file, review: review)
                            if file.lines.isEmpty && Self.isUntrackedPath(file.path, in: review) {
                                untrackedPlaceholderRow(file: file, palette: palette)
                            } else if !isSplit {
                                unifiedDiffBody(
                                    file: file,
                                    review: review,
                                    wsKey: wsKey,
                                    cacheKey: cacheKey,
                                    identityKey: "all::\(cacheKey)",
                                    scopeKey: scopeKey,
                                    commentsByLineKey: commentsByLineKey,
                                    patrolFindings: patrolFindings,
                                    findMatchesByFileLine: findMatchesByFileLine,
                                    activeFindMatchId: activeFindMatchId,
                                    palette: palette
                                )
                            } else {
                                sideBySideDiffBody(
                                    file: file,
                                    review: review,
                                    wsKey: wsKey,
                                    cacheKey: cacheKey,
                                    identityKey: "all-sbs::\(cacheKey)",
                                    scopeKey: scopeKey,
                                    commentsByLineKey: commentsByLineKey,
                                    patrolFindings: patrolFindings,
                                    findMatchesByFileLine: findMatchesByFileLine,
                                    activeFindMatchId: activeFindMatchId,
                                    columnWidth: columnWidth,
                                    horizontalOffset: wrapLines ? 0 : min(maxOverflow, max(0, sbsHorizontalOffset)),
                                    palette: palette
                                )
                            }
                            OrbitMacHairline()
                        }
                    }
                }
            }
            .background(palette.code)
            .background {
                if isSplit && !wrapLines && maxOverflow > 0 {
                    OrbitHorizontalScrollWheelCaptureView(isEnabled: true) { deltaX in
                        let next = min(maxOverflow, max(0, sbsHorizontalOffset - deltaX))
                        if abs(next - sbsHorizontalOffset) > 0.25 {
                            sbsHorizontalOffset = next
                        }
                    }
                }
            }

            if isSplit && !wrapLines && maxOverflow > 0 {
                OrbitMacHairline()
                sideBySideHorizontalScrollbar(
                    offset: $sbsHorizontalOffset,
                    maxOverflow: maxOverflow,
                    viewportWidth: columnWidth,
                    palette: palette
                )
            }
        }
    }

    @ViewBuilder
    private func untrackedPlaceholderRow(file: FfiDiffFile, palette: OrbitPalette) -> some View {
        HStack(spacing: 8) {
            if loadingUntrackedPaths.contains(file.path) {
                ProgressView().controlSize(.small)
                Text(OrbitL10n.tr("Loading untracked file preview…"))
                    .font(.system(size: 13))
                    .foregroundStyle(palette.fgMuted)
            } else {
                Text(OrbitL10n.tr("Untracked file has no text diff preview (empty or binary)."))
                    .font(.system(size: 13))
                    .foregroundStyle(palette.fgMuted)
                Button(OrbitL10n.tr("Reload Diff")) {
                    let targetPath = file.path
                    loadingUntrackedPaths.insert(targetPath)
                    Task { @MainActor in
                        defer { loadingUntrackedPaths.remove(targetPath) }
                        _ = await store.fetchUntrackedFileDiff(path: targetPath)
                    }
                }
                .controlSize(.mini)
            }
        }
        .padding(14)
    }

    private func computeMaxSideBySideOverflow(
        file: FfiDiffFile,
        cacheKey: String,
        columnWidth: CGFloat
    ) -> CGFloat {
        let _ = renderCacheRevision
        let maxChars = renderCache.cachedMaxLineChars(forKey: cacheKey)
            ?? file.lines.prefix(200).reduce(0) { max($0, $1.content.count) }
        let charAdvance = max(6.8, diffCodeFontSize * 0.62)
        let gutterReserve: CGFloat = 64
        let codeViewport = max(120, columnWidth - gutterReserve)
        let estimatedWidth = CGFloat(maxChars) * charAdvance + 48
        return max(0, (estimatedWidth - codeViewport).rounded(.up))
    }

    @ViewBuilder
    private func sideBySideHorizontalScrollbar(
        offset: Binding<CGFloat>,
        maxOverflow: CGFloat,
        viewportWidth: CGFloat,
        palette: OrbitPalette
    ) -> some View {
        GeometryReader { geo in
            let trackWidth = max(40, geo.size.width - 16)
            let totalSpan = max(viewportWidth, viewportWidth + maxOverflow)
            let thumbWidth = max(32, trackWidth * (viewportWidth / totalSpan))
            let travel = max(1, trackWidth - thumbWidth)
            let fraction = maxOverflow > 0 ? min(1, max(0, offset.wrappedValue / maxOverflow)) : 0
            let thumbX = travel * fraction

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(palette.subtleFill)
                    .frame(width: trackWidth, height: 6)

                Capsule()
                    .fill(palette.borderStrong)
                    .frame(width: thumbWidth, height: 6)
                    .offset(x: thumbX)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let localX = min(max(0, value.location.x - 8 - thumbWidth / 2), travel)
                        offset.wrappedValue = (localX / travel) * maxOverflow
                    }
            )
        }
        .frame(height: 16)
        .background(palette.drawer)
    }

    // MARK: - Responsive File Action Header (M4.8)

    @ViewBuilder
    private func fileActionHeader(
        file: FfiDiffFile,
        review: FfiGitReview?,
        scopeKey: String,
        isViewed: Bool,
        isCollapsible: Bool,
        isCollapsed: Bool,
        inspectorWidth: CGFloat,
        palette: OrbitPalette
    ) -> some View {
        let isUntracked = Self.isUntrackedPath(file.path, in: review)
        let isNarrow = inspectorWidth < 450

        HStack(spacing: 6) {
            if isCollapsible {
                Button {
                    if isCollapsed {
                        collapsedFilePaths.remove(file.path)
                    } else {
                        collapsedFilePaths.insert(file.path)
                    }
                } label: {
                    Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 14, height: 14)
                }
                .buttonStyle(.plain)
            }

            Image(systemName: OrbitFileTreeModel.sfSymbolName(forFilename: OrbitPathLogic.basename(file.path)))
                .font(.system(size: 11))
                .foregroundStyle(palette.fgMuted)

            Text(OrbitPathLogic.shortPath(file.path))
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
                .layoutPriority(1)

            if isUntracked {
                Text(OrbitL10n.tr("Untracked"))
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.warning)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(palette.warning.opacity(0.15), in: Capsule())
                    .fixedSize()
            }

            Spacer(minLength: 4)

            // Viewed Checkmark (`GIT-03`)
            Button {
                var set = store.workbench.viewedDiffPathsByScopeKey[scopeKey] ?? []
                if isViewed {
                    set.remove(file.path)
                } else {
                    set.insert(file.path)
                    if isCollapsible {
                        collapsedFilePaths.insert(file.path)
                    }
                }
                store.workbench.viewedDiffPathsByScopeKey[scopeKey] = set
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: isViewed ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 11))
                    if !isNarrow {
                        Text(OrbitL10n.tr("Viewed"))
                            .font(.system(size: 11, weight: .medium))
                    }
                }
                .foregroundStyle(isViewed ? palette.direct : palette.fgMuted)
                .padding(.horizontal, 6)
                .frame(height: 22)
                .background(isViewed ? palette.direct.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 5))
            }
            .buttonStyle(.plain)
            .help(OrbitL10n.tr("Mark file as viewed"))

            if isNarrow {
                if reviewScope == .workingTree {
                    if showStaged {
                        OrbitMacPillButton(title: OrbitL10n.tr("Unstage"), systemImage: "minus.circle") {
                            unstagePaths([file.path])
                        }
                        .disabled(isMutating)
                    } else {
                        OrbitMacPillButton(title: OrbitL10n.tr("Stage"), systemImage: "plus.circle") {
                            stagePaths([file.path])
                        }
                        .disabled(isMutating)
                    }
                }

                Menu {
                    Button {
                        store.openFileAtLocation(path: file.path)
                    } label: {
                        Label(OrbitL10n.tr("Open in Editor"), systemImage: "pencil")
                    }
                    Button {
                        askBtwAboutFile(file)
                    } label: {
                        Label(OrbitL10n.tr("Ask /btw about File"), systemImage: "bubble.left.and.text.bubble.right")
                    }
                    if reviewScope == .workingTree && !showStaged {
                        Divider()
                        Button(role: .destructive) {
                            pendingDiscardFile = (path: file.path, isUntracked: isUntracked)
                        } label: {
                            Label(OrbitL10n.tr("Discard Changes…"), systemImage: "arrow.uturn.backward")
                        }
                        .disabled(isMutating)
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgSecondary)
                        .frame(width: 24, height: 24)
                        .background(palette.subtleFill.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
            } else {
                OrbitMacPillButton(title: OrbitL10n.tr("Edit"), systemImage: "pencil") {
                    store.openFileAtLocation(path: file.path)
                }

                if reviewScope == .workingTree {
                    if showStaged {
                        OrbitMacPillButton(title: OrbitL10n.tr("Unstage"), systemImage: "minus.circle") {
                            unstagePaths([file.path])
                        }
                        .disabled(isMutating)
                    } else {
                        OrbitMacPillButton(title: OrbitL10n.tr("Stage"), systemImage: "plus.circle") {
                            stagePaths([file.path])
                        }
                        .disabled(isMutating)

                        OrbitMacPillButton(title: OrbitL10n.tr("Discard"), systemImage: "arrow.uturn.backward", tint: palette.danger) {
                            pendingDiscardFile = (path: file.path, isUntracked: isUntracked)
                        }
                        .disabled(isMutating)
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(palette.elevated.opacity(0.75))
    }

    // MARK: - Cache Pre-computation (Hunks, Intraline Spans, Side-by-Side Rows)

    private func ensureDiffArtifactsCached(for lines: [FfiDiffLine], cacheKey: String, includeSideBySide: Bool) async {
        let needsHunks = renderCache.cachedHunks(forKey: cacheKey) == nil
        let needsIntraline = renderCache.cachedIntralineSpans(forKey: cacheKey) == nil
        let needsSbs = includeSideBySide && renderCache.cachedSideBySideRows(forKey: cacheKey) == nil
        let needsMaxChars = renderCache.cachedMaxLineChars(forKey: cacheKey) == nil
        guard needsHunks || needsIntraline || needsSbs || needsMaxChars else { return }

        if lines.count <= 1_000 {
            if needsHunks {
                let parsed = OrbitGitPatch.extractFileHunks(lines: OrbitReviewAdapters.toGitDiffLines(lines))
                renderCache.storeHunks(parsed, forKey: cacheKey)
            }
            if needsIntraline {
                renderCache.storeIntralineSpans(OrbitDiffIntralineLogic.pairIntralineSpans(for: lines), forKey: cacheKey)
            }
            if needsSbs {
                renderCache.storeSideBySideRows(OrbitSideBySideDiffBuilder.buildRows(from: lines), forKey: cacheKey)
            }
            if needsMaxChars {
                let maxChars = lines.reduce(0) { max($0, $1.content.count) }
                renderCache.storeMaxLineChars(maxChars, forKey: cacheKey)
            }
            renderCacheRevision &+= 1
        } else {
            let worker = Task.detached(priority: .userInitiated) {
                let parsedHunks: [OrbitDiffHunk]? = needsHunks
                    ? OrbitGitPatch.extractFileHunks(lines: OrbitReviewAdapters.toGitDiffLines(lines))
                    : nil
                let intraline: [Int: [OrbitDiffIntralineSpan]]? = needsIntraline
                    ? OrbitDiffIntralineLogic.pairIntralineSpans(for: lines)
                    : nil
                let sbsRows: [OrbitSideBySideDiffRow]? = needsSbs
                    ? OrbitSideBySideDiffBuilder.buildRows(from: lines)
                    : nil
                let maxChars: Int? = needsMaxChars
                    ? lines.reduce(0) { max($0, $1.content.count) }
                    : nil
                return (parsedHunks, intraline, sbsRows, maxChars)
            }
            let (parsedHunks, intraline, sbsRows, maxChars) = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled else { return }
            if let parsedHunks { renderCache.storeHunks(parsedHunks, forKey: cacheKey) }
            if let intraline { renderCache.storeIntralineSpans(intraline, forKey: cacheKey) }
            if let sbsRows { renderCache.storeSideBySideRows(sbsRows, forKey: cacheKey) }
            if let maxChars { renderCache.storeMaxLineChars(maxChars, forKey: cacheKey) }
            renderCacheRevision &+= 1
        }
    }

    // MARK: - Expandable Hidden Context Gap Action (M4.5)

    private func expandContextGap(
        gap: OrbitDiffContextGap,
        gapId: String,
        file: FfiDiffFile,
        wsKey: String,
        review: FfiGitReview?,
        showAll: Bool
    ) {
        let currentRevealed = expandedGapLinesById[gapId] ?? 0
        let targetRevealed = showAll
            ? gap.totalHiddenLines
            : min(gap.totalHiddenLines, currentRevealed + 20)
        let textKey = fileTextCacheKey(for: file, wsKey: wsKey, review: review)

        if renderCache.cachedWorkspaceFileLines(forKey: textKey) != nil {
            expandedGapLinesById[gapId] = targetRevealed
            return
        }

        guard !loadingGapIds.contains(gapId) else { return }
        loadingGapIds.insert(gapId)
        Task { @MainActor in
            defer { loadingGapIds.remove(gapId) }
            guard let text = await store.readWorkspaceFileText(path: file.path), !text.isEmpty else {
                store.showToast(OrbitL10n.tr("Full file context unavailable"), style: .info)
                return
            }
            let splitLines = OrbitDiffContextGapLogic.splitWorkspaceFileLines(text)
            renderCache.storeWorkspaceFileLines(splitLines, forKey: textKey)
            expandedGapLinesById[gapId] = targetRevealed
            renderCacheRevision &+= 1
        }
    }

    @ViewBuilder
    private func contextGapExpansionBar(
        gap: OrbitDiffContextGap,
        gapId: String,
        remainingHidden: Int,
        file: FfiDiffFile,
        wsKey: String,
        review: FfiGitReview?,
        palette: OrbitPalette
    ) -> some View {
        let isLoading = loadingGapIds.contains(gapId)

        HStack(spacing: 8) {
            if isLoading {
                ProgressView().controlSize(.mini)
            } else {
                Image(systemName: "arrow.up.and.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
            }

            if remainingHidden > 20 {
                Button {
                    expandContextGap(gap: gap, gapId: gapId, file: file, wsKey: wsKey, review: review, showAll: false)
                } label: {
                    Text(OrbitL10n.tr("Expand 20 lines"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.accentSky)
                }
                .buttonStyle(.plain)
                .disabled(isLoading)

                Text("·")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgFaint)
            }

            Button {
                expandContextGap(gap: gap, gapId: gapId, file: file, wsKey: wsKey, review: review, showAll: true)
            } label: {
                Text(OrbitL10n.fmt("Show all %d hidden lines", remainingHidden))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
            }
            .buttonStyle(.plain)
            .disabled(isLoading)

            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(palette.drawer.opacity(0.85))
    }

    // MARK: - Unified Diff Renderer (Cached Hunks, Syntax + Intraline, O(1) Comments/Patrol, Context Gaps, Equatable Rows)

    @ViewBuilder
    private func unifiedDiffBody(
        file: FfiDiffFile,
        review: FfiGitReview?,
        wsKey: String,
        cacheKey: String,
        identityKey: String,
        scopeKey: String,
        commentsByLineKey: [String: [OrbitReviewCommentDraft]],
        patrolFindings: [OrbitPatrolFinding],
        findMatchesByFileLine: [String: [OrbitDiffFindMatch]],
        activeFindMatchId: String?,
        palette: OrbitPalette
    ) -> some View {
        let _ = renderCacheRevision
        let hunksByHeaderIndex = renderCache.cachedHunks(forKey: cacheKey) ?? [:]
        let gapsByHeaderIndex = renderCache.cachedGaps(forKey: cacheKey)
        let intralineByLineIndex = renderCache.cachedIntralineSpans(forKey: cacheKey) ?? [:]
        let patrolByLineIndex = OrbitDiffInlineIndexing.indexPatrolFindingsByLineIndex(patrolFindings, for: file)
        let fileExt = (file.path as NSString).pathExtension
        let isUntracked = Self.isUntrackedPath(file.path, in: review)
        let textKey = fileTextCacheKey(for: file, wsKey: wsKey, review: review)
        let fullFileLines = renderCache.cachedWorkspaceFileLines(forKey: textKey) ?? []
        let codeSize = diffCodeFontSize

        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(file.lines.indices, id: \.self) { idx in
                if file.lines.indices.contains(idx) {
                    let line = file.lines[idx]
                    if line.kind == .hunkHeader {
                        // Expandable Hidden Context Gap before this hunk (`M4.5`)
                        if !isUntracked, let gap = gapsByHeaderIndex[idx] {
                            let gapId = "\(cacheKey)::gap::\(gap.hunkIndex)"
                            let revealedCount = expandedGapLinesById[gapId] ?? 0
                            let remaining = max(0, gap.totalHiddenLines - revealedCount)
                            let revealedLines = OrbitDiffContextGapLogic.sliceRevealedLines(
                                gap: gap,
                                revealedCount: revealedCount,
                                fullFileLines: fullFileLines
                            )

                            if gap.isLeadingGap && remaining > 0 {
                                contextGapExpansionBar(
                                    gap: gap,
                                    gapId: gapId,
                                    remainingHidden: remaining,
                                    file: file,
                                    wsKey: wsKey,
                                    review: review,
                                    palette: palette
                                )
                            }

                            ForEach(Array(revealedLines.enumerated()), id: \.offset) { rOffset, ctxLine in
                                let syntheticIdx = -(gap.hunkIndex * 100_000 + rOffset + 1)
                                let styled = renderCache.styledAttributedLine(
                                    fileCacheKey: "\(cacheKey)::ctx::\(gap.hunkIndex)",
                                    lineIndex: rOffset,
                                    line: ctxLine,
                                    fileExtension: fileExt,
                                    prefix: " ",
                                    intralineSpans: [],
                                    findMatches: [],
                                    activeFindMatchId: nil,
                                    codeFontSize: codeSize,
                                    palette: palette
                                )
                                OrbitUnifiedDiffLineRow(
                                    filePath: file.path,
                                    lineIndex: syntheticIdx,
                                    line: ctxLine,
                                    prefix: " ",
                                    attributedContent: styled,
                                    codeFontSize: codeSize,
                                    wrapLines: wrapLines,
                                    isSelectedForComment: false,
                                    isActiveFindMatch: false,
                                    hasFindMatch: false,
                                    isExpandedContext: true,
                                    palette: palette,
                                    onAction: { action in
                                        handleRowAction(action, file: file)
                                    }
                                )
                                .equatable()
                            }

                            if !gap.isLeadingGap && remaining > 0 {
                                contextGapExpansionBar(
                                    gap: gap,
                                    gapId: gapId,
                                    remainingHidden: remaining,
                                    file: file,
                                    wsKey: wsKey,
                                    review: review,
                                    palette: palette
                                )
                            }
                        }

                        if let hunk = hunksByHeaderIndex[idx] {
                            hunkHeaderRow(
                                filePath: file.path,
                                hunk: hunk,
                                headerText: line.content,
                                palette: palette
                            )
                            .id(OrbitDiffFindLogic.unifiedRowAnchorId(filePath: file.path, lineIndex: idx))
                        } else {
                            Text(line.content)
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(palette.accentSky)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(palette.accentSky.opacity(0.08))
                                .id(OrbitDiffFindLogic.unifiedRowAnchorId(filePath: file.path, lineIndex: idx))
                        }
                    } else {
                        let lineSide: OrbitDiffSide = line.kind == .removed ? .old : .new
                        let lineNum: Int? = (lineSide == .old ? line.oldLine : line.newLine).map(Int.init)
                        let matchingComments: [OrbitReviewCommentDraft] = {
                            guard let lineNum else { return [] }
                            let key = OrbitDiffInlineIndexing.commentLineKey(
                                path: file.path,
                                side: lineSide,
                                lineNumber: lineNum
                            )
                            return commentsByLineKey[key] ?? []
                        }()
                        let linePatrolFindings = patrolByLineIndex[idx] ?? []
                        let isSelectedForComment = activeCommentAnchor?.contains(
                            path: file.path,
                            side: lineSide,
                            lineIndex: idx
                        ) == true
                        let isCommentEditorOpen = activeCommentAnchor?.path == file.path
                            && activeCommentAnchor?.side == lineSide
                            && activeCommentAnchor?.maxLineIndex == idx

                        let lineMatches = findMatchesByFileLine["\(file.path)::\(idx)"] ?? []
                        let isActiveMatchRow = activeFindMatchId != nil
                            && lineMatches.contains(where: { $0.id == activeFindMatchId })

                        let styled = renderCache.styledAttributedLine(
                            fileCacheKey: cacheKey,
                            lineIndex: idx,
                            line: line,
                            fileExtension: fileExt,
                            prefix: prefixChar(for: line.kind),
                            intralineSpans: intralineByLineIndex[idx] ?? [],
                            findMatches: lineMatches,
                            activeFindMatchId: activeFindMatchId,
                            codeFontSize: codeSize,
                            palette: palette
                        )

                        OrbitUnifiedDiffLineRow(
                            filePath: file.path,
                            lineIndex: idx,
                            line: line,
                            prefix: prefixChar(for: line.kind),
                            attributedContent: styled,
                            codeFontSize: codeSize,
                            wrapLines: wrapLines,
                            isSelectedForComment: isSelectedForComment,
                            isActiveFindMatch: isActiveMatchRow,
                            hasFindMatch: !lineMatches.isEmpty,
                            isExpandedContext: false,
                            palette: palette,
                            onAction: { action in
                                handleRowAction(action, file: file)
                            }
                        )
                        .equatable()
                        .id(OrbitDiffFindLogic.unifiedRowAnchorId(filePath: file.path, lineIndex: idx))

                        // Inline Patrol Findings directly beneath matching diff lines (`M4.6`)
                        ForEach(linePatrolFindings) { finding in
                            inlinePatrolFindingRow(finding: finding, palette: palette)
                        }

                        // Saved inline comments (`O(1)` lookup)
                        ForEach(matchingComments) { comment in
                            inlineSavedCommentRow(comment: comment, scopeKey: scopeKey, palette: palette)
                        }

                        // Inline comment composer anchored at range end
                        if isCommentEditorOpen, let anchor = activeCommentAnchor {
                            inlineCommentEditorRow(anchor: anchor, scopeKey: scopeKey, palette: palette)
                        }
                    }
                }
            }
        }
        .id(identityKey)
        .padding(.vertical, 6)
        .task(id: "uni::\(cacheKey)") {
            await ensureDiffArtifactsCached(for: file.lines, cacheKey: cacheKey, includeSideBySide: false)
        }
    }

    // MARK: - Side-by-Side Diff Renderer (Fixed Equal Columns, Synced Horizontal Scroll, Full Parity, Equatable Rows)

    @ViewBuilder
    private func sideBySideDiffBody(
        file: FfiDiffFile,
        review: FfiGitReview?,
        wsKey: String,
        cacheKey key: String,
        identityKey: String,
        scopeKey: String,
        commentsByLineKey: [String: [OrbitReviewCommentDraft]],
        patrolFindings: [OrbitPatrolFinding],
        findMatchesByFileLine: [String: [OrbitDiffFindMatch]],
        activeFindMatchId: String?,
        columnWidth: CGFloat,
        horizontalOffset: CGFloat,
        palette: OrbitPalette
    ) -> some View {
        let _ = renderCacheRevision
        let hunksByHeaderIndex = renderCache.cachedHunks(forKey: key) ?? [:]
        let gapsByHeaderIndex = renderCache.cachedGaps(forKey: key)
        let intralineByLineIndex = renderCache.cachedIntralineSpans(forKey: key) ?? [:]
        let cachedRows = renderCache.cachedSideBySideRows(forKey: key)
        let patrolByLineIndex = OrbitDiffInlineIndexing.indexPatrolFindingsByLineIndex(patrolFindings, for: file)
        let fileExt = (file.path as NSString).pathExtension
        let isUntracked = Self.isUntrackedPath(file.path, in: review)
        let textKey = fileTextCacheKey(for: file, wsKey: wsKey, review: review)
        let fullFileLines = renderCache.cachedWorkspaceFileLines(forKey: textKey) ?? []
        let codeSize = diffCodeFontSize
        let totalRowWidth = columnWidth * 2 + 1

        Group {
            if cachedRows == nil && !file.lines.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(OrbitL10n.tr("Formatting side-by-side diff…"))
                        .font(.system(size: 13))
                        .foregroundStyle(palette.fgMuted)
                }
                .padding(16)
                .frame(width: totalRowWidth, alignment: .leading)
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(cachedRows ?? []) { row in
                        if row.isHunkHeader {
                            if !isUntracked, let gap = gapsByHeaderIndex[row.sourceLineIndex] {
                                let gapId = "\(key)::gap::\(gap.hunkIndex)"
                                let revealedCount = expandedGapLinesById[gapId] ?? 0
                                let remaining = max(0, gap.totalHiddenLines - revealedCount)
                                let revealedLines = OrbitDiffContextGapLogic.sliceRevealedLines(
                                    gap: gap,
                                    revealedCount: revealedCount,
                                    fullFileLines: fullFileLines
                                )

                                if gap.isLeadingGap && remaining > 0 {
                                    contextGapExpansionBar(
                                        gap: gap,
                                        gapId: gapId,
                                        remainingHidden: remaining,
                                        file: file,
                                        wsKey: wsKey,
                                        review: review,
                                        palette: palette
                                    )
                                    .frame(width: totalRowWidth, alignment: .leading)
                                }

                                ForEach(Array(revealedLines.enumerated()), id: \.offset) { rOffset, ctxLine in
                                    let ctxRow = OrbitSideBySideDiffRow(
                                        id: -(gap.hunkIndex * 100_000 + rOffset + 1),
                                        leftLine: ctxLine,
                                        rightLine: ctxLine,
                                        sourceLineIndex: -(gap.hunkIndex * 100_000 + rOffset + 1),
                                        leftSourceIndex: nil,
                                        rightSourceIndex: nil
                                    )
                                    let styled = renderCache.styledAttributedLine(
                                        fileCacheKey: "\(key)::sbs-ctx::\(gap.hunkIndex)",
                                        lineIndex: rOffset,
                                        line: ctxLine,
                                        fileExtension: fileExt,
                                        prefix: "",
                                        intralineSpans: [],
                                        findMatches: [],
                                        activeFindMatchId: nil,
                                        codeFontSize: codeSize,
                                        palette: palette
                                    )
                                    OrbitSideBySideDiffLineRow(
                                        filePath: file.path,
                                        row: ctxRow,
                                        leftAttributed: styled,
                                        rightAttributed: styled,
                                        columnWidth: columnWidth,
                                        horizontalOffset: horizontalOffset,
                                        codeFontSize: codeSize,
                                        wrapLines: wrapLines,
                                        isLeftSelectedForComment: false,
                                        isRightSelectedForComment: false,
                                        isLeftActiveFindMatch: false,
                                        isRightActiveFindMatch: false,
                                        isExpandedContext: true,
                                        palette: palette,
                                        onAction: { action in
                                            handleRowAction(action, file: file)
                                        }
                                    )
                                    .equatable()
                                }

                                if !gap.isLeadingGap && remaining > 0 {
                                    contextGapExpansionBar(
                                        gap: gap,
                                        gapId: gapId,
                                        remainingHidden: remaining,
                                        file: file,
                                        wsKey: wsKey,
                                        review: review,
                                        palette: palette
                                    )
                                    .frame(width: totalRowWidth, alignment: .leading)
                                }
                            }

                            if let header = row.headerText,
                               let hunk = hunksByHeaderIndex[row.sourceLineIndex]
                            {
                                hunkHeaderRow(filePath: file.path, hunk: hunk, headerText: header, palette: palette)
                                    .frame(width: totalRowWidth, alignment: .leading)
                                    .id(OrbitDiffFindLogic.sideBySideRowAnchorId(filePath: file.path, rowId: row.id))
                            } else {
                                Text(row.headerText ?? "")
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(palette.accentSky)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .frame(width: totalRowWidth, alignment: .leading)
                                    .background(palette.accentSky.opacity(0.08))
                                    .id(OrbitDiffFindLogic.sideBySideRowAnchorId(filePath: file.path, rowId: row.id))
                            }
                        } else {
                            let leftIdx = row.leftSourceIndex
                            let rightIdx = row.rightSourceIndex

                            let leftMatches = leftIdx.flatMap { findMatchesByFileLine["\(file.path)::\($0)"] } ?? []
                            let rightMatches = rightIdx.flatMap { findMatchesByFileLine["\(file.path)::\($0)"] } ?? []
                            let isLeftActiveFind = activeFindMatchId != nil
                                && leftMatches.contains(where: { $0.id == activeFindMatchId })
                            let isRightActiveFind = activeFindMatchId != nil
                                && rightMatches.contains(where: { $0.id == activeFindMatchId })

                            let leftStyled: AttributedString? = row.leftLine.map { lLine in
                                renderCache.styledAttributedLine(
                                    fileCacheKey: key,
                                    lineIndex: leftIdx ?? row.id,
                                    line: lLine,
                                    fileExtension: fileExt,
                                    prefix: "",
                                    intralineSpans: leftIdx.flatMap { intralineByLineIndex[$0] } ?? [],
                                    findMatches: leftMatches,
                                    activeFindMatchId: activeFindMatchId,
                                    codeFontSize: codeSize,
                                    palette: palette
                                )
                            }
                            let rightStyled: AttributedString? = row.rightLine.map { rLine in
                                renderCache.styledAttributedLine(
                                    fileCacheKey: key,
                                    lineIndex: rightIdx ?? row.id,
                                    line: rLine,
                                    fileExtension: fileExt,
                                    prefix: "",
                                    intralineSpans: rightIdx.flatMap { intralineByLineIndex[$0] } ?? [],
                                    findMatches: rightMatches,
                                    activeFindMatchId: activeFindMatchId,
                                    codeFontSize: codeSize,
                                    palette: palette
                                )
                            }

                            let isLeftSelected = leftIdx.map {
                                activeCommentAnchor?.contains(path: file.path, side: .old, lineIndex: $0) == true
                            } ?? false
                            let isRightSelected = rightIdx.map {
                                activeCommentAnchor?.contains(path: file.path, side: .new, lineIndex: $0) == true
                            } ?? false

                            let rowComments: [OrbitReviewCommentDraft] = collectSideBySideRowComments(
                                filePath: file.path,
                                row: row,
                                commentsByLineKey: commentsByLineKey
                            )
                            let rowPatrolFindings: [OrbitPatrolFinding] = collectSideBySidePatrolFindings(
                                leftIdx: leftIdx,
                                rightIdx: rightIdx,
                                patrolByLineIndex: patrolByLineIndex
                            )
                            let isCommentEditorOpen: Bool = {
                                guard let anchor = activeCommentAnchor, anchor.path == file.path else { return false }
                                if anchor.side == .old, let lIdx = leftIdx, anchor.maxLineIndex == lIdx {
                                    return true
                                }
                                if anchor.side == .new, let rIdx = rightIdx, anchor.maxLineIndex == rIdx {
                                    return true
                                }
                                return false
                            }()

                            OrbitSideBySideDiffLineRow(
                                filePath: file.path,
                                row: row,
                                leftAttributed: leftStyled,
                                rightAttributed: rightStyled,
                                columnWidth: columnWidth,
                                horizontalOffset: horizontalOffset,
                                codeFontSize: codeSize,
                                wrapLines: wrapLines,
                                isLeftSelectedForComment: isLeftSelected,
                                isRightSelectedForComment: isRightSelected,
                                isLeftActiveFindMatch: isLeftActiveFind,
                                isRightActiveFindMatch: isRightActiveFind,
                                isExpandedContext: false,
                                palette: palette,
                                onAction: { action in
                                    handleRowAction(action, file: file)
                                }
                            )
                            .equatable()
                            .id(OrbitDiffFindLogic.sideBySideRowAnchorId(filePath: file.path, rowId: row.id))

                            ForEach(rowPatrolFindings) { finding in
                                inlinePatrolFindingRow(finding: finding, palette: palette)
                                    .frame(width: totalRowWidth, alignment: .leading)
                            }

                            ForEach(rowComments) { comment in
                                inlineSavedCommentRow(comment: comment, scopeKey: scopeKey, palette: palette)
                                    .frame(width: totalRowWidth, alignment: .leading)
                            }

                            if isCommentEditorOpen, let anchor = activeCommentAnchor {
                                inlineCommentEditorRow(anchor: anchor, scopeKey: scopeKey, palette: palette)
                                    .frame(width: totalRowWidth, alignment: .leading)
                            }
                        }
                    }
                }
                .id(identityKey)
                .padding(.vertical, 6)
            }
        }
        .task(id: "sbs::\(key)") {
            await ensureDiffArtifactsCached(for: file.lines, cacheKey: key, includeSideBySide: true)
        }
    }

    private func collectSideBySideRowComments(
        filePath: String,
        row: OrbitSideBySideDiffRow,
        commentsByLineKey: [String: [OrbitReviewCommentDraft]]
    ) -> [OrbitReviewCommentDraft] {
        var result: [OrbitReviewCommentDraft] = []
        var seen: Set<String> = []
        if let oldNum = row.leftLine?.oldLine.map(Int.init) {
            let key = OrbitDiffInlineIndexing.commentLineKey(path: filePath, side: .old, lineNumber: oldNum)
            for item in commentsByLineKey[key] ?? [] where seen.insert(item.id).inserted {
                result.append(item)
            }
        }
        if let newNum = row.rightLine?.newLine.map(Int.init) {
            let key = OrbitDiffInlineIndexing.commentLineKey(path: filePath, side: .new, lineNumber: newNum)
            for item in commentsByLineKey[key] ?? [] where seen.insert(item.id).inserted {
                result.append(item)
            }
        }
        return result
    }

    private func collectSideBySidePatrolFindings(
        leftIdx: Int?,
        rightIdx: Int?,
        patrolByLineIndex: [Int: [OrbitPatrolFinding]]
    ) -> [OrbitPatrolFinding] {
        var result: [OrbitPatrolFinding] = []
        var seen: Set<String> = []
        if let rIdx = rightIdx {
            for f in patrolByLineIndex[rIdx] ?? [] where seen.insert(f.id).inserted {
                result.append(f)
            }
        }
        if let lIdx = leftIdx, lIdx != rightIdx {
            for f in patrolByLineIndex[lIdx] ?? [] where seen.insert(f.id).inserted {
                result.append(f)
            }
        }
        return result
    }

    private func handleRowAction(_ action: OrbitDiffRowAction, file: FfiDiffFile) {
        switch action {
        case let .comment(filePath, lineIndex, side, lineNumber, isShift):
            let previous = activeCommentAnchor
            let nextAnchor = OrbitDiffCommentRangeLogic.selectLine(
                existing: previous,
                filePath: filePath,
                lines: file.lines,
                lineIndex: lineIndex,
                side: side,
                lineNumber: lineNumber,
                isShiftHeld: isShift
            )
            let isExtending = isShift && previous?.path == filePath && previous?.side == side
            activeCommentAnchor = nextAnchor
            if !isExtending {
                inlineCommentDraftText = ""
            }

        case let .quote(filePath, lineNumber, prefix, content):
            let rangeStr = lineNumber.map { "L\($0)" } ?? ""
            store.attachDiffQuoteToComposer(
                path: filePath,
                lineRange: rangeStr,
                snippet: prefix + content
            )

        case let .askBtw(filePath, lineNumber, prefix, content):
            let loc = lineNumber.map { "\(filePath):L\($0)" } ?? filePath
            store.openSideQuestionWithContext(
                title: "/btw",
                contextSnippet: "\(loc)\n\(prefix)\(content)"
            )
        }
    }

    // MARK: - Hunk Header Row

    @ViewBuilder
    private func hunkHeaderRow(
        filePath: String,
        hunk: OrbitDiffHunk,
        headerText: String,
        palette: OrbitPalette
    ) -> some View {
        HStack(spacing: 6) {
            Text(headerText)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(palette.accentSky)
                .lineLimit(1)

            Spacer(minLength: 8)

            if reviewScope == .workingTree && !hunk.truncated {
                if showStaged {
                    Button {
                        applyHunk(filePath: filePath, hunk: hunk, reverse: true, cached: true)
                    } label: {
                        Label(OrbitL10n.tr("Unstage Hunk"), systemImage: "minus.circle")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(isMutating)
                } else {
                    Button {
                        applyHunk(filePath: filePath, hunk: hunk, reverse: false, cached: true)
                    } label: {
                        Label(OrbitL10n.tr("Stage Hunk"), systemImage: "plus.circle")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(isMutating)

                    Button {
                        pendingDiscardHunk = (path: filePath, hunk: hunk)
                    } label: {
                        Label(OrbitL10n.tr("Discard"), systemImage: "arrow.uturn.backward")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .tint(palette.danger)
                    .disabled(isMutating)
                }
            }

            Button {
                let snippet = OrbitReviewAdapters.hunkTextSnippet(filePath: filePath, hunk: hunk)
                store.openSideQuestionWithContext(title: "/btw", contextSnippet: snippet)
            } label: {
                Image(systemName: "bubble.left.and.text.bubble.right")
                    .font(.system(size: 10))
                    .foregroundStyle(palette.fgMuted)
            }
            .buttonStyle(.plain)
            .help(OrbitL10n.tr("Ask /btw about this hunk"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.accentSky.opacity(0.09))
    }

    // MARK: - Inline Patrol Finding Row (M4.6)

    @ViewBuilder
    private func inlinePatrolFindingRow(
        finding: OrbitPatrolFinding,
        palette: OrbitPalette
    ) -> some View {
        let isExpanded = expandedPatrolFindingIds.contains(finding.id)
        let sevColor: Color = {
            switch finding.severity {
            case .p0: return palette.danger
            case .p1: return palette.warning
            case .p2: return palette.accentSky
            }
        }()
        let lineTag = OrbitPatrolReportModel.formatLineRange(startLine: finding.startLine, endLine: finding.endLine)

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Button {
                    if isExpanded {
                        expandedPatrolFindingIds.remove(finding.id)
                    } else {
                        expandedPatrolFindingIds.insert(finding.id)
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)

                        HStack(spacing: 3) {
                            Image(systemName: "shield.lefthalf.filled")
                                .font(.system(size: 10))
                            Text("\(finding.severity.rawValue) · \(finding.category.displayLabel)")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                        }
                        .foregroundStyle(sevColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(sevColor.opacity(0.16), in: Capsule())

                        Text(lineTag)
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(palette.fgFaint)

                        Text(finding.title)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(isExpanded ? 3 : 1)
                    }
                }
                .buttonStyle(.plain)

                Spacer(minLength: 6)

                Button {
                    let prompt = OrbitPatrolReportModel.formatPatrolFixPrompt(finding: finding)
                    store.sendPromptTextToComposer(prompt, autoSubmit: false)
                    store.showToast(OrbitL10n.tr("Sent Patrol fix prompt to Composer"), style: .info)
                } label: {
                    Label(OrbitL10n.tr("Fix with Agent"), systemImage: "sparkles")
                        .font(.system(size: 10, weight: .semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
                .tint(sevColor)
            }

            if isExpanded {
                if !finding.summary.isEmpty {
                    Text(finding.summary)
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if !finding.evidence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(finding.evidence)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgPrimary)
                        .padding(6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(palette.code, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .textSelection(.enabled)
                }

                if !finding.suggestedFix.isEmpty {
                    Text("\(OrbitL10n.tr("Suggested fix:")) \(finding.suggestedFix)")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(sevColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(sevColor.opacity(0.32), lineWidth: 0.75)
        )
        .padding(.horizontal, 12)
        .padding(.vertical, 3)
    }

    // MARK: - Inline Diff Comments UI (Single & Multi-Line Range `M4.4`)

    @ViewBuilder
    private func inlineCommentEditorRow(
        anchor: OrbitInlineCommentAnchor,
        scopeKey: String,
        palette: OrbitPalette
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "text.bubble")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.accentSky)
                Text(
                    OrbitGitCollabLogic.formatPathLineRange(
                        path: anchor.path,
                        startLine: anchor.startLine,
                        endLine: anchor.endLine,
                        side: anchor.side
                    )
                )
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(palette.fgPrimary)

                if anchor.isMultiLine {
                    Text(OrbitL10n.fmt("%d lines", anchor.lineCount))
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(palette.accentSky)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(palette.accentSky.opacity(0.16), in: Capsule())
                } else {
                    Text(OrbitL10n.tr("⇧Click another line for range"))
                        .font(.system(size: 10))
                        .foregroundStyle(palette.fgFaint)
                }

                Spacer()
            }

            TextField(OrbitL10n.tr("Add review comment for agent…"), text: $inlineCommentDraftText)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 13))
                .onSubmit { saveInlineComment(anchor: anchor, scopeKey: scopeKey) }

            HStack(spacing: 6) {
                Spacer()
                Button(OrbitL10n.tr("Cancel")) {
                    activeCommentAnchor = nil
                    inlineCommentDraftText = ""
                }
                .controlSize(.mini)
                Button(OrbitL10n.tr("Add Comment")) {
                    saveInlineComment(anchor: anchor, scopeKey: scopeKey)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
                .disabled(inlineCommentDraftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(10)
        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(palette.accentSky.opacity(0.45), lineWidth: 0.75)
        )
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func inlineSavedCommentRow(
        comment: OrbitReviewCommentDraft,
        scopeKey: String,
        palette: OrbitPalette
    ) -> some View {
        let rangeBadge: String? = {
            if let s = comment.startLine, let e = comment.endLine, e > s {
                return "L\(s)-L\(e)"
            }
            return nil
        }()

        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "text.bubble.fill")
                .font(.system(size: 10))
                .foregroundStyle(palette.accentSky)
                .padding(.top, 2)

            if let rangeBadge {
                Text(rangeBadge)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.accentSky)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(palette.accentSky.opacity(0.14), in: Capsule())
            }

            Text(comment.comment)
                .font(.system(size: 13))
                .foregroundStyle(palette.fgPrimary)
                .fixedSize(horizontal: false, vertical: true)

            Spacer()

            Button {
                var list = store.workbench.reviewCommentsByScopeKey[scopeKey] ?? []
                list.removeAll { $0.id == comment.id }
                store.workbench.reviewCommentsByScopeKey[scopeKey] = list
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 10))
                    .foregroundStyle(palette.fgFaint)
            }
            .buttonStyle(.plain)
            .help(OrbitL10n.tr("Remove Comment"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(palette.accentSky.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .padding(.horizontal, 12)
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func inlineCommentsBatchBar(
        comments: [OrbitReviewCommentDraft],
        scopeKey: String,
        palette: OrbitPalette
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "text.bubble.fill")
                .font(.system(size: 11))
                .foregroundStyle(palette.accentSky)
            Text(OrbitL10n.fmt("%d review comment(s) ready", comments.count))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(palette.fgPrimary)
            Spacer()
            Button(OrbitL10n.tr("Clear")) {
                store.workbench.reviewCommentsByScopeKey[scopeKey] = []
            }
            .controlSize(.mini)

            Button(OrbitL10n.tr("Send to Agent")) {
                let prompt = OrbitGitCollabLogic.formatReviewCommentsPrompt(comments)
                store.sendPromptTextToComposer(prompt, autoSubmit: false)
                store.workbench.reviewCommentsByScopeKey[scopeKey] = []
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.mini)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(palette.accentSky.opacity(0.09))
    }

    private func saveInlineComment(anchor: OrbitInlineCommentAnchor, scopeKey: String) {
        let trimmed = inlineCommentDraftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let draft = OrbitReviewCommentDraft(
            id: UUID().uuidString,
            path: anchor.path,
            side: anchor.side,
            lineNumber: anchor.endLine ?? anchor.startLine,
            startLine: anchor.startLine,
            endLine: anchor.endLine,
            code: anchor.codeSnippet,
            comment: trimmed
        )
        var list = store.workbench.reviewCommentsByScopeKey[scopeKey] ?? []
        list.append(draft)
        store.workbench.reviewCommentsByScopeKey[scopeKey] = list
        activeCommentAnchor = nil
        inlineCommentDraftText = ""
    }

    // MARK: - Empty State & Mutation Actions

    @ViewBuilder
    private func emptyDiffState(palette: OrbitPalette) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "checkmark.circle")
                .font(.system(size: 22))
                .foregroundStyle(palette.direct)
            Text(
                reviewScope == .sessionTurns
                    ? OrbitL10n.tr("No files modified in this session yet")
                    : (showStaged ? OrbitL10n.tr("No staged changes") : OrbitL10n.tr("Working tree clean"))
            )
            .font(.system(size: 13))
            .foregroundStyle(palette.fgMuted)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func stagePaths(_ paths: [String]) {
        isMutating = true
        Task { @MainActor in
            defer { isMutating = false }
            await store.stageGitPaths(paths, all: false)
            await store.refreshGitReview(staged: showStaged)
        }
    }

    private func unstagePaths(_ paths: [String]) {
        isMutating = true
        Task { @MainActor in
            defer { isMutating = false }
            await store.gitUnstagePaths(paths, all: false)
            await store.refreshGitReview(staged: showStaged)
        }
    }

    private func stageAll() {
        isMutating = true
        Task { @MainActor in
            defer { isMutating = false }
            await store.stageGitPaths([], all: true)
            await store.refreshGitReview(staged: showStaged)
        }
    }

    private func unstageAll() {
        isMutating = true
        Task { @MainActor in
            defer { isMutating = false }
            await store.gitUnstagePaths([], all: true)
            await store.refreshGitReview(staged: showStaged)
        }
    }

    private func discardFile(path: String, includeUntracked: Bool) {
        isMutating = true
        Task { @MainActor in
            defer { isMutating = false }
            await store.discardGitFiles([path], includeUntracked: includeUntracked)
            await store.refreshGitReview(staged: showStaged)
        }
    }

    private func applyHunk(filePath: String, hunk: OrbitDiffHunk, reverse: Bool, cached: Bool) {
        isMutating = true
        Task { @MainActor in
            defer { isMutating = false }
            if await store.applyGitHunkPatch(filePath: filePath, hunk: hunk, reverse: reverse, cached: cached) {
                await store.refreshGitReview(staged: showStaged)
            }
        }
    }

    private func prefixChar(for kind: FfiDiffLineKind) -> String {
        switch kind {
        case .added: return "+"
        case .removed: return "-"
        case .context: return " "
        case .hunkHeader, .meta: return ""
        }
    }
}

// MARK: - Equatable 120Hz Unified Diff Line Row (M4.3, M4.4, M4.8)

private struct OrbitUnifiedDiffLineRow: View, Equatable {
    let filePath: String
    let lineIndex: Int
    let line: FfiDiffLine
    let prefix: String
    let attributedContent: AttributedString
    let codeFontSize: CGFloat
    let wrapLines: Bool
    let isSelectedForComment: Bool
    let isActiveFindMatch: Bool
    let hasFindMatch: Bool
    let isExpandedContext: Bool
    let palette: OrbitPalette
    let onAction: (OrbitDiffRowAction) -> Void

    @State private var isHovered: Bool = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.filePath == rhs.filePath
            && lhs.lineIndex == rhs.lineIndex
            && lhs.line == rhs.line
            && lhs.prefix == rhs.prefix
            && lhs.attributedContent == rhs.attributedContent
            && lhs.codeFontSize == rhs.codeFontSize
            && lhs.wrapLines == rhs.wrapLines
            && lhs.isSelectedForComment == rhs.isSelectedForComment
            && lhs.isActiveFindMatch == rhs.isActiveFindMatch
            && lhs.hasFindMatch == rhs.hasFindMatch
            && lhs.isExpandedContext == rhs.isExpandedContext
            && lhs.palette == rhs.palette
    }

    private var lineSide: OrbitDiffSide {
        line.kind == .removed ? .old : .new
    }

    private var primaryLineNumber: Int? {
        (lineSide == .old ? line.oldLine : line.newLine).map(Int.init)
    }

    private var rowBackground: Color {
        if isSelectedForComment {
            return palette.accentSky.opacity(palette.isDark ? 0.16 : 0.12)
        }
        if isActiveFindMatch {
            return palette.warning.opacity(palette.isDark ? 0.14 : 0.12)
        }
        if isExpandedContext {
            return palette.drawer.opacity(0.45)
        }
        switch line.kind {
        case .added: return palette.added.opacity(0.10)
        case .removed: return palette.removed.opacity(0.10)
        case .hunkHeader: return palette.accentSky.opacity(0.08)
        case .meta, .context: return Color.clear
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            // Selection accent rail
            Rectangle()
                .fill(isSelectedForComment ? palette.accentSky : Color.clear)
                .frame(width: 2)

            if line.kind != .meta && !isExpandedContext {
                Button {
                    let isShift = NSEvent.modifierFlags.contains(.shift)
                    onAction(
                        .comment(
                            filePath: filePath,
                            lineIndex: lineIndex,
                            side: lineSide,
                            lineNumber: primaryLineNumber,
                            isShift: isShift
                        )
                    )
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle((isHovered || isSelectedForComment) ? palette.accentSky : Color.clear)
                        .frame(width: 16, height: 16)
                        .background(
                            (isHovered || isSelectedForComment) ? palette.accentSky.opacity(0.15) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 4)
                        )
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Add Inline Review Comment (⇧Click for multi-line range)"))
            } else {
                Spacer().frame(width: 16)
            }

            // Clickable line number gutter (Click starts comment; Shift+Click extends range)
            Button {
                guard line.kind != .meta && !isExpandedContext else { return }
                let isShift = NSEvent.modifierFlags.contains(.shift)
                onAction(
                    .comment(
                        filePath: filePath,
                        lineIndex: lineIndex,
                        side: lineSide,
                        lineNumber: primaryLineNumber,
                        isShift: isShift
                    )
                )
            } label: {
                HStack(spacing: 4) {
                    Text(line.oldLine.map(String.init) ?? "")
                        .font(.system(size: 10, weight: isSelectedForComment ? .semibold : .regular, design: .monospaced).monospacedDigit())
                        .foregroundStyle(isSelectedForComment ? palette.accentSky : palette.fgFaint)
                        .frame(width: 32, alignment: .trailing)

                    Text(line.newLine.map(String.init) ?? "")
                        .font(.system(size: 10, weight: isSelectedForComment ? .semibold : .regular, design: .monospaced).monospacedDigit())
                        .foregroundStyle(isSelectedForComment ? palette.accentSky : palette.fgFaint)
                        .frame(width: 32, alignment: .trailing)
                }
            }
            .buttonStyle(.plain)
            .help(OrbitL10n.tr("Click line to comment, ⇧Click to extend range"))

            Text(attributedContent)
                .lineLimit(wrapLines ? nil : 1)
                .fixedSize(horizontal: !wrapLines, vertical: wrapLines)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        }
        .padding(.leading, 4)
        .padding(.trailing, 8)
        .padding(.vertical, 2)
        .background(rowBackground)
        .overlay(alignment: .trailing) {
            if isHovered && line.kind != .meta {
                HStack(spacing: 3) {
                    Button {
                        onAction(
                            .quote(
                                filePath: filePath,
                                lineNumber: primaryLineNumber,
                                prefix: prefix,
                                content: line.content
                            )
                        )
                    } label: {
                        Image(systemName: "text.quote")
                            .font(.system(size: 10))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: 20, height: 18)
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Quote to Composer"))

                    Button {
                        onAction(
                            .askBtw(
                                filePath: filePath,
                                lineNumber: primaryLineNumber,
                                prefix: prefix,
                                content: line.content
                            )
                        )
                    } label: {
                        Image(systemName: "bubble.left.and.text.bubble.right")
                            .font(.system(size: 10))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: 20, height: 18)
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Ask /btw about this line"))
                }
                .padding(.horizontal, 4)
                .background(palette.elevated.opacity(0.92), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )
                .padding(.trailing, 6)
            }
        }
        .onHover { hovering in
            if isHovered != hovering {
                isHovered = hovering
            }
        }
    }
}

// MARK: - Equatable 120Hz Side-by-Side Diff Line Row (Fixed Half-Width Columns + Full Parity, M4.2 & M4.8)

private struct OrbitSideBySideDiffLineRow: View, Equatable {
    let filePath: String
    let row: OrbitSideBySideDiffRow
    let leftAttributed: AttributedString?
    let rightAttributed: AttributedString?
    let columnWidth: CGFloat
    let horizontalOffset: CGFloat
    let codeFontSize: CGFloat
    let wrapLines: Bool
    let isLeftSelectedForComment: Bool
    let isRightSelectedForComment: Bool
    let isLeftActiveFindMatch: Bool
    let isRightActiveFindMatch: Bool
    let isExpandedContext: Bool
    let palette: OrbitPalette
    let onAction: (OrbitDiffRowAction) -> Void

    @State private var isLeftHovered: Bool = false
    @State private var isRightHovered: Bool = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.filePath == rhs.filePath
            && lhs.row == rhs.row
            && lhs.leftAttributed == rhs.leftAttributed
            && lhs.rightAttributed == rhs.rightAttributed
            && lhs.columnWidth == rhs.columnWidth
            && lhs.horizontalOffset == rhs.horizontalOffset
            && lhs.codeFontSize == rhs.codeFontSize
            && lhs.wrapLines == rhs.wrapLines
            && lhs.isLeftSelectedForComment == rhs.isLeftSelectedForComment
            && lhs.isRightSelectedForComment == rhs.isRightSelectedForComment
            && lhs.isLeftActiveFindMatch == rhs.isLeftActiveFindMatch
            && lhs.isRightActiveFindMatch == rhs.isRightActiveFindMatch
            && lhs.isExpandedContext == rhs.isExpandedContext
            && lhs.palette == rhs.palette
    }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            sideCell(
                line: row.leftLine,
                attributed: leftAttributed,
                sourceIndex: row.leftSourceIndex,
                side: .old,
                isSelected: isLeftSelectedForComment,
                isHovered: isLeftHovered,
                onHoverChange: { hovering in
                    if isLeftHovered != hovering { isLeftHovered = hovering }
                }
            )
            .frame(width: columnWidth, alignment: .topLeading)

            // Straight 1pt center divider locked at exact `x = columnWidth`
            Color.clear
                .frame(width: 1)

            sideCell(
                line: row.rightLine,
                attributed: rightAttributed,
                sourceIndex: row.rightSourceIndex,
                side: .new,
                isSelected: isRightSelectedForComment,
                isHovered: isRightHovered,
                onHoverChange: { hovering in
                    if isRightHovered != hovering { isRightHovered = hovering }
                }
            )
            .frame(width: columnWidth, alignment: .topLeading)
        }
        .background {
            // Two-tone split background + full-row hairline divider stretching cleanly across wrapped lines
            HStack(spacing: 0) {
                cellBackground(
                    line: row.leftLine,
                    isSelected: isLeftSelectedForComment,
                    isActiveFind: isLeftActiveFindMatch
                )
                .frame(width: columnWidth)

                Rectangle()
                    .fill(palette.hairline)
                    .frame(width: 1)

                cellBackground(
                    line: row.rightLine,
                    isSelected: isRightSelectedForComment,
                    isActiveFind: isRightActiveFindMatch
                )
                .frame(width: columnWidth)
            }
        }
    }

    private func cellBackground(line: FfiDiffLine?, isSelected: Bool, isActiveFind: Bool) -> Color {
        if isSelected {
            return palette.accentSky.opacity(palette.isDark ? 0.16 : 0.12)
        }
        if isActiveFind {
            return palette.warning.opacity(palette.isDark ? 0.14 : 0.12)
        }
        if isExpandedContext {
            return palette.drawer.opacity(0.45)
        }
        guard let line else {
            return palette.drawer.opacity(0.28)
        }
        switch line.kind {
        case .added: return palette.added.opacity(0.10)
        case .removed: return palette.removed.opacity(0.10)
        case .hunkHeader: return palette.accentSky.opacity(0.08)
        case .meta, .context: return Color.clear
        }
    }

    @ViewBuilder
    private func sideCell(
        line: FfiDiffLine?,
        attributed: AttributedString?,
        sourceIndex: Int?,
        side: OrbitDiffSide,
        isSelected: Bool,
        isHovered: Bool,
        onHoverChange: @escaping (Bool) -> Void
    ) -> some View {
        let lineNum: Int? = (side == .new ? line?.newLine : line?.oldLine).map(Int.init)
        let prefixStr: String = {
            guard let line else { return "" }
            switch line.kind {
            case .added: return "+"
            case .removed: return "-"
            case .context: return " "
            case .hunkHeader, .meta: return ""
            }
        }()

        HStack(alignment: .top, spacing: 4) {
            Rectangle()
                .fill(isSelected ? palette.accentSky : Color.clear)
                .frame(width: 2)

            if let sourceIndex, let line, line.kind != .meta && !isExpandedContext {
                Button {
                    let isShift = NSEvent.modifierFlags.contains(.shift)
                    onAction(
                        .comment(
                            filePath: filePath,
                            lineIndex: sourceIndex,
                            side: side,
                            lineNumber: lineNum,
                            isShift: isShift
                        )
                    )
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle((isHovered || isSelected) ? palette.accentSky : Color.clear)
                        .frame(width: 15, height: 15)
                        .background(
                            (isHovered || isSelected) ? palette.accentSky.opacity(0.15) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 4)
                        )
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Add Inline Review Comment (⇧Click for multi-line range)"))
            } else {
                Spacer().frame(width: 15)
            }

            // Clickable line number gutter
            Button {
                guard let sourceIndex, let line, line.kind != .meta && !isExpandedContext else { return }
                let isShift = NSEvent.modifierFlags.contains(.shift)
                onAction(
                    .comment(
                        filePath: filePath,
                        lineIndex: sourceIndex,
                        side: side,
                        lineNumber: lineNum,
                        isShift: isShift
                    )
                )
            } label: {
                Text(lineNum.map(String.init) ?? "")
                    .font(.system(size: 10, weight: isSelected ? .semibold : .regular, design: .monospaced).monospacedDigit())
                    .foregroundStyle(isSelected ? palette.accentSky : palette.fgFaint)
                    .frame(width: 32, alignment: .trailing)
            }
            .buttonStyle(.plain)
            .help(OrbitL10n.tr("Click line to comment, ⇧Click to extend range"))

            // Synchronized horizontal scrolling viewport (when unwrapped) or clean multi-line wrap.
            // Explicit `codeViewportWidth` locks each half-column width so unwrapped lines never shift the center divider.
            let codeViewportWidth = max(80, columnWidth - 70)
            if let attributed {
                if wrapLines {
                    Text(attributed)
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: codeViewportWidth, alignment: .leading)
                        .textSelection(.enabled)
                } else {
                    Text(attributed)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .offset(x: -horizontalOffset)
                        .frame(width: codeViewportWidth, alignment: .leading)
                        .clipped()
                        .textSelection(.enabled)
                }
            } else {
                Color.clear
                    .frame(width: codeViewportWidth, height: 1)
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .overlay(alignment: .trailing) {
            if isHovered, let line, line.kind != .meta {
                HStack(spacing: 3) {
                    Button {
                        onAction(
                            .quote(
                                filePath: filePath,
                                lineNumber: lineNum,
                                prefix: prefixStr,
                                content: line.content
                            )
                        )
                    } label: {
                        Image(systemName: "text.quote")
                            .font(.system(size: 10))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: 19, height: 18)
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Quote line to Composer"))

                    Button {
                        onAction(
                            .askBtw(
                                filePath: filePath,
                                lineNumber: lineNum,
                                prefix: prefixStr,
                                content: line.content
                            )
                        )
                    } label: {
                        Image(systemName: "bubble.left.and.text.bubble.right")
                            .font(.system(size: 10))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: 19, height: 18)
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Ask /btw about this line"))
                }
                .padding(.horizontal, 4)
                .background(palette.elevated.opacity(0.92), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )
                .padding(.trailing, 4)
            }
        }
        .onHover(perform: onHoverChange)
    }
}

// MARK: - Floating Liquid Glass Find-in-Diff Bar (`⌘F`, M4.5)

private struct OrbitMacDiffFindBar: View {
    @Binding var query: String
    @Binding var caseSensitive: Bool
    let activeIndex: Int
    let totalMatches: Int
    let focusNonce: UInt64
    let palette: OrbitPalette
    let onStep: (Int) -> Void
    let onClose: () -> Void

    @FocusState private var isFieldFocused: Bool

    private var counterLabel: String {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if totalMatches == 0 {
            return OrbitL10n.tr("0 of 0")
        }
        let pos = min(max(activeIndex, 0) + 1, totalMatches)
        return OrbitL10n.fmt("%d of %d", pos, totalMatches)
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.fgMuted)

            TextField(OrbitL10n.tr("Find in diff…"), text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .focused($isFieldFocused)
                .onSubmit {
                    let shiftPressed = NSApp.currentEvent?.modifierFlags.contains(.shift) == true
                    onStep(shiftPressed ? -1 : 1)
                }
                .onKeyPress(.upArrow) {
                    guard totalMatches > 0 else { return .ignored }
                    onStep(-1)
                    return .handled
                }
                .onKeyPress(.downArrow) {
                    guard totalMatches > 0 else { return .ignored }
                    onStep(1)
                    return .handled
                }
                .onKeyPress(.escape) {
                    onClose()
                    return .handled
                }
                .onExitCommand {
                    onClose()
                }
                .frame(minWidth: 130, maxWidth: 185)

            if !counterLabel.isEmpty {
                Text(counterLabel)
                    .font(.system(size: 11, design: .monospaced).monospacedDigit())
                    .foregroundStyle(totalMatches == 0 ? palette.danger : palette.fgMuted)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }

            Button {
                caseSensitive.toggle()
            } label: {
                Text("Aa")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(caseSensitive ? palette.accentSky : palette.fgMuted)
                    .padding(.horizontal, 5)
                    .frame(height: 20)
                    .background(
                        caseSensitive ? palette.accentSky.opacity(0.16) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 4)
                    )
            }
            .buttonStyle(.plain)
            .help(OrbitL10n.tr("Match Case"))

            Rectangle()
                .fill(palette.hairline)
                .frame(width: 0.5, height: 14)

            Button {
                onStep(-1)
            } label: {
                Image(systemName: "chevron.up")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(totalMatches > 0 ? palette.fgPrimary : palette.fgFaint)
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .disabled(totalMatches == 0)
            .help(OrbitL10n.tr("Previous match (⇧↵)"))

            Button {
                onStep(1)
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(totalMatches > 0 ? palette.fgPrimary : palette.fgFaint)
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .disabled(totalMatches == 0)
            .help(OrbitL10n.tr("Next match (↵)"))

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .help(OrbitL10n.tr("Close (Esc)"))
        }
        .padding(.horizontal, 10)
        .frame(height: 34)
        .orbitLiquidGlassSurface(cornerRadius: 12, interactive: true)
        .onAppear {
            isFieldFocused = true
        }
        .onChange(of: focusNonce) { _, _ in
            isFieldFocused = true
        }
    }
}

// MARK: - Native Git Branch Switcher Popover (M4.7)

private struct OrbitMacGitBranchSwitcherPopover: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let currentBranch: String?
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var query: String = ""
    @State private var newBranchName: String = ""
    @State private var showCreateForm: Bool = false
    @State private var isLoading: Bool = false
    @State private var isSwitching: Bool = false
    @FocusState private var isSearchFocused: Bool
    @FocusState private var isCreateFocused: Bool

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let allBranches = store.workbench.activeGitBranches
        let ordered = OrbitBranchPickerLogic.filterAndOrderBranches(allBranches, query: query)
        let eligibility = OrbitBranchPickerLogic.canOfferCreateBranch(query: query, branches: allBranches)

        // Derive distinct remote tracking refs (e.g. `origin/feat`) that match query.
        let localNames = Set(allBranches.map(\.name))
        let remoteTrackingRefs: [String] = {
            var seen: Set<String> = []
            var refs: [String] = []
            let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            for branch in allBranches {
                if let upstream = branch.upstream?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !upstream.isEmpty,
                   seen.insert(upstream).inserted
                {
                    if needle.isEmpty || upstream.lowercased().contains(needle) {
                        refs.append(upstream)
                    }
                }
            }
            return refs
        }()

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.accentSky)
                Text(OrbitL10n.tr("Switch Branch"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                if isLoading || isSwitching {
                    ProgressView().controlSize(.mini)
                } else {
                    Button {
                        refreshBranches()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgMuted)
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Refresh Branches"))
                }
            }

            // Search / quick-create input
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgMuted)
                TextField(OrbitL10n.tr("Search or enter new branch…"), text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .focused($isSearchFocused)
                    .onSubmit {
                        if let first = ordered.first(where: { !$0.isCurrent && $0.worktreePath == nil }) {
                            switchToBranch(first.name, create: false)
                        } else if eligibility.canCreate {
                            switchToBranch(eligibility.normalizedName, create: true)
                        }
                    }
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgFaint)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background(palette.code, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(palette.borderDefault, lineWidth: 0.5)
            )

            // Instant Create action when query is a valid non-existing branch name
            if eligibility.canCreate {
                Button {
                    switchToBranch(eligibility.normalizedName, create: true)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "plus.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.accentSky)
                        Text(OrbitL10n.fmt("Create branch \"%@\"", eligibility.normalizedName))
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(palette.accentSky.opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(isSwitching)
            } else if let reason = eligibility.invalidReason {
                Text(
                    reason == .whitespace
                        ? OrbitL10n.tr("Branch names cannot contain spaces.")
                        : OrbitL10n.tr("Invalid Git branch name.")
                )
                .font(.system(size: 11))
                .foregroundStyle(palette.warning)
            }

            OrbitMacHairline()

            // Local & Remote Tracking Branches List
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    if ordered.isEmpty && remoteTrackingRefs.isEmpty {
                        Text(isLoading ? OrbitL10n.tr("Loading branches…") : OrbitL10n.tr("No matching branches"))
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgMuted)
                            .padding(.vertical, 8)
                            .frame(maxWidth: .infinity, alignment: .center)
                    } else {
                        if !ordered.isEmpty {
                            Text(OrbitL10n.tr("Local Branches"))
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(palette.fgFaint)
                                .padding(.horizontal, 4)
                                .padding(.top, 2)

                            ForEach(ordered, id: \.name) { branch in
                                let isCurrent = branch.isCurrent || branch.name == currentBranch
                                let blockedByWorktree = !isCurrent && (branch.worktreePath?.isEmpty == false)

                                Button {
                                    guard !isCurrent && !blockedByWorktree else { return }
                                    switchToBranch(branch.name, create: false)
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: isCurrent ? "checkmark" : "arrow.triangle.branch")
                                            .font(.system(size: 10, weight: isCurrent ? .bold : .regular))
                                            .foregroundStyle(isCurrent ? palette.direct : palette.fgMuted)
                                            .frame(width: 14)

                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(branch.name)
                                                .font(.system(size: 11, weight: isCurrent ? .semibold : .regular, design: .monospaced))
                                                .foregroundStyle(blockedByWorktree ? palette.fgMuted : palette.fgPrimary)
                                                .lineLimit(1)
                                                .truncationMode(.middle)

                                            if let wt = branch.worktreePath, !wt.isEmpty {
                                                Text("\(OrbitL10n.tr("Worktree:")) \(OrbitBranchPickerLogic.formatWorktreeShortPath(wt))")
                                                    .font(.system(size: 10, design: .monospaced))
                                                    .foregroundStyle(palette.warning)
                                                    .lineLimit(1)
                                            } else if let upstream = branch.upstream, !upstream.isEmpty {
                                                Text(upstream)
                                                    .font(.system(size: 10, design: .monospaced))
                                                    .foregroundStyle(palette.fgFaint)
                                                    .lineLimit(1)
                                            }
                                        }

                                        Spacer(minLength: 4)

                                        if isCurrent {
                                            Text(OrbitL10n.tr("Current"))
                                                .font(.system(size: 10, weight: .semibold))
                                                .foregroundStyle(palette.direct)
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(palette.direct.opacity(0.14), in: Capsule())
                                        }
                                    }
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 5)
                                    .background(
                                        isCurrent ? palette.activeRowFill : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    )
                                }
                                .buttonStyle(.plain)
                                .disabled(isSwitching || blockedByWorktree)
                            }
                        }

                        if !remoteTrackingRefs.isEmpty {
                            Text(OrbitL10n.tr("Remote Tracking"))
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(palette.fgFaint)
                                .padding(.horizontal, 4)
                                .padding(.top, 6)

                            ForEach(remoteTrackingRefs, id: \.self) { remoteRef in
                                let leafName = remoteRef.split(separator: "/", maxSplits: 1).last.map(String.init) ?? remoteRef
                                let hasLocal = localNames.contains(leafName)

                                Button {
                                    if hasLocal {
                                        switchToBranch(leafName, create: false)
                                    } else {
                                        switchToBranch(leafName, create: true, startPoint: remoteRef)
                                    }
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: "cloud")
                                            .font(.system(size: 10))
                                            .foregroundStyle(palette.fgMuted)
                                            .frame(width: 14)

                                        Text(remoteRef)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(palette.fgSecondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)

                                        Spacer(minLength: 4)

                                        Text(OrbitL10n.tr("Remote"))
                                            .font(.system(size: 10, weight: .medium))
                                            .foregroundStyle(palette.fgFaint)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(palette.subtleFill, in: Capsule())
                                    }
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 5)
                                }
                                .buttonStyle(.plain)
                                .disabled(isSwitching)
                            }
                        }
                    }
                }
            }
            .frame(maxHeight: 230)

            OrbitMacHairline()

            // Explicit "Create New Branch…" Form
            if showCreateForm {
                let validation = OrbitBranchPickerLogic.canOfferCreateBranch(query: newBranchName, branches: allBranches)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        TextField(OrbitL10n.tr("feat/new-branch-name"), text: $newBranchName)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11, design: .monospaced))
                            .focused($isCreateFocused)
                            .onAppear {
                                isCreateFocused = true
                            }
                            .onSubmit {
                                guard validation.canCreate else { return }
                                switchToBranch(validation.normalizedName, create: true)
                            }

                        Button(OrbitL10n.tr("Create")) {
                            guard validation.canCreate else { return }
                            switchToBranch(validation.normalizedName, create: true)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(isSwitching || !validation.canCreate)
                    }

                    if validation.exactMatchExists {
                        Text(OrbitL10n.tr("A branch with this name already exists."))
                            .font(.system(size: 10))
                            .foregroundStyle(palette.warning)
                    } else if let reason = validation.invalidReason {
                        Text(
                            reason == .whitespace
                                ? OrbitL10n.tr("Branch names cannot contain spaces.")
                                : OrbitL10n.tr("Invalid Git branch name.")
                        )
                        .font(.system(size: 10))
                        .foregroundStyle(palette.warning)
                    }
                }
            } else {
                Button {
                    showCreateForm = true
                    if !query.isEmpty && newBranchName.isEmpty {
                        newBranchName = query.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    isCreateFocused = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "plus.circle")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.accentSky)
                        Text(OrbitL10n.tr("Create New Branch…"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.fgPrimary)
                        Spacer()
                    }
                    .padding(.vertical, 3)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(12)
        .frame(width: 310)
        .background(palette.drawer)
        .environment(\.orbitPalette, palette)
        .onAppear {
            isSearchFocused = true
            refreshBranches()
        }
    }

    private func refreshBranches() {
        isLoading = true
        Task { @MainActor in
            defer { isLoading = false }
            _ = await store.fetchGitBranches()
        }
    }

    private func switchToBranch(_ branch: String, create: Bool, startPoint: String? = nil) {
        isSwitching = true
        Task { @MainActor in
            defer { isSwitching = false }
            if await store.checkoutGitBranch(branch: branch, create: create, startPoint: startPoint) {
                onDismiss()
            }
        }
    }
}

// MARK: - Isolated Collapsible Commit Drawer (Per-Scope Persisted Draft/Expand/Amend, M4.1)

private struct OrbitMacReviewCommitFooter: View {
    @Bindable var store: OrbitMacAppStore
    let palette: OrbitPalette
    let wsKey: String
    @Binding var isMutating: Bool
    @Binding var isExpanded: Bool
    @Binding var commitMessageDraft: String
    @Binding var amendLastCommit: Bool
    let showStaged: Bool
    let aheadCount: Int
    let onStageAll: () -> Void
    let onUnstageAll: () -> Void

    private enum CommitField: Hashable {
        case summary
        case body
    }

    @State private var commitSummary: String = ""
    @State private var commitBody: String = ""
    @State private var showBodyEditor: Bool = false
    @State private var pushAfterCommit: Bool = false
    @State private var isGeneratingMessage: Bool = false
    @State private var historyCursor: Int? = nil
    @FocusState private var focusedField: CommitField?

    var body: some View {
        let history = store.workbench.commitHistoryByWorkspaceKey[wsKey] ?? []

        VStack(spacing: 6) {
            HStack(spacing: 6) {
                Button {
                    isExpanded.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                        Text(OrbitL10n.tr("Commit"))
                            .font(.system(size: 11, weight: .semibold))
                        if !isExpanded && !commitSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Text("· \(OrbitL10n.tr("Draft"))")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(palette.accentSky)
                        }
                    }
                    .foregroundStyle(palette.fgSecondary)
                }
                .buttonStyle(.plain)

                Spacer()

                if !history.isEmpty && isExpanded {
                    HStack(spacing: 2) {
                        Button {
                            recallHistory(step: -1, history: history)
                        } label: {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 10, weight: .semibold))
                                .frame(width: 18, height: 18)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(palette.fgMuted)
                        .help(OrbitL10n.tr("Previous Commit Message (↑)"))

                        Button {
                            recallHistory(step: 1, history: history)
                        } label: {
                            Image(systemName: "arrow.down")
                                .font(.system(size: 10, weight: .semibold))
                                .frame(width: 18, height: 18)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(palette.fgMuted)
                        .help(OrbitL10n.tr("Next Commit Message (↓)"))
                    }
                }

                if showStaged {
                    Button(OrbitL10n.tr("Unstage All"), action: onUnstageAll)
                        .controlSize(.mini)
                        .disabled(isMutating)
                } else {
                    Button(OrbitL10n.tr("Stage All"), action: onStageAll)
                        .controlSize(.mini)
                        .disabled(isMutating)
                }

                if aheadCount > 0 {
                    Button {
                        isMutating = true
                        Task { @MainActor in
                            defer { isMutating = false }
                            _ = await store.gitPushCurrentBranch(setUpstream: true)
                        }
                    } label: {
                        Label("\(OrbitL10n.tr("Push")) ↑\(aheadCount)", systemImage: "arrow.up.circle")
                    }
                    .controlSize(.mini)
                    .disabled(isMutating)
                }
            }

            if isExpanded {
                HStack(spacing: 6) {
                    TextField(OrbitL10n.tr("Commit summary…"), text: $commitSummary)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 13))
                        .focused($focusedField, equals: .summary)
                        .onKeyPress(.upArrow) {
                            guard !history.isEmpty else { return .ignored }
                            recallHistory(step: -1, history: history)
                            return .handled
                        }
                        .onKeyPress(.downArrow) {
                            guard !history.isEmpty, historyCursor != nil else { return .ignored }
                            recallHistory(step: 1, history: history)
                            return .handled
                        }

                    Button {
                        showBodyEditor.toggle()
                    } label: {
                        Image(systemName: "text.alignleft")
                            .font(.system(size: 11))
                            .foregroundStyle(showBodyEditor ? palette.accentSky : palette.fgMuted)
                    }
                    .buttonStyle(.borderless)
                    .help(OrbitL10n.tr("Toggle Commit Description Body"))

                    Button {
                        guard !isGeneratingMessage else { return }
                        isGeneratingMessage = true
                        Task { @MainActor in
                            defer { isGeneratingMessage = false }
                            if let generated = await store.generateGitCommitMessage() {
                                applyCommitText(generated)
                            }
                        }
                    } label: {
                        if isGeneratingMessage {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "sparkles")
                        }
                    }
                    .buttonStyle(.borderless)
                    .disabled(isMutating || isGeneratingMessage)
                    .help(OrbitL10n.tr("Generate Commit Message"))
                }

                if showBodyEditor {
                    TextEditor(text: $commitBody)
                        .font(.system(size: 11, design: .monospaced))
                        .focused($focusedField, equals: .body)
                        .frame(height: 54)
                        .padding(4)
                        .background(palette.code, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(palette.borderDefault, lineWidth: 0.5)
                        )
                }

                HStack(spacing: 10) {
                    Toggle(OrbitL10n.tr("Amend"), isOn: $amendLastCommit)
                        .toggleStyle(.checkbox)
                        .controlSize(.small)
                        .font(.system(size: 11))

                    Toggle(OrbitL10n.tr("Commit & Push"), isOn: $pushAfterCommit)
                        .toggleStyle(.checkbox)
                        .controlSize(.small)
                        .font(.system(size: 11))

                    Spacer()

                    Button(pushAfterCommit ? OrbitL10n.tr("Commit & Push") : (amendLastCommit ? OrbitL10n.tr("Amend") : OrbitL10n.tr("Commit"))) {
                        commitNow()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .keyboardShortcut(focusedField != nil ? KeyboardShortcut(.return, modifiers: .command) : nil)
                    .disabled(isMutating || commitSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .help(OrbitL10n.tr("Commit staged changes (⌘↵)"))
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(palette.drawer)
        .onAppear {
            syncLocalFields(from: commitMessageDraft)
        }
        .onChange(of: commitMessageDraft) { _, next in
            if combinedDraft() != next {
                syncLocalFields(from: next)
            }
        }
        .onChange(of: commitSummary) { _, _ in
            let combined = combinedDraft()
            if commitMessageDraft != combined {
                commitMessageDraft = combined
            }
        }
        .onChange(of: commitBody) { _, _ in
            let combined = combinedDraft()
            if commitMessageDraft != combined {
                commitMessageDraft = combined
            }
        }
    }

    private func combinedDraft() -> String {
        let head = commitSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = commitBody.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.isEmpty { return commitSummary }
        return "\(head)\n\n\(body)"
    }

    private func syncLocalFields(from full: String) {
        let normalized = full.replacingOccurrences(of: "\r\n", with: "\n")
        if let nlIdx = normalized.firstIndex(of: "\n") {
            commitSummary = String(normalized[..<nlIdx])
            let rest = String(normalized[normalized.index(after: nlIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            commitBody = rest
            if !rest.isEmpty { showBodyEditor = true }
        } else {
            commitSummary = normalized
            commitBody = ""
        }
    }

    private func applyCommitText(_ full: String) {
        let normalized = full.replacingOccurrences(of: "\r\n", with: "\n")
        if let nlIdx = normalized.firstIndex(of: "\n") {
            commitSummary = String(normalized[..<nlIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            let rest = String(normalized[normalized.index(after: nlIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            commitBody = rest
            if !rest.isEmpty { showBodyEditor = true }
        } else {
            commitSummary = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
            commitBody = ""
        }
        commitMessageDraft = combinedDraft()
    }

    private func recallHistory(step: Int, history: [String]) {
        guard !history.isEmpty else { return }
        if step < 0 {
            let nextIdx = historyCursor.map { max(0, $0 - 1) } ?? (history.count - 1)
            historyCursor = nextIdx
            applyCommitText(history[nextIdx])
        } else if let cur = historyCursor {
            if cur + 1 < history.count {
                historyCursor = cur + 1
                applyCommitText(history[cur + 1])
            } else {
                historyCursor = nil
                commitSummary = ""
                commitBody = ""
                commitMessageDraft = ""
            }
        }
    }

    private func commitNow() {
        let head = commitSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !head.isEmpty else { return }
        let body = commitBody.trimmingCharacters(in: .whitespacesAndNewlines)
        let fullMessage = body.isEmpty ? head : "\(head)\n\n\(body)"
        isMutating = true
        Task { @MainActor in
            defer { isMutating = false }
            if await store.gitCommitChanges(message: fullMessage, amend: amendLastCommit, pushAfter: pushAfterCommit) {
                commitSummary = ""
                commitBody = ""
                commitMessageDraft = ""
                historyCursor = nil
                amendLastCommit = false
                await store.refreshGitReview(staged: showStaged)
            }
        }
    }
}

// MARK: - Stash Popover + Collapsible Rebase Onto Picker (`STASH-01`, `STASH-02`)

private struct OrbitMacGitStashAndRebasePopover: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var stashMessage: String = ""
    @State private var includeUntracked: Bool = true
    @State private var pendingDropRef: String?
    @State private var showRebaseSection: Bool = false
    @State private var rebaseTargetRef: String = ""
    @State private var isBusy: Bool = false

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let branches = store.workbench.activeGitBranches

        VStack(alignment: .leading, spacing: 10) {
            Text(OrbitL10n.tr("Git Stashes"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(palette.fgPrimary)

            // Save / Push Stash Form
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    TextField(OrbitL10n.tr("Optional stash message…"), text: $stashMessage)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 13))
                    Button(OrbitL10n.tr("Push")) {
                        isBusy = true
                        let msg = stashMessage
                        let untracked = includeUntracked
                        Task { @MainActor in
                            defer { isBusy = false }
                            await store.gitStashPush(message: msg, includeUntracked: untracked)
                            stashMessage = ""
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(isBusy)
                }
                Toggle(OrbitL10n.tr("Include untracked files"), isOn: $includeUntracked)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .font(.system(size: 11))
            }

            OrbitMacHairline()

            // Stashes List
            if store.activeGitStashes.isEmpty {
                Text(OrbitL10n.tr("No stashes saved"))
                    .font(.system(size: 13))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.vertical, 4)
            } else {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(store.activeGitStashes, id: \.stashRef) { entry in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 5) {
                                    Text(entry.stashRef)
                                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(palette.accentSky)
                                    if let branch = entry.branch, !branch.isEmpty {
                                        Text(branch)
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(palette.fgMuted)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(palette.subtleFill, in: Capsule())
                                    }
                                    Spacer()
                                }
                                Text(entry.message)
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.fgPrimary)
                                    .lineLimit(2)

                                HStack(spacing: 6) {
                                    Button(OrbitL10n.tr("Apply")) {
                                        isBusy = true
                                        Task { @MainActor in
                                            defer { isBusy = false }
                                            await store.gitStashPopOrApply(stashRef: entry.stashRef, drop: false, expectedOid: entry.oid)
                                        }
                                    }
                                    .controlSize(.mini)
                                    .disabled(isBusy)

                                    Button(OrbitL10n.tr("Pop")) {
                                        isBusy = true
                                        Task { @MainActor in
                                            defer { isBusy = false }
                                            await store.gitStashPopOrApply(stashRef: entry.stashRef, drop: true, expectedOid: entry.oid)
                                        }
                                    }
                                    .controlSize(.mini)
                                    .disabled(isBusy)

                                    Spacer()

                                    if pendingDropRef == entry.stashRef {
                                        Button(OrbitL10n.tr("Confirm Drop"), role: .destructive) {
                                            pendingDropRef = nil
                                            isBusy = true
                                            Task { @MainActor in
                                                defer { isBusy = false }
                                                await store.gitStashDrop(stashRef: entry.stashRef, expectedOid: entry.oid)
                                            }
                                        }
                                        .controlSize(.mini)
                                        Button(OrbitL10n.tr("Cancel")) {
                                            pendingDropRef = nil
                                        }
                                        .controlSize(.mini)
                                    } else {
                                        Button(OrbitL10n.tr("Drop"), role: .destructive) {
                                            pendingDropRef = entry.stashRef
                                        }
                                        .controlSize(.mini)
                                        .disabled(isBusy)
                                    }
                                }
                            }
                            .padding(8)
                            .background(palette.elevated, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                    }
                }
                .frame(maxHeight: 190)
            }

            OrbitMacHairline()

            // Collapsible Rebase Onto Section (`STASH-02`)
            DisclosureGroup(OrbitL10n.tr("Rebase Onto…"), isExpanded: $showRebaseSection) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        TextField(OrbitL10n.tr("Target branch or ref (e.g. origin/main)"), text: $rebaseTargetRef)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11, design: .monospaced))
                        Button(OrbitL10n.tr("Rebase")) {
                            let target = rebaseTargetRef.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !target.isEmpty else { return }
                            isBusy = true
                            Task { @MainActor in
                                defer { isBusy = false }
                                await store.gitRebaseOnto(baseRef: target)
                                onDismiss()
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(isBusy || rebaseTargetRef.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if !branches.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 4) {
                                ForEach(branches.filter { !$0.isCurrent }.prefix(8), id: \.name) { branch in
                                    Button(branch.name) {
                                        rebaseTargetRef = branch.name
                                    }
                                    .controlSize(.mini)
                                }
                            }
                        }
                    }
                }
                .padding(.top, 6)
            }
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(palette.fgSecondary)
        }
        .padding(12)
        .frame(width: 340)
        .background(palette.drawer)
        .environment(\.orbitPalette, palette)
    }
}

// MARK: - PR Status Bar (`PR-01`)

private struct OrbitMacGitPrStatusBarView: View {
    @Bindable var store: OrbitMacAppStore
    let prStatus: GitPrStatus
    let palette: OrbitPalette

    @State private var showChecksDrawer: Bool = false
    @State private var showCommentsDrawer: Bool = false

    var body: some View {
        let summary = OrbitReviewAdapters.toPrStatusSummary(prStatus)
        let unresolvedComments = OrbitGitCollabLogic.getUnresolvedPrComments(summary)

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.pull")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(prStatus.isDraft ? palette.fgMuted : palette.direct)

                Button {
                    if let rawUrl = prStatus.url,
                       let url = OrbitMacAppStore.isAllowedDirectRemoteMediaURL(rawUrl)
                    {
                        NSWorkspace.shared.open(url)
                    }
                } label: {
                    HStack(spacing: 4) {
                        if let number = prStatus.number {
                            Text("#\(number)")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(palette.accentSky)
                        }
                        Text(prStatus.title ?? OrbitL10n.tr("Pull Request"))
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                    }
                }
                .buttonStyle(.plain)

                if prStatus.isDraft {
                    Text(OrbitL10n.tr("Draft"))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(palette.subtleFill, in: Capsule())
                }

                Spacer(minLength: 4)

                // CI Checks Pill
                if !prStatus.checks.isEmpty {
                    let ciColor: Color = prStatus.failingChecks > 0
                        ? palette.danger
                        : (prStatus.pendingChecks > 0 ? palette.warning : palette.direct)
                    let ciIcon = prStatus.failingChecks > 0
                        ? "xmark.circle.fill"
                        : (prStatus.pendingChecks > 0 ? "clock.fill" : "checkmark.circle.fill")

                    Button {
                        showChecksDrawer.toggle()
                        if showChecksDrawer { showCommentsDrawer = false }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: ciIcon)
                                .font(.system(size: 10))
                            Text("\(prStatus.passingChecks)/\(prStatus.checks.count)")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        }
                        .foregroundStyle(ciColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(ciColor.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                // Unresolved Review Comments Pill
                if !unresolvedComments.isEmpty {
                    Button {
                        showCommentsDrawer.toggle()
                        if showCommentsDrawer { showChecksDrawer = false }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "text.bubble.fill")
                                .font(.system(size: 10))
                            Text("\(unresolvedComments.count)")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        }
                        .foregroundStyle(palette.accentSky)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(palette.accentSky.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }

            if showChecksDrawer {
                VStack(alignment: .leading, spacing: 4) {
                    if prStatus.failingChecks > 0 {
                        HStack {
                            Text(OrbitL10n.fmt("%d failing check(s)", prStatus.failingChecks))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.danger)
                            Spacer()
                            Button(OrbitL10n.tr("Fix Failing CI")) {
                                let prompt = OrbitGitCollabLogic.formatFixFailingCiPrompt(summary)
                                store.sendPromptTextToComposer(prompt, autoSubmit: false)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.mini)
                        }
                    }

                    ForEach(prStatus.checks, id: \.name) { check in
                        HStack(spacing: 6) {
                            Image(systemName: checkIcon(check.state))
                                .font(.system(size: 10))
                                .foregroundStyle(checkColor(check.state, palette: palette))
                            Text(check.name)
                                .font(.system(size: 11))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)
                            Spacer()
                            if let details = check.detailsUrl,
                               let url = OrbitMacAppStore.isAllowedDirectRemoteMediaURL(details)
                            {
                                Button(OrbitL10n.tr("Logs")) {
                                    NSWorkspace.shared.open(url)
                                }
                                .controlSize(.mini)
                            }
                        }
                    }
                }
                .padding(8)
                .background(palette.elevated, in: RoundedRectangle(cornerRadius: 7))
            }

            if showCommentsDrawer {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(OrbitL10n.fmt("%d unresolved review comment(s)", unresolvedComments.count))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.fgSecondary)
                        Spacer()
                        Button(OrbitL10n.tr("Fix Review Comments")) {
                            let prompt = OrbitGitCollabLogic.formatFixReviewCommentsPrompt(summary)
                            store.sendPromptTextToComposer(prompt, autoSubmit: false)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                    }

                    ForEach(Array(unresolvedComments.prefix(8).enumerated()), id: \.offset) { _, comment in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 5) {
                                Text("@\(comment.author)")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(palette.accentSky)
                                if let path = comment.path, !path.isEmpty {
                                    Button {
                                        store.openFileAtLocation(path: path, line: comment.startLine ?? comment.line, endLine: comment.line)
                                    } label: {
                                        Text(OrbitGitCollabLogic.formatPathLineRange(path: path, startLine: comment.startLine ?? comment.line, endLine: comment.line))
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(palette.fgMuted)
                                            .underline()
                                    }
                                    .buttonStyle(.plain)
                                }
                                Spacer()
                            }
                            Text(comment.body)
                                .font(.system(size: 11))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(3)
                        }
                        .padding(6)
                        .background(palette.drawer, in: RoundedRectangle(cornerRadius: 6))
                    }
                }
                .padding(8)
                .background(palette.elevated, in: RoundedRectangle(cornerRadius: 7))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(palette.elevated.opacity(0.65))
    }

    private func checkIcon(_ state: GitCiCheckState) -> String {
        switch state {
        case .passing: return "checkmark.circle.fill"
        case .failing: return "xmark.circle.fill"
        case .pending: return "clock.fill"
        case .neutral: return "minus.circle"
        }
    }

    private func checkColor(_ state: GitCiCheckState, palette: OrbitPalette) -> Color {
        switch state {
        case .passing: return palette.direct
        case .failing: return palette.danger
        case .pending: return palette.warning
        case .neutral: return palette.fgMuted
        }
    }
}

// MARK: - Create Pull Request Sheet (`PR-02`)

private struct OrbitMacCreatePrSheet: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let currentBranch: String?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    @State private var title: String = ""
    @State private var bodyText: String = ""
    @State private var baseBranch: String = ""
    @State private var isDraft: Bool = false
    @State private var isSubmitting: Bool = false

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let branches = store.workbench.activeGitBranches

        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "arrow.triangle.pull")
                    .foregroundStyle(palette.accentSky)
                Text(OrbitL10n.tr("Create Pull Request"))
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                if let currentBranch {
                    Text(currentBranch)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgMuted)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(palette.subtleFill, in: Capsule())
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(OrbitL10n.tr("Title"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                TextField(OrbitL10n.tr("Pull request title"), text: $title)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 13))
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(OrbitL10n.tr("Base Branch (optional)"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                HStack(spacing: 6) {
                    TextField("main", text: $baseBranch)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 13, design: .monospaced))
                    if !branches.isEmpty {
                        Menu(OrbitL10n.tr("Pick")) {
                            ForEach(branches.filter { !$0.isCurrent }.prefix(15), id: \.name) { branch in
                                Button(branch.name) { baseBranch = branch.name }
                            }
                        }
                        .controlSize(.small)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(OrbitL10n.tr("Description"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                TextEditor(text: $bodyText)
                    .font(.system(size: 13))
                    .frame(minHeight: 130)
                    .padding(4)
                    .background(palette.code, in: RoundedRectangle(cornerRadius: 6))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(palette.borderDefault, lineWidth: 0.5)
                    )
            }

            Toggle(OrbitL10n.tr("Create as Draft PR"), isOn: $isDraft)
                .toggleStyle(.checkbox)
                .font(.system(size: 13))

            HStack {
                Spacer()
                Button(OrbitL10n.tr("Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(OrbitL10n.tr("Create PR")) {
                    submit()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(isSubmitting || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(18)
        .frame(width: 480)
        .onAppear {
            if title.isEmpty {
                title = OrbitGitCollabLogic.deriveDefaultPrTitle(branch: currentBranch)
            }
            Task { @MainActor in
                _ = await store.fetchGitBranches()
            }
        }
    }

    private func submit() {
        isSubmitting = true
        let resolvedBase = baseBranch.trimmingCharacters(in: .whitespacesAndNewlines)
        Task { @MainActor in
            defer { isSubmitting = false }
            if await store.createPullRequest(
                title: title,
                body: bodyText,
                baseBranch: resolvedBase.isEmpty ? nil : resolvedBase,
                draft: isDraft
            ) {
                dismiss()
            }
        }
    }
}

// MARK: - 3-Way Git Conflict Resolver Sheet (`CONF-02` + Ask Agent to Resolve Conflicts `M4.7`)

private struct OrbitMacGitConflictResolverSheet: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    @State private var selectedPath: String?
    @State private var manualEditingBlockIndex: UInt32?
    @State private var manualBlockText: String = ""
    @State private var isMutating: Bool = false

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let conflicts = store.activeGitConflicts
        let activeFile = conflicts.first(where: { $0.path == selectedPath }) ?? conflicts.first
        let rebase = store.workbench.activeGitRebaseStatus

        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(palette.danger)
                Text(OrbitL10n.tr("3-Way Conflict Resolver"))
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Text(OrbitL10n.fmt("%d conflicted file(s)", conflicts.count))
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgMuted)
            }
            .padding(14)

            OrbitMacHairline()

            if conflicts.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(palette.direct)
                    Text(OrbitL10n.tr("All merge conflicts resolved!"))
                        .font(.system(size: 13, weight: .semibold))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 0) {
                    // Left Conflicted Files List
                    ScrollView {
                        VStack(spacing: 4) {
                            ForEach(conflicts, id: \.path) { file in
                                let isSelected = file.path == activeFile?.path
                                Button {
                                    selectedPath = file.path
                                    manualEditingBlockIndex = nil
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: OrbitFileTreeModel.sfSymbolName(forFilename: OrbitPathLogic.basename(file.path)))
                                            .font(.system(size: 11))
                                            .foregroundStyle(palette.fgMuted)
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(OrbitPathLogic.basename(file.path))
                                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                                .foregroundStyle(palette.fgPrimary)
                                                .lineLimit(1)
                                            Text(file.isBinary ? OrbitL10n.tr("Binary") : OrbitL10n.fmt("%d block(s)", file.totalBlocks))
                                                .font(.system(size: 10))
                                                .foregroundStyle(palette.fgMuted)
                                        }
                                        Spacer()
                                    }
                                    .padding(8)
                                    .background(isSelected ? palette.activeRowFill : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(8)
                    }
                    .frame(width: 210)
                    .background(palette.drawer)

                    OrbitMacHairline(axis: .vertical)

                    // Right 3-Way Blocks View
                    if let file = activeFile {
                        VStack(spacing: 0) {
                            HStack(spacing: 8) {
                                Text(file.path)
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                Button {
                                    let prompt = OrbitGitConflictPromptLogic.formatResolveConflictsPrompt(
                                        conflicts: [file],
                                        rebaseStatus: rebase
                                    )
                                    store.sendPromptTextToComposer(prompt, autoSubmit: false)
                                    store.showToast(OrbitL10n.tr("Sent file conflict to Composer"), style: .info)
                                    dismiss()
                                } label: {
                                    Label(OrbitL10n.tr("Ask Agent"), systemImage: "sparkles")
                                }
                                .controlSize(.small)
                                .help(OrbitL10n.tr("Ask Agent to resolve this conflicted file"))

                                Button(OrbitL10n.tr("Accept All Ours")) {
                                    resolve(file: file, blockIndex: nil, resolution: .ours)
                                }
                                .controlSize(.small)
                                .disabled(isMutating)

                                Button(OrbitL10n.tr("Accept All Theirs")) {
                                    resolve(file: file, blockIndex: nil, resolution: .theirs)
                                }
                                .controlSize(.small)
                                .disabled(isMutating)
                            }
                            .padding(10)
                            .background(palette.elevated)

                            OrbitMacHairline()

                            ScrollView {
                                VStack(alignment: .leading, spacing: 12) {
                                    if file.isBinary {
                                        Text(OrbitL10n.tr("Binary conflict — choose Accept All Ours or Accept All Theirs above."))
                                            .font(.system(size: 13))
                                            .foregroundStyle(palette.fgMuted)
                                            .padding(12)
                                    } else {
                                        ForEach(file.blocks, id: \.index) { block in
                                            conflictBlockCard(file: file, block: block, palette: palette)
                                        }
                                    }
                                }
                                .padding(12)
                            }
                            .background(palette.code)
                        }
                    }
                }
            }

            OrbitMacHairline()

            HStack(spacing: 8) {
                if !conflicts.isEmpty {
                    Button {
                        let prompt = OrbitGitConflictPromptLogic.formatResolveConflictsPrompt(
                            conflicts: conflicts,
                            rebaseStatus: rebase
                        )
                        store.sendPromptTextToComposer(prompt, autoSubmit: false)
                        store.showToast(OrbitL10n.tr("Sent conflict context to Composer"), style: .info)
                        dismiss()
                    } label: {
                        Label(OrbitL10n.tr("Ask Agent to Resolve Conflicts"), systemImage: "sparkles")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }

                if rebase?.inProgress == true {
                    Button(OrbitL10n.tr("Abort Rebase"), role: .destructive) {
                        Task { @MainActor in
                            await store.gitContinueOrAbortRebase(abort: true)
                            dismiss()
                        }
                    }
                    .controlSize(.small)

                    Button(OrbitL10n.tr("Continue Rebase")) {
                        Task { @MainActor in
                            await store.gitContinueOrAbortRebase(abort: false)
                            if store.activeGitConflicts.isEmpty {
                                dismiss()
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(!conflicts.isEmpty || isMutating)
                }
                Spacer()
                Button(OrbitL10n.tr("Done")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(12)
        }
        .frame(width: 840, height: 560)
        .onAppear {
            if selectedPath == nil {
                selectedPath = store.activeGitConflicts.first?.path
            }
        }
    }

    @ViewBuilder
    private func conflictBlockCard(
        file: GitConflictFile,
        block: GitConflictBlock,
        palette: OrbitPalette
    ) -> some View {
        let isEditingManually = manualEditingBlockIndex == block.index

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Conflict #\(block.index + 1) · L\(block.startLine)–L\(block.endLine)")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.fgSecondary)
                Spacer()
                Button(OrbitL10n.tr("Accept Ours")) {
                    resolve(file: file, blockIndex: block.index, resolution: .ours)
                }
                .controlSize(.mini)
                .disabled(isMutating)

                Button(OrbitL10n.tr("Accept Theirs")) {
                    resolve(file: file, blockIndex: block.index, resolution: .theirs)
                }
                .controlSize(.mini)
                .disabled(isMutating)

                Button(OrbitL10n.tr("Accept Both")) {
                    resolve(file: file, blockIndex: block.index, resolution: .both)
                }
                .controlSize(.mini)
                .disabled(isMutating)

                Button(isEditingManually ? OrbitL10n.tr("Cancel Edit") : OrbitL10n.tr("Edit Manually")) {
                    if isEditingManually {
                        manualEditingBlockIndex = nil
                    } else {
                        manualEditingBlockIndex = block.index
                        manualBlockText = block.ours + (block.theirs.isEmpty ? "" : "\n" + block.theirs)
                    }
                }
                .controlSize(.mini)
            }

            if !block.contextBefore.isEmpty {
                Text(block.contextBefore.joined(separator: "\n"))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(palette.fgFaint)
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if isEditingManually {
                VStack(alignment: .trailing, spacing: 6) {
                    TextEditor(text: $manualBlockText)
                        .font(.system(size: 11, design: .monospaced))
                        .frame(minHeight: 110)
                        .padding(4)
                        .background(palette.drawer, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(palette.accentSky, lineWidth: 1)
                        )
                    Button(OrbitL10n.tr("Save Resolution")) {
                        let resolvedText = manualBlockText
                        manualEditingBlockIndex = nil
                        resolve(file: file, blockIndex: block.index, resolution: .manualContent(content: resolvedText))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(isMutating)
                }
            } else {
                // Ours (Added / Green)
                VStack(alignment: .leading, spacing: 2) {
                    Text("OURS (\(block.oursLabel))")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(palette.added)
                    Text(block.ours.isEmpty ? "(empty)" : block.ours)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgPrimary)
                        .textSelection(.enabled)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.added.opacity(0.11), in: RoundedRectangle(cornerRadius: 6))

                // Optional Base (diff3)
                if let base = block.base {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("BASE (\(block.baseLabel ?? "ancestor"))")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(palette.fgMuted)
                        Text(base.isEmpty ? "(empty)" : base)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(palette.fgSecondary)
                            .textSelection(.enabled)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6))
                }

                // Theirs (Sky)
                VStack(alignment: .leading, spacing: 2) {
                    Text("THEIRS (\(block.theirsLabel))")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(palette.accentSky)
                    Text(block.theirs.isEmpty ? "(empty)" : block.theirs)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgPrimary)
                        .textSelection(.enabled)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.accentSky.opacity(0.11), in: RoundedRectangle(cornerRadius: 6))
            }

            if !block.contextAfter.isEmpty {
                Text(block.contextAfter.joined(separator: "\n"))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(palette.fgFaint)
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(10)
        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
    }

    private func resolve(file: GitConflictFile, blockIndex: UInt32?, resolution: GitConflictResolution) {
        isMutating = true
        Task { @MainActor in
            defer { isMutating = false }
            _ = await store.resolveGitConflictBlock(
                path: file.path,
                blockIndex: blockIndex,
                resolution: resolution,
                autoStage: true,
                expectedSha256: file.contentSha256
            )
        }
    }
}

// MARK: - Orbit Patrol Report Panel (`PATROL-01` + Live Search Input `M4.6`)

private struct OrbitMacPatrolReportPanelView: View {
    @Bindable var store: OrbitMacAppStore
    let palette: OrbitPalette
    let report: OrbitPatrolReport?
    let metadata: OrbitPatrolRunMetadata?
    let isRunning: Bool
    let onJumpToFileLine: (String, Int, Int) -> Void
    let onClose: () -> Void

    @State private var selectedSeverity: OrbitPatrolSeverity? = nil
    @State private var filterQuery: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.accentSky)
                Text(OrbitL10n.tr("Orbit Patrol Report"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)

                if let report {
                    let verdict = OrbitPatrolReportModel.computeVerdict(report)
                    verdictBadge(verdict)
                }

                Spacer()

                Button {
                    Task { @MainActor in
                        _ = await store.runPrPatrolAndStoreReport()
                    }
                } label: {
                    HStack(spacing: 4) {
                        if isRunning {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "play.fill")
                                .font(.system(size: 10))
                        }
                        Text(report == nil ? OrbitL10n.tr("Run Patrol") : OrbitL10n.tr("Re-run"))
                            .font(.system(size: 11, weight: .medium))
                    }
                }
                .controlSize(.small)
                .disabled(isRunning)

                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(palette.fgMuted)
                }
                .buttonStyle(.plain)
            }

            if isRunning && report == nil {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(OrbitL10n.tr("Analyzing diff for security, correctness, and concurrency risks…"))
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgMuted)
                }
                .padding(.vertical, 6)
            } else if let report {
                let counts = OrbitPatrolReportModel.countBySeverity(report.findings)
                let actionable = report.findings.filter { $0.severity == .p0 || $0.severity == .p1 }
                let visibleFindings = OrbitPatrolReportModel.filterFindings(
                    report.findings,
                    severities: selectedSeverity.map { [$0] },
                    query: filterQuery
                )

                // Summary + Filter Pills + Batch Fix
                HStack(spacing: 6) {
                    severityFilterPill(label: "\(OrbitL10n.tr("All")) (\(counts.total))", severity: nil)
                    severityFilterPill(label: "P0 (\(counts.p0))", severity: .p0)
                    severityFilterPill(label: "P1 (\(counts.p1))", severity: .p1)
                    severityFilterPill(label: "P2 (\(counts.p2))", severity: .p2)

                    Spacer(minLength: 4)

                    if !actionable.isEmpty {
                        Button(OrbitL10n.fmt("Fix All (%d)", actionable.count)) {
                            let prompt = OrbitPatrolReportModel.formatPatrolFixPrompt(findings: actionable, report: report)
                            store.sendPromptTextToComposer(prompt, autoSubmit: false)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                    }
                }

                // Live Search Input wired to `filterQuery` (`M4.6`)
                if !report.findings.isEmpty || !filterQuery.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgMuted)
                        TextField(OrbitL10n.tr("Search findings by title, file, or category…"), text: $filterQuery)
                            .textFieldStyle(.plain)
                            .font(.system(size: 13))
                        if !filterQuery.isEmpty {
                            Button {
                                filterQuery = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.fgFaint)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 26)
                    .background(palette.code, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(palette.borderDefault, lineWidth: 0.5)
                    )
                }

                // Metadata strip
                HStack(spacing: 8) {
                    Text("\(report.baseRef.prefix(8))..\(report.headRef.prefix(8))")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(palette.fgFaint)
                    if let metadata {
                        Text("· \(metadata.filesReviewed) \(OrbitL10n.tr("files")) · \(metadata.droppedFalsePositives) \(OrbitL10n.tr("filtered"))")
                            .font(.system(size: 10))
                            .foregroundStyle(palette.fgFaint)
                    }
                    Text("· \(OrbitPatrolReportModel.formatDuration(report.durationMs))")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(palette.fgFaint)
                    Spacer()
                }

                if visibleFindings.isEmpty {
                    Text(
                        report.findings.isEmpty
                            ? OrbitL10n.tr("No issues detected — changes look clean.")
                            : OrbitL10n.tr("No findings match the current filter or search query.")
                    )
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.vertical, 4)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(visibleFindings) { finding in
                                findingCard(finding)
                            }
                        }
                    }
                    .frame(maxHeight: 220)
                }
            } else {
                Text(OrbitL10n.tr("Run Orbit Patrol to inspect your branch changes for bugs, security risks, and regressions."))
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgMuted)
            }
        }
        .padding(10)
        .background(palette.elevated.opacity(0.85))
    }

    @ViewBuilder
    private func verdictBadge(_ verdict: OrbitPatrolVerdict) -> some View {
        let (label, color): (String, Color) = {
            switch verdict {
            case .clean: return (OrbitL10n.tr("Clean"), palette.direct)
            case .needsReview: return (OrbitL10n.tr("Needs Review"), palette.warning)
            case .blocked: return (OrbitL10n.tr("Blocked"), palette.danger)
            }
        }()
        Text(label)
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.15), in: Capsule())
    }

    @ViewBuilder
    private func severityFilterPill(label: String, severity: OrbitPatrolSeverity?) -> some View {
        let isSelected = selectedSeverity == severity
        Button(label) {
            selectedSeverity = severity
        }
        .buttonStyle(.plain)
        .font(.system(size: 10, weight: isSelected ? .semibold : .medium))
        .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgMuted)
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(isSelected ? palette.activeRowFill : palette.subtleFill.opacity(0.5), in: Capsule())
    }

    @ViewBuilder
    private func findingCard(_ finding: OrbitPatrolFinding) -> some View {
        let sevColor: Color = {
            switch finding.severity {
            case .p0: return palette.danger
            case .p1: return palette.warning
            case .p2: return palette.accentSky
            }
        }()
        let sevLabel: String = {
            switch finding.severity {
            case .p0: return "P0 · Critical"
            case .p1: return "P1 · High"
            case .p2: return "P2 · Medium"
            }
        }()

        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(sevLabel)
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(sevColor)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(sevColor.opacity(0.14), in: Capsule())

                Text(finding.category.displayLabel)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(palette.subtleFill, in: Capsule())

                Button {
                    onJumpToFileLine(finding.filePath, finding.startLine, finding.endLine)
                } label: {
                    Text(OrbitPatrolReportModel.formatLocation(finding))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(palette.accentSky)
                        .underline()
                        .lineLimit(1)
                }
                .buttonStyle(.plain)

                Spacer()

                Button(OrbitL10n.tr("Send to Agent to Fix")) {
                    let prompt = OrbitPatrolReportModel.formatPatrolFixPrompt(finding: finding)
                    store.sendPromptTextToComposer(prompt, autoSubmit: false)
                }
                .controlSize(.mini)
            }

            Text(finding.title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(palette.fgPrimary)

            if !finding.summary.isEmpty {
                Text(finding.summary)
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgSecondary)
                    .lineLimit(3)
            }

            if !finding.suggestedFix.isEmpty {
                Text("\(OrbitL10n.tr("Fix:")) \(finding.suggestedFix)")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(2)
            }
        }
        .padding(8)
        .background(palette.drawer, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(sevColor.opacity(0.28), lineWidth: 0.5)
        )
    }
}
