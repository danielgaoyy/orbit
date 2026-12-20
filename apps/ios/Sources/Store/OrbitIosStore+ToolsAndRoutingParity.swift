import Foundation

// MARK: - HarmonyOS Parity Tools, Settings Tier-2, Forking, CLI Harnesses & Task Routing

extension OrbitIosStore {

    // MARK: - Group 3: Tools (Files / Git / Terminal / Board / Automations) (7 + 2 Helpers)

    public func readWorkspaceFileChunk(
        hostId: String? = nil,
        cwd: String? = nil,
        path: String,
        offsetBytes: UInt64? = nil,
        maxBytes: UInt64? = nil,
        expectedEtag: String? = nil
    ) async -> OrbitScopedOutcome<FfiWorkspaceFile> {
        guard let resolvedCwd = resolveHostCwd(hostId: hostId, cwd: cwd) else {
            return .failure(missingHostCwdMessage(hostId: hostId))
        }
        return await runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.readWorkspaceFileRequest(
                req: FfiReadWorkspaceFileRequest(
                    hostId: hid,
                    cwd: resolvedCwd,
                    path: path,
                    offsetBytes: offsetBytes,
                    maxBytes: maxBytes,
                    expectedEtag: expectedEtag
                )
            )
        }
    }

    public func highlightWorkspaceCode(
        language: String,
        code: String,
        maxLines: UInt32? = nil,
        plainLineNumbers: [UInt32] = []
    ) async -> FfiHighlightedCode? {
        await runCancellableDetached { core in
            core.highlightWorkspaceCode(
                req: FfiHighlightWorkspaceCodeRequest(
                    language: language,
                    code: code,
                    maxLines: maxLines,
                    plainLineNumbers: plainLineNumbers
                )
            )
        }
    }

    public func gitPush(
        hostId: String? = nil,
        cwd: String? = nil,
        remote: String? = nil,
        branch: String? = nil,
        setUpstream: Bool = false
    ) async -> OrbitScopedOutcome<GitPushResult> {
        guard let resolvedCwd = resolveHostCwd(hostId: hostId, cwd: cwd) else {
            return .failure(missingHostCwdMessage(hostId: hostId))
        }
        return await runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.gitPush(
                hostId: hid,
                cwd: resolvedCwd,
                remote: remote,
                branch: branch,
                setUpstream: setUpstream
            )
        }
    }

    public func gitDiscardFiles(
        hostId: String? = nil,
        cwd: String? = nil,
        paths: [String],
        includeUntracked: Bool = false
    ) async -> OrbitScopedOutcome<GitMutationOutcome> {
        guard let resolvedCwd = resolveHostCwd(hostId: hostId, cwd: cwd) else {
            return .failure(missingHostCwdMessage(hostId: hostId))
        }
        return await runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.gitDiscardFiles(
                hostId: hid,
                cwd: resolvedCwd,
                paths: paths,
                includeUntracked: includeUntracked
            )
        }
    }

    public func fetchGitReviewForMode(
        hostId: String? = nil,
        cwd: String? = nil,
        path: String? = nil,
        staged: Bool
    ) async -> OrbitScopedOutcome<FfiGitReview> {
        guard let resolvedCwd = resolveHostCwd(hostId: hostId, cwd: cwd) else {
            return .failure(missingHostCwdMessage(hostId: hostId))
        }
        return await runScopedCoreRpc(hostId: hostId) { core, hid in
            core.gitReviewForMode(hostId: hid, cwd: resolvedCwd, path: path, staged: staged)
        }
    }

    public func startTerminalInSlot(
        hostId: String? = nil,
        cwd: String? = nil,
        cols: UInt16,
        rows: UInt16,
        slot: UInt8
    ) {
        guard let core else { return }
        let explicitHost = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHost = (explicitHost?.isEmpty == false ? explicitHost : nil)
            ?? selectedHostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let hid = resolvedHost, !hid.isEmpty,
              let resolvedCwd = resolveHostCwd(hostId: hostId, cwd: cwd)
        else { return }
        Task {
            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.startTerminalSlot(
                    hostId: hid,
                    cwd: resolvedCwd,
                    cols: cols,
                    rows: rows,
                    slot: slot
                )
            }
        }
    }

    public func fetchTerminalScreenDelta(
        hostId: String? = nil,
        slot: UInt8,
        sinceRevision: UInt64
    ) async -> OrbitScopedOutcome<FfiTerminalScreenDelta?> {
        await runScopedCoreRpc(hostId: hostId) { core, hid in
            core.terminalScreenDeltaSlot(
                hostId: hid,
                slot: slot,
                sinceRevision: sinceRevision
            )
        }
    }

    public func updateWorkspaceBoardCas(
        hostId: String? = nil,
        workspaceId: String,
        content: String,
        section: String? = nil,
        expectedRevision: UInt64? = nil,
        updatedBy: String? = nil
    ) async -> OrbitScopedOutcome<FfiWorkspaceBoardUpdateOutcome> {
        await runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.updateWorkspaceBoardCas(
                req: FfiUpdateWorkspaceBoardCasRequest(
                    hostId: hid,
                    workspaceId: workspaceId,
                    content: content,
                    section: section,
                    expectedRevision: expectedRevision,
                    updatedBy: updatedBy
                )
            )
        }
    }

    public func updateSchedule(
        hostId: String? = nil,
        scheduleId: String,
        name: String? = nil,
        cronExpr: String? = nil,
        timezone: String? = nil,
        prompt: String? = nil,
        maxRuns: UInt32? = nil,
        archiveOnFinish: Bool? = nil
    ) async -> OrbitScopedOutcome<Void> {
        await runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.updateSchedule(
                req: FfiUpdateScheduleRequest(
                    hostId: hid,
                    scheduleId: scheduleId,
                    name: name,
                    cronExpr: cronExpr,
                    timezone: timezone,
                    prompt: prompt,
                    maxRuns: maxRuns,
                    archiveOnFinish: archiveOnFinish
                )
            )
        }
    }

    // MARK: - Group 4: Settings Tier-2 (12)

    public func fetchSandboxConfig(
        hostId: String? = nil
    ) async -> OrbitScopedOutcome<FfiSandboxPolicy?> {
        await runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.getSandboxConfig(hostId: hid)
        }
    }

    public func fetchUsageInsights(
        hostId: String? = nil,
        days: UInt32 = 30
    ) async -> OrbitScopedOutcome<FfiUsageInsightsSnapshot> {
        await runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.getUsageInsights(hostId: hid, days: days)
        }
    }

    public func fetchControlOperationStatus(
        hostId: String? = nil,
        opId: String
    ) async -> OrbitScopedOutcome<FfiControlOperationStatus> {
        await runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.getControlOperationStatus(hostId: hid, opId: opId)
        }
    }

    public func fetchManagedSkills(
        hostId: String? = nil,
        cwd: String? = nil
    ) async -> OrbitScopedOutcome<[FfiManagedSkillRecord]> {
        await runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.listManagedSkills(hostId: hid, cwd: cwd)
        }
    }

    public func fetchExternalMcpServers(
        hostId: String? = nil,
        cwd: String? = nil
    ) async -> OrbitScopedOutcome<[FfiExternalMcpServerRecord]> {
        await runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.listExternalMcpServers(hostId: hid, cwd: cwd)
        }
    }

    public func toggleExternalMcpServer(
        hostId: String? = nil,
        serverId: String,
        enabled: Bool,
        cwd: String? = nil
    ) async -> OrbitScopedOutcome<[FfiExternalMcpServerRecord]> {
        await runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.toggleExternalMcpServer(
                hostId: hid,
                serverId: serverId,
                enabled: enabled,
                cwd: cwd
            )
        }
    }

    public func fetchPlugins(
        hostId: String? = nil
    ) async -> OrbitScopedOutcome<[FfiInstalledPlugin]> {
        await runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.listPlugins(hostId: hid)
        }
    }

    public func setPluginEnabled(
        hostId: String? = nil,
        pluginId: String,
        enabled: Bool
    ) async -> OrbitScopedOutcome<Void> {
        await runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.setPluginEnabled(hostId: hid, pluginId: pluginId, enabled: enabled)
        }
    }

    public func fetchProjectMemories(
        hostId: String? = nil,
        cwd: String? = nil,
        status: FfiMemoryStatus? = nil,
        category: FfiMemoryCategory? = nil,
        query: String? = nil,
        limit: UInt32? = nil
    ) async -> OrbitScopedOutcome<[FfiProjectMemoryItem]> {
        guard let resolvedCwd = resolveHostCwd(hostId: hostId, cwd: cwd) else {
            return .failure(missingHostCwdMessage(hostId: hostId))
        }
        return await runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.listProjectMemories(
                hostId: hid,
                cwd: resolvedCwd,
                status: status,
                category: category,
                query: query,
                limit: limit
            )
        }
    }

    public func confirmProjectMemory(
        hostId: String? = nil,
        cwd: String? = nil,
        memoryId: String
    ) async -> OrbitScopedOutcome<FfiProjectMemoryItem> {
        guard let resolvedCwd = resolveHostCwd(hostId: hostId, cwd: cwd) else {
            return .failure(missingHostCwdMessage(hostId: hostId))
        }
        return await runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.confirmProjectMemory(
                hostId: hid,
                cwd: resolvedCwd,
                memoryId: memoryId
            )
        }
    }

    public func deleteProjectMemory(
        hostId: String? = nil,
        cwd: String? = nil,
        memoryId: String
    ) async -> OrbitScopedOutcome<Bool> {
        guard let resolvedCwd = resolveHostCwd(hostId: hostId, cwd: cwd) else {
            return .failure(missingHostCwdMessage(hostId: hostId))
        }
        return await runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.deleteProjectMemory(
                hostId: hid,
                cwd: resolvedCwd,
                memoryId: memoryId
            )
        }
    }

    public func exportHostPairingUri(
        hostId: String? = nil
    ) async -> OrbitScopedOutcome<String> {
        await runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.exportHostPairingUri(hostId: hid)
        }
    }

    // MARK: - Group 5: Generalized Agent Update & Scoped Worktree Handoff (H-44, H-47)

    public func previewWorktreeHandoffScoped(
        hostId: String? = nil,
        workspaceId: String,
        sourceAgentId: String? = nil,
        direction: FfiWorktreeHandoffDirection,
        includeCommitted: Bool
    ) async -> OrbitScopedOutcome<FfiWorktreeHandoffPreview> {
        let cleanSourceAgentId = sourceAgentId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedSourceAgentId = (cleanSourceAgentId?.isEmpty == false) ? cleanSourceAgentId : nil
        return await runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.previewWorktreeHandoff(
                req: FfiPreviewWorktreeHandoffRequest(
                    hostId: hid,
                    workspaceId: workspaceId,
                    sourceAgentId: normalizedSourceAgentId,
                    direction: direction,
                    targetWorkspaceId: nil,
                    includeCommitted: includeCommitted
                )
            )
        }
    }

    public func executeWorktreeHandoffScoped(
        hostId: String? = nil,
        workspaceId: String,
        sourceAgentId: String? = nil,
        direction: FfiWorktreeHandoffDirection,
        mode: FfiWorktreeHandoffMode,
        includeCommitted: Bool,
        branch: String? = nil,
        allowThreeWayConflicts: Bool = false
    ) async -> OrbitScopedOutcome<FfiWorktreeHandoffOutcome> {
        let cleanSourceAgentId = sourceAgentId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedSourceAgentId = (cleanSourceAgentId?.isEmpty == false) ? cleanSourceAgentId : nil
        let cleanBranch = branch?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedBranch = (cleanBranch?.isEmpty == false) ? cleanBranch : nil
        let explicitHost = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetHostId = (explicitHost?.isEmpty == false ? explicitHost : nil)
            ?? selectedHostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let outcome = await runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.executeWorktreeHandoff(
                req: FfiExecuteWorktreeHandoffRequest(
                    hostId: hid,
                    workspaceId: workspaceId,
                    sourceAgentId: normalizedSourceAgentId,
                    direction: direction,
                    mode: mode,
                    targetWorkspaceId: nil,
                    includeCommitted: includeCommitted,
                    branch: normalizedBranch,
                    allowThreeWayConflicts: allowThreeWayConflicts
                )
            )
        }
        if case let .success(res) = outcome {
            hapticSuccess()
            showToast(res.summary.isEmpty ? OrbitL10n.tr("Handoff completed") : res.summary)
            if let targetHostId,
               selectedHostId?.trimmingCharacters(in: .whitespacesAndNewlines) == targetHostId {
                refreshGitReview()
            }
        }
        return outcome
    }

    public func updateAgentFull(
        hostId: String? = nil,
        agentId: String,
        title: String? = nil,
        model: String? = nil,
        effort: FfiReasoningEffort? = nil,
        fastMode: Bool? = nil,
        mode: FfiSessionMode? = nil,
        labels: [String: String]? = nil,
        handle: String? = nil
    ) async -> OrbitScopedOutcome<Void> {
        await runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.updateAgent(
                req: FfiUpdateAgentRequest(
                    hostId: hid,
                    agentId: agentId,
                    title: title,
                    model: model,
                    effort: effort,
                    fastMode: fastMode,
                    mode: mode,
                    labels: labels,
                    handle: handle
                )
            )
        }
    }

    /// Scoped async fork helper with session-switch protection so views never invoke `core.forkAgentRequest` directly.
    @discardableResult
    public func forkAgentScoped(
        hostId: String,
        agentId: String,
        upToSeq: UInt64? = nil,
        worktree: Bool = false,
        branch: String? = nil,
        baseRef: String? = nil,
        title: String? = nil,
        initialPrompt: String? = nil
    ) async -> OrbitScopedOutcome<FfiForkAgentResult> {
        let cleanHost = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAgent = agentId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty, !cleanAgent.isEmpty else { return .stale }
        let capturedHostEpoch = hostSelectionEpoch
        let capturedSelectionGen = stageSelectionGeneration
        let wasViewingSourceSession = (selectedHostId == cleanHost && selectedAgentId == cleanAgent)
        OrbitHaptics.trigger(.action)
        let outcome = await runScopedCoreRpc(hostId: cleanHost) { core, hid in
            try core.forkAgentRequest(
                req: FfiForkAgentRequest(
                    hostId: hid,
                    sourceAgentId: cleanAgent,
                    upToSeq: upToSeq,
                    worktree: worktree,
                    branch: branch,
                    baseRef: baseRef,
                    title: title,
                    initialPrompt: initialPrompt
                )
            )
        }
        switch outcome {
        case let .success(result):
            OrbitHaptics.trigger(.success)
            reloadHostDetail(cleanHost)
            markAgentReadOnCore(hostId: cleanHost, agentId: result.agent.agentId)
            let canBindForkSelection = !wasViewingSourceSession
                || (selectedHostId == cleanHost
                    && selectedAgentId == cleanAgent
                    && hostSelectionEpoch == capturedHostEpoch
                    && stageSelectionGeneration == capturedSelectionGen)
            if canBindForkSelection {
                selectAgent(hostId: cleanHost, agentId: result.agent.agentId)
            }
            showToast(
                worktree
                    ? OrbitL10n.tr("Forked in worktree")
                    : OrbitL10n.tr("Forked conversation")
            )
        case .stale:
            break
        case let .failure(message):
            OrbitHaptics.trigger(.warning)
            showToast(message, isWarning: true)
        }
        return outcome
    }

    public func forkConversationScoped(
        hostId: String,
        agentId: String,
        worktree: Bool
    ) {
        guard !hostId.isEmpty, !agentId.isEmpty else { return }
        Task { @MainActor [weak self] in
            _ = await self?.forkAgentScoped(
                hostId: hostId,
                agentId: agentId,
                upToSeq: nil,
                worktree: worktree
            )
        }
    }

    // MARK: - CLI Harness Updates, Live Model Refresh & Recommended Task Routing

    public struct OrbitCliHarnessStatus: Codable, Equatable, Sendable, Identifiable {
        public let harnessId: String
        public let provider: String?
        public let acpAgentId: String?
        public let displayName: String
        public let binaryName: String
        public let installed: Bool
        public let executablePath: String?
        public let installedVersion: String?
        public let updateMethod: String
        public let canUpdate: Bool
        public let updateCommandPreview: String?
        public let installHint: String?

        public var id: String { harnessId }

        enum CodingKeys: String, CodingKey {
            case harnessId = "harness_id"
            case provider
            case acpAgentId = "acp_agent_id"
            case displayName = "display_name"
            case binaryName = "binary_name"
            case installed
            case executablePath = "executable_path"
            case installedVersion = "installed_version"
            case updateMethod = "update_method"
            case canUpdate = "can_update"
            case updateCommandPreview = "update_command_preview"
            case installHint = "install_hint"
        }
    }

    public struct OrbitCliHarnessUpdateItemResult: Codable, Equatable, Sendable {
        public let harnessId: String
        public let provider: String?
        public let acpAgentId: String?
        public let displayName: String
        public let status: String
        public let previousVersion: String?
        public let newVersion: String?
        public let commandPreview: String?
        public let summary: String?
        public let error: String?
        public let durationMs: UInt64

        enum CodingKeys: String, CodingKey {
            case harnessId = "harness_id"
            case provider
            case acpAgentId = "acp_agent_id"
            case displayName = "display_name"
            case status
            case previousVersion = "previous_version"
            case newVersion = "new_version"
            case commandPreview = "command_preview"
            case summary
            case error
            case durationMs = "duration_ms"
        }
    }

    public struct OrbitCliHarnessUpdateReport: Codable, Equatable, Sendable {
        public let results: [OrbitCliHarnessUpdateItemResult]
        public let upgradedCount: Int
        public let upToDateCount: Int
        public let failedCount: Int
        public let skippedCount: Int
        public let modelsRefreshed: Bool

        enum CodingKeys: String, CodingKey {
            case results
            case upgradedCount = "upgraded_count"
            case upToDateCount = "up_to_date_count"
            case failedCount = "failed_count"
            case skippedCount = "skipped_count"
            case modelsRefreshed = "models_refreshed"
        }
    }

    public struct OrbitRecommendedRoutingSourceInfo: Codable, Equatable, Sendable {
        public let source: String
        public let revision: String
        public let manifestUpdatedAt: String?
        public let fetchedAt: String?
        public let sourceUrl: String?
        public let notes: String?

        enum CodingKeys: String, CodingKey {
            case source
            case revision
            case manifestUpdatedAt = "manifest_updated_at"
            case fetchedAt = "fetched_at"
            case sourceUrl = "source_url"
            case notes
        }
    }

    public struct OrbitEffectiveTaskRoute: Codable, Equatable, Sendable, Identifiable {
        public let role: String
        public let roleLabel: String
        public let resolvedProvider: String?
        public let resolvedModel: String?
        public let effort: String?
        public let fanOutCount: Int
        public let preferDistinctFamily: Bool

        public var id: String { role }

        enum CodingKeys: String, CodingKey {
            case role
            case roleLabel = "role_label"
            case resolvedProvider = "resolved_provider"
            case resolvedModel = "resolved_model"
            case effort
            case fanOutCount = "fan_out_count"
            case preferDistinctFamily = "prefer_distinct_family"
        }
    }

    public struct OrbitTaskRoutingSnapshot: Codable, Equatable, Sendable {
        public let effectiveRoutes: [OrbitEffectiveTaskRoute]
        public let readyProviderCount: Int
        public let distinctFamilyCount: Int
        public let recommendedSource: OrbitRecommendedRoutingSourceInfo?

        enum CodingKeys: String, CodingKey {
            case effectiveRoutes = "effective_routes"
            case readyProviderCount = "ready_provider_count"
            case distinctFamilyCount = "distinct_family_count"
            case recommendedSource = "recommended_source"
        }
    }

    public func listCliHarnesses(
        hostId: String? = nil,
        includeAcp: Bool = true
    ) async -> OrbitScopedOutcome<[OrbitCliHarnessStatus]> {
        await runScopedCoreRpc(hostId: hostId) { core, hid in
            let raw = try core.listCliHarnessesJson(hostId: hid, includeAcp: includeAcp)
            return try JSONDecoder().decode([OrbitCliHarnessStatus].self, from: Data(raw.utf8))
        }
    }

    public func updateCliHarnesses(
        hostId: String? = nil,
        harnessIds: [String] = [],
        includeAcp: Bool = true,
        refreshModels: Bool = true
    ) async -> OrbitScopedOutcome<OrbitCliHarnessUpdateReport> {
        let explicit = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetHostId = (explicit?.isEmpty == false) ? explicit : selectedHostId
        let idsJson = (try? String(data: JSONEncoder().encode(harnessIds), encoding: .utf8)) ?? "[]"
        let outcome = await runScopedCoreRpc(hostId: hostId) { core, hid in
            let raw = try core.updateCliHarnessesJson(
                hostId: hid,
                harnessIdsJson: idsJson,
                includeAcp: includeAcp,
                refreshModels: refreshModels
            )
            return try JSONDecoder().decode(OrbitCliHarnessUpdateReport.self, from: Data(raw.utf8))
        }
        if case .success = outcome,
           let hid = targetHostId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !hid.isEmpty {
            reloadHostDetail(hid)
        }
        return outcome
    }

    public func refreshProviderModelsNow(
        hostId: String? = nil,
        forceRefresh: Bool = true
    ) async -> OrbitScopedOutcome<(providers: Int, models: Int)> {
        struct CatalogSummary: Decodable {
            struct ModelEntry: Decodable { let id: String }
            let models: [ModelEntry]
        }
        let explicit = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetHostId = (explicit?.isEmpty == false) ? explicit : selectedHostId
        let outcome = await runScopedCoreRpc(hostId: hostId) { core, hid in
            let raw = try core.refreshProviderModelsNowJson(hostId: hid, forceRefresh: forceRefresh)
            let cats = try JSONDecoder().decode([CatalogSummary].self, from: Data(raw.utf8))
            let total = cats.reduce(0) { $0 + $1.models.count }
            return (providers: cats.count, models: total)
        }
        if case .success = outcome,
           let hid = targetHostId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !hid.isEmpty {
            reloadHostDetail(hid)
        }
        return outcome
    }

    public func getTaskRoutingSnapshot(
        hostId: String? = nil
    ) async -> OrbitScopedOutcome<OrbitTaskRoutingSnapshot> {
        await runScopedCoreRpc(hostId: hostId) { core, hid in
            let raw = try core.getTaskRoutingPolicyJson(hostId: hid)
            return try JSONDecoder().decode(OrbitTaskRoutingSnapshot.self, from: Data(raw.utf8))
        }
    }

    public func refreshRecommendedTaskRouting(
        hostId: String? = nil,
        sourceUrl: String? = nil,
        resetCustomOverrides: Bool = false
    ) async -> OrbitScopedOutcome<OrbitTaskRoutingSnapshot> {
        await runScopedCoreRpc(hostId: hostId) { core, hid in
            let raw = try core.refreshRecommendedTaskRoutingJson(
                hostId: hid,
                sourceUrl: sourceUrl,
                resetCustomOverrides: resetCustomOverrides
            )
            return try JSONDecoder().decode(OrbitTaskRoutingSnapshot.self, from: Data(raw.utf8))
        }
    }
}
