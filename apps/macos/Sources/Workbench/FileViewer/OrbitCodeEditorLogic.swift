import Foundation
import OrbitAppleLogic

// MARK: - Pure Code Editor Logic (O(log N) UTF-16 Math, Incremental Offsets, Viewport Windowing, Lazy 250-Line Chunks)

public enum OrbitCodeEditorLogic {
    public static let largeFileLineThreshold = 250
    public static let highlightViewportOverscanLines = 120
    public static let syntaxHighlightChunkSize = 250

    public static func lineAndColumn(
        utf16Offset: Int,
        lineStarts: [Int],
        textLength: Int
    ) -> (line: Int, column: Int) {
        let clamped = min(max(0, utf16Offset), max(0, textLength))
        guard !lineStarts.isEmpty else {
            return (line: 1, column: clamped + 1)
        }
        let line = oneBasedLine(forUtf16Offset: clamped, lineStarts: lineStarts)
        let start = lineStarts[min(max(0, line - 1), lineStarts.count - 1)]
        return (line: line, column: max(1, (clamped - start) + 1))
    }

    public static func lineAndColumn(in text: NSString, utf16Offset: Int) -> (line: Int, column: Int) {
        let clamped = min(max(0, utf16Offset), text.length)
        var line = 1
        var lastNewlineEnd = 0
        var i = 0
        while i < clamped {
            if text.character(at: i) == 0x0A {
                line += 1
                lastNewlineEnd = i + 1
            }
            i += 1
        }
        return (line: line, column: (clamped - lastNewlineEnd) + 1)
    }

    public static func utf16Offset(
        line: Int,
        column: Int,
        lineStarts: [Int],
        textLength: Int
    ) -> Int {
        guard !lineStarts.isEmpty else { return min(max(0, column - 1), max(0, textLength)) }
        let idx = min(max(0, line - 1), lineStarts.count - 1)
        let lineStart = lineStarts[idx]
        let lineEnd: Int = (idx + 1 < lineStarts.count)
            ? max(lineStart, lineStarts[idx + 1] - 1)
            : max(lineStart, textLength)
        let target = lineStart + max(0, column - 1)
        return min(max(lineStart, target), min(lineEnd, max(0, textLength)))
    }

    public static func utf16Offset(in text: NSString, line: Int, column: Int) -> Int {
        let targetLine = max(1, line)
        let targetCol = max(1, column)
        let length = text.length
        var curLine = 1
        var i = 0
        while i < length && curLine < targetLine {
            if text.character(at: i) == 0x0A {
                curLine += 1
            }
            i += 1
        }
        var col = 1
        while i < length && col < targetCol && text.character(at: i) != 0x0A {
            i += 1
            col += 1
        }
        return min(max(0, i), length)
    }

    public static func utf16LineRange(in text: NSString, startLine: Int, endLine: Int) -> NSRange {
        let loLine = max(1, min(startLine, endLine))
        let hiLine = max(loLine, endLine)
        let startOffset = utf16Offset(in: text, line: loLine, column: 1)
        let length = text.length
        var curLine = loLine
        var i = startOffset
        while i < length {
            if text.character(at: i) == 0x0A {
                if curLine >= hiLine {
                    break
                }
                curLine += 1
            }
            i += 1
        }
        return NSRange(location: startOffset, length: max(0, i - startOffset))
    }

    /// Extracts the substring covering 1-based `startLine...endLine` using precomputed `lineStarts` in O(1).
    public static func sliceLines(
        in text: NSString,
        lineStarts: [Int],
        startLine: Int,
        endLine: Int
    ) -> String {
        guard !lineStarts.isEmpty, text.length > 0 else { return "" }
        let loIdx = min(max(0, startLine - 1), lineStarts.count - 1)
        let hiIdx = min(max(loIdx, endLine - 1), lineStarts.count - 1)
        let startOff = lineStarts[loIdx]
        let endOff: Int = (hiIdx + 1 < lineStarts.count)
            ? max(startOff, lineStarts[hiIdx + 1] - 1)
            : text.length
        let clampedStart = min(max(0, startOff), text.length)
        let clampedLen = max(0, min(endOff, text.length) - clampedStart)
        return text.substring(with: NSRange(location: clampedStart, length: clampedLen))
    }

    public static func computeLineStartOffsets(in text: NSString) -> [Int] {
        var starts: [Int] = [0]
        let length = text.length
        starts.reserveCapacity(max(16, length / 32))
        var i = 0
        while i < length {
            if text.character(at: i) == 0x0A {
                starts.append(i + 1)
            }
            i += 1
        }
        return starts
    }

    public static func updateLineStartOffsets(
        _ lineStarts: [Int],
        editedRange: NSRange,
        replacement: NSString,
        newTextLength: Int
    ) -> [Int] {
        guard !lineStarts.isEmpty else { return [0] }
        let editStart = max(0, editedRange.location)
        let editEnd = editStart + max(0, editedRange.length)
        let repLen = replacement.length
        let delta = repLen - max(0, editedRange.length)

        let firstAffectedLineIdx = oneBasedLine(forUtf16Offset: editStart, lineStarts: lineStarts)
        let firstTrailingLineIdx = oneBasedLine(forUtf16Offset: editEnd, lineStarts: lineStarts)

        var insertedStarts: [Int] = []
        var i = 0
        while i < repLen {
            if replacement.character(at: i) == 0x0A {
                insertedStarts.append(editStart + i + 1)
            }
            i += 1
        }

        if insertedStarts.isEmpty && firstAffectedLineIdx == firstTrailingLineIdx {
            if delta == 0 { return lineStarts }
            var updated = lineStarts
            if firstAffectedLineIdx < updated.count {
                for idx in firstAffectedLineIdx..<updated.count {
                    updated[idx] = min(max(0, updated[idx] + delta), newTextLength)
                }
            }
            return updated
        }

        var updated: [Int] = []
        let trailingCount = max(0, lineStarts.count - firstTrailingLineIdx)
        updated.reserveCapacity(firstAffectedLineIdx + insertedStarts.count + trailingCount)
        if firstAffectedLineIdx > 0 {
            updated.append(contentsOf: lineStarts[0..<min(firstAffectedLineIdx, lineStarts.count)])
        } else {
            updated.append(0)
        }
        updated.append(contentsOf: insertedStarts)
        if firstTrailingLineIdx < lineStarts.count {
            for idx in firstTrailingLineIdx..<lineStarts.count {
                updated.append(min(max(0, lineStarts[idx] + delta), newTextLength))
            }
        }
        return updated
    }

    public static func highlightLineWindow(
        visibleLines: ClosedRange<Int>,
        totalLineCount: Int,
        overscan: Int = highlightViewportOverscanLines
    ) -> ClosedRange<Int> {
        let clampedTotal = max(1, totalLineCount)
        let lo = max(1, visibleLines.lowerBound - max(0, overscan))
        let hi = min(clampedTotal, max(lo, visibleLines.upperBound + max(0, overscan)))
        return lo...hi
    }

    public static func breadcrumbSegments(for path: String) -> [OrbitPathBreadcrumbSegment] {
        var clean = path
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
        while clean.hasPrefix("/") { clean.removeFirst() }
        while clean.hasSuffix("/") { clean.removeLast() }
        let parts = clean.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !parts.isEmpty else { return [] }
        var out: [OrbitPathBreadcrumbSegment] = []
        out.reserveCapacity(parts.count)
        var acc = ""
        for (idx, part) in parts.enumerated() {
            acc = acc.isEmpty ? part : "\(acc)/\(part)"
            out.append(
                OrbitPathBreadcrumbSegment(
                    name: part,
                    fullPath: acc,
                    isDirectory: idx < parts.count - 1
                )
            )
        }
        return out
    }

    public static func parseGoToLineSpec(_ raw: String, maxLine: Int) -> (line: Int, column: Int)? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if s.hasPrefix(":") || s.hasPrefix("L") || s.hasPrefix("l") {
            s.removeFirst()
        }
        let separators = CharacterSet(charactersIn: ":,")
        let parts = s.components(separatedBy: separators).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let firstStr = parts.first, let rawLine = Int(firstStr), rawLine >= 1 else {
            return nil
        }
        let clampedLine = min(max(1, rawLine), max(1, maxLine))
        let col: Int
        if parts.count >= 2, let parsedCol = Int(parts[1]), parsedCol >= 1 {
            col = parsedCol
        } else {
            col = 1
        }
        return (line: clampedLine, column: col)
    }

    public static func countOccurrences(of query: String, in text: String) -> Int {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty, !text.isEmpty else { return 0 }
        let haystack = text.lowercased()
        let lowerNeedle = needle.lowercased()
        var count = 0
        var searchRange = haystack.startIndex..<haystack.endIndex
        while let found = haystack.range(of: lowerNeedle, options: [], range: searchRange) {
            count += 1
            searchRange = found.upperBound..<haystack.endIndex
        }
        return count
    }

    public static func sideQuestionContextSnippet(
        path: String,
        text: String,
        selectionStart: Int,
        selectionLength: Int,
        lineStarts: [Int]
    ) -> String {
        let ns = text as NSString
        let totalLen = ns.length
        let clampedStart = min(max(0, selectionStart), totalLen)
        let clampedLen = min(max(0, selectionLength), max(0, totalLen - clampedStart))
        let lang = OrbitFimProtocol.inferLanguage(forPath: path)

        if clampedLen > 0 {
            let selectedRaw = ns.substring(with: NSRange(location: clampedStart, length: clampedLen))
            let trimmedSel = selectedRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedSel.isEmpty {
                let startLoc = lineAndColumn(utf16Offset: clampedStart, lineStarts: lineStarts, textLength: totalLen)
                let endOffset = max(clampedStart, clampedStart + clampedLen - 1)
                let endLoc = lineAndColumn(utf16Offset: endOffset, lineStarts: lineStarts, textLength: totalLen)
                let lineLabel = startLoc.line == endLoc.line
                    ? "L\(startLoc.line)"
                    : "L\(startLoc.line)-L\(endLoc.line)"
                let capped = selectedRaw.count > 4_000
                    ? String(selectedRaw.prefix(4_000)) + "\n…"
                    : selectedRaw
                return """
                `\(path):\(lineLabel)`
                ```\(lang)
                \(capped)
                ```
                """
            }
        }

        let totalLines = max(1, lineStarts.count)
        let cursorLoc = lineAndColumn(utf16Offset: clampedStart, lineStarts: lineStarts, textLength: totalLen)
        return "`\(path)` (line \(cursorLoc.line) of \(totalLines))"
    }

    public static func oneBasedLine(forUtf16Offset offset: Int, lineStarts: [Int]) -> Int {
        guard !lineStarts.isEmpty else { return 1 }
        var lo = 0
        var hi = lineStarts.count - 1
        while lo <= hi {
            let mid = (lo + hi) >> 1
            if lineStarts[mid] <= offset {
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return max(1, hi + 1)
    }

    public static func detectLineEnding(in rawText: String, serverHint: String?) -> OrbitLineEnding {
        if let hint = serverHint?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            if hint == "crlf" || hint == "\r\n" { return .crlf }
            if hint == "lf" || hint == "\n" { return .lf }
        }
        return rawText.contains("\r\n") ? .crlf : .lf
    }

    public static func normalizeToLF(_ rawText: String) -> String {
        guard rawText.contains("\r") else { return rawText }
        return rawText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    public static func applyLineEnding(_ lfText: String, lineEnding: OrbitLineEnding) -> String {
        switch lineEnding {
        case .lf:
            return lfText
        case .crlf:
            return normalizeToLF(lfText).replacingOccurrences(of: "\n", with: "\r\n")
        }
    }

    public static func nextWordPrefix(of ghostText: String) -> String {
        guard !ghostText.isEmpty else { return "" }
        if ghostText.hasPrefix("\n") { return "\n" }
        var idx = ghostText.startIndex
        while idx < ghostText.endIndex && (ghostText[idx] == " " || ghostText[idx] == "\t") {
            idx = ghostText.index(after: idx)
        }
        if idx < ghostText.endIndex {
            let first = ghostText[idx]
            if first == "\n" {
                return String(ghostText[..<idx])
            }
            let isWordChar: (Character) -> Bool = { ch in
                ch.isLetter || ch.isNumber || ch == "_"
            }
            if isWordChar(first) {
                while idx < ghostText.endIndex && isWordChar(ghostText[idx]) {
                    idx = ghostText.index(after: idx)
                }
            } else {
                idx = ghostText.index(after: idx)
            }
        }
        return String(ghostText[..<idx])
    }

    public static func unwrapInlineAiCodeResponse(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("```") else { return raw }
        let lines = trimmed
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        guard lines.count >= 2, lines.last?.trimmingCharacters(in: .whitespaces) == "```" else {
            return raw
        }
        return lines.dropFirst().dropLast().joined(separator: "\n")
    }

    public static func identifierRange(in text: NSString, around utf16Offset: Int) -> NSRange {
        let len = text.length
        guard len > 0 else { return NSRange(location: 0, length: 0) }
        let pos = min(max(0, utf16Offset), len)

        func isIdent(_ unit: unichar) -> Bool {
            (unit >= 0x30 && unit <= 0x39)
                || (unit >= 0x41 && unit <= 0x5A)
                || (unit >= 0x61 && unit <= 0x7A)
                || unit == 0x5F
                || unit == 0x24
        }

        var start = pos
        while start > 0 && isIdent(text.character(at: start - 1)) {
            start -= 1
        }
        var end = pos
        while end < len && isIdent(text.character(at: end)) {
            end += 1
        }
        return NSRange(location: start, length: max(0, end - start))
    }

    public static func classifyModality(path: String, file: FfiWorkspaceFile?) -> OrbitFileViewerModality {
        let kind = file?.contentKind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let mime = file?.mimeType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let ext = OrbitPathLogic.pathExtension(path).lowercased()

        if kind == "pdf" || mime == "application/pdf" || ext == "pdf" {
            return .pdf
        }
        // Keep SVG editable/inspectable in text/SVG viewer unless server explicitly classifies binary image
        if ext == "svg" && file?.content.isEmpty == false {
            return .code
        }
        if kind == "image" || mime.hasPrefix("image/")
            || ["png", "jpg", "jpeg", "webp", "gif", "svg", "heic", "heif", "bmp", "ico", "tiff", "tif"].contains(ext) {
            return .image
        }
        if kind == "video" || mime.hasPrefix("video/")
            || ["mp4", "mov", "m4v", "webm", "mkv", "avi"].contains(ext) {
            return .video
        }
        if kind == "audio" || mime.hasPrefix("audio/")
            || ["mp3", "wav", "m4a", "aac", "ogg", "flac", "opus"].contains(ext) {
            return .audio
        }
        if kind == "binary" {
            return .binary
        }
        if ext == "md" || ext == "mdx" || ext == "markdown" {
            return .markdown
        }
        if ext == "log" || (file?.content.contains("\u{001B}[") == true) {
            return .ansiLog
        }
        return .code
    }

    public static func extractGitGutterMarkers(
        path: String,
        cwd: String? = nil,
        review: FfiGitReview?,
        allowLocalSymlinkResolution: Bool = false
    ) -> [Int: OrbitGutterGitMarker] {
        guard let review else { return [:] }
        let normalizedTarget = OrbitInspectorTabScopeContext.normalizeWorkspaceRelativePath(
            path,
            cwd: cwd,
            allowLocalSymlinkResolution: allowLocalSymlinkResolution
        )
        let matchTarget = normalizedTarget.isEmpty ? path : normalizedTarget
        guard let diffFile = review.diffFiles.first(where: {
            if $0.path == path || $0.path == matchTarget {
                return true
            }
            return OrbitInspectorTabScopeContext.pathsMatchWorkspaceFile(
                requestedPath: matchTarget,
                candidatePath: $0.path,
                cwd: cwd,
                allowLocalSymlinkResolution: allowLocalSymlinkResolution
            )
        }) else {
            return [:]
        }

        var markers: [Int: OrbitGutterGitMarker] = [:]
        var prevWasRemoved = false
        for line in diffFile.lines {
            switch line.kind {
            case .added:
                if let newLine = line.newLine, newLine > 0 {
                    markers[Int(newLine)] = prevWasRemoved ? .modified : .added
                }
                prevWasRemoved = false
            case .removed:
                prevWasRemoved = true
            case .context, .hunkHeader, .meta:
                prevWasRemoved = false
            }
        }
        return markers
    }

    public static func formatByteCount(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
    }
}
