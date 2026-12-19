import Foundation
import Observation
import os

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
    public var desktopBridge: OrbitDesktopCore? {
        session?.desktop
    }

    public static func validNonHomeCwd(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty, raw != "~" else { return nil }
        let norm = OrbitMacWorkbenchDomainStore.normalizeCwd(raw)
        guard !norm.isEmpty, norm != "~" else { return nil }
        return norm
    }

    /// Canonical workspace ID resolver across live sessions AND Draft mode:
    /// 1. Guards `cwd != nil && cwd != "~" && !cwd.isEmpty`.
    /// 2. Checks the agent's non-empty `workspaceId` on `hostId` first.
    /// 3. Falls back to matching normalized `cwd` against `fleet.hostDetailsById[hostId]?.workspaces`
    ///    (`ws.cwd` or `ws.sourceCwd`) and `fleet.sidebar` workspaces.
    public func resolveWorkspaceId(
        hostId: String?,
        agentId: String? = nil,
        cwd: String?
    ) -> String? {
        guard let hid = hostId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !hid.isEmpty else {
            return nil
        }
        let cleanAgentId = Self.normalizedSideQuestionWireAgentId(agentId)
        guard let normCwd = Self.validNonHomeCwd(cwd) else {
            return nil
        }

        if let aid = cleanAgentId {
            let scope = OrbitSessionScopeKey(hostId: hid, agentId: aid)
            if let stageWs = stagePool.existingStoreUntracked(for: scope)?.agentCard?.workspaceId,
               !stageWs.isEmpty {
                return stageWs
            }
            if let convWs = resolvedConversationWorkspaceId(hostId: hid, agentId: aid),
               !convWs.isEmpty {
                return convWs
            }
        }

        if let workspaces = fleet.hostDetailsById[hid]?.workspaces {
            let activeWorkspaces = workspaces.filter { $0.archivedAtRfc3339 == nil }
            if let exactCwd = activeWorkspaces.first(where: {
                !$0.workspaceId.isEmpty && OrbitMacWorkbenchDomainStore.normalizeCwd($0.cwd) == normCwd
            }) {
                return exactCwd.workspaceId
            }
            if let sourceMatch = activeWorkspaces.first(where: {
                !$0.workspaceId.isEmpty
                    && $0.sourceCwd.map({ OrbitMacWorkbenchDomainStore.normalizeCwd($0) == normCwd }) == true
            }) {
                return sourceMatch.workspaceId
            }
        }

        if let sidebar = fleet.sidebar {
            for project in sidebar.projects where project.hostId == hid {
                if let matched = project.workspaces.first(where: {
                    !$0.workspaceId.isEmpty && OrbitMacWorkbenchDomainStore.normalizeCwd($0.cwd) == normCwd
                }) {
                    return matched.workspaceId
                }
            }
        }
        return nil
    }

    public var activeWorkspaceId: String? {
        if let wsId = activeAgent?.workspaceId, !wsId.isEmpty {
            return wsId
        }
        if isDraftNewSession,
           let draftWs = composerParity.draftWorkspaceId,
           !draftWs.isEmpty {
            return draftWs
        }
        let hostId = activeScope?.hostId ?? activeComposerHostId
        return resolveWorkspaceId(hostId: hostId, agentId: activeScope?.agentId, cwd: activeCwd)
    }

    public func workspaceStorageKey(hostId: String? = nil, cwd: String? = nil) -> String {
        let hid = hostId ?? fleet.selectedHostId ?? fleet.hosts.first?.hostId ?? ""
        let resolvedCwd = OrbitMacWorkbenchDomainStore.normalizeCwd(cwd ?? activeCwd)
        return "\(hid)::\(resolvedCwd)"
    }

    // MARK: - Scoped Reactive Keyed Workbench Queries & Loaders (Split-Safe & Multi-Host)

    public func workspaceFiles(hostId: String?, cwd: String?) -> [String] {
        guard let hid = resolvedWorkbenchHostId(hostId),
              let normCwd = Self.validNonHomeCwd(cwd) else {
            return []
        }
        let key = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: hid, cwd: normCwd)
        if let cached = workbench.workspaceFilesByKey[key] {
            return cached
        }
        if hid == (fleet.selectedHostId ?? fleet.hosts.first?.hostId),
           OrbitPathLogic.areCanonicalPathsEqual(activeCwd, normCwd) {
            return activeWorkspaceFiles
        }
        return []
    }

    public func workspaceFilesPhase(hostId: String?, cwd: String?) -> OrbitLoadPhase {
        guard let hid = resolvedWorkbenchHostId(hostId),
              let normCwd = Self.validNonHomeCwd(cwd) else {
            return .idle
        }
        let key = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: hid, cwd: normCwd)
        return workbench.workspaceFilesPhaseByKey[key] ?? .idle
    }

    public func requestWorkspaceFiles(hostId: String?, cwd: String?, force: Bool = false) {
        guard let hid = resolvedWorkbenchHostId(hostId),
              let normCwd = Self.validNonHomeCwd(cwd) else {
            return
        }
        let key = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: hid, cwd: normCwd)
        if !force,
           workbench.workspaceFilesPhaseByKey[key] == .loaded,
           !(workbench.workspaceFilesByKey[key] ?? []).isEmpty {
            return
        }
        if !force && workbench.inFlightWorkspaceFilesKeys.contains(key) {
            return
        }
        Task { @MainActor [weak self] in
            await self?.refreshWorkspaceFilesScoped(hostId: hid, cwd: normCwd, force: force)
        }
    }

    func refreshWorkspaceFilesScoped(hostId: String, cwd: String, force: Bool) async {
        guard let core = session?.core,
              let normCwd = Self.validNonHomeCwd(cwd) else {
            return
        }
        let key = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: hostId, cwd: normCwd)
        if !force && workbench.inFlightWorkspaceFilesKeys.contains(key) {
            return
        }
        workbench.inFlightWorkspaceFilesKeys.insert(key)
        workspaceFilesLoadingKey = key
        let startGen = sessionGeneration
        if (workbench.workspaceFilesByKey[key] ?? []).isEmpty {
            workbench.workspaceFilesPhaseByKey[key] = .loading
        }
        defer {
            workbench.inFlightWorkspaceFilesKeys.remove(key)
            if workspaceFilesLoadingKey == key {
                workspaceFilesLoadingKey = nil
            }
        }

        let files: [String]? = await OrbitCoreExecutor.shared.runCancellable(lane: .utility) {
            let cached = core.workspaceFiles(hostId: hostId, cwd: normCwd)
            if force || cached.isEmpty {
                core.fetchWorkspaceFiles(hostId: hostId, cwd: normCwd)
            }
            return cached
        }
        guard let files, !Task.isCancelled, session != nil, sessionGeneration == startGen else { return }

        if workbench.workspaceFilesByKey[key] != files {
            workbench.workspaceFilesByKey[key] = files
        }
        let hostOnline: Bool = {
            guard let card = fleet.hostDetailsById[hostId]?.host ?? fleet.hosts.first(where: { $0.hostId == hostId }) else {
                return false
            }
            return card.connectionState == .onlineDirect || card.connectionState == .onlineRelay
        }()
        if !files.isEmpty || !hostOnline {
            workbench.workspaceFilesPhaseByKey[key] = .loaded
        } else {
            // Settle `.loading -> .loaded` if `GitChanged` does not fire for a genuinely empty directory.
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                guard let self,
                      self.session != nil,
                      self.sessionGeneration == startGen,
                      self.workbench.workspaceFilesPhaseByKey[key] == .loading,
                      let latestCore = self.session?.core else { return }
                let rechecked = await OrbitCoreExecutor.shared.run(lane: .utility) {
                    latestCore.workspaceFiles(hostId: hostId, cwd: normCwd)
                }
                guard self.sessionGeneration == startGen else { return }
                if self.workbench.workspaceFilesByKey[key] != rechecked {
                    self.workbench.workspaceFilesByKey[key] = rechecked
                }
                self.workbench.workspaceFilesPhaseByKey[key] = .loaded
                self.syncActiveWorkspaceFilesIfMatching(hostId: hostId, normCwd: normCwd, files: rechecked)
            }
        }
        syncActiveWorkspaceFilesIfMatching(hostId: hostId, normCwd: normCwd, files: files)
    }

    private func syncActiveWorkspaceFilesIfMatching(hostId: String, normCwd: String, files: [String]) {
        let currentHost = fleet.selectedHostId ?? fleet.hosts.first?.hostId
        guard currentHost == hostId, OrbitPathLogic.areCanonicalPathsEqual(activeCwd, normCwd) else {
            return
        }
        workspaceFilesLoadedKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: hostId, cwd: normCwd)
        if activeWorkspaceFiles != files {
            activeWorkspaceFiles = files
            workspaceFilesVersion &+= 1
        }
    }

    public func gitReview(hostId: String?, cwd: String?, staged: Bool = false) -> FfiGitReviewSnapshot? {
        guard let hid = resolvedWorkbenchHostId(hostId),
              let normCwd = Self.validNonHomeCwd(cwd) else {
            return nil
        }
        let modeKey = OrbitMacWorkbenchDomainStore.gitReviewModeCacheKey(hostId: hid, cwd: normCwd, staged: staged)
        if let cached = workbench.gitReviewByModeKey[modeKey] {
            return cached
        }
        if hid == (fleet.selectedHostId ?? fleet.hosts.first?.hostId),
           OrbitPathLogic.areCanonicalPathsEqual(activeCwd, normCwd),
           let active = activeGitReview,
           active.staged == staged {
            return active
        }
        return nil
    }

    public func gitReviewPhase(hostId: String?, cwd: String?, staged: Bool = false) -> OrbitLoadPhase {
        guard let hid = resolvedWorkbenchHostId(hostId),
              let normCwd = Self.validNonHomeCwd(cwd) else {
            return .idle
        }
        let modeKey = OrbitMacWorkbenchDomainStore.gitReviewModeCacheKey(hostId: hid, cwd: normCwd, staged: staged)
        return workbench.gitReviewPhaseByKey[modeKey] ?? .idle
    }

    public func requestGitReview(hostId: String?, cwd: String?, staged: Bool = false) {
        guard let hid = resolvedWorkbenchHostId(hostId),
              let normCwd = Self.validNonHomeCwd(cwd) else {
            return
        }
        let wsKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: hid, cwd: normCwd)
        workbench.activeGitReviewStagedByWorkspaceKey[wsKey] = staged
        Task { @MainActor [weak self] in
            await self?.refreshGitReviewScoped(hostId: hid, cwd: normCwd, staged: staged)
        }
    }

    public func workspaceBoard(hostId: String?, workspaceId: String?) -> FfiWorkspaceBoard? {
        guard let hid = resolvedWorkbenchHostId(hostId),
              let wsId = workspaceId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !wsId.isEmpty else {
            return nil
        }
        let key = OrbitMacWorkbenchDomainStore.boardCacheKey(hostId: hid, workspaceId: wsId)
        return workbench.workspaceBoardByKey[key] ?? fleet.hostDetailsById[hid]?.workspaceBoards[wsId]
    }

    public func workspaceBoardPhase(hostId: String?, workspaceId: String?) -> OrbitLoadPhase {
        guard let hid = resolvedWorkbenchHostId(hostId),
              let wsId = workspaceId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !wsId.isEmpty else {
            return .idle
        }
        let key = OrbitMacWorkbenchDomainStore.boardCacheKey(hostId: hid, workspaceId: wsId)
        if let phase = workbench.workspaceBoardPhaseByKey[key] {
            return phase
        }
        return fleet.hostDetailsById[hid]?.workspaceBoards[wsId] != nil ? .loaded : .idle
    }

    public func requestWorkspaceBoard(hostId: String?, workspaceId: String?) {
        guard let hid = resolvedWorkbenchHostId(hostId),
              let wsId = workspaceId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !wsId.isEmpty else {
            return
        }
        let key = OrbitMacWorkbenchDomainStore.boardCacheKey(hostId: hid, workspaceId: wsId)
        guard !workbench.inFlightWorkspaceBoardKeys.contains(key) else { return }
        Task { @MainActor [weak self] in
            await self?.refreshWorkspaceBoardScoped(hostId: hid, workspaceId: wsId)
        }
    }

    public static func filterWorkspacePreferredArtifacts(
        _ allArtifacts: [FfiArtifactSummary],
        workspaceId: String?
    ) -> [FfiArtifactSummary] {
        guard !allArtifacts.isEmpty else { return [] }
        if let wsId = workspaceId?.trimmingCharacters(in: .whitespacesAndNewlines), !wsId.isEmpty {
            let matching = allArtifacts.filter { $0.workspaceId == wsId }
            if !matching.isEmpty {
                return matching
            }
        }
        return allArtifacts
    }

    public func artifacts(hostId: String?, workspaceId: String? = nil) -> [FfiArtifactSummary] {
        guard let hid = resolvedWorkbenchHostId(hostId) else { return [] }
        let source = workbench.artifactsByHost[hid] ?? fleet.hostDetailsById[hid]?.artifacts ?? []
        return Self.filterWorkspacePreferredArtifacts(source, workspaceId: workspaceId)
    }

    public func requestArtifacts(hostId: String?, workspaceId: String? = nil) {
        guard let hid = resolvedWorkbenchHostId(hostId) else { return }
        guard !workbench.inFlightArtifactHosts.contains(hid) else { return }
        Task { @MainActor [weak self] in
            await self?.refreshArtifactsScoped(hostId: hid, workspaceId: workspaceId)
        }
    }

    public func workspaceScripts(hostId: String?, workspaceId: String?) -> [FfiWorkspaceScriptInfo] {
        guard let hid = resolvedWorkbenchHostId(hostId),
              let wsId = workspaceId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !wsId.isEmpty else {
            return []
        }
        let key = "\(hid)::\(wsId)"
        return workbench.workspaceScriptsByKey[key] ?? fleet.hostDetailsById[hid]?.workspaceScripts?[wsId] ?? []
    }

    public func requestWorkspaceScripts(hostId: String?, workspaceId: String?) {
        guard let hid = resolvedWorkbenchHostId(hostId),
              let wsId = workspaceId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !wsId.isEmpty else {
            return
        }
        Task { @MainActor [weak self] in
            await self?.refreshWorkspaceScriptsScoped(hostId: hid, workspaceId: wsId)
        }
    }

    // MARK: - Reactive Event Drain Projection Helpers (`GitChanged` & `HostChanged`)

    func drainGitWorkspaceInvalidations(
        _ gitWorkspaces: [OrbitCoreInvalidationBatch.GitKey: UInt64],
        core: OrbitMobileCore
    ) async {
        struct GitFetchReq: Sendable {
            let hostId: String
            let normCwd: String
            let wsKey: String
            let includeStaged: Bool
        }
        struct GitFetchOut: Sendable {
            let req: GitFetchReq
            let files: [String]
            let unstaged: FfiGitReview
            let staged: FfiGitReview?
        }

        var seenKeys = Set<String>()
        var requests: [GitFetchReq] = []
        let activeHost = fleet.selectedHostId ?? fleet.hosts.first?.hostId
        for gitKey in gitWorkspaces.keys {
            guard !gitKey.hostId.isEmpty,
                  let normCwd = Self.validNonHomeCwd(gitKey.cwd) else {
                continue
            }
            let wsKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: gitKey.hostId, cwd: normCwd)
            guard seenKeys.insert(wsKey).inserted else { continue }
            let stagedModeKey = OrbitMacWorkbenchDomainStore.gitReviewModeCacheKey(
                hostId: gitKey.hostId,
                cwd: normCwd,
                staged: true
            )
            let isActiveMatch = (activeHost == gitKey.hostId)
                && OrbitPathLogic.areCanonicalPathsEqual(activeCwd, normCwd)
            let userSelectedStaged = workbench.activeGitReviewStagedByWorkspaceKey[wsKey]
                ?? (isActiveMatch ? (activeGitReview?.staged ?? false) : false)
            let includeStaged = userSelectedStaged
                || workbench.gitReviewByModeKey[stagedModeKey] != nil
                || workbench.gitReviewPhaseByKey[stagedModeKey] == .loading
            requests.append(
                GitFetchReq(
                    hostId: gitKey.hostId,
                    normCwd: normCwd,
                    wsKey: wsKey,
                    includeStaged: includeStaged
                )
            )
        }
        guard !requests.isEmpty else { return }

        let startGen = sessionGeneration
        let outputs: [GitFetchOut] = await OrbitCoreExecutor.shared.run(lane: .utility) {
            requests.map { req in
                let files = core.workspaceFiles(hostId: req.hostId, cwd: req.normCwd)
                let unstaged = core.gitReviewForMode(hostId: req.hostId, cwd: req.normCwd, path: nil, staged: false)
                let staged = req.includeStaged
                    ? core.gitReviewForMode(hostId: req.hostId, cwd: req.normCwd, path: nil, staged: true)
                    : nil
                return GitFetchOut(req: req, files: files, unstaged: unstaged, staged: staged)
            }
        }
        guard !Task.isCancelled, session != nil, sessionGeneration == startGen else { return }

        let currentActiveHost = fleet.selectedHostId ?? fleet.hosts.first?.hostId
        for out in outputs {
            let wsKey = out.req.wsKey
            if workbench.workspaceFilesByKey[wsKey] != out.files {
                workbench.workspaceFilesByKey[wsKey] = out.files
            }
            if workbench.workspaceFilesPhaseByKey[wsKey] != .loaded {
                workbench.workspaceFilesPhaseByKey[wsKey] = .loaded
            }
            syncActiveWorkspaceFilesIfMatching(hostId: out.req.hostId, normCwd: out.req.normCwd, files: out.files)

            let unstagedKey = OrbitMacWorkbenchDomainStore.gitReviewModeCacheKey(
                hostId: out.req.hostId,
                cwd: out.req.normCwd,
                staged: false
            )
            if workbench.gitReviewByModeKey[unstagedKey] != out.unstaged {
                workbench.gitReviewByModeKey[unstagedKey] = out.unstaged
            }
            if workbench.gitReviewPhaseByKey[unstagedKey] != .loaded {
                workbench.gitReviewPhaseByKey[unstagedKey] = .loaded
            }

            if let stagedReview = out.staged {
                let stagedKey = OrbitMacWorkbenchDomainStore.gitReviewModeCacheKey(
                    hostId: out.req.hostId,
                    cwd: out.req.normCwd,
                    staged: true
                )
                if workbench.gitReviewByModeKey[stagedKey] != stagedReview {
                    workbench.gitReviewByModeKey[stagedKey] = stagedReview
                }
                if workbench.gitReviewPhaseByKey[stagedKey] != .loaded {
                    workbench.gitReviewPhaseByKey[stagedKey] = .loaded
                }
            }

            let stagedCount = out.unstaged.changedFiles.filter(\.staged).count
            let unstagedCount = out.unstaged.changedFiles.filter { !$0.staged || $0.untracked }.count
            if workbench.gitStagedCountByWorkspaceKey[wsKey] != stagedCount {
                workbench.gitStagedCountByWorkspaceKey[wsKey] = stagedCount
            }
            if workbench.gitUnstagedCountByWorkspaceKey[wsKey] != unstagedCount {
                workbench.gitUnstagedCountByWorkspaceKey[wsKey] = unstagedCount
            }
            pruneStaleUntrackedDiffs(wsKey: wsKey, review: out.unstaged)

            if currentActiveHost == out.req.hostId,
               OrbitPathLogic.areCanonicalPathsEqual(activeCwd, out.req.normCwd) {
                let selectedStaged = workbench.activeGitReviewStagedByWorkspaceKey[wsKey]
                    ?? activeGitReview?.staged
                    ?? false
                let preferred = selectedStaged ? (out.staged ?? out.unstaged) : out.unstaged
                if activeGitReview != preferred {
                    activeGitReview = preferred
                }
                syncDerivedActiveState()
                if !selectedStaged {
                    await refreshPendingUntrackedDiffsIfNeeded(hostId: out.req.hostId, cwd: out.req.normCwd)
                }
            }
        }
    }

    func syncHostWorkbenchProjections(forHostId hostId: String, core: OrbitMobileCore) async {
        guard !hostId.isEmpty else { return }
        let startGen = sessionGeneration
        let hostDetail = fleet.hostDetailsById[hostId]

        // 1. Keep ACP agents synced from `hostDetail.acpAgents` & initialize profile registry slot if unset.
        if let detail = hostDetail {
            if composerParity.acpAgentsByHost[hostId] != detail.acpAgents {
                composerParity.acpAgentsByHost[hostId] = detail.acpAgents
            }
            if composerParity.profilesByHost[hostId] == nil {
                composerParity.profilesByHost[hostId] = []
            }
        }

        // 2. Reconcile `"slot-N"` terminal placeholders on `hostId`.
        await reconcileTerminalPlaceholders(forHostId: hostId)
        guard !Task.isCancelled, session != nil, sessionGeneration == startGen else { return }

        // 3. Collect workspace IDs whose boards were loaded/requested or present on `hostDetail`.
        let hostPrefix = "\(hostId)::"
        var boardWorkspaceIds = Set<String>()
        for key in workbench.workspaceBoardByKey.keys where key.hasPrefix(hostPrefix) {
            boardWorkspaceIds.insert(String(key.dropFirst(hostPrefix.count)))
        }
        for key in workbench.workspaceBoardPhaseByKey.keys where key.hasPrefix(hostPrefix) {
            boardWorkspaceIds.insert(String(key.dropFirst(hostPrefix.count)))
        }
        if let detailBoards = hostDetail?.workspaceBoards {
            for (wsId, snap) in detailBoards where !wsId.isEmpty {
                let bKey = OrbitMacWorkbenchDomainStore.boardCacheKey(hostId: hostId, workspaceId: wsId)
                if workbench.workspaceBoardByKey[bKey] != snap {
                    workbench.workspaceBoardByKey[bKey] = snap
                }
                if workbench.workspaceBoardPhaseByKey[bKey] != .loaded {
                    workbench.workspaceBoardPhaseByKey[bKey] = .loaded
                }
                boardWorkspaceIds.insert(wsId)
            }
        }
        let activeHost = activeScope?.hostId ?? fleet.selectedHostId ?? fleet.hosts.first?.hostId
        if activeHost == hostId, let activeWs = activeWorkspaceId, !activeWs.isEmpty {
            boardWorkspaceIds.insert(activeWs)
        }
        boardWorkspaceIds.remove("")

        // 4. Sync `workspaceScriptsByKey` from `hostDetail.workspaceScripts`.
        if let scriptsMap = hostDetail?.workspaceScripts {
            for (wsId, scripts) in scriptsMap where !wsId.isEmpty {
                let sKey = "\(hostId)::\(wsId)"
                if workbench.workspaceScriptsByKey[sKey] != scripts {
                    workbench.workspaceScriptsByKey[sKey] = scripts
                }
            }
        }

        // 5. Pull boards & host-wide artifacts off `@MainActor`.
        let boardIdsToRead = Array(boardWorkspaceIds)
        let fallbackArtifacts = hostDetail?.artifacts ?? []
        let fetched: (boards: [String: FfiWorkspaceBoardSnapshot], artifacts: [FfiArtifactSummary]) =
            await OrbitCoreExecutor.shared.run(lane: .utility) {
                var boardsOut: [String: FfiWorkspaceBoardSnapshot] = [:]
                for wsId in boardIdsToRead {
                    if let snap = core.workspaceBoard(hostId: hostId, workspaceId: wsId) {
                        boardsOut[wsId] = snap
                    }
                }
                let arts = (try? core.listArtifacts(hostId: hostId, workspaceId: nil, agentId: nil)) ?? fallbackArtifacts
                return (boardsOut, arts)
            }
        guard !Task.isCancelled, session != nil, sessionGeneration == startGen else { return }

        for (wsId, snap) in fetched.boards {
            let bKey = OrbitMacWorkbenchDomainStore.boardCacheKey(hostId: hostId, workspaceId: wsId)
            if workbench.workspaceBoardByKey[bKey] != snap {
                workbench.workspaceBoardByKey[bKey] = snap
            }
            if workbench.workspaceBoardPhaseByKey[bKey] != .loaded {
                workbench.workspaceBoardPhaseByKey[bKey] = .loaded
            }
        }

        applyHostArtifactsAndInvalidateStaleDetails(hostId: hostId, allArtifacts: fetched.artifacts)
        syncActiveWorkbenchSingletonsFromCaches()
    }

    private func applyHostArtifactsAndInvalidateStaleDetails(
        hostId: String,
        allArtifacts: [FfiArtifactSummary]
    ) {
        if workbench.artifactsByHost[hostId] != allArtifacts {
            workbench.artifactsByHost[hostId] = allArtifacts
        }
        var staleOpenArtifactIds: [String] = []
        for art in allArtifacts {
            let latestKey = "\(hostId)::\(art.artifactId)::latest"
            if let cachedDetail = workbench.artifactDetailByCacheKey[latestKey],
               cachedDetail.summary.version != art.version {
                workbench.removeArtifactDetail(cacheKey: latestKey)
                if activeArtifactDetail?.summary.artifactId == art.artifactId,
                   activeArtifactDetail?.summary.version != art.version {
                    activeArtifactDetail = nil
                }
                if sidePanel.isOpen,
                   (sidePanel.activeTab?.kind == .artifacts || sidePanel.splitSecondaryTab?.kind == .artifacts) {
                    staleOpenArtifactIds.append(art.artifactId)
                }
            }
        }
        if !staleOpenArtifactIds.isEmpty {
            for artId in staleOpenArtifactIds {
                Task { @MainActor [weak self] in
                    _ = await self?.loadArtifactDetailForTab(artifactId: artId, version: nil, hostId: hostId)
                }
            }
        }
    }

    func syncActiveWorkbenchSingletonsFromCaches() {
        let hostId = activeScope?.hostId ?? fleet.selectedHostId ?? fleet.hosts.first?.hostId
        guard let hostId, !hostId.isEmpty else { return }

        if let normCwd = Self.validNonHomeCwd(activeCwd) {
            let wsKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: hostId, cwd: normCwd)
            if let cachedFiles = workbench.workspaceFilesByKey[wsKey] {
                workspaceFilesLoadedKey = wsKey
                if activeWorkspaceFiles != cachedFiles {
                    activeWorkspaceFiles = cachedFiles
                    workspaceFilesVersion &+= 1
                }
            }
            let preferStaged = workbench.activeGitReviewStagedByWorkspaceKey[wsKey] ?? false
            let modeKey = OrbitMacWorkbenchDomainStore.gitReviewModeCacheKey(
                hostId: hostId,
                cwd: normCwd,
                staged: preferStaged
            )
            if let cachedReview = workbench.gitReviewByModeKey[modeKey],
               activeGitReview != cachedReview {
                activeGitReview = cachedReview
            }
        } else {
            if activeGitReview != nil { activeGitReview = nil }
            if !activeWorkspaceFiles.isEmpty {
                activeWorkspaceFiles = []
                workspaceFilesVersion &+= 1
            }
        }

        let wsId = activeWorkspaceId
        if let wsId, !wsId.isEmpty {
            let bKey = OrbitMacWorkbenchDomainStore.boardCacheKey(hostId: hostId, workspaceId: wsId)
            let nextBoard = workbench.workspaceBoardByKey[bKey] ?? fleet.hostDetailsById[hostId]?.workspaceBoards[wsId]
            if activeWorkspaceBoard != nextBoard {
                activeWorkspaceBoard = nextBoard
            }
            let nextScripts = workbench.workspaceScriptsByKey["\(hostId)::\(wsId)"]
                ?? fleet.hostDetailsById[hostId]?.workspaceScripts?[wsId]
                ?? []
            if activeWorkspaceScripts != nextScripts {
                activeWorkspaceScripts = nextScripts
            }
        } else {
            if activeWorkspaceBoard != nil { activeWorkspaceBoard = nil }
            if !activeWorkspaceScripts.isEmpty { activeWorkspaceScripts = [] }
        }

        let hostArtifacts = workbench.artifactsByHost[hostId] ?? fleet.hostDetailsById[hostId]?.artifacts ?? []
        let nextArtifacts = Self.filterWorkspacePreferredArtifacts(hostArtifacts, workspaceId: wsId)
        if activeArtifacts != nextArtifacts {
            activeArtifacts = nextArtifacts
        }
    }

    private func pruneStaleUntrackedDiffs(wsKey: String, review: FfiGitReview) {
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
    }

    func resolvedWorkbenchHostId(_ explicitHostId: String? = nil) -> String? {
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
        guard let hostId = resolvedWorkbenchHostId(),
              let normCwd = Self.validNonHomeCwd(activeCwd) else {
            return
        }
        let wsKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: hostId, cwd: normCwd)
        workbench.activeGitReviewStagedByWorkspaceKey[wsKey] = staged
        await refreshGitReviewScoped(hostId: hostId, cwd: normCwd, staged: staged)
    }

    func refreshGitReviewScoped(hostId: String, cwd: String, staged: Bool) async {
        guard let core = session?.core,
              let normCwd = Self.validNonHomeCwd(cwd) else {
            return
        }
        let wsKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: hostId, cwd: normCwd)
        let modeKey = OrbitMacWorkbenchDomainStore.gitReviewModeCacheKey(
            hostId: hostId,
            cwd: normCwd,
            staged: staged
        )
        let startGen = sessionGeneration
        if workbench.gitReviewByModeKey[modeKey] == nil {
            workbench.gitReviewPhaseByKey[modeKey] = .loading
        }
        workbench.inFlightGitReviewModeKeys.insert(modeKey)
        defer {
            workbench.inFlightGitReviewModeKeys.remove(modeKey)
        }

        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.fetchGitStatus(hostId: hostId, cwd: normCwd)
            core.fetchGitDiff(hostId: hostId, cwd: normCwd, path: nil, staged: staged)
        }
        let review = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.gitReviewForMode(hostId: hostId, cwd: normCwd, path: nil, staged: staged)
        }
        guard !Task.isCancelled, session != nil, sessionGeneration == startGen else { return }

        if workbench.gitReviewByModeKey[modeKey] != review {
            workbench.gitReviewByModeKey[modeKey] = review
        }
        workbench.gitReviewPhaseByKey[modeKey] = .loaded

        let stagedCount = review.changedFiles.filter(\.staged).count
        let unstagedCount = review.changedFiles.filter { !$0.staged || $0.untracked }.count
        workbench.gitStagedCountByWorkspaceKey[wsKey] = stagedCount
        workbench.gitUnstagedCountByWorkspaceKey[wsKey] = unstagedCount
        pruneStaleUntrackedDiffs(wsKey: wsKey, review: review)

        if resolvedWorkbenchHostId() == hostId,
           OrbitPathLogic.areCanonicalPathsEqual(activeCwd, normCwd) {
            let selectedStaged = workbench.activeGitReviewStagedByWorkspaceKey[wsKey] ?? staged
            if selectedStaged == staged, activeGitReview != review {
                activeGitReview = review
            }
            syncDerivedActiveState()
            if !staged {
                await refreshPendingUntrackedDiffsIfNeeded(hostId: hostId, cwd: normCwd)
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
            workbench.remapFilePreviewErrors(fromPrefix: oldKey, toPrefix: newKey)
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
                    threadKey: tab.threadKey,
                    hostId: tab.hostId ?? hostId,
                    cwd: tab.cwd ?? cwd,
                    parentHostId: tab.parentHostId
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
            workbench.removeFilePreviewErrors(matchingPrefix: key)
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

    public func sideQuestionSteps(
        forEntryId entryId: String,
        threadStorageKey: String? = nil
    ) -> [OrbitSideQuestionTraceStep] {
        if let steps = ui.sideQuestionStepsByEntryId[entryId] {
            return steps
        }
        if let threadStorageKey,
           let msg = ui.sideQuestionsByThreadKey[threadStorageKey]?.first(where: { $0.id == entryId || $0.entryId == entryId }),
           !msg.steps.isEmpty {
            return msg.steps
        }
        return []
    }

    private func updateSideQuestionEntrySteps(
        _ steps: [OrbitSideQuestionTraceStep],
        entryId: String,
        storageKey: String
    ) {
        ui.sideQuestionStepsByEntryId[entryId] = steps
        ui.sideQuestionStepsByThreadKey[storageKey] = steps
        if var list = ui.sideQuestionsByThreadKey[storageKey],
           let idx = list.firstIndex(where: { $0.id == entryId }) {
            if list[idx].steps != steps {
                list[idx].steps = steps
                ui.sideQuestionsByThreadKey[storageKey] = list
            }
        }
    }

    private func resolveStagedSideQuestionAttachments(
        _ items: [OrbitSideQuestionAttachmentDraft],
        hostId: String,
        desktop: OrbitDesktopCore
    ) async throws -> [[String: Any]] {
        guard !items.isEmpty else { return [] }
        let isRemoteHost = !isHostLocal(hostId)
        var attachmentObjects: [[String: Any]] = []
        attachmentObjects.reserveCapacity(items.count)

        for item in items {
            if item.isWorkspaceFile {
                var obj: [String: Any] = [
                    "display_name": item.displayName,
                    "kind": "workspace_file",
                ]
                if let p = item.path, !p.isEmpty {
                    obj["path"] = p
                }
                if let mime = item.mimeType, !mime.isEmpty {
                    obj["mime_type"] = mime
                }
                attachmentObjects.append(obj)
                continue
            }

            if let inlineBytes = item.inlineBytes, !inlineBytes.isEmpty {
                guard inlineBytes.count <= OrbitMacComposerParityLogic.maxAttachmentUploadBytes else {
                    throw OrbitWorkbenchFileError.operationFailed("Attachment exceeds 50 MB upload limit")
                }
                let fallbackName = item.displayName.isEmpty ? "attachment.bin" : item.displayName
                let staged: FfiStagedAttachmentInfo = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try desktop.stageHostAttachmentBytes(
                        hostId: hostId,
                        filename: fallbackName,
                        bytes: inlineBytes
                    )
                }
                var obj: [String: Any] = [
                    "display_name": fallbackName,
                    "kind": "file",
                    "path": staged.path,
                ]
                if let mime = item.mimeType, !mime.isEmpty {
                    obj["mime_type"] = mime
                }
                attachmentObjects.append(obj)
                continue
            }

            if let rawPath = item.path, !rawPath.isEmpty {
                let isAlreadyStaged = rawPath.contains("/.orbit/attachments/")
                    || rawPath.contains("/orbit-attachments/")
                let fileURL = URL(fileURLWithPath: rawPath)
                let isImage = OrbitMacComposerParityLogic.isImageURL(fileURL)
                    || (item.mimeType?.lowercased().hasPrefix("image/") == true)
                let needsHostStaging = (isRemoteHost || isImage) && !isAlreadyStaged

                if needsHostStaging {
                    let filename = item.displayName.isEmpty
                        ? (fileURL.lastPathComponent.isEmpty ? OrbitPathLogic.basename(rawPath) : fileURL.lastPathComponent)
                        : item.displayName
                    let localBytes: Data? = try await Task.detached(priority: .userInitiated) {
                        guard FileManager.default.fileExists(atPath: fileURL.path) else {
                            return nil
                        }
                        let values = try fileURL.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
                        if values.isDirectory == true {
                            throw OrbitWorkbenchFileError.operationFailed("Folders cannot be uploaded as binary attachments")
                        }
                        if let fileSize = values.fileSize,
                           fileSize > OrbitMacComposerParityLogic.maxAttachmentUploadBytes {
                            throw OrbitWorkbenchFileError.operationFailed("Attachment exceeds 50 MB upload limit")
                        }
                        let data = try Data(contentsOf: fileURL, options: [.mappedIfSafe])
                        if data.count > OrbitMacComposerParityLogic.maxAttachmentUploadBytes {
                            throw OrbitWorkbenchFileError.operationFailed("Attachment exceeds 50 MB upload limit")
                        }
                        return data
                    }.value

                    if let localBytes {
                        let staged: FfiStagedAttachmentInfo = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                            try desktop.stageHostAttachmentBytes(
                                hostId: hostId,
                                filename: filename,
                                bytes: localBytes
                            )
                        }
                        var obj: [String: Any] = [
                            "display_name": filename,
                            "kind": "file",
                            "path": staged.path,
                        ]
                        if let mime = item.mimeType, !mime.isEmpty {
                            obj["mime_type"] = mime
                        }
                        attachmentObjects.append(obj)
                        continue
                    } else if isRemoteHost {
                        throw OrbitWorkbenchFileError.operationFailed(
                            "Local file not found on Mac for remote staging: \(rawPath)"
                        )
                    }
                }
            }

            var obj: [String: Any] = [
                "display_name": item.displayName,
                "kind": "file",
            ]
            if let p = item.path, !p.isEmpty {
                obj["path"] = p
            }
            if let mime = item.mimeType, !mime.isEmpty {
                obj["mime_type"] = mime
            }
            attachmentObjects.append(obj)
        }
        return attachmentObjects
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
        messages.append(
            OrbitSideQuestionMessage(
                id: "\(assistantId)-q",
                isUser: true,
                text: trimmedQuestion,
                entryId: assistantId
            )
        )
        messages.append(
            OrbitSideQuestionMessage(
                id: assistantId,
                isUser: false,
                text: "",
                entryId: assistantId
            )
        )
        ui.sideQuestionsByThreadKey[storageKey] = messages
        ui.sideQuestionStreamingByThreadKey[storageKey] = true
        ui.sideQuestionWriteBlockedByThreadKey.removeValue(forKey: storageKey)
        ui.sideQuestionWriteBlockedByEntryId.removeValue(forKey: assistantId)
        ui.sideQuestionStepsByEntryId[assistantId] = []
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

        do {
            let resolvedAttachmentObjects = try await resolveStagedSideQuestionAttachments(
                stagedAttachments,
                hostId: hostId,
                desktop: desktop
            )
            guard workbench.sideQuestionGenerationByThreadKey[storageKey] == nextGen else { return }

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
            if !resolvedAttachmentObjects.isEmpty {
                payload["attachments"] = resolvedAttachmentObjects
            }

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
            applySideQuestionRichEvent(
                eventJson: eventJson,
                storageKey: storageKey,
                defaultEntryId: assistantId
            )

        case let .done(_, fullText, error, _):
            let nextToken = (workbench.sideQuestionFlushTokenByThreadKey[storageKey] ?? 0) &+ 1
            workbench.sideQuestionFlushTokenByThreadKey[storageKey] = nextToken
            workbench.sideQuestionFlushTaskByThreadKey.removeValue(forKey: storageKey)?.cancel()
            flushPendingScopedSideQuestionDeltas(storageKey: storageKey)
            let settledSteps: [OrbitSideQuestionTraceStep] = {
                let existing = ui.sideQuestionStepsByEntryId[assistantId]
                    ?? ui.sideQuestionStepsByThreadKey[storageKey]
                    ?? []
                return existing.map {
                    OrbitSideQuestionTraceStep(
                        id: $0.id,
                        kind: $0.kind,
                        label: $0.label,
                        detail: $0.detail,
                        isRunning: false,
                        isError: $0.isError
                    )
                }
            }()
            if !settledSteps.isEmpty {
                ui.sideQuestionStepsByEntryId[assistantId] = settledSteps
                ui.sideQuestionStepsByThreadKey[storageKey] = settledSteps
            }
            if var list = ui.sideQuestionsByThreadKey[storageKey],
               let idx = list.firstIndex(where: { $0.id == assistantId }) {
                if let error, !error.isEmpty {
                    list[idx].text = error
                } else if !fullText.isEmpty {
                    list[idx].text = fullText
                }
                if !settledSteps.isEmpty {
                    list[idx].steps = settledSteps
                }
                ui.sideQuestionsByThreadKey[storageKey] = list
            }
            ui.sideQuestionStreamingByThreadKey[storageKey] = false
            ui.sideQuestionRequestIdByThreadKey.removeValue(forKey: storageKey)
            if workbench.sideQuestionGenerationByThreadKey[storageKey] == generation {
                mirrorActiveLegacySideQuestionIfNeeded(storageKey: storageKey)
            }
        }
    }

    private func applySideQuestionRichEvent(
        eventJson: String,
        storageKey: String,
        defaultEntryId: String
    ) {
        guard let data = eventJson.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let kind = obj["kind"] as? String else {
            return
        }
        let entryId: String = {
            if let raw = (obj["entry_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !raw.isEmpty {
                return raw
            }
            return defaultEntryId
        }()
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
            var steps = ui.sideQuestionStepsByEntryId[entryId] ?? []
            let thinkingStepId = "\(entryId)::thinking"
            if let idx = steps.firstIndex(where: { $0.id == thinkingStepId || $0.id == "thinking" }) {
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
                        id: thinkingStepId,
                        kind: "thinking",
                        label: OrbitL10n.tr("Thinking"),
                        detail: delta,
                        isRunning: true,
                        isError: false
                    )
                )
            }
            updateSideQuestionEntrySteps(steps, entryId: entryId, storageKey: storageKey)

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
            var steps = ui.sideQuestionStepsByEntryId[entryId] ?? []
            if let idx = steps.firstIndex(where: { $0.id == stepId }) {
                steps[idx] = updated
            } else {
                steps.append(updated)
            }
            updateSideQuestionEntrySteps(steps, entryId: entryId, storageKey: storageKey)

        case "write_blocked":
            if let notice = obj["notice"] as? [String: Any] {
                let tool = (notice["tool_name"] as? String) ?? "write"
                let reason = (notice["reason"] as? String) ?? OrbitL10n.tr("Write action blocked in read-only /btw mode.")
                let formatted = "\(tool): \(reason)"
                ui.sideQuestionWriteBlockedByThreadKey[storageKey] = formatted
                ui.sideQuestionWriteBlockedByEntryId[entryId] = formatted
                if var list = ui.sideQuestionsByThreadKey[storageKey],
                   let idx = list.firstIndex(where: { $0.id == entryId }) {
                    list[idx].writeBlockedReason = formatted
                    ui.sideQuestionsByThreadKey[storageKey] = list
                }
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
                let mappedEntrySteps: [OrbitSideQuestionTraceStep] = (entry.steps ?? []).map { step in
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
                let entryWriteBlock = entry.write_blocks?.last.map { "\($0.tool_name): \($0.reason)" }
                if !mappedEntrySteps.isEmpty {
                    ui.sideQuestionStepsByEntryId[entry.entry_id] = mappedEntrySteps
                    latestSteps = mappedEntrySteps
                }
                if let entryWriteBlock {
                    ui.sideQuestionWriteBlockedByEntryId[entry.entry_id] = entryWriteBlock
                    latestWriteBlock = entryWriteBlock
                }
                hydrated.append(
                    OrbitSideQuestionMessage(
                        id: "\(entry.entry_id)-q",
                        isUser: true,
                        text: entry.question,
                        entryId: entry.entry_id
                    )
                )
                let answerText = (entry.error?.isEmpty == false ? entry.error : nil) ?? (entry.answer ?? "")
                hydrated.append(
                    OrbitSideQuestionMessage(
                        id: entry.entry_id,
                        isUser: false,
                        text: answerText,
                        entryId: entry.entry_id,
                        steps: mappedEntrySteps,
                        writeBlockedReason: entryWriteBlock
                    )
                )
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
        if let existingMessages = ui.sideQuestionsByThreadKey[storageKey] {
            for msg in existingMessages {
                let eid = msg.entryId ?? msg.id
                ui.sideQuestionStepsByEntryId.removeValue(forKey: eid)
                ui.sideQuestionWriteBlockedByEntryId.removeValue(forKey: eid)
            }
        }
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
        ui.activeTerminalIdByHost[hostId] = "slot-\(slot)"
        Task { @MainActor [weak self] in
            _ = await self?.ensureTerminalForSlot(hostId: hostId, cwd: cwd, slot: slot)
        }
    }

    /// Resolves any `"slot-N"` placeholder entries in `ui.terminalTabsByHost[hostId]` and
    /// `ui.activeTerminalIdByHost[hostId]` against `fleet.hostDetailsById[hostId]?.terminals`
    /// (and `desktop.ensureTerminalSlot` when available).
    public func reconcileTerminalPlaceholders(forHostId hostId: String) async {
        guard !hostId.isEmpty,
              let hostDetail = fleet.hostDetailsById[hostId],
              !hostDetail.terminals.isEmpty else {
            return
        }

        let currentTabs = ui.terminalTabsByHost[hostId] ?? []
        let activeForHost = ui.activeTerminalIdByHost[hostId]
        let hasPlaceholderTab = currentTabs.contains(where: { $0.terminalId.hasPrefix("slot-") })
        let hasPlaceholderActive = activeForHost?.hasPrefix("slot-") == true
        guard hasPlaceholderTab || hasPlaceholderActive else { return }

        var slotToTerminalId: [UInt8: FfiTerminalSummary] = [:]
        if let desktop = session?.desktop {
            let candidateTerminals = hostDetail.terminals
            let boundSlots: [(FfiTerminalSummary, UInt8)] = await OrbitCoreExecutor.shared.run(lane: .utility) {
                var out: [(FfiTerminalSummary, UInt8)] = []
                for summary in candidateTerminals where !summary.terminalId.isEmpty {
                    if let s = try? desktop.ensureTerminalSlot(hostId: hostId, terminalId: summary.terminalId), s > 0 {
                        out.append((summary, s))
                    }
                }
                return out
            }
            for (summary, slot) in boundSlots where slotToTerminalId[slot] == nil {
                slotToTerminalId[slot] = summary
            }
        }

        reconcileTerminalPlaceholdersFromCachedHostDetail(
            forHostId: hostId,
            precomputedSlotBindings: slotToTerminalId
        )
    }

    /// Synchronous placeholder reconciliation against `fleet.hostDetailsById[hostId]`
    /// (also directly usable in deterministic unit tests without a live daemon).
    @discardableResult
    public func reconcileTerminalPlaceholdersFromCachedHostDetail(
        forHostId hostId: String,
        precomputedSlotBindings: [UInt8: FfiTerminalSummary] = [:]
    ) -> [UInt8: String] {
        guard !hostId.isEmpty,
              let hostDetail = fleet.hostDetailsById[hostId],
              !hostDetail.terminals.isEmpty else {
            return [:]
        }

        var slotBindings = precomputedSlotBindings
        var claimedIds = Set(
            (ui.terminalTabsByHost[hostId] ?? [])
                .map(\.terminalId)
                .filter { !$0.isEmpty && !$0.hasPrefix("slot-") }
        )
        for (_, summary) in slotBindings {
            claimedIds.insert(summary.terminalId)
        }

        // 1. Honor `hostDetail.activeTerminalSlot` + `hostDetail.activeTerminalId`.
        if hostDetail.activeTerminalSlot > 0,
           slotBindings[hostDetail.activeTerminalSlot] == nil,
           let activeId = hostDetail.activeTerminalId,
           !activeId.isEmpty,
           !activeId.hasPrefix("slot-"),
           let summary = hostDetail.terminals.first(where: { $0.terminalId == activeId }) {
            slotBindings[hostDetail.activeTerminalSlot] = summary
            claimedIds.insert(activeId)
        }

        // 2. Collect slots needing resolution from tabs and `activeTerminalIdByHost`.
        var placeholderSlots: [UInt8] = []
        for tab in ui.terminalTabsByHost[hostId] ?? [] where tab.terminalId.hasPrefix("slot-") {
            let slot = UInt8(tab.terminalId.dropFirst("slot-".count)) ?? tab.slot
            if !placeholderSlots.contains(slot) {
                placeholderSlots.append(slot)
            }
        }
        if let activeId = ui.activeTerminalIdByHost[hostId],
           activeId.hasPrefix("slot-"),
           let slot = UInt8(activeId.dropFirst("slot-".count)),
           !placeholderSlots.contains(slot) {
            placeholderSlots.append(slot)
        }

        for slot in placeholderSlots where slotBindings[slot] == nil {
            let slotKey = "\(hostId)::\(slot)"
            let beforeIds = workbench.pendingTerminalBeforeIdsByHostSlot[slotKey]
            let expectedCwd = workbench.pendingTerminalCwdByHostSlot[slotKey]
                ?? ui.terminalTabsByHost[hostId]?.first(where: { $0.slot == slot })?.cwd

            let unclaimed = hostDetail.terminals.filter {
                !$0.terminalId.isEmpty && !claimedIds.contains($0.terminalId)
            }
            let newlySpawned = beforeIds.map { before in
                unclaimed.filter { !before.contains($0.terminalId) }
            } ?? unclaimed

            let candidate: FfiTerminalSummary? = {
                if let expectedCwd, !expectedCwd.isEmpty,
                   let cwdMatch = newlySpawned.first(where: {
                       OrbitPathLogic.areCanonicalPathsEqual($0.cwd, expectedCwd)
                   }) {
                    return cwdMatch
                }
                if let firstNew = newlySpawned.first {
                    return firstNew
                }
                let oneBasedIdx = Int(slot) - 1
                if oneBasedIdx >= 0 && oneBasedIdx < hostDetail.terminals.count {
                    let positional = hostDetail.terminals[oneBasedIdx]
                    if !claimedIds.contains(positional.terminalId) {
                        return positional
                    }
                }
                return unclaimed.first
            }()

            if let candidate {
                slotBindings[slot] = candidate
                claimedIds.insert(candidate.terminalId)
            }
        }

        guard !slotBindings.isEmpty else { return [:] }

        var resolvedMap: [UInt8: String] = [:]
        if var tabs = ui.terminalTabsByHost[hostId] {
            var tabsChanged = false
            for idx in tabs.indices where tabs[idx].terminalId.hasPrefix("slot-") {
                let slot = UInt8(tabs[idx].terminalId.dropFirst("slot-".count)) ?? tabs[idx].slot
                guard let summary = slotBindings[slot] else { continue }
                resolvedMap[slot] = summary.terminalId
                workbench.clearPendingTerminalStart(hostId: hostId, slot: slot)

                // If another tab already owns `summary.terminalId`, deduplicate cleanly.
                if tabs.enumerated().contains(where: { $0.offset != idx && $0.element.terminalId == summary.terminalId }) {
                    continue
                }
                tabs[idx].terminalId = summary.terminalId
                if !summary.title.isEmpty && tabs[idx].title == "Shell \(slot)" {
                    tabs[idx].title = summary.title
                }
                if !summary.cwd.isEmpty {
                    tabs[idx].cwd = summary.cwd
                }
                tabsChanged = true
            }
            // Deduplicate any placeholder tabs whose resolved ID was already present.
            var seenTermIds = Set<String>()
            let deduped = tabs.filter { tab in
                guard !tab.terminalId.hasPrefix("slot-") else { return true }
                return seenTermIds.insert(tab.terminalId).inserted
            }
            if deduped.count != tabs.count {
                tabs = deduped
                tabsChanged = true
            }
            if tabsChanged {
                ui.terminalTabsByHost[hostId] = tabs
            }
        }

        for (slot, summary) in slotBindings {
            resolvedMap[slot] = summary.terminalId
            let placeholder = "slot-\(slot)"
            if ui.activeTerminalIdByHost[hostId] == placeholder {
                ui.activeTerminalIdByHost[hostId] = summary.terminalId
            }
            workbench.clearPendingTerminalStart(hostId: hostId, slot: slot)
        }

        return resolvedMap
    }

    @discardableResult
    public func ensureTerminalForSlot(hostId: String, cwd: String, slot: UInt8) async -> String? {
        guard let core = session?.core else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return nil
        }
        let clampedSlot = min(max(1, slot), 250)
        if let existing = ui.terminalTabsByHost[hostId]?.first(where: { $0.slot == clampedSlot }) {
            ui.activeTerminalIdByHost[hostId] = existing.terminalId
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
        workbench.recordPendingTerminalStart(hostId: hostId, slot: clampedSlot, beforeIds: beforeIds, cwd: cwd)
        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.startTerminalSlot(hostId: hostId, cwd: cwd, cols: 110, rows: 32, slot: clampedSlot)
        }
        await fleet.refreshHostDetail(hostId: hostId, core: core)

        let hostTerminals = fleet.hostDetailsById[hostId]?.terminals ?? []
        let resolvedTerm = hostTerminals.first(where: { !beforeIds.contains($0.terminalId) })
        let resolvedId = resolvedTerm?.terminalId ?? "slot-\(clampedSlot)"
        if !resolvedId.hasPrefix("slot-") {
            workbench.clearPendingTerminalStart(hostId: hostId, slot: clampedSlot)
            if let desktop = session?.desktop {
                do {
                    _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                        try desktop.ensureTerminalSlot(hostId: hostId, terminalId: resolvedId)
                    }
                } catch {
                    lastActionError = error.localizedDescription
                }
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
        ui.activeTerminalIdByHost[hostId] = resolvedId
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

        var resolvedKillId = terminalId
        if terminalId.hasPrefix("slot-") {
            let matchingTab = ui.terminalTabsByHost[hostId]?.first(where: { $0.terminalId == terminalId })
            let slotNum = matchingTab?.slot ?? UInt8(terminalId.dropFirst("slot-".count))
            if let slotNum {
                await reconcileTerminalPlaceholders(forHostId: hostId)
                if let reconciledTab = ui.terminalTabsByHost[hostId]?.first(where: { $0.slot == slotNum }),
                   !reconciledTab.terminalId.hasPrefix("slot-") {
                    resolvedKillId = reconciledTab.terminalId
                } else if let core = session?.core {
                    await fleet.refreshHostDetail(hostId: hostId, core: core)
                    let resolvedMap = reconcileTerminalPlaceholdersFromCachedHostDetail(forHostId: hostId)
                    if let mapped = resolvedMap[slotNum], !mapped.hasPrefix("slot-") {
                        resolvedKillId = mapped
                    } else if let detail = fleet.hostDetailsById[hostId] {
                        if detail.activeTerminalSlot == slotNum,
                           let activeId = detail.activeTerminalId,
                           !activeId.isEmpty,
                           !activeId.hasPrefix("slot-") {
                            resolvedKillId = activeId
                        } else {
                            let idx = Int(slotNum) - 1
                            if idx >= 0 && idx < detail.terminals.count {
                                resolvedKillId = detail.terminals[idx].terminalId
                            }
                        }
                    }
                }
                workbench.clearPendingTerminalStart(hostId: hostId, slot: slotNum)
            }
        }

        if resolvedKillId != terminalId, !resolvedKillId.isEmpty {
            OrbitTerminalSurfaceRegistry.shared.closeSurface(hostId: hostId, terminalId: resolvedKillId)
        }
        if var tabs = ui.terminalTabsByHost[hostId] {
            tabs.removeAll { $0.terminalId == terminalId || $0.terminalId == resolvedKillId }
            ui.terminalTabsByHost[hostId] = tabs
        }
        if ui.activeTerminalIdByHost[hostId] == terminalId || ui.activeTerminalIdByHost[hostId] == resolvedKillId {
            if let nextId = ui.terminalTabsByHost[hostId]?.first?.terminalId {
                ui.activeTerminalIdByHost[hostId] = nextId
            } else {
                ui.activeTerminalIdByHost.removeValue(forKey: hostId)
            }
        }

        let finalKillId = resolvedKillId
        guard let core = session?.core,
              !finalKillId.isEmpty,
              !finalKillId.hasPrefix("slot-") else { return }
        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.killTerminal(hostId: hostId, terminalId: finalKillId)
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
            _ = try await dispatchPromptRespectingActiveTurnBehavior(
                to: scope,
                prompt: prompt,
                displayPrompt: prompt,
                badges: [],
                steerOverride: nil,
                core: core
            )
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
        }
    }

    // MARK: - Workspace Board, Scripts, Artifacts & Preview Tunnels

    public func refreshWorkspaceBoard() async {
        guard let hostId = resolvedWorkbenchHostId(),
              let workspaceId = activeWorkspaceId, !workspaceId.isEmpty else { return }
        await refreshWorkspaceBoardScoped(hostId: hostId, workspaceId: workspaceId)
    }

    func refreshWorkspaceBoardScoped(hostId: String, workspaceId: String) async {
        guard let core = session?.core,
              !hostId.isEmpty,
              !workspaceId.isEmpty else { return }
        let key = OrbitMacWorkbenchDomainStore.boardCacheKey(hostId: hostId, workspaceId: workspaceId)
        let startGen = sessionGeneration
        if workbench.workspaceBoardByKey[key] == nil {
            workbench.workspaceBoardPhaseByKey[key] = .loading
        }
        workbench.inFlightWorkspaceBoardKeys.insert(key)
        defer {
            workbench.inFlightWorkspaceBoardKeys.remove(key)
        }

        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.fetchWorkspaceBoard(hostId: hostId, workspaceId: workspaceId)
        }
        let snapshot = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.workspaceBoard(hostId: hostId, workspaceId: workspaceId)
        }
        guard !Task.isCancelled, session != nil, sessionGeneration == startGen else { return }
        if let snapshot {
            if workbench.workspaceBoardByKey[key] != snapshot {
                workbench.workspaceBoardByKey[key] = snapshot
            }
        }
        workbench.workspaceBoardPhaseByKey[key] = .loaded
        if resolvedWorkbenchHostId() == hostId,
           activeWorkspaceId == workspaceId,
           activeWorkspaceBoard != snapshot {
            activeWorkspaceBoard = snapshot
        }
    }

    @discardableResult
    public func saveWorkspaceBoardCas(content: String) async -> Bool {
        guard let core = session?.core,
              let hostId = resolvedWorkbenchHostId(),
              let workspaceId = activeWorkspaceId, !workspaceId.isEmpty else { return false }
        let boardKey = OrbitMacWorkbenchDomainStore.boardCacheKey(hostId: hostId, workspaceId: workspaceId)
        let expectedRev = (workbench.workspaceBoardByKey[boardKey] ?? activeWorkspaceBoard)?.revision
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
            workbench.workspaceBoardByKey[boardKey] = outcome.board
            workbench.workspaceBoardPhaseByKey[boardKey] = .loaded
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
        let boardKey = OrbitMacWorkbenchDomainStore.boardCacheKey(hostId: hostId, workspaceId: workspaceId)
        if let snapshot {
            workbench.workspaceBoardByKey[boardKey] = snapshot
        }
        workbench.workspaceBoardPhaseByKey[boardKey] = .loaded
        if resolvedWorkbenchHostId() == hostId, activeWorkspaceId == workspaceId, activeWorkspaceBoard != snapshot {
            activeWorkspaceBoard = snapshot
        }
        showToast(OrbitL10n.tr("Reset workspace BOARD.md"), style: .success)
    }

    public func refreshWorkspaceScripts() async {
        guard let hostId = resolvedWorkbenchHostId(),
              let workspaceId = activeWorkspaceId, !workspaceId.isEmpty else { return }
        await refreshWorkspaceScriptsScoped(hostId: hostId, workspaceId: workspaceId)
    }

    func refreshWorkspaceScriptsScoped(hostId: String, workspaceId: String) async {
        guard let core = session?.core, !hostId.isEmpty, !workspaceId.isEmpty else { return }
        let startGen = sessionGeneration
        do {
            let scripts: [FfiWorkspaceScriptInfo] = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.fetchWorkspaceScriptsConfirmed(hostId: hostId, workspaceId: workspaceId)
            }
            guard !Task.isCancelled, session != nil, sessionGeneration == startGen else { return }
            let key = "\(hostId)::\(workspaceId)"
            if workbench.workspaceScriptsByKey[key] != scripts {
                workbench.workspaceScriptsByKey[key] = scripts
            }
            if resolvedWorkbenchHostId() == hostId,
               activeWorkspaceId == workspaceId,
               activeWorkspaceScripts != scripts {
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
        guard let hostId = resolvedWorkbenchHostId() else { return }
        await refreshArtifactsScoped(hostId: hostId, workspaceId: activeWorkspaceId)
    }

    func refreshArtifactsScoped(hostId: String, workspaceId: String?) async {
        guard let core = session?.core, !hostId.isEmpty else { return }
        let startGen = sessionGeneration
        workbench.inFlightArtifactHosts.insert(hostId)
        defer {
            workbench.inFlightArtifactHosts.remove(hostId)
        }
        do {
            // Query host-wide (`workspaceId: nil, agentId: nil`) so child subagent and workspace
            // peer artifacts are never hidden by an `agentId` filter, then prefer matching workspace.
            let allHostItems: [FfiArtifactSummary] = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.listArtifacts(hostId: hostId, workspaceId: nil, agentId: nil)
            }
            guard !Task.isCancelled, session != nil, sessionGeneration == startGen else { return }
            applyHostArtifactsAndInvalidateStaleDetails(hostId: hostId, allArtifacts: allHostItems)
            if resolvedWorkbenchHostId() == hostId {
                let effectiveWs = workspaceId ?? activeWorkspaceId
                let filtered = Self.filterWorkspacePreferredArtifacts(allHostItems, workspaceId: effectiveWs)
                if activeArtifacts != filtered {
                    activeArtifacts = filtered
                }
            }
        } catch {
            lastActionError = error.localizedDescription
        }
    }

    public func loadArtifactDetail(artifactId: String) async {
        _ = await loadArtifactDetailForTab(artifactId: artifactId, version: nil)
    }

    @discardableResult
    public func loadArtifactDetailForTab(
        artifactId: String,
        version: UInt32? = nil,
        hostId explicitHostId: String? = nil
    ) async -> FfiArtifactDetail? {
        guard let core = session?.core, let hostId = resolvedWorkbenchHostId(explicitHostId) else { return nil }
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
        do {
            let mode = try await dispatchPromptRespectingActiveTurnBehavior(
                to: scope,
                prompt: trimmed,
                displayPrompt: trimmed,
                badges: [],
                steerOverride: nil,
                core: core
            )
            showToast(
                mode == .enqueueServer
                    ? OrbitL10n.tr("Queued follow-up for main conversation")
                    : OrbitL10n.tr("Sent to main conversation"),
                style: .success
            )
        } catch {
            sendPromptTextToComposer(rawPrompt, autoSubmit: false)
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
            if installedPluginsByHost[hostId] != plugins {
                installedPluginsByHost[hostId] = plugins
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
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let normalized = Self.normalizeWorkspaceFilePath(trimmed, cwd: activeCwd)
        let effectivePath = normalized.isEmpty ? trimmed : normalized
        let fileName = OrbitPathLogic.basename(effectivePath)
        openInspectorTab(
            .fileViewer,
            title: fileName.isEmpty ? effectivePath : fileName,
            targetId: effectivePath,
            focusLine: line,
            focusEndLine: endLine,
            focusColumn: column
        )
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
