import Foundation

// MARK: - Scoped Host Request Guard (H-47)

/// Immutable `(hostId, hostEpoch)` token captured when dispatching an asynchronous host-scoped RPC
/// so responses arriving after a host switch (`h1 -> h2 -> h1`) never leak stale state or toasts.
public struct OrbitHostRequestScope: Equatable, Sendable {
    public let hostId: String
    public let hostEpoch: UInt64
    public let requiresSelectedHostMatch: Bool

    public init(hostId: String, hostEpoch: UInt64, requiresSelectedHostMatch: Bool = true) {
        self.hostId = hostId
        self.hostEpoch = hostEpoch
        self.requiresSelectedHostMatch = requiresSelectedHostMatch
    }
}

/// Result of a host-scoped asynchronous store bridge operation.
public enum OrbitScopedOutcome<Value> {
    case success(Value)
    case stale
    case failure(String)

    public var value: Value? {
        if case let .success(v) = self { return v }
        return nil
    }

    public var errorMessage: String? {
        if case let .failure(msg) = self { return msg }
        return nil
    }

    public var isStale: Bool {
        if case .stale = self { return true }
        return false
    }
}

public typealias OrbitScopedRpcOutcome<Value> = OrbitScopedOutcome<Value>

extension OrbitScopedOutcome: Sendable where Value: Sendable {}

#if compiler(<6)
// Match UniFFI's Swift 6 conformances for the confirmed RPC value DTOs.
extension FfiAgentStagePrependRequest: @unchecked Sendable {}
extension FfiDirectoryListing: @unchecked Sendable {}
extension FfiScheduleRunRecord: @unchecked Sendable {}
extension FfiWorkspaceScriptInfo: @unchecked Sendable {}
#endif

private final class OrbitDraftCancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}

// MARK: - HarmonyOS 1:1 Parity Store Bridge (Wave 0 / WS-CORE / H-62)

extension OrbitIosStore {

    // MARK: - Scoped Guard Helpers

    /// Captures the current `(hostId, hostSelectionEpoch)` pair for safe async response guarding.
    public func captureHostScope(hostId: String? = nil) -> OrbitHostRequestScope? {
        let explicit = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let usesSelected = explicit == nil || explicit?.isEmpty == true
        let resolved = usesSelected
            ? (selectedHostId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
            : (explicit ?? "")
        guard !resolved.isEmpty else { return nil }
        return OrbitHostRequestScope(
            hostId: resolved,
            hostEpoch: hostSelectionEpoch,
            requiresSelectedHostMatch: usesSelected
        )
    }

    /// Returns `true` iff the request scope remains valid (`selectedHostId` + `hostSelectionEpoch`
    /// match for implicit-host calls, or explicit `hostId` still exists in the current core fleet).
    public func isScopeCurrent(_ scope: OrbitHostRequestScope) -> Bool {
        guard core != nil else { return false }
        if scope.requiresSelectedHostMatch {
            guard hostSelectionEpoch == scope.hostEpoch else { return false }
            return selectedHostId?.trimmingCharacters(in: .whitespacesAndNewlines) == scope.hostId
        }
        return hosts.contains(where: { $0.hostId == scope.hostId })
    }

    /// Resolves the target working directory without leaking `selectedHost`'s `activeCwd`
    /// when the caller explicitly targets a different host.
    private func resolveHostCwd(hostId: String?, cwd: String?) -> String? {
        if let explicit = cwd, !explicit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return explicit
        }
        let target = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let selected = selectedHostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        if target == nil || target?.isEmpty == true || target == selected {
            let fallback = activeCwd
            return fallback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : fallback
        }
        return nil
    }

    private func missingHostCwdMessage(hostId: String?) -> String {
        let target = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let selected = selectedHostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let target, !target.isEmpty, target != selected {
            return OrbitL10n.tr("Working directory is required for non-selected host")
        }
        return OrbitL10n.tr("Working directory is required")
    }

    /// Runs a blocking UniFFI core call off the main actor while guarding against host switches and task cancellation.
    public func runScopedCoreRpc<T>(
        hostId: String? = nil,
        priority: TaskPriority = .userInitiated,
        _ operation: @escaping @Sendable (OrbitMobileCore, String) throws -> T
    ) async -> OrbitScopedOutcome<T> {
        guard !Task.isCancelled else { return .stale }
        guard let core else {
            return .failure(OrbitL10n.tr("Orbit core is not ready"))
        }
        guard let scope = captureHostScope(hostId: hostId) else {
            return .failure(OrbitL10n.tr("No host selected"))
        }
        let capturedHostId = scope.hostId
        do {
            let value: T = try await runOnCoreRpcQueue {
                try operation(core, capturedHostId)
            }
            guard !Task.isCancelled, self.core === core, isScopeCurrent(scope) else { return .stale }
            return .success(value)
        } catch is CancellationError {
            return .stale
        } catch {
            guard !Task.isCancelled, self.core === core, isScopeCurrent(scope) else { return .stale }
            return .failure(OrbitErrorFormatter.humanize(error))
        }
    }

    /// Runs a non-throwing blocking UniFFI read off the main actor while propagating task cancellation.
    private func runCancellableDetached<T>(
        priority: TaskPriority = .userInitiated,
        _ operation: @escaping @Sendable (OrbitMobileCore) -> T
    ) async -> T? {
        guard !Task.isCancelled, let core else { return nil }
        let result = await runOnCoreRpcQueue {
            operation(core)
        }
        guard !Task.isCancelled, self.core === core else { return nil }
        return result
    }

    /// Runs a host-and-agent-scoped RPC, guarding against both cross-host switches and same-host
    /// agent switches (including `A -> B -> A` transitions) when targeting the active session.
    private func runAgentScopedCoreRpc<T>(
        hostId: String? = nil,
        agentId: String,
        priority: TaskPriority = .userInitiated,
        _ operation: @escaping @Sendable (OrbitMobileCore, String, String) throws -> T
    ) async -> (outcome: OrbitScopedOutcome<T>, matchedActiveSession: Bool, cleanAgentId: String) {
        let cleanAgentId = agentId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !Task.isCancelled else { return (.stale, false, cleanAgentId) }
        guard core != nil else {
            return (.failure(OrbitL10n.tr("Orbit core is not ready")), false, cleanAgentId)
        }
        guard let scope = captureHostScope(hostId: hostId) else {
            return (.failure(OrbitL10n.tr("No host selected")), false, cleanAgentId)
        }
        guard !cleanAgentId.isEmpty else {
            return (.stale, false, cleanAgentId)
        }
        let capturedHostId = scope.hostId
        let initialSelectedHost = selectedHostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let initialSelectedAgent = selectedAgentId
        let targetsActiveSession = scope.requiresSelectedHostMatch
            || (initialSelectedHost == capturedHostId && initialSelectedAgent == cleanAgentId)
        let capturedSelectionGeneration = stageSelectionGeneration
        if scope.requiresSelectedHostMatch && initialSelectedAgent != cleanAgentId {
            return (.stale, false, cleanAgentId)
        }
        let outcome = await runScopedCoreRpc(hostId: hostId, priority: priority) { core, hid in
            try operation(core, hid, cleanAgentId)
        }
        guard !Task.isCancelled, isScopeCurrent(scope) else { return (.stale, false, cleanAgentId) }
        let currentSelectedHost = selectedHostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let matchesActiveSession = currentSelectedHost == capturedHostId
            && selectedAgentId == cleanAgentId
            && stageSelectionGeneration == capturedSelectionGeneration
        if targetsActiveSession && !matchesActiveSession {
            return (.stale, false, cleanAgentId)
        }
        return (outcome, matchesActiveSession, cleanAgentId)
    }

    // MARK: - Group 1: Stage & Composer (9 + 1 Helper)

    public func fetchStagePrependDelta(
        _ req: FfiAgentStagePrependRequest
    ) async -> FfiAgentStagePrependDelta? {
        await runCancellableDetached { core in
            core.agentStagePrependDelta(req: req)
        }
    }

    public func fetchStageTurnsSlice(
        hostId: String,
        agentId: String,
        startTurnIndex: UInt32,
        count: UInt32
    ) async -> [FfiStageTurn] {
        await runCancellableDetached { core in
            core.agentStageTurnsSlice(
                hostId: hostId,
                agentId: agentId,
                startTurnIndex: startTurnIndex,
                count: count
            )
        } ?? []
    }

    public func fetchContextOccupancy(
        hostId: String? = nil,
        agentId: String
    ) async -> OrbitScopedOutcome<FfiContextOccupancyBreakdown> {
        let (outcome, matchedActiveSession, cleanAgentId) = await runAgentScopedCoreRpc(
            hostId: hostId,
            agentId: agentId
        ) { core, hid, aid in
            try core.getContextOccupancy(hostId: hid, agentId: aid)
        }
        if case let .success(breakdown) = outcome {
            if !breakdown.agentId.isEmpty && breakdown.agentId != cleanAgentId {
                return .stale
            }
            if matchedActiveSession {
                contextOccupancyFetchEpoch &+= 1
                lastOccupancyFetchAtMs = Int64(Date().timeIntervalSince1970 * 1000)
                if activeContextOccupancy != breakdown {
                    activeContextOccupancy = breakdown
                }
            }
        }
        return outcome
    }

    public func compactAgentContextScoped(
        hostId: String? = nil,
        agentId: String
    ) async -> OrbitScopedOutcome<Void> {
        let (outcome, _, _) = await runAgentScopedCoreRpc(
            hostId: hostId,
            agentId: agentId
        ) { core, hid, aid in
            try core.compactAgentContext(hostId: hid, agentId: aid)
        }
        return outcome
    }

    public func sendPromptWithBehavior(
        hostId: String? = nil,
        agentId: String,
        prompt: String,
        displayPrompt: String? = nil,
        badges: [FfiPromptBadge] = [],
        behavior: FfiActiveTurnBehavior,
        messageId: String? = nil
    ) async -> OrbitScopedOutcome<Void> {
        await runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.sendPromptWithBehavior(
                req: FfiSendPromptWithBehaviorRequest(
                    hostId: hid,
                    agentId: agentId,
                    prompt: prompt,
                    displayPrompt: displayPrompt,
                    badges: badges,
                    behavior: behavior,
                    messageId: messageId
                )
            )
        }
    }

    public func previewRewindAgent(
        hostId: String? = nil,
        agentId: String,
        toSeq: UInt64
    ) async -> OrbitScopedOutcome<FfiRewindPreview> {
        await runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.previewRewindAgent(hostId: hid, agentId: agentId, toSeq: toSeq)
        }
    }

    public func loadLocalComposerDraft(draftKey: String) async throws -> String? {
        try Task.checkCancellation()
        guard let core else { return nil }
        let flag = OrbitDraftCancellationFlag()
        return try await withTaskCancellationHandler {
            try await runLocalDraftIO {
                if flag.isCancelled {
                    throw CancellationError()
                }
                return try core.getComposerDraft(draftKey: draftKey)
            }
        } onCancel: {
            flag.cancel()
        }
    }

    public func saveLocalComposerDraft(draftKey: String, draftJson: String) async throws {
        guard let core else { return }
        try await runLocalDraftIO { try core.setComposerDraft(draftKey: draftKey, draftJson: draftJson) }
    }

    public func deleteLocalComposerDraft(draftKey: String) async throws {
        guard let core else { return }
        try await runLocalDraftIO { try core.deleteComposerDraft(draftKey: draftKey) }
    }

    private func runLocalDraftIO<Value>(_ operation: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            localComposerDraftIOQueue.async {
                continuation.resume(with: Result { try operation() })
            }
        }
    }

    public func markAgentReadOnCore(hostId: String, agentId: String) {
        guard let core else { return }
        let cleanHost = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAgent = agentId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty, !cleanAgent.isEmpty else { return }
        coreWriteQueue.async {
            core.markAgentRead(hostId: cleanHost, agentId: cleanAgent)
        }
    }

    // MARK: - Group 2: Personal Agent & Workspace v2 / Dev Scripts (9)

    public func fetchPersonalAgentBriefing(
        primaryRouterHostId: String? = nil
    ) async -> FfiPersonalAgentBriefing? {
        await runCancellableDetached { core in
            core.personalAgentBriefing(primaryRouterHostId: primaryRouterHostId)
        }
    }

    public func fetchPersonalAgentActivity(
        hostId: String? = nil,
        limit: UInt32 = 50,
        sinceMs: Int64? = nil
    ) async -> OrbitScopedOutcome<[FfiPersonalAgentActivityEntry]> {
        await runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.listPersonalAgentActivity(hostId: hid, limit: limit, sinceMs: sinceMs)
        }
    }

    public func createWorkspaceV2(
        hostId: String? = nil,
        sourceCwd: String,
        title: String? = nil,
        isolation: FfiWorkspaceIsolation = .local,
        worktreeMode: FfiWorktreeCreateMode = .branchOff,
        worktreeBranch: String? = nil,
        baseRef: String? = nil,
        prNumber: UInt32? = nil
    ) async -> OrbitScopedOutcome<Void> {
        await runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.createWorkspaceV2(
                req: FfiCreateWorkspaceV2Request(
                    hostId: hid,
                    sourceCwd: sourceCwd,
                    title: title,
                    isolation: isolation,
                    worktreeMode: worktreeMode,
                    worktreeBranch: worktreeBranch,
                    baseRef: baseRef,
                    prNumber: prNumber
                )
            )
        }
    }

    public func archiveWorkspaceV2(
        hostId: String? = nil,
        workspaceId: String,
        keepAgentsUnclassified: Bool = true
    ) async -> OrbitScopedOutcome<Void> {
        await runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.archiveWorkspaceV2(
                hostId: hid,
                workspaceId: workspaceId,
                keepAgentsUnclassified: keepAgentsUnclassified
            )
        }
    }

    public func unarchiveWorkspace(
        hostId: String? = nil,
        workspaceId: String
    ) async -> OrbitScopedOutcome<Void> {
        await runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.unarchiveWorkspace(hostId: hid, workspaceId: workspaceId)
        }
    }

    public func renameWorkspaceConfirmed(
        hostId: String? = nil,
        workspaceId: String,
        title: String
    ) async -> OrbitScopedOutcome<Void> {
        await runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.renameWorkspaceConfirmed(
                hostId: hid,
                workspaceId: workspaceId,
                title: title
            )
        }
    }

    public func fetchWorkspaceScriptsConfirmed(
        hostId: String? = nil, workspaceId: String
    ) async -> OrbitScopedRpcOutcome<[FfiWorkspaceScriptInfo]> {
        await runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.fetchWorkspaceScriptsConfirmed(hostId: hid, workspaceId: workspaceId)
        }
    }

    public func requestWorkspaceScripts(
        hostId: String? = nil,
        workspaceId: String
    ) async -> OrbitScopedOutcome<Void> {
        await runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.requestWorkspaceScripts(hostId: hid, workspaceId: workspaceId)
        }
    }

    public func startWorkspaceScript(
        hostId: String? = nil,
        workspaceId: String,
        scriptName: String
    ) async -> OrbitScopedOutcome<Void> {
        await runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.startWorkspaceScript(
                hostId: hid,
                workspaceId: workspaceId,
                scriptName: scriptName
            )
        }
    }

    public func stopWorkspaceScript(
        hostId: String? = nil,
        workspaceId: String,
        scriptName: String
    ) async -> OrbitScopedOutcome<Void> {
        await runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.stopWorkspaceScript(
                hostId: hid,
                workspaceId: workspaceId,
                scriptName: scriptName
            )
        }
    }

    public func workspaceScripts(
        hostId: String? = nil,
        workspaceId: String
    ) -> [FfiWorkspaceScriptInfo] {
        guard let hid = hostId ?? selectedHostId else { return [] }
        return hostDetailsByHostId[hid]?.workspaceScripts?[workspaceId] ?? []
    }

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
        Task.detached(priority: .userInitiated) {
            core.startTerminalSlot(
                hostId: hid,
                cwd: resolvedCwd,
                cols: cols,
                rows: rows,
                slot: slot
            )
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

    public func forkConversationScoped(
        hostId: String,
        agentId: String,
        worktree: Bool
    ) {
        guard !hostId.isEmpty, !agentId.isEmpty else { return }
        OrbitHaptics.trigger(.action)
        Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await self.runScopedCoreRpc(hostId: hostId) { core, hid in
                try core.forkAgentRequest(
                    req: FfiForkAgentRequest(
                        hostId: hid,
                        sourceAgentId: agentId,
                        upToSeq: nil,
                        worktree: worktree,
                        branch: nil,
                        baseRef: nil,
                        title: nil,
                        initialPrompt: nil
                    )
                )
            }
            switch outcome {
            case let .success(result):
                OrbitHaptics.trigger(.success)
                self.reloadHostDetail(hostId)
                self.selectAgent(hostId: hostId, agentId: result.agent.agentId)
                self.markAgentReadOnCore(hostId: hostId, agentId: result.agent.agentId)
                self.showToast(
                    worktree
                        ? OrbitL10n.tr("Forked in worktree")
                        : OrbitL10n.tr("Forked conversation")
                )
            case .stale:
                break
            case let .failure(message):
                OrbitHaptics.trigger(.warning)
                self.showToast(message, isWarning: true)
            }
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
        if case .success = outcome, let hid = hostId?.trimmingCharacters(in: .whitespacesAndNewlines), !hid.isEmpty {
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
        let outcome = await runScopedCoreRpc(hostId: hostId) { core, hid in
            let raw = try core.refreshProviderModelsNowJson(hostId: hid, forceRefresh: forceRefresh)
            let cats = try JSONDecoder().decode([CatalogSummary].self, from: Data(raw.utf8))
            let total = cats.reduce(0) { $0 + $1.models.count }
            return (providers: cats.count, models: total)
        }
        if case .success = outcome, let hid = hostId?.trimmingCharacters(in: .whitespacesAndNewlines), !hid.isEmpty {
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
