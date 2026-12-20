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

        if (oldMidEnd - oldMidStart) > maxDetailedLineChars || (newMidEnd - newMidStart) > maxDetailedLineChars {
            return OrbitDiffIntralinePairResult(
                removedSpans: [OrbitDiffIntralineSpan(start: oldMidStart, end: oldMidEnd)],
                addedSpans: [OrbitDiffIntralineSpan(start: newMidStart, end: newMidEnd)]
            )
        }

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

    public static func convertUtf8Spans(
        _ utf8Spans: [FfiInlineDiffSpan],
        in content: String
    ) -> [OrbitDiffIntralineSpan] {
        guard !utf8Spans.isEmpty, !content.isEmpty else { return [] }
        let utf8View = content.utf8
        let totalBytes = utf8View.count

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

            if (c == "@" || c == "#") && i + 1 < count && (chars[i + 1].isLetter || chars[i + 1] == "_") {
                let start = i
                i += 1
                while i < count && (chars[i].isLetter || chars[i].isNumber || chars[i] == "_") {
                    i += 1
                }
                spans.append(OrbitDiffSyntaxSpan(start: start, end: i, kind: .attribute))
                continue
            }

            if c.isNumber && (i == 0 || !(chars[i - 1].isLetter || chars[i - 1] == "_")) {
                let start = i
                i += 1
                while i < count && (chars[i].isNumber || chars[i] == "_" || chars[i] == "." || chars[i] == "x" || chars[i] == "X" || ("a"..."f").contains(chars[i]) || ("A"..."F").contains(chars[i])) {
                    i += 1
                }
                spans.append(OrbitDiffSyntaxSpan(start: start, end: i, kind: .number))
                continue
            }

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

    public static func splitWorkspaceFileLines(_ text: String) -> [String] {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        var lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.last == "" && normalized.hasSuffix("\n") {
            lines.removeLast()
        }
        return lines
    }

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

    public static func indexPatrolFindings(_ findings: [OrbitPatrolFinding]) -> [String: [OrbitPatrolFinding]] {
        var map: [String: [OrbitPatrolFinding]] = [:]
        map.reserveCapacity(findings.count)
        for finding in findings {
            let key = patrolLineKey(path: finding.filePath, line: max(1, finding.startLine))
            map[key, default: []].append(finding)
        }
        return map
    }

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

// MARK: - Pure Review Adapters & Row Actions

enum OrbitReviewAdapters {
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

    static func isOpenPrWithPendingChecks(_ pr: GitPrStatus?) -> Bool {
        guard let pr, pr.availability == .available else { return false }
        let normalizedState = (pr.state ?? "OPEN").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard normalizedState == "OPEN" else { return false }
        return pr.pendingChecks > 0 || pr.checks.contains(where: { $0.state == .pending })
    }
}

enum OrbitDiffRowAction {
    case comment(filePath: String, lineIndex: Int, side: OrbitDiffSide, lineNumber: Int?, isShift: Bool)
    case quote(filePath: String, lineNumber: Int?, prefix: String, content: String)
    case askBtw(filePath: String, lineNumber: Int?, prefix: String, content: String)
}

// MARK: - Bounded LRU Diff Render Cache (*Orbital Quiet Precision* Monochrome Diff Prose)

@MainActor
final class OrbitReviewDiffRenderCache {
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

        let fontInt = Int((codeFontSize * 10).rounded())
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
            case .hunkHeader, .meta, .context: prefixAttr.swiftUI.foregroundColor = palette.fgFaint
            }
            output.append(prefixAttr)
        }

        let chars = Array(line.content)
        let count = chars.count
        guard count > 0 else { return output }

        // Orbital Quiet Precision: Monochrome cool-slate diff prose — reserve chromatic color
        // exclusively for semantic + / - diff indicators, intraline change pills, and find matches!
        let baseFg = defaultLineForeground(for: line.kind, palette: palette)
        var fgColors = Array(repeating: baseFg, count: count)
        var isBold = Array(repeating: false, count: count)
        var isItalic = Array(repeating: false, count: count)

        if line.kind != .meta && line.kind != .hunkHeader {
            let syntaxSpans = OrbitDiffLightweightSyntaxLexer.tokenize(line: line.content, fileExtension: fileExtension)
            for span in syntaxSpans {
                let lo = max(0, min(span.start, count))
                let hi = max(lo, min(span.end, count))
                guard hi > lo else { continue }
                let color: Color = span.kind == .comment ? palette.fgMuted : baseFg
                let bold = span.kind == .keyword
                let italic = span.kind == .comment
                for pos in lo..<hi {
                    fgColors[pos] = color
                    isBold[pos] = bold
                    isItalic[pos] = italic
                }
            }
        }

        var bgColors = Array<Color?>(repeating: nil, count: count)
        if !intralineSpans.isEmpty {
            let pillBg: Color = {
                switch line.kind {
                case .added:
                    return palette.added.opacity(palette.isDark ? 0.28 : 0.20)
                case .removed:
                    return palette.removed.opacity(palette.isDark ? 0.30 : 0.20)
                default:
                    return palette.subtleFill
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

        for match in findMatches {
            let lo = max(0, min(match.start, count))
            let hi = max(lo, min(match.end, count))
            guard hi > lo else { continue }
            let isActive = match.id == activeFindMatchId
            let matchBg = palette.warning.opacity(isActive ? 0.56 : 0.28)
            for pos in lo..<hi {
                bgColors[pos] = matchBg
                fgColors[pos] = palette.fgPrimary
                if isActive { isBold[pos] = true }
            }
        }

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
        case .added, .removed, .context:
            return palette.fgPrimary
        case .hunkHeader:
            return palette.fgSecondary
        case .meta:
            return palette.fgMuted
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

// MARK: - Scoped Tab-Safe Git Operations Coordinator (`P1-INSP-02`)

private struct OrbitReviewDecodedBranchInfo: Decodable {
    let name: String
    let is_current: Bool?
    let upstream: String?
    let checked_out_worktree_path: String?
}

private struct OrbitReviewDecodedBranchList: Decodable {
    let branches: [OrbitReviewDecodedBranchInfo]
}

@MainActor
enum OrbitScopedGitCoordinator {
    static func refreshBothModes(store: OrbitMacAppStore, hostId: String, cwd: String) {
        store.requestGitReview(hostId: hostId, cwd: cwd, staged: false)
        store.requestGitReview(hostId: hostId, cwd: cwd, staged: true)
    }

    static func stagePaths(
        store: OrbitMacAppStore,
        hostId: String,
        cwd: String,
        paths: [String],
        all: Bool
    ) async -> Bool {
        guard let core = store.session?.core, !hostId.isEmpty, !cwd.isEmpty else {
            store.showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return false
        }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.gitStagePaths(hostId: hostId, cwd: cwd, paths: paths, all: all)
            }
            refreshBothModes(store: store, hostId: hostId, cwd: cwd)
            store.showToast(all ? OrbitL10n.tr("Staged all changes") : OrbitL10n.tr("Staged file"), style: .success)
            return true
        } catch {
            store.lastActionError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    static func unstagePaths(
        store: OrbitMacAppStore,
        hostId: String,
        cwd: String,
        paths: [String],
        all: Bool
    ) async -> Bool {
        guard let core = store.session?.core, !hostId.isEmpty, !cwd.isEmpty else {
            store.showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return false
        }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.gitUnstagePaths(hostId: hostId, cwd: cwd, paths: paths, all: all)
            }
            refreshBothModes(store: store, hostId: hostId, cwd: cwd)
            store.showToast(all ? OrbitL10n.tr("Unstaged all changes") : OrbitL10n.tr("Unstaged file"), style: .success)
            return true
        } catch {
            store.lastActionError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    static func discardFiles(
        store: OrbitMacAppStore,
        hostId: String,
        cwd: String,
        paths: [String],
        includeUntracked: Bool
    ) async -> Bool {
        guard let core = store.session?.core, !hostId.isEmpty, !cwd.isEmpty else {
            store.showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return false
        }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.gitDiscardFiles(
                    hostId: hostId,
                    cwd: cwd,
                    paths: paths,
                    includeUntracked: includeUntracked
                )
            }
            refreshBothModes(store: store, hostId: hostId, cwd: cwd)
            store.requestWorkspaceFiles(hostId: hostId, cwd: cwd, force: true)
            store.showToast(OrbitL10n.tr("Discarded changes"), style: .success)
            return true
        } catch {
            store.lastActionError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    static func applyHunkPatch(
        store: OrbitMacAppStore,
        hostId: String,
        cwd: String,
        filePath: String,
        hunk: OrbitDiffHunk,
        reverse: Bool,
        cached: Bool
    ) async -> Bool {
        guard let desktop = store.desktopBridge, !hostId.isEmpty, !cwd.isEmpty else {
            store.showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return false
        }
        do {
            let patch = try OrbitGitPatch.buildSingleHunkPatch(filePath: filePath, hunk: hunk)
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.gitApplyHunkJson(
                    hostId: hostId,
                    cwd: cwd,
                    patch: patch,
                    reverse: reverse,
                    cached: cached
                )
            }
            refreshBothModes(store: store, hostId: hostId, cwd: cwd)
            if reverse && cached {
                store.showToast(OrbitL10n.tr("Unstaged hunk"), style: .success)
            } else if reverse {
                store.showToast(OrbitL10n.tr("Discarded hunk"), style: .success)
            } else {
                store.showToast(OrbitL10n.tr("Staged hunk"), style: .success)
            }
            return true
        } catch {
            store.lastActionError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    static func generateCommitMessage(
        store: OrbitMacAppStore,
        hostId: String,
        cwd: String
    ) async -> String? {
        guard let core = store.session?.core, !hostId.isEmpty, !cwd.isEmpty else {
            store.showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return nil
        }
        do {
            let generated = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.gitGenerateCommitMessage(hostId: hostId, cwd: cwd)
            }
            return generated.message
        } catch {
            store.lastActionError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
            return nil
        }
    }

    static func commitChanges(
        store: OrbitMacAppStore,
        hostId: String,
        cwd: String,
        wsKey: String,
        message: String,
        stageAllFirst: Bool,
        amend: Bool,
        pushAfter: Bool
    ) async -> Bool {
        guard let core = store.session?.core, !hostId.isEmpty, !cwd.isEmpty else {
            store.showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return false
        }
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            store.showToast(OrbitL10n.tr("Commit message cannot be empty"), style: .warning)
            return false
        }
        do {
            if stageAllFirst {
                _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.gitStagePaths(hostId: hostId, cwd: cwd, paths: [], all: true)
                }
            }
            let commitResult = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.gitCommit(hostId: hostId, cwd: cwd, message: trimmed, amend: amend)
            }
            var history = store.workbench.commitHistoryByWorkspaceKey[wsKey] ?? []
            history.removeAll { $0 == trimmed }
            history.append(trimmed)
            if history.count > 25 {
                history.removeFirst(history.count - 25)
            }
            store.workbench.commitHistoryByWorkspaceKey[wsKey] = history

            if pushAfter {
                _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.gitPush(hostId: hostId, cwd: cwd, remote: nil, branch: nil, setUpstream: true)
                }
                store.showToast(
                    OrbitL10n.fmt("Committed %@ and pushed", commitResult.shortSha),
                    style: .success
                )
            } else {
                store.showToast(
                    amend
                        ? OrbitL10n.fmt("Amended commit %@", commitResult.shortSha)
                        : OrbitL10n.fmt("Committed %@", commitResult.shortSha),
                    style: .success
                )
            }
            refreshBothModes(store: store, hostId: hostId, cwd: cwd)
            return true
        } catch {
            store.lastActionError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    static func pushBranch(
        store: OrbitMacAppStore,
        hostId: String,
        cwd: String,
        setUpstream: Bool = true
    ) async -> Bool {
        guard let core = store.session?.core, !hostId.isEmpty, !cwd.isEmpty else {
            store.showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return false
        }
        do {
            let result = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.gitPush(hostId: hostId, cwd: cwd, remote: nil, branch: nil, setUpstream: setUpstream)
            }
            store.showToast(OrbitL10n.fmt("Pushed %@ to %@", result.branch, result.remote), style: .success)
            refreshBothModes(store: store, hostId: hostId, cwd: cwd)
            return true
        } catch {
            store.lastActionError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    static func fetchBranches(
        store: OrbitMacAppStore,
        hostId: String,
        cwd: String
    ) async -> [OrbitGitBranchRecord] {
        guard let desktop = store.desktopBridge, !hostId.isEmpty, !cwd.isEmpty else { return [] }
        let wsKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: hostId, cwd: cwd)
        do {
            let json = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.gitListBranchesJson(hostId: hostId, cwd: cwd)
            }
            guard let data = json.data(using: .utf8) else { return [] }
            let decoded = try JSONDecoder().decode(OrbitReviewDecodedBranchList.self, from: data)
            let mapped = decoded.branches.map {
                OrbitGitBranchRecord(
                    name: $0.name,
                    isCurrent: $0.is_current ?? false,
                    upstream: $0.upstream,
                    worktreePath: $0.checked_out_worktree_path
                )
            }
            store.workbench.gitBranchesByWorkspaceKey[wsKey] = mapped
            return mapped
        } catch {
            store.lastActionError = error.localizedDescription
            return store.workbench.gitBranchesByWorkspaceKey[wsKey] ?? []
        }
    }

    static func checkoutBranch(
        store: OrbitMacAppStore,
        hostId: String,
        cwd: String,
        branch: String,
        create: Bool,
        startPoint: String? = nil
    ) async -> Bool {
        guard let desktop = store.desktopBridge, !hostId.isEmpty, !cwd.isEmpty else {
            store.showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return false
        }
        let trimmed = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.gitCheckoutBranchJson(
                    hostId: hostId,
                    cwd: cwd,
                    branch: trimmed,
                    create: create,
                    startPoint: startPoint
                )
            }
            store.showToast(
                create
                    ? OrbitL10n.fmt("Created & switched to %@", trimmed)
                    : OrbitL10n.fmt("Switched to branch %@", trimmed),
                style: .success
            )
            _ = await fetchBranches(store: store, hostId: hostId, cwd: cwd)
            refreshBothModes(store: store, hostId: hostId, cwd: cwd)
            return true
        } catch {
            store.lastActionError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    static func fetchUntrackedDiff(
        store: OrbitMacAppStore,
        hostId: String,
        cwd: String,
        wsKey: String,
        path: String
    ) async -> FfiDiffFile? {
        guard let core = store.session?.core, !hostId.isEmpty, !cwd.isEmpty else { return nil }
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let cacheKey = "\(wsKey)::\(trimmed)"
        store.workbench.pendingUntrackedDiffPathsByWorkspaceKey[wsKey, default: []].insert(trimmed)

        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.fetchGitDiff(hostId: hostId, cwd: cwd, path: trimmed, staged: false)
        }
        let review = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.gitReviewForMode(hostId: hostId, cwd: cwd, path: trimmed, staged: false)
        }
        if let matched = review.diffFiles.first(where: { $0.path == trimmed }) ?? review.diffFiles.first,
           !matched.lines.isEmpty
        {
            store.workbench.untrackedFileDiffsByKey[cacheKey] = matched
            return matched
        }
        return store.workbench.untrackedFileDiffsByKey[cacheKey]
    }

    static func readWorkspaceFileText(
        store: OrbitMacAppStore,
        hostId: String,
        cwd: String,
        path: String
    ) async -> String? {
        guard let core = store.session?.core, !hostId.isEmpty, !cwd.isEmpty else { return nil }
        let cacheKey = OrbitMacAppStore.filePreviewCacheKey(hostId: hostId, cwd: cwd, path: path)
        if let cached = store.ui.filePreviewsByKey[cacheKey], !cached.content.isEmpty {
            return cached.content
        }
        do {
            let file: FfiWorkspaceFile = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.readWorkspaceFile(hostId: hostId, cwd: cwd, path: path)
            }
            return file.content
        } catch {
            return nil
        }
    }

    static func fetchPrStatus(
        store: OrbitMacAppStore,
        hostId: String,
        cwd: String
    ) async -> FfiPrStatusView? {
        guard !hostId.isEmpty, !cwd.isEmpty else { return nil }
        return await store.fetchGitPrStatus(hostId: hostId, cwd: cwd)
    }

    static func refreshStashesAndConflicts(
        store: OrbitMacAppStore,
        hostId: String,
        cwd: String
    ) async -> (stashes: [GitStashEntry], conflicts: [GitConflictFile], rebase: GitRebaseStatus?) {
        guard let core = store.session?.core, !hostId.isEmpty, !cwd.isEmpty else {
            return ([], [], nil)
        }
        let wsKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: hostId, cwd: cwd)
        async let stashesTask: [GitStashEntry] = {
            (try? await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.gitStashList(hostId: hostId, cwd: cwd).entries
            }) ?? []
        }()
        async let conflictsTask: [GitConflictFile] = {
            (try? await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.gitConflicts(hostId: hostId, cwd: cwd).files
            }) ?? []
        }()
        async let rebaseTask: GitRebaseStatus? = {
            try? await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.gitRebaseStatus(hostId: hostId, cwd: cwd)
            }
        }()
        let (stashes, conflicts, rebase) = await (stashesTask, conflictsTask, rebaseTask)
        store.workbench.gitStashesByWorkspaceKey[wsKey] = stashes
        store.workbench.gitConflictsByWorkspaceKey[wsKey] = conflicts
        if let rebase {
            store.workbench.gitRebaseStatusByWorkspaceKey[wsKey] = rebase
        } else {
            store.workbench.gitRebaseStatusByWorkspaceKey.removeValue(forKey: wsKey)
        }
        return (stashes, conflicts, rebase)
    }
}
