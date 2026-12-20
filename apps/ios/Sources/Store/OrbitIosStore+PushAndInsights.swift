import Combine
import Foundation
import SwiftUI
import UIKit
import UserNotifications

@MainActor
private final class OrbitDeferredPushRegistry {
    private final class Entry {
        weak var store: OrbitIosStore?
        var pendingApnsToken: String?
        var pendingLiveActivityToken: String?
        var pendingPushActions: [OrbitDeepLinkAction] = []
        var pendingOnlineRegistration: Bool = false
        var readyCancellable: AnyCancellable?
        var hostsCancellable: AnyCancellable?

        init(store: OrbitIosStore) {
            self.store = store
        }

        var hasPendingCoreWork: Bool {
            pendingApnsToken != nil
                || pendingLiveActivityToken != nil
                || !pendingPushActions.isEmpty
        }

        var isEmpty: Bool {
            !hasPendingCoreWork && !pendingOnlineRegistration
        }
    }

    static let shared = OrbitDeferredPushRegistry()
    private var entries: [ObjectIdentifier: Entry] = [:]

    private func pruneStaleEntries() {
        entries = entries.filter { $0.value.store != nil }
    }

    private func entry(for store: OrbitIosStore, create: Bool) -> Entry? {
        pruneStaleEntries()
        let id = ObjectIdentifier(store)
        if let existing = entries[id], existing.store === store {
            return existing
        }
        guard create else { return nil }
        let created = Entry(store: store)
        entries[id] = created
        return created
    }

    private func cleanupIfEmpty(for id: ObjectIdentifier) {
        guard let existing = entries[id] else { return }
        if !existing.hasPendingCoreWork {
            existing.readyCancellable?.cancel()
            existing.readyCancellable = nil
        }
        if !existing.pendingOnlineRegistration {
            existing.hostsCancellable?.cancel()
            existing.hostsCancellable = nil
        }
        if existing.store == nil || existing.isEmpty {
            existing.readyCancellable?.cancel()
            existing.hostsCancellable?.cancel()
            entries.removeValue(forKey: id)
        }
    }

    private func observeCoreReady(for store: OrbitIosStore, entry: Entry) {
        guard entry.readyCancellable == nil else { return }
        entry.readyCancellable = store.$isCoreReady
            .filter { $0 }
            .sink { [weak self, weak store] _ in
                Task { @MainActor [weak self, weak store] in
                    guard let self, let store, store.core != nil else { return }
                    self.flushCoreReady(for: store)
                }
            }
    }

    func enqueueApnsToken(_ token: String, for store: OrbitIosStore) {
        guard let entry = entry(for: store, create: true) else { return }
        entry.pendingApnsToken = token
        observeCoreReady(for: store, entry: entry)
    }

    func clearPendingApnsToken(for store: OrbitIosStore) {
        let id = ObjectIdentifier(store)
        guard let entry = entry(for: store, create: false) else { return }
        entry.pendingApnsToken = nil
        cleanupIfEmpty(for: id)
    }

    func enqueueLiveActivityToken(_ token: String, for store: OrbitIosStore) {
        guard let entry = entry(for: store, create: true) else { return }
        entry.pendingLiveActivityToken = token
        observeCoreReady(for: store, entry: entry)
    }

    func clearPendingLiveActivityToken(for store: OrbitIosStore) {
        let id = ObjectIdentifier(store)
        guard let entry = entry(for: store, create: false) else { return }
        entry.pendingLiveActivityToken = nil
        cleanupIfEmpty(for: id)
    }

    func enqueuePushAction(_ action: OrbitDeepLinkAction, for store: OrbitIosStore) {
        guard let entry = entry(for: store, create: true) else { return }
        if entry.pendingPushActions.last != action {
            entry.pendingPushActions.append(action)
        }
        observeCoreReady(for: store, entry: entry)
    }

    func deferOnlineDeviceRegistration(for store: OrbitIosStore) {
        guard let entry = entry(for: store, create: true) else { return }
        entry.pendingOnlineRegistration = true
        guard entry.hostsCancellable == nil else { return }
        entry.hostsCancellable = store.$hosts
            .filter { hosts in
                hosts.contains { OrbitFormatters.isHostOnline($0.connectionState) }
            }
            .sink { [weak self, weak store] _ in
                Task { @MainActor [weak self, weak store] in
                    guard let self, let store, store.core != nil else { return }
                    self.flushOnlineRegistration(for: store)
                }
            }
    }

    func clearPendingOnlineRegistration(for store: OrbitIosStore) {
        let id = ObjectIdentifier(store)
        guard let entry = entry(for: store, create: false) else { return }
        entry.pendingOnlineRegistration = false
        cleanupIfEmpty(for: id)
    }

    private func flushCoreReady(for store: OrbitIosStore) {
        let id = ObjectIdentifier(store)
        guard let entry = entry(for: store, create: false), store.core != nil else { return }
        let apnsToken = entry.pendingApnsToken
        let liveToken = entry.pendingLiveActivityToken
        let actions = entry.pendingPushActions
        entry.pendingApnsToken = nil
        entry.pendingLiveActivityToken = nil
        entry.pendingPushActions.removeAll()
        cleanupIfEmpty(for: id)

        if let apnsToken {
            store.handleApnsDeviceToken(apnsToken)
        }
        if let liveToken {
            store.handleLiveActivityPushToken(liveToken)
        }
        for action in actions {
            store.dispatchPushDeepLinkAction(action)
        }
    }

    private func flushOnlineRegistration(for store: OrbitIosStore) {
        let id = ObjectIdentifier(store)
        guard let entry = entry(for: store, create: false), store.core != nil else { return }
        guard store.hosts.contains(where: { OrbitFormatters.isHostOnline($0.connectionState) }) else {
            return
        }
        entry.pendingOnlineRegistration = false
        cleanupIfEmpty(for: id)

        if let deviceToken = store.apnsDeviceTokenHex, !deviceToken.isEmpty {
            store.registerPushDeviceAcrossOnlineHosts(
                deviceToken: deviceToken,
                liveActivityToken: store.liveActivityTokenHex
            )
        } else if let liveToken = store.liveActivityTokenHex, !liveToken.isEmpty {
            store.handleLiveActivityPushToken(liveToken)
        }
    }
}

// MARK: - APNs Push, Live Activity, Transcript Export, Context Occupancy & Usage Insights

extension OrbitIosStore {

    // MARK: - APNs Push Notifications & ActivityKit Live Activity

    public func bindLiveActivityManager() {
        let manager = OrbitLiveActivityManager.shared
        manager.onLiveActivityTokenUpdated = { [weak self] tokenHex in
            self?.handleLiveActivityPushToken(tokenHex)
        }
        if let existingToken = manager.currentLiveActivityTokenHex,
           !existingToken.isEmpty {
            handleLiveActivityPushToken(existingToken)
        }
        syncLiveActivityFromFleetState()
    }

    public func setLiveActivitiesEnabled(_ enabled: Bool) {
        liveActivitiesEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "orbit.ios.liveActivitiesEnabled")
        syncLiveActivityFromFleetState()
    }

    public func requestPushPermissionsAndRegister() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { [weak self] granted, error in
            DispatchQueue.main.async { [weak self] in
                if let error {
                    self?.lastError = OrbitErrorFormatter.humanize(error)
                    return
                }
                guard granted else {
                    self?.showToast("Notifications disabled in iOS Settings")
                    return
                }
                UIApplication.shared.registerForRemoteNotifications()
            }
        }
    }

    public func handleApnsDeviceToken(_ tokenHex: String) {
        let cleanToken = tokenHex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanToken.isEmpty else { return }
        if apnsDeviceTokenHex != cleanToken {
            apnsDeviceTokenHex = cleanToken
        }
        guard let core else {
            OrbitDeferredPushRegistry.shared.enqueueApnsToken(cleanToken, for: self)
            return
        }
        OrbitDeferredPushRegistry.shared.clearPendingApnsToken(for: self)
        coreWriteQueue.async { _ = try? core.registerPushToken(platform: "apns", token: cleanToken) }
        registerPushDeviceAcrossOnlineHosts(deviceToken: cleanToken, liveActivityToken: liveActivityTokenHex)
    }

    public func handleApnsRegistrationError(_ error: Error) {
        #if !targetEnvironment(simulator)
        lastError = OrbitErrorFormatter.humanize(error)
        #endif
    }

    private func resolvePushDeviceId() async -> String {
        if let pushDeviceIdTask { return await pushDeviceIdTask.value }
        let task = Task<String, Never> {
            await OrbitCoreExecutor.shared.run(lane: .localStore) {
                OrbitKeychain.shared.stablePushDeviceId()
            }
        }
        pushDeviceIdTask = task
        return await task.value
    }

    public func handleLiveActivityPushToken(_ tokenHex: String) {
        let cleanToken = tokenHex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanToken.isEmpty else { return }
        if liveActivityTokenHex != cleanToken {
            liveActivityTokenHex = cleanToken
        }
        guard let core else {
            OrbitDeferredPushRegistry.shared.enqueueLiveActivityToken(cleanToken, for: self)
            return
        }
        OrbitDeferredPushRegistry.shared.clearPendingLiveActivityToken(for: self)
        let onlineHosts = hosts.filter { OrbitFormatters.isHostOnline($0.connectionState) }
        guard !onlineHosts.isEmpty else {
            OrbitDeferredPushRegistry.shared.deferOnlineDeviceRegistration(for: self)
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let deviceId = await self.resolvePushDeviceId()
            let snapshotsByHostId: [String: FfiPushDevicesSnapshot] = await self.runOnCoreRpcQueue(lane: .utility) {
                var snaps: [String: FfiPushDevicesSnapshot] = [:]
                for host in onlineHosts {
                    if let next = try? core.registerLiveActivityToken(
                        hostId: host.hostId,
                        deviceId: deviceId,
                        liveActivityToken: cleanToken
                    ) {
                        snaps[host.hostId] = next
                    }
                }
                return snaps
            }
            guard self.core === core,
                  let selectedHost = self.selectedHostId,
                  let matchingSnap = snapshotsByHostId[selectedHost] else { return }
            self.pushDevicesSnapshot = matchingSnap
        }
    }

    public func handlePushNotificationTap(userInfo: [AnyHashable: Any]) {
        guard let action = OrbitPushDeepLinkLogic.parseNotificationUserInfo(userInfo) else { return }
        guard core != nil else {
            OrbitDeferredPushRegistry.shared.enqueuePushAction(action, for: self)
            return
        }
        dispatchPushDeepLinkAction(action)
    }

    fileprivate func dispatchPushDeepLinkAction(_ action: OrbitDeepLinkAction) {
        switch action {
        case let .openSession(hostId, agentId):
            navigateToSessionFromDeepLink(hostId: hostId, agentId: agentId)
        case let .pairHost(uri):
            handleScannedOrPastedUri(uri)
        case let .syncLogin(uri):
            handleScannedOrPastedUri(uri)
        }
    }

    public func registerPushDeviceAcrossOnlineHosts(deviceToken: String, liveActivityToken: String?) {
        let cleanToken = deviceToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanToken.isEmpty else { return }
        guard let core else {
            OrbitDeferredPushRegistry.shared.enqueueApnsToken(cleanToken, for: self)
            return
        }
        let onlineHosts = hosts.filter { OrbitFormatters.isHostOnline($0.connectionState) }
        guard !onlineHosts.isEmpty else {
            OrbitDeferredPushRegistry.shared.deferOnlineDeviceRegistration(for: self)
            return
        }
        OrbitDeferredPushRegistry.shared.clearPendingOnlineRegistration(for: self)
        let deviceName = UIDevice.current.name
        #if DEBUG
        let isSandbox = true
        #else
        let isSandbox = false
        #endif
        Task { @MainActor [weak self] in
            guard let self else { return }
            let deviceId = await self.resolvePushDeviceId()
            let req = FfiRegisterPushDeviceRequest(
                deviceId: deviceId,
                platform: .apns,
                deviceName: deviceName,
                deviceToken: cleanToken,
                sandbox: isSandbox,
                liveActivityToken: liveActivityToken
            )
            let snapshotsByHostId: [String: FfiPushDevicesSnapshot] = await self.runOnCoreRpcQueue(lane: .utility) {
                var snaps: [String: FfiPushDevicesSnapshot] = [:]
                for host in onlineHosts {
                    if let next = try? core.registerPushDevice(hostId: host.hostId, req: req) {
                        snaps[host.hostId] = next
                    }
                }
                return snaps
            }
            guard self.core === core,
                  let selectedHost = self.selectedHostId,
                  let matchingSnap = snapshotsByHostId[selectedHost] else { return }
            self.pushDevicesSnapshot = matchingSnap
        }
    }

    public func refreshPushDevices() {
        guard let core, let hid = selectedHostId else { return }
        let hostEpoch = hostSelectionEpoch
        pushBusy = true
        Task { @MainActor [weak self] in
            let snap: FfiPushDevicesSnapshot? = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                try? core.listPushDevices(hostId: hid)
            }
            guard let self,
                  self.core === core,
                  self.selectedHostId == hid,
                  self.hostSelectionEpoch == hostEpoch else { return }
            self.pushBusy = false
            if let snap {
                self.pushDevicesSnapshot = snap
            }
        }
    }

    public func updatePushPreferences(_ prefs: PushPreferences) {
        guard let core, let hid = selectedHostId else { return }
        let hostEpoch = hostSelectionEpoch
        pushBusy = true
        let req = UpdatePushPreferencesRequest(
            preferences: prefs,
            gatewayAuthToken: nil,
            keepExistingGatewayToken: true
        )
        Task { @MainActor [weak self] in
            do {
                let snap: FfiPushDevicesSnapshot = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.updatePushPreferences(hostId: hid, req: req)
                }
                guard let self,
                      self.core === core,
                      self.selectedHostId == hid,
                      self.hostSelectionEpoch == hostEpoch else { return }
                self.pushBusy = false
                self.pushDevicesSnapshot = snap
                self.hapticLight()
            } catch {
                guard let self,
                      self.core === core,
                      self.selectedHostId == hid,
                      self.hostSelectionEpoch == hostEpoch else { return }
                self.pushBusy = false
                self.lastError = OrbitErrorFormatter.humanize(error)
            }
        }
    }

    public func sendTestPushNotification() {
        guard let core, let hid = selectedHostId else { return }
        let hostEpoch = hostSelectionEpoch
        pushBusy = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            let deviceId = await self.resolvePushDeviceId()
            do {
                let res: PushTestResultView = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.testPushNotification(hostId: hid, deviceId: deviceId)
                }
                guard self.core === core,
                      self.selectedHostId == hid,
                      self.hostSelectionEpoch == hostEpoch else { return }
                self.pushBusy = false
                self.hapticSuccess()
                self.showToast("\(res.delivered)/\(res.attempted) · \(res.detail)")
            } catch {
                guard self.core === core,
                      self.selectedHostId == hid,
                      self.hostSelectionEpoch == hostEpoch else { return }
                self.pushBusy = false
                self.lastError = OrbitErrorFormatter.humanize(error)
            }
        }
    }

    public func syncLiveActivityFromFleetState() {
        syncLiveActivityFromFleetState(stageAgent: nil)
    }

    func syncLiveActivityFromFleetState(stageAgent: FfiAgentCard?) {
        let manager = OrbitLiveActivityManager.shared
        guard liveActivitiesEnabled else {
            manager.submitPresentation(.disabled)
            return
        }
        let stageCardForSelected: FfiAgentCard? = {
            if let stageAgent { return stageAgent }
            if let sa = stageState.agentStage?.agent,
               sa.agentId == selectedAgentId,
               (agentStageHostId == nil || agentStageHostId == selectedHostId) {
                if let detailCard = activeAgent, sa.latestSeq <= detailCard.latestSeq {
                    return detailCard
                }
                return sa
            }
            return activeAgent
        }()

        func makeCandidate(host: FfiHostCard, agent: FfiAgentCard) -> OrbitLiveActivityCandidate {
            let isSelected = host.hostId == selectedHostId && agent.agentId == selectedAgentId
            let pending = max(agent.isAwaitingPermission ? 1 : 0, isSelected ? activePendingDecisionItems.count : 0)
            return OrbitLiveActivityCandidate(
                hostId: host.hostId,
                agentId: agent.agentId,
                isSelected: isSelected,
                isForegroundRunning: agent.isForegroundRunning,
                isAwaitingPermission: agent.isAwaitingPermission,
                hasPendingAsyncWork: agent.hasPendingAsyncWork || agent.hasRunningSubagents,
                pendingDecisionCount: pending
            )
        }

        var entriesByKey: [String: (host: FfiHostCard, agent: FfiAgentCard)] = [:]
        let selectedCandidate: OrbitLiveActivityCandidate? = {
            guard let host = activeHost, let agent = stageCardForSelected else { return nil }
            entriesByKey["\(host.hostId)::\(agent.agentId)"] = (host, agent)
            return makeCandidate(host: host, agent: agent)
        }()

        let trackedCandidate: OrbitLiveActivityCandidate? = {
            guard let previous = manager.lastPresentedSession,
                  let host = hosts.first(where: { $0.hostId == previous.hostId }) else { return nil }
            let resolved: FfiAgentCard?
            if host.hostId == selectedHostId, let stageCardForSelected, stageCardForSelected.agentId == previous.agentId {
                resolved = stageCardForSelected
            } else {
                resolved = hostDetailsByHostId[host.hostId]?.agents.first(where: { $0.agentId == previous.agentId })
            }
            guard let agent = resolved else { return nil }
            entriesByKey["\(host.hostId)::\(agent.agentId)"] = (host, agent)
            return makeCandidate(host: host, agent: agent)
        }()

        var otherCandidates: [OrbitLiveActivityCandidate] = []
        for entry in liveFleetSessions {
            let isSelected = entry.host.hostId == selectedHostId && entry.agent.agentId == selectedAgentId
            if isSelected { continue }
            guard entry.agent.isAwaitingPermission || entry.agent.isForegroundRunning else { continue }
            entriesByKey["\(entry.host.hostId)::\(entry.agent.agentId)"] = entry
            otherCandidates.append(makeCandidate(host: entry.host, agent: entry.agent))
        }

        guard let chosen = OrbitLiveActivityStabilityLogic.selectPriorityCandidate(
            selected: selectedCandidate,
            currentlyTracked: trackedCandidate,
            otherActiveCandidates: otherCandidates
        ),
              let target = entriesByKey["\(chosen.hostId)::\(chosen.agentId)"] else {
            manager.submitPresentation(.noSession)
            return
        }

        let agent = target.agent
        let isActive = target.host.hostId == selectedHostId && agent.agentId == selectedAgentId
        let pending = max(agent.isAwaitingPermission ? 1 : 0, isActive ? activePendingDecisionItems.count : 0)
        // Keep Live Activity alive in-place when tracking a session with active subagents/async work
        // so brief parent idle gaps between subagent waves don't end and re-request a fresh banner.
        let effectivelyRunning = agent.isForegroundRunning
            || (chosen.hasPendingAsyncWork && manager.isActivityActive
                && manager.lastPresentedSession?.hostId == target.host.hostId
                && manager.lastPresentedSession?.agentId == agent.agentId)
        let resolvedTurnStartedAtMs: Int64? = agent.foregroundStartedAtMs
            ?? (isActive ? stageState.agentStage?.turns.last?.startedAtMs : nil)
        manager.submitPresentation(.session(.init(
            hostId: target.host.hostId,
            hostName: OrbitFormatters.compactHostLabel(for: target.host, in: hosts),
            agentId: agent.agentId,
            agentTitle: agent.title,
            providerLabel: agent.providerLabel,
            statusLabel: agent.statusLabel,
            isRunning: effectivelyRunning,
            pendingDecisionCount: pending,
            turnStartedAtMs: resolvedTurnStartedAtMs
        )))
    }

    // MARK: - Transcript Export & Session Usage

    public func exportActiveTranscript(
        format: FfiExportFormat,
        includeThinking: Bool,
        includeToolCalls: Bool,
        includeTimestamps: Bool
    ) async throws -> (exported: FfiExportedTranscript, fileURL: URL) {
        guard let core, let hid = selectedHostId, let aid = selectedAgentId else {
            throw OrbitStorageError.applicationSupportUnavailable
        }
        let options = FfiExportOptions(
            format: format,
            includeThinking: includeThinking,
            includeToolCalls: includeToolCalls,
            includeTimestamps: includeTimestamps
        )
        let exported: FfiExportedTranscript = try await runOnCoreRpcQueue(lane: .userInitiated) {
            try core.exportAgentTranscript(hostId: hid, agentId: aid, options: options)
        }

        let safeName = (exported.suggestedFilename as NSString).lastPathComponent
        let finalName = ["", ".", "..", "/"].contains(safeName) ? "orbit-transcript.md" : safeName
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbit-exports", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let fileURL = tempDir.appendingPathComponent(finalName)
        try Data(exported.content.utf8).write(to: fileURL, options: [.atomic])
        return (exported, fileURL)
    }

    public func refreshActiveSessionUsage() {
        guard let core, let hid = selectedHostId, let aid = selectedAgentId, !aid.hasPrefix("opt_") else {
            activeSessionUsage = nil
            return
        }
        let hostEpoch = hostSelectionEpoch
        Task { @MainActor [weak self] in
            let usage: SessionUsage? = await OrbitCoreExecutor.shared.run(lane: .utility) {
                try? core.getSessionUsage(hostId: hid, agentId: aid)
            }
            guard let self,
                  self.core === core,
                  self.hostSelectionEpoch == hostEpoch,
                  self.selectedHostId == hid,
                  self.selectedAgentId == aid else { return }
            self.activeSessionUsage = usage
        }
    }

    // MARK: - Context Occupancy & Host Usage Insights

    internal func resetActiveSessionOccupancyState(clearInsights: Bool) {
        if activeSessionUsage != nil { activeSessionUsage = nil }
        if activeContextOccupancy != nil { activeContextOccupancy = nil }
        contextOccupancyFetchEpoch &+= 1
        contextOccupancyPollTask?.cancel()
        contextOccupancyPollTask = nil
        lastOccupancyLatestSeq = 0
        lastOccupancyRunningState = false
        lastOccupancyFetchAtMs = 0
        if clearInsights {
            if usageInsights != nil { usageInsights = nil }
            usageInsightsFetchEpoch &+= 1
        }
    }

    internal func observeActiveAgentOccupancySignals() {
        syncContextOccupancyPolling()
        guard let aid = selectedAgentId, !aid.isEmpty, !aid.hasPrefix("opt_") else {
            return
        }
        let nowRunning = isActiveAgentRunning
        let nowSeq = max(agentStage?.latestSeq ?? 0, activeAgent?.latestSeq ?? 0)
        let settledTransition = lastOccupancyRunningState && !nowRunning
        lastOccupancyRunningState = nowRunning
        lastOccupancyLatestSeq = nowSeq

        if settledTransition, activeSessionUsage != nil {
            refreshActiveSessionUsage()
        }
    }

    /// Context occupancy is fetched strictly on-demand (opening the `•••` menu, viewing
    /// `ContextOccupancyDetailSheet`, or tapping Refresh/Compact). Never run background polling loops.
    internal func syncContextOccupancyPolling() {
        contextOccupancyPollTask?.cancel()
        contextOccupancyPollTask = nil
    }

    public func refreshContextOccupancy(force: Bool = false) {
        guard let hid = selectedHostId,
              !hid.isEmpty,
              let aid = selectedAgentId,
              !aid.isEmpty,
              !aid.hasPrefix("opt_") else {
            contextOccupancyFetchEpoch &+= 1
            if activeContextOccupancy != nil {
                activeContextOccupancy = nil
            }
            return
        }
        guard let core else { return }
        let nowMs = OrbitNumericSafety.clampedInt64Milliseconds(fromSeconds: Date().timeIntervalSince1970)
        if !force && (nowMs - lastOccupancyFetchAtMs) < 2_500 {
            return
        }
        lastOccupancyFetchAtMs = nowMs
        contextOccupancyFetchEpoch &+= 1
        let epoch = contextOccupancyFetchEpoch
        let hostEpoch = hostSelectionEpoch
        let selectionGen = stageSelectionGeneration
        Task { @MainActor [weak self] in
            guard let self else { return }
            let breakdown: FfiContextOccupancyBreakdown? = await self.runOnCoreRpcQueue {
                try? core.getContextOccupancy(hostId: hid, agentId: aid)
            }
            guard !Task.isCancelled,
                  self.core === core,
                  self.contextOccupancyFetchEpoch == epoch,
                  self.hostSelectionEpoch == hostEpoch,
                  self.stageSelectionGeneration == selectionGen,
                  self.selectedHostId == hid,
                  self.selectedAgentId == aid else {
                return
            }
            if let breakdown,
               breakdown.agentId.isEmpty || breakdown.agentId == aid,
               self.activeContextOccupancy != breakdown {
                self.activeContextOccupancy = breakdown
            }
        }
    }

    public func setUsageInsightsDays(_ days: UInt32) {
        let clamped: UInt32 = (days == 7) ? 7 : 30
        if usageInsightsDays != clamped {
            usageInsightsDays = clamped
        }
        refreshUsageInsights(days: clamped)
    }

    public func refreshUsageInsights(days: UInt32? = nil) {
        let targetDays: UInt32 = (days ?? usageInsightsDays) == 7 ? 7 : 30
        if usageInsightsDays != targetDays {
            usageInsightsDays = targetDays
        }
        guard let core, let hid = selectedHostId, !hid.isEmpty else {
            usageInsights = nil
            return
        }
        usageInsightsFetchEpoch &+= 1
        let epoch = usageInsightsFetchEpoch
        let hostEpoch = hostSelectionEpoch
        Task { @MainActor [weak self] in
            guard let self else { return }
            let snapshot: FfiUsageInsightsSnapshot? = await self.runOnCoreRpcQueue {
                try? core.getUsageInsights(hostId: hid, days: targetDays)
            }
            guard self.core === core,
                  self.hostSelectionEpoch == hostEpoch,
                  self.usageInsightsFetchEpoch == epoch,
                  self.selectedHostId == hid,
                  self.usageInsightsDays == targetDays else {
                return
            }
            if let snapshot, self.usageInsights != snapshot {
                self.usageInsights = snapshot
            }
        }
    }

    public func compactActiveSessionContext() {
        guard let core, let hid = selectedHostId, let aid = selectedAgentId, !aid.hasPrefix("opt_") else {
            hapticWarning()
            showToast("Start a session first to compact context")
            return
        }
        let providerSnap = selectedProvider
        let cwdSnap = activeCwd
        let busySnap = isActiveAgentTurnBusy
        let useServerQueue = selectedHostDetail?.host.supportsServerQueue == true
        hapticLight()
        Task { @MainActor [weak self] in
            let item = QueuedPromptItem(
                text: "/compact",
                slashDirective: .compact,
                attachedContexts: [],
                quotedDiffSnippets: []
            )
            let composed: FfiComposedPrompt = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                let composed = core.composePrompt(
                    req: FfiComposePromptRequest(
                        provider: providerSnap,
                        rawText: "/compact",
                        explicitDirective: .compact,
                        hostId: hid,
                        cwd: cwdSnap,
                        contexts: [],
                        quotes: [],
                        pastes: []
                    )
                )
                guard !composed.isEmpty else { return composed }
                if busySnap {
                    if useServerQueue {
                        _ = core.enqueuePrompt(
                            hostId: hid,
                            agentId: aid,
                            prompt: composed.wirePrompt,
                            displayPrompt: composed.displayPrompt,
                            badges: composed.badges,
                            queueId: item.id
                        )
                    }
                } else {
                    core.sendPromptWithMeta(
                        hostId: hid,
                        agentId: aid,
                        prompt: composed.wirePrompt,
                        displayPrompt: composed.displayPrompt,
                        badges: composed.badges
                    )
                }
                return composed
            }
            guard let self, self.core === core, !composed.isEmpty else { return }
            if busySnap {
                let key = "\(hid)::\(aid)"
                var queue = self.queuedPromptsByAgent[key] ?? []
                queue.append(item)
                self.queuedPromptsByAgent[key] = queue
                self.showToast("Queued /compact after current turn")
            } else {
                if self.selectedHostId == hid && aid == self.selectedAgentId {
                    self.reloadAgentStage(hostId: hid, agentId: aid)
                }
                self.timelineChangedSubject.send((hostId: hid, agentId: aid))
                self.showToast("Compacting context…")
            }
        }
    }
}
