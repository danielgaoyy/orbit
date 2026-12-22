import AppKit
import Foundation
import SwiftUI

// MARK: - Git Diff Plumbing Meta Filter & Hunk Header Formatter

enum OrbitDiffMetaFilter {
    /// Returns `true` for redundant raw git plumbing lines (`diff --git`, `index ...`, `--- a/...`,
    /// `+++ b/...`) that duplicate the Review file header bar, while preserving meaningful metadata
    /// such as binary file notices, renames, file mode changes, and `\ No newline at end of file`.
    static func shouldHidePlumbingMetaLine(_ line: FfiDiffLine) -> Bool {
        guard line.kind == .meta else { return false }
        let text = line.content
        return text.hasPrefix("diff --git ")
            || text.hasPrefix("index ")
            || text.hasPrefix("--- ")
            || text.hasPrefix("+++ ")
    }

    /// Overload for side-by-side header rows that carry raw text without an `FfiDiffLine` wrapper.
    static func shouldHidePlumbingHeaderText(_ text: String) -> Bool {
        text.hasPrefix("diff --git ")
            || text.hasPrefix("index ")
            || text.hasPrefix("--- ")
            || text.hasPrefix("+++ ")
    }
}

enum OrbitDiffHunkHeaderFormatter {
    /// Splits a standard unified hunk header (`@@ -15,9 +15,11 @@ extension Foo {`) into its
    /// monospaced range token and optional trailing symbol/function context for crisp two-tone display.
    static func splitHeader(_ raw: String) -> (range: String, context: String?) {
        let trimmed = raw.trimmingCharacters(in: .newlines)
        guard trimmed.hasPrefix("@@") else {
            return (trimmed, nil)
        }
        let afterOpen = trimmed.index(trimmed.startIndex, offsetBy: 2)
        guard let closeRange = trimmed.range(of: "@@", range: afterOpen..<trimmed.endIndex) else {
            return (trimmed, nil)
        }
        let rangePart = String(trimmed[..<closeRange.upperBound])
        let contextPart = String(trimmed[closeRange.upperBound...]).trimmingCharacters(in: .whitespaces)
        return (rangePart, contextPart.isEmpty ? nil : contextPart)
    }

    static func attributedNSHeader(_ raw: String, palette: OrbitPalette) -> NSAttributedString {
        let parts = splitHeader(raw)
        let out = NSMutableAttributedString()
        out.append(NSAttributedString(
            string: parts.range,
            attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold),
                .foregroundColor: NSColor(palette.fgMuted),
            ]
        ))
        if let ctx = parts.context {
            out.append(NSAttributedString(
                string: "  \(ctx)",
                attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
                    .foregroundColor: NSColor(palette.fgSecondary),
                ]
            ))
        }
        return out
    }
}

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

    /// Maps every source line index in `lines` to its deterministic side-by-side row ID without
    /// allocating SwiftUI views, enabling accurate Find & `[`/`]` navigation across unmounted files.
    public static func sourceLineToRowIdMap(from rows: [OrbitSideBySideDiffRow]) -> [Int: Int] {
        var lineMap: [Int: Int] = [:]
        lineMap.reserveCapacity(rows.count * 2)
        for row in rows {
            if let lIdx = row.leftSourceIndex { lineMap[lIdx] = row.id }
            if let rIdx = row.rightSourceIndex { lineMap[rIdx] = row.id }
            if row.isHunkHeader && row.sourceLineIndex >= 0 {
                lineMap[row.sourceLineIndex] = row.id
            }
        }
        return lineMap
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
