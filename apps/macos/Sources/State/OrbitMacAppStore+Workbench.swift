import Foundation
import Observation
import os

// MARK: - Workbench Shared Value Models & FFI Aliases

public struct OrbitSideQuestionMessage: Identifiable, Equatable, Sendable {
    public let id: String
    public let isUser: Bool
    public var text: String

    public init(id: String = UUID().uuidString, isUser: Bool, text: String) {
        self.id = id
        self.isUser = isUser
        self.text = text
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

public struct OrbitPatrolRunMetadata: Equatable, Hashable, Sendable {
    public let filesReviewed: Int
    public let candidatesFound: Int
    public let droppedFalsePositives: Int

    public init(filesReviewed: Int, candidatesFound: Int, droppedFalsePositives: Int) {
        self.filesReviewed = filesReviewed
        self.candidatesFound = candidatesFound
        self.droppedFalsePositives = droppedFalsePositives
    }
}

public struct OrbitSideQuestionThreadMeta: Equatable, Hashable, Sendable {
    public let strategy: String
    public let syncedParentSeq: UInt64
    public let parentLatestSeq: UInt64
    public let warm: Bool
    public let effectiveProvider: String?
    public let effectiveModel: String?

    public var behindEvents: UInt64 {
        parentLatestSeq > syncedParentSeq ? (parentLatestSeq - syncedParentSeq) : 0
    }

    public init(
        strategy: String = "context_snapshot",
        syncedParentSeq: UInt64 = 0,
        parentLatestSeq: UInt64 = 0,
        warm: Bool = false,
        effectiveProvider: String? = nil,
        effectiveModel: String? = nil
    ) {
        self.strategy = strategy
        self.syncedParentSeq = syncedParentSeq
        self.parentLatestSeq = parentLatestSeq
        self.warm = warm
        self.effectiveProvider = effectiveProvider
        self.effectiveModel = effectiveModel
    }
}

// MARK: - FIM Inline Autocomplete Wire Protocol (`crates/orbit-protocol/src/workspace.rs` `InlineEditInput`)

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

    /// Slices the trailing UTF-8 window of `text` strictly `<= maxBytes` without splitting Unicode scalars.
    public static func sliceTrailingUtf8Bytes(_ text: String, maxBytes: Int) -> String {
        guard maxBytes > 0, !text.isEmpty else { return "" }
        if text.utf8.count <= maxBytes {
            return text
        }
        let scalars = text.unicodeScalars
        var idx = scalars.endIndex
        var bytes = 0
        while idx > scalars.startIndex {
            let prev = scalars.index(before: idx)
            let scalarBytes = scalars[prev].utf8.count
            if bytes + scalarBytes > maxBytes {
                break
            }
            bytes += scalarBytes
            idx = prev
        }
        return String(scalars[idx..<scalars.endIndex])
    }

    /// Slices the leading UTF-8 window of `text` strictly `<= maxBytes` without splitting Unicode scalars.
    public static func sliceLeadingUtf8Bytes(_ text: String, maxBytes: Int) -> String {
        guard maxBytes > 0, !text.isEmpty else { return "" }
        if text.utf8.count <= maxBytes {
            return text
        }
        let scalars = text.unicodeScalars
        var idx = scalars.startIndex
        var bytes = 0
        while idx < scalars.endIndex {
            let scalarBytes = scalars[idx].utf8.count
            if bytes + scalarBytes > maxBytes {
                break
            }
            bytes += scalarBytes
            idx = scalars.index(after: idx)
        }
        return String(scalars[scalars.startIndex..<idx])
    }

    /// Splits `content` at 1-based `(cursorLine, cursorCol)` (UTF-16 code-unit column matching
    /// `OrbitCodeEditorLogic.lineAndColumn(in:utf16Offset:)`, snapping cleanly to Unicode scalar
    /// boundaries) into bounded UTF-8 `(prefix, suffix)`.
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
            if scalars[idx] == "\n" {
                currentLine += 1
            }
            idx = scalars.index(after: idx)
        }

        let targetUtf16Col = clampedCol - 1
        var currentUtf16Col = 0
        while idx < scalars.endIndex && currentUtf16Col < targetUtf16Col {
            let scalar = scalars[idx]
            if scalar == "\n" || scalar == "\r" {
                break
            }
            let scalarUtf16Len = scalar.utf16.count
            if currentUtf16Col + scalarUtf16Len > targetUtf16Col {
                // `cursorCol` landed mid-surrogate; snap cleanly to the Unicode scalar start.
                break
            }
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

public struct OrbitReviewScopeViewState: Equatable, Sendable {
    public var reviewScopeRaw: String = "workingTree"
    public var showStaged: Bool = false
    public var wrapLines: Bool = false
    public var showAllFiles: Bool = false
    public var fileFilterQuery: String = ""
    public var selectedFilePath: String? = nil
    public var collapsedFilePaths: Set<String> = []
    public var commitDrawerExpanded: Bool = false
    public var commitMessageDraft: String = ""
    public var amendCommit: Bool = false

    public init() {}
}

public struct OrbitSideQuestionAttachmentDraft: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let displayName: String
    public let path: String?
    public let mimeType: String?
    public let isWorkspaceFile: Bool

    public init(
        id: String = UUID().uuidString,
        displayName: String,
        path: String? = nil,
        mimeType: String? = nil,
        isWorkspaceFile: Bool = false
    ) {
        self.id = id
        self.displayName = displayName
        self.path = path
        self.mimeType = mimeType
        self.isWorkspaceFile = isWorkspaceFile
    }
}

public struct OrbitSideQuestionModelOverride: Equatable, Hashable, Sendable {
    public var provider: String?
    public var model: String?

    public init(provider: String? = nil, model: String? = nil) {
        self.provider = provider
        self.model = model
    }

    public var isInherit: Bool {
        (provider?.isEmpty ?? true) && (model?.isEmpty ?? true)
    }
}

// MARK: - Per-Store Isolated Workbench Observable State

@MainActor
@Observable
public final class OrbitMacWorkbenchState {
    public static let maxCachedScopeEntries = 64

    public var activeGitRebaseStatus: GitRebaseStatus?
    public var activeGitPrStatus: GitPrStatus?
    public var isGitPrStatusLoading: Bool = false
    public var activeGitBranches: [OrbitGitBranchRecord] = []
    public var patrolMetadataByWorkspaceKey: [String: OrbitPatrolRunMetadata] = [:]
    public var isPatrolRunningByWorkspaceKey: [String: Bool] = [:]
    public var commitHistoryByWorkspaceKey: [String: [String]] = [:]
    public var reviewCommentsByScopeKey: [String: [OrbitReviewCommentDraft]] = [:]
    public var viewedDiffPathsByScopeKey: [String: Set<String>] = [:]
    public var reviewViewStateByScopeKey: [String: OrbitReviewScopeViewState] = [:]
    public var expandedDirsByWorkspaceKey: [String: Set<String>] = [:]
    public var artifactDetailByCacheKey: [String: FfiArtifactDetail] = [:]
    public var sideQuestionMetaByThreadKey: [String: OrbitSideQuestionThreadMeta] = [:]
    public var pendingSideQuestionContextByThreadKey: [String: String] = [:]
    public var sideQuestionPendingQuotesByThreadKey: [String: [String]] = [:]
    public var sideQuestionPendingAttachmentsByThreadKey: [String: [OrbitSideQuestionAttachmentDraft]] = [:]
    public var sideQuestionModelOverrideByThreadKey: [String: OrbitSideQuestionModelOverride] = [:]
    public var activePreviewTunnelsByKey: [String: String] = [:]
    public var gitUnstagedCountByWorkspaceKey: [String: Int] = [:]
    public var gitStagedCountByWorkspaceKey: [String: Int] = [:]
    public var untrackedFileDiffsByKey: [String: FfiDiffFile] = [:]
    public var isLaunchpadActiveByScopeKey: [String: Bool] = [:]
    public var lastFimLatencyMs: Int?
    public var lastFimSource: String?
    public var inspectorFindFocusNonce: UInt64 = 0
    public var inspectorCloseActiveTabNonce: UInt64 = 0
    public var browserReloadNonce: UInt64 = 0
    public var editorToggleEditNonce: UInt64 = 0
    public var editorSaveFileNonce: UInt64 = 0
    public var filesRevealDirectoryPath: String? = nil

    @ObservationIgnored
    var reviewViewStateOrder: [String] = []
    @ObservationIgnored
    var artifactDetailOrder: [String] = []
    @ObservationIgnored
    var pendingUntrackedDiffPathsByWorkspaceKey: [String: Set<String>] = [:]
    @ObservationIgnored
    var sideQuestionDeltaPendingByThreadKey: [String: [String: String]] = [:]
    @ObservationIgnored
    var sideQuestionFlushTaskByThreadKey: [String: Task<Void, Never>] = [:]
    @ObservationIgnored
    var sideQuestionFlushTokenByThreadKey: [String: UInt64] = [:]
    @ObservationIgnored
    var sideQuestionGenerationByThreadKey: [String: UInt64] = [:]

    public init() {}

    public func storeReviewViewState(_ state: OrbitReviewScopeViewState, forScopeKey scopeKey: String) {
        reviewViewStateByScopeKey[scopeKey] = state
        if let idx = reviewViewStateOrder.firstIndex(of: scopeKey) {
            reviewViewStateOrder.remove(at: idx)
        }
        reviewViewStateOrder.append(scopeKey)
        while reviewViewStateOrder.count > Self.maxCachedScopeEntries {
            let evicted = reviewViewStateOrder.removeFirst()
            reviewViewStateByScopeKey.removeValue(forKey: evicted)
        }
    }

    public func storeArtifactDetail(_ detail: FfiArtifactDetail, cacheKey: String) {
        artifactDetailByCacheKey[cacheKey] = detail
        if let idx = artifactDetailOrder.firstIndex(of: cacheKey) {
            artifactDetailOrder.remove(at: idx)
        }
        artifactDetailOrder.append(cacheKey)
        while artifactDetailOrder.count > Self.maxCachedScopeEntries {
            let evicted = artifactDetailOrder.removeFirst()
            artifactDetailByCacheKey.removeValue(forKey: evicted)
        }
    }

    public func cleanupScopeState(scopeKey: String) {
        isLaunchpadActiveByScopeKey.removeValue(forKey: scopeKey)
        reviewCommentsByScopeKey.removeValue(forKey: scopeKey)
        viewedDiffPathsByScopeKey.removeValue(forKey: scopeKey)
        reviewViewStateByScopeKey.removeValue(forKey: scopeKey)
        reviewViewStateOrder.removeAll(where: { $0 == scopeKey })
        let threadPrefix = "\(scopeKey)::"
        for key in Array(sideQuestionMetaByThreadKey.keys) where key.hasPrefix(threadPrefix) {
            sideQuestionMetaByThreadKey.removeValue(forKey: key)
            pendingSideQuestionContextByThreadKey.removeValue(forKey: key)
            sideQuestionPendingQuotesByThreadKey.removeValue(forKey: key)
            sideQuestionPendingAttachmentsByThreadKey.removeValue(forKey: key)
            sideQuestionModelOverrideByThreadKey.removeValue(forKey: key)
            sideQuestionFlushTaskByThreadKey.removeValue(forKey: key)?.cancel()
            sideQuestionDeltaPendingByThreadKey.removeValue(forKey: key)
        }
    }
}

@MainActor
private enum OrbitMacWorkbenchStateRegistry {
    private static let table = NSMapTable<OrbitMacAppStore, OrbitMacWorkbenchState>(
        keyOptions: [.weakMemory, .objectPointerPersonality],
        valueOptions: [.strongMemory]
    )

    static func state(for store: OrbitMacAppStore) -> OrbitMacWorkbenchState {
        if let existing = table.object(forKey: store) {
            return existing
        }
        let created = OrbitMacWorkbenchState()
        table.setObject(created, forKey: store)
        return created
    }
}

// MARK: - Private Wire Decoders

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

private struct DecodedGitBranchInfo: Decodable {
    let name: String
    let is_current: Bool?
    let upstream: String?
    let checked_out_worktree_path: String?
}

private struct DecodedGitBranchListResult: Decodable {
    let branches: [DecodedGitBranchInfo]
}

private struct DecodedRemotePreviewTunnelView: Decodable {
    let local_url: String
    let local_port: UInt16?
    let is_tunneled: Bool?
}

private struct DecodedSideQuestionStep: Decodable {
    let step_id: String
    let kind: String?
    let label: String
    let path: String?
    let command: String?
    let detail: String?
    let status: String?
}

private struct DecodedSideQuestionWriteBlock: Decodable {
    let tool_name: String
    let reason: String
}

private struct DecodedSideQuestionEntry: Decodable {
    let entry_id: String
    let question: String
    let answer: String?
    let error: String?
    let steps: [DecodedSideQuestionStep]?
    let write_blocks: [DecodedSideQuestionWriteBlock]?
}

private struct DecodedSideQuestionThreadView: Decodable {
    let strategy: String?
    let synced_parent_seq: UInt64?
    let parent_latest_seq: UInt64?
    let warm: Bool?
    let provider: String?
    let model: String?
    let entries: [DecodedSideQuestionEntry]?
}

private struct DecodedPromoteAgentStub: Decodable {
    let agent_id: String
}

private struct DecodedPromoteSideQuestionResult: Decodable {
    let agent: DecodedPromoteAgentStub
}

private struct DecodedInlineEditResultMeta: Decodable {
    let completion: String?
    let latency_ms: Int?
    let source: String?
}

// MARK: - OrbitMacAppStore Workbench Actions

extension OrbitMacAppStore {
    public var workbench: OrbitMacWorkbenchState {
        OrbitMacWorkbenchStateRegistry.state(for: self)
    }

    public var desktopBridge: OrbitDesktopCore? {
        session?.desktop
    }

    public var activeWorkspaceId: String? {
        activeAgent?.workspaceId
    }

    public func workspaceStorageKey(hostId: String? = nil, cwd: String? = nil) -> String {
        let hid = hostId ?? fleet.selectedHostId ?? fleet.hosts.first?.hostId ?? ""
        let resolvedCwd = cwd ?? activeCwd
        return "\(hid)::\(resolvedCwd)"
    }

    private func resolvedWorkbenchHostId(_ explicitHostId: String? = nil) -> String? {
        if let explicitHostId, !explicitHostId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return explicitHostId.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return fleet.selectedHostId ?? fleet.hosts.first?.hostId
    }

    private func resolvedCwd(hostId: String, agentId: String) -> String {
        if let wireAgentId = Self.normalizedSideQuestionWireAgentId(agentId),
           let agent = fleet.hostDetailsById[hostId]?.agents.first(where: { $0.agentId == wireAgentId }),
           !agent.cwd.isEmpty {
            return agent.cwd
        }
        return activeCwd
    }

    // MARK: - 1. FIM Inline Autocomplete (`FIM-01`, `FIM-02`)

    public func requestFimCompletion(
        path: String,
        language: String,
        content: String,
        cursorLine: Int,
        cursorCol: Int
    ) async -> String? {
        guard let desktop = session?.desktop, let hostId = resolvedWorkbenchHostId() else {
            return nil
        }
        let cwd = activeCwd
        do {
            let inputJson = try OrbitFimProtocol.buildRequestJson(
                cwd: cwd,
                path: path,
                language: language,
                content: content,
                cursorLine: cursorLine,
                cursorCol: cursorCol
            )
            let responseJson: String = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.predictInlineEditJson(hostId: hostId, inputJson: inputJson)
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

    /// Legacy compatibility wrapper delegating directly to `requestFimCompletion` with the fixed
    /// 1-based bounded UTF-8 `InlineEditInput` wire schema.
    public func requestFimPrediction(
        path: String,
        content: String,
        line: Int,
        column: Int
    ) async -> String? {
        guard let raw = await requestFimCompletion(
            path: path,
            language: OrbitFimProtocol.inferLanguage(forPath: path),
            content: content,
            cursorLine: line,
            cursorCol: column
        ) else {
            return nil
        }
        return OrbitFimResponseParser.extractCompletionText(fromJson: raw) ?? raw
    }

    public func fetchFimSettings() async -> String? {
        guard let desktop = session?.desktop, let hostId = resolvedWorkbenchHostId() else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return nil
        }
        do {
            return try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.getFimConfigJson(hostId: hostId)
            }
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return nil
        }
    }

    @discardableResult
    public func updateFimSettingsJson(_ json: String) async -> Bool {
        guard let desktop = session?.desktop, let hostId = resolvedWorkbenchHostId() else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return false
        }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.updateFimConfigJson(hostId: hostId, configJson: json)
            }
            showToast(OrbitL10n.tr("Saved FIM autocomplete settings"), style: .success)
            return true
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    // MARK: - 2. Orbit PR Patrol (`PATROL-01`)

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
        let resolvedCwd = cwd ?? activeCwd
        let wsKey = "\(hid)::\(resolvedCwd)"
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

    // MARK: - 3. Full Git Review Suite (Stage, Unstage, Untracked Discard, Hunk, Commit, Push, Stash, Rebase, PR, Conflicts)

    public func refreshGitReview(staged: Bool) async {
        guard let core = session?.core, let hostId = resolvedWorkbenchHostId() else { return }
        let cwd = activeCwd
        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.fetchGitStatus(hostId: hostId, cwd: cwd)
            core.fetchGitDiff(hostId: hostId, cwd: cwd, path: nil, staged: staged)
        }
        let review = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.gitReviewForMode(hostId: hostId, cwd: cwd, path: nil, staged: staged)
        }
        if resolvedWorkbenchHostId() == hostId {
            let wsKey = "\(hostId)::\(cwd)"
            let stagedCount = review.changedFiles.filter(\.staged).count
            let unstagedCount = review.changedFiles.filter { !$0.staged || $0.untracked }.count
            workbench.gitStagedCountByWorkspaceKey[wsKey] = stagedCount
            workbench.gitUnstagedCountByWorkspaceKey[wsKey] = unstagedCount
            let liveUntrackedPaths = Set(
                review.changedFiles
                    .filter { $0.untracked || $0.status == "??" || $0.status.lowercased() == "untracked" }
                    .map(\.path)
            )
            let wsPrefix = "\(wsKey)::"
            let staleCacheKeys = workbench.untrackedFileDiffsByKey.keys.filter { key in
                guard key.hasPrefix(wsPrefix) else { return false }
                let relPath = String(key.dropFirst(wsPrefix.count))
                return !liveUntrackedPaths.contains(relPath)
            }
            for key in staleCacheKeys {
                workbench.untrackedFileDiffsByKey.removeValue(forKey: key)
            }
            if activeGitReview != review {
                activeGitReview = review
            }
            syncDerivedActiveState()
            if !staged {
                await refreshPendingUntrackedDiffsIfNeeded(hostId: hostId, cwd: cwd)
            }
        }
    }

    @discardableResult
    public func fetchUntrackedFileDiff(path: String) async -> FfiDiffFile? {
        guard let core = session?.core, let hostId = resolvedWorkbenchHostId() else { return nil }
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let cwd = activeCwd
        let wsKey = "\(hostId)::\(cwd)"
        let cacheKey = "\(wsKey)::\(trimmed)"
        workbench.pendingUntrackedDiffPathsByWorkspaceKey[wsKey, default: []].insert(trimmed)

        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.fetchGitDiff(hostId: hostId, cwd: cwd, path: trimmed, staged: false)
        }
        let review = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.gitReviewForMode(hostId: hostId, cwd: cwd, path: trimmed, staged: false)
        }
        if resolvedWorkbenchHostId() == hostId,
           OrbitPathLogic.areCanonicalPathsEqual(activeCwd, cwd),
           let matched = review.diffFiles.first(where: { $0.path == trimmed }) ?? review.diffFiles.first,
           !matched.lines.isEmpty {
            if workbench.untrackedFileDiffsByKey[cacheKey] != matched {
                workbench.untrackedFileDiffsByKey[cacheKey] = matched
            }
            return matched
        }
        return workbench.untrackedFileDiffsByKey[cacheKey]
    }

    func refreshPendingUntrackedDiffsIfNeeded(hostId: String, cwd: String) async {
        guard let core = session?.core else { return }
        let wsKey = "\(hostId)::\(cwd)"
        guard let pendingPaths = workbench.pendingUntrackedDiffPathsByWorkspaceKey[wsKey],
              !pendingPaths.isEmpty else { return }
        let untrackedNow = Set(
            (activeGitReview?.changedFiles ?? [])
                .filter { $0.untracked || $0.status == "??" || $0.status.lowercased() == "untracked" }
                .map(\.path)
        )
        let livePaths = pendingPaths.intersection(untrackedNow)
        if livePaths.isEmpty {
            workbench.pendingUntrackedDiffPathsByWorkspaceKey.removeValue(forKey: wsKey)
            return
        }
        workbench.pendingUntrackedDiffPathsByWorkspaceKey[wsKey] = livePaths
        let fetched: [String: FfiDiffFile] = await OrbitCoreExecutor.shared.run(lane: .utility) {
            var out: [String: FfiDiffFile] = [:]
            for relPath in livePaths {
                let rev = core.gitReviewForMode(hostId: hostId, cwd: cwd, path: relPath, staged: false)
                if let matched = rev.diffFiles.first(where: { $0.path == relPath }) ?? rev.diffFiles.first,
                   !matched.lines.isEmpty {
                    out[relPath] = matched
                }
            }
            return out
        }
        guard resolvedWorkbenchHostId() == hostId,
              OrbitPathLogic.areCanonicalPathsEqual(activeCwd, cwd) else { return }
        for (relPath, file) in fetched {
            let cacheKey = "\(wsKey)::\(relPath)"
            if workbench.untrackedFileDiffsByKey[cacheKey] != file {
                workbench.untrackedFileDiffsByKey[cacheKey] = file
            }
        }
    }

    public func refreshGitStashesAndConflicts() async {
        guard let core = session?.core, let hostId = resolvedWorkbenchHostId() else { return }
        let cwd = activeCwd
        async let stashesTask: Result<[GitStashEntry], Error> = {
            do {
                let res: GitStashListResult = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                    try core.gitStashList(hostId: hostId, cwd: cwd)
                }
                return .success(res.entries)
            } catch {
                return .failure(error)
            }
        }()
        async let conflictsTask: Result<[GitConflictFile], Error> = {
            do {
                let res: GitConflictListResult = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                    try core.gitConflicts(hostId: hostId, cwd: cwd)
                }
                return .success(res.files)
            } catch {
                return .failure(error)
            }
        }()
        async let rebaseTask: GitRebaseStatus? = {
            do {
                return try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                    try core.gitRebaseStatus(hostId: hostId, cwd: cwd)
                }
            } catch {
                return nil
            }
        }()
        let (stashesResult, conflictsResult, rebaseStatus) = await (stashesTask, conflictsTask, rebaseTask)
        if resolvedWorkbenchHostId() == hostId {
            if case let .success(stashes) = stashesResult, activeGitStashes != stashes {
                activeGitStashes = stashes
            }
            if case let .success(conflicts) = conflictsResult, activeGitConflicts != conflicts {
                activeGitConflicts = conflicts
            }
            if workbench.activeGitRebaseStatus != rebaseStatus {
                workbench.activeGitRebaseStatus = rebaseStatus
            }
        }
    }

    public func stageGitPaths(_ paths: [String], all: Bool) async {
        guard let core = session?.core, let hostId = resolvedWorkbenchHostId() else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return
        }
        let cwd = activeCwd
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.gitStagePaths(hostId: hostId, cwd: cwd, paths: paths, all: all)
            }
            showToast(all ? OrbitL10n.tr("Staged all changes") : OrbitL10n.tr("Staged file"), style: .success)
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
        }
    }

    public func gitUnstagePaths(_ paths: [String], all: Bool = false) async {
        guard let core = session?.core, let hostId = resolvedWorkbenchHostId() else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return
        }
        let cwd = activeCwd
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.gitUnstagePaths(hostId: hostId, cwd: cwd, paths: paths, all: all)
            }
            showToast(all ? OrbitL10n.tr("Unstaged all changes") : OrbitL10n.tr("Unstaged file"), style: .success)
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
        }
    }

    public func discardGitFiles(_ paths: [String], includeUntracked: Bool) async {
        guard let core = session?.core, let hostId = resolvedWorkbenchHostId() else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return
        }
        let cwd = activeCwd
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.gitDiscardFiles(
                    hostId: hostId,
                    cwd: cwd,
                    paths: paths,
                    includeUntracked: includeUntracked
                )
            }
            showToast(OrbitL10n.tr("Discarded changes"), style: .success)
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
        }
    }

    public func discardGitPaths(_ paths: [String]) async {
        let untrackedSet = Set(
            (activeGitReview?.changedFiles ?? [])
                .filter { $0.untracked || $0.status == "??" || $0.status.lowercased() == "untracked" }
                .map(\.path)
        )
        let hasUntracked = paths.contains(where: { untrackedSet.contains($0) })
        await discardGitFiles(paths, includeUntracked: hasUntracked)
    }

    @discardableResult
    public func applyGitHunkPatch(
        filePath: String,
        hunk: OrbitDiffHunk,
        reverse: Bool,
        cached: Bool
    ) async -> Bool {
        guard let desktop = session?.desktop, let hostId = resolvedWorkbenchHostId() else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return false
        }
        let cwd = activeCwd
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
            if reverse && cached {
                showToast(OrbitL10n.tr("Unstaged hunk"), style: .success)
            } else if reverse {
                showToast(OrbitL10n.tr("Discarded hunk"), style: .success)
            } else {
                showToast(OrbitL10n.tr("Staged hunk"), style: .success)
            }
            return true
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    public func generateGitCommitMessage() async -> String? {
        guard let core = session?.core, let hostId = resolvedWorkbenchHostId() else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return nil
        }
        let cwd = activeCwd
        do {
            let generated = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.gitGenerateCommitMessage(hostId: hostId, cwd: cwd)
            }
            return generated.message
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return nil
        }
    }

    @discardableResult
    public func gitCommitChanges(message: String, amend: Bool, pushAfter: Bool) async -> Bool {
        guard let core = session?.core, let hostId = resolvedWorkbenchHostId() else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return false
        }
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            showToast(OrbitL10n.tr("Commit message cannot be empty"), style: .warning)
            return false
        }
        let cwd = activeCwd
        let wsKey = "\(hostId)::\(cwd)"
        do {
            let commitResult = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.gitCommit(hostId: hostId, cwd: cwd, message: trimmed, amend: amend)
            }
            var history = workbench.commitHistoryByWorkspaceKey[wsKey] ?? []
            history.removeAll { $0 == trimmed }
            history.append(trimmed)
            if history.count > 25 {
                history.removeFirst(history.count - 25)
            }
            workbench.commitHistoryByWorkspaceKey[wsKey] = history

            if pushAfter {
                _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.gitPush(hostId: hostId, cwd: cwd, remote: nil, branch: nil, setUpstream: true)
                }
                showToast(
                    OrbitL10n.fmt("Committed %@ and pushed", commitResult.shortSha),
                    style: .success
                )
            } else {
                showToast(
                    amend
                        ? OrbitL10n.fmt("Amended commit %@", commitResult.shortSha)
                        : OrbitL10n.fmt("Committed %@", commitResult.shortSha),
                    style: .success
                )
            }
            return true
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    @discardableResult
    public func commitStagedChanges(message: String) async -> Bool {
        await gitCommitChanges(message: message, amend: false, pushAfter: false)
    }

    @discardableResult
    public func gitPushCurrentBranch(setUpstream: Bool = true) async -> Bool {
        guard let core = session?.core, let hostId = resolvedWorkbenchHostId() else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return false
        }
        let cwd = activeCwd
        do {
            let result = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.gitPush(hostId: hostId, cwd: cwd, remote: nil, branch: nil, setUpstream: setUpstream)
            }
            showToast(OrbitL10n.fmt("Pushed %@ to %@", result.branch, result.remote), style: .success)
            await refreshGitReview(staged: activeGitReview?.staged ?? false)
            return true
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    public func fetchGitStashes() async {
        guard let core = session?.core, let hostId = resolvedWorkbenchHostId() else { return }
        let cwd = activeCwd
        do {
            let result = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.gitStashList(hostId: hostId, cwd: cwd)
            }
            if resolvedWorkbenchHostId() == hostId, activeGitStashes != result.entries {
                activeGitStashes = result.entries
            }
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
        }
    }

    public func gitStashPush(message: String?, includeUntracked: Bool) async {
        guard let core = session?.core, let hostId = resolvedWorkbenchHostId() else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return
        }
        let cwd = activeCwd
        let cleanMsg = message?.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.gitStashSave(
                    hostId: hostId,
                    cwd: cwd,
                    message: cleanMsg?.isEmpty == false ? cleanMsg : nil,
                    includeUntracked: includeUntracked
                )
            }
            showToast(OrbitL10n.tr("Saved changes to stash"), style: .success)
            await refreshGitStashesAndConflicts()
            await refreshGitReview(staged: false)
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
        }
    }

    public func gitStashPopOrApply(stashRef: String, drop: Bool, expectedOid: String? = nil) async {
        guard let core = session?.core, let hostId = resolvedWorkbenchHostId() else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return
        }
        let cwd = activeCwd
        let oid = expectedOid ?? activeGitStashes.first(where: { $0.stashRef == stashRef })?.oid
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                if drop {
                    try core.gitStashPop(hostId: hostId, cwd: cwd, stashRef: stashRef, expectedOid: oid)
                } else {
                    try core.gitStashApply(hostId: hostId, cwd: cwd, stashRef: stashRef, expectedOid: oid)
                }
            }
            showToast(
                drop
                    ? "\(OrbitL10n.tr("Popped")) \(stashRef)"
                    : "\(OrbitL10n.tr("Applied")) \(stashRef)",
                style: .success
            )
            await refreshGitStashesAndConflicts()
            await refreshGitReview(staged: false)
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
        }
    }

    public func gitStashDrop(stashRef: String, expectedOid: String? = nil) async {
        guard let core = session?.core, let hostId = resolvedWorkbenchHostId() else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return
        }
        let cwd = activeCwd
        let oid = expectedOid ?? activeGitStashes.first(where: { $0.stashRef == stashRef })?.oid
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.gitStashDrop(hostId: hostId, cwd: cwd, stashRef: stashRef, expectedOid: oid)
            }
            showToast("\(OrbitL10n.tr("Dropped")) \(stashRef)", style: .success)
            await refreshGitStashesAndConflicts()
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
        }
    }

    public func popGitStash(_ entry: GitStashEntry) async {
        await gitStashPopOrApply(stashRef: entry.stashRef, drop: true, expectedOid: entry.oid)
    }

    public func gitRebaseOnto(baseRef: String) async {
        guard let core = session?.core, let hostId = resolvedWorkbenchHostId() else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return
        }
        let target = baseRef.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else {
            showToast(OrbitL10n.tr("Specify a target branch or ref"), style: .warning)
            return
        }
        let cwd = activeCwd
        do {
            let outcome = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.gitRebaseStart(hostId: hostId, cwd: cwd, ontoRef: target)
            }
            workbench.activeGitRebaseStatus = outcome.status
            showToast(outcome.summary.isEmpty ? OrbitL10n.fmt("Rebased onto %@", target) : outcome.summary, style: outcome.status.conflictedFiles.isEmpty ? .success : .warning)
            await refreshGitStashesAndConflicts()
            await refreshGitReview(staged: false)
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
        }
    }

    @discardableResult
    public func fetchGitBranches() async -> [OrbitGitBranchRecord] {
        guard let desktop = session?.desktop, let hostId = resolvedWorkbenchHostId() else { return [] }
        let cwd = activeCwd
        do {
            let json = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.gitListBranchesJson(hostId: hostId, cwd: cwd)
            }
            guard let data = json.data(using: .utf8) else { return [] }
            let decoded = try JSONDecoder().decode(DecodedGitBranchListResult.self, from: data)
            let mapped = decoded.branches.map {
                OrbitGitBranchRecord(
                    name: $0.name,
                    isCurrent: $0.is_current ?? false,
                    upstream: $0.upstream,
                    worktreePath: $0.checked_out_worktree_path
                )
            }
            if resolvedWorkbenchHostId() == hostId {
                workbench.activeGitBranches = mapped
            }
            return mapped
        } catch {
            lastActionError = error.localizedDescription
            return workbench.activeGitBranches
        }
    }

    @discardableResult
    public func checkoutGitBranch(
        branch: String,
        create: Bool = false,
        startPoint: String? = nil
    ) async -> Bool {
        guard let desktop = session?.desktop, let hostId = resolvedWorkbenchHostId() else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return false
        }
        let trimmed = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let cwd = activeCwd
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
            showToast(
                create
                    ? OrbitL10n.fmt("Created & switched to %@", trimmed)
                    : OrbitL10n.fmt("Switched to branch %@", trimmed),
                style: .success
            )
            await fetchGitBranches()
            await refreshGitReview(staged: false)
            return true
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    public func readWorkspaceFileText(path: String) async -> String? {
        guard let core = session?.core, let hostId = resolvedWorkbenchHostId() else { return nil }
        let cwd = activeCwd
        let cacheKey = Self.filePreviewCacheKey(hostId: hostId, cwd: cwd, path: path)
        if let cached = ui.filePreviewsByKey[cacheKey], !cached.content.isEmpty {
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

    public func queryLspDocumentSymbolsJson(
        path: String,
        query: String = "",
        limit: UInt32 = 120
    ) async -> String? {
        guard let desktop = session?.desktop, let hostId = resolvedWorkbenchHostId() else { return nil }
        let cwd = activeCwd
        do {
            return try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.lspQuerySymbolsJson(
                    hostId: hostId,
                    cwd: cwd,
                    query: query,
                    path: path,
                    limit: limit
                )
            }
        } catch {
            return nil
        }
    }

    @discardableResult
    public func fetchGitPrStatus() async -> FfiPrStatusView? {
        guard let core = session?.core, let hostId = resolvedWorkbenchHostId() else { return nil }
        let cwd = activeCwd
        workbench.isGitPrStatusLoading = true
        defer { workbench.isGitPrStatusLoading = false }
        do {
            let status = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.gitPrStatus(hostId: hostId, cwd: cwd)
            }
            if resolvedWorkbenchHostId() == hostId {
                workbench.activeGitPrStatus = status
            }
            return status
        } catch {
            lastActionError = error.localizedDescription
            return nil
        }
    }

    @discardableResult
    public func createPullRequest(
        title: String,
        body: String,
        baseBranch: String?,
        draft: Bool
    ) async -> Bool {
        guard let core = session?.core, let hostId = resolvedWorkbenchHostId() else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return false
        }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else {
            showToast(OrbitL10n.tr("Pull request title is required"), style: .warning)
            return false
        }
        let cwd = activeCwd
        let cleanBase = baseBranch?.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let created = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.gitCreatePr(
                    hostId: hostId,
                    cwd: cwd,
                    title: cleanTitle,
                    body: body,
                    base: cleanBase?.isEmpty == false ? cleanBase : nil,
                    draft: draft
                )
            }
            let scopeKey = "\(hostId)::\(cwd)"
            var existing = ui.sessionCreatedPrsByScope[scopeKey] ?? []
            let repoName = Self.extractRepoSlug(fromPrUrl: created.url)
            let entry = FfiSessionPullRequest(
                url: created.url,
                number: created.number ?? 0,
                repo: repoName,
                title: created.title.isEmpty ? cleanTitle : created.title,
                lastSeq: activeStageStore?.latestSeq ?? 0
            )
            existing.removeAll { $0.url == entry.url || (entry.number > 0 && $0.number == entry.number) }
            existing.insert(entry, at: 0)
            ui.sessionCreatedPrsByScope[scopeKey] = existing

            let label = created.number.map { "PR #\($0)" } ?? OrbitL10n.tr("Pull Request")
            showToast(
                OrbitL10n.fmt("Created %@", label),
                style: .success,
                actionLabel: OrbitL10n.tr("Open PR"),
                actionKind: .openExternalURL(created.url),
                durationSeconds: 6.0
            )
            _ = await fetchGitPrStatus()
            return true
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    private static func extractRepoSlug(fromPrUrl rawUrl: String) -> String {
        guard let comps = URLComponents(string: rawUrl) else { return "" }
        let parts = comps.path.split(separator: "/").map(String.init)
        if parts.count >= 2 {
            return "\(parts[0])/\(parts[1])"
        }
        return comps.host ?? ""
    }

    public func fetchGitConflictDetail(path: String) async -> FfiGitConflictContent? {
        guard let core = session?.core, let hostId = resolvedWorkbenchHostId() else { return nil }
        let cwd = activeCwd
        do {
            let result = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.gitConflicts(hostId: hostId, cwd: cwd)
            }
            if resolvedWorkbenchHostId() == hostId {
                activeGitConflicts = result.files
            }
            return result.files.first(where: { $0.path == path })
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return nil
        }
    }

    @discardableResult
    public func resolveGitConflictBlock(
        path: String,
        blockIndex: UInt32?,
        resolution: GitConflictResolution,
        autoStage: Bool = true,
        expectedSha256: String? = nil
    ) async -> Bool {
        guard let core = session?.core, let hostId = resolvedWorkbenchHostId() else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return false
        }
        let cwd = activeCwd
        do {
            let result = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.gitResolveConflict(
                    hostId: hostId,
                    cwd: cwd,
                    path: path,
                    blockIndex: blockIndex,
                    resolution: resolution,
                    autoStage: autoStage,
                    expectedSha256: expectedSha256
                )
            }
            showToast(
                result.summary.isEmpty
                    ? OrbitL10n.fmt("Resolved %@", OrbitPathLogic.basename(path))
                    : result.summary,
                style: .success
            )
            await refreshGitStashesAndConflicts()
            await refreshGitReview(staged: activeGitReview?.staged ?? false)
            return true
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    @discardableResult
    public func resolveGitConflictWithContent(
        path: String,
        resolvedContent: String,
        expectedBaseHash: String?
    ) async -> Bool {
        await resolveGitConflictBlock(
            path: path,
            blockIndex: nil,
            resolution: .manualContent(content: resolvedContent),
            autoStage: true,
            expectedSha256: expectedBaseHash
        )
    }

    @discardableResult
    public func fetchGitRebaseStatus() async -> GitRebaseStatus? {
        guard let core = session?.core, let hostId = resolvedWorkbenchHostId() else { return nil }
        let cwd = activeCwd
        do {
            let status = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.gitRebaseStatus(hostId: hostId, cwd: cwd)
            }
            if resolvedWorkbenchHostId() == hostId {
                workbench.activeGitRebaseStatus = status
            }
            return status
        } catch {
            lastActionError = error.localizedDescription
            return nil
        }
    }

    public func gitContinueOrAbortRebase(abort: Bool) async {
        guard let core = session?.core, let hostId = resolvedWorkbenchHostId() else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return
        }
        let cwd = activeCwd
        do {
            let outcome = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                if abort {
                    try core.gitRebaseAbort(hostId: hostId, cwd: cwd)
                } else {
                    try core.gitRebaseContinue(hostId: hostId, cwd: cwd)
                }
            }
            workbench.activeGitRebaseStatus = outcome.status
            showToast(
                outcome.summary.isEmpty
                    ? (abort ? OrbitL10n.tr("Aborted rebase") : OrbitL10n.tr("Continued rebase"))
                    : outcome.summary,
                style: .success
            )
            await refreshGitStashesAndConflicts()
            await refreshGitReview(staged: false)
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
        }
    }

    public func gitSkipRebaseStep(expectedStep: UInt32? = nil) async {
        guard let core = session?.core, let hostId = resolvedWorkbenchHostId() else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return
        }
        let cwd = activeCwd
        do {
            let outcome = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.gitRebaseSkip(hostId: hostId, cwd: cwd, expectedStep: expectedStep)
            }
            workbench.activeGitRebaseStatus = outcome.status
            showToast(
                outcome.summary.isEmpty ? OrbitL10n.tr("Skipped rebase commit") : outcome.summary,
                style: .info
            )
            await refreshGitStashesAndConflicts()
            await refreshGitReview(staged: false)
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
        }
    }

    // MARK: - 4. Files Explorer CRUD, ETag Save, 7-Endpoint LSP & Inline AI Edit

    @discardableResult
    public func createWorkspaceFileOrFolder(relativePath: String, isDirectory: Bool) async -> Bool {
        guard let core = session?.core, let hostId = resolvedWorkbenchHostId() else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return false
        }
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            showToast(OrbitL10n.tr("Path cannot be empty"), style: .warning)
            return false
        }
        let cwd = activeCwd
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.createWorkspaceEntry(
                    req: FfiCreateWorkspaceEntryRequest(
                        hostId: hostId,
                        cwd: cwd,
                        path: trimmed,
                        isDir: isDirectory,
                        initialContent: isDirectory ? nil : ""
                    )
                )
            }
            ensureWorkspaceFilesLoaded(force: true)
            showToast(
                isDirectory
                    ? OrbitL10n.fmt("Created folder %@", OrbitPathLogic.basename(trimmed))
                    : OrbitL10n.fmt("Created %@", OrbitPathLogic.basename(trimmed)),
                style: .success
            )
            return true
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    @discardableResult
    public func renameWorkspaceEntry(oldPath: String, newPath: String) async -> Bool {
        guard let core = session?.core, let hostId = resolvedWorkbenchHostId() else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return false
        }
        let cleanOld = oldPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanNew = newPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanOld.isEmpty, !cleanNew.isEmpty, cleanOld != cleanNew else { return false }
        let cwd = activeCwd
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.renameWorkspaceEntry(
                    req: FfiRenameWorkspaceEntryRequest(
                        hostId: hostId,
                        cwd: cwd,
                        oldPath: cleanOld,
                        newPath: cleanNew
                    )
                )
            }
            let oldKey = Self.filePreviewCacheKey(hostId: hostId, cwd: cwd, path: cleanOld)
            let newKey = Self.filePreviewCacheKey(hostId: hostId, cwd: cwd, path: cleanNew)
            ui.remapDirtyFileDrafts(fromPrefix: oldKey, toPrefix: newKey)
            ui.remapStaleFileKeys(fromPrefix: oldKey, toPrefix: newKey)
            ui.remapFilePreviews(
                fromPrefix: oldKey,
                toPrefix: newKey,
                oldRelPath: cleanOld,
                newRelPath: cleanNew
            )
            remapActiveFilePreviewAfterRename(hostId: hostId, cwd: cwd, oldPath: cleanOld, newPath: cleanNew)
            remapOpenFileViewerTabs(hostId: hostId, cwd: cwd, oldPath: cleanOld, newPath: cleanNew)
            ensureWorkspaceFilesLoaded(force: true)
            showToast(OrbitL10n.fmt("Renamed to %@", OrbitPathLogic.basename(cleanNew)), style: .success)
            return true
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    private func remapOpenFileViewerTabs(hostId: String, cwd: String, oldPath: String, newPath: String) {
        let cleanOld = oldPath.hasSuffix("/") ? String(oldPath.dropLast()) : oldPath
        let cleanNew = newPath.hasSuffix("/") ? String(newPath.dropLast()) : newPath
        guard !cleanOld.isEmpty, cleanOld != cleanNew else { return }

        let candidateScopes = Array(sidePanel.model.scopes.keys).filter { scope in
            guard scope.hostId == hostId else { return false }
            if scope == activeScope { return true }
            let scopeCwd = resolvedCwd(hostId: scope.hostId, agentId: scope.agentId)
            return OrbitPathLogic.areCanonicalPathsEqual(scopeCwd, cwd)
        }

        for scope in candidateScopes {
            let state = sidePanel.state(for: scope)
            let matchingTabs = state.tabs.filter { tab in
                guard tab.kind == .fileViewer, let target = tab.targetId else { return false }
                return target == cleanOld || target.hasPrefix(cleanOld + "/")
            }
            guard !matchingTabs.isEmpty else { continue }

            let wasOpen = state.isOpen
            let previousActiveId = state.activeTabId
            let previousSplitId = state.splitSecondaryTabId
            var remappedActiveId = previousActiveId
            var remappedSplitId = previousSplitId

            for tab in matchingTabs {
                guard let target = tab.targetId else { continue }
                let suffix = String(target.dropFirst(cleanOld.count))
                let newTarget = cleanNew + suffix
                let newTabId = "\(OrbitSidePanelTabKind.fileViewer.rawValue):\(newTarget)"
                let newTitle = OrbitPathLogic.basename(newTarget)
                let replacement = OrbitSidePanelTab(
                    id: newTabId,
                    kind: .fileViewer,
                    title: newTitle.isEmpty ? newTarget : newTitle,
                    targetId: newTarget,
                    isPinned: tab.isPinned,
                    focusLine: tab.focusLine,
                    focusEndLine: tab.focusEndLine,
                    focusColumn: tab.focusColumn,
                    focusNonce: tab.focusNonce,
                    providerSubagentId: tab.providerSubagentId,
                    parentAgentId: tab.parentAgentId,
                    threadKey: tab.threadKey
                )
                sidePanel.openTab(replacement, in: scope, source: .auto, activate: false)
                sidePanel.reorderTabs(sourceId: replacement.id, targetId: tab.id, insertAfter: true, in: scope)
                sidePanel.closeTab(id: tab.id, in: scope)
                if previousActiveId == tab.id {
                    remappedActiveId = replacement.id
                }
                if previousSplitId == tab.id {
                    remappedSplitId = replacement.id
                }
            }

            if let remappedActiveId {
                sidePanel.selectTab(id: remappedActiveId, in: scope)
            }
            if let remappedSplitId, remappedSplitId != remappedActiveId {
                sidePanel.setSplitSecondaryTab(id: remappedSplitId, in: scope)
            }
            if wasOpen {
                sidePanel.markAllTabsSeen(in: scope)
            } else {
                sidePanel.setOpen(false, in: scope)
            }
        }
    }

    @discardableResult
    public func deleteWorkspaceEntry(relativePath: String) async -> Bool {
        guard let core = session?.core, let hostId = resolvedWorkbenchHostId() else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return false
        }
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let cwd = activeCwd
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.deleteWorkspaceEntry(
                    req: FfiDeleteWorkspaceEntryRequest(
                        hostId: hostId,
                        cwd: cwd,
                        path: trimmed
                    )
                )
            }
            let key = Self.filePreviewCacheKey(hostId: hostId, cwd: cwd, path: trimmed)
            ui.removeDirtyFileDrafts(matchingPrefix: key)
            ui.removeStaleFileKeys(matchingPrefix: key)
            ui.removeFilePreviews(matchingPrefix: key)
            ensureWorkspaceFilesLoaded(force: true)
            showToast(OrbitL10n.fmt("Deleted %@", OrbitPathLogic.basename(trimmed)), style: .success)
            return true
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    public func writeWorkspaceFile(
        path: String,
        content: String,
        expectedEtag: String?
    ) async -> OrbitFileSaveOutcome {
        let outcome = await saveWorkspaceFileWithEtag(path: path, content: content, expectedEtag: expectedEtag)
        switch outcome {
        case let .success(file):
            return .saved(etag: file.etag ?? "")
        case let .failure(error):
            if case .etagConflict = error as? OrbitWorkbenchFileError {
                return .conflict(message: error.localizedDescription)
            }
            return .failed(message: error.localizedDescription)
        }
    }

    public func saveWorkspaceFileWithEtag(
        path: String,
        content: String,
        expectedEtag: String?
    ) async -> Result<FfiWorkspaceFile, Error> {
        guard let core = session?.core, let hostId = resolvedWorkbenchHostId() else {
            return .failure(OrbitWorkbenchFileError.disconnected)
        }
        let cwd = activeCwd
        do {
            let result: FfiWorkspaceFileWriteResult = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.writeWorkspaceFile(
                    req: FfiWriteWorkspaceFileRequest(
                        hostId: hostId,
                        cwd: cwd,
                        path: path,
                        content: content,
                        expectedEtag: expectedEtag,
                        force: expectedEtag == nil
                    )
                )
            }
            if let conflict = result.conflict {
                return .failure(
                    OrbitWorkbenchFileError.etagConflict(
                        currentEtag: conflict.currentEtag,
                        currentContent: conflict.currentContent
                    )
                )
            }
            let fileKey = Self.filePreviewCacheKey(hostId: hostId, cwd: cwd, path: path)
            ui.removeDirtyFileDraft(forKey: fileKey)
            ui.staleFileKeys.remove(fileKey)

            let refreshedFile: FfiWorkspaceFile = await OrbitCoreExecutor.shared.run(lane: .utility) {
                core.fetchGitStatus(hostId: hostId, cwd: cwd)
                if let reloaded = try? core.readWorkspaceFile(hostId: hostId, cwd: cwd, path: path) {
                    return reloaded
                }
                return FfiWorkspaceFile(
                    hostId: result.hostId,
                    cwd: result.cwd,
                    path: result.path,
                    resolvedPath: result.path,
                    language: OrbitFimProtocol.inferLanguage(forPath: result.path),
                    contentKind: "text",
                    mimeType: nil,
                    content: content,
                    sizeBytes: result.sizeBytes,
                    truncated: false,
                    etag: result.etag,
                    mtimeUnixMs: result.mtimeUnixMs,
                    writable: true,
                    lineEnding: content.contains("\r\n") ? "crlf" : "lf",
                    highlightedLines: [],
                    markdownBlocks: []
                )
            }
            applyFilePreviewAfterSave(refreshedFile, hostId: hostId, cwd: cwd, path: path)
            showToast("\(OrbitL10n.tr("Saved")) \(OrbitPathLogic.basename(path))", style: .success)
            return .success(refreshedFile)
        } catch {
            lastActionError = error.localizedDescription
            return .failure(error)
        }
    }

    public func fetchLspDiagnostics(path: String) async -> [OrbitEditorDiagnostic] {
        guard let json = await fetchLspDiagnosticsJson(path: path) else { return [] }
        return OrbitEditorDiagnostic.parse(fromLspJson: json)
    }

    public func fetchLspDiagnosticsJson(path: String) async -> String? {
        guard let desktop = session?.desktop, let hostId = resolvedWorkbenchHostId() else { return nil }
        let cwd = activeCwd
        do {
            return try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.lspGetDiagnosticsJson(hostId: hostId, cwd: cwd, path: path)
            }
        } catch {
            lastActionError = error.localizedDescription
            return nil
        }
    }

    public func requestLspHoverJson(
        path: String,
        line: UInt32,
        col: UInt32,
        content: String?
    ) async -> String? {
        guard let desktop = session?.desktop, let hostId = resolvedWorkbenchHostId() else { return nil }
        let cwd = activeCwd
        do {
            return try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.lspHoverJson(
                    hostId: hostId,
                    cwd: cwd,
                    path: path,
                    line: line,
                    col: col,
                    content: content
                )
            }
        } catch {
            lastActionError = error.localizedDescription
            return nil
        }
    }

    public func requestLspDefinitionJson(
        path: String,
        line: UInt32,
        col: UInt32,
        content _: String?
    ) async -> String? {
        guard let desktop = session?.desktop, let hostId = resolvedWorkbenchHostId() else { return nil }
        let cwd = activeCwd
        do {
            return try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.lspGotoDefinitionJson(
                    hostId: hostId,
                    cwd: cwd,
                    path: path,
                    line: line,
                    col: col
                )
            }
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .warning)
            return nil
        }
    }

    public func requestLspReferencesJson(
        path: String,
        line: UInt32,
        col: UInt32,
        content: String?
    ) async -> String? {
        guard let desktop = session?.desktop, let hostId = resolvedWorkbenchHostId() else { return nil }
        let cwd = activeCwd
        do {
            return try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.lspReferencesJson(
                    hostId: hostId,
                    cwd: cwd,
                    path: path,
                    line: line,
                    col: col,
                    includeDeclaration: true,
                    content: content
                )
            }
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .warning)
            return nil
        }
    }

    public func requestLspCompletionsJson(
        path: String,
        line: UInt32,
        col: UInt32,
        content: String?
    ) async -> String? {
        guard let desktop = session?.desktop, let hostId = resolvedWorkbenchHostId() else { return nil }
        let cwd = activeCwd
        do {
            return try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.lspCompletionJson(
                    hostId: hostId,
                    cwd: cwd,
                    path: path,
                    line: line,
                    col: col,
                    triggerCharacter: nil,
                    content: content
                )
            }
        } catch {
            lastActionError = error.localizedDescription
            return nil
        }
    }

    public func requestLspRenameJson(
        path: String,
        line: UInt32,
        col: UInt32,
        newName: String,
        content: String?
    ) async -> String? {
        guard let desktop = session?.desktop, let hostId = resolvedWorkbenchHostId() else { return nil }
        let cleanName = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else { return nil }
        let cwd = activeCwd
        do {
            return try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.lspRenameJson(
                    hostId: hostId,
                    cwd: cwd,
                    path: path,
                    line: line,
                    col: col,
                    newName: cleanName,
                    content: content
                )
            }
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return nil
        }
    }

    public static func extractFormattingEditJson(fromCodeActionsJson rawJson: String) -> String? {
        let trimmed = rawJson.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data) else {
            return nil
        }
        let actions: [[String: Any]]
        if let list = parsed as? [[String: Any]] {
            actions = list
        } else if let obj = parsed as? [String: Any], let list = obj["actions"] as? [[String: Any]] {
            actions = list
        } else {
            return nil
        }

        var bestCandidate: (rank: Int, edit: [String: Any])?
        for action in actions {
            let kind = (action["kind"] as? String)?.lowercased() ?? ""
            let isFormat = kind.contains("format")
            let isSource = kind.contains("source")
            guard isFormat || isSource else { continue }
            guard let edit = action["edit"] as? [String: Any],
                  let fileEdits = edit["file_edits"] as? [[String: Any]],
                  !fileEdits.isEmpty else {
                continue
            }
            let isPreferred = (action["is_preferred"] as? Bool) ?? false
            let rank = (isFormat ? 2 : 0) + (isPreferred ? 1 : 0)
            if bestCandidate == nil || rank > (bestCandidate?.rank ?? -1) {
                bestCandidate = (rank, edit)
            }
        }

        guard let edit = bestCandidate?.edit,
              let editData = try? JSONSerialization.data(withJSONObject: edit),
              let editJson = String(data: editData, encoding: .utf8) else {
            return nil
        }
        return editJson
    }

    public func requestLspFormatJson(path: String, content: String?) async -> String? {
        guard let desktop = session?.desktop, let hostId = resolvedWorkbenchHostId() else { return nil }
        let cwd = activeCwd
        let lineCount: UInt32 = {
            guard let content, !content.isEmpty else { return 1 }
            var count: UInt32 = 1
            for scalar in content.unicodeScalars where scalar == "\n" {
                if count < UInt32.max { count += 1 }
            }
            return max(1, count)
        }()
        do {
            let rawActionsJson = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.lspCodeActionJson(
                    hostId: hostId,
                    cwd: cwd,
                    path: path,
                    line: 1,
                    col: 1,
                    endLine: lineCount,
                    endCol: 1,
                    diagnosticsJson: "[]",
                    content: content
                )
            }
            return Self.extractFormattingEditJson(fromCodeActionsJson: rawActionsJson)
        } catch {
            lastActionError = error.localizedDescription
            return nil
        }
    }

    public func requestLspCodeActionsJson(
        path: String,
        line: UInt32,
        col: UInt32,
        endLine: UInt32,
        endCol: UInt32,
        diagnosticsJson: String = "[]",
        content: String?
    ) async -> String? {
        guard let desktop = session?.desktop, let hostId = resolvedWorkbenchHostId() else { return nil }
        let cwd = activeCwd
        do {
            return try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.lspCodeActionJson(
                    hostId: hostId,
                    cwd: cwd,
                    path: path,
                    line: line,
                    col: col,
                    endLine: endLine,
                    endCol: endCol,
                    diagnosticsJson: diagnosticsJson,
                    content: content
                )
            }
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .warning)
            return nil
        }
    }

    @discardableResult
    public func applyLspWorkspaceEditJson(_ editJson: String) async -> Bool {
        guard let desktop = session?.desktop, let hostId = resolvedWorkbenchHostId() else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return false
        }
        let cwd = activeCwd
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.lspApplyWorkspaceEditJson(hostId: hostId, cwd: cwd, editJson: editJson)
            }
            showToast(OrbitL10n.tr("Applied workspace refactor"), style: .success)
            return true
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    public func fetchLspServersJson() async -> String? {
        guard let desktop = session?.desktop, let hostId = resolvedWorkbenchHostId() else { return nil }
        let cwd = activeCwd
        do {
            return try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.listLspServersJson(hostId: hostId, cwd: cwd)
            }
        } catch {
            lastActionError = error.localizedDescription
            return nil
        }
    }

    @discardableResult
    public func restartLspServerJson(serverId: String) async -> Bool {
        guard let desktop = session?.desktop, let hostId = resolvedWorkbenchHostId() else { return false }
        let cwd = activeCwd
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.restartLspServerJson(hostId: hostId, cwd: cwd, serverId: serverId)
            }
            showToast(OrbitL10n.fmt("Restarted LSP server %@", serverId), style: .success)
            return true
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    public func runInlineAiEdit(
        path: String,
        selectedCode: String,
        instruction: String,
        startLine: Int,
        endLine: Int
    ) async -> String? {
        let trimmed = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let desktop = session?.desktop,
              let core = session?.core,
              let hostId = resolvedWorkbenchHostId() else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return nil
        }
        let sLine = max(1, startLine)
        let eLine = max(sLine, endLine)
        let rangeLabel = sLine == eLine ? "L\(sLine)" : "L\(sLine)-L\(eLine)"
        let lang = OrbitFimProtocol.inferLanguage(forPath: path)
        let cwd = activeCwd
        let agentId = activeScope?.agentId
        let provider = effectiveComposerProvider
        let model = effectiveComposerModelId
        let threadKey = "inline-edit-\(UUID().uuidString)"
        let entryId = UUID().uuidString

        let question = """
        Rewrite lines \(rangeLabel) of `\(path)` to satisfy this instruction:
        \(trimmed)

        Return ONLY the replacement code for those lines inside a single fenced ```\(lang) code block, with no surrounding prose or commentary.
        """
        var payload: [String: Any] = [
            "host_id": hostId,
            "cwd": cwd,
            "provider": OrbitStageFailoverLogic.wireProviderSlug(for: provider),
            "question": question,
            "force_fresh_fork": false,
            "entry_id": entryId,
            "thread_key": threadKey,
            "quotes": [
                [
                    "label": "\(path):\(rangeLabel)",
                    "content": selectedCode,
                    "path": path,
                    "start_line": sLine,
                    "end_line": eLine,
                ]
            ],
        ]
        if let wireAgentId = Self.normalizedSideQuestionWireAgentId(agentId) {
            payload["agent_id"] = wireAgentId
        }
        if let model, !model.isEmpty {
            payload["model"] = model
        }

        let reqJson: String
        do {
            let data = try JSONSerialization.data(withJSONObject: payload)
            guard let serialized = String(data: data, encoding: .utf8) else { return nil }
            reqJson = serialized
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return nil
        }

        final class InlineEditCollector: @unchecked Sendable {
            let state = OSAllocatedUnfairLock<(
                accumulated: String,
                continuation: CheckedContinuation<Result<String, Error>, Never>?,
                finished: Bool,
                requestId: String?
            )>(initialState: ("", nil, false, nil))
        }
        let collector = InlineEditCollector()

        let adapter = OrbitSideQuestionStreamAdapter { event in
            switch event {
            case let .delta(_, textDelta):
                guard !textDelta.isEmpty else { return }
                collector.state.withLock { st in
                    st.accumulated.append(textDelta)
                }
            case let .done(_, fullText, error, cancelled):
                let continuation: CheckedContinuation<Result<String, Error>, Never>? = collector.state.withLock { st in
                    guard !st.finished else { return nil }
                    st.finished = true
                    let cont = st.continuation
                    st.continuation = nil
                    if !fullText.isEmpty {
                        st.accumulated = fullText
                    }
                    return cont
                }
                if let continuation {
                    if let error, !error.isEmpty {
                        continuation.resume(returning: .failure(OrbitWorkbenchFileError.operationFailed(error)))
                    } else if cancelled {
                        continuation.resume(returning: .success(""))
                    } else {
                        let resolved = collector.state.withLock { $0.accumulated }
                        continuation.resume(returning: .success(resolved))
                    }
                }
            case .rich:
                break
            }
        }

        let outcome: Result<String, Error> = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                collector.state.withLock { st in
                    st.continuation = continuation
                }
                Task {
                    do {
                        let reqId = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                            try desktop.askSideQuestionJson(reqJson: reqJson, listener: adapter)
                        }
                        let alreadyFinished: Bool = collector.state.withLock { st in
                            st.requestId = reqId
                            return st.finished
                        }
                        if alreadyFinished {
                            do {
                                try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                                    try core.cancelSideQuestion(hostId: hostId, requestId: reqId)
                                }
                            } catch {
                                // Best-effort cancel when caller cancelled mid-RPC.
                            }
                        }
                    } catch {
                        let cont: CheckedContinuation<Result<String, Error>, Never>? = collector.state.withLock { st in
                            guard !st.finished else { return nil }
                            st.finished = true
                            let c = st.continuation
                            st.continuation = nil
                            return c
                        }
                        cont?.resume(returning: .failure(error))
                    }
                }
            }
        } onCancel: {
            let (cont, reqId): (CheckedContinuation<Result<String, Error>, Never>?, String?) = collector.state.withLock { st in
                let r = st.requestId
                guard !st.finished else { return (nil, r) }
                st.finished = true
                let c = st.continuation
                st.continuation = nil
                return (c, r)
            }
            cont?.resume(returning: .success(""))
            if let reqId {
                Task {
                    do {
                        try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                            try core.cancelSideQuestion(hostId: hostId, requestId: reqId)
                        }
                    } catch {
                        // Best-effort cancel after task cancellation.
                    }
                }
            }
        }

        switch outcome {
        case let .success(text):
            let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return cleaned.isEmpty ? nil : text
        case let .failure(error):
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return nil
        }
    }

    // MARK: - 5. Scope-Isolated Multi-Thread `/btw` Side Question (`BTW-01..04`)

    public static func normalizedSideQuestionWireAgentId(_ agentId: String?) -> String? {
        guard let raw = agentId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              raw != OrbitSessionScopeKey.draftAgentId else {
            return nil
        }
        return raw
    }

    public func sideQuestionStorageKey(hostId: String, agentId: String, threadKey: String) -> String {
        let cleanAgent = Self.normalizedSideQuestionWireAgentId(agentId) ?? ""
        let cleanThread = threadKey.trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(hostId)::\(cleanAgent)::\(cleanThread.isEmpty ? "default" : cleanThread)"
    }

    private func flushPendingScopedSideQuestionDeltas(storageKey: String) {
        guard let pending = workbench.sideQuestionDeltaPendingByThreadKey.removeValue(forKey: storageKey),
              !pending.isEmpty else { return }
        var list = ui.sideQuestionsByThreadKey[storageKey] ?? []
        var changed = false
        for (id, chunk) in pending {
            if let idx = list.firstIndex(where: { $0.id == id }) {
                list[idx].text.append(chunk)
                changed = true
            }
        }
        if changed {
            ui.sideQuestionsByThreadKey[storageKey] = list
            mirrorActiveLegacySideQuestionIfNeeded(storageKey: storageKey)
        }
    }

    func syncLegacySideQuestionMirrorForActiveScope() {
        let activeHost = resolvedWorkbenchHostId() ?? ""
        let activeAgent = Self.normalizedSideQuestionWireAgentId(activeScope?.agentId) ?? ""
        let defaultKey = sideQuestionStorageKey(hostId: activeHost, agentId: activeAgent, threadKey: "default")
        let msgs = ui.sideQuestionsByThreadKey[defaultKey] ?? []
        if sideQuestionMessages != msgs {
            sideQuestionMessages = msgs
        }
        let streaming = ui.sideQuestionStreamingByThreadKey[defaultKey] ?? false
        if isSideQuestionStreaming != streaming {
            isSideQuestionStreaming = streaming
        }
        let reqId = ui.sideQuestionRequestIdByThreadKey[defaultKey]
        if activeSideQuestionRequestId != reqId {
            activeSideQuestionRequestId = reqId
        }
    }

    private func mirrorActiveLegacySideQuestionIfNeeded(storageKey: String) {
        let activeHost = resolvedWorkbenchHostId() ?? ""
        let activeAgent = Self.normalizedSideQuestionWireAgentId(activeScope?.agentId) ?? ""
        let defaultKey = sideQuestionStorageKey(hostId: activeHost, agentId: activeAgent, threadKey: "default")
        guard storageKey == defaultKey else { return }
        syncLegacySideQuestionMirrorForActiveScope()
    }

    public func askSideQuestionScoped(
        hostId: String,
        agentId: String,
        threadKey: String,
        question: String,
        contextSnippet: String? = nil,
        providerOverride: String? = nil,
        modelOverride: String? = nil,
        attachments: [OrbitSideQuestionAttachmentDraft] = [],
        quotes explicitQuotes: [String] = [],
        forceFreshFork: Bool = false
    ) async {
        let trimmedQuestion = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuestion.isEmpty else { return }
        guard let desktop = session?.desktop, let core = session?.core else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return
        }
        let wireAgentId = Self.normalizedSideQuestionWireAgentId(agentId)
        let cleanThreadKey = threadKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedThreadKey = cleanThreadKey.isEmpty ? "default" : cleanThreadKey
        let storageKey = sideQuestionStorageKey(hostId: hostId, agentId: wireAgentId ?? "", threadKey: normalizedThreadKey)
        let cwd = resolvedCwd(hostId: hostId, agentId: wireAgentId ?? "")
        let targetAgent = wireAgentId.flatMap { aid in
            fleet.hostDetailsById[hostId]?.agents.first(where: { $0.agentId == aid })
        }
        let savedOverride = workbench.sideQuestionModelOverrideByThreadKey[storageKey]
        let resolvedProviderSlug: String = {
            if let explicit = providerOverride?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
                return explicit
            }
            if let saved = savedOverride?.provider?.trimmingCharacters(in: .whitespacesAndNewlines), !saved.isEmpty {
                return saved
            }
            let provider = targetAgent?.provider ?? effectiveComposerProvider
            return OrbitStageFailoverLogic.wireProviderSlug(for: provider)
        }()
        let resolvedModel: String? = {
            if let explicit = modelOverride?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
                return explicit
            }
            if let saved = savedOverride?.model?.trimmingCharacters(in: .whitespacesAndNewlines), !saved.isEmpty {
                return saved
            }
            return targetAgent?.model ?? effectiveComposerModelId
        }()
        let effort = targetAgent?.effort ?? effectiveComposerEffort
        let fastMode = targetAgent?.fastMode ?? effectiveComposerFastMode
        let assistantId = UUID().uuidString

        var collectedQuotes: [String] = []
        if let explicit = contextSnippet?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            collectedQuotes.append(explicit)
        }
        for q in explicitQuotes {
            let clean = q.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty && !collectedQuotes.contains(clean) {
                collectedQuotes.append(clean)
            }
        }
        if let pending = workbench.pendingSideQuestionContextByThreadKey.removeValue(forKey: storageKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !pending.isEmpty,
           !collectedQuotes.contains(pending) {
            collectedQuotes.append(pending)
        }
        if let pendingMulti = workbench.sideQuestionPendingQuotesByThreadKey.removeValue(forKey: storageKey) {
            for q in pendingMulti {
                let clean = q.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty && !collectedQuotes.contains(clean) {
                    collectedQuotes.append(clean)
                }
            }
        }

        let stagedAttachments: [OrbitSideQuestionAttachmentDraft] = {
            let pending = workbench.sideQuestionPendingAttachmentsByThreadKey.removeValue(forKey: storageKey) ?? []
            return attachments.isEmpty ? pending : (attachments + pending)
        }()

        let nextGen = (workbench.sideQuestionGenerationByThreadKey[storageKey] ?? 0) &+ 1
        workbench.sideQuestionGenerationByThreadKey[storageKey] = nextGen

        var messages = ui.sideQuestionsByThreadKey[storageKey] ?? []
        messages.append(OrbitSideQuestionMessage(isUser: true, text: trimmedQuestion))
        messages.append(OrbitSideQuestionMessage(id: assistantId, isUser: false, text: ""))
        ui.sideQuestionsByThreadKey[storageKey] = messages
        ui.sideQuestionStreamingByThreadKey[storageKey] = true
        ui.sideQuestionWriteBlockedByThreadKey.removeValue(forKey: storageKey)
        ui.sideQuestionStepsByThreadKey[storageKey] = []
        mirrorActiveLegacySideQuestionIfNeeded(storageKey: storageKey)

        let adapter = OrbitSideQuestionStreamAdapter { [weak self] event in
            Task { @MainActor [weak self] in
                guard let self,
                      self.workbench.sideQuestionGenerationByThreadKey[storageKey] == nextGen else { return }
                self.handleScopedSideQuestionEvent(
                    event,
                    storageKey: storageKey,
                    assistantId: assistantId,
                    generation: nextGen
                )
            }
        }

        var payload: [String: Any] = [
            "host_id": hostId,
            "cwd": cwd,
            "provider": resolvedProviderSlug,
            "question": trimmedQuestion,
            "force_fresh_fork": forceFreshFork,
            "entry_id": assistantId,
        ]
        if let wireAgentId {
            payload["agent_id"] = wireAgentId
        }
        if let resolvedModel, !resolvedModel.isEmpty {
            payload["model"] = resolvedModel
        }
        if let effort {
            payload["effort"] = Self.wireEffortKey(effort)
        }
        payload["fast_mode"] = fastMode
        if normalizedThreadKey != "default" {
            payload["thread_key"] = normalizedThreadKey
        }
        if !collectedQuotes.isEmpty {
            payload["quotes"] = collectedQuotes.enumerated().map { idx, snippet in
                [
                    "label": collectedQuotes.count == 1 ? "Context" : "Quote \(idx + 1)",
                    "content": snippet,
                ]
            }
        }
        if !stagedAttachments.isEmpty {
            var attachmentObjects: [[String: Any]] = []
            for item in stagedAttachments {
                var obj: [String: Any] = [
                    "display_name": item.displayName,
                    "kind": item.isWorkspaceFile ? "workspace_file" : "file",
                ]
                if let p = item.path, !p.isEmpty {
                    obj["path"] = p
                }
                if let mime = item.mimeType, !mime.isEmpty {
                    obj["mime_type"] = mime
                }
                attachmentObjects.append(obj)
            }
            payload["attachments"] = attachmentObjects
        }

        do {
            let jsonData = try JSONSerialization.data(withJSONObject: payload)
            guard let reqJson = String(data: jsonData, encoding: .utf8) else {
                throw OrbitWorkbenchFileError.operationFailed("Failed to serialize /btw request")
            }
            let reqId = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.askSideQuestionJson(reqJson: reqJson, listener: adapter)
            }
            if workbench.sideQuestionGenerationByThreadKey[storageKey] != nextGen {
                _ = try? await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.cancelSideQuestion(hostId: hostId, requestId: reqId)
                }
                return
            }
            ui.sideQuestionRequestIdByThreadKey[storageKey] = reqId
            mirrorActiveLegacySideQuestionIfNeeded(storageKey: storageKey)
        } catch {
            if workbench.sideQuestionGenerationByThreadKey[storageKey] == nextGen {
                ui.sideQuestionStreamingByThreadKey[storageKey] = false
                if var list = ui.sideQuestionsByThreadKey[storageKey],
                   let idx = list.firstIndex(where: { $0.id == assistantId }),
                   list[idx].text.isEmpty {
                    list[idx].text = error.localizedDescription
                    ui.sideQuestionsByThreadKey[storageKey] = list
                }
                mirrorActiveLegacySideQuestionIfNeeded(storageKey: storageKey)
                lastActionError = error.localizedDescription
                showToast(error.localizedDescription, style: .error)
            }
        }
    }

    private func handleScopedSideQuestionEvent(
        _ event: FfiSideQuestionEvent,
        storageKey: String,
        assistantId: String,
        generation: UInt64
    ) {
        switch event {
        case let .delta(_, textDelta):
            guard !textDelta.isEmpty else { return }
            var bucket = workbench.sideQuestionDeltaPendingByThreadKey[storageKey] ?? [:]
            bucket[assistantId, default: ""].append(textDelta)
            workbench.sideQuestionDeltaPendingByThreadKey[storageKey] = bucket

            if workbench.sideQuestionFlushTaskByThreadKey[storageKey] == nil {
                let token = (workbench.sideQuestionFlushTokenByThreadKey[storageKey] ?? 0) &+ 1
                workbench.sideQuestionFlushTokenByThreadKey[storageKey] = token
                workbench.sideQuestionFlushTaskByThreadKey[storageKey] = Task { @MainActor [weak self] in
                    do {
                        try await Task.sleep(nanoseconds: 32_000_000)
                    } catch {
                        return
                    }
                    guard let self,
                          !Task.isCancelled,
                          self.workbench.sideQuestionFlushTokenByThreadKey[storageKey] == token else { return }
                    self.workbench.sideQuestionFlushTaskByThreadKey.removeValue(forKey: storageKey)
                    self.flushPendingScopedSideQuestionDeltas(storageKey: storageKey)
                }
            }

        case let .rich(_, eventJson):
            applySideQuestionRichEvent(eventJson: eventJson, storageKey: storageKey)

        case let .done(_, fullText, error, _):
            let nextToken = (workbench.sideQuestionFlushTokenByThreadKey[storageKey] ?? 0) &+ 1
            workbench.sideQuestionFlushTokenByThreadKey[storageKey] = nextToken
            workbench.sideQuestionFlushTaskByThreadKey.removeValue(forKey: storageKey)?.cancel()
            flushPendingScopedSideQuestionDeltas(storageKey: storageKey)
            if var list = ui.sideQuestionsByThreadKey[storageKey],
               let idx = list.firstIndex(where: { $0.id == assistantId }) {
                if let error, !error.isEmpty {
                    list[idx].text = error
                } else if !fullText.isEmpty {
                    list[idx].text = fullText
                }
                ui.sideQuestionsByThreadKey[storageKey] = list
            }
            if var steps = ui.sideQuestionStepsByThreadKey[storageKey], !steps.isEmpty {
                steps = steps.map {
                    OrbitSideQuestionTraceStep(
                        id: $0.id,
                        kind: $0.kind,
                        label: $0.label,
                        detail: $0.detail,
                        isRunning: false,
                        isError: $0.isError
                    )
                }
                ui.sideQuestionStepsByThreadKey[storageKey] = steps
            }
            ui.sideQuestionStreamingByThreadKey[storageKey] = false
            ui.sideQuestionRequestIdByThreadKey.removeValue(forKey: storageKey)
            if workbench.sideQuestionGenerationByThreadKey[storageKey] == generation {
                mirrorActiveLegacySideQuestionIfNeeded(storageKey: storageKey)
            }
        }
    }

    private func applySideQuestionRichEvent(eventJson: String, storageKey: String) {
        guard let data = eventJson.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let kind = obj["kind"] as? String else {
            return
        }
        switch kind {
        case "session_meta":
            let strategy = (obj["strategy"] as? String) ?? "context_snapshot"
            let synced = (obj["synced_parent_seq"] as? NSNumber)?.uint64Value ?? 0
            let latest = (obj["parent_latest_seq"] as? NSNumber)?.uint64Value ?? 0
            let warm = (obj["warm_reused"] as? Bool) ?? true
            let provider = obj["effective_provider"] as? String
            let model = obj["effective_model"] as? String
            workbench.sideQuestionMetaByThreadKey[storageKey] = OrbitSideQuestionThreadMeta(
                strategy: strategy,
                syncedParentSeq: synced,
                parentLatestSeq: latest,
                warm: warm,
                effectiveProvider: provider,
                effectiveModel: model
            )

        case "thinking_delta":
            guard let delta = obj["text_delta"] as? String, !delta.isEmpty else { return }
            var steps = ui.sideQuestionStepsByThreadKey[storageKey] ?? []
            if let idx = steps.firstIndex(where: { $0.id == "thinking" }) {
                let prev = steps[idx]
                steps[idx] = OrbitSideQuestionTraceStep(
                    id: prev.id,
                    kind: "thinking",
                    label: OrbitL10n.tr("Thinking"),
                    detail: (prev.detail ?? "") + delta,
                    isRunning: true,
                    isError: false
                )
            } else {
                steps.append(
                    OrbitSideQuestionTraceStep(
                        id: "thinking",
                        kind: "thinking",
                        label: OrbitL10n.tr("Thinking"),
                        detail: delta,
                        isRunning: true,
                        isError: false
                    )
                )
            }
            ui.sideQuestionStepsByThreadKey[storageKey] = steps

        case "step_started", "step_updated":
            guard let stepDict = obj["step"] as? [String: Any],
                  let stepId = stepDict["step_id"] as? String,
                  let label = stepDict["label"] as? String else { return }
            let stepKind = (stepDict["kind"] as? String) ?? "tool"
            let status = ((stepDict["status"] as? String) ?? "running").lowercased()
            let detail = (stepDict["path"] as? String)
                ?? (stepDict["command"] as? String)
                ?? (stepDict["detail"] as? String)
            let updated = OrbitSideQuestionTraceStep(
                id: stepId,
                kind: stepKind,
                label: label,
                detail: detail,
                isRunning: status == "running",
                isError: status == "failed" || status == "blocked"
            )
            var steps = ui.sideQuestionStepsByThreadKey[storageKey] ?? []
            if let idx = steps.firstIndex(where: { $0.id == stepId }) {
                steps[idx] = updated
            } else {
                steps.append(updated)
            }
            ui.sideQuestionStepsByThreadKey[storageKey] = steps

        case "write_blocked":
            if let notice = obj["notice"] as? [String: Any] {
                let tool = (notice["tool_name"] as? String) ?? "write"
                let reason = (notice["reason"] as? String) ?? OrbitL10n.tr("Write action blocked in read-only /btw mode.")
                ui.sideQuestionWriteBlockedByThreadKey[storageKey] = "\(tool): \(reason)"
            }

        default:
            break
        }
    }

    public func cancelSideQuestionScoped(hostId: String, agentId: String, threadKey: String) {
        let storageKey = sideQuestionStorageKey(hostId: hostId, agentId: agentId, threadKey: threadKey)
        workbench.sideQuestionGenerationByThreadKey[storageKey] = (workbench.sideQuestionGenerationByThreadKey[storageKey] ?? 0) &+ 1
        workbench.sideQuestionFlushTokenByThreadKey[storageKey] = (workbench.sideQuestionFlushTokenByThreadKey[storageKey] ?? 0) &+ 1
        workbench.sideQuestionFlushTaskByThreadKey.removeValue(forKey: storageKey)?.cancel()
        flushPendingScopedSideQuestionDeltas(storageKey: storageKey)
        let reqId = ui.sideQuestionRequestIdByThreadKey.removeValue(forKey: storageKey)
        ui.sideQuestionStreamingByThreadKey[storageKey] = false
        mirrorActiveLegacySideQuestionIfNeeded(storageKey: storageKey)

        guard let core = session?.core, let reqId else { return }
        Task {
            do {
                try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.cancelSideQuestion(hostId: hostId, requestId: reqId)
                }
            } catch {
                await MainActor.run {
                    self.lastActionError = error.localizedDescription
                }
            }
        }
    }

    public func loadSideQuestionThread(hostId: String, agentId: String, threadKey: String) async {
        guard let desktop = session?.desktop else { return }
        let wireAgentId = Self.normalizedSideQuestionWireAgentId(agentId)
        let cleanThread = threadKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedThread = cleanThread.isEmpty ? "default" : cleanThread
        let storageKey = sideQuestionStorageKey(hostId: hostId, agentId: wireAgentId ?? "", threadKey: normalizedThread)
        let capturedGeneration = workbench.sideQuestionGenerationByThreadKey[storageKey] ?? 0
        guard ui.sideQuestionStreamingByThreadKey[storageKey] != true else { return }
        let cwd = resolvedCwd(hostId: hostId, agentId: wireAgentId ?? "")
        do {
            let rawJson: String? = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.getSideQuestionThreadForKeyJson(
                    hostId: hostId,
                    agentId: wireAgentId,
                    cwd: cwd,
                    threadKey: normalizedThread == "default" ? nil : normalizedThread
                )
            }
            guard (workbench.sideQuestionGenerationByThreadKey[storageKey] ?? 0) == capturedGeneration,
                  ui.sideQuestionStreamingByThreadKey[storageKey] != true else {
                return
            }
            guard let rawJson, let data = rawJson.data(using: .utf8) else {
                if ui.sideQuestionsByThreadKey[storageKey] == nil {
                    ui.sideQuestionsByThreadKey[storageKey] = []
                }
                mirrorActiveLegacySideQuestionIfNeeded(storageKey: storageKey)
                return
            }
            let decoded = try JSONDecoder().decode(DecodedSideQuestionThreadView.self, from: data)
            workbench.sideQuestionMetaByThreadKey[storageKey] = OrbitSideQuestionThreadMeta(
                strategy: decoded.strategy ?? "context_snapshot",
                syncedParentSeq: decoded.synced_parent_seq ?? 0,
                parentLatestSeq: decoded.parent_latest_seq ?? 0,
                warm: decoded.warm ?? false,
                effectiveProvider: decoded.provider,
                effectiveModel: decoded.model
            )

            var hydrated: [OrbitSideQuestionMessage] = []
            var latestSteps: [OrbitSideQuestionTraceStep] = []
            var latestWriteBlock: String?
            for entry in decoded.entries ?? [] {
                hydrated.append(
                    OrbitSideQuestionMessage(
                        id: "\(entry.entry_id)-q",
                        isUser: true,
                        text: entry.question
                    )
                )
                let answerText = (entry.error?.isEmpty == false ? entry.error : nil) ?? (entry.answer ?? "")
                hydrated.append(
                    OrbitSideQuestionMessage(
                        id: entry.entry_id,
                        isUser: false,
                        text: answerText
                    )
                )
                if let entrySteps = entry.steps, !entrySteps.isEmpty {
                    latestSteps = entrySteps.map { step in
                        let status = (step.status ?? "completed").lowercased()
                        return OrbitSideQuestionTraceStep(
                            id: step.step_id,
                            kind: step.kind ?? "tool",
                            label: step.label,
                            detail: step.path ?? step.command ?? step.detail,
                            isRunning: status == "running",
                            isError: status == "failed" || status == "blocked"
                        )
                    }
                }
                if let lastBlock = entry.write_blocks?.last {
                    latestWriteBlock = "\(lastBlock.tool_name): \(lastBlock.reason)"
                }
            }
            ui.sideQuestionsByThreadKey[storageKey] = hydrated
            if !latestSteps.isEmpty {
                ui.sideQuestionStepsByThreadKey[storageKey] = latestSteps
            }
            if let latestWriteBlock {
                ui.sideQuestionWriteBlockedByThreadKey[storageKey] = latestWriteBlock
            } else {
                ui.sideQuestionWriteBlockedByThreadKey.removeValue(forKey: storageKey)
            }
            mirrorActiveLegacySideQuestionIfNeeded(storageKey: storageKey)
        } catch {
            lastActionError = error.localizedDescription
        }
    }

    public func resetSideQuestionThread(hostId: String, agentId: String, threadKey: String) async {
        let wireAgentId = Self.normalizedSideQuestionWireAgentId(agentId)
        cancelSideQuestionScoped(hostId: hostId, agentId: wireAgentId ?? "", threadKey: threadKey)
        let cleanThread = threadKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedThread = cleanThread.isEmpty ? "default" : cleanThread
        let storageKey = sideQuestionStorageKey(hostId: hostId, agentId: wireAgentId ?? "", threadKey: normalizedThread)
        ui.sideQuestionsByThreadKey[storageKey] = []
        ui.sideQuestionStepsByThreadKey.removeValue(forKey: storageKey)
        ui.sideQuestionWriteBlockedByThreadKey.removeValue(forKey: storageKey)
        ui.sideQuestionStreamingByThreadKey[storageKey] = false
        workbench.pendingSideQuestionContextByThreadKey.removeValue(forKey: storageKey)
        mirrorActiveLegacySideQuestionIfNeeded(storageKey: storageKey)

        guard let desktop = session?.desktop else { return }
        let cwd = resolvedCwd(hostId: hostId, agentId: wireAgentId ?? "")
        do {
            try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.resetSideQuestionThreadForKey(
                    hostId: hostId,
                    agentId: wireAgentId,
                    cwd: cwd,
                    threadKey: normalizedThread == "default" ? nil : normalizedThread,
                    clearHistory: true
                )
            }
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
        }
    }

    public func warmSideQuestionSession(hostId: String, agentId: String) async {
        guard let core = session?.core else { return }
        let wireAgentId = Self.normalizedSideQuestionWireAgentId(agentId)
        let cwd = resolvedCwd(hostId: hostId, agentId: wireAgentId ?? "")
        let targetAgent = wireAgentId.flatMap { aid in
            fleet.hostDetailsById[hostId]?.agents.first(where: { $0.agentId == aid })
        }
        let provider = targetAgent?.provider ?? effectiveComposerProvider
        var payload: [String: Any] = [
            "host_id": hostId,
            "cwd": cwd,
            "provider": OrbitStageFailoverLogic.wireProviderSlug(for: provider),
        ]
        if let wireAgentId {
            payload["agent_id"] = wireAgentId
        }
        if let model = targetAgent?.model ?? effectiveComposerModelId, !model.isEmpty {
            payload["model"] = model
        }
        if let effort = targetAgent?.effort ?? effectiveComposerEffort {
            payload["effort"] = Self.wireEffortKey(effort)
        }
        do {
            let data = try JSONSerialization.data(withJSONObject: payload)
            guard let reqJson = String(data: data, encoding: .utf8) else { return }
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.warmSideSessionJson(reqJson: reqJson)
            }
        } catch {
            lastActionError = error.localizedDescription
        }
    }

    public func promoteSideQuestionToMainSession(
        hostId: String,
        agentId: String,
        threadKey: String,
        text: String
    ) async {
        let promoted = await promoteSideQuestionToSession(
            hostId: hostId,
            agentId: agentId,
            threadKey: threadKey,
            newWorktree: false,
            initialPrompt: text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
        )
        if !promoted, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sendPromptTextToComposer(text, autoSubmit: false)
        }
    }

    @discardableResult
    public func promoteSideQuestionToSession(
        hostId: String,
        agentId: String,
        threadKey: String,
        newWorktree: Bool,
        initialPrompt: String? = nil
    ) async -> Bool {
        guard let core = session?.core else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return false
        }
        let wireAgentId = Self.normalizedSideQuestionWireAgentId(agentId)
        let cleanThread = threadKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let cwd = resolvedCwd(hostId: hostId, agentId: wireAgentId ?? "")
        var payload: [String: Any] = [
            "host_id": hostId,
            "cwd": cwd,
            "target": ["kind": newWorktree ? "new_worktree" : "same_directory"],
        ]
        if let wireAgentId {
            payload["agent_id"] = wireAgentId
        }
        if !cleanThread.isEmpty && cleanThread != "default" {
            payload["thread_key"] = cleanThread
        }
        if let prompt = initialPrompt?.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty {
            payload["initial_prompt"] = prompt
        }
        do {
            let data = try JSONSerialization.data(withJSONObject: payload)
            guard let reqJson = String(data: data, encoding: .utf8) else { return false }
            let resultJson = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.promoteSideQuestionToSessionJson(reqJson: reqJson)
            }
            await fleet.refreshHostDetail(hostId: hostId, core: core)
            await fleet.refreshSidebar(core: core)
            if let resData = resultJson.data(using: .utf8),
               let parsed = try? JSONDecoder().decode(DecodedPromoteSideQuestionResult.self, from: resData),
               !parsed.agent.agent_id.isEmpty {
                selectSession(hostId: hostId, agentId: parsed.agent.agent_id)
            }
            showToast(
                newWorktree
                    ? OrbitL10n.tr("Promoted /btw thread to new worktree session")
                    : OrbitL10n.tr("Promoted /btw thread to full session"),
                style: .success
            )
            return true
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    /// Legacy single-arg `/btw` wrapper routed strictly through the active scope's default thread.
    public func askSideQuestion(_ question: String) {
        guard let hostId = resolvedWorkbenchHostId() else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return
        }
        let agentId = Self.normalizedSideQuestionWireAgentId(activeScope?.agentId) ?? ""
        Task { @MainActor [weak self] in
            await self?.askSideQuestionScoped(
                hostId: hostId,
                agentId: agentId,
                threadKey: "default",
                question: question,
                contextSnippet: nil
            )
        }
    }

    public func cancelActiveSideQuestion() {
        guard let hostId = resolvedWorkbenchHostId() else { return }
        let agentId = Self.normalizedSideQuestionWireAgentId(activeScope?.agentId) ?? ""
        cancelSideQuestionScoped(hostId: hostId, agentId: agentId, threadKey: "default")
    }

    public func resetSideQuestion() {
        guard let hostId = resolvedWorkbenchHostId() else { return }
        let agentId = Self.normalizedSideQuestionWireAgentId(activeScope?.agentId) ?? ""
        Task { @MainActor [weak self] in
            await self?.resetSideQuestionThread(hostId: hostId, agentId: agentId, threadKey: "default")
        }
    }

    // MARK: - 6. Multi-Slot Terminal, Board Reset, Scripts, Artifacts, Preview Tunnels & Plugins

    public func startTerminalInActiveWorkspace(slot: UInt8 = 1) {
        guard let hostId = resolvedWorkbenchHostId() else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return
        }
        let cwd = activeCwd
        activeTerminalId = "slot-\(slot)"
        Task { @MainActor [weak self] in
            _ = await self?.ensureTerminalForSlot(hostId: hostId, cwd: cwd, slot: slot)
        }
    }

    @discardableResult
    public func ensureTerminalForSlot(hostId: String, cwd: String, slot: UInt8) async -> String? {
        guard let core = session?.core else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return nil
        }
        let clampedSlot = min(max(1, slot), 250)
        if let existing = ui.terminalTabsByHost[hostId]?.first(where: { $0.slot == clampedSlot }) {
            activeTerminalId = existing.terminalId
            if let desktop = session?.desktop, !existing.terminalId.hasPrefix("slot-") {
                do {
                    _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                        try desktop.ensureTerminalSlot(hostId: hostId, terminalId: existing.terminalId)
                    }
                } catch {
                    lastActionError = error.localizedDescription
                }
            }
            return existing.terminalId
        }

        let beforeIds = Set((fleet.hostDetailsById[hostId]?.terminals ?? []).map(\.terminalId))
        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.startTerminalSlot(hostId: hostId, cwd: cwd, cols: 110, rows: 32, slot: clampedSlot)
        }
        await fleet.refreshHostDetail(hostId: hostId, core: core)

        let hostTerminals = fleet.hostDetailsById[hostId]?.terminals ?? []
        let resolvedTerm = hostTerminals.first(where: { !beforeIds.contains($0.terminalId) })
        let resolvedId = resolvedTerm?.terminalId ?? "slot-\(clampedSlot)"
        if let desktop = session?.desktop, !resolvedId.hasPrefix("slot-") {
            do {
                _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                    try desktop.ensureTerminalSlot(hostId: hostId, terminalId: resolvedId)
                }
            } catch {
                lastActionError = error.localizedDescription
            }
        }
        var tabs = ui.terminalTabsByHost[hostId] ?? []
        if !tabs.contains(where: { $0.terminalId == resolvedId || $0.slot == clampedSlot }) {
            tabs.append(
                OrbitMacTerminalTabItem(
                    hostId: hostId,
                    terminalId: resolvedId,
                    slot: clampedSlot,
                    title: resolvedTerm?.title.isEmpty == false ? (resolvedTerm?.title ?? "Shell \(clampedSlot)") : "Shell \(clampedSlot)",
                    cwd: resolvedTerm?.cwd ?? cwd,
                    isDetached: false
                )
            )
            ui.terminalTabsByHost[hostId] = tabs
        }
        activeTerminalId = resolvedId
        return resolvedId
    }

    public func resizeTerminalSession(hostId: String, terminalId: String, cols: UInt16, rows: UInt16) {
        let clampedCols = min(max(20, cols), 500)
        let clampedRows = min(max(4, rows), 200)
        let desktop = session?.desktop
        let core = session?.core
        Task { @MainActor [weak self] in
            if let desktop, !terminalId.isEmpty, !terminalId.hasPrefix("slot-") {
                do {
                    try await OrbitCoreExecutor.shared.runThrowing(lane: .userInteractive) {
                        try desktop.resizeTerminalById(
                            hostId: hostId,
                            terminalId: terminalId,
                            cols: clampedCols,
                            rows: clampedRows
                        )
                    }
                } catch {
                    self?.lastActionError = error.localizedDescription
                }
            } else if let core {
                let slotNum = UInt8(terminalId.replacingOccurrences(of: "slot-", with: "")) ?? 1
                await OrbitCoreExecutor.shared.run(lane: .userInteractive) {
                    core.resizeTerminalSlot(hostId: hostId, slot: slotNum, cols: clampedCols, rows: clampedRows)
                }
            }
        }
    }

    public func writeTerminalBytes(hostId: String, terminalId: String, data: Data) {
        guard !data.isEmpty, let desktop = session?.desktop else { return }
        Task { @MainActor [weak self] in
            do {
                if !terminalId.isEmpty && !terminalId.hasPrefix("slot-") {
                    try await OrbitCoreExecutor.shared.runThrowing(lane: .userInteractive) {
                        try desktop.writeTerminalInputByIdBytes(hostId: hostId, terminalId: terminalId, bytes: data)
                    }
                } else {
                    let slotNum = UInt8(terminalId.replacingOccurrences(of: "slot-", with: "")) ?? 1
                    try await OrbitCoreExecutor.shared.runThrowing(lane: .userInteractive) {
                        try desktop.writeTerminalInputBytes(hostId: hostId, slot: slotNum, bytes: data)
                    }
                }
            } catch {
                self?.lastActionError = error.localizedDescription
            }
        }
    }

    public func killTerminalSession(hostId: String, terminalId: String) async {
        OrbitTerminalSurfaceRegistry.shared.closeSurface(hostId: hostId, terminalId: terminalId)
        if var tabs = ui.terminalTabsByHost[hostId] {
            tabs.removeAll { $0.terminalId == terminalId }
            ui.terminalTabsByHost[hostId] = tabs
        }
        if activeTerminalId == terminalId {
            activeTerminalId = ui.terminalTabsByHost[hostId]?.first?.terminalId
        }
        guard let core = session?.core, !terminalId.isEmpty, !terminalId.hasPrefix("slot-") else { return }
        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.killTerminal(hostId: hostId, terminalId: terminalId)
        }
        await fleet.refreshHostDetail(hostId: hostId, core: core)
        showToast(OrbitL10n.tr("Killed terminal shell"), style: .info)
    }

    // MARK: - Subagent & Peer Split Helpers

    public func hydrateAuxStageStore(scope: OrbitSessionScopeKey, pinOwner: String = "aux") async {
        guard let core = session?.core, scope.isValid else { return }
        guard await OrbitCoreExecutor.shared.runCancellable(lane: .userInitiated, {
            core.openAgentTimeline(hostId: scope.hostId, agentId: scope.agentId)
            return true
        }) != nil else { return }
        guard !Task.isCancelled else { return }
        let store = stagePool.store(for: scope)
        stagePool.pin(scope, owner: pinOwner)
        await store.refreshDelta(core: core, lane: .userInitiated)
    }

    public func sendDirectMessage(to scope: OrbitSessionScopeKey, prompt: String) async {
        guard let core = session?.core, scope.isValid else { return }
        do {
            try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.sendPromptWithBehavior(
                    req: FfiSendPromptWithBehaviorRequest(
                        hostId: scope.hostId,
                        agentId: scope.agentId,
                        prompt: prompt,
                        displayPrompt: prompt,
                        badges: [],
                        behavior: .steer,
                        messageId: UUID().uuidString
                    )
                )
            }
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
        }
    }

    // MARK: - Workspace Board, Scripts, Artifacts & Preview Tunnels

    public func refreshWorkspaceBoard() async {
        guard let core = session?.core,
              let hostId = resolvedWorkbenchHostId(),
              let workspaceId = activeWorkspaceId, !workspaceId.isEmpty else { return }
        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.fetchWorkspaceBoard(hostId: hostId, workspaceId: workspaceId)
        }
        let snapshot = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.workspaceBoard(hostId: hostId, workspaceId: workspaceId)
        }
        if resolvedWorkbenchHostId() == hostId, activeWorkspaceBoard != snapshot {
            activeWorkspaceBoard = snapshot
        }
    }

    @discardableResult
    public func saveWorkspaceBoardCas(content: String) async -> Bool {
        guard let core = session?.core,
              let hostId = resolvedWorkbenchHostId(),
              let workspaceId = activeWorkspaceId, !workspaceId.isEmpty else { return false }
        let expectedRev = activeWorkspaceBoard?.revision
        do {
            let outcome = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.updateWorkspaceBoardCas(
                    req: FfiUpdateWorkspaceBoardCasRequest(
                        hostId: hostId,
                        workspaceId: workspaceId,
                        content: content,
                        section: nil,
                        expectedRevision: expectedRev,
                        updatedBy: "macos-user"
                    )
                )
            }
            if activeWorkspaceBoard != outcome.board {
                activeWorkspaceBoard = outcome.board
            }
            if outcome.conflict {
                showToast(OrbitL10n.tr("BOARD.md conflict — review changes before retrying"), style: .warning)
                return false
            } else {
                showToast(OrbitL10n.tr("Updated BOARD.md"), style: .success)
                return true
            }
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    public func resetActiveWorkspaceBoard(
        hostId: String,
        workspaceId: String,
        newGoal: String?,
        keepNotes: String?
    ) async {
        guard let core = session?.core, !workspaceId.isEmpty else {
            showToast(OrbitL10n.tr("No active mission workspace"), style: .warning)
            return
        }
        let cleanGoal = newGoal?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanNotes = keepNotes?.trimmingCharacters(in: .whitespacesAndNewlines)
        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.resetWorkspaceBoard(
                hostId: hostId,
                workspaceId: workspaceId,
                newGoal: cleanGoal?.isEmpty == false ? cleanGoal : nil,
                keepNotes: cleanNotes?.isEmpty == false ? cleanNotes : nil
            )
            core.fetchWorkspaceBoard(hostId: hostId, workspaceId: workspaceId)
        }
        let snapshot = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.workspaceBoard(hostId: hostId, workspaceId: workspaceId)
        }
        if resolvedWorkbenchHostId() == hostId, activeWorkspaceBoard != snapshot {
            activeWorkspaceBoard = snapshot
        }
        showToast(OrbitL10n.tr("Reset workspace BOARD.md"), style: .success)
    }

    public func refreshWorkspaceScripts() async {
        guard let core = session?.core,
              let hostId = resolvedWorkbenchHostId(),
              let workspaceId = activeWorkspaceId, !workspaceId.isEmpty else { return }
        do {
            let scripts: [FfiWorkspaceScriptInfo] = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.fetchWorkspaceScriptsConfirmed(hostId: hostId, workspaceId: workspaceId)
            }
            if resolvedWorkbenchHostId() == hostId, activeWorkspaceScripts != scripts {
                activeWorkspaceScripts = scripts
            }
        } catch {
            lastActionError = error.localizedDescription
        }
    }

    public func startWorkspaceScript(name: String) {
        guard let core = session?.core,
              let hostId = resolvedWorkbenchHostId(),
              let workspaceId = activeWorkspaceId, !workspaceId.isEmpty else { return }
        Task { @MainActor [weak self] in
            do {
                try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.startWorkspaceScript(hostId: hostId, workspaceId: workspaceId, scriptName: name)
                }
                self?.showToast("\(OrbitL10n.tr("Started")) \(name)", style: .success)
                await self?.refreshWorkspaceScripts()
            } catch {
                self?.lastActionError = error.localizedDescription
                self?.showToast(error.localizedDescription, style: .error)
            }
        }
    }

    public func stopWorkspaceScript(name: String) {
        guard let core = session?.core,
              let hostId = resolvedWorkbenchHostId(),
              let workspaceId = activeWorkspaceId, !workspaceId.isEmpty else { return }
        let stoppedPort = activeWorkspaceScripts.first(where: { $0.name == name })?.port
        Task { @MainActor [weak self] in
            do {
                try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.stopWorkspaceScript(hostId: hostId, workspaceId: workspaceId, scriptName: name)
                }
                if let stoppedPort {
                    _ = await self?.closeRemotePreviewTunnel(hostId: hostId, port: stoppedPort)
                }
                self?.showToast("\(OrbitL10n.tr("Stopped")) \(name)", style: .info)
                await self?.refreshWorkspaceScripts()
            } catch {
                self?.lastActionError = error.localizedDescription
                self?.showToast(error.localizedDescription, style: .error)
            }
        }
    }

    public func refreshArtifacts() async {
        guard let core = session?.core, let hostId = resolvedWorkbenchHostId() else { return }
        let wsId = activeWorkspaceId
        let agId = activeScope?.agentId
        do {
            let items: [FfiArtifactSummary] = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.listArtifacts(hostId: hostId, workspaceId: wsId, agentId: agId)
            }
            if resolvedWorkbenchHostId() == hostId, activeArtifacts != items {
                activeArtifacts = items
            }
        } catch {
            lastActionError = error.localizedDescription
        }
    }

    public func loadArtifactDetail(artifactId: String) async {
        _ = await loadArtifactDetailForTab(artifactId: artifactId, version: nil)
    }

    @discardableResult
    public func loadArtifactDetailForTab(artifactId: String, version: UInt32? = nil) async -> FfiArtifactDetail? {
        guard let core = session?.core, let hostId = resolvedWorkbenchHostId() else { return nil }
        do {
            let detail: FfiArtifactDetail = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.getArtifact(hostId: hostId, artifactId: artifactId, version: version)
            }
            let latestKey = "\(hostId)::\(artifactId)::latest"
            let versionKey = "\(hostId)::\(artifactId)::v\(detail.summary.version)"
            workbench.storeArtifactDetail(detail, cacheKey: versionKey)
            if version == nil {
                workbench.storeArtifactDetail(detail, cacheKey: latestKey)
                if resolvedWorkbenchHostId() == hostId, activeArtifactDetail != detail {
                    activeArtifactDetail = detail
                }
            }
            return detail
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return nil
        }
    }

    public func fetchHostTerminalScrollbackLines(hostId: String) async -> [String] {
        guard let core = session?.core, !hostId.isEmpty else { return [] }
        return await OrbitCoreExecutor.shared.run(lane: .utility) {
            core.terminalScrollback(hostId: hostId)
        }
    }

    public func sendImmediateMainPrompt(_ rawPrompt: String) async {
        let trimmed = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let core = session?.core, let scope = activeScope else {
            sendPromptTextToComposer(rawPrompt, autoSubmit: false)
            return
        }
        let behavior = composer.effectiveDeliveryMode.ffiBehavior
        do {
            try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.sendPromptWithBehavior(
                    req: FfiSendPromptWithBehaviorRequest(
                        hostId: scope.hostId,
                        agentId: scope.agentId,
                        prompt: trimmed,
                        displayPrompt: trimmed,
                        badges: [],
                        behavior: behavior,
                        messageId: UUID().uuidString
                    )
                )
            }
            showToast(OrbitL10n.tr("Sent to main conversation"), style: .success)
        } catch {
            sendPromptTextToComposer(trimmed, autoSubmit: false)
            showToast(error.localizedDescription, style: .error)
        }
    }

    public func openRemotePreviewTunnel(
        hostId: String,
        port: UInt16,
        proxyHost: String? = nil
    ) async -> String? {
        guard let desktop = session?.desktop else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return nil
        }
        do {
            let json = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.openRemotePreviewTunnelJson(
                    hostId: hostId,
                    targetPort: port,
                    proxyHost: proxyHost
                )
            }
            guard let data = json.data(using: .utf8) else { return nil }
            let decoded = try JSONDecoder().decode(DecodedRemotePreviewTunnelView.self, from: data)
            workbench.activePreviewTunnelsByKey["\(hostId)::\(port)"] = decoded.local_url
            return decoded.local_url
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return nil
        }
    }

    @discardableResult
    public func closeRemotePreviewTunnel(
        hostId: String,
        port: UInt16,
        proxyHost: String? = nil
    ) async -> Bool {
        guard let desktop = session?.desktop else { return false }
        do {
            let closed = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.closeRemotePreviewTunnel(hostId: hostId, targetPort: port, proxyHost: proxyHost)
            }
            workbench.activePreviewTunnelsByKey.removeValue(forKey: "\(hostId)::\(port)")
            return closed
        } catch {
            lastActionError = error.localizedDescription
            return false
        }
    }

    // MARK: - Workspace Plugins Helpers (Inspector Header Popover)

    public func refreshInstalledPluginsForActiveHost() async {
        guard let core = session?.core, let hostId = resolvedWorkbenchHostId() else { return }
        do {
            let plugins = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.listPlugins(hostId: hostId)
            }
            if resolvedWorkbenchHostId() == hostId, installedPlugins != plugins {
                installedPlugins = plugins
            }
        } catch {
            lastActionError = error.localizedDescription
        }
    }

    public func renderWorkspacePluginUiJson(
        pluginId: String,
        slot: FfiOrbitPluginUiSlot,
        actionId: String? = nil,
        payloadJson: String? = nil
    ) async -> String? {
        guard let desktop = session?.desktop, let hostId = resolvedWorkbenchHostId() else { return nil }
        let slotJson: String
        switch slot {
        case .sidePanelTab: slotJson = "\"side_panel_tab\""
        case .stageCard: slotJson = "\"stage_card\""
        case .settingsPanel: slotJson = "\"settings_panel\""
        }
        let cwd = activeCwd
        do {
            return try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.renderPluginUiJson(
                    hostId: hostId,
                    pluginId: pluginId,
                    slotJson: slotJson,
                    cwd: cwd,
                    actionId: actionId,
                    payloadJson: payloadJson
                )
            }
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return nil
        }
    }

    public func invokeWorkspacePluginOpJson(
        pluginId: String,
        op: String,
        argsJson: String = "{}"
    ) async -> String? {
        guard let desktop = session?.desktop, let hostId = resolvedWorkbenchHostId() else { return nil }
        let cwd = activeCwd
        do {
            return try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.invokePluginOpJson(
                    hostId: hostId,
                    pluginId: pluginId,
                    op: op,
                    argsJson: argsJson,
                    cwd: cwd
                )
            }
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return nil
        }
    }

    // MARK: - Cross-Workbench Navigation & Composer Handoffs

    public func attachDiffQuoteToComposer(path: String, lineRange: String, snippet: String) {
        let trimmed = snippet.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let basename = OrbitPathLogic.basename(path)
        let label = lineRange.isEmpty ? basename : "\(basename):\(lineRange)"
        addRichAttachment(
            OrbitMacRichAttachment(
                kind: .diffQuote(path: path, lineRange: lineRange, snippet: trimmed),
                displayName: label,
                referencePath: path,
                subtitle: String(trimmed.prefix(120)),
                isUploading: false
            )
        )
        showToast(OrbitL10n.fmt("Quoted %@ to Composer", label), style: .info)
    }

    public func sendPromptTextToComposer(_ prompt: String, autoSubmit: Bool = false) {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if autoSubmit, let scope = activeScope {
            Task { @MainActor [weak self] in
                await self?.sendDirectMessage(to: scope, prompt: trimmed)
            }
            showToast(OrbitL10n.tr("Sent prompt to active session"), style: .success)
            return
        }
        if composer.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            composer.text = trimmed
        } else {
            composer.text += "\n\n" + trimmed
        }
        if let core = session?.core {
            composer.schedulePersist(core: core)
        }
        publishLiveComposerDraft(immediate: true)
        showToast(OrbitL10n.tr("Added prompt to Composer"), style: .info)
    }

    public func openFileAtLocation(
        path: String,
        line: Int? = nil,
        endLine: Int? = nil,
        column: Int? = nil
    ) {
        guard let scope = activeInspectorScope else { return }
        let normalized = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return }
        let fileName = OrbitPathLogic.basename(normalized)
        let tab = OrbitSidePanelTab(
            id: "\(OrbitSidePanelTabKind.fileViewer.rawValue):\(normalized)",
            kind: .fileViewer,
            title: fileName.isEmpty ? normalized : fileName,
            targetId: normalized,
            focusLine: line,
            focusEndLine: endLine,
            focusColumn: column,
            focusNonce: UInt64(Date().timeIntervalSince1970 * 1000),
            hostId: scope.hostId,
            cwd: activeCwd
        )
        workbench.isLaunchpadActiveByScopeKey[scope.storageKey] = false
        sidePanel.openTab(tab, in: scope)
        Task { @MainActor [weak self] in
            await self?.loadFilePreview(path: normalized)
        }
    }

    public func openSideQuestionWithContext(
        title: String = OrbitL10n.tr("Side Question"),
        contextSnippet: String,
        seedQuestion: String? = nil,
        threadKey explicitThreadKey: String? = nil
    ) {
        guard let scope = activeInspectorScope else { return }
        let threadKey = (explicitThreadKey?.isEmpty == false) ? explicitThreadKey! : "default"
        let normalizedAgentId = Self.normalizedSideQuestionWireAgentId(scope.agentId) ?? ""
        let storageKey = sideQuestionStorageKey(hostId: scope.hostId, agentId: normalizedAgentId, threadKey: threadKey)
        let trimmedContext = contextSnippet.trimmingCharacters(in: .whitespacesAndNewlines)
        let tabId = threadKey == "default"
            ? OrbitSidePanelTabKind.sideQuestion.rawValue
            : "\(OrbitSidePanelTabKind.sideQuestion.rawValue):\(threadKey)"
        let tab = OrbitSidePanelTab(
            id: tabId,
            kind: .sideQuestion,
            title: title,
            targetId: nil,
            threadKey: threadKey,
            hostId: scope.hostId,
            cwd: activeCwd
        )
        workbench.isLaunchpadActiveByScopeKey[scope.storageKey] = false
        sidePanel.openTab(tab, in: scope)
        if let seed = seedQuestion?.trimmingCharacters(in: .whitespacesAndNewlines), !seed.isEmpty {
            workbench.pendingSideQuestionContextByThreadKey.removeValue(forKey: storageKey)
            Task { @MainActor [weak self] in
                await self?.askSideQuestionScoped(
                    hostId: scope.hostId,
                    agentId: normalizedAgentId,
                    threadKey: threadKey,
                    question: seed,
                    contextSnippet: trimmedContext.isEmpty ? nil : trimmedContext
                )
            }
        } else {
            if !trimmedContext.isEmpty {
                workbench.pendingSideQuestionContextByThreadKey[storageKey] = trimmedContext
                var quotes = workbench.sideQuestionPendingQuotesByThreadKey[storageKey] ?? []
                if !quotes.contains(trimmedContext) {
                    quotes.append(trimmedContext)
                    workbench.sideQuestionPendingQuotesByThreadKey[storageKey] = quotes
                }
            }
            Task { @MainActor [weak self] in
                await self?.warmSideQuestionSession(hostId: scope.hostId, agentId: normalizedAgentId)
            }
            showToast(OrbitL10n.tr("Added context to Side Question"), style: .info)
        }
    }
}
