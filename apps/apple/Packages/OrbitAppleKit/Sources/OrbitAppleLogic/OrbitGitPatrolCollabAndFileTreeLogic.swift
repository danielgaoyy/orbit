import Foundation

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
                    if dirIndex[curPath] == nil && seenFiles.insert(curPath).inserted {
                        parent.children.append(MutableNode(name: part, path: curPath, isDirectory: false))
                    }
                } else {
                    if let existing = dirIndex[curPath] {
                        parent = existing
                    } else {
                        if seenFiles.remove(curPath) != nil {
                            parent.children.removeAll { !$0.isDirectory && $0.path == curPath }
                        }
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
