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
                    if line.content == "--- /dev/null"
                        || line.content.hasPrefix("--- /dev/null\t")
                        || line.content.hasPrefix("new file mode ") {
                        isNewFile = true
                    } else if line.content == "+++ /dev/null"
                        || line.content.hasPrefix("+++ /dev/null\t")
                        || line.content.hasPrefix("deleted file mode ") {
                        isDeletedFile = true
                    }
                } else if line.kind == .removed
                    && (line.content == "-- /dev/null" || line.content.hasPrefix("-- /dev/null\t")) {
                    isNewFile = true
                } else if line.kind == .added
                    && (line.content == "++ /dev/null" || line.content.hasPrefix("++ /dev/null\t")) {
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
