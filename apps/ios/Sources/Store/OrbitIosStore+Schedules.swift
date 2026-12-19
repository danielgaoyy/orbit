import Foundation
import SwiftUI

extension OrbitIosStore {
    // MARK: - Fleet Daemon Version & One-Click Over-the-Wire Update

    public func isHostProtocolBehind(_ host: FfiHostCard) -> Bool {
        guard OrbitFormatters.isHostOnline(host.connectionState),
              let daemonProto = host.daemonProtocolVersion else {
            return false
        }
        return daemonProto < host.clientProtocolVersion
    }

    public func isHostDaemonOutdated(_ host: FfiHostCard) -> Bool {
        guard OrbitFormatters.isHostOnline(host.connectionState),
              let daemonSemver = OrbitFormatters.normalizeSemver(host.daemonVersion),
              let appSemver = OrbitFormatters.normalizeSemver(appShortVersion) else {
            return false
        }
        return OrbitFormatters.compareSemver(daemonSemver, appSemver) < 0
    }

    public func isVersionMismatchDismissed(for host: FfiHostCard) -> Bool {
        let key = OrbitAgentLogic.dismissedVersionKey(hostId: host.hostId, daemonVersion: host.daemonVersion)
        return dismissedVersionMismatchHosts.contains(key)
    }

    public var outdatedOnlineHosts: [FfiHostCard] {
        hosts.filter { isHostDaemonOutdated($0) || isHostProtocolBehind($0) }
    }

    public var bannerOutdatedOnlineHosts: [FfiHostCard] {
        outdatedOnlineHosts.filter { !isVersionMismatchDismissed(for: $0) }
    }

    public func dismissVersionMismatch(for hostId: String) {
        let daemonVersion = hosts.first(where: { $0.hostId == hostId })?.daemonVersion
        let key = OrbitAgentLogic.dismissedVersionKey(hostId: hostId, daemonVersion: daemonVersion)
        dismissedVersionMismatchHosts.insert(key)
        hapticLight()
    }

    public func upgradeHostDaemon(_ hostId: String, targetVersion: String? = nil) {
        guard let coreRef = core else { return }
        if hostUpgradeStates[hostId]?.isUpgrading == true { return }
        hostUpgradeStates[hostId] = HostDaemonUpgradeState(
            isUpgrading: true,
            statusMessage: "Upgrading daemon…",
            error: nil
        )
        hapticMedium()
        Task { @MainActor [weak self] in
            do {
                let message: String = try await Task.detached(priority: .userInitiated) {
                    try coreRef.upgradeHostDaemonOverWire(hostId: hostId, targetVersion: targetVersion)
                }.value
                guard let self else { return }
                self.hostUpgradeStates[hostId] = HostDaemonUpgradeState(
                    isUpgrading: false,
                    statusMessage: message.isEmpty ? "Upgrade triggered" : message,
                    error: nil
                )
                self.hapticSuccess()
                self.showToast(OrbitL10n.tr("Daemon upgrade sent"))
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                self.reconnectHost(hostId)
            } catch {
                guard let self else { return }
                let detail: String
                if case let FfiOrbitError.Core(msg) = error {
                    detail = msg
                } else {
                    detail = OrbitErrorFormatter.humanize(error)
                }
                self.hostUpgradeStates[hostId] = HostDaemonUpgradeState(
                    isUpgrading: false,
                    statusMessage: nil,
                    error: detail
                )
                self.hapticWarning()
            }
        }
    }

    public func upgradeAllOutdatedHosts() {
        for host in outdatedOnlineHosts {
            upgradeHostDaemon(host.hostId)
        }
    }

    // MARK: - Project Reordering

    public func moveProject(
        sortOrderKey: String, offset: Int, within projects: [FfiSidebarProjectGroup], hostId: String? = nil
    ) {
        guard let owner = projects.first(where: { $0.sortOrderKey == sortOrderKey })?.hostId,
              hostId == nil || hostId == owner else { return }
        let keys = projects.filter { $0.hostId == owner }.map(\.sortOrderKey)
        guard let index = keys.firstIndex(of: sortOrderKey) else { return }
        moveProject(offset: offset, hostProjectSortOrderKeys: keys, hostProjectIndex: index)
    }

    func moveProject(offset: Int, hostProjectSortOrderKeys keys: [String], hostProjectIndex index: Int) {
        guard keys.indices.contains(index) else { return }
        let movedKey = keys[index]
        let effectiveKeys: [String]
        if projectReorderRollback != nil {
            let hostKeys = Set(keys)
            let ordered = projectOrder.filter(hostKeys.contains)
            let orderedKeys = Set(ordered)
            effectiveKeys = ordered + keys.filter { !orderedKeys.contains($0) }
        } else {
            effectiveKeys = keys
        }
        guard let index = effectiveKeys.firstIndex(of: movedKey) else { return }
        let (targetIndex, overflow) = index.addingReportingOverflow(offset)
        guard !overflow, effectiveKeys.indices.contains(targetIndex), offset != 0 else { return }
        let updatedOrder = OrbitAgentLogic.reorderProjectKeys(
            existingOrder: projectOrder,
            targetHostProjectKeys: effectiveKeys,
            movedFromIndex: index,
            movedToOffset: offset > 0 ? targetIndex + 1 : targetIndex
        )

        if projectReorderRollback == nil {
            projectReorderRollback = (projectOrder, sidebarProjectSort)
        }
        projectReorderGeneration &+= 1
        let generation = projectReorderGeneration
        projectOrder = updatedOrder
        if sidebarProjectSort != .manual { sidebarProjectSort = .manual }
        hapticLight()
        guard let core else {
            projectReorderRollback = nil
            refreshSidebar()
            return
        }

        coreWriteQueue.async { [weak self] in
            let result = Result { try core.reorderProjects(orderedKeys: updatedOrder) }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.core === core else { return }
                // Serial writes can commit while a newer optimistic reorder is visible.
                if case .success(let committed) = result {
                    self.projectReorderRollback = (committed, .manual)
                }
                guard self.projectReorderGeneration == generation else { return }
                let rollback = self.projectReorderRollback
                self.projectReorderRollback = nil
                switch result {
                case .success(let committed):
                    if self.projectOrder != committed { self.projectOrder = committed }
                case .failure(let error):
                    if let rollback {
                        self.projectOrder = rollback.order
                        if self.sidebarProjectSort == .manual, rollback.sort != .manual {
                            self.sidebarProjectSort = rollback.sort
                        }
                    }
                    self.lastError = OrbitErrorFormatter.humanize(error)
                }
                self.refreshSidebar()
            }
        }
    }

    // MARK: - Automations (Cron Schedules & Heartbeats)

    public func createSchedule(
        name: String,
        cronExpr: String,
        prompt: String,
        cwd: String,
        provider: FfiProviderKind,
        mode: FfiSessionMode,
        worktree: Bool,
        archiveOnFinish: Bool
    ) {
        guard let hid = selectedHostId else { return }
        let req = FfiCreateScheduleRequest(
            hostId: hid,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            cronExpr: cronExpr.trimmingCharacters(in: .whitespacesAndNewlines),
            timezone: TimeZone.current.identifier,
            prompt: prompt.trimmingCharacters(in: .whitespacesAndNewlines),
            cwd: cwd,
            workspaceId: activeWorkspace?.workspaceId,
            provider: provider,
            acpAgentId: nil,
            model: selectedModel,
            effort: selectedEffort,
            fastMode: false,
            mode: mode,
            worktree: worktree,
            archiveOnFinish: archiveOnFinish,
            maxRuns: nil
        )
        guard let core else { return }
        Task {
            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.createSchedule(req: req)
            }
        }
        hapticSuccess()
        showToast(OrbitL10n.tr("Created automation"))
    }

    public func pauseSchedule(_ scheduleId: String) {
        guard let hid = selectedHostId, let core else { return }
        Task {
            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.pauseSchedule(hostId: hid, scheduleId: scheduleId)
            }
        }
        hapticLight()
    }

    public func resumeSchedule(_ scheduleId: String) {
        guard let hid = selectedHostId, let core else { return }
        Task {
            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.resumeSchedule(hostId: hid, scheduleId: scheduleId)
            }
        }
        hapticLight()
    }

    public func runScheduleOnce(_ scheduleId: String) {
        guard let hid = selectedHostId, let core else { return }
        Task {
            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.runScheduleOnce(hostId: hid, scheduleId: scheduleId)
            }
        }
        hapticLight()
        showToast(OrbitL10n.tr("Triggered automation run"))
    }

    public func deleteSchedule(_ scheduleId: String) {
        guard let hid = selectedHostId, let core else { return }
        Task {
            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.deleteSchedule(hostId: hid, scheduleId: scheduleId)
            }
        }
        hapticMedium()
        showToast(OrbitL10n.tr("Deleted automation"))
    }

    public func fetchScheduleRunsConfirmed(
        hostId: String? = nil, scheduleId: String, limit: UInt32? = 20
    ) async -> OrbitScopedRpcOutcome<[FfiScheduleRunRecord]> {
        await runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.fetchScheduleRunsConfirmed(hostId: hid, scheduleId: scheduleId, limit: limit)
        }
    }

    public func fetchScheduleRuns(_ scheduleId: String) {
        guard let hid = selectedHostId, let core else { return }
        let capturedEpoch = hostSelectionEpoch
        Task { @MainActor [weak self] in
            let runs: [FfiScheduleRunRecord] = await self?.runOnCoreRpcQueue {
                core.fetchScheduleRuns(hostId: hid, scheduleId: scheduleId, limit: 20)
                return core.scheduleRuns(hostId: hid, scheduleId: scheduleId)
            } ?? []
            guard let self,
                  self.core === core,
                  self.hostSelectionEpoch == capturedEpoch,
                  self.selectedHostId == hid else {
                return
            }
            if !runs.isEmpty || self.scheduleRunsCache[scheduleId] == nil {
                self.scheduleRunsCache[scheduleId] = runs
            }
        }
    }

    public func scheduleRuns(for scheduleId: String) -> [FfiScheduleRunRecord] {
        if let cached = scheduleRunsCache[scheduleId] {
            return cached
        }
        if let hid = selectedHostId, let core {
            let capturedEpoch = hostSelectionEpoch
            Task { @MainActor [weak self] in
                let live: [FfiScheduleRunRecord] = await self?.runOnCoreRpcQueue {
                    core.scheduleRuns(hostId: hid, scheduleId: scheduleId)
                } ?? []
                guard let self,
                      self.core === core,
                      self.hostSelectionEpoch == capturedEpoch,
                      self.selectedHostId == hid,
                      !live.isEmpty else {
                    return
                }
                if self.scheduleRunsCache[scheduleId] != live {
                    self.scheduleRunsCache[scheduleId] = live
                }
            }
        }
        return []
    }

    // MARK: - Stop Background Task (Desktop Parity)

    public func stopBackgroundTask(_ task: FfiSessionBackgroundTask) {
        guard let core, let hid = selectedHostId, let aid = selectedAgentId else { return }
        coreWriteQueue.async {
            core.interruptAgent(hostId: hid, agentId: aid)
        }
        hapticMedium()
        showToast(OrbitL10n.fmt("Interrupting %@…", task.title))
    }

}
