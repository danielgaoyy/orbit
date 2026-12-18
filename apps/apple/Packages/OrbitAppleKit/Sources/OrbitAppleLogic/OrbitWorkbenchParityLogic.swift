import Foundation

// MARK: - Unified Diff Hunk Extraction & Single-Hunk Patch Builder (`apps/desktop/src/lib/git-patch.ts`)

public enum OrbitGitDiffLineKind: String, Codable, Equatable, Hashable, Sendable {
    case context
    case added
    case removed
    case hunkHeader = "hunk_header"
    case meta
}

public struct OrbitGitDiffLine: Codable, Equatable, Hashable, Sendable {
    public let kind: OrbitGitDiffLineKind
    public let oldLine: Int?
    public let newLine: Int?
    public let content: String

    public init(
        kind: OrbitGitDiffLineKind,
        oldLine: Int? = nil,
        newLine: Int? = nil,
        content: String
    ) {
        self.kind = kind
        self.oldLine = oldLine
        self.newLine = newLine
        self.content = content
    }
}

public struct OrbitParsedHunkHeader: Equatable, Hashable, Sendable {
    public let oldStart: Int
    public let oldCount: Int
    public let newStart: Int
    public let newCount: Int
    public let sectionHeading: String

    public init(oldStart: Int, oldCount: Int, newStart: Int, newCount: Int, sectionHeading: String) {
        self.oldStart = oldStart
        self.oldCount = oldCount
        self.newStart = newStart
        self.newCount = newCount
        self.sectionHeading = sectionHeading
    }
}

public struct OrbitDiffHunk: Equatable, Hashable, Sendable {
    public let hunkIndex: Int
    public let headerLineIndex: Int
    public let header: String?
    public let oldStart: Int
    public let oldCount: Int
    public let newStart: Int
    public let newCount: Int
    public let sectionHeading: String?
    public let lines: [OrbitGitDiffLine]
    public let isNewFile: Bool
    public let isDeletedFile: Bool
    public let truncated: Bool

    public init(
        hunkIndex: Int = 0,
        headerLineIndex: Int = 0,
        header: String? = nil,
        oldStart: Int,
        oldCount: Int,
        newStart: Int,
        newCount: Int,
        sectionHeading: String? = nil,
        lines: [OrbitGitDiffLine],
        isNewFile: Bool = false,
        isDeletedFile: Bool = false,
        truncated: Bool = false
    ) {
        self.hunkIndex = hunkIndex
        self.headerLineIndex = headerLineIndex
        self.header = header
        self.oldStart = oldStart
        self.oldCount = oldCount
        self.newStart = newStart
        self.newCount = newCount
        self.sectionHeading = sectionHeading
        self.lines = lines
        self.isNewFile = isNewFile
        self.isDeletedFile = isDeletedFile
        self.truncated = truncated
    }
}

public enum OrbitGitPatchError: Error, LocalizedError, Equatable, Sendable {
    case invalidPath(String)
    case emptyHunk
    case truncatedHunk
    case conflictingFileFlags
    case noChangesInHunk
    case invalidHunkLine(String)

    public var errorDescription: String? {
        switch self {
        case let .invalidPath(reason): return "Invalid patch path: \(reason)"
        case .emptyHunk: return "Cannot build patch from an empty hunk"
        case .truncatedHunk: return "Cannot build patch for a truncated hunk preview"
        case .conflictingFileFlags: return "Invalid hunk: file cannot be both newly added and deleted"
        case .noChangesInHunk: return "Cannot build patch from a hunk with no additions or deletions"
        case let .invalidHunkLine(reason): return "Invalid hunk line: \(reason)"
        }
    }
}

public enum OrbitGitPatch {
    public static let noNewlineMarker = #"\ No newline at end of file"#
    private static let maxRelPathBytes = 4096
    private static let hunkHeaderRegex = try? NSRegularExpression(
        pattern: #"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@(.*)$"#
    )

    public static func parseHunkHeader(_ header: String) -> OrbitParsedHunkHeader? {
        let clean = header.hasSuffix("\r") ? String(header.dropLast()) : header
        guard let regex = hunkHeaderRegex else { return nil }
        let range = NSRange(clean.startIndex..<clean.endIndex, in: clean)
        guard let match = regex.firstMatch(in: clean, options: [], range: range),
              let oldStartRange = Range(match.range(at: 1), in: clean),
              let newStartRange = Range(match.range(at: 3), in: clean),
              let oldStart = Int(clean[oldStartRange]),
              let newStart = Int(clean[newStartRange])
        else {
            return nil
        }

        let oldCount: Int
        if match.range(at: 2).location != NSNotFound,
           let r = Range(match.range(at: 2), in: clean),
           let v = Int(clean[r])
        {
            oldCount = v
        } else {
            oldCount = 1
        }

        let newCount: Int
        if match.range(at: 4).location != NSNotFound,
           let r = Range(match.range(at: 4), in: clean),
           let v = Int(clean[r])
        {
            newCount = v
        } else {
            newCount = 1
        }

        let sectionHeading: String
        if match.range(at: 5).location != NSNotFound,
           let r = Range(match.range(at: 5), in: clean)
        {
            sectionHeading = String(clean[r])
        } else {
            sectionHeading = ""
        }

        guard oldStart >= 0, oldCount >= 0, newStart >= 0, newCount >= 0 else { return nil }
        return OrbitParsedHunkHeader(
            oldStart: oldStart,
            oldCount: oldCount,
            newStart: newStart,
            newCount: newCount,
            sectionHeading: sectionHeading
        )
    }

    private static func hasWindowsDrivePrefix(_ value: String) -> Bool {
        let chars = Array(value)
        guard chars.count >= 2, chars[0].isASCII && chars[0].isLetter, chars[1] == ":" else {
            return false
        }
        return chars.count == 2 || chars[2] == "/"
    }

    /// Strict repository-relative path validation preserving literal spaces in filenames.
    public static func normalizeAndValidatePatchPath(_ filePath: String) throws -> String {
        guard !filePath.isEmpty else {
            throw OrbitGitPatchError.invalidPath("path cannot be empty")
        }
        guard filePath.utf8.count <= maxRelPathBytes else {
            throw OrbitGitPatchError.invalidPath("path exceeds maximum length")
        }
        if filePath.unicodeScalars.contains(where: { $0.value <= 0x1F || $0.value == 0x7F }) {
            throw OrbitGitPatchError.invalidPath("path contains NUL or control characters")
        }
        if filePath.contains("\\") {
            throw OrbitGitPatchError.invalidPath("path must use forward slashes (`/`)")
        }
        if filePath.hasPrefix("\"") || filePath.hasSuffix("\"") {
            throw OrbitGitPatchError.invalidPath("quoted diff paths are not supported")
        }
        if filePath.hasPrefix("-") {
            throw OrbitGitPatchError.invalidPath("path must not start with `-`")
        }
        if filePath.hasPrefix("/")
            || filePath == "~"
            || filePath.hasPrefix("~/")
            || hasWindowsDrivePrefix(filePath)
        {
            throw OrbitGitPatchError.invalidPath("absolute or home-prefixed paths are not allowed")
        }

        var segments: [String] = []
        for segSub in filePath.split(separator: "/", omittingEmptySubsequences: false) {
            let seg = String(segSub)
            if seg.isEmpty || seg == "." { continue }
            if seg == ".." {
                throw OrbitGitPatchError.invalidPath("path traversal (`..`) is not allowed")
            }
            if seg.lowercased() == ".git" {
                throw OrbitGitPatchError.invalidPath("modifying `.git` internals is forbidden")
            }
            segments.append(seg)
        }

        guard !segments.isEmpty else {
            throw OrbitGitPatchError.invalidPath("path must target a file inside the repository")
        }
        let normalized = segments.joined(separator: "/")
        if normalized.hasPrefix("-") {
            throw OrbitGitPatchError.invalidPath("normalized path must not start with `-`")
        }
        if normalized.hasPrefix("\"") || normalized.hasSuffix("\"") {
            throw OrbitGitPatchError.invalidPath("quoted diff paths are not supported")
        }
        return normalized
    }

    private static func isNoNewlineLine(_ line: OrbitGitDiffLine) -> Bool {
        guard line.kind == .context || line.kind == .meta else { return false }
        let clean = line.content.hasSuffix("\r") ? String(line.content.dropLast()) : line.content
        return clean == noNewlineMarker
    }

    private static func sanitizeLineContent(_ raw: String) throws -> String {
        // Strip at most one trailing `\r` via Unicode scalars (never `hasSuffix("\r")` over Character
        // grapheme clusters, which fails to match `\r\n`).
        var scalars = Array(raw.unicodeScalars)
        if scalars.last?.value == 0x0D {
            scalars.removeLast()
        }
        if scalars.contains(where: { $0.value == 0x00 || $0.value == 0x0A || $0.value == 0x0D }) {
            throw OrbitGitPatchError.invalidHunkLine("embedded newline or NUL character is not allowed")
        }
        return String(String.UnicodeScalarView(scalars))
    }

    public static func extractFileHunks(lines: [OrbitGitDiffLine]) -> [OrbitDiffHunk] {
        var hunks: [OrbitDiffHunk] = []
        var isNewFile = false
        var isDeletedFile = false
        var seenFirstHunk = false

        struct ActiveHunk {
            let hunkIndex: Int
            let headerLineIndex: Int
            let header: String
            let parsed: OrbitParsedHunkHeader
            var lines: [OrbitGitDiffLine]
            var bodyOldCount: Int
            var bodyNewCount: Int
        }
        var active: ActiveHunk?

        func flushActive() {
            guard let cur = active else { return }
            let truncated = cur.bodyOldCount != cur.parsed.oldCount || cur.bodyNewCount != cur.parsed.newCount
            hunks.append(
                OrbitDiffHunk(
                    hunkIndex: cur.hunkIndex,
                    headerLineIndex: cur.headerLineIndex,
                    header: cur.header,
                    oldStart: cur.parsed.oldStart,
                    oldCount: cur.parsed.oldCount,
                    newStart: cur.parsed.newStart,
                    newCount: cur.parsed.newCount,
                    sectionHeading: cur.parsed.sectionHeading.isEmpty ? nil : cur.parsed.sectionHeading,
                    lines: cur.lines,
                    isNewFile: isNewFile,
                    isDeletedFile: isDeletedFile,
                    truncated: truncated
                )
            )
            active = nil
        }

        for (idx, line) in lines.enumerated() {
            if !seenFirstHunk && line.kind != .hunkHeader {
                if line.kind == .meta {
                    if line.content == "--- /dev/null" || line.content.hasPrefix("new file mode ") {
                        isNewFile = true
                    } else if line.content.hasPrefix("deleted file mode ") {
                        isDeletedFile = true
                    }
                } else if line.kind == .added && line.content == "++ /dev/null" {
                    isDeletedFile = true
                }
                continue
            }

            if line.kind == .hunkHeader {
                seenFirstHunk = true
                flushActive()
                guard let parsed = parseHunkHeader(line.content) else { continue }
                active = ActiveHunk(
                    hunkIndex: hunks.count,
                    headerLineIndex: idx,
                    header: line.content,
                    parsed: parsed,
                    lines: [],
                    bodyOldCount: 0,
                    bodyNewCount: 0
                )
                continue
            }

            guard var cur = active else { continue }
            if isNoNewlineLine(line) {
                cur.lines.append(line)
                active = cur
                continue
            }
            if line.kind == .meta {
                continue
            }

            cur.lines.append(line)
            switch line.kind {
            case .context:
                cur.bodyOldCount += 1
                cur.bodyNewCount += 1
            case .removed:
                cur.bodyOldCount += 1
            case .added:
                cur.bodyNewCount += 1
            case .hunkHeader, .meta:
                break
            }
            active = cur
        }

        flushActive()
        return hunks
    }

    public static func buildSingleHunkPatch(filePath: String, hunk: OrbitDiffHunk) throws -> String {
        let normalizedPath = try normalizeAndValidatePatchPath(filePath)
        if hunk.truncated { throw OrbitGitPatchError.truncatedHunk }
        if hunk.isNewFile && hunk.isDeletedFile { throw OrbitGitPatchError.conflictingFileFlags }
        if hunk.lines.isEmpty { throw OrbitGitPatchError.emptyHunk }

        let parsedHeader = hunk.header.flatMap { parseHunkHeader($0) }
        var bodyLines: [String] = []
        var computedOldCount = 0
        var computedNewCount = 0
        var changeCount = 0
        var hasBodyLine = false
        var firstOldLine: Int?
        var firstNewLine: Int?

        for line in hunk.lines {
            if isNoNewlineLine(line) {
                if hasBodyLine { bodyLines.append(noNewlineMarker) }
                continue
            }
            if line.kind == .meta || line.kind == .hunkHeader { continue }

            let content = try sanitizeLineContent(line.content)
            switch line.kind {
            case .context:
                if firstOldLine == nil, let o = line.oldLine, o >= 0 { firstOldLine = o }
                if firstNewLine == nil, let n = line.newLine, n >= 0 { firstNewLine = n }
                bodyLines.append(" \(content)")
                computedOldCount += 1
                computedNewCount += 1
                hasBodyLine = true
            case .removed:
                if firstOldLine == nil, let o = line.oldLine, o >= 0 { firstOldLine = o }
                bodyLines.append("-\(content)")
                computedOldCount += 1
                changeCount += 1
                hasBodyLine = true
            case .added:
                if firstNewLine == nil, let n = line.newLine, n >= 0 { firstNewLine = n }
                bodyLines.append("+\(content)")
                computedNewCount += 1
                changeCount += 1
                hasBodyLine = true
            case .hunkHeader, .meta:
                break
            }
        }

        if computedOldCount == 0 && computedNewCount == 0 {
            throw OrbitGitPatchError.emptyHunk
        }
        if changeCount == 0 {
            throw OrbitGitPatchError.noChangesInHunk
        }

        let resolvedOldStart = hunk.oldStart >= 0
            ? hunk.oldStart
            : (parsedHeader?.oldStart ?? firstOldLine ?? (computedOldCount == 0 ? 0 : 1))
        let resolvedNewStart = hunk.newStart >= 0
            ? hunk.newStart
            : (parsedHeader?.newStart ?? firstNewLine ?? (computedNewCount == 0 ? 0 : 1))

        let oldStart = (hunk.isNewFile && computedOldCount == 0) ? 0 : resolvedOldStart
        let newStart = (hunk.isDeletedFile && computedNewCount == 0) ? 0 : resolvedNewStart

        let rawHeading = hunk.sectionHeading ?? parsedHeader?.sectionHeading ?? ""
        var cleanHeading = rawHeading
            .replacingOccurrences(of: "\0", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
        while cleanHeading.last?.isWhitespace == true {
            cleanHeading.removeLast()
        }
        let headingSuffix: String
        if cleanHeading.isEmpty {
            headingSuffix = ""
        } else if cleanHeading.hasPrefix(" ") {
            headingSuffix = cleanHeading
        } else {
            headingSuffix = " \(cleanHeading)"
        }

        let diffGitHeader = "diff --git a/\(normalizedPath) b/\(normalizedPath)"
        let minusHeader = hunk.isNewFile ? "--- /dev/null" : "--- a/\(normalizedPath)"
        let plusHeader = hunk.isDeletedFile ? "+++ /dev/null" : "+++ b/\(normalizedPath)"
        let hunkHeader = "@@ -\(oldStart),\(computedOldCount) +\(newStart),\(computedNewCount) @@\(headingSuffix)"
        return "\(diffGitHeader)\n\(minusHeader)\n\(plusHeader)\n\(hunkHeader)\n\(bodyLines.joined(separator: "\n"))\n"
    }
}

// MARK: - Branch Picker Logic (`apps/desktop/src/lib/branch-picker.ts`)

public struct OrbitGitBranchRecord: Equatable, Hashable, Sendable {
    public let name: String
    public let isCurrent: Bool
    public let upstream: String?
    public let worktreePath: String?

    public init(
        name: String,
        isCurrent: Bool = false,
        upstream: String? = nil,
        worktreePath: String? = nil
    ) {
        self.name = name
        self.isCurrent = isCurrent
        self.upstream = upstream
        self.worktreePath = worktreePath
    }
}

public enum OrbitBranchValidationReason: String, Codable, Equatable, Hashable, Sendable {
    case empty
    case whitespace
    case invalidSyntax = "invalid_syntax"
}

public struct OrbitBranchDraftValidation: Equatable, Hashable, Sendable {
    public let valid: Bool
    public let normalized: String
    public let reason: OrbitBranchValidationReason?

    public init(valid: Bool, normalized: String, reason: OrbitBranchValidationReason? = nil) {
        self.valid = valid
        self.normalized = normalized
        self.reason = reason
    }
}

public struct OrbitCreateBranchEligibility: Equatable, Hashable, Sendable {
    public let canCreate: Bool
    public let normalizedName: String
    public let exactMatchExists: Bool
    public let invalidReason: OrbitBranchValidationReason?

    public init(
        canCreate: Bool,
        normalizedName: String,
        exactMatchExists: Bool,
        invalidReason: OrbitBranchValidationReason? = nil
    ) {
        self.canCreate = canCreate
        self.normalizedName = normalizedName
        self.exactMatchExists = exactMatchExists
        self.invalidReason = invalidReason
    }
}

public enum OrbitBranchPickerLogic {
    private static let maxBranchNameBytes = 256
    private static let forbiddenChars = CharacterSet(charactersIn: ":~^?*[]\\")

    public static func validateLocalBranchDraft(_ raw: String) -> OrbitBranchDraftValidation {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.isEmpty {
            return OrbitBranchDraftValidation(valid: false, normalized: "", reason: .empty)
        }
        let hasSpaceOrControl = normalized.unicodeScalars.contains { scalar in
            CharacterSet.whitespacesAndNewlines.contains(scalar)
                || scalar.value < 0x20
                || scalar.value == 0x7F
        }
        if hasSpaceOrControl {
            return OrbitBranchDraftValidation(valid: false, normalized: normalized, reason: .whitespace)
        }
        if normalized.utf8.count > maxBranchNameBytes {
            return OrbitBranchDraftValidation(valid: false, normalized: normalized, reason: .invalidSyntax)
        }
        if normalized == "@"
            || normalized.hasPrefix("-")
            || normalized.hasPrefix("+")
            || normalized.hasPrefix(":")
            || normalized.hasPrefix("/")
            || normalized.hasSuffix("/")
            || normalized.hasSuffix(".")
            || normalized.contains("..")
            || normalized.contains("//")
            || normalized.contains("@{")
            || normalized.unicodeScalars.contains(where: { forbiddenChars.contains($0) })
        {
            return OrbitBranchDraftValidation(valid: false, normalized: normalized, reason: .invalidSyntax)
        }

        for segSub in normalized.split(separator: "/", omittingEmptySubsequences: false) {
            let segment = String(segSub)
            if segment.isEmpty
                || segment == "."
                || segment == ".."
                || segment.hasPrefix(".")
                || segment.hasSuffix(".lock")
            {
                return OrbitBranchDraftValidation(valid: false, normalized: normalized, reason: .invalidSyntax)
            }
        }

        return OrbitBranchDraftValidation(valid: true, normalized: normalized)
    }

    public static func filterAndOrderBranches(
        _ branches: [OrbitGitBranchRecord],
        query: String
    ) -> [OrbitGitBranchRecord] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if needle.isEmpty {
            return branches.enumerated().sorted { lhs, rhs in
                if lhs.element.isCurrent != rhs.element.isCurrent {
                    return lhs.element.isCurrent
                }
                return lhs.offset < rhs.offset
            }.map(\.element)
        }

        var scored: [(branch: OrbitGitBranchRecord, tier: Int, idx: Int)] = []
        for (idx, branch) in branches.enumerated() {
            let lower = branch.name.lowercased()
            guard lower.contains(needle) else { continue }
            let tier = lower == needle ? 0 : (lower.hasPrefix(needle) ? 1 : 2)
            scored.append((branch, tier, idx))
        }
        scored.sort { lhs, rhs in
            if lhs.tier != rhs.tier { return lhs.tier < rhs.tier }
            return lhs.idx < rhs.idx
        }
        return scored.map(\.branch)
    }

    public static func canOfferCreateBranch(
        query: String,
        branches: [OrbitGitBranchRecord]
    ) -> OrbitCreateBranchEligibility {
        let validation = validateLocalBranchDraft(query)
        let exactMatchExists = !validation.normalized.isEmpty
            && branches.contains(where: { $0.name == validation.normalized })
        let invalidReason: OrbitBranchValidationReason?
        if !validation.valid, let reason = validation.reason, reason != .empty {
            invalidReason = reason
        } else {
            invalidReason = nil
        }
        return OrbitCreateBranchEligibility(
            canCreate: validation.valid && !exactMatchExists,
            normalizedName: validation.normalized,
            exactMatchExists: exactMatchExists,
            invalidReason: invalidReason
        )
    }

    public static func formatWorktreeShortPath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let segments = trimmed.split(whereSeparator: { $0 == "/" || $0 == "\\" }).map(String.init)
        if segments.count <= 2 {
            return trimmed
        }
        return "…/\(segments.suffix(2).joined(separator: "/"))"
    }
}

// MARK: - PR Patrol Report Model (`apps/desktop/src/lib/pr-patrol.ts`)

public enum OrbitPatrolSeverity: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case p0 = "P0"
    case p1 = "P1"
    case p2 = "P2"

    public var sortRank: Int {
        switch self {
        case .p0: return 0
        case .p1: return 1
        case .p2: return 2
        }
    }
}

public enum OrbitPatrolCategory: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case security
    case correctness
    case concurrency
    case performance
    case maintainability

    public var displayLabel: String {
        switch self {
        case .security: return "Security"
        case .correctness: return "Correctness"
        case .concurrency: return "Concurrency"
        case .performance: return "Performance"
        case .maintainability: return "Maintainability"
        }
    }
}

public enum OrbitPatrolVerdict: String, Codable, Equatable, Hashable, Sendable {
    case clean
    case needsReview = "needs_review"
    case blocked
}

public struct OrbitPatrolFinding: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let severity: OrbitPatrolSeverity
    public let category: OrbitPatrolCategory
    public let filePath: String
    public let startLine: Int
    public let endLine: Int
    public let title: String
    public let summary: String
    public let evidence: String
    public let suggestedFix: String

    enum CodingKeys: String, CodingKey {
        case id
        case severity
        case category
        case filePath = "file_path"
        case startLine = "start_line"
        case endLine = "end_line"
        case title
        case summary
        case evidence
        case suggestedFix = "suggested_fix"
    }

    public init(
        id: String,
        severity: OrbitPatrolSeverity,
        category: OrbitPatrolCategory,
        filePath: String,
        startLine: Int,
        endLine: Int,
        title: String,
        summary: String,
        evidence: String = "",
        suggestedFix: String = ""
    ) {
        self.id = id
        self.severity = severity
        self.category = category
        self.filePath = filePath
        self.startLine = startLine
        self.endLine = endLine
        self.title = title
        self.summary = summary
        self.evidence = evidence
        self.suggestedFix = suggestedFix
    }
}

public struct OrbitPatrolReport: Codable, Equatable, Hashable, Sendable {
    public let reportId: String?
    public let baseRef: String
    public let headRef: String
    public let prNumber: Int?
    public let durationMs: Int64
    public let findings: [OrbitPatrolFinding]
    public let summary: String?

    enum CodingKeys: String, CodingKey {
        case reportId = "report_id"
        case baseRef = "base_ref"
        case headRef = "head_ref"
        case prNumber = "pr_number"
        case durationMs = "duration_ms"
        case findings
        case summary
    }

    public init(
        reportId: String? = nil,
        baseRef: String,
        headRef: String,
        prNumber: Int? = nil,
        durationMs: Int64 = 0,
        findings: [OrbitPatrolFinding],
        summary: String? = nil
    ) {
        self.reportId = reportId
        self.baseRef = baseRef
        self.headRef = headRef
        self.prNumber = prNumber
        self.durationMs = durationMs
        self.findings = findings
        self.summary = summary
    }
}

public struct OrbitPatrolSeverityCounts: Equatable, Hashable, Sendable {
    public let p0: Int
    public let p1: Int
    public let p2: Int
    public let actionable: Int
    public let total: Int

    public init(p0: Int, p1: Int, p2: Int) {
        self.p0 = p0
        self.p1 = p1
        self.p2 = p2
        self.actionable = p0 + p1
        self.total = p0 + p1 + p2
    }
}

public enum OrbitPatrolReportModel {
    public static func computeVerdict(_ report: OrbitPatrolReport) -> OrbitPatrolVerdict {
        if report.findings.contains(where: { $0.severity == .p0 }) {
            return .blocked
        }
        return report.findings.isEmpty ? .clean : .needsReview
    }

    public static func countBySeverity(_ findings: [OrbitPatrolFinding]) -> OrbitPatrolSeverityCounts {
        var p0 = 0
        var p1 = 0
        var p2 = 0
        for f in findings {
            switch f.severity {
            case .p0: p0 += 1
            case .p1: p1 += 1
            case .p2: p2 += 1
            }
        }
        return OrbitPatrolSeverityCounts(p0: p0, p1: p1, p2: p2)
    }

    public static func sortFindings(_ findings: [OrbitPatrolFinding]) -> [OrbitPatrolFinding] {
        findings.sorted { a, b in
            if a.severity.sortRank != b.severity.sortRank {
                return a.severity.sortRank < b.severity.sortRank
            }
            let pathCmp = a.filePath.localizedCompare(b.filePath)
            if pathCmp != .orderedSame { return pathCmp == .orderedAscending }
            if a.startLine != b.startLine { return a.startLine < b.startLine }
            if a.endLine != b.endLine { return a.endLine < b.endLine }
            return a.title.localizedCompare(b.title) == .orderedAscending
        }
    }

    public static func filterFindings(
        _ findings: [OrbitPatrolFinding],
        severities: Set<OrbitPatrolSeverity>? = nil,
        categories: Set<OrbitPatrolCategory>? = nil,
        query: String = ""
    ) -> [OrbitPatrolFinding] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = findings.filter { f in
            if let severities, !severities.isEmpty, !severities.contains(f.severity) {
                return false
            }
            if let categories, !categories.isEmpty, !categories.contains(f.category) {
                return false
            }
            if !needle.isEmpty {
                let hay = "\(f.title) \(f.summary) \(f.filePath) \(f.category.rawValue)".lowercased()
                if !hay.contains(needle) { return false }
            }
            return true
        }
        return sortFindings(filtered)
    }

    public static func formatDuration(_ durationMs: Int64) -> String {
        let safe = max(0, durationMs)
        if safe < 1_000 { return "\(safe)ms" }
        let secs = Double(safe) / 1_000.0
        if secs < 60.0 {
            return String(format: "%.1fs", secs)
        }
        let totalRoundedSecs = Int(secs.rounded())
        let mins = totalRoundedSecs / 60
        let remSecs = totalRoundedSecs % 60
        return "\(mins)m \(remSecs)s"
    }

    public static func formatLineRange(startLine: Int, endLine: Int) -> String {
        let s = max(1, startLine)
        let e = max(s, endLine)
        return s == e ? "L\(s)" : "L\(s)-L\(e)"
    }

    public static func formatLocation(_ finding: OrbitPatrolFinding) -> String {
        let s = max(1, finding.startLine)
        let e = max(s, finding.endLine)
        return s == e ? "\(finding.filePath):\(s)" : "\(finding.filePath):\(s)-\(e)"
    }

    public static func formatPatrolFixPrompt(finding: OrbitPatrolFinding) -> String {
        let loc = "\(finding.filePath):\(formatLineRange(startLine: finding.startLine, endLine: finding.endLine))"
        var lines: [String] = [
            "Please fix this Orbit Patrol [\(finding.severity.rawValue) · \(finding.category.displayLabel)] finding at `\(loc)`:",
            "",
            "**\(finding.title)**",
            finding.summary.trimmingCharacters(in: .whitespacesAndNewlines),
        ]

        let evidence = finding.evidence.trimmingCharacters(in: .whitespacesAndNewlines)
        if !evidence.isEmpty {
            lines.append(contentsOf: ["", "Evidence (`\(loc)`):", "```", evidence, "```"])
        }
        let fix = finding.suggestedFix.trimmingCharacters(in: .whitespacesAndNewlines)
        if !fix.isEmpty {
            lines.append(contentsOf: ["", "Suggested fix: \(fix)"])
        }
        lines.append(contentsOf: [
            "",
            "Apply a minimal, clean fix directly at this location, preserve existing behavior outside the issue, and verify with relevant checks/tests.",
        ])
        return lines.joined(separator: "\n")
    }

    public static func formatPatrolFixPrompt(
        findings: [OrbitPatrolFinding],
        report: OrbitPatrolReport? = nil
    ) -> String {
        let sorted = sortFindings(findings)
        guard !sorted.isEmpty else { return "" }
        if sorted.count == 1, let only = sorted.first {
            return formatPatrolFixPrompt(finding: only)
        }

        let refSuffix: String
        if let report {
            if let pr = report.prNumber {
                refSuffix = " on PR #\(pr)"
            } else {
                refSuffix = " (\(report.baseRef.prefix(8))..\(report.headRef.prefix(8)))"
            }
        } else {
            refSuffix = ""
        }

        var lines: [String] = [
            "Please fix the following \(sorted.count) Orbit Patrol findings\(refSuffix) in priority order:",
            "",
        ]
        for f in sorted {
            let loc = "\(f.filePath):\(formatLineRange(startLine: f.startLine, endLine: f.endLine))"
            lines.append("- **[\(f.severity.rawValue) · \(f.category.displayLabel)] `\(loc)` — \(f.title)**")
            let sum = f.summary.trimmingCharacters(in: .whitespacesAndNewlines)
            if !sum.isEmpty { lines.append("  - Rationale: \(sum)") }
            let fix = f.suggestedFix.trimmingCharacters(in: .whitespacesAndNewlines)
            if !fix.isEmpty { lines.append("  - Suggested fix: \(fix)") }
        }
        lines.append(contentsOf: [
            "",
            "Apply minimal, well-scoped fixes for each item above and run the relevant checks/tests to confirm everything passes.",
        ])
        return lines.joined(separator: "\n")
    }
}

// MARK: - Git Collaboration Prompts (`apps/desktop/src/lib/git-collab.ts` + `git-patch.ts`)

public enum OrbitDiffSide: String, Codable, Equatable, Hashable, Sendable {
    case old
    case new
}

public struct OrbitReviewCommentDraft: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let path: String
    public let side: OrbitDiffSide
    public let lineNumber: Int?
    public let startLine: Int?
    public let endLine: Int?
    public let code: String
    public let comment: String

    public init(
        id: String,
        path: String,
        side: OrbitDiffSide,
        lineNumber: Int? = nil,
        startLine: Int? = nil,
        endLine: Int? = nil,
        code: String = "",
        comment: String
    ) {
        self.id = id
        self.path = path
        self.side = side
        self.lineNumber = lineNumber
        self.startLine = startLine
        self.endLine = endLine
        self.code = code
        self.comment = comment
    }
}

public enum OrbitPrCheckState: String, Codable, Equatable, Hashable, Sendable {
    case passing
    case failing
    case pending
    case skipped
}

public struct OrbitPrCheckItem: Codable, Equatable, Hashable, Sendable {
    public let name: String
    public let state: OrbitPrCheckState
    public let workflow: String?
    public let rawConclusion: String?
    public let detailsUrl: String?

    public init(
        name: String,
        state: OrbitPrCheckState,
        workflow: String? = nil,
        rawConclusion: String? = nil,
        detailsUrl: String? = nil
    ) {
        self.name = name
        self.state = state
        self.workflow = workflow
        self.rawConclusion = rawConclusion
        self.detailsUrl = detailsUrl
    }
}

public enum OrbitPrReviewCommentKind: String, Codable, Equatable, Hashable, Sendable {
    case reviewThread = "review_thread"
    case reviewSummary = "review_summary"
    case issueComment = "issue_comment"
}

public struct OrbitPrReviewCommentItem: Codable, Equatable, Hashable, Sendable {
    public let author: String
    public let kind: OrbitPrReviewCommentKind
    public let body: String
    public let path: String?
    public let startLine: Int?
    public let line: Int?
    public let isResolved: Bool
    public let isOutdated: Bool

    public init(
        author: String,
        kind: OrbitPrReviewCommentKind = .reviewThread,
        body: String,
        path: String? = nil,
        startLine: Int? = nil,
        line: Int? = nil,
        isResolved: Bool = false,
        isOutdated: Bool = false
    ) {
        self.author = author
        self.kind = kind
        self.body = body
        self.path = path
        self.startLine = startLine
        self.line = line
        self.isResolved = isResolved
        self.isOutdated = isOutdated
    }
}

public struct OrbitPrStatusSummary: Codable, Equatable, Hashable, Sendable {
    public let number: Int?
    public let title: String?
    public let url: String?
    public let headRef: String?
    public let baseRef: String?
    public let checks: [OrbitPrCheckItem]
    public let reviewComments: [OrbitPrReviewCommentItem]

    public init(
        number: Int? = nil,
        title: String? = nil,
        url: String? = nil,
        headRef: String? = nil,
        baseRef: String? = nil,
        checks: [OrbitPrCheckItem] = [],
        reviewComments: [OrbitPrReviewCommentItem] = []
    ) {
        self.number = number
        self.title = title
        self.url = url
        self.headRef = headRef
        self.baseRef = baseRef
        self.checks = checks
        self.reviewComments = reviewComments
    }
}

public enum OrbitGitCollabLogic {
    public static func deriveDefaultPrTitle(
        branch: String?,
        lastCommitSummary: String? = nil
    ) -> String {
        if let summary = lastCommitSummary?.trimmingCharacters(in: .whitespacesAndNewlines),
           !summary.isEmpty
        {
            let firstLine = summary
                .replacingOccurrences(of: "\r\n", with: "\n")
                .split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
                .first
                .map(String.init) ?? summary
            return firstLine.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let rawBranch = branch?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawBranch.isEmpty
        else {
            return ""
        }
        let lower = rawBranch.lowercased()
        if lower == "main" || lower == "master" || lower == "head" || lower == "develop" {
            return ""
        }
        let leaf: String
        if let slashIdx = rawBranch.lastIndex(of: "/") {
            leaf = String(rawBranch[rawBranch.index(after: slashIdx)...])
        } else {
            leaf = rawBranch
        }
        let cleaned = leaf
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        guard let first = cleaned.first else { return "" }
        return String(first).uppercased() + cleaned.dropFirst()
    }

    public static func formatPathLineRange(
        path: String,
        startLine: Int?,
        endLine: Int?,
        side: OrbitDiffSide? = nil
    ) -> String {
        let s = startLine ?? endLine
        let e = endLine ?? startLine
        guard let loRaw = s, let hiRaw = e else {
            if let side { return "\(path) (\(side.rawValue))" }
            return path
        }
        let lo = min(loRaw, hiRaw)
        let hi = max(loRaw, hiRaw)
        let tag = lo == hi ? "L\(lo)" : "L\(lo)-L\(hi)"
        return "\(path):\(tag)"
    }

    public static func formatReviewCommentsPrompt(_ comments: [OrbitReviewCommentDraft]) -> String {
        guard !comments.isEmpty else { return "" }
        var pathOrder: [String] = []
        var grouped: [String: [OrbitReviewCommentDraft]] = [:]
        for c in comments {
            if grouped[c.path] == nil { pathOrder.append(c.path) }
            grouped[c.path, default: []].append(c)
        }

        let noun = comments.count == 1 ? "comment" : "comments"
        var sections: [String] = [
            "Please address the following \(comments.count) code review \(noun):",
        ]

        for path in pathOrder {
            guard let list = grouped[path] else { continue }
            sections.append("\n### `\(path)`")
            for item in list {
                let s = item.startLine ?? item.lineNumber
                let e = item.endLine ?? item.lineNumber ?? s
                let loc = formatPathLineRange(path: path, startLine: s, endLine: e, side: item.side)
                let snippetLines = item.code
                    .replacingOccurrences(of: "\r\n", with: "\n")
                    .split(separator: "\n", omittingEmptySubsequences: false)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .prefix(3)
                let snippet = String(snippetLines.joined(separator: " / ").prefix(140))
                if !snippet.isEmpty {
                    sections.append("- **`\(loc)`** (`\(snippet)`):\n  \(item.comment)")
                } else {
                    sections.append("- **`\(loc)`**:\n  \(item.comment)")
                }
            }
        }
        return sections.joined(separator: "\n")
    }

    public static func formatFixFailingCiPrompt(_ pr: OrbitPrStatusSummary) -> String {
        let failing = pr.checks.filter { $0.state == .failing }
        let noun = failing.count == 1 ? "check" : "checks"
        let header: String
        if let number = pr.number {
            let titlePart = (pr.title?.isEmpty == false) ? " (\(pr.title ?? ""))" : ""
            header = "Please investigate and fix the \(failing.count) failing CI \(noun) on PR #\(number)\(titlePart):"
        } else {
            header = "Please investigate and fix the \(failing.count) failing CI \(noun) on the current branch:"
        }

        var lines: [String] = [header]
        if let head = pr.headRef, !head.isEmpty {
            let basePart = (pr.baseRef?.isEmpty == false) ? " → `\(pr.baseRef ?? "")`" : ""
            lines.append("- Branch: `\(head)`\(basePart)")
        }
        if let url = pr.url, !url.isEmpty {
            lines.append("- PR: \(url)")
        }
        lines.append("")
        for check in failing {
            let workflowPart = (check.workflow?.isEmpty == false) ? " (\(check.workflow ?? ""))" : ""
            let conclusionPart = (check.rawConclusion?.isEmpty == false) ? " — \(check.rawConclusion ?? "")" : ""
            let urlPart = (check.detailsUrl?.isEmpty == false) ? " — \(check.detailsUrl ?? "")" : ""
            lines.append("- **\(check.name)**\(workflowPart)\(conclusionPart)\(urlPart)")
        }
        lines.append("\nReproduce each failing check locally, apply a minimal clean fix, and re-run the failing checks to verify they pass.")
        return lines.joined(separator: "\n")
    }

    public static func getUnresolvedPrComments(_ pr: OrbitPrStatusSummary) -> [OrbitPrReviewCommentItem] {
        pr.reviewComments.filter { c in
            !c.isResolved
                && (c.kind == .reviewThread || c.kind == .reviewSummary)
                && !c.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    public static func formatFixReviewCommentsPrompt(_ pr: OrbitPrStatusSummary) -> String {
        let unresolved = getUnresolvedPrComments(pr)
        let noun = unresolved.count == 1 ? "comment" : "comments"
        let header: String
        if let number = pr.number {
            let titlePart = (pr.title?.isEmpty == false) ? " (\(pr.title ?? ""))" : ""
            header = "Please address the \(unresolved.count) unresolved review \(noun) on PR #\(number)\(titlePart):"
        } else {
            header = "Please address the \(unresolved.count) unresolved PR review \(noun):"
        }

        var lines: [String] = [header]
        if let url = pr.url, !url.isEmpty {
            lines.append("- PR: \(url)")
        }
        lines.append("")

        for item in unresolved {
            let loc: String
            if let path = item.path, !path.isEmpty {
                loc = formatPathLineRange(path: path, startLine: item.startLine ?? item.line, endLine: item.line)
            } else {
                loc = "General review"
            }
            let outdatedTag = item.isOutdated ? " (outdated)" : ""
            let body = item.body
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\n", with: "\n  ")
            lines.append("- **`\(loc)`** by @\(item.author)\(outdatedTag):\n  \(body)")
        }

        lines.append("\nMake the necessary code changes, add or update tests where appropriate, and summarize how each review comment was addressed.")
        return lines.joined(separator: "\n")
    }
}

// MARK: - File Tree Builder + Semantic SF Symbols (`semantic-file-icon.ts`, `files-explorer-tab.tsx`)

public enum OrbitSemanticFileIconKind: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case lock
    case config
    case terminal
    case text
    case json
    case video
    case audio
    case image
    case database
    case code
    case generic

    public var sfSymbolName: String {
        switch self {
        case .lock: return "lock.doc"
        case .config: return "gearshape.2"
        case .terminal: return "apple.terminal"
        case .text: return "doc.text"
        case .json: return "curlybraces"
        case .video: return "film"
        case .audio: return "music.note"
        case .image: return "photo"
        case .database: return "cylinder.split.1x2"
        case .code: return "chevron.left.forwardslash.chevron.right"
        case .generic: return "doc"
        }
    }
}

public struct OrbitFileTreeNode: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { path }
    public let name: String
    public let path: String
    public let isDirectory: Bool
    public let gitStatus: String?
    public let hasDirtyDescendants: Bool
    public let children: [OrbitFileTreeNode]

    public init(
        name: String,
        path: String,
        isDirectory: Bool,
        gitStatus: String? = nil,
        hasDirtyDescendants: Bool = false,
        children: [OrbitFileTreeNode] = []
    ) {
        self.name = name
        self.path = path
        self.isDirectory = isDirectory
        self.gitStatus = gitStatus
        self.hasDirtyDescendants = hasDirtyDescendants
        self.children = children
    }
}

public enum OrbitFileTreeModel {
    private static let lockfileNames: Set<String> = [
        "cargo.lock", "package-lock.json", "pnpm-lock.yaml", "yarn.lock",
        "bun.lock", "bun.lockb", "flake.lock", "poetry.lock", "uv.lock",
    ]

    private static let codeExtensions: Set<String> = [
        "rs", "ts", "tsx", "js", "jsx", "mjs", "cjs", "py", "go", "swift",
        "kt", "kts", "java", "c", "h", "cc", "cpp", "hpp", "cs", "rb",
        "php", "lua", "zig", "nix", "proto", "graphql", "gql", "css",
        "scss", "less", "html", "vue", "svelte", "astro",
    ]

    public static func semanticIconKind(forFilename basename: String) -> OrbitSemanticFileIconKind {
        let lower = basename.lowercased()
        if lockfileNames.contains(lower) || lower.hasSuffix(".lock") {
            return .lock
        }
        if lower == "dockerfile"
            || lower.hasPrefix("dockerfile.")
            || lower.hasPrefix(".env")
            || lower.contains(".config.")
        {
            return .config
        }
        if lower == "makefile" || lower == "justfile" {
            return .terminal
        }
        if lower == "license" || lower.hasPrefix("readme") || lower.hasPrefix("changelog") {
            return .text
        }

        let ext: String
        if let dotIdx = lower.lastIndex(of: ".") {
            ext = String(lower[lower.index(after: dotIdx)...])
        } else {
            ext = ""
        }

        switch ext {
        case "json", "jsonc", "jsonl":
            return .json
        case "toml", "yaml", "yml", "ini", "conf", "plist":
            return .config
        case "sh", "zsh", "bash", "fish", "ps1":
            return .terminal
        case "md", "mdx", "txt", "rst", "adoc", "pdf":
            return .text
        case "mp4", "mov", "m4v", "webm", "mkv":
            return .video
        case "mp3", "wav", "m4a", "aac", "ogg", "flac", "opus", "weba":
            return .audio
        case "png", "jpg", "jpeg", "webp", "gif", "svg", "ico", "icns", "bmp":
            return .image
        case "sql", "sqlite", "db", "prisma":
            return .database
        default:
            return codeExtensions.contains(ext) ? .code : .generic
        }
    }

    public static func sfSymbolName(forFilename basename: String) -> String {
        semanticIconKind(forFilename: basename).sfSymbolName
    }

    public static func dirtyAncestorDirectories(forModifiedPaths paths: [String]) -> Set<String> {
        var dirs = Set<String>()
        for raw in paths {
            let parts = raw
                .replacingOccurrences(of: "\\", with: "/")
                .split(separator: "/", omittingEmptySubsequences: true)
            guard parts.count > 1 else { continue }
            var acc = ""
            for i in 0..<(parts.count - 1) {
                acc = acc.isEmpty ? String(parts[i]) : "\(acc)/\(parts[i])"
                dirs.insert(acc)
            }
        }
        return dirs
    }

    private final class MutableNode {
        let name: String
        let path: String
        let isDirectory: Bool
        var children: [MutableNode] = []

        init(name: String, path: String, isDirectory: Bool) {
            self.name = name
            self.path = path
            self.isDirectory = isDirectory
        }
    }

    public static func buildFileTree(
        paths: [String],
        emptyDirs: [String] = [],
        gitStatusByPath: [String: String] = [:]
    ) -> [OrbitFileTreeNode] {
        let root = MutableNode(name: "", path: "", isDirectory: true)
        var dirIndex: [String: MutableNode] = ["": root]

        var normalizedGitStatus: [String: String] = [:]
        for (k, v) in gitStatusByPath {
            var cleanKey = k.replacingOccurrences(of: "\\", with: "/")
            while cleanKey.hasPrefix("/") { cleanKey.removeFirst() }
            normalizedGitStatus[cleanKey] = v
        }
        let dirtyDirs = dirtyAncestorDirectories(forModifiedPaths: Array(normalizedGitStatus.keys))

        func ensureDir(_ dirPath: String) {
            var clean = dirPath.replacingOccurrences(of: "\\", with: "/")
            while clean.hasPrefix("/") { clean.removeFirst() }
            while clean.hasSuffix("/") { clean.removeLast() }
            guard !clean.isEmpty else { return }
            var curPath = ""
            var parent = root
            for partSub in clean.split(separator: "/", omittingEmptySubsequences: true) {
                let part = String(partSub)
                curPath = curPath.isEmpty ? part : "\(curPath)/\(part)"
                if let existing = dirIndex[curPath] {
                    parent = existing
                } else {
                    let dir = MutableNode(name: part, path: curPath, isDirectory: true)
                    dirIndex[curPath] = dir
                    parent.children.append(dir)
                    parent = dir
                }
            }
        }

        for dir in emptyDirs {
            ensureDir(dir)
        }

        var seenFiles = Set<String>()
        for raw in paths {
            var clean = raw.replacingOccurrences(of: "\\", with: "/")
            while clean.hasPrefix("/") { clean.removeFirst() }
            guard !clean.isEmpty else { continue }
            let parts = clean.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            guard !parts.isEmpty else { continue }
            var curPath = ""
            var parent = root
            for (idx, part) in parts.enumerated() {
                let isLast = idx == parts.count - 1
                curPath = curPath.isEmpty ? part : "\(curPath)/\(part)"
                if isLast {
                    if seenFiles.insert(curPath).inserted {
                        parent.children.append(MutableNode(name: part, path: curPath, isDirectory: false))
                    }
                } else {
                    if let existing = dirIndex[curPath] {
                        parent = existing
                    } else {
                        let dir = MutableNode(name: part, path: curPath, isDirectory: true)
                        dirIndex[curPath] = dir
                        parent.children.append(dir)
                        parent = dir
                    }
                }
            }
        }

        func freeze(_ nodes: [MutableNode]) -> [OrbitFileTreeNode] {
            let sorted = nodes.sorted { a, b in
                if a.isDirectory != b.isDirectory { return a.isDirectory }
                return a.name.localizedCompare(b.name) == .orderedAscending
            }
            return sorted.map { node in
                let frozenChildren = node.isDirectory ? freeze(node.children) : []
                let childDirty = frozenChildren.contains { $0.gitStatus != nil || $0.hasDirtyDescendants }
                return OrbitFileTreeNode(
                    name: node.name,
                    path: node.path,
                    isDirectory: node.isDirectory,
                    gitStatus: node.isDirectory ? nil : normalizedGitStatus[node.path],
                    hasDirtyDescendants: node.isDirectory && (dirtyDirs.contains(node.path) || childDirty),
                    children: frozenChildren
                )
            }
        }

        return freeze(root.children)
    }
}

// MARK: - ANSI SGR Parser (`apps/desktop/src/lib/ansi.ts`)

public enum OrbitAnsiColor: Equatable, Hashable, Sendable {
    /// Standard ANSI 0-15 palette index (0-7 normal, 8-15 bright).
    case standard16(Int)
    /// Truecolor or xterm-256 resolved RGB value.
    case rgb(r: UInt8, g: UInt8, b: UInt8)
}

public struct OrbitAnsiSpanStyle: Equatable, Hashable, Sendable {
    public var fg: OrbitAnsiColor?
    public var bg: OrbitAnsiColor?
    public var bold: Bool
    public var dim: Bool
    public var italic: Bool
    public var underline: Bool
    public var strike: Bool

    public init(
        fg: OrbitAnsiColor? = nil,
        bg: OrbitAnsiColor? = nil,
        bold: Bool = false,
        dim: Bool = false,
        italic: Bool = false,
        underline: Bool = false,
        strike: Bool = false
    ) {
        self.fg = fg
        self.bg = bg
        self.bold = bold
        self.dim = dim
        self.italic = italic
        self.underline = underline
        self.strike = strike
    }

    public var isEmpty: Bool {
        fg == nil && bg == nil && !bold && !dim && !italic && !underline && !strike
    }
}

public struct OrbitAnsiSpan: Equatable, Hashable, Sendable {
    public let text: String
    public let style: OrbitAnsiSpanStyle?

    public init(text: String, style: OrbitAnsiSpanStyle?) {
        self.text = text
        self.style = style
    }
}

public struct OrbitParsedAnsiLogLine: Equatable, Hashable, Sendable {
    public let plain: String
    /// `nil` when the entire line has no ANSI styling (fast path renders plain text directly).
    public let spans: [OrbitAnsiSpan]?

    public init(plain: String, spans: [OrbitAnsiSpan]?) {
        self.plain = plain
        self.spans = spans
    }
}

public enum OrbitAnsiParser {
    private static let ansi16Light: [String] = [
        "#27272a", "#dc2626", "#15803d", "#a16207",
        "#2563eb", "#9333ea", "#0e7490", "#52525b",
        "#71717a", "#ef4444", "#16a34a", "#ca8a04",
        "#3b82f6", "#a855f7", "#0891b2", "#18181b",
    ]
    private static let ansi16Dark: [String] = [
        "#52525b", "#f87171", "#4ade80", "#facc15",
        "#60a5fa", "#c084fc", "#22d3ee", "#d4d4d8",
        "#71717a", "#fca5a5", "#86efac", "#fde047",
        "#93c5fd", "#d8b4fe", "#67e8f9", "#fafafa",
    ]
    private static let xtermCube: [UInt8] = [0, 95, 135, 175, 215, 255]

    public static func resolveColorHex(_ color: OrbitAnsiColor, isDark: Bool) -> String {
        switch color {
        case let .standard16(idx):
            let palette = isDark ? ansi16Dark : ansi16Light
            guard idx >= 0, idx < palette.count else { return isDark ? "#fafafa" : "#18181b" }
            return palette[idx]
        case let .rgb(r, g, b):
            return String(format: "#%02x%02x%02x", r, g, b)
        }
    }

    private static func xterm256ToColor(_ code: Int) -> OrbitAnsiColor? {
        guard (0...255).contains(code) else { return nil }
        if code < 16 { return .standard16(code) }
        if code < 232 {
            let idx = code - 16
            let r = xtermCube[idx / 36]
            let g = xtermCube[(idx % 36) / 6]
            let b = xtermCube[idx % 6]
            return .rgb(r: r, g: g, b: b)
        }
        let gray = UInt8(clamping: 8 + (code - 232) * 10)
        return .rgb(r: gray, g: gray, b: gray)
    }

    private static func applySgrParams(_ paramsRaw: String, to style: OrbitAnsiSpanStyle) -> OrbitAnsiSpanStyle {
        if paramsRaw.isEmpty { return OrbitAnsiSpanStyle() }
        let parts = paramsRaw.split(separator: ";", omittingEmptySubsequences: false).map(String.init)
        var next = style
        var i = 0
        while i < parts.count {
            let part = parts[i]
            let code: Int
            if part.isEmpty {
                code = 0
            } else if let parsed = Int(part) {
                code = parsed
            } else {
                i += 1
                continue
            }

            switch code {
            case 0:
                next = OrbitAnsiSpanStyle()
            case 1:
                next.bold = true
            case 2:
                next.dim = true
            case 3:
                next.italic = true
            case 4:
                next.underline = true
            case 9:
                next.strike = true
            case 22:
                next.bold = false
                next.dim = false
            case 23:
                next.italic = false
            case 24:
                next.underline = false
            case 29:
                next.strike = false
            case 30...37:
                next.fg = .standard16(code - 30)
            case 39:
                next.fg = nil
            case 40...47:
                next.bg = .standard16(code - 40)
            case 49:
                next.bg = nil
            case 90...97:
                next.fg = .standard16(code - 90 + 8)
            case 100...107:
                next.bg = .standard16(code - 100 + 8)
            case 38, 48:
                let isFg = code == 38
                if i + 1 < parts.count, let mode = Int(parts[i + 1]) {
                    if mode == 5, i + 2 < parts.count, let idx = Int(parts[i + 2]) {
                        if let resolved = xterm256ToColor(idx) {
                            if isFg { next.fg = resolved } else { next.bg = resolved }
                        }
                        i += 2
                    } else if mode == 2, i + 4 < parts.count {
                        let r = UInt8(clamping: max(0, min(255, Int(parts[i + 2]) ?? 0)))
                        let g = UInt8(clamping: max(0, min(255, Int(parts[i + 3]) ?? 0)))
                        let b = UInt8(clamping: max(0, min(255, Int(parts[i + 4]) ?? 0)))
                        let rgb = OrbitAnsiColor.rgb(r: r, g: g, b: b)
                        if isFg { next.fg = rgb } else { next.bg = rgb }
                        i += 4
                    }
                }
            default:
                break
            }
            i += 1
        }
        return next
    }

    private static func collapseCarriageReturn(_ line: String) -> String {
        guard line.contains("\r") else { return line }
        let parts = line.split(separator: "\r", omittingEmptySubsequences: true)
        return parts.last.map(String.init) ?? ""
    }

    private static func parseSingleLine(
        _ line: String,
        style: inout OrbitAnsiSpanStyle
    ) -> OrbitParsedAnsiLogLine {
        let hasEsc = line.contains("\u{001B}")
        if !hasEsc && style.isEmpty {
            return OrbitParsedAnsiLogLine(plain: line, spans: nil)
        }
        if !hasEsc {
            return OrbitParsedAnsiLogLine(
                plain: line,
                spans: [OrbitAnsiSpan(text: line, style: style)]
            )
        }

        let units = Array(line.utf16)
        let len = units.count
        var spans: [OrbitAnsiSpan] = []
        var plain = ""
        var hasStyledSpan = false
        var i = 0

        func slice(_ s: Int, _ e: Int) -> String {
            String(decoding: units[s..<e], as: UTF16.self)
        }

        func pushText(_ chunk: String) {
            guard !chunk.isEmpty else { return }
            plain += chunk
            let styled = !style.isEmpty
            if styled { hasStyledSpan = true }
            if !styled, let last = spans.last, last.style == nil {
                spans[spans.count - 1] = OrbitAnsiSpan(text: last.text + chunk, style: nil)
            } else {
                spans.append(OrbitAnsiSpan(text: chunk, style: styled ? style : nil))
            }
        }

        while i < len {
            var escIdx = -1
            for scan in i..<len {
                if units[scan] == 0x1B {
                    escIdx = scan
                    break
                }
            }
            if escIdx == -1 {
                pushText(slice(i, len))
                break
            }
            if escIdx > i {
                pushText(slice(i, escIdx))
            }
            guard escIdx + 1 < len else { break }
            let nextCh = units[escIdx + 1]
            if nextCh == 0x5B /* '[' CSI */ {
                var j = escIdx + 2
                while j < len {
                    let c = units[j]
                    if c >= 0x40 && c <= 0x7E { break }
                    j += 1
                }
                if j < len {
                    if units[j] == 0x6D /* 'm' SGR */ {
                        style = applySgrParams(slice(escIdx + 2, j), to: style)
                    }
                    i = j + 1
                    continue
                }
                break
            }
            if nextCh == 0x5D /* ']' OSC */ {
                var j = escIdx + 2
                while j < len {
                    let c = units[j]
                    if c == 0x07 /* BEL */ {
                        j += 1
                        break
                    }
                    if c == 0x1B && j + 1 < len && units[j + 1] == 0x5C /* ST */ {
                        j += 2
                        break
                    }
                    j += 1
                }
                i = j
                continue
            }
            i = escIdx + 2
        }

        return OrbitParsedAnsiLogLine(plain: plain, spans: hasStyledSpan ? spans : nil)
    }

    public static func parseLogLines(_ raw: String) -> [OrbitParsedAnsiLogLine] {
        // Normalize CRLF -> LF before splitting because Swift treats `"\r\n"` as a single
        // extended grapheme cluster that `split(separator: "\n")` will NOT split on; preserve
        // standalone `"\r"` so `collapseCarriageReturn` still collapses in-place progress bars.
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
        let rawLines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let hasAnyEsc = raw.contains("\u{001B}")
        var style = OrbitAnsiSpanStyle()

        var parsed: [OrbitParsedAnsiLogLine] = []
        parsed.reserveCapacity(rawLines.count)
        for rawLine in rawLines {
            let frame = collapseCarriageReturn(rawLine)
            if hasAnyEsc {
                parsed.append(parseSingleLine(frame, style: &style))
            } else {
                parsed.append(OrbitParsedAnsiLogLine(plain: frame, spans: nil))
            }
        }

        var start = 0
        while start < parsed.count && parsed[start].plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            start += 1
        }
        var end = parsed.count
        while end > start && parsed[end - 1].plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            end -= 1
        }

        var out: [OrbitParsedAnsiLogLine] = []
        var prevBlank = false
        for idx in start..<end {
            let isBlank = parsed[idx].plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if isBlank && prevBlank { continue }
            out.append(isBlank ? OrbitParsedAnsiLogLine(plain: "", spans: nil) : parsed[idx])
            prevBlank = isBlank
        }
        return out
    }
}

// MARK: - OSC 133 Stateful Shell Integration Tracker (`apps/desktop/src/lib/xterm-osc133.ts`)

public enum OrbitOsc133MarkerKind: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case promptStart = "A"
    case commandStart = "B"
    case commandExecuted = "C"
    case commandFinished = "D"
    case property = "P"
}

public struct OrbitOsc133Event: Equatable, Hashable, Sendable {
    public let kind: OrbitOsc133MarkerKind
    public let exitCode: Int?

    public init(kind: OrbitOsc133MarkerKind, exitCode: Int? = nil) {
        self.kind = kind
        self.exitCode = exitCode
    }
}

public struct OrbitOsc133CommandBlock: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: Int
    public let commandLine: String
    public let promptRow: Int
    public let commandStartRow: Int?
    public let commandStartCol: Int?
    public let outputStartRow: Int?
    public let endRow: Int?
    public let exitCode: Int?
    public let startedAtMs: Int64
    public let finishedAtMs: Int64?

    public init(
        id: Int,
        commandLine: String,
        promptRow: Int,
        commandStartRow: Int?,
        commandStartCol: Int?,
        outputStartRow: Int?,
        endRow: Int?,
        exitCode: Int?,
        startedAtMs: Int64,
        finishedAtMs: Int64?
    ) {
        self.id = id
        self.commandLine = commandLine
        self.promptRow = promptRow
        self.commandStartRow = commandStartRow
        self.commandStartCol = commandStartCol
        self.outputStartRow = outputStartRow
        self.endRow = endRow
        self.exitCode = exitCode
        self.startedAtMs = startedAtMs
        self.finishedAtMs = finishedAtMs
    }
}

public enum OrbitOsc133NavigationDirection: String, Equatable, Hashable, Sendable {
    case prev
    case next
}

/// Stateful OSC 133 (`A`/`B`/`C`/`D`) command-block tracker with bounded 200-block ring buffer.
public struct OrbitOsc133Tracker: Equatable, Sendable {
    public static let defaultMaxBlocks = 200

    public let maxBlocks: Int
    public private(set) var blocks: [OrbitOsc133CommandBlock] = []

    private var pendingPromptRow: Int?
    private var pendingCmdRow: Int?
    private var pendingCmdCol: Int?
    private var activeBlockId: Int?
    private var nextId: Int = 1

    public init(maxBlocks: Int = OrbitOsc133Tracker.defaultMaxBlocks) {
        self.maxBlocks = max(1, maxBlocks)
    }

    public static func parsePayload(_ rawData: String) -> OrbitOsc133Event? {
        guard !rawData.isEmpty else { return nil }
        let parts = rawData.split(separator: ";", omittingEmptySubsequences: false).map(String.init)
        guard let rawCode = parts.first?.trimmingCharacters(in: .whitespacesAndNewlines),
              let kind = OrbitOsc133MarkerKind(rawValue: rawCode)
        else {
            return nil
        }
        if kind != .commandFinished {
            return OrbitOsc133Event(kind: kind, exitCode: nil)
        }
        if parts.count > 1 {
            let rawExit = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            if let parsed = Int(rawExit) {
                return OrbitOsc133Event(kind: .commandFinished, exitCode: parsed)
            }
        }
        return OrbitOsc133Event(kind: .commandFinished, exitCode: nil)
    }

    private static func readCommandLine(
        startRow: Int,
        startCol: Int,
        endRow: Int,
        readLine: ((Int) -> String?)?
    ) -> String {
        guard let readLine else { return "" }
        let start = max(0, startRow)
        let end = min(max(start, endRow), start + 8)
        var parts: [String] = []
        for r in start...end {
            guard var text = readLine(r) else { continue }
            if r == start && startCol > 0 {
                let colOffset = min(startCol, text.count)
                text = String(text.dropFirst(colOffset))
            }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { parts.append(trimmed) }
        }
        return parts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private mutating func pushBlock(_ block: OrbitOsc133CommandBlock) -> [OrbitOsc133CommandBlock] {
        blocks.append(block)
        if blocks.count > maxBlocks {
            blocks.removeFirst(blocks.count - maxBlocks)
        }
        return blocks
    }

    private mutating func replaceBlock(_ updated: OrbitOsc133CommandBlock) -> [OrbitOsc133CommandBlock] {
        if let idx = blocks.firstIndex(where: { $0.id == updated.id }) {
            blocks[idx] = updated
        } else {
            _ = pushBlock(updated)
        }
        return blocks
    }

    private mutating func resetPending() {
        pendingPromptRow = nil
        pendingCmdRow = nil
        pendingCmdCol = nil
    }

    /// Processes an OSC 133 payload (the string after `\x1b]133;`).
    /// Returns the updated immutable blocks snapshot when blocks changed, or `nil` otherwise.
    @discardableResult
    public mutating func handleOsc(
        data: String,
        row rawRow: Int,
        col rawCol: Int,
        nowMs: Int64 = 0,
        readLine: ((Int) -> String?)? = nil
    ) -> [OrbitOsc133CommandBlock]? {
        guard let ev = Self.parsePayload(data), ev.kind != .property else {
            return nil
        }
        let row = max(0, rawRow)
        let col = max(0, rawCol)

        switch ev.kind {
        case .promptStart:
            var changed = false
            if let activeId = activeBlockId,
               let active = blocks.first(where: { $0.id == activeId }),
               active.finishedAtMs == nil
            {
                let closed = OrbitOsc133CommandBlock(
                    id: active.id,
                    commandLine: active.commandLine,
                    promptRow: active.promptRow,
                    commandStartRow: active.commandStartRow,
                    commandStartCol: active.commandStartCol,
                    outputStartRow: active.outputStartRow,
                    endRow: max(active.outputStartRow ?? active.promptRow, row - 1),
                    exitCode: active.exitCode,
                    startedAtMs: active.startedAtMs,
                    finishedAtMs: nowMs
                )
                _ = replaceBlock(closed)
                activeBlockId = nil
                changed = true
            }
            resetPending()
            pendingPromptRow = row
            return changed ? blocks : nil

        case .commandStart:
            if pendingPromptRow == nil {
                pendingPromptRow = row
            }
            pendingCmdRow = row
            pendingCmdCol = col
            return nil

        case .commandExecuted:
            let promptRow = pendingPromptRow ?? row
            let cmdStartRow = pendingCmdRow ?? promptRow
            let cmdStartCol = pendingCmdCol ?? 0
            let cmdEndRow = row > cmdStartRow ? row - 1 : row
            let commandLine = Self.readCommandLine(
                startRow: cmdStartRow,
                startCol: cmdStartCol,
                endRow: cmdEndRow,
                readLine: readLine
            )
            let created = OrbitOsc133CommandBlock(
                id: nextId,
                commandLine: commandLine,
                promptRow: promptRow,
                commandStartRow: cmdStartRow,
                commandStartCol: cmdStartCol,
                outputStartRow: row,
                endRow: nil,
                exitCode: nil,
                startedAtMs: nowMs,
                finishedAtMs: nil
            )
            nextId += 1
            activeBlockId = created.id
            resetPending()
            return pushBlock(created)

        case .commandFinished:
            if let activeId = activeBlockId,
               let active = blocks.first(where: { $0.id == activeId })
            {
                let finished = OrbitOsc133CommandBlock(
                    id: active.id,
                    commandLine: active.commandLine,
                    promptRow: active.promptRow,
                    commandStartRow: active.commandStartRow,
                    commandStartCol: active.commandStartCol,
                    outputStartRow: active.outputStartRow,
                    endRow: max(active.outputStartRow ?? active.promptRow, row),
                    exitCode: ev.exitCode,
                    startedAtMs: active.startedAtMs,
                    finishedAtMs: nowMs
                )
                activeBlockId = nil
                return replaceBlock(finished)
            }

            if let promptRow = pendingPromptRow, let code = ev.exitCode, code != 0 {
                let synthetic = OrbitOsc133CommandBlock(
                    id: nextId,
                    commandLine: Self.readCommandLine(
                        startRow: pendingCmdRow ?? promptRow,
                        startCol: pendingCmdCol ?? 0,
                        endRow: row,
                        readLine: readLine
                    ),
                    promptRow: promptRow,
                    commandStartRow: pendingCmdRow,
                    commandStartCol: pendingCmdCol,
                    outputStartRow: row,
                    endRow: row,
                    exitCode: code,
                    startedAtMs: nowMs,
                    finishedAtMs: nowMs
                )
                nextId += 1
                resetPending()
                return pushBlock(synthetic)
            }

            resetPending()
            return nil

        case .property:
            return nil
        }
    }

    public mutating func reset() {
        blocks.removeAll()
        resetPending()
        activeBlockId = nil
    }

    public static func findAdjacentBlock(
        blocks: [OrbitOsc133CommandBlock],
        currentViewportRow: Int,
        direction: OrbitOsc133NavigationDirection,
        selectedBlockId: Int? = nil
    ) -> OrbitOsc133CommandBlock? {
        guard !blocks.isEmpty else { return nil }
        if let selectedBlockId, let curIdx = blocks.firstIndex(where: { $0.id == selectedBlockId }) {
            let nextIdx = direction == .prev ? curIdx - 1 : curIdx + 1
            if nextIdx >= 0 && nextIdx < blocks.count {
                return blocks[nextIdx]
            }
            return blocks[curIdx]
        }

        switch direction {
        case .prev:
            for block in blocks.reversed() {
                if block.promptRow < currentViewportRow { return block }
            }
            return blocks.first
        case .next:
            for block in blocks {
                if block.promptRow > currentViewportRow { return block }
            }
            return blocks.last
        }
    }

    public static func extractBlockOutput(
        block: OrbitOsc133CommandBlock,
        readLine: (Int) -> String?,
        bufferLength: Int,
        maxLines: Int = 200
    ) -> String {
        guard bufferLength > 0 else { return "" }
        let start = max(0, block.outputStartRow ?? block.promptRow)
        let rawEnd = block.endRow.map { min($0, bufferLength - 1) } ?? (bufferLength - 1)
        guard start <= rawEnd else { return "" }

        var lines: [String] = []
        for r in start...rawEnd {
            var line = readLine(r) ?? ""
            while line.last == " " || line.last == "\t" { line.removeLast() }
            lines.append(line)
        }
        while let first = lines.first, first.isEmpty { lines.removeFirst() }
        while let last = lines.last, last.isEmpty { lines.removeLast() }
        if lines.count > 1,
           !block.commandLine.isEmpty,
           let first = lines.first,
           first.trimmingCharacters(in: .whitespacesAndNewlines) == block.commandLine.trimmingCharacters(in: .whitespacesAndNewlines)
        {
            lines.removeFirst()
        }
        if lines.count > maxLines {
            return lines.suffix(maxLines).joined(separator: "\n")
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Shared Blackboard `BOARD.md` Parser (`workspace-board-tab.tsx:70-165`)

public enum OrbitBoardSectionKind: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case decisions
    case tasks
    case findings
    case custom
}

public struct OrbitBoardSection: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let rawHeading: String
    public let displayTitle: String
    public let kind: OrbitBoardSectionKind
    public let markdown: String

    public init(
        id: String,
        rawHeading: String,
        displayTitle: String,
        kind: OrbitBoardSectionKind,
        markdown: String
    ) {
        self.id = id
        self.rawHeading = rawHeading
        self.displayTitle = displayTitle
        self.kind = kind
        self.markdown = markdown
    }
}

public struct OrbitParsedBoardDocument: Equatable, Hashable, Sendable {
    public let extractedGoal: String?
    public let sections: [OrbitBoardSection]

    public init(extractedGoal: String?, sections: [OrbitBoardSection]) {
        self.extractedGoal = extractedGoal
        self.sections = sections
    }
}

public enum OrbitBoardParser {
    private static let bulletLeadRegex = try? NSRegularExpression(pattern: #"^[-*•]\s+"#)

    private static func stripBulletPrefix(_ text: String) -> String {
        guard let regex = bulletLeadRegex else { return text }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        return regex.stringByReplacingMatches(in: trimmed, options: [], range: range, withTemplate: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isBoilerplateLine(_ line: String) -> Bool {
        let cleaned = stripBulletPrefix(line).lowercased()
        guard !cleaned.isEmpty else { return false }
        return cleaned.hasPrefix("(record shared apis")
            || cleaned.hasPrefix("(track peer ownership")
            || cleaned.hasPrefix("(record review findings")
            || cleaned == "coordinate peers in this mission workspace"
            || cleaned == "coordinate peers in this mission workspace."
    }

    private static func classifySectionHeading(_ heading: String) -> (kind: OrbitBoardSectionKind, displayTitle: String) {
        let lower = heading.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.contains("decision") || lower.contains("contract") || lower.contains("决策") || lower.contains("约定") {
            return (.decisions, "Decisions & Contracts")
        }
        if lower.contains("task") || lower.contains("todo") || lower.contains("任务") || lower.contains("分工") {
            return (.tasks, "Tasks")
        }
        if lower.contains("finding") || lower.contains("result") || lower.contains("progress") || lower.contains("结论") || lower.contains("进展") {
            return (.findings, "Findings & Progress")
        }
        return (.custom, heading.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    public static func parse(_ rawMarkdown: String) -> OrbitParsedBoardDocument {
        let lines = rawMarkdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)

        var extractedGoal: String?
        var rawSections: [(heading: String, lines: [String])] = []
        var current: (heading: String, lines: [String])?

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("# ") && !trimmed.hasPrefix("## ") {
                continue
            }
            if trimmed.hasPrefix("## ") {
                if let cur = current { rawSections.append(cur) }
                let heading = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
                current = (heading: heading, lines: [])
                continue
            }
            if current == nil {
                if !trimmed.isEmpty {
                    current = (heading: "Notes", lines: [line])
                }
            } else {
                current?.lines.append(line)
            }
        }
        if let cur = current { rawSections.append(cur) }

        var sections: [OrbitBoardSection] = []
        for sec in rawSections {
            let kept = sec.lines.filter { !isBoilerplateLine($0) }
            let body = kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if body.isEmpty { continue }

            let lowerHeading = sec.heading.lowercased()
            if lowerHeading == "goal" || lowerHeading == "目标" || lowerHeading == "mission goal" {
                extractedGoal = stripBulletPrefix(body)
                continue
            }

            let classified = classifySectionHeading(sec.heading)
            sections.append(
                OrbitBoardSection(
                    id: "\(sec.heading)-\(sections.count)",
                    rawHeading: sec.heading,
                    displayTitle: classified.displayTitle,
                    kind: classified.kind,
                    markdown: body
                )
            )
        }

        return OrbitParsedBoardDocument(extractedGoal: extractedGoal, sections: sections)
    }
}

// MARK: - Plugin UI Safety (`apps/desktop/src/components/plugins/plugin-ui-safety.ts`)

public enum OrbitSafeMarkdownInlineToken: Equatable, Hashable, Sendable {
    case text(String)
    case code(String)
    case strong(String)
    case link(label: String, href: String)
}

public enum OrbitPluginUiSafety {
    private static let inlineTokenRegex = try? NSRegularExpression(
        pattern: #"(`[^`]+`|\*\*[^*]+\*\*|\[([^\]]+)\]\(((?:[^()\s]+|\([^()\s]*\))+)\))"#
    )

    /// Strictly validates URLs inside plugin UI blocks: only `http`, `https`, and `mailto`
    /// schemes are permitted; rejects control characters and >2048 char inputs.
    public static func isSafePluginUrl(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 2048 else { return false }
        if trimmed.unicodeScalars.contains(where: { $0.value <= 0x1F || $0.value == 0x7F }) {
            return false
        }
        guard let comps = URLComponents(string: trimmed),
              let scheme = comps.scheme?.lowercased()
        else {
            return false
        }
        switch scheme {
        case "https", "http":
            guard let host = comps.host, !host.isEmpty else { return false }
            return true
        case "mailto":
            return !comps.path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        default:
            return false
        }
    }

    /// Pure, zero-HTML inline Markdown tokenizer (`plugin-ui-safety.ts:25-54`).
    public static func tokenizeSafeMarkdownLine(_ line: String) -> [OrbitSafeMarkdownInlineToken] {
        guard let regex = inlineTokenRegex else {
            return line.isEmpty ? [] : [.text(line)]
        }
        let fullRange = NSRange(line.startIndex..<line.endIndex, in: line)
        let matches = regex.matches(in: line, options: [], range: fullRange)
        var tokens: [OrbitSafeMarkdownInlineToken] = []
        var cursor = line.startIndex

        for match in matches {
            guard let matchRange = Range(match.range, in: line) else { continue }
            if matchRange.lowerBound > cursor {
                tokens.append(.text(String(line[cursor..<matchRange.lowerBound])))
            }
            let full = String(line[matchRange])
            if full.hasPrefix("`") && full.hasSuffix("`") && full.count >= 2 {
                tokens.append(.code(String(full.dropFirst().dropLast())))
            } else if full.hasPrefix("**") && full.hasSuffix("**") && full.count >= 4 {
                tokens.append(.strong(String(full.dropFirst(2).dropLast(2))))
            } else if match.range(at: 2).location != NSNotFound,
                      match.range(at: 3).location != NSNotFound,
                      let labelRange = Range(match.range(at: 2), in: line),
                      let urlRange = Range(match.range(at: 3), in: line)
            {
                let label = String(line[labelRange])
                let url = String(line[urlRange])
                if isSafePluginUrl(url) {
                    tokens.append(.link(label: label, href: url))
                } else {
                    tokens.append(.text(label))
                }
            }
            cursor = matchRange.upperBound
        }

        if cursor < line.endIndex {
            tokens.append(.text(String(line[cursor..<line.endIndex])))
        }
        return tokens
    }
}
