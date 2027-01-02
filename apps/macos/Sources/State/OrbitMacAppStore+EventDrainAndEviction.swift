import AppKit
import Foundation

// MARK: - Event Drains, Optimistic Agent Reconciliation (`opt_* -> ag_*`), Host/Session Eviction & Toasts

extension OrbitMacAppStore {
    /// Refreshes `hostDetail` and immediately reconciles any `replacedOptimisticAgents` (`opt_* -> ag_*`)
    /// before downstream views or callers inspect active scopes.
    public func refreshAndReconcileHostDetail(
        hostId: String,
        core: OrbitMobileCore,
        lane: OrbitCoreLane = .userInitiated
    ) async {
        await fleet.refreshHostDetail(hostId: hostId, core: core, lane: lane)
        if let detail = fleet.hostDetailsById[hostId] {
            reconcileReplacedOptimisticAgents(forHostId: hostId, detail: detail)
        }
    }

    /// Resolves a potentially optimistic `OrbitSessionScopeKey` (`opt_*`) to its canonical daemon `ag_*`
    /// scope if `reconcileReplacedOptimisticAgents` has already observed the replacement.
    public func resolvedCanonicalScope(for scope: OrbitSessionScopeKey) -> OrbitSessionScopeKey {
        guard scope.agentId.hasPrefix("opt_"),
              let mapped = replacedOptimisticAgentMapByHost[scope.hostId]?[scope.agentId],
              !mapped.isEmpty else {
            return scope
        }
        return OrbitSessionScopeKey(hostId: scope.hostId, agentId: mapped)
    }

    /// End-to-end reconciliation of `FfiHostDetail.replacedOptimisticAgents` (`opt_* -> ag_*`) across
    /// `fleet`, `stagePool`, `sidePanel`, `composer`, `composerParity`, shelf caches, workspace agent
    /// memory, and multi-thread `/btw` state (`P2-STATE-01`).
    public func reconcileReplacedOptimisticAgents(forHostId hostId: String, detail: FfiHostDetail) {
        let cleanHost = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty, !detail.replacedOptimisticAgents.isEmpty else { return }

        var hostMap = replacedOptimisticAgentMapByHost[cleanHost] ?? [:]
        var seenPairs = reconciledOptimisticPairsByHost[cleanHost] ?? []
        var anyChanged = false

        let sortedPairs = detail.replacedOptimisticAgents.sorted { $0.key < $1.key }
        for (rawOptId, rawRealId) in sortedPairs {
            let optId = rawOptId.trimmingCharacters(in: .whitespacesAndNewlines)
            let realId = rawRealId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !optId.isEmpty, !realId.isEmpty, optId != realId else { continue }

            hostMap[optId] = realId
            let optScope = OrbitSessionScopeKey(hostId: cleanHost, agentId: optId)
            let realScope = OrbitSessionScopeKey(hostId: cleanHost, agentId: realId)
            let optDraftKey = OrbitComposerDomainStore.draftKey(hostId: cleanHost, agentId: optId)
            let realDraftKey = OrbitComposerDomainStore.draftKey(hostId: cleanHost, agentId: realId)

            let pairToken = "\(optId)->\(realId)"
            let optWireKey = "\(cleanHost)::\(optId)"
            let optSubPrefix = "\(cleanHost)::\(optId)::"
            let hasLiveResidual = (fleet.selectedHostId == cleanHost && fleet.selectedAgentId == optId)
                || stagePool.existingStore(for: optScope) != nil
                || stagePool.existingStoreUntracked(for: optScope) != nil
                || sidePanel.model.scopes[optScope] != nil
                || composer.activeDraftKey == optDraftKey
                || composer.cachedDraftRecord(forKey: optDraftKey) != nil
                || composerParity.richAttachmentsByDraftKey[optDraftKey] != nil
                || composerParity.inFlightSubmitKeys.contains(optDraftKey)
                || attachmentsByDraftKey[optDraftKey] != nil
                || (ui.pendingJumpTarget?.hostId == cleanHost && ui.pendingJumpTarget?.agentId == optId)
                || composerDraftSyncTaskByWireKey[optWireKey] != nil
                || locallyEditedComposerWireScopes.contains(optWireKey)
                || remoteDraftScopeSeqByKey[optWireKey] != nil
                || ui.archivedProviderSubagentKeys.contains(where: { $0.hasPrefix(optSubPrefix) })
                || workbench.sideQuestionDraftByThreadKey.keys.contains(where: { $0.hasPrefix(optSubPrefix) })
            if !seenPairs.insert(pairToken).inserted && !hasLiveResidual {
                continue
            }
            anyChanged = true

            // 1. Update fleet selection (`fleet.selectedHostId == hostId && fleet.selectedAgentId == optId`).
            let realCwd = detail.agents.first(where: { $0.agentId == realId })?.cwd
            if fleet.selectedHostId == cleanHost && fleet.selectedAgentId == optId {
                fleet.selectSession(
                    hostId: cleanHost,
                    agentId: realId,
                    cwd: (realCwd?.isEmpty == false) ? realCwd : nil
                )
            }

            // 2. Migrate `stagePool` (`optScope -> realScope`), transfer/open timeline, & update pinning.
            let hadOptStage = stagePool.existingStore(for: optScope) != nil
                || stagePool.existingStoreUntracked(for: optScope) != nil
            let wasPinned = stagePool.isPinned(optScope)
            let wasActiveStage = activeStageStore?.scope == optScope
                || (workspacePanel == .conversation
                    && !isDraftNewSession
                    && fleet.selectedHostId == cleanHost
                    && fleet.selectedAgentId == realId)

            if hadOptStage || wasActiveStage {
                let realStore = stagePool.store(for: realScope)
                if wasPinned || wasActiveStage {
                    stagePool.pin(realScope)
                }
                if wasActiveStage && activeStageStore !== realStore {
                    activeStageStore = realStore
                }
                stagePool.unpin(optScope)
                stagePool.evict(optScope)

                if let core = session?.core {
                    let capturedSessionGen = sessionGeneration
                    Task { @MainActor [weak self] in
                        await OrbitCoreExecutor.shared.run(lane: .userInteractive) {
                            core.openAgentTimeline(hostId: cleanHost, agentId: realId)
                        }
                        guard let self, self.session != nil, self.sessionGeneration == capturedSessionGen else {
                            return
                        }
                        await realStore.refreshDelta(core: core)
                        self.syncDerivedActiveState()
                    }
                }
            }

            // 3. Migrate browser surfaces, `sidePanel` scope & any same-host or cross-host `.subagent` / `.peerSplit` tabs.
            if let optSideState = sidePanel.model.scopes[optScope] {
                for tab in optSideState.tabs where tab.kind == .browser {
                    let oldSurfaceKey = "\(optScope.storageKey)::browser::\(tab.id)"
                    let newSurfaceKey = "\(realScope.storageKey)::browser::\(tab.id)"
                    if let saved = OrbitMacBrowserSurfaceRegistry.shared.state(for: oldSurfaceKey),
                       OrbitMacBrowserSurfaceRegistry.shared.state(for: newSurfaceKey) == nil {
                        OrbitMacBrowserSurfaceRegistry.shared.saveState(saved, for: newSurfaceKey)
                    }
                }
            }
            OrbitMacBrowserSurfaceRegistry.shared.evictScope(prefix: "\(optScope.storageKey)::browser::")
            sidePanel.remapOptimisticScope(hostId: cleanHost, oldAgentId: optId, newAgentId: realId)
            remapCrossHostSubagentAndPeerTabs(hostId: cleanHost, fromAgentId: optId, toAgentId: realId)

            // Migrate `workbench` per-scope state (`hostId::optId` -> `hostId::realId`).
            if let wasLaunchpad = workbench.isLaunchpadActiveByScopeKey.removeValue(forKey: optScope.storageKey),
               workbench.isLaunchpadActiveByScopeKey[realScope.storageKey] == nil {
                workbench.isLaunchpadActiveByScopeKey[realScope.storageKey] = wasLaunchpad
            }
            if let comments = workbench.reviewCommentsByScopeKey.removeValue(forKey: optScope.storageKey) {
                let existing = workbench.reviewCommentsByScopeKey[realScope.storageKey] ?? []
                workbench.reviewCommentsByScopeKey[realScope.storageKey] = existing.isEmpty ? comments : (comments + existing)
            }
            if let viewed = workbench.viewedDiffPathsByScopeKey.removeValue(forKey: optScope.storageKey) {
                var merged = workbench.viewedDiffPathsByScopeKey[realScope.storageKey] ?? []
                merged.formUnion(viewed)
                workbench.viewedDiffPathsByScopeKey[realScope.storageKey] = merged
            }
            if let reviewState = workbench.reviewViewStateByScopeKey.removeValue(forKey: optScope.storageKey) {
                workbench.reviewViewStateOrder.removeAll(where: { $0 == optScope.storageKey })
                if workbench.reviewViewStateByScopeKey[realScope.storageKey] == nil {
                    workbench.storeReviewViewState(reviewState, forScopeKey: realScope.storageKey)
                }
            }

            // 4. Migrate `composer`, rich attachments, shelf caches, workspace selection, and `/btw` keys.
            OrbitMacDisclosureCoordinator.shared.migrateAgent(from: optId, to: realId)
            migrateComposerAndCachesFromOptimisticAgent(
                hostId: cleanHost,
                optId: optId,
                realId: realId,
                optScopeKey: optScope.storageKey,
                realScopeKey: realScope.storageKey,
                optDraftKey: optDraftKey,
                realDraftKey: realDraftKey
            )
        }

        if hostMap.count > 128 {
            let keepKeys = Array(hostMap.keys.sorted().suffix(64))
            hostMap = Dictionary(uniqueKeysWithValues: keepKeys.compactMap { k in hostMap[k].map { (k, $0) } })
        }
        if seenPairs.count > 128 {
            seenPairs = Set(seenPairs.sorted().suffix(64))
        }
        replacedOptimisticAgentMapByHost[cleanHost] = hostMap
        reconciledOptimisticPairsByHost[cleanHost] = seenPairs

        if anyChanged {
            syncLegacySideQuestionMirrorForActiveScope()
            syncDerivedActiveState()
        }
    }

    private func remapCrossHostSubagentAndPeerTabs(
        hostId: String,
        fromAgentId optId: String,
        toAgentId realId: String
    ) {
        let oldComposite = "\(hostId)::\(optId)"
        let newComposite = "\(hostId)::\(realId)"

        for scopeKey in Array(sidePanel.model.scopes.keys) where scopeKey.hostId != hostId {
            let state = sidePanel.state(for: scopeKey)
            let matchingTabs = state.tabs.filter { tab in
                guard tab.kind == .subagent || tab.kind == .peerSplit else { return false }
                if tab.targetId == oldComposite { return true }
                if tab.hostId == hostId && (tab.targetId == optId || tab.parentAgentId == optId) { return true }
                if tab.parentHostId == hostId && tab.parentAgentId == optId { return true }
                return false
            }
            guard !matchingTabs.isEmpty else { continue }

            let wasOpen = state.isOpen
            var remappedActiveId = state.activeTabId
            var remappedSplitId = state.splitSecondaryTabId

            for tab in matchingTabs {
                let nextTarget: String? = {
                    if tab.targetId == oldComposite { return newComposite }
                    if tab.hostId == hostId && tab.targetId == optId { return realId }
                    return tab.targetId
                }()
                let nextParent: String? = (tab.parentAgentId == optId && (tab.hostId == hostId || tab.parentHostId == hostId))
                    ? realId
                    : tab.parentAgentId
                let nextId: String = {
                    if let t = nextTarget, tab.id == "\(tab.kind.rawValue):\(tab.targetId ?? "")" {
                        return "\(tab.kind.rawValue):\(t)"
                    }
                    return tab.id
                }()
                let replacement = OrbitSidePanelTab(
                    id: nextId,
                    kind: tab.kind,
                    title: tab.title,
                    targetId: nextTarget,
                    isPinned: tab.isPinned,
                    focusLine: tab.focusLine,
                    focusEndLine: tab.focusEndLine,
                    focusColumn: tab.focusColumn,
                    focusNonce: tab.focusNonce,
                    providerSubagentId: tab.providerSubagentId,
                    parentAgentId: nextParent,
                    threadKey: tab.threadKey,
                    hostId: tab.hostId,
                    cwd: tab.cwd,
                    parentHostId: tab.parentHostId
                )
                if replacement.id != tab.id {
                    sidePanel.openTab(replacement, in: scopeKey, source: .auto, activate: false)
                    sidePanel.reorderTabs(sourceId: replacement.id, targetId: tab.id, insertAfter: true, in: scopeKey)
                    sidePanel.closeTab(id: tab.id, in: scopeKey)
                    if remappedActiveId == tab.id { remappedActiveId = replacement.id }
                    if remappedSplitId == tab.id { remappedSplitId = replacement.id }
                } else {
                    sidePanel.openTab(replacement, in: scopeKey, source: .auto, activate: false)
                }
            }
            if let remappedActiveId {
                sidePanel.selectTab(id: remappedActiveId, in: scopeKey)
            }
            if let remappedSplitId, remappedSplitId != remappedActiveId {
                sidePanel.setSplitSecondaryTab(id: remappedSplitId, in: scopeKey)
            }
            if !wasOpen {
                sidePanel.setOpen(false, in: scopeKey)
            }
        }
    }

    private func migrateComposerAndCachesFromOptimisticAgent(
        hostId: String,
        optId: String,
        realId: String,
        optScopeKey: String,
        realScopeKey: String,
        optDraftKey: String,
        realDraftKey: String
    ) {
        let wasActiveDraft = composer.activeDraftKey == optDraftKey
        let optRecord = composer.cachedDraftRecord(forKey: optDraftKey)
        let optWasRemote = composer.isDraftFromRemote(forKey: optDraftKey)

        if let optAttachments = attachmentsByDraftKey.removeValue(forKey: optDraftKey), !optAttachments.isEmpty {
            var existing = attachmentsByDraftKey[realDraftKey] ?? []
            for item in optAttachments where !existing.contains(where: { $0.id == item.id || $0.referencePath == item.referencePath }) {
                existing.append(item)
            }
            attachmentsByDraftKey[realDraftKey] = existing
        }

        if let optRich = composerParity.richAttachmentsByDraftKey.removeValue(forKey: optDraftKey), !optRich.isEmpty {
            var existing = composerParity.richAttachmentsByDraftKey[realDraftKey] ?? []
            for item in optRich where !existing.contains(where: { $0.id == item.id }) {
                existing.append(item)
            }
            composerParity.richAttachmentsByDraftKey[realDraftKey] = existing
        }
        if composerParity.dirtyRichAttachmentDraftKeys.remove(optDraftKey) != nil {
            composerParity.dirtyRichAttachmentDraftKeys.insert(realDraftKey)
        }
        if let epoch = composerParity.draftEpochByKey.removeValue(forKey: optDraftKey),
           composerParity.draftEpochByKey[realDraftKey] == nil {
            composerParity.draftEpochByKey[realDraftKey] = epoch
        }
        if composerParity.inFlightSubmitKeys.remove(optDraftKey) != nil {
            composerParity.inFlightSubmitKeys.insert(realDraftKey)
        }

        let optWireKey = "\(hostId)::\(optId)"
        let realWireKey = "\(hostId)::\(realId)"
        composerDraftSyncTaskByWireKey.removeValue(forKey: optWireKey)?.cancel()
        composerDraftSyncGenerationByWireKey.removeValue(forKey: optWireKey)
        composerDraftSyncPendingImmediateByWireKey.removeValue(forKey: optWireKey)
        if locallyEditedComposerWireScopes.contains(optWireKey) {
            unmarkComposerWireScopeLocallyEdited(optWireKey)
            markComposerWireScopeLocallyEdited(realWireKey)
        }
        if let seq = remoteDraftScopeSeqByKey.removeValue(forKey: optWireKey) {
            remoteDraftScopeSeqByKey[realWireKey] = max(remoteDraftScopeSeqByKey[realWireKey] ?? 0, seq)
        }
        if let jump = ui.pendingJumpTarget, jump.hostId == hostId, jump.agentId == optId {
            ui.pendingJumpTarget = OrbitMacPendingJumpTarget(
                hostId: hostId,
                agentId: realId,
                targetSeq: jump.targetSeq,
                nonce: jump.nonce,
                highlight: jump.highlight
            )
        }
        let optSubPrefix = "\(hostId)::\(optId)::"
        let realSubPrefix = "\(hostId)::\(realId)::"
        let matchingArchivedSubs = ui.archivedProviderSubagentKeys.filter { $0.hasPrefix(optSubPrefix) }
        if !matchingArchivedSubs.isEmpty {
            var updated = ui.archivedProviderSubagentKeys
            for oldKey in matchingArchivedSubs {
                updated.remove(oldKey)
                updated.insert(realSubPrefix + String(oldKey.dropFirst(optSubPrefix.count)))
            }
            ui.archivedProviderSubagentKeys = updated
        }

        if let optRecord, !optRecord.isEmpty, composer.cachedDraftRecord(forKey: realDraftKey) == nil {
            composer.applyRemoteDraft(
                forKey: realDraftKey,
                text: optRecord.text,
                isFromRemote: optWasRemote,
                core: session?.core
            )
            if let core = session?.core,
               let encoded = try? JSONEncoder().encode(optRecord),
               let json = String(data: encoded, encoding: .utf8) {
                Task {
                    await OrbitCoreExecutor.shared.run(lane: .localStore) {
                        try? core.setComposerDraft(draftKey: realDraftKey, draftJson: json)
                    }
                }
            }
        }
        composer.clearDraft(forKey: optDraftKey, core: session?.core)

        if wasActiveDraft {
            let core = session?.core
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.composer.switchScope(to: realDraftKey, core: core)
                if let optRecord, self.composer.activeDraftKey == realDraftKey {
                    if self.composer.text.isEmpty && !optRecord.text.isEmpty {
                        self.composer.text = optRecord.text
                    }
                    if self.composer.slashDirectiveRaw == nil, let dir = optRecord.slashDirectiveRaw {
                        self.composer.slashDirectiveRaw = dir
                    }
                    if OrbitComposerDraftRecord.isEmptyJsonPayload(self.composer.inlineMentionsJson),
                       let mentions = optRecord.inlineMentionsJson {
                        self.composer.inlineMentionsJson = mentions
                    }
                    if OrbitComposerDraftRecord.isEmptyJsonPayload(self.composer.pastedAttachmentsJson),
                       let pastes = optRecord.pastedAttachmentsJson {
                        self.composer.pastedAttachmentsJson = pastes
                    }
                    if OrbitComposerDraftRecord.isEmptyJsonPayload(self.composer.diffQuotesJson),
                       let quotes = optRecord.diffQuotesJson {
                        self.composer.diffQuotesJson = quotes
                    }
                    if OrbitComposerDraftRecord.isEmptyJsonPayload(self.composer.attachmentsJson),
                       let atts = optRecord.attachmentsJson {
                        self.composer.attachmentsJson = atts
                    }
                    if (self.composer.sideQuestionDraft?.isEmpty ?? true),
                       let btw = optRecord.sideQuestionDraft {
                        self.composer.sideQuestionDraft = btw
                    }
                    self.scheduleComposerDraftPersist()
                }
                self.hydrateComposerScopeStateAfterSwitch(forDraftKey: realDraftKey)
            }
        }

        // Shelf caches (`OrbitPlanShelfCache` & `OrbitGoalShelfCache`)
        if let planPref = composerParity.planShelfCache.get(scope: optScopeKey) {
            if composerParity.planShelfCache.get(scope: realScopeKey) == nil {
                composerParity.planShelfCache.save(scope: realScopeKey, preference: planPref)
            }
            composerParity.planShelfCache.save(scope: optScopeKey, preference: nil)
        }
        if let goalPref = composerParity.goalShelfCache.get(scope: optScopeKey) {
            if composerParity.goalShelfCache.get(scope: realScopeKey) == nil {
                composerParity.goalShelfCache.save(scope: realScopeKey, preference: goalPref)
            }
            composerParity.goalShelfCache.save(scope: optScopeKey, preference: nil)
        }

        // `ui.lastSelectedAgentByWorkspace` & session tracking sets
        let wsHostPrefix = "\(hostId)::"
        for (wsKey, selectedId) in ui.lastSelectedAgentByWorkspace
        where wsKey.hasPrefix(wsHostPrefix) && selectedId == optId {
            ui.lastSelectedAgentByWorkspace[wsKey] = realId
        }
        if activeScope == OrbitSessionScopeKey(hostId: hostId, agentId: realId)
            || windowPreferences?.lastSelectedSession == OrbitSessionScopeKey(hostId: hostId, agentId: optId) {
            windowPreferences?.saveLastSelectedSession(hostId: hostId, agentId: realId)
        }
        if ui.rewoundToZeroScopes.remove(optScopeKey) != nil {
            ui.rewoundToZeroScopes.insert(realScopeKey)
        }
        if let seq = lastCheckedApprovalSeqByScope.removeValue(forKey: optScopeKey) {
            lastCheckedApprovalSeqByScope[realScopeKey] = max(lastCheckedApprovalSeqByScope[realScopeKey] ?? 0, seq)
        }
        if let telemetry = sessionTelemetryByScopeKey.removeValue(forKey: optScopeKey) {
            sessionTelemetryOrder.removeAll(where: { $0 == optScopeKey })
            if sessionTelemetryByScopeKey[realScopeKey] == nil {
                storeSessionTelemetry(telemetry, forScopeKey: realScopeKey)
            }
        }
        sessionTelemetryRefreshTaskByScopeKey.removeValue(forKey: optScopeKey)?.cancel()
        notifications.remapScope(from: optScopeKey, to: realScopeKey)
        for (manualScopeKey, orderedIds) in sidebarPrefs.threadManualOrder
        where manualScopeKey.hasPrefix(wsHostPrefix) && orderedIds.contains(optId) {
            var remapped: [String] = []
            for id in orderedIds {
                let target = (id == optId) ? realId : id
                if !remapped.contains(target) {
                    remapped.append(target)
                }
            }
            sidebarPrefs.threadManualOrder[manualScopeKey] = remapped
        }

        // Migrate `/btw` keys (`"\(hostId)::\(optId)::"` -> `"\(hostId)::\(realId)::"`)
        migrateSideQuestionThreadKeys(
            fromPrefix: "\(hostId)::\(optId)::",
            toPrefix: "\(hostId)::\(realId)::"
        )
    }

    /// Remaps all `ui.sideQuestion*` and `workbench.sideQuestion*` entries matching `oldPrefix`
    /// onto `newPrefix` (shared by draft promotion `host:::: -> host::ag_*::` and optimistic ID
    /// reconciliation `host::opt_*:: -> host::ag_*::`).
    func migrateSideQuestionThreadKeys(fromPrefix oldPrefix: String, toPrefix newPrefix: String) {
        guard !oldPrefix.isEmpty, !newPrefix.isEmpty, oldPrefix != newPrefix else { return }

        var allMatchingOldKeys = Set<String>()
        for k in ui.sideQuestionsByThreadKey.keys where k.hasPrefix(oldPrefix) { allMatchingOldKeys.insert(k) }
        for k in ui.sideQuestionStreamingByThreadKey.keys where k.hasPrefix(oldPrefix) { allMatchingOldKeys.insert(k) }
        for k in ui.sideQuestionRequestIdByThreadKey.keys where k.hasPrefix(oldPrefix) { allMatchingOldKeys.insert(k) }
        for k in ui.sideQuestionWriteBlockedByThreadKey.keys where k.hasPrefix(oldPrefix) { allMatchingOldKeys.insert(k) }
        for k in ui.sideQuestionStepsByThreadKey.keys where k.hasPrefix(oldPrefix) { allMatchingOldKeys.insert(k) }
        for k in workbench.sideQuestionMetaByThreadKey.keys where k.hasPrefix(oldPrefix) { allMatchingOldKeys.insert(k) }
        for k in workbench.pendingSideQuestionContextByThreadKey.keys where k.hasPrefix(oldPrefix) { allMatchingOldKeys.insert(k) }
        for k in workbench.sideQuestionPendingQuotesByThreadKey.keys where k.hasPrefix(oldPrefix) { allMatchingOldKeys.insert(k) }
        for k in workbench.sideQuestionPendingAttachmentsByThreadKey.keys where k.hasPrefix(oldPrefix) { allMatchingOldKeys.insert(k) }
        for k in workbench.sideQuestionModelOverrideByThreadKey.keys where k.hasPrefix(oldPrefix) { allMatchingOldKeys.insert(k) }
        for k in workbench.sideQuestionDraftByThreadKey.keys where k.hasPrefix(oldPrefix) { allMatchingOldKeys.insert(k) }
        for k in workbench.sideQuestionDeltaPendingByThreadKey.keys where k.hasPrefix(oldPrefix) { allMatchingOldKeys.insert(k) }
        for k in workbench.sideQuestionGenerationByThreadKey.keys where k.hasPrefix(oldPrefix) { allMatchingOldKeys.insert(k) }
        guard !allMatchingOldKeys.isEmpty else { return }

        for oldKey in allMatchingOldKeys {
            let suffix = String(oldKey.dropFirst(oldPrefix.count))
            let newKey = newPrefix + suffix

            workbench.sideQuestionFlushTaskByThreadKey.removeValue(forKey: oldKey)?.cancel()
            workbench.sideQuestionFlushTokenByThreadKey.removeValue(forKey: oldKey)
            var oldMessages = ui.sideQuestionsByThreadKey.removeValue(forKey: oldKey) ?? []
            if let pending = workbench.sideQuestionDeltaPendingByThreadKey.removeValue(forKey: oldKey), !pending.isEmpty {
                for (id, chunk) in pending {
                    if let idx = oldMessages.firstIndex(where: { $0.id == id }) {
                        oldMessages[idx].text.append(chunk)
                    }
                }
            }
            if !oldMessages.isEmpty || ui.sideQuestionsByThreadKey[newKey] == nil {
                let existingNew = ui.sideQuestionsByThreadKey[newKey] ?? []
                ui.sideQuestionsByThreadKey[newKey] = existingNew.isEmpty ? oldMessages : (oldMessages + existingNew)
            }
            if let streaming = ui.sideQuestionStreamingByThreadKey.removeValue(forKey: oldKey) {
                ui.sideQuestionStreamingByThreadKey[newKey] = (ui.sideQuestionStreamingByThreadKey[newKey] == true) || streaming
            }
            if let reqId = ui.sideQuestionRequestIdByThreadKey.removeValue(forKey: oldKey),
               ui.sideQuestionRequestIdByThreadKey[newKey] == nil {
                ui.sideQuestionRequestIdByThreadKey[newKey] = reqId
            }
            if let blocked = ui.sideQuestionWriteBlockedByThreadKey.removeValue(forKey: oldKey),
               ui.sideQuestionWriteBlockedByThreadKey[newKey] == nil {
                ui.sideQuestionWriteBlockedByThreadKey[newKey] = blocked
            }
            if let steps = ui.sideQuestionStepsByThreadKey.removeValue(forKey: oldKey),
               ui.sideQuestionStepsByThreadKey[newKey] == nil {
                ui.sideQuestionStepsByThreadKey[newKey] = steps
            }
            if let meta = workbench.sideQuestionMetaByThreadKey.removeValue(forKey: oldKey),
               workbench.sideQuestionMetaByThreadKey[newKey] == nil {
                workbench.sideQuestionMetaByThreadKey[newKey] = meta
            }
            if let ctx = workbench.pendingSideQuestionContextByThreadKey.removeValue(forKey: oldKey),
               workbench.pendingSideQuestionContextByThreadKey[newKey] == nil {
                workbench.pendingSideQuestionContextByThreadKey[newKey] = ctx
            }
            if let quotes = workbench.sideQuestionPendingQuotesByThreadKey.removeValue(forKey: oldKey) {
                var merged = workbench.sideQuestionPendingQuotesByThreadKey[newKey] ?? []
                for q in quotes where !merged.contains(q) { merged.append(q) }
                workbench.sideQuestionPendingQuotesByThreadKey[newKey] = merged
            }
            if let atts = workbench.sideQuestionPendingAttachmentsByThreadKey.removeValue(forKey: oldKey) {
                let existing = workbench.sideQuestionPendingAttachmentsByThreadKey[newKey] ?? []
                workbench.sideQuestionPendingAttachmentsByThreadKey[newKey] = existing + atts
            }
            if let override = workbench.sideQuestionModelOverrideByThreadKey.removeValue(forKey: oldKey),
               workbench.sideQuestionModelOverrideByThreadKey[newKey] == nil {
                workbench.sideQuestionModelOverrideByThreadKey[newKey] = override
            }
            if let draft = workbench.sideQuestionDraftByThreadKey.removeValue(forKey: oldKey),
               (workbench.sideQuestionDraftByThreadKey[newKey]?.isEmpty ?? true) {
                workbench.sideQuestionDraftByThreadKey[newKey] = draft
            }
            if let gen = workbench.sideQuestionGenerationByThreadKey.removeValue(forKey: oldKey) {
                workbench.sideQuestionGenerationByThreadKey[newKey] = max(
                    workbench.sideQuestionGenerationByThreadKey[newKey] ?? 0,
                    gen
                )
            }
        }
    }

    // MARK: - Complete Per-Host & Per-Session Cache Eviction (`P2-PERF-06` + `P3-STATE-01`)

    /// Prunes all per-host and `hostId::...`-scoped caches whenever hosts are removed (including
    /// last-host unpair / Cloud Sync sign-out with `clearLocalHosts: true` after bootstrap).
    /// Mutates `@Observable` dictionaries ONLY when stale host keys actually exist.
    public func pruneRemovedHosts(keeping liveHostIds: Set<String>) {
        guard hasCompletedInitialBootstrap || !liveHostIds.isEmpty else { return }

        func filterIfNeeded<V>(_ dict: inout [String: V]) {
            if dict.keys.contains(where: { !liveHostIds.contains($0) }) {
                dict = dict.filter { liveHostIds.contains($0.key) }
            }
        }

        // Close surfaces, evict scoped/draft/wire caches, stagePool stores, and sidePanel scopes first
        // while `ui.terminalTabsByHost` and `workbench` still enumerate removed host IDs.
        let activeHostCleared = pruneAppStoreScopedHostCaches(keeping: liveHostIds)

        filterIfNeeded(&installedPluginsByHost)
        filterIfNeeded(&sandboxPolicyByHost)
        filterIfNeeded(&taskRoutingPolicyJsonByHost)
        filterIfNeeded(&voiceConfigJsonByHost)
        filterIfNeeded(&cliHarnessesJsonByHost)
        filterIfNeeded(&remoteDraftSnapshotSeqByHost)
        filterIfNeeded(&remoteSyncedComposerScopesByHost)
        filterIfNeeded(&reconciledOptimisticPairsByHost)
        filterIfNeeded(&replacedOptimisticAgentMapByHost)
        onlineDraftSyncHostIds.formIntersection(liveHostIds)

        workbench.pruneRemovedHosts(keeping: liveHostIds)
        ui.pruneRemovedHosts(keeping: liveHostIds)
        composerParity.pruneRemovedHosts(keeping: liveHostIds)
        notifications.pruneRemovedHosts(keeping: liveHostIds)

        if let sHost = ui.settingsHostId, !liveHostIds.contains(sHost) {
            ui.settingsHostId = fleet.selectedHostId.flatMap { liveHostIds.contains($0) ? $0 : nil }
                ?? fleet.hosts.first(where: { liveHostIds.contains($0.hostId) })?.hostId
        }
        if activeHostCleared {
            syncActiveWorkbenchSingletonsFromCaches()
            syncLegacySideQuestionMirrorForActiveScope()
        }
    }

    /// Unified client-state eviction for archived, reclaimed, deleted, or dropped conversation scopes.
    public func purgeConversationClientState(
        hostId: String,
        agentId: String,
        clearPersistedDraft: Bool = false
    ) {
        let cleanHost = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAgent = agentId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty, !cleanAgent.isEmpty else { return }

        let knownCwd = resolvedConversationCwd(hostId: cleanHost, agentId: cleanAgent)
        let scope = OrbitSessionScopeKey(hostId: cleanHost, agentId: cleanAgent)
        let scopeKey = scope.storageKey
        let isDraftScope = scope.isDraftScope

        sidePanel.dropScope(scope)
        workbench.cleanupScopeState(scopeKey: scopeKey)
        OrbitMacBrowserSurfaceRegistry.shared.evictScope(prefix: "\(scopeKey)::browser::")

        // 1. Evict all `ui.sideQuestion*` & `workbench.sideQuestion*` keys and their `entryId`s.
        let threadPrefix = isDraftScope ? "\(cleanHost)::::" : "\(cleanHost)::\(cleanAgent)::"
        var threadKeys = Set<String>()
        for k in ui.sideQuestionsByThreadKey.keys where k.hasPrefix(threadPrefix) { threadKeys.insert(k) }
        for k in ui.sideQuestionStreamingByThreadKey.keys where k.hasPrefix(threadPrefix) { threadKeys.insert(k) }
        for k in ui.sideQuestionRequestIdByThreadKey.keys where k.hasPrefix(threadPrefix) { threadKeys.insert(k) }
        for k in ui.sideQuestionWriteBlockedByThreadKey.keys where k.hasPrefix(threadPrefix) { threadKeys.insert(k) }
        for k in ui.sideQuestionStepsByThreadKey.keys where k.hasPrefix(threadPrefix) { threadKeys.insert(k) }
        for k in workbench.sideQuestionMetaByThreadKey.keys where k.hasPrefix(threadPrefix) { threadKeys.insert(k) }
        for k in workbench.pendingSideQuestionContextByThreadKey.keys where k.hasPrefix(threadPrefix) { threadKeys.insert(k) }
        for k in workbench.sideQuestionPendingQuotesByThreadKey.keys where k.hasPrefix(threadPrefix) { threadKeys.insert(k) }
        for k in workbench.sideQuestionPendingAttachmentsByThreadKey.keys where k.hasPrefix(threadPrefix) { threadKeys.insert(k) }
        for k in workbench.sideQuestionModelOverrideByThreadKey.keys where k.hasPrefix(threadPrefix) { threadKeys.insert(k) }
        for k in workbench.sideQuestionDraftByThreadKey.keys where k.hasPrefix(threadPrefix) { threadKeys.insert(k) }
        for k in workbench.sideQuestionFlushTaskByThreadKey.keys where k.hasPrefix(threadPrefix) { threadKeys.insert(k) }
        for k in workbench.sideQuestionDeltaPendingByThreadKey.keys where k.hasPrefix(threadPrefix) { threadKeys.insert(k) }
        for k in workbench.sideQuestionFlushTokenByThreadKey.keys where k.hasPrefix(threadPrefix) { threadKeys.insert(k) }
        for k in workbench.sideQuestionGenerationByThreadKey.keys where k.hasPrefix(threadPrefix) { threadKeys.insert(k) }

        for key in threadKeys {
            workbench.sideQuestionFlushTaskByThreadKey.removeValue(forKey: key)?.cancel()
            workbench.sideQuestionDeltaPendingByThreadKey.removeValue(forKey: key)
            workbench.sideQuestionFlushTokenByThreadKey.removeValue(forKey: key)
            workbench.sideQuestionGenerationByThreadKey.removeValue(forKey: key)
            workbench.sideQuestionMetaByThreadKey.removeValue(forKey: key)
            workbench.pendingSideQuestionContextByThreadKey.removeValue(forKey: key)
            workbench.sideQuestionPendingQuotesByThreadKey.removeValue(forKey: key)
            workbench.sideQuestionPendingAttachmentsByThreadKey.removeValue(forKey: key)
            workbench.sideQuestionModelOverrideByThreadKey.removeValue(forKey: key)
            workbench.sideQuestionDraftByThreadKey.removeValue(forKey: key)

            if let reqId = ui.sideQuestionRequestIdByThreadKey.removeValue(forKey: key),
               let core = session?.core {
                Task {
                    _ = try? await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                        try core.cancelSideQuestion(hostId: cleanHost, requestId: reqId)
                    }
                }
            }
            if let messages = ui.sideQuestionsByThreadKey.removeValue(forKey: key) {
                for msg in messages {
                    ui.sideQuestionStepsByEntryId.removeValue(forKey: msg.id)
                    ui.sideQuestionWriteBlockedByEntryId.removeValue(forKey: msg.id)
                    if let eid = msg.entryId {
                        ui.sideQuestionStepsByEntryId.removeValue(forKey: eid)
                        ui.sideQuestionWriteBlockedByEntryId.removeValue(forKey: eid)
                    }
                }
            }
            ui.sideQuestionStreamingByThreadKey.removeValue(forKey: key)
            ui.sideQuestionWriteBlockedByThreadKey.removeValue(forKey: key)
            ui.sideQuestionStepsByThreadKey.removeValue(forKey: key)
        }
        if !threadKeys.isEmpty {
            syncLegacySideQuestionMirrorForActiveScope()
        }

        // 2. Evict rich attachments, draft dirty flags, and optionally persisted draft state.
        let draftKey = isDraftScope
            ? OrbitComposerDomainStore.draftKey(hostId: cleanHost, agentId: nil)
            : OrbitComposerDomainStore.draftKey(hostId: cleanHost, agentId: cleanAgent)
        if !isDraftScope || clearPersistedDraft {
            if !draftKey.isEmpty {
                composerParity.draftEpochByKey[draftKey] = (composerParity.draftEpochByKey[draftKey] ?? 0) &+ 1
                if composerParity.draftEpochByKey.count > 128 {
                    let activeKey = composer.activeDraftKey
                    composerParity.draftEpochByKey = composerParity.draftEpochByKey.filter {
                        $0.key == activeKey || $0.key == draftKey
                    }
                }
                if let removedRich = composerParity.richAttachmentsByDraftKey.removeValue(forKey: draftKey) {
                    for item in removedRich {
                        composerParity.failedUploadSourceURLById.removeValue(forKey: item.id)
                    }
                }
                composerParity.dirtyRichAttachmentDraftKeys.remove(draftKey)
                attachmentsByDraftKey.removeValue(forKey: draftKey)

                if clearPersistedDraft {
                    composer.clearDraft(forKey: draftKey, core: session?.core)
                    let wireScope = isDraftScope ? OrbitComposerDomainStore.newSessionWireScope : cleanAgent
                    let wireKey = "\(cleanHost)::\(wireScope)"
                    composerDraftSyncTaskByWireKey.removeValue(forKey: wireKey)?.cancel()
                    composerDraftSyncGenerationByWireKey.removeValue(forKey: wireKey)
                    composerDraftSyncPendingImmediateByWireKey.removeValue(forKey: wireKey)
                    unmarkComposerWireScopeLocallyEdited(wireKey)
                    remoteSyncedComposerScopesByHost[cleanHost]?.remove(wireScope)
                    remoteDraftScopeSeqByKey.removeValue(forKey: wireKey)
                }
            }
        }

        // 3. Evict shelf caches, session PRs, rewind markers, workspace pointers, and notification state.
        composerParity.planShelfCache.save(scope: scopeKey, preference: nil)
        composerParity.goalShelfCache.save(scope: scopeKey, preference: nil)
        ui.rewoundToZeroScopes.remove(scopeKey)
        lastCheckedApprovalSeqByScope.removeValue(forKey: scopeKey)
        sessionTelemetryByScopeKey.removeValue(forKey: scopeKey)
        sessionTelemetryOrder.removeAll(where: { $0 == scopeKey })
        sessionTelemetryRefreshTaskByScopeKey.removeValue(forKey: scopeKey)?.cancel()
        notifications.removeScope(scopeKey)

        ui.sessionCreatedPrsByScope.removeValue(forKey: scopeKey)
        if clearPersistedDraft, let cwd = knownCwd, !cwd.isEmpty {
            let hasRemainingLiveSibling = (fleet.hostDetailsById[cleanHost]?.agents ?? []).contains {
                $0.agentId != cleanAgent
                    && $0.archivedAtRfc3339 == nil
                    && OrbitPathLogic.areCanonicalPathsEqual($0.cwd, cwd)
            }
            if !hasRemainingLiveSibling {
                ui.sessionCreatedPrsByScope.removeValue(forKey: "\(cleanHost)::\(cwd)")
                let normKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: cleanHost, cwd: cwd)
                ui.sessionCreatedPrsByScope.removeValue(forKey: normKey)
            }
        }
        if ui.sessionCreatedPrsByScope.count > 64 {
            let keepWs = resolvedActiveWorkspaceCacheKey
            ui.sessionCreatedPrsByScope = ui.sessionCreatedPrsByScope.filter { $0.key == keepWs }
        }

        let subagentPrefix = "\(cleanHost)::\(cleanAgent)::"
        if ui.archivedProviderSubagentKeys.contains(where: { $0.hasPrefix(subagentPrefix) }) {
            ui.archivedProviderSubagentKeys = ui.archivedProviderSubagentKeys.filter { !$0.hasPrefix(subagentPrefix) }
        }
        if clearPersistedDraft {
            let wsHostPrefix = "\(cleanHost)::"
            for (wsKey, selectedId) in Array(ui.lastSelectedAgentByWorkspace)
            where wsKey.hasPrefix(wsHostPrefix) && selectedId == cleanAgent {
                ui.lastSelectedAgentByWorkspace.removeValue(forKey: wsKey)
            }
        }
    }

    // MARK: - Decoupled Coalescing Event Drains

    func enqueueInvalidationBatch(_ batch: OrbitCoreInvalidationBatch) {
        guard session != nil else { return }

        if !batch.timelines.isEmpty {
            for (k, v) in batch.timelines {
                pendingTimelineInvalidations[k] = max(pendingTimelineInvalidations[k] ?? 0, v)
            }
            if timelineDrainTask == nil {
                timelineDrainToken &+= 1
                let token = timelineDrainToken
                timelineDrainTask = Task { @MainActor [weak self] in
                    await self?.drainPendingTimelineInvalidationsLoop(token: token)
                }
            }
        }

        var hasMetadataWork = false
        if let fleetRev = batch.fleetRevision {
            pendingInvalidationBatch.fleetRevision = max(pendingInvalidationBatch.fleetRevision ?? 0, fleetRev)
            hasMetadataWork = true
        }
        if let prefsRev = batch.uiPreferencesRevision {
            pendingInvalidationBatch.uiPreferencesRevision = max(pendingInvalidationBatch.uiPreferencesRevision ?? 0, prefsRev)
            hasMetadataWork = true
        }
        for (k, v) in batch.hosts {
            pendingInvalidationBatch.hosts[k] = max(pendingInvalidationBatch.hosts[k] ?? 0, v)
            hasMetadataWork = true
        }
        for (k, v) in batch.gitWorkspaces {
            pendingInvalidationBatch.gitWorkspaces[k] = max(pendingInvalidationBatch.gitWorkspaces[k] ?? 0, v)
            hasMetadataWork = true
        }
        for (k, v) in batch.terminals {
            pendingInvalidationBatch.terminals[k] = max(pendingInvalidationBatch.terminals[k] ?? 0, v)
            hasMetadataWork = true
        }
        for (k, v) in batch.composerDrafts {
            pendingInvalidationBatch.composerDrafts[k] = max(pendingInvalidationBatch.composerDrafts[k] ?? 0, v)
            hasMetadataWork = true
        }

        guard hasMetadataWork, invalidationDrainTask == nil else { return }
        invalidationDrainToken &+= 1
        let token = invalidationDrainToken
        invalidationDrainTask = Task { @MainActor [weak self] in
            await self?.drainPendingInvalidationsLoop(token: token)
        }
    }

    private func drainPendingTimelineInvalidationsLoop(token: UInt64) async {
        defer {
            if timelineDrainToken == token {
                timelineDrainTask = nil
            }
        }
        while !Task.isCancelled, let core = session?.core, !pendingTimelineInvalidations.isEmpty {
            let timelines = pendingTimelineInvalidations
            pendingTimelineInvalidations.removeAll(keepingCapacity: true)

            var timelineBatch = OrbitCoreInvalidationBatch()
            timelineBatch.timelines = timelines
            await stagePool.applyInvalidation(timelineBatch, core: core, primaryScope: activeScope)
            guard !Task.isCancelled, session != nil else { return }
            for key in timelines.keys {
                recordLatestCompactionSeq(for: OrbitSessionScopeKey(hostId: key.hostId, agentId: key.agentId))
            }
            if windowPreferences?.composerFooterMetrics.enabled != false,
               let desktop = session?.desktop {
                let scopesToRefresh = timelines.keys.filter {
                    !$0.hostId.isEmpty && !$0.agentId.isEmpty && !$0.agentId.hasPrefix("opt_")
                }
                if !scopesToRefresh.isEmpty {
                    let snapshots: [(String, FfiSessionTelemetrySnapshot)] = await OrbitCoreExecutor.shared.run(lane: .utility) {
                        scopesToRefresh.compactMap { key in
                            guard let snap = desktop.getCachedSessionTelemetry(hostId: key.hostId, agentId: key.agentId) else {
                                return nil
                            }
                            return ("\(key.hostId)::\(key.agentId)", snap)
                        }
                    }
                    guard !Task.isCancelled, session != nil else { return }
                    for (scopeKey, snap) in snapshots {
                        storeSessionTelemetry(snap, forScopeKey: scopeKey)
                    }
                }
            }
            syncActiveStageScalarsOnly()
            markActiveVisibleSessionReadIfNeeded()
        }
    }

    func recordLatestCompactionSeq(for scope: OrbitSessionScopeKey) {
        guard let maxCompactionSeq = stagePool.existingStoreUntracked(for: scope)?.latestCompactionSeq,
              maxCompactionSeq > 0 else {
            return
        }
        let key = scope.storageKey
        if maxCompactionSeq > (latestCompactionSeqByScopeKey[key] ?? 0) {
            latestCompactionSeqByScopeKey[key] = maxCompactionSeq
        }
    }

    private func drainPendingInvalidationsLoop(token: UInt64) async {
        defer {
            if invalidationDrainToken == token {
                invalidationDrainTask = nil
            }
        }
        while !Task.isCancelled, let core = session?.core, !pendingInvalidationBatch.isEmpty {
            let batch = pendingInvalidationBatch
            pendingInvalidationBatch = OrbitCoreInvalidationBatch()

            let fleetTouched = batch.fleetRevision != nil || !batch.hosts.isEmpty
            let prevHostsVer = fleet.hostsVersion
            let prevHostDetailsVer = fleet.hostDetailsVersion
            let prevSidebarVer = fleet.sidebarSnapshotVersion

            var sidebarQueryParamsChanged = false
            if batch.uiPreferencesRevision != nil {
                sidebarQueryParamsChanged = await hydrateSidebarUiPreferences(core: core)
                guard !Task.isCancelled, session != nil else { return }
            }

            await withTaskGroup(of: Void.self) { group in
                if fleetTouched {
                    group.addTask { @MainActor in
                        await self.fleet.applyInvalidation(batch, core: core)
                    }
                } else if sidebarQueryParamsChanged {
                    group.addTask { @MainActor in
                        await self.fleet.refreshSidebar(core: core)
                    }
                }
                if !batch.composerDrafts.isEmpty {
                    group.addTask { @MainActor in
                        await self.handleComposerDraftInvalidations(batch.composerDrafts, core: core)
                    }
                }
            }
            guard !Task.isCancelled, session != nil else { return }

            let fleetActuallyMutated = fleetTouched && (
                fleet.hostsVersion != prevHostsVer
                || fleet.hostDetailsVersion != prevHostDetailsVer
                || fleet.sidebarSnapshotVersion != prevSidebarVer
            )

            if fleetActuallyMutated {
                markActiveVisibleSessionReadIfNeeded()
            }

            if !batch.terminals.isEmpty {
                var touchedTerminalHosts = Set<String>()
                for key in batch.terminals.keys where !key.hostId.isEmpty {
                    touchedTerminalHosts.insert(key.hostId)
                }
                for hostId in touchedTerminalHosts {
                    workbench.terminalRevisionByHost[hostId, default: 0] &+= 1
                }
            }

            if fleetActuallyMutated {
                let liveHostIds = Set(fleet.hosts.map(\.hostId))
                pruneRemovedHosts(keeping: liveHostIds)

                // Reconcile `opt_* -> ag_*` BEFORE `reconcileActiveScopeWithLiveFleet()`!
                for (hostId, detail) in fleet.hostDetailsById where !detail.replacedOptimisticAgents.isEmpty {
                    reconcileReplacedOptimisticAgents(forHostId: hostId, detail: detail)
                }

                reconcileActiveScopeWithLiveFleet()

                var touchedHostIds = Set(batch.hosts.keys.filter { !$0.isEmpty })
                if batch.fleetRevision != nil {
                    for hid in fleet.hostDetailsById.keys {
                        touchedHostIds.insert(hid)
                    }
                }
                if !touchedHostIds.isEmpty {
                    await withTaskGroup(of: Void.self) { group in
                        for hostId in touchedHostIds {
                            group.addTask { @MainActor in
                                await self.syncHostWorkbenchProjections(forHostId: hostId, core: core)
                            }
                        }
                    }
                    guard !Task.isCancelled, session != nil else { return }
                }
                syncActiveWorkbenchSingletonsFromCaches()

                await withTaskGroup(of: Void.self) { group in
                    group.addTask { @MainActor in
                        await self.reconcileOnlineDraftSyncHosts(core: core)
                    }
                    group.addTask { @MainActor in
                        await self.refreshPersonalAgentBriefing(openIfDiscovered: false)
                    }
                }
                guard !Task.isCancelled, session != nil else { return }
            }

            if batch.uiPreferencesRevision != nil, let scope = activeScope {
                revealSessionInSidebar(hostId: scope.hostId, agentId: scope.agentId, persistExpansion: false)
            }

            if fleetActuallyMutated,
               let scope = activeScope,
               batch.hosts[scope.hostId] != nil,
               pendingTimelineInvalidations[OrbitCoreInvalidationBatch.TimelineKey(hostId: scope.hostId, agentId: scope.agentId)] == nil,
               let activeStage = stagePool.existingStoreUntracked(for: scope) {
                let latestHostAgent = fleet.hostDetailsById[scope.hostId]?.agents.first(where: { $0.agentId == scope.agentId })
                if let latestHostAgent, !OrbitStageStore.agentCardEqualsStructurally(latestHostAgent, activeStage.agentCard) {
                    await activeStage.refreshDelta(core: core)
                    guard !Task.isCancelled, session != nil else { return }
                }
            }

            if !batch.gitWorkspaces.isEmpty {
                await drainGitWorkspaceInvalidations(batch.gitWorkspaces, core: core)
                guard !Task.isCancelled, session != nil else { return }
            }

            if fleetActuallyMutated
                || sidebarQueryParamsChanged
                || !batch.composerDrafts.isEmpty
                || !batch.terminals.isEmpty
                || !batch.gitWorkspaces.isEmpty
                || batch.uiPreferencesRevision != nil {
                syncDerivedActiveState()
            }

            if fleetActuallyMutated && (fleet.totalPendingApprovals > 0 || activeStageStore?.pendingPermissions.isEmpty == false) {
                dispatchNewApprovalNotificationsIfNeeded()
            }
            if fleetActuallyMutated {
                scanNonApprovalNotificationTransitions()
            }
        }
    }

    func reconcileActiveScopeWithLiveFleet() {
        guard hasCompletedInitialBootstrap, workspacePanel == .conversation, !isDraftNewSession else { return }
        if activeScope == nil {
            if fleet.sidebar != nil {
                autoSelectInitialSessionIfNeeded()
            }
            return
        }
        guard let scope = activeScope,
              let hostDetail = fleet.hostDetailsById[scope.hostId],
              let hostCard = fleet.hosts.first(where: { $0.hostId == scope.hostId }),
              (hostCard.connectionState == .onlineDirect || hostCard.connectionState == .onlineRelay) else {
            return
        }
        let stillActive = hostDetail.agents.contains {
            $0.agentId == scope.agentId && $0.archivedAtRfc3339 == nil
        }
        if !stillActive && !scope.agentId.hasPrefix("opt_") {
            selectSessionTask?.cancel()
            selectSessionTask = nil
            stagePool.unpin(scope)
            stagePool.evict(scope)
            purgeConversationClientState(hostId: scope.hostId, agentId: scope.agentId)
            fleet.selectSession(hostId: scope.hostId, agentId: nil)
            sidePanel.setActiveScope(hostId: nil, agentId: nil)
            activeStageStore = nil
            autoSelectInitialSessionIfNeeded()
        }
    }
}
