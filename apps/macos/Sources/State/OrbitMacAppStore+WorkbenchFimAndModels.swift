import Foundation

// MARK: - Workbench Shared Value Models & FFI Aliases

public struct OrbitSideQuestionMessage: Identifiable, Equatable, Sendable {
    public let id: String
    public let entryId: String?
    public let isUser: Bool
    public var text: String
    public var steps: [OrbitSideQuestionTraceStep]
    public var writeBlockedReason: String?

    public init(
        id: String = UUID().uuidString,
        isUser: Bool,
        text: String,
        entryId: String? = nil,
        steps: [OrbitSideQuestionTraceStep] = [],
        writeBlockedReason: String? = nil
    ) {
        self.id = id
        self.entryId = entryId
        self.isUser = isUser
        self.text = text
        self.steps = steps
        self.writeBlockedReason = writeBlockedReason
    }
}

public enum OrbitFileSaveOutcome: Equatable, Sendable {
    case saved(etag: String)
    case conflict(message: String)
    case failed(message: String)
}

/// Canonical aliases matching `OrbitCoreFFI` PR status and 3-way conflict records.
public typealias FfiPrStatusView = GitPrStatus
public typealias FfiGitConflictContent = GitConflictFile

public enum OrbitWorkbenchFileError: Error, LocalizedError, Equatable, Sendable {
    case disconnected
    case etagConflict(currentEtag: String, currentContent: String?)
    case operationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .disconnected:
            return OrbitL10n.tr("Connect a host first")
        case .etagConflict:
            return OrbitL10n.tr("File changed on disk since last load (ETag mismatch).")
        case let .operationFailed(message):
            return message
        }
    }
}

// MARK: - FIM Inline Autocomplete Wire Protocol (`InlineEditInput`)

public enum OrbitFimProtocol {
    public static let maxPrefixBytes: Int = 16 * 1024
    public static let maxSuffixBytes: Int = 8 * 1024

    public struct Payload: Codable, Equatable, Sendable {
        public let cwd: String
        public let filePath: String
        public let language: String?
        public let prefix: String
        public let suffix: String
        public let cursorLine: UInt32
        public let cursorCol: UInt32

        enum CodingKeys: String, CodingKey {
            case cwd
            case filePath = "file_path"
            case language
            case prefix
            case suffix
            case cursorLine = "cursor_line"
            case cursorCol = "cursor_col"
        }

        public init(
            cwd: String,
            filePath: String,
            language: String?,
            prefix: String,
            suffix: String,
            cursorLine: UInt32,
            cursorCol: UInt32
        ) {
            self.cwd = cwd
            self.filePath = filePath
            self.language = language
            self.prefix = prefix
            self.suffix = suffix
            self.cursorLine = cursorLine
            self.cursorCol = cursorCol
        }
    }

    public static func sliceTrailingUtf8Bytes(_ text: String, maxBytes: Int) -> String {
        guard maxBytes > 0, !text.isEmpty else { return "" }
        if text.utf8.count <= maxBytes { return text }
        let scalars = text.unicodeScalars
        var idx = scalars.endIndex
        var bytes = 0
        while idx > scalars.startIndex {
            let prev = scalars.index(before: idx)
            let scalarBytes = scalars[prev].utf8.count
            if bytes + scalarBytes > maxBytes { break }
            bytes += scalarBytes
            idx = prev
        }
        return String(scalars[idx..<scalars.endIndex])
    }

    public static func sliceLeadingUtf8Bytes(_ text: String, maxBytes: Int) -> String {
        guard maxBytes > 0, !text.isEmpty else { return "" }
        if text.utf8.count <= maxBytes { return text }
        let scalars = text.unicodeScalars
        var idx = scalars.startIndex
        var bytes = 0
        while idx < scalars.endIndex {
            let scalarBytes = scalars[idx].utf8.count
            if bytes + scalarBytes > maxBytes { break }
            bytes += scalarBytes
            idx = scalars.index(after: idx)
        }
        return String(scalars[scalars.startIndex..<idx])
    }

    public static func splitPrefixSuffix(
        content: String,
        cursorLine: Int,
        cursorCol: Int
    ) -> (prefix: String, suffix: String, cursorLine: UInt32, cursorCol: UInt32) {
        let clampedLine = max(1, cursorLine)
        let clampedCol = max(1, cursorCol)

        let scalars = content.unicodeScalars
        var idx = scalars.startIndex
        var currentLine = 1
        while idx < scalars.endIndex && currentLine < clampedLine {
            if scalars[idx] == "\n" { currentLine += 1 }
            idx = scalars.index(after: idx)
        }

        let targetUtf16Col = clampedCol - 1
        var currentUtf16Col = 0
        while idx < scalars.endIndex && currentUtf16Col < targetUtf16Col {
            let scalar = scalars[idx]
            if scalar == "\n" || scalar == "\r" { break }
            let scalarUtf16Len = scalar.utf16.count
            if currentUtf16Col + scalarUtf16Len > targetUtf16Col { break }
            currentUtf16Col += scalarUtf16Len
            idx = scalars.index(after: idx)
        }

        let rawPrefix = String(scalars[scalars.startIndex..<idx])
        let rawSuffix = String(scalars[idx..<scalars.endIndex])
        let snappedCol = currentUtf16Col + 1
        return (
            prefix: sliceTrailingUtf8Bytes(rawPrefix, maxBytes: maxPrefixBytes),
            suffix: sliceLeadingUtf8Bytes(rawSuffix, maxBytes: maxSuffixBytes),
            cursorLine: UInt32(min(clampedLine, Int(UInt32.max))),
            cursorCol: UInt32(min(snappedCol, Int(UInt32.max)))
        )
    }

    public static func inferLanguage(forPath path: String) -> String {
        let ext = (path as NSString).pathExtension.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch ext {
        case "swift": return "swift"
        case "rs": return "rust"
        case "ts": return "typescript"
        case "tsx": return "tsx"
        case "js", "mjs", "cjs": return "javascript"
        case "jsx": return "jsx"
        case "py": return "python"
        case "go": return "go"
        case "json", "jsonc": return "json"
        case "toml": return "toml"
        case "yaml", "yml": return "yaml"
        case "md", "mdx": return "markdown"
        case "sh", "zsh", "bash": return "shell"
        case "css", "scss": return "css"
        case "html", "htm": return "html"
        case "sql": return "sql"
        case "c", "h": return "c"
        case "cc", "cpp", "hpp", "mm": return "cpp"
        case "java": return "java"
        case "kt", "kts": return "kotlin"
        case "rb": return "ruby"
        default: return ext
        }
    }

    public static func buildRequestPayload(
        cwd: String,
        path: String,
        language: String,
        content: String,
        cursorLine: Int,
        cursorCol: Int
    ) -> Payload {
        let split = splitPrefixSuffix(content: content, cursorLine: cursorLine, cursorCol: cursorCol)
        let resolvedLang = language.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? inferLanguage(forPath: path)
            : language.trimmingCharacters(in: .whitespacesAndNewlines)
        return Payload(
            cwd: cwd,
            filePath: path,
            language: resolvedLang.isEmpty ? nil : resolvedLang,
            prefix: split.prefix,
            suffix: split.suffix,
            cursorLine: split.cursorLine,
            cursorCol: split.cursorCol
        )
    }

    public static func buildRequestJson(
        cwd: String,
        path: String,
        language: String,
        content: String,
        cursorLine: Int,
        cursorCol: Int
    ) throws -> String {
        let payload = buildRequestPayload(
            cwd: cwd,
            path: path,
            language: language,
            content: content,
            cursorLine: cursorLine,
            cursorCol: cursorCol
        )
        let data = try JSONEncoder().encode(payload)
        guard let json = String(data: data, encoding: .utf8) else {
            throw OrbitWorkbenchFileError.operationFailed("Failed to encode FIM payload as UTF-8")
        }
        return json
    }
}

private struct DecodedPatrolEnvelope: Decodable {
    let base_ref: String
    let head_ref: String
    let pr_number: Int?
    let files_reviewed: Int?
    let candidates_found: Int?
    let dropped_false_positives: Int?
    let findings: [OrbitPatrolFinding]
    let summary: String?
    let duration_ms: Int64?
    let report_id: String?
}

private struct DecodedInlineEditResultMeta: Decodable {
    let completion: String?
    let latency_ms: Int?
    let source: String?
}

// MARK: - Side Question Wire Decoders

struct DecodedSideQuestionStep: Decodable {
    let step_id: String
    let kind: String?
    let label: String
    let path: String?
    let command: String?
    let detail: String?
    let status: String?
}

struct DecodedSideQuestionWriteBlock: Decodable {
    let tool_name: String
    let reason: String
}

struct DecodedSideQuestionEntry: Decodable {
    let entry_id: String
    let question: String
    let answer: String?
    let error: String?
    let steps: [DecodedSideQuestionStep]?
    let write_blocks: [DecodedSideQuestionWriteBlock]?
}

struct DecodedSideQuestionThreadView: Decodable {
    let strategy: String?
    let synced_parent_seq: UInt64?
    let parent_latest_seq: UInt64?
    let warm: Bool?
    let provider: String?
    let model: String?
    let entries: [DecodedSideQuestionEntry]?
}

struct DecodedPromoteAgentStub: Decodable {
    let agent_id: String
}

struct DecodedPromoteSideQuestionResult: Decodable {
    let agent: DecodedPromoteAgentStub
}

// MARK: - Scoped FIM Inline Autocomplete (`FIM-01`, `FIM-02`) & Orbit PR Patrol (`PATROL-01`)

extension OrbitMacAppStore {
    public func requestFimCompletion(
        path: String,
        language: String,
        content: String,
        cursorLine: Int,
        cursorCol: Int,
        hostId: String? = nil,
        cwd: String? = nil
    ) async -> String? {
        guard let desktop = session?.desktop,
              let targetHostId = resolvedWorkbenchHostId(hostId) else {
            return nil
        }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        do {
            let inputJson = try OrbitFimProtocol.buildRequestJson(
                cwd: targetCwd,
                path: path,
                language: language,
                content: content,
                cursorLine: cursorLine,
                cursorCol: cursorCol
            )
            let responseJson: String = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.predictInlineEditJson(hostId: targetHostId, inputJson: inputJson)
            }
            if let data = responseJson.data(using: .utf8),
               let meta = try? JSONDecoder().decode(DecodedInlineEditResultMeta.self, from: data) {
                workbench.lastFimLatencyMs = meta.latency_ms
                workbench.lastFimSource = meta.source
                if let completion = meta.completion, !completion.isEmpty {
                    return responseJson
                }
            }
            if OrbitFimResponseParser.extractCompletionText(fromJson: responseJson) != nil {
                return responseJson
            }
            return nil
        } catch {
            lastActionError = error.localizedDescription
            return nil
        }
    }

    public func requestFimPrediction(
        path: String,
        content: String,
        line: Int,
        column: Int,
        hostId: String? = nil,
        cwd: String? = nil
    ) async -> String? {
        guard let raw = await requestFimCompletion(
            path: path,
            language: OrbitFimProtocol.inferLanguage(forPath: path),
            content: content,
            cursorLine: line,
            cursorCol: column,
            hostId: hostId,
            cwd: cwd
        ) else {
            return nil
        }
        return OrbitFimResponseParser.extractCompletionText(fromJson: raw) ?? raw
    }

    public func fetchFimSettings(hostId: String? = nil, cwd _: String? = nil) async -> String? {
        guard let desktop = session?.desktop,
              let targetHostId = resolvedWorkbenchHostId(hostId) else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return nil
        }
        do {
            return try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.getFimConfigJson(hostId: targetHostId)
            }
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return nil
        }
    }

    @discardableResult
    public func updateFimSettingsJson(_ json: String, hostId: String? = nil, cwd _: String? = nil) async -> Bool {
        guard let desktop = session?.desktop,
              let targetHostId = resolvedWorkbenchHostId(hostId) else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return false
        }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.updateFimConfigJson(hostId: targetHostId, configJson: json)
            }
            showToast(OrbitL10n.tr("Saved FIM autocomplete settings"), style: .success)
            return true
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    @discardableResult
    public func runPrPatrolAndStoreReport(
        hostId: String? = nil,
        cwd: String? = nil,
        baseBranch: String? = nil
    ) async -> OrbitPatrolReport? {
        guard let desktop = session?.desktop, let hid = resolvedWorkbenchHostId(hostId) else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return nil
        }
        let resolvedCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        let wsKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: hid, cwd: resolvedCwd)
        workbench.isPatrolRunningByWorkspaceKey[wsKey] = true
        defer { workbench.isPatrolRunningByWorkspaceKey[wsKey] = false }

        showToast(OrbitL10n.tr("Running Orbit PR Patrol…"), style: .info)
        do {
            let rawJson: String = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.runPrPatrolJson(
                    hostId: hid,
                    cwd: resolvedCwd,
                    baseRef: baseBranch?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? baseBranch : nil,
                    headRef: nil,
                    prNumber: nil,
                    postGithubComments: false
                )
            }
            guard let data = rawJson.data(using: .utf8) else {
                throw OrbitWorkbenchFileError.operationFailed("Patrol returned non-UTF8 JSON")
            }
            let decoded = try JSONDecoder().decode(DecodedPatrolEnvelope.self, from: data)
            let report = OrbitPatrolReport(
                reportId: decoded.report_id,
                baseRef: decoded.base_ref,
                headRef: decoded.head_ref,
                prNumber: decoded.pr_number,
                durationMs: decoded.duration_ms ?? 0,
                findings: OrbitPatrolReportModel.sortFindings(decoded.findings),
                summary: decoded.summary
            )
            ui.patrolReportByWorkspaceKey[wsKey] = report
            workbench.patrolMetadataByWorkspaceKey[wsKey] = OrbitPatrolRunMetadata(
                filesReviewed: decoded.files_reviewed ?? 0,
                candidatesFound: decoded.candidates_found ?? report.findings.count,
                droppedFalsePositives: decoded.dropped_false_positives ?? 0
            )
            let counts = OrbitPatrolReportModel.countBySeverity(report.findings)
            if counts.total == 0 {
                showToast(OrbitL10n.tr("Orbit Patrol: Clean — no issues found"), style: .success)
            } else {
                showToast(
                    OrbitL10n.fmt("Orbit Patrol found %d issue(s) (%d P0, %d P1)", counts.total, counts.p0, counts.p1),
                    style: counts.p0 > 0 ? .warning : .info
                )
            }
            return report
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return nil
        }
    }

    public func runPrPatrolOnActiveRepo() async {
        _ = await runPrPatrolAndStoreReport()
    }
}
