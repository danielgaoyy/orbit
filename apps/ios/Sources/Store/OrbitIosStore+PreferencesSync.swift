import Foundation
import SwiftUI

extension OrbitIosStore {
    // MARK: - General Preferences (Aligned with Desktop Settings)

    public static func sessionModeFromRaw(_ raw: String) -> FfiSessionMode {
        switch raw.lowercased() {
        case "default", "ask": return .default
        case "plan": return .plan
        case "auto", "guardian": return .auto
        case "full_access", "full": return .fullAccess
        default: return .acceptEdits
        }
    }

    public static func rawFromSessionMode(_ mode: FfiSessionMode) -> String {
        switch OrbitFormatters.normalizePermissionMode(mode) {
        case .default, .custom: return "default"
        case .plan: return "plan"
        case .acceptEdits: return "accept_edits"
        case .auto: return "auto"
        case .fullAccess: return "full_access"
        }
    }

    public func setStepDisplayMode(_ mode: FfiStepDisplayMode) {
        let resolved = OrbitStepDisplayMode.fromFfi(mode)
        stepDisplayMode = resolved
        if coalesceExploration != resolved.coalescesExploration {
            coalesceExploration = resolved.coalescesExploration
        }
        UserDefaults.standard.set(resolved.rawValue, forKey: Self.stepDisplayModeDefaultsKey)
        UserDefaults.standard.set(resolved.coalescesExploration, forKey: Self.coalesceExplorationDefaultsKey)
        refreshStageProjection()
        updateUiPreferencesPatch(FfiClientUiPreferencesPatch(stepDisplayMode: mode))
        hapticLight()
    }

    public func setStepDisplayMode(_ mode: OrbitStepDisplayMode) {
        setStepDisplayMode(mode.ffiValue)
    }

    public func setCoalesceExploration(_ enabled: Bool) {
        setStepDisplayMode(OrbitStepDisplayMode.fromLegacyCoalesceExploration(enabled).ffiValue)
    }

    public func setDefaultPermissionMode(_ mode: FfiSessionMode) {
        let normalized = OrbitFormatters.normalizePermissionMode(mode)
        guard normalized != .plan else { return }
        let raw = Self.rawFromSessionMode(normalized)
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        defaultPermissionModeRaw = raw
        defaultPermissionModeUpdatedAtMs = nowMs
        UserDefaults.standard.set(raw, forKey: Self.defaultPermissionModeDefaultsKey)
        UserDefaults.standard.set(nowMs, forKey: Self.defaultPermissionModeUpdatedAtMsDefaultsKey)
        if isDraftNewSession {
            selectedMode = normalized
        }
        if let core {
            Task {
                await OrbitCoreExecutor.shared.run(lane: .localStore) {
                    core.setAccountDefaultMode(mode: normalized, updatedAtMs: nowMs)
                }
            }
        }
        updateUiPreferencesPatch(FfiClientUiPreferencesPatch(defaultSessionMode: raw))
        hapticLight()
    }


    // MARK: - End-to-End Encrypted Cloud Sync (Orbit Cloud Sync Worker + D1)

    public func refreshCloudSyncStatus() {
        guard let core else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let status: FfiCloudSyncStatus = await self.runOnCoreRpcQueue(lane: .localStore) {
                core.cloudSyncStatus()
            }
            guard self.core === core else { return }
            self.cloudSyncStatus = status
        }
    }

    /// Synchronous compatibility wrapper retained for existing view callers until Wave B4/B5 adopts `generateCloudSyncPassphraseAsync()`.
    public func generateCloudSyncPassphrase() -> String {
        core?.cloudSyncGeneratePassphrase() ?? ""
    }

    public func generateCloudSyncPassphraseAsync() async -> String {
        guard let core else { return "" }
        return await OrbitCoreExecutor.shared.run(lane: .localStore) {
            core.cloudSyncGeneratePassphrase()
        }
    }

    public func setCloudServerUrl(_ serverUrl: String?) {
        let trimmed = serverUrl?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effective = (trimmed?.isEmpty == false) ? trimmed : nil
        mutateCloudStatus { try $0.cloudSyncSetServerUrl(serverUrl: effective) }
    }

    public func startCloudLogin(provider: FfiCloudAuthProvider, serverUrlOverride: String? = nil) {
        guard let core = self.core else { return }
        cloudDeviceFlowTask?.cancel()
        cloudSyncBusy = true
        cloudSyncError = nil
        let cleanUrl = serverUrlOverride?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveUrl = (cleanUrl?.isEmpty == false) ? cleanUrl : nil
        let providerLabel = provider == .google ? "Google" : "GitHub"

        cloudDeviceFlowTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let started: FfiCloudAuthFlowStart = try await self.runOnCoreRpcQueue(lane: .userInitiated) {
                    try core.cloudSyncStartAuthFlow(provider: provider, serverUrlOverride: effectiveUrl)
                }
                guard !Task.isCancelled, self.core === core else { return }
                self.cloudSyncBusy = false
                self.cloudSyncAuthFlow = started
                self.cloudSyncError = nil

                if let url = URL(string: started.authorizeUrl) {
                    // OAuth sign-in intentionally opens in the system browser.
                    _ = await UIApplication.shared.open(url)
                }

                var intervalSecs = max(UInt64(2), started.intervalSecs)
                let deadline = Date().addingTimeInterval(TimeInterval(started.expiresInSecs))

                while !Task.isCancelled && Date() < deadline {
                    try? await Task.sleep(nanoseconds: intervalSecs * 1_000_000_000)
                    guard !Task.isCancelled, self.core === core else { return }
                    let polled: FfiCloudSyncDevicePoll = try await self.runOnCoreRpcQueue(lane: .userInitiated) {
                        try core.cloudSyncPollAuthFlow(
                            flowId: started.flowId,
                            pollSecret: started.pollSecret,
                            serverUrlOverride: effectiveUrl
                        )
                    }
                    guard !Task.isCancelled, self.core === core else { return }
                    switch polled.status {
                    case .pending:
                        continue
                    case .slowDown:
                        intervalSecs = max(intervalSecs + 2, polled.intervalSecs ?? 5)
                    case .authorized:
                        let nextStatus: FfiCloudSyncStatus
                        if let syncStatus = polled.syncStatus {
                            nextStatus = syncStatus
                        } else {
                            nextStatus = await self.runOnCoreRpcQueue(lane: .localStore) {
                                core.cloudSyncStatus()
                            }
                        }
                        guard !Task.isCancelled, self.core === core else { return }
                        self.cloudSyncAuthFlow = nil
                        self.cloudSyncStatus = nextStatus
                        self.cloudSyncError = nil
                        self.hapticSuccess()
                        if let login = nextStatus.accountLogin {
                            self.showToast(OrbitL10n.fmt("Signed in with %@ as %@", providerLabel, login))
                        } else {
                            self.showToast(OrbitL10n.fmt("Signed in with %@", providerLabel))
                        }
                        if nextStatus.state == .ready {
                            self.syncCloudNow()
                        }
                        return
                    case .expired, .denied:
                        self.cloudSyncAuthFlow = nil
                        self.cloudSyncError = polled.error ?? OrbitL10n.tr("Cloud sign-in did not complete.")
                        return
                    }
                }
                if !Task.isCancelled, self.core === core {
                    self.cloudSyncAuthFlow = nil
                    self.cloudSyncError = OrbitL10n.tr("Sign-in timed out — please try again.")
                }
            } catch {
                if !Task.isCancelled, self.core === core {
                    self.cloudSyncBusy = false
                    self.cloudSyncAuthFlow = nil
                    self.cloudSyncError = Self.describeCloudSyncError(error)
                }
            }
        }
    }

    public func cancelCloudLogin() {
        cloudDeviceFlowTask?.cancel()
        cloudDeviceFlowTask = nil
        cloudSyncBusy = false
        cloudSyncAuthFlow = nil
        cloudSyncError = nil
    }

    public func unlockCloudSyncWithPassphrase(_ passphrase: String) {
        guard let core = self.core else { return }
        let trimmed = passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            cloudSyncError = OrbitL10n.tr("Sync Passphrase cannot be empty.")
            return
        }
        cloudSyncBusy = true
        cloudSyncError = nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let (result, status): (FfiCloudSyncResult, FfiCloudSyncStatus) = try await self.runOnCoreRpcQueue(lane: .userInitiated) {
                    let res = try core.cloudSyncUnlockWithPassphrase(passphrase: trimmed)
                    return (res, core.cloudSyncStatus())
                }
                guard self.core === core else { return }
                self.cloudSyncBusy = false
                self.cloudSyncStatus = status
                self.cloudSyncError = nil
                self.hydrateCloudSyncPreferences()
                self.reloadFleet()
                self.refreshSidebar()
                self.hapticSuccess()
                self.showToast(Self.formatCloudSyncResult(result))
            } catch {
                let status: FfiCloudSyncStatus = await self.runOnCoreRpcQueue(lane: .localStore) {
                    core.cloudSyncStatus()
                }
                guard self.core === core else { return }
                self.cloudSyncBusy = false
                self.cloudSyncStatus = status
                self.cloudSyncError = Self.describeCloudSyncError(error)
            }
        }
    }

    public func syncCloudNow() {
        guard let core = self.core else { return }
        cloudSyncBusy = true
        cloudSyncError = nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let (result, status): (FfiCloudSyncResult, FfiCloudSyncStatus) = try await self.runOnCoreRpcQueue(lane: .userInitiated) {
                    let res = try core.cloudSyncNow()
                    return (res, core.cloudSyncStatus())
                }
                guard self.core === core else { return }
                self.cloudSyncBusy = false
                self.cloudSyncStatus = status
                self.cloudSyncError = nil
                self.hydrateCloudSyncPreferences()
                self.reloadFleet()
                self.refreshSidebar()
                self.hapticSuccess()
                self.showToast(Self.formatCloudSyncResult(result))
            } catch {
                let status: FfiCloudSyncStatus = await self.runOnCoreRpcQueue(lane: .localStore) {
                    core.cloudSyncStatus()
                }
                guard self.core === core else { return }
                self.cloudSyncBusy = false
                self.cloudSyncStatus = status
                self.cloudSyncError = Self.describeCloudSyncError(error)
            }
        }
    }

    public func hydrateUiPreferencesFromCore() {
        guard let core else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let fetched: (FfiClientUiPreferences, FfiPrimaryRouterSelection?, [String]) =
                await self.runOnCoreRpcQueue(lane: .localStore) {
                    let prefs = core.uiPreferences()
                    let routerSelection = core.getPrimaryRouterSelection()
                    let cloudJson = core.cloudSyncGetPreferencesJson()
                    let undismissed: [String] = {
                        guard let data = cloudJson.data(using: .utf8),
                              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                              let rawIds = obj["undismissedGoalIds"] as? [String] else {
                            return []
                        }
                        return rawIds
                    }()
                    return (prefs, routerSelection, undismissed)
                }
            guard self.core === core else { return }
            self.syncedPrimaryRouterSelection = fetched.1
            if !fetched.2.isEmpty {
                self.composerState.mergeSyncedUndismissedGoalIds(fetched.2)
            }
            self.applyUiPreferences(fetched.0)
        }
    }

    public func hydrateCloudSyncPreferences() {
        hydrateUiPreferencesFromCore()
    }

    func applyUiPreferences(_ prefs: FfiClientUiPreferences) {
        guard prefs.updatedAtMs > 0 else { return }

        var sidebarChanged = false
        var stageProjectionChanged = false
        var localeChanged = false

        isApplyingCloudPrefs = true
        do {
            defer { isApplyingCloudPrefs = false }

            let nextSort = OrbitSidebarProjectSort.fromFfi(prefs.sidebarSortMode)
            if sidebarProjectSort != nextSort {
                sidebarProjectSort = nextSort
                sidebarChanged = true
            }
            let nextFilter = OrbitSidebarThreadFilter.fromFfi(prefs.sidebarFilterMode)
            if sidebarThreadFilter != nextFilter {
                sidebarThreadFilter = nextFilter
                sidebarChanged = true
            }
            let nextCollapsedProjects = Set(prefs.collapsedProjectIds)
            if collapsedProjectIds != nextCollapsedProjects {
                collapsedProjectIds = nextCollapsedProjects
                sidebarChanged = true
            }
            let prevCollapsedWorkspaces = collapsedWorkspaceIds
            let nextCollapsedWorkspaces = Set(prefs.collapsedWorkspaceIds)
            let newlyUncollapsedWorkspaces = prevCollapsedWorkspaces.subtracting(nextCollapsedWorkspaces)
            let reconciledExpandedWorkspaces = expandedWorkspaceIds
                .union(newlyUncollapsedWorkspaces)
                .subtracting(nextCollapsedWorkspaces)
            if collapsedWorkspaceIds != nextCollapsedWorkspaces {
                collapsedWorkspaceIds = nextCollapsedWorkspaces
                sidebarChanged = true
            }
            if expandedWorkspaceIds != reconciledExpandedWorkspaces {
                expandedWorkspaceIds = reconciledExpandedWorkspaces
                sidebarChanged = true
            }
            if threadManualOrder != prefs.threadManualOrder {
                threadManualOrder = prefs.threadManualOrder
                sidebarChanged = true
            }

            let nextStepDisplayMode = OrbitStepDisplayMode.fromFfi(prefs.stepDisplayMode)
            if stepDisplayMode != nextStepDisplayMode {
                stepDisplayMode = nextStepDisplayMode
                stageProjectionChanged = true
            }
            if coalesceExploration != nextStepDisplayMode.coalescesExploration {
                coalesceExploration = nextStepDisplayMode.coalescesExploration
                stageProjectionChanged = true
            }
            if UserDefaults.standard.string(forKey: Self.stepDisplayModeDefaultsKey) != nextStepDisplayMode.rawValue {
                UserDefaults.standard.set(nextStepDisplayMode.rawValue, forKey: Self.stepDisplayModeDefaultsKey)
            }
            if UserDefaults.standard.object(forKey: Self.coalesceExplorationDefaultsKey) == nil
                || UserDefaults.standard.bool(forKey: Self.coalesceExplorationDefaultsKey) != nextStepDisplayMode.coalescesExploration {
                UserDefaults.standard.set(nextStepDisplayMode.coalescesExploration, forKey: Self.coalesceExplorationDefaultsKey)
            }
            if draftUseWorktree != prefs.defaultUseWorktree {
                draftUseWorktree = prefs.defaultUseWorktree
                UserDefaults.standard.set(prefs.defaultUseWorktree, forKey: Self.draftUseWorktreeDefaultsKey)
            }
            if !prefs.defaultSessionMode.isEmpty, prefs.defaultSessionMode != "plan" {
                let syncedUpdatedAtMs = prefs.updatedAtMs
                let shouldAdopt = syncedUpdatedAtMs > 0
                    ? syncedUpdatedAtMs >= defaultPermissionModeUpdatedAtMs
                    : defaultPermissionModeUpdatedAtMs == 0
                if shouldAdopt {
                    let mode = Self.sessionModeFromRaw(prefs.defaultSessionMode)
                    let normalizedMode = OrbitFormatters.normalizePermissionMode(mode)
                    let norm = Self.rawFromSessionMode(normalizedMode)
                    if defaultPermissionModeRaw != norm {
                        defaultPermissionModeRaw = norm
                        UserDefaults.standard.set(norm, forKey: Self.defaultPermissionModeDefaultsKey)
                    }
                    if syncedUpdatedAtMs > 0 {
                        defaultPermissionModeUpdatedAtMs = syncedUpdatedAtMs
                        UserDefaults.standard.set(syncedUpdatedAtMs, forKey: Self.defaultPermissionModeUpdatedAtMsDefaultsKey)
                    }
                    if isDraftNewSession {
                        selectedMode = normalizedMode
                    }
                    if let core {
                        Task {
                            await OrbitCoreExecutor.shared.run(lane: .localStore) {
                                core.setAccountDefaultMode(mode: normalizedMode, updatedAtMs: syncedUpdatedAtMs)
                            }
                        }
                    }
                }
            }
            let nextSendBehavior = OrbitComposerDeliveryBehavior.fromFfi(prefs.activeTurnSendBehavior)
            if composerState.deliveryBehavior != nextSendBehavior {
                composerState.deliveryBehavior = nextSendBehavior
            }
            if UserDefaults.standard.string(forKey: OrbitComposerState.defaultSendBehaviorDefaultsKey) != nextSendBehavior.rawValue {
                UserDefaults.standard.set(
                    nextSendBehavior.rawValue,
                    forKey: OrbitComposerState.defaultSendBehaviorDefaultsKey
                )
            }
            if prefs.themeMode == "system" || prefs.themeMode == "light" || prefs.themeMode == "dark" {
                if UserDefaults.standard.string(forKey: "orbit.appearance") != prefs.themeMode {
                    UserDefaults.standard.set(prefs.themeMode, forKey: "orbit.appearance")
                }
            }
            if let iosLang = Self.iosLanguageCodeFromWireLocale(prefs.locale),
               preferredLanguageCode != iosLang {
                UserDefaults.standard.set(iosLang, forKey: Self.preferredLanguageDefaultsKey)
                if iosLang.isEmpty {
                    UserDefaults.standard.removeObject(forKey: "AppleLanguages")
                } else {
                    UserDefaults.standard.set([iosLang], forKey: "AppleLanguages")
                }
                OrbitL10n.invalidateCache()
                preferredLanguageCode = iosLang
                localeChanged = true
                sidebarChanged = true
            }
            if !prefs.dismissedGoalIds.isEmpty {
                var merged = composerState.dismissedGoalIds
                var changed = false
                let undismissed = composerState.undismissedGoalIds
                for gid in prefs.dismissedGoalIds where !gid.isEmpty && !undismissed.contains(gid) && !merged.contains(gid) {
                    merged.append(gid)
                    changed = true
                }
                if changed {
                    if merged.count > 64 {
                        merged = Array(merged.suffix(64))
                    }
                    composerState.dismissedGoalIds = merged
                }
            }
        }

        if localeChanged {
            stageState.refreshFlattenedRowsForLocaleChange()
        } else if stageProjectionChanged {
            refreshStageProjection()
        }
        if sidebarChanged {
            refreshSidebar()
        }
    }

    public func updateUiPreferencesPatch(_ patch: FfiClientUiPreferencesPatch) {
        guard !isApplyingCloudPrefs, let core else { return }
        Task {
            await OrbitCoreExecutor.shared.run(lane: .localStore) {
                _ = try? core.updateUiPreferences(patch: patch)
            }
        }
    }

    public func pushCloudSyncPreferencesPatch(_ patch: [String: Any]) {
        guard !isApplyingCloudPrefs,
              let core,
              let data = try? JSONSerialization.data(withJSONObject: patch, options: []),
              let json = String(data: data, encoding: .utf8) else {
            return
        }
        coreWriteQueue.async {
            try? core.cloudSyncUpdatePreferencesJson(patchJson: json)
        }
    }

    public func setCloudAutoSync(_ enabled: Bool) {
        mutateCloudStatus { try $0.cloudSyncSetAutoSync(enabled: enabled) }
    }

    public func logoutCloudSync(clearLocalHosts: Bool = false) {
        cloudDeviceFlowTask?.cancel()
        cloudDeviceFlowTask = nil
        mutateCloudStatus({ try $0.cloudSyncLogout(clearLocalHosts: clearLocalHosts) }) { store in
            store.cloudSyncAuthFlow = nil
            if clearLocalHosts { store.reloadFleet() }
            store.hapticLight()
            store.showToast(OrbitL10n.tr("Signed out of Cloud Sync"))
        }
    }

    func mutateCloudStatus(
        _ operation: @escaping @Sendable (OrbitMobileCore) throws -> FfiCloudSyncStatus,
        onSuccess: ((OrbitIosStore) -> Void)? = nil
    ) {
        guard let core else { return }
        coreWriteQueue.async { [weak self] in
            let result = Result { try operation(core) }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.core === core else { return }
                switch result {
                case let .success(status):
                    self.cloudSyncStatus = status
                    self.cloudSyncError = nil
                    onSuccess?(self)
                case let .failure(error):
                    self.cloudSyncError = Self.describeCloudSyncError(error)
                }
            }
        }
    }

    @discardableResult
    public func handleScannedOrPastedUri(_ rawUri: String) -> Bool {
        let trimmed = rawUri.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("orbit://sync-login") {
            return importCloudSyncDeviceLink(uri: trimmed)
        }
        return pairHost(uri: trimmed)
    }

    @discardableResult
    public func importCloudSyncDeviceLink(uri: String) -> Bool {
        guard core != nil, !cloudSyncBusy else { return false }
        guard uri.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("orbit://sync-login") else {
            cloudSyncError = OrbitL10n.tr("Invalid Orbit device link URI.")
            return false
        }
        Task { [weak self] in
            _ = await self?.importCloudSyncDeviceLinkAsync(uri: uri)
        }
        return true
    }

    public func importCloudSyncDeviceLinkAsync(uri: String) async -> (ok: Bool, error: String?) {
        guard let core else { return (false, OrbitL10n.tr("Orbit core is not ready.")) }
        guard !cloudSyncBusy else { return (false, OrbitL10n.tr("Cloud Sync is busy.")) }
        let trimmed = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("orbit://sync-login") else {
            let message = OrbitL10n.tr("Invalid Orbit device link URI.")
            cloudSyncError = message
            return (false, message)
        }
        cloudSyncBusy = true
        cloudSyncError = nil
        defer { cloudSyncBusy = false }
        let (result, status): (Result<FfiCloudSyncResult, Error>, FfiCloudSyncStatus) = await withCheckedContinuation { reply in
            coreWriteQueue.async {
                let result = Result { try core.cloudSyncImportDeviceLinkUri(uri: trimmed) }
                reply.resume(returning: (result, core.cloudSyncStatus()))
            }
        }
        guard self.core === core else { return (false, OrbitL10n.tr("The local store changed during import.")) }
        cloudSyncStatus = status
        switch result {
        case let .success(value):
            cloudSyncAuthFlow = nil
            hydrateCloudSyncPreferences()
            reloadFleet()
            hapticSuccess()
            showToast(Self.formatCloudSyncResult(value))
            return (true, nil)
        case let .failure(error):
            let message = Self.describeCloudSyncError(error)
            cloudSyncError = message
            return (false, message)
        }
    }

    public func exportCloudSyncDeviceLinkUri() async -> String? {
        guard let core = self.core else { return nil }
        return await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            try? core.cloudSyncExportDeviceLinkUri()
        }
    }

    public func setCloudSyncManualPassphraseMode(_ requireManual: Bool) {
        guard let core = self.core else { return }
        cloudSyncBusy = true
        cloudSyncError = nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let status: FfiCloudSyncStatus = try await self.runOnCoreRpcQueue(lane: .userInitiated) {
                    try core.cloudSyncSetManualPassphraseMode(requireManual: requireManual)
                }
                guard self.core === core else { return }
                self.cloudSyncBusy = false
                self.cloudSyncStatus = status
                self.cloudSyncError = nil
                self.hapticLight()
                self.showToast(
                    status.instantUnlockEnabled
                        ? "Instant zero-passphrase auto-unlock enabled"
                        : "Manual passphrase required on new devices"
                )
            } catch {
                guard self.core === core else { return }
                self.cloudSyncBusy = false
                self.cloudSyncError = Self.describeCloudSyncError(error)
            }
        }
    }

    static func describeCloudSyncError(_ error: Error) -> String {
        if case let FfiOrbitError.Core(detail) = error {
            return detail
        }
        return OrbitErrorFormatter.humanize(error)
    }

    static func formatCloudSyncResult(_ res: FfiCloudSyncResult) -> String {
        var parts: [String] = []
        if res.hostsAdded > 0 {
            parts.append(OrbitL10n.fmt(res.hostsAdded == 1 ? "+%u host" : "+%u hosts", res.hostsAdded))
        }
        if res.hostsUpdated > 0 { parts.append(OrbitL10n.fmt("%u updated", res.hostsUpdated)) }
        if res.hostsRemoved > 0 { parts.append(OrbitL10n.fmt("-%u removed", res.hostsRemoved)) }
        if res.projectsAdded > 0 {
            parts.append(OrbitL10n.fmt(res.projectsAdded == 1 ? "+%u project" : "+%u projects", res.projectsAdded))
        }
        if parts.isEmpty {
            return res.pushedRemote
                ? OrbitL10n.fmt("Cloud Sync uploaded (rev #%llu)", res.vaultRevision)
                : OrbitL10n.tr("Cloud Sync up to date")
        }
        return OrbitL10n.fmt("Cloud Synced: %@", parts.joined(separator: ", "))
    }

    #if DEBUG
    static func resetLocalAppDataForDebugTests() {
        let fm = FileManager.default
        if let appSupportDir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let orbitDir = appSupportDir.appendingPathComponent("Orbit", isDirectory: true)
            let files = [
                "orbit_ios_v3.sqlite",
                "orbit_ios_v3.sqlite-wal",
                "orbit_ios_v3.sqlite-shm",
                "composer_drafts.json"
            ]
            for name in files {
                try? fm.removeItem(at: orbitDir.appendingPathComponent(name))
            }
        }
        let defaults = UserDefaults.standard
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("orbit.ios.") {
            defaults.removeObject(forKey: key)
        }
        defaults.synchronize()
    }
    #endif

    public func getPrimaryRouterSelection() -> FfiPrimaryRouterSelection? {
        syncedPrimaryRouterSelection
    }

    public func fetchPrimaryRouterSelectionAsync() async -> FfiPrimaryRouterSelection? {
        guard let core else { return syncedPrimaryRouterSelection }
        let selection: FfiPrimaryRouterSelection? = await runOnCoreRpcQueue(lane: .localStore) {
            core.getPrimaryRouterSelection()
        }
        guard self.core === core else { return nil }
        syncedPrimaryRouterSelection = selection
        return selection
    }

    public func setPrimaryRouterSelection(hostId: String?, agentId: String? = nil) {
        guard let core else { return }
        let selection: FfiPrimaryRouterSelection? = hostId.flatMap { raw in
            let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { return nil }
            return FfiPrimaryRouterSelection(
                hostId: clean,
                agentId: agentId,
                updatedAtMs: OrbitNumericSafety.clampedUInt64Milliseconds(fromTimeInterval: Date().timeIntervalSince1970)
            )
        }
        syncedPrimaryRouterSelection = selection
        coreWriteQueue.async {
            _ = try? core.setPrimaryRouterSelection(selection: selection)
        }
    }

    // MARK: - Fixed-Concurrency Core Executor Bridge (Protects Swift Concurrency Cooperative Pool)

    struct OrbitUncheckedSendableValue<Value>: @unchecked Sendable {
        let value: Value
    }

    struct OrbitUncheckedSendableThrowingWork<Value>: @unchecked Sendable {
        let run: () throws -> Value
    }

    struct OrbitUncheckedSendableWork<Value>: @unchecked Sendable {
        let run: () -> Value
    }

    func runOnCoreRpcQueue<Value>(
        lane: OrbitCoreLane = .userInitiated,
        _ operation: @escaping @Sendable () throws -> Value
    ) async throws -> Value {
        let work = OrbitUncheckedSendableThrowingWork(run: operation)
        let boxed = try await OrbitCoreExecutor.shared.runThrowing(lane: lane) {
            OrbitUncheckedSendableValue(value: try work.run())
        }
        return boxed.value
    }

    func runOnCoreRpcQueue<Value>(
        lane: OrbitCoreLane = .userInitiated,
        _ operation: @escaping @Sendable () -> Value
    ) async -> Value {
        let work = OrbitUncheckedSendableWork(run: operation)
        let boxed = await OrbitCoreExecutor.shared.run(lane: lane) {
            OrbitUncheckedSendableValue(value: work.run())
        }
        return boxed.value
    }

    public func providerSubagentTurnsAsync(
        hostId: String,
        parentAgentId: String,
        subagentId: String,
        fallbackPrompt: String? = nil
    ) async -> [FfiStageTurn] {
        guard let core else { return [] }
        return await runOnCoreRpcQueue(lane: .userInitiated) {
            core.providerSubagentTurns(
                hostId: hostId,
                parentAgentId: parentAgentId,
                subagentId: subagentId,
                fallbackPrompt: fallbackPrompt
            )
        }
    }
}
