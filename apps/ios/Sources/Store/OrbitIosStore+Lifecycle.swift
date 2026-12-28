import Foundation
import Network
import SwiftUI
import UIKit

// MARK: - Core Bootstrap, App Lifecycle, Network, Clipboard & Launch Arguments

extension OrbitIosStore {

    func bootstrapOnInit() {
        #if DEBUG
        let launchArgs = CommandLine.arguments
        if launchArgs.contains("-orbitResetData") {
            Self.resetLocalAppDataForDebugTests()
        }
        if let probeIdx = launchArgs.firstIndex(of: "-orbitPerfProbe"),
           probeIdx + 1 < launchArgs.count {
            OrbitPerfProbe.shared.configure(outputPath: launchArgs[probeIdx + 1])
        }
        #endif
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleMemoryWarning()
            }
        }
        self.composerState.onDraftMutated = { [weak self] in
            guard let self, !self.isRestoringDraft else { return }
            if !self.isApplyingRemoteComposerDraft {
                self.composerState.isActiveDraftFromRemote = false
                if let wireKey = self.currentLiveComposerWireKey() {
                    if self.composerText.isEmpty {
                        self.locallyEditedComposerWireScopes.remove(wireKey)
                    } else {
                        self.locallyEditedComposerWireScopes.insert(wireKey)
                    }
                }
            }
            self.scheduleSaveAndPersistComposerDraft()
            if !self.isApplyingRemoteComposerDraft {
                self.publishLiveComposerDraft(immediate: self.composerText.isEmpty)
            }
        }
        self.composerState.onSqliteDraftHydrated = { [weak self] hostId, agentId, isFromRemote in
            guard let self else { return }
            self.composerState.isActiveDraftFromRemote = isFromRemote && !self.composerText.isEmpty
            self.saveCurrentComposerDraft()
            if let hid = hostId?.trimmingCharacters(in: .whitespacesAndNewlines),
               !hid.isEmpty,
               self.isHostOnlineWithDraftSync(hid) {
                self.hydrateRemoteSyncedComposerDraft(hostId: hid, agentId: agentId)
                if let aid = agentId?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !aid.isEmpty,
                   let stage = self.stageState.agentStage,
                   stage.hostId == hid,
                   stage.agent?.agentId == aid {
                    self.reconcileDraftAgainstObservedStagePrompts(
                        hostId: hid,
                        agentId: aid,
                        stage: stage,
                        agentCard: self.activeAgent ?? stage.agent,
                        allowInitialMatchCheck: true
                    )
                }
            }
        }
        self.draftUseWorktree = UserDefaults.standard.bool(forKey: Self.draftUseWorktreeDefaultsKey)
        if let savedArchived = UserDefaults.standard.stringArray(forKey: Self.archivedSubagentsDefaultsKey) {
            self.archivedSubagentKeys = Set(savedArchived)
        }
        let savedStepDisplayRaw = UserDefaults.standard.string(forKey: Self.stepDisplayModeDefaultsKey)
        let savedLegacyCoalesce: Bool? = UserDefaults.standard.object(forKey: Self.coalesceExplorationDefaultsKey) != nil
            ? UserDefaults.standard.bool(forKey: Self.coalesceExplorationDefaultsKey)
            : nil
        let initialStepDisplayMode = OrbitStepDisplayMode.fromStorage(
            rawMode: savedStepDisplayRaw,
            legacyCoalesceExploration: savedLegacyCoalesce
        )
        self.stepDisplayMode = initialStepDisplayMode
        self.coalesceExploration = initialStepDisplayMode.coalescesExploration
        var savedPermUpdatedAtMs = (UserDefaults.standard.object(forKey: Self.defaultPermissionModeUpdatedAtMsDefaultsKey) as? NSNumber)?.int64Value ?? 0
        if let savedPerm = UserDefaults.standard.string(forKey: Self.defaultPermissionModeDefaultsKey), !savedPerm.isEmpty {
            self.defaultPermissionModeRaw = savedPerm
            self.selectedMode = Self.sessionModeFromRaw(savedPerm)
            if savedPermUpdatedAtMs == 0 && savedPerm != "accept_edits" && savedPerm != "plan" {
                savedPermUpdatedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
                UserDefaults.standard.set(savedPermUpdatedAtMs, forKey: Self.defaultPermissionModeUpdatedAtMsDefaultsKey)
            }
        }
        self.defaultPermissionModeUpdatedAtMs = savedPermUpdatedAtMs
        if let savedDrawerFilter = UserDefaults.standard.string(forKey: Self.drawerFilterDefaultsKey),
           let df = OrbitDrawerFilter(rawValue: savedDrawerFilter) {
            self.drawerFilter = df
        }
        if let savedSort = UserDefaults.standard.string(forKey: Self.sidebarProjectSortDefaultsKey),
           let s = OrbitSidebarProjectSort(rawValue: savedSort) {
            self.sidebarProjectSort = s
        }
        if let savedThreadFilter = UserDefaults.standard.string(forKey: Self.sidebarThreadFilterDefaultsKey),
           let tf = OrbitSidebarThreadFilter(rawValue: savedThreadFilter) {
            self.sidebarThreadFilter = tf
        }
        if let savedLang = UserDefaults.standard.string(forKey: Self.preferredLanguageDefaultsKey) {
            self.preferredLanguageCode = savedLang
        }
        if let savedExpandedWs = UserDefaults.standard.stringArray(forKey: Self.expandedWorkspaceIdsDefaultsKey) {
            let expandedSet = Set(savedExpandedWs.filter { !$0.isEmpty })
            self.expandedWorkspaceIds = expandedSet
            self.sidebarState.expandedWorkspaceIds = expandedSet
        }
        if let savedCollapsedWs = UserDefaults.standard.stringArray(forKey: Self.collapsedWorkspaceIdsDefaultsKey) {
            let collapsedSet = Set(savedCollapsedWs.filter { !$0.isEmpty })
            self.collapsedWorkspaceIds = collapsedSet
            self.sidebarState.collapsedWorkspaceIds = collapsedSet
        }
        if let rawHostDefaults = UserDefaults.standard.data(forKey: Self.hostDefaultComposerSelectionsDefaultsKey),
           let decodedDefaults = try? JSONDecoder().decode([String: OrbitHostDefaultComposerSelection].self, from: rawHostDefaults) {
            self.hostDefaultComposerSelections = decodedDefaults
            for (hid, sel) in decodedDefaults {
                self.draftSelectionsByHostProvider[self.draftModelKey(hostId: hid, for: sel.provider)] = (sel.modelId, sel.effort)
            }
        }
        if UserDefaults.standard.object(forKey: "orbit.ios.liveActivitiesEnabled") != nil {
            self.liveActivitiesEnabled = UserDefaults.standard.bool(forKey: "orbit.ios.liveActivitiesEnabled")
        }

        let savedHostId = UserDefaults.standard.string(forKey: Self.lastSelectedHostIdDefaultsKey)
        let savedAgentId = UserDefaults.standard.string(forKey: Self.lastSelectedAgentIdDefaultsKey)
        if let savedHostId, !savedHostId.isEmpty {
            self.selectedHostId = savedHostId
            self.pendingRestoreAgentId = (savedAgentId?.isEmpty == false) ? savedAgentId : nil
            if self.pendingRestoreAgentId == nil, let hostDefault = self.hostDefaultComposerSelections[savedHostId] {
                self.selectedProvider = hostDefault.provider
                self.selectedModel = hostDefault.modelId
                self.selectedEffort = hostDefault.effort
            }
        }

        let legacyPinned: [String]
        let needsMigratePrefs = !UserDefaults.standard.bool(forKey: Self.migratedThreadPrefsDefaultsKey)
        if needsMigratePrefs {
            legacyPinned = UserDefaults.standard.stringArray(forKey: Self.legacyPinnedThreadKeysDefaultsKey) ?? []
        } else {
            legacyPinned = []
        }
        let initialPermMode = Self.sessionModeFromRaw(self.defaultPermissionModeRaw)
        let initialPermModeUpdatedAtMs = self.defaultPermissionModeUpdatedAtMs
        let defaults = UserDefaults.standard
        let seedSort: FfiSidebarProjectSort? = defaults.string(forKey: Self.sidebarProjectSortDefaultsKey)
            .flatMap(OrbitSidebarProjectSort.init(rawValue:))?.ffiValue
        let seedFilter: FfiSidebarThreadFilter? = defaults.string(forKey: Self.sidebarThreadFilterDefaultsKey)
            .flatMap(OrbitSidebarThreadFilter.init(rawValue:))?.ffiValue
        let stepDisplaySeed = OrbitStepDisplayMode.initialSeedPreference(
            rawMode: savedStepDisplayRaw,
            legacyCoalesceExploration: savedLegacyCoalesce
        )
        let seedStepDisplayMode: FfiStepDisplayMode? = stepDisplaySeed.stepDisplayMode?.ffiValue
        let seedCoalesce: Bool? = stepDisplaySeed.legacyCoalesceExploration
        let seedWorktree: Bool? = defaults.object(forKey: Self.draftUseWorktreeDefaultsKey) != nil
            ? defaults.bool(forKey: Self.draftUseWorktreeDefaultsKey)
            : nil
        let seedPermRaw: String? = defaults.string(forKey: Self.defaultPermissionModeDefaultsKey)
            .flatMap { $0.isEmpty || $0 == "plan" ? nil : $0 }
        let seedSendBehavior: FfiActiveTurnSendBehavior? = defaults.string(
            forKey: OrbitComposerState.defaultSendBehaviorDefaultsKey
        ).map { OrbitComposerDeliveryBehavior.fromStorage($0).ffiSendBehavior }
        let seedTheme: String? = defaults.string(forKey: "orbit.appearance")
            .map { OrbitAppearanceMode.fromStorage($0).rawValue }
        let seedLocale: String? = defaults.object(forKey: Self.preferredLanguageDefaultsKey) != nil
            ? Self.wireLocaleFromIosCode(defaults.string(forKey: Self.preferredLanguageDefaultsKey) ?? "")
            : nil
        let legacyUiPrefsSeed: FfiClientUiPreferencesPatch? = (
            seedSort != nil || seedFilter != nil || seedStepDisplayMode != nil || seedCoalesce != nil
                || seedWorktree != nil || seedPermRaw != nil || seedSendBehavior != nil
                || seedTheme != nil || seedLocale != nil
        )
            ? FfiClientUiPreferencesPatch(
                sidebarSortMode: seedSort,
                sidebarFilterMode: seedFilter,
                activeTurnSendBehavior: seedSendBehavior,
                stepDisplayMode: seedStepDisplayMode,
                coalesceExploration: seedCoalesce,
                defaultSessionMode: seedPermRaw,
                defaultUseWorktree: seedWorktree,
                themeMode: seedTheme,
                locale: seedLocale
            )
            : nil

        // Run cold-start SQLite/Rust bootstrap on a dedicated GCD queue rather than Swift
        // Concurrency's fixed-width cooperative thread pool.
        DispatchQueue(label: "dev.orbit.ios.bootstrap", qos: .userInitiated).async { [weak self] in
            let t0 = DispatchTime.now().uptimeNanoseconds
            do {
                let payload = try Self.prepareCoreBootstrap(
                    legacyPinned: legacyPinned,
                    needsMigratePrefs: needsMigratePrefs,
                    initialPermissionMode: initialPermMode,
                    initialPermissionModeUpdatedAtMs: initialPermModeUpdatedAtMs,
                    legacyUiPrefsSeed: legacyUiPrefsSeed
                )
                let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- t0) / 1_000_000.0
                Task { @MainActor [weak self] in
                    self?.finishCoreBootstrapOnMainActor(payload, elapsedMs: elapsedMs)
                }
            } catch {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.lastError = OrbitErrorFormatter.humanize(error)
                    self.isCoreReady = true
                    self.hasCompletedInitialFleetLoad = true
                }
            }
        }
    }

    struct CoreBootstrapPayload {
        let draftFileURL: URL?
        let restoredDrafts: [String: OrbitScopeComposerDraft]
        let masterKeySource: OrbitKeychain.MasterKeySource
        let instance: OrbitMobileCore
        let migratedLegacyPrefs: Bool
        let cachedFallbackCatalogs: [FfiProviderModelCatalog]
        let slashCommands: [FfiSlashCommand]
        let localDaemonUri: String?
        let cloudSyncStatus: FfiCloudSyncStatus
        let uiPreferences: FfiClientUiPreferences
    }

    nonisolated static func prepareCoreBootstrap(
        legacyPinned: [String],
        needsMigratePrefs: Bool,
        initialPermissionMode: FfiSessionMode,
        initialPermissionModeUpdatedAtMs: Int64,
        legacyUiPrefsSeed: FfiClientUiPreferencesPatch?
    ) throws -> CoreBootstrapPayload {
        guard let appSupportDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw OrbitStorageError.applicationSupportUnavailable
        }
        let dbURL = try OrbitStorageProtection.prepareProtectedDatabaseURL(in: appSupportDir)
        let draftURL = try? OrbitStorageProtection.prepareProtectedDatabaseURL(
            in: appSupportDir,
            fileName: "composer_drafts.json"
        )
        let restoredDrafts = draftURL.map { Self.parsePersistedComposerDrafts(from: $0) } ?? [:]

        let instance: OrbitMobileCore
        var keySource: OrbitKeychain.MasterKeySource = .protectedFileFallback
        let storageDir = dbURL.deletingLastPathComponent()
        do {
            let keyResult = try OrbitKeychain.shared.loadOrCreateMasterKey(
                fallbackDirectory: storageDir
            )
            do {
                instance = try OrbitMobileCore.newWithMasterKey(
                    dbPath: dbURL.path,
                    masterKeyBytes: keyResult.key
                )
                keySource = keyResult.source
            } catch {
                if let fallbackKey = OrbitKeychain.shared.readExistingProtectedFallbackKey(in: storageDir),
                   fallbackKey != keyResult.key {
                    instance = try OrbitMobileCore.newWithMasterKey(
                        dbPath: dbURL.path,
                        masterKeyBytes: fallbackKey
                    )
                    keySource = .protectedFileFallback
                } else {
                    throw error
                }
            }
        } catch let masterErr {
            // Only fall back to unkeyed open for legacy unencrypted sandboxes without a fallback key file;
            // otherwise preserve the exact vault error so callers know why decryption failed.
            if OrbitKeychain.shared.readExistingProtectedFallbackKey(in: storageDir) == nil,
               let legacyCore = try? OrbitMobileCore.openWithOptions(dbPath: dbURL.path, autoDiscoverLocal: false) {
                instance = legacyCore
            } else {
                throw masterErr
            }
        }

        var didMigrate = false
        if needsMigratePrefs {
            if !legacyPinned.isEmpty {
                let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
                let seeds: [FfiThreadPrefSeed] = legacyPinned.enumerated().compactMap { idx, compositeKey in
                    guard let sepRange = compositeKey.range(of: "::") else { return nil }
                    let hostId = String(compositeKey[..<sepRange.lowerBound])
                    let agentId = String(compositeKey[sepRange.upperBound...])
                    guard !hostId.isEmpty, !agentId.isEmpty else { return nil }
                    return FfiThreadPrefSeed(
                        hostId: hostId,
                        agentId: agentId,
                        seenSeq: 0,
                        isPinned: true,
                        pinnedOrder: Int64(idx),
                        updatedAtMs: nowMs
                    )
                }
                if !seeds.isEmpty {
                    instance.seedThreadPrefs(seeds: seeds)
                }
            }
            didMigrate = true
        }

        let catalogs = instance.fallbackProviderCatalogs()
        let descriptors = instance.querySlashCommands(
            req: FfiCommandCatalogQuery(platform: .ios)
        )
        let cmds: [FfiSlashCommand] = descriptors.isEmpty
            ? instance.slashCommands(platform: .ios, query: nil)
            : descriptors.map { d in
                FfiSlashCommand(
                    id: d.id,
                    command: d.command,
                    label: d.label,
                    description: d.description,
                    shortcutKey: d.shortcutKey,
                    iconKey: d.iconKey,
                    keywords: d.keywords + d.aliases,
                    desktopOnly: false
                )
            }
        let localUri = instance.discoverLocalDaemonUri()
        let syncStatus = instance.cloudSyncStatus()
        if let legacyUiPrefsSeed {
            _ = try? instance.seedUiPreferences(patch: legacyUiPrefsSeed)
        }
        let uiPrefs = instance.uiPreferences()
        instance.setAccountDefaultMode(
            mode: initialPermissionMode,
            updatedAtMs: initialPermissionModeUpdatedAtMs
        )

        return CoreBootstrapPayload(
            draftFileURL: draftURL,
            restoredDrafts: restoredDrafts,
            masterKeySource: keySource,
            instance: instance,
            migratedLegacyPrefs: didMigrate,
            cachedFallbackCatalogs: catalogs,
            slashCommands: cmds,
            localDaemonUri: localUri,
            cloudSyncStatus: syncStatus,
            uiPreferences: uiPrefs
        )
    }

    func finishCoreBootstrapOnMainActor(_ payload: CoreBootstrapPayload, elapsedMs: Double) {
        self.composerDraftFileURL = payload.draftFileURL
        if self.composerDraftsByScope.isEmpty {
            self.composerDraftsByScope = payload.restoredDrafts
        } else {
            self.composerDraftsByScope.merge(payload.restoredDrafts) { existing, _ in existing }
        }
        self.masterKeySource = payload.masterKeySource
        self.core = payload.instance
        OrbitPromptImageCache.shared.activeHostId = self.selectedHostId ?? ""
        OrbitPromptImageCache.shared.configureMediaUrlResolver { [weak core = payload.instance] hostId, cwd, path in
            guard let core else { return nil }
            guard let resolved = try? core.resolveMediaUrl(hostId: hostId, cwd: cwd, path: path),
                  let url = URL(string: resolved.url) else {
                return nil
            }
            return url
        }
        OrbitPromptImageCache.shared.configureFallbackFileReader { [weak self] hostId, cwd, path in
            guard let store = self else { return nil }
            let outcome = await store.readWorkspaceFileChunk(hostId: hostId, cwd: cwd, path: path)
            return outcome.value
        }
        self.isCoreReady = true

        if payload.migratedLegacyPrefs {
            UserDefaults.standard.set(true, forKey: Self.migratedThreadPrefsDefaultsKey)
            UserDefaults.standard.removeObject(forKey: Self.legacyPinnedThreadKeysDefaultsKey)
        }

        let bridge = WeakMobileListenerBridge(owner: self)
        self.listenerBridge = bridge
        payload.instance.subscribeThrottled(listener: bridge, intervalMs: 40)

        if self.cachedFallbackCatalogs.isEmpty {
            self.cachedFallbackCatalogs = payload.cachedFallbackCatalogs
        }
        if self.slashCommands.isEmpty {
            self.slashCommands = payload.slashCommands
        }
        if self.localDaemonUri != payload.localDaemonUri {
            self.localDaemonUri = payload.localDaemonUri
        }
        if self.cloudSyncStatus != payload.cloudSyncStatus {
            self.cloudSyncStatus = payload.cloudSyncStatus
        }

        self.startNetworkMonitor()
        self.refreshPasteboardAvailability()
        self.applyUiPreferences(payload.uiPreferences)

        #if DEBUG
        OrbitPerfProbe.shared.record(event: "core_bootstrap_done", detail: [
            "duration_ms": (elapsedMs * 100.0).rounded() / 100.0
        ])
        #endif

        coreWriteQueue.async { [instance = payload.instance] in
            instance.connectAllHosts()
        }

        if let queuedPair = self.pendingLaunchPairUri {
            self.pendingLaunchPairUri = nil
            self.pairHostAsync(uri: queuedPair)
        }
        if !self.pendingDeepLinkURLs.isEmpty {
            let urls = self.pendingDeepLinkURLs
            self.pendingDeepLinkURLs.removeAll()
            for url in urls {
                self.handleDeepLink(url)
            }
        }
        self.reloadFleet()
        self.refreshSidebar()
        if self.pendingForegroundAfterCoreReady {
            self.pendingForegroundAfterCoreReady = false
            self.onForeground()
        }
    }

    func handleMemoryWarning() {
        stageState.clearSessionCache()
        evictStageTurnRenderCaches()
        if !gitStagedDiffCache.isEmpty { gitStagedDiffCache = [:] }
        if !gitUnstagedDiffCache.isEmpty { gitUnstagedDiffCache = [:] }
        if !workspaceFileCache.isEmpty { workspaceFileCache = [:] }
        if !workspaceEventsCache.isEmpty { workspaceEventsCache = [:] }
        if !workspaceBoardsCache.isEmpty { workspaceBoardsCache = [:] }
        absentWorkspaceBoardKeys.removeAll()
        if !subagentTimelinesCache.isEmpty { subagentTimelinesCache = [:] }
        if !scheduleRunsCache.isEmpty { scheduleRunsCache = [:] }
        inflightScheduleRunKeys.removeAll()
        if isGitRepoCache.count > 32 { isGitRepoCache = [:] }
        if !gitReposInspectionCache.isEmpty { gitReposInspectionCache = [:] }
        if !failedUploadPayloadsByContextId.isEmpty { failedUploadPayloadsByContextId = [:] }
        if !composerUploadStates.isEmpty { composerUploadStates = [:] }
        OrbitBoardDraftStore.shared.pruneOnMemoryWarning()
        OrbitPtyDraftStore.shared.pruneOnMemoryWarning()
    }

    // MARK: - App Lifecycle, Network & Launch Arguments

    func startNetworkMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let isOffline = path.status != .satisfied
            let sig = "\(path.status)-\(path.usesInterfaceType(.wifi))-\(path.usesInterfaceType(.cellular))-\(path.usesInterfaceType(.wiredEthernet))"
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                if self.isNetworkOffline != isOffline {
                    self.isNetworkOffline = isOffline
                }
                if let previous = self.lastNetworkSignature, previous != sig {
                    if let core = self.core {
                        self.coreWriteQueue.async {
                            core.onNetworkChanged()
                        }
                    }
                }
                self.lastNetworkSignature = sig
            }
        }
        pathMonitor.start(queue: pathMonitorQueue)
    }

    public func onForeground() {
        isAppInBackground = false
        foregroundGeneration &+= 1
        let generation = foregroundGeneration
        let hadBackgroundResync = needsForegroundResync
        let dirtyPrefs = needsForegroundUiPrefsResync
        let dirtyHosts = backgroundChangedHostIds
        needsForegroundResync = false
        needsForegroundUiPrefsResync = false
        backgroundChangedHostIds.removeAll()
        refreshPasteboardAvailability()
        guard let core else {
            pendingForegroundAfterCoreReady = true
            return
        }
        if dirtyPrefs {
            hydrateUiPreferencesFromCore()
        }
        coreWriteQueue.async { [weak self] in
            core.onAppForeground()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.core === core, self.foregroundGeneration == generation, !self.isAppInBackground else { return }
                if let host = self.selectedHostId, let agent = self.selectedAgentId {
                    self.reloadAgentStage(hostId: host, agentId: agent)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) { [weak self] in
                    guard let self, self.core === core, self.foregroundGeneration == generation, !self.isAppInBackground else { return }
                    var hostsToReload = dirtyHosts
                    if let host = self.selectedHostId {
                        hostsToReload.insert(host)
                        if self.isHostOnlineWithDraftSync(host) {
                            self.reconcileRemoteSyncedComposerDrafts(forHostId: host)
                        }
                    }
                    for hid in hostsToReload {
                        self.reloadHostDetail(hid)
                    }
                    self.reloadFleet()
                    if hadBackgroundResync {
                        self.refreshSidebar()
                        if let host = self.selectedHostId {
                            if self.isGitReviewStale || self.isWorkspaceFilesStale {
                                self.scheduleCoalescedGitAndFilesRefresh(hostId: host)
                            }
                            if self.activeSheet?.isPty == true {
                                self.scheduleCoalescedTerminalRefresh(hostId: host)
                            }
                        }
                    }
                }
            }
            let localUri = core.discoverLocalDaemonUri()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.core === core, self.foregroundGeneration == generation, !self.isAppInBackground else { return }
                if self.localDaemonUri != localUri { self.localDaemonUri = localUri }
            }
        }
    }

    func endBackgroundFlushTaskIfNeeded() {
        guard backgroundFlushTaskId != .invalid else { return }
        let token = backgroundFlushTaskId
        backgroundFlushTaskId = .invalid
        UIApplication.shared.endBackgroundTask(token)
    }

    private func cancelPendingBackgroundUiReloadWorkItems() {
        if pendingTimelineRefreshWorkItem != nil || isTimelineRefreshCoalescing {
            pendingTimelineRefreshWorkItem?.cancel()
            pendingTimelineRefreshWorkItem = nil
            isTimelineRefreshCoalescing = false
            needsForegroundResync = true
        }
        if pendingFleetHostCoalesceWorkItem != nil || pendingFleetReloadNeeded || !pendingHostDetailRefreshIds.isEmpty {
            pendingFleetHostCoalesceWorkItem?.cancel()
            pendingFleetHostCoalesceWorkItem = nil
            backgroundChangedHostIds.formUnion(pendingHostDetailRefreshIds)
            pendingHostDetailRefreshIds.removeAll()
            pendingFleetReloadNeeded = false
            pendingCloudSyncRefreshNeeded = false
            needsForegroundResync = true
        }
        if pendingGitRefreshWorkItem != nil {
            pendingGitRefreshWorkItem?.cancel()
            pendingGitRefreshWorkItem = nil
            isGitReviewStale = true
            isWorkspaceFilesStale = true
            needsForegroundResync = true
        }
        if pendingTerminalRefreshWorkItem != nil || pendingTerminalDeltaHostId != nil {
            pendingTerminalRefreshWorkItem?.cancel()
            pendingTerminalRefreshWorkItem = nil
            pendingTerminalDeltaHostId = nil
            needsForegroundResync = true
        }
    }

    public func onBackground() {
        isAppInBackground = true
        foregroundGeneration &+= 1
        pendingForegroundAfterCoreReady = false
        cancelPendingBackgroundUiReloadWorkItems()
        saveCurrentComposerDraft()
        flushPersistedComposerDraftsNow()
        guard let core else { return }

        endBackgroundFlushTaskIfNeeded()
        let taskId = UIApplication.shared.beginBackgroundTask(withName: "OrbitBackgroundFlush") { [weak self] in
            Task { @MainActor [weak self] in
                self?.endBackgroundFlushTaskIfNeeded()
            }
        }
        backgroundFlushTaskId = taskId
        coreWriteQueue.async { [weak self] in
            core.onAppBackground()
            Task { @MainActor [weak self] in
                self?.endBackgroundFlushTaskIfNeeded()
            }
        }
    }

    public func refreshPasteboardAvailability() {
        let hasStrings = UIPasteboard.general.hasStrings || UIPasteboard.general.hasURLs
        if self.pasteboardHasStrings != hasStrings {
            self.pasteboardHasStrings = hasStrings
        }
    }

    public func readPairingUriFromClipboard() -> String? {
        guard let raw = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        if let range = raw.range(of: "orbit://(pair|sync-login)[^\\s\"']+", options: .regularExpression) {
            return String(raw[range])
        }
        return raw
    }

    public func detectValidPairUriInClipboard() -> String? {
        guard UIPasteboard.general.hasStrings || UIPasteboard.general.hasURLs else {
            return nil
        }
        guard let raw = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        if let range = raw.range(of: "orbit://(pair|sync-login)[^\\s\"']+", options: [.regularExpression, .caseInsensitive]) {
            return String(raw[range])
        }
        let lower = raw.lowercased()
        if lower.hasPrefix("orbit://pair/") || lower.hasPrefix("orbit://sync-login") {
            return raw
        }
        return nil
    }

    public func handleDeepLink(_ url: URL) {
        let raw = url.absoluteString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.lowercased().hasPrefix("orbit://") else { return }
        guard core != nil else {
            pendingDeepLinkURLs.append(url)
            return
        }
        if let parsed = OrbitPushDeepLinkLogic.parseDeepLink(raw) {
            switch parsed {
            case let .openSession(hostId, agentId):
                navigateToSessionFromDeepLink(hostId: hostId, agentId: agentId)
                return
            case let .pairHost(pairUri):
                if pairHost(uri: pairUri) {
                    if activeSheet == .qrPair {
                        activeSheet = nil
                    }
                } else {
                    showToast(lastError ?? OrbitL10n.tr("Invalid pairing link."))
                }
                return
            case .syncLogin:
                handleScannedOrPastedUri(raw)
                if activeSheet == .qrPair {
                    activeSheet = nil
                }
                return
            }
        }
        hapticWarning()
        let msg = OrbitL10n.tr("Unrecognized Orbit link.")
        lastError = msg
        showToast(msg)
    }

    public func applyLaunchArguments(_ args: [String], setAppearance: (OrbitAppearanceMode) -> Void) {
        #if DEBUG
        if let themeIdx = args.firstIndex(of: "-orbitTheme"), themeIdx + 1 < args.count {
            let raw = args[themeIdx + 1].lowercased()
            setAppearance(OrbitAppearanceMode.fromStorage(raw))
        }

        if args.contains("-orbitExpandFirstTurn") {
            expandFirstTurnByDefault = true
        }

        if args.contains("-orbitExpandFirstStep") {
            expandFirstStepByDefault = true
            expandFirstTurnByDefault = true
        }

        if args.contains("-orbitExpandWork") {
            expandAllWorkGroupsByDefault = true
        }

        if args.contains("-orbitScrollTop") {
            keepStageScrolledToTop = true
        }

        if args.contains("-orbitSelectLatestAgent") {
            autoSelectLatestAgentOnLoad = true
        }

        if let selectIdx = args.firstIndex(of: "-orbitSelectAgent"), selectIdx + 1 < args.count {
            let targetAid = args[selectIdx + 1].trimmingCharacters(in: .whitespacesAndNewlines)
            if !targetAid.isEmpty {
                autoSelectLatestAgentOnLoad = false
                debugSelectAgentId = targetAid
            }
        }

        if args.contains("-orbitNewSession") {
            autoSelectLatestAgentOnLoad = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                self?.startNewSessionDraft()
            }
        }

        if args.contains("-orbitCollapseSidebar") {
            isPadSidebarCollapsed = true
        }

        if args.contains("-orbitOpenPadDiff") {
            pendingLaunchPadDiff = true
            if containerWidth > 0 {
                updateContainerWidth(containerWidth)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self, !self.pendingLaunchPadDiff else { return }
                self.refreshGitReview()
            }
        }

        if let drawerSearchIdx = args.firstIndex(of: "-orbitDrawerSearch"), drawerSearchIdx + 1 < args.count {
            drawerSearchQuery = args[drawerSearchIdx + 1]
            isDrawerOpen = true
        }

        if let diffFilterIdx = args.firstIndex(of: "-orbitDiffFilter"), diffFilterIdx + 1 < args.count {
            diffFileFilterQuery = args[diffFilterIdx + 1]
        }

        if args.contains("-orbitDemoApproval") || args.contains("-orbitDemoQuestion") {
            let prioritizeQuestion = args.contains("-orbitDemoQuestion")
            demoPrioritizeQuestion = prioritizeQuestion
            demoPendingPermissions = [
                .permissionRequest(
                    seq: prioritizeQuestion ? 900_002 : 900_001,
                    requestId: "demo-perm-cargo-test",
                    title: "Run Workspace Release Tests",
                    commandOrPath: "cargo test --workspace --release",
                    detail: .shell(
                        command: "cargo test --workspace --release",
                        cwd: activeCwd == "~" ? "~/Code/orbit" : activeCwd,
                        exitCode: nil,
                        outputPreview: nil
                    ),
                    allowedDecisions: ["deny", "allow_always", "allow"],
                    resolvedDecision: nil,
                    guardianAssessment: nil,
                    planApproval: nil,
                    diffFiles: [],
                    timestampMs: nil
                )
            ]
            demoPendingQuestions = [
                .questionRequest(
                    seq: prioritizeQuestion ? 900_001 : 900_002,
                    requestId: "demo-question-test-scope",
                    questions: [
                        FfiQuestionItem(
                            id: "q-test-scope",
                            header: "Verification Strategy",
                            question: "Which test suite should run before packaging?",
                            options: [
                                "(Recommended) Full workspace + FFI smoke suite",
                                "Changed crates only"
                            ],
                            isMultiSelect: false
                        )
                    ],
                    resolvedAnswers: nil,
                    timestampMs: nil
                )
            ]
        }

        if args.contains("-orbitDemoChat") {
            seedDemoChatShowcase()
        }

        if let demoCompIdx = args.firstIndex(of: "-orbitDemoComposer"), demoCompIdx + 1 < args.count {
            hasDemoComposerLaunch = true
            composerText = args[demoCompIdx + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                self?.refreshWorkspaceFiles()
            }
        }

        if let execPtyIdx = args.firstIndex(of: "-orbitExecPty"), execPtyIdx + 1 < args.count {
            let cmd = args[execPtyIdx + 1]
            if !cmd.isEmpty {
                pendingLaunchPtyCommand = cmd
                ptyLaunchCmdDispatched = false
            }
        } else if let ptyCmdIdx = args.firstIndex(of: "-orbitPtyCmd"), ptyCmdIdx + 1 < args.count {
            let cmd = args[ptyCmdIdx + 1]
            if !cmd.isEmpty {
                pendingLaunchPtyCommand = cmd
                ptyLaunchCmdDispatched = false
            }
        }

        if let pairIdx = args.firstIndex(of: "-orbitPairUri"), pairIdx + 1 < args.count {
            let uri = args[pairIdx + 1]
            if !uri.isEmpty {
                pairHostAsync(uri: uri)
            }
        }

        if let targetAid = debugSelectAgentId {
            if let matchingHost = hosts.first(where: {
                detail(forHostId: $0.hostId)?.agents.contains(where: { $0.agentId == targetAid && $0.archivedAtRfc3339 == nil }) == true
            }) {
                debugSelectAgentId = nil
                selectAgent(hostId: matchingHost.hostId, agentId: targetAid)
            } else if let firstAgent = selectedHostDetail?.agents.first(where: { $0.agentId == targetAid && $0.archivedAtRfc3339 == nil }) {
                debugSelectAgentId = nil
                selectAgent(firstAgent.agentId)
            }
        }

        if autoSelectLatestAgentOnLoad, selectedAgentId == nil,
           let firstAgent = selectedHostDetail?.agents.first(where: { !$0.isPersonalRouter }) {
            autoSelectLatestAgentOnLoad = false
            selectAgent(firstAgent.agentId)
        }

        if let sheetIdx = args.firstIndex(of: "-orbitOpenSheet"), sheetIdx + 1 < args.count {
            let target = args[sheetIdx + 1].lowercased()
            if target == "diff" || target == "gitdiff" {
                explicitDiffSheetRequested = true
                openGitDiff(preferSheet: true)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self = self else { return }
                switch target {
                case "drawer":
                    self.isDrawerOpen = true
                case "diff", "gitdiff":
                    self.openGitDiff(preferSheet: true)
                case "pty", "terminal":
                    self.openTerminal()
                case "model", "models", "modelpicker":
                    self.isModelPickerPresented = true
                case "pair", "qr":
                    self.presentSheetSafely(.qrPair)
                case "directory":
                    self.openDirectoryBrowser()
                case "files":
                    self.openWorkspaceFiles()
                case "overview":
                    self.openSessionOverview()
                case "board":
                    if let wsId = self.activeWorkspace?.workspaceId {
                        self.openWorkspaceBoard(workspaceId: wsId)
                    }
                case "sidequestion", "btw":
                    self.openSideQuestion()
                case "automations", "schedules":
                    self.presentSheetSafely(.automations)
                case "archived":
                    self.presentSheetSafely(.archivedThreads)
                case "settings", "quotas":
                    self.presentSheetSafely(.settings)
                default:
                    break
                }
            }
        }

        if let slashIdx = args.firstIndex(of: "-orbitSlash"), slashIdx + 1 < args.count {
            let raw = args[slashIdx + 1].lowercased()
            if let dir = OrbitSlashDirective(rawValue: raw) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                    self?.slashDirective = dir
                }
            }
        }

        if let textIdx = args.firstIndex(of: "-orbitComposerText"), textIdx + 1 < args.count {
            let txt = args[textIdx + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self else { return }
                self.composerText = txt
                if txt.contains("@") {
                    self.refreshWorkspaceFiles()
                    self.refreshGitReview()
                }
            }
        }
        #endif
    }
}
