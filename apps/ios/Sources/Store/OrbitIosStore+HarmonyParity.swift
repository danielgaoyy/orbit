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
    func resolveHostCwd(hostId: String?, cwd: String?) -> String? {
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

    func missingHostCwdMessage(hostId: String?) -> String {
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
    func runCancellableDetached<T>(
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
        messageId: String? = nil,
        commandInvocation: FfiSlashCommandInvocation? = nil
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
                    messageId: messageId,
                    commandInvocation: commandInvocation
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

}
