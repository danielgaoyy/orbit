import AppKit
import Foundation
import SwiftUI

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
    /// Builds deterministic `[`/`]` jump targets across `files`. In Side-by-Side mode, unmounted
    /// files whose rows are not yet present in `rowsByPath` compute their deterministic side-by-side
    /// row anchors directly so navigation never falls back to mismatched unified anchors.
    public static func buildJumpTargets(
        files: [FfiDiffFile],
        isSplitMode: Bool,
        rowsByPath: [String: [OrbitSideBySideDiffRow]] = [:]
    ) -> [OrbitDiffJumpTarget] {
        var targets: [OrbitDiffJumpTarget] = []
        for file in files {
            var foundHunk = false
            let splitRowIdBySourceLine: [Int: Int]? = {
                guard isSplitMode else { return nil }
                let rows = rowsByPath[file.path] ?? OrbitSideBySideDiffBuilder.buildRows(from: file.lines)
                return OrbitSideBySideDiffBuilder.sourceLineToRowIdMap(from: rows)
            }()

            for (idx, line) in file.lines.enumerated() where line.kind == .hunkHeader {
                foundHunk = true
                let anchor: String
                if isSplitMode, let rowId = splitRowIdBySourceLine?[idx] {
                    anchor = OrbitDiffFindLogic.sideBySideRowAnchorId(filePath: file.path, rowId: rowId)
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
