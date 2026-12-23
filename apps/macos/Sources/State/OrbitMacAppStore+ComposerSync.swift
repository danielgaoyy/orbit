import Foundation

// MARK: - Bidirectional Cross-Device Composer Draft & Config Synchronization (Tauri + iOS Parity)

extension OrbitMacAppStore {
    /// Wire representation of the current new-session draft configuration (`"__draft__"` scope).
    public func currentLiveComposerDraftConfig() -> FfiComposerDraftConfig {
        FfiComposerDraftConfig(
            provider: draftProvider,
            acpAgentId: draftAcpAgentId,
            model: draftModel,
            effort: draftEffort,
            fastMode: draftFastMode,
            mode: draftMode
        )
    }

    /// Publishes the active Composer's text (and new-session config when in `"__draft__"` scope)
    /// to `orbit-daemon` for live cross-device sync (Tauri Desktop, iOS, other Macs).
    public func publishLiveComposerDraft(immediate: Bool) {
        guard !isApplyingRemoteComposerDraft else { return }
        let draftKey = composer.activeDraftKey
        let textSnapshot = composer.text
        publishLiveComposerDraft(forDraftKey: draftKey, text: textSnapshot, immediate: immediate)
    }

    static let maxLocallyEditedComposerWireScopes: Int = 128

    /// Records `wireKey` as locally edited with true LRU eviction (protecting the currently active
    /// scope) so active scopes are never blanket-wiped when exceeding 128 entries.
    public func markComposerWireScopeLocallyEdited(_ wireKey: String) {
        guard !wireKey.isEmpty else { return }
        if locallyEditedComposerWireScopes.contains(wireKey) {
            if let idx = locallyEditedComposerWireScopeOrder.firstIndex(of: wireKey) {
                locallyEditedComposerWireScopeOrder.remove(at: idx)
            }
            locallyEditedComposerWireScopeOrder.append(wireKey)
            return
        }
        locallyEditedComposerWireScopes.insert(wireKey)
        locallyEditedComposerWireScopeOrder.append(wireKey)

        let activeWireKey: String? = {
            guard let target = OrbitComposerDomainStore.wireTarget(forLocalDraftKey: composer.activeDraftKey) else {
                return nil
            }
            return "\(target.hostId)::\(target.scopeKey)"
        }()
        while locallyEditedComposerWireScopeOrder.count > Self.maxLocallyEditedComposerWireScopes {
            let evictIndex = locallyEditedComposerWireScopeOrder.firstIndex(where: { $0 != activeWireKey }) ?? 0
            let evicted = locallyEditedComposerWireScopeOrder.remove(at: evictIndex)
            locallyEditedComposerWireScopes.remove(evicted)
        }
    }

    public func unmarkComposerWireScopeLocallyEdited(_ wireKey: String) {
        guard !wireKey.isEmpty else { return }
        locallyEditedComposerWireScopes.remove(wireKey)
        if let idx = locallyEditedComposerWireScopeOrder.firstIndex(of: wireKey) {
            locallyEditedComposerWireScopeOrder.remove(at: idx)
        }
    }

    /// Cancels any queued outbound draft sync task for `wireKey` and bumps its generation so a
    /// stale pre-clear debounce frame can never re-publish old text after an authoritative clear.
    func cancelOutboundComposerDraftSync(forWireKey wireKey: String) {
        guard !wireKey.isEmpty else { return }
        composerDraftSyncGenerationByWireKey[wireKey] = (composerDraftSyncGenerationByWireKey[wireKey] ?? 0) &+ 1
        composerDraftSyncPendingImmediateByWireKey.removeValue(forKey: wireKey)
        composerDraftSyncTaskByWireKey.removeValue(forKey: wireKey)?.cancel()
    }

    /// Publishes an explicit `(draftKey, text)` update to `orbit-daemon` for live peer sync.
    /// Serialized and coalesced per `(hostId, scopeKey)` (80ms trailing debounce on normal typing,
    /// immediate on clear/submit/config) off `.userInteractive` to guarantee FIFO ordering and zero
    /// lane starvation.
    public func publishLiveComposerDraft(
        forDraftKey draftKey: String,
        text: String,
        immediate: Bool
    ) {
        guard !isApplyingRemoteComposerDraft,
              let core = session?.core,
              let target = OrbitComposerDomainStore.wireTarget(forLocalDraftKey: draftKey) else {
            return
        }
        let wireKey = "\(target.hostId)::\(target.scopeKey)"
        if !text.isEmpty {
            markComposerWireScopeLocallyEdited(wireKey)
        } else {
            unmarkComposerWireScopeLocallyEdited(wireKey)
        }
        let config: FfiComposerDraftConfig? = target.isNewSession ? currentLiveComposerDraftConfig() : nil
        let hadPendingImmediate = composerDraftSyncPendingImmediateByWireKey[wireKey] ?? false
        let shouldFlushNow = immediate || text.isEmpty || hadPendingImmediate
        composerDraftSyncPendingImmediateByWireKey[wireKey] = shouldFlushNow

        composerDraftSyncGenerationByWireKey[wireKey] = (composerDraftSyncGenerationByWireKey[wireKey] ?? 0) &+ 1
        let gen = composerDraftSyncGenerationByWireKey[wireKey] ?? 1
        let previousTask = composerDraftSyncTaskByWireKey[wireKey]
        previousTask?.cancel()

        composerDraftSyncTaskByWireKey[wireKey] = Task { @MainActor [weak self] in
            if !shouldFlushNow {
                do {
                    try await Task.sleep(nanoseconds: 80_000_000)
                } catch {
                    return
                }
            }
            if let previousTask {
                await previousTask.value
            }
            guard let self,
                  !Task.isCancelled,
                  self.session != nil,
                  self.composerDraftSyncGenerationByWireKey[wireKey] == gen else {
                return
            }
            self.composerDraftSyncPendingImmediateByWireKey[wireKey] = false
            await OrbitCoreExecutor.shared.run(lane: .utility) {
                core.syncComposerDraft(
                    hostId: target.hostId,
                    scopeKey: target.scopeKey,
                    text: text,
                    config: config,
                    immediate: shouldFlushNow
                )
            }
            guard self.session != nil else { return }
            if !text.isEmpty || (target.isNewSession && config != nil) {
                var known = self.remoteSyncedComposerScopesByHost[target.hostId] ?? Set<String>()
                known.insert(target.scopeKey)
                self.remoteSyncedComposerScopesByHost[target.hostId] = known
            } else {
                self.remoteSyncedComposerScopesByHost[target.hostId]?.remove(target.scopeKey)
            }
            if self.composerDraftSyncGenerationByWireKey[wireKey] == gen {
                self.composerDraftSyncTaskByWireKey.removeValue(forKey: wireKey)
                self.composerDraftSyncGenerationByWireKey.removeValue(forKey: wireKey)
                self.composerDraftSyncPendingImmediateByWireKey.removeValue(forKey: wireKey)
            }
        }
    }

    /// Updates `composer.deliveryMode` (`queue | steer`) and syncs it via `uiPreferences`.
    public func setComposerDeliveryMode(_ mode: OrbitComposerDeliveryMode) {
        guard composer.deliveryMode != mode else { return }
        composer.deliveryMode = mode
        let patch = FfiClientUiPreferencesPatch(activeTurnSendBehavior: mode.ffiSendBehavior)
        enqueueUiPreferencesWrite(patch: patch, refreshSidebarAfter: false)
    }

    /// Publishes updated new-session draft configuration (`provider`, `model`, `effort`, `fastMode`, `mode`)
    /// both over the live daemon draft channel (`"__draft__"`) AND to durable synced `uiPreferences`.
    func syncDraftConfigToPeersAndPreferences(
        providerChanged: Bool = false,
        modelChanged: Bool = false,
        effortChanged: Bool = false,
        fastModeChanged: Bool = false,
        modeChanged: Bool = false
    ) {
        guard !isApplyingRemoteComposerDraft, session?.core != nil else { return }

        if let hostId = activeComposerHostId, !hostId.isEmpty {
            let draftKey = OrbitComposerDomainStore.draftKey(hostId: hostId, agentId: nil)
            let draftText = composer.cachedDraftText(forKey: draftKey)
            publishLiveComposerDraft(forDraftKey: draftKey, text: draftText, immediate: true)
        }

        let providerKey = Self.wireProviderKey(draftProvider)
        var patchObj: [String: Any] = [:]
        if providerChanged {
            patchObj["default_provider"] = providerKey
            lastHydratedUiDefaultProvider = providerKey
        }
        if modelChanged {
            let value: Any = draftModel ?? NSNull()
            patchObj["default_model_by_provider"] = [providerKey: value]
            if let draftModel, !draftModel.isEmpty {
                lastHydratedUiModelByProvider[providerKey] = draftModel
            } else {
                lastHydratedUiModelByProvider.removeValue(forKey: providerKey)
            }
        }
        if effortChanged {
            if let effort = draftEffort {
                let wire = Self.wireEffortKey(effort)
                patchObj["default_effort_by_provider"] = [providerKey: wire]
                lastHydratedUiEffortByProvider[providerKey] = wire
            } else {
                patchObj["default_effort_by_provider"] = [providerKey: NSNull()]
                lastHydratedUiEffortByProvider.removeValue(forKey: providerKey)
            }
        }
        if fastModeChanged {
            patchObj["default_fast_mode_by_provider"] = [providerKey: draftFastMode]
            lastHydratedUiFastModeByProvider[providerKey] = draftFastMode
        }
        if modeChanged, draftMode != .plan {
            let wireMode = Self.wireSessionModeKey(draftMode)
            patchObj["default_session_mode"] = wireMode
            lastHydratedUiDefaultSessionMode = wireMode
        }
        guard !patchObj.isEmpty else { return }
        enqueueUiPreferencesJsonPatch(patchObj, refreshSidebarAfter: false)
    }

    // MARK: - Inbound Remote Draft & Snapshot Reconciliation

    /// Processes coalesced `batch.composerDrafts` invalidations emitted by `OrbitCoreEventBridge`.
    func handleComposerDraftInvalidations(
        _ drafts: [OrbitCoreInvalidationBatch.DraftKey: UInt64],
        core: OrbitMobileCore
    ) async {
        guard !drafts.isEmpty else { return }

        var snapshotHosts = Set<String>()
        var singleKeys: [OrbitCoreInvalidationBatch.DraftKey] = []
        for key in drafts.keys {
            let cleanHost = key.hostId.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanScope = key.scopeKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanHost.isEmpty, !cleanScope.isEmpty else { continue }
            if cleanScope == "*" {
                snapshotHosts.insert(cleanHost)
            } else {
                singleKeys.append(OrbitCoreInvalidationBatch.DraftKey(hostId: cleanHost, scopeKey: cleanScope))
            }
        }

        for hostId in snapshotHosts {
            await reconcileSyncedComposerDrafts(forHostId: hostId, core: core, clearUntaggedLocal: true)
        }

        for key in singleKeys where !snapshotHosts.contains(key.hostId) {
            await pullAndApplySingleSyncedComposerDraft(
                hostId: key.hostId,
                scopeKey: key.scopeKey,
                core: core,
                isAuthoritativeRemoteEvent: true
            )
        }
    }

    /// Reconciles live synced drafts for any host that newly transitioned to online with draft-sync support.
    func reconcileOnlineDraftSyncHosts(core: OrbitMobileCore) async {
        var currentOnline = Set<String>()
        for host in fleet.hosts where isHostOnlineWithDraftSync(host) {
            currentOnline.insert(host.hostId)
        }
        let newlyOnline = currentOnline.subtracting(onlineDraftSyncHostIds)
        onlineDraftSyncHostIds = currentOnline
        for hostId in newlyOnline {
            await reconcileSyncedComposerDrafts(forHostId: hostId, core: core, clearUntaggedLocal: false)
        }
    }

    /// Pulls `listSyncedComposerDrafts(hostId:)` and applies/clears scopes matching iOS & Tauri rules.
    func reconcileSyncedComposerDrafts(
        forHostId hostId: String,
        core: OrbitMobileCore,
        clearUntaggedLocal: Bool
    ) async {
        let cleanHost = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty else { return }
        remoteDraftSequence &+= 1
        let seq = remoteDraftSequence
        remoteDraftSnapshotSeqByHost[cleanHost] = seq

        let drafts: [FfiComposerDraftState] = await OrbitCoreExecutor.shared.run(lane: .utility) {
            core.listSyncedComposerDrafts(hostId: cleanHost)
        }
        guard session != nil, remoteDraftSnapshotSeqByHost[cleanHost] == seq else { return }
        applyRemoteComposerDraftSnapshot(
            hostId: cleanHost,
            drafts: drafts,
            clearUntaggedLocal: clearUntaggedLocal,
            core: core
        )
    }

    /// Pulls a single scope's live synced draft on `composerDraftChanged` invalidation or session focus.
    /// Captures local edit state BEFORE the async `.utility` FFI hop and aborts applying stale `nil`/remote
    /// snapshots whenever the scope has unsynced local edits or the user typed while the pull was in flight.
    func pullAndApplySingleSyncedComposerDraft(
        hostId: String,
        scopeKey: String,
        core: OrbitMobileCore,
        isAuthoritativeRemoteEvent: Bool = false
    ) async {
        let cleanHost = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanScope = scopeKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty, !cleanScope.isEmpty else { return }
        let wireKey = "\(cleanHost)::\(cleanScope)"
        let localKey = OrbitComposerDomainStore.localDraftKey(hostId: cleanHost, wireScope: cleanScope)
        guard !localKey.isEmpty else { return }

        // On non-event session-focus pulls, never clobber a scope already edited locally in this session
        // or currently awaiting an outbound 80ms debounce flush.
        if !isAuthoritativeRemoteEvent,
           (locallyEditedComposerWireScopes.contains(wireKey) || composerDraftSyncTaskByWireKey[wireKey] != nil) {
            return
        }

        let wasLocallyEditedBeforePull = locallyEditedComposerWireScopes.contains(wireKey)
        let localTextBeforePull = composer.cachedDraftText(forKey: localKey)
        let localRecordBeforePull = composer.cachedDraftRecord(forKey: localKey)
        let richAttachmentsBeforePull = composerParity.richAttachmentsByDraftKey[localKey]
        let legacyAttachmentsBeforePull = attachmentsByDraftKey[localKey]
        let syncGenBeforePull = composerDraftSyncGenerationByWireKey[wireKey] ?? 0
        let hadOutboundTaskBeforePull = composerDraftSyncTaskByWireKey[wireKey] != nil

        remoteDraftSequence &+= 1
        let seq = remoteDraftSequence
        remoteDraftScopeSeqByKey[wireKey] = seq
        if remoteDraftScopeSeqByKey.count > 256 {
            let cutoff = seq > 128 ? (seq - 128) : 0
            remoteDraftScopeSeqByKey = remoteDraftScopeSeqByKey.filter { $0.value >= cutoff }
        }

        let fetched: FfiComposerDraftState? = await OrbitCoreExecutor.shared.run(lane: .utility) {
            core.syncedComposerDraft(hostId: cleanHost, scopeKey: cleanScope)
        }
        guard session != nil,
              (remoteDraftScopeSeqByKey[wireKey] ?? 0) <= seq,
              (remoteDraftSnapshotSeqByHost[cleanHost] ?? 0) <= seq else {
            return
        }

        reconcilePulledRemoteComposerDraft(
            hostId: cleanHost,
            scopeKey: cleanScope,
            localKey: localKey,
            wireKey: wireKey,
            fetched: fetched,
            isAuthoritativeRemoteEvent: isAuthoritativeRemoteEvent,
            wasLocallyEditedBeforePull: wasLocallyEditedBeforePull,
            localTextBeforePull: localTextBeforePull,
            localRecordBeforePull: localRecordBeforePull,
            richAttachmentsBeforePull: richAttachmentsBeforePull,
            legacyAttachmentsBeforePull: legacyAttachmentsBeforePull,
            syncGenBeforePull: syncGenBeforePull,
            hadOutboundTaskBeforePull: hadOutboundTaskBeforePull,
            core: core
        )
    }

    /// Reconciles a pulled remote draft against pre-pull local snapshots.
    /// Authoritative remote clears cancel pre-existing outbound debounce tasks (as long as the
    /// user did not type *during* the async pull) so peer Send never leaves stale text stuck or
    /// lets a queued debounce frame resurrect it back to the daemon.
    private static func isSameDraftContent(
        _ lhs: OrbitComposerDraftRecord?,
        _ rhs: OrbitComposerDraftRecord?
    ) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            return true
        case let (a?, b?):
            return a.text == b.text
                && a.deliveryMode == b.deliveryMode
                && a.slashDirectiveRaw == b.slashDirectiveRaw
                && a.inlineMentionsJson == b.inlineMentionsJson
                && a.pastedAttachmentsJson == b.pastedAttachmentsJson
                && a.diffQuotesJson == b.diffQuotesJson
                && a.attachmentsJson == b.attachmentsJson
                && a.sideQuestionDraft == b.sideQuestionDraft
        default:
            return false
        }
    }

    func reconcilePulledRemoteComposerDraft(
        hostId cleanHost: String,
        scopeKey cleanScope: String,
        localKey: String,
        wireKey: String,
        fetched: FfiComposerDraftState?,
        isAuthoritativeRemoteEvent: Bool,
        wasLocallyEditedBeforePull: Bool,
        localTextBeforePull: String,
        localRecordBeforePull: OrbitComposerDraftRecord?,
        richAttachmentsBeforePull: [OrbitMacRichAttachment]?,
        legacyAttachmentsBeforePull: [OrbitMacComposerAttachment]?,
        syncGenBeforePull: UInt64,
        hadOutboundTaskBeforePull: Bool,
        core: OrbitMobileCore? = nil
    ) {
        let editedDuringAsyncPull = (!wasLocallyEditedBeforePull && locallyEditedComposerWireScopes.contains(wireKey))
            || composer.cachedDraftText(forKey: localKey) != localTextBeforePull
            || !Self.isSameDraftContent(composer.cachedDraftRecord(forKey: localKey), localRecordBeforePull)
            || composerParity.richAttachmentsByDraftKey[localKey] != richAttachmentsBeforePull
            || attachmentsByDraftKey[localKey] != legacyAttachmentsBeforePull
            || (composerDraftSyncGenerationByWireKey[wireKey] ?? 0) != syncGenBeforePull
        if editedDuringAsyncPull {
            return
        }

        let hasPendingOutbound = composerDraftSyncTaskByWireKey[wireKey] != nil || hadOutboundTaskBeforePull
        let isRemoteClearPayload: Bool = {
            guard let fetched else { return true }
            return fetched.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }()

        if isAuthoritativeRemoteEvent && isRemoteClearPayload {
            if hasPendingOutbound {
                cancelOutboundComposerDraftSync(forWireKey: wireKey)
            }
            if fetched?.config != nil {
                var known = remoteSyncedComposerScopesByHost[cleanHost] ?? Set<String>()
                known.insert(cleanScope)
                remoteSyncedComposerScopesByHost[cleanHost] = known
            } else {
                remoteSyncedComposerScopesByHost[cleanHost]?.remove(cleanScope)
            }
            applyRemoteSyncedComposerDraft(hostId: cleanHost, scopeKey: cleanScope, draft: fetched, core: core)
            return
        }

        if hasPendingOutbound {
            return
        }

        if !isAuthoritativeRemoteEvent && locallyEditedComposerWireScopes.contains(wireKey) {
            return
        }

        if let fetched {
            var known = remoteSyncedComposerScopesByHost[cleanHost] ?? Set<String>()
            known.insert(cleanScope)
            remoteSyncedComposerScopesByHost[cleanHost] = known
            applyRemoteSyncedComposerDraft(hostId: cleanHost, scopeKey: cleanScope, draft: fetched, core: core)
        } else {
            let wasKnownRemote = (remoteSyncedComposerScopesByHost[cleanHost]?.contains(cleanScope) == true)
                || composer.isDraftFromRemote(forKey: localKey)
            if !isAuthoritativeRemoteEvent && !wasKnownRemote {
                // Daemon's ephemeral draft table has no entry; preserve any local SQLite draft.
                return
            }
            if locallyEditedComposerWireScopes.contains(wireKey) && !wasKnownRemote {
                return
            }
            remoteSyncedComposerScopesByHost[cleanHost]?.remove(cleanScope)
            applyRemoteSyncedComposerDraft(hostId: cleanHost, scopeKey: cleanScope, draft: nil, core: core)
        }
    }

    /// Pure deterministic snapshot applicator (also directly callable in unit tests).
    public func applyRemoteComposerDraftSnapshot(
        hostId: String,
        drafts: [FfiComposerDraftState],
        clearUntaggedLocal: Bool,
        core: OrbitMobileCore? = nil
    ) {
        let cleanHost = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty else { return }

        var liveScopes = Set<String>()
        for draft in drafts {
            let scope = draft.scopeKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !scope.isEmpty else { continue }
            liveScopes.insert(scope)
            applyRemoteSyncedComposerDraft(hostId: cleanHost, scopeKey: scope, draft: draft, core: core)
        }

        let prevScopes = remoteSyncedComposerScopesByHost[cleanHost] ?? Set<String>()
        let hostOnlineWithSync = isHostOnlineWithDraftSync(hostId: cleanHost)

        for vanished in prevScopes where !liveScopes.contains(vanished) {
            applyRemoteSyncedComposerDraft(hostId: cleanHost, scopeKey: vanished, draft: nil, core: core)
        }

        for localKey in composer.cachedDraftKeys(forHostId: cleanHost) {
            guard let target = OrbitComposerDomainStore.wireTarget(forLocalDraftKey: localKey),
                  !liveScopes.contains(target.scopeKey) else {
                continue
            }
            let wireKey = "\(cleanHost)::\(target.scopeKey)"
            let wasInSnapshot = prevScopes.contains(target.scopeKey)
            let isFromRemote = composer.isDraftFromRemote(forKey: localKey)
            let wasEditedLocally = locallyEditedComposerWireScopes.contains(wireKey)
            let shouldClear = clearUntaggedLocal
                ? (!wasEditedLocally || isFromRemote || wasInSnapshot)
                : OrbitComposerDraftSyncLogic.shouldClearMissingRemoteDraft(
                    isHostOnlineWithDraftSync: hostOnlineWithSync,
                    isDraftFromRemote: isFromRemote,
                    wasPreviouslyInRemoteSnapshot: wasInSnapshot,
                    wasLocallyEditedInSession: wasEditedLocally
                )
            if shouldClear {
                applyRemoteSyncedComposerDraft(hostId: cleanHost, scopeKey: target.scopeKey, draft: nil, core: core)
            }
        }

        remoteSyncedComposerScopesByHost[cleanHost] = liveScopes
    }

    /// Applies a single authoritative remote composer draft state (or clear when `draft == nil`)
    /// for `(hostId, scopeKey)` without triggering outbound echoes.
    public func applyRemoteSyncedComposerDraft(
        hostId: String,
        scopeKey: String,
        draft: FfiComposerDraftState?,
        core: OrbitMobileCore? = nil
    ) {
        let cleanHost = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanScope = scopeKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty, !cleanScope.isEmpty else { return }

        let localKey = OrbitComposerDomainStore.localDraftKey(hostId: cleanHost, wireScope: cleanScope)
        guard !localKey.isEmpty else { return }

        let wireKey = "\(cleanHost)::\(cleanScope)"
        unmarkComposerWireScopeLocallyEdited(wireKey)

        let prevApplying = isApplyingRemoteComposerDraft
        isApplyingRemoteComposerDraft = true
        defer { isApplyingRemoteComposerDraft = prevApplying }

        let nextText = draft?.text ?? ""
        let isRemoteClear = draft == nil || nextText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if isRemoteClear {
            if draft?.config == nil {
                remoteSyncedComposerScopesByHost[cleanHost]?.remove(cleanScope)
            } else {
                var known = remoteSyncedComposerScopesByHost[cleanHost] ?? Set<String>()
                known.insert(cleanScope)
                remoteSyncedComposerScopesByHost[cleanHost] = known
            }
            composerParity.draftEpochByKey[localKey] = (composerParity.draftEpochByKey[localKey] ?? 0) &+ 1
            composerParity.dirtyRichAttachmentDraftKeys.remove(localKey)
            if let removedRich = composerParity.richAttachmentsByDraftKey.removeValue(forKey: localKey) {
                for item in removedRich {
                    composerParity.failedUploadSourceURLById.removeValue(forKey: item.id)
                }
            }
            attachmentsByDraftKey.removeValue(forKey: localKey)
            composer.clearDraft(forKey: localKey, core: core)
            if localKey == composer.activeDraftKey {
                composerParity.activeSlashDirective = nil
                composer.slashDirectiveRaw = nil
                composer.inlineMentionsJson = "[]"
            }
        } else {
            let isActive = (localKey == composer.activeDraftKey)
            let previousText = isActive ? composer.text : composer.cachedDraftText(forKey: localKey)
            let textChanged = previousText != nextText
            var sanitizedMentionsJson: String? = nil
            if textChanged {
                let existingMentionsJson = isActive
                    ? composer.inlineMentionsJson
                    : composer.cachedDraftRecord(forKey: localKey)?.inlineMentionsJson
                let existingMentions = OrbitComposerInlineMentionRecord.decodeArray(from: existingMentionsJson)
                let survivingMentions = existingMentions.filter { !$0.token.isEmpty && nextText.contains($0.token) }
                sanitizedMentionsJson = OrbitComposerInlineMentionRecord.encodeArray(survivingMentions)
            }
            composer.applyRemoteDraft(
                forKey: localKey,
                text: nextText,
                isFromRemote: true,
                preserveDirective: !textChanged,
                sanitizedInlineMentionsJson: sanitizedMentionsJson,
                core: core
            )
            if textChanged && isActive {
                composerParity.activeSlashDirective = nil
            }
        }

        if cleanScope == OrbitComposerDomainStore.newSessionWireScope,
           let cfg = draft?.config,
           (activeComposerHostId == nil || activeComposerHostId == cleanHost) {
            applyRemoteDraftConfig(cfg)
        }
    }

    /// Applies synced `FfiComposerDraftConfig` from another device onto new-session draft state.
    public func applyRemoteDraftConfig(_ cfg: FfiComposerDraftConfig) {
        let prevApplying = isApplyingRemoteComposerDraft
        isApplyingRemoteComposerDraft = true
        defer { isApplyingRemoteComposerDraft = prevApplying }

        if let provider = cfg.provider {
            draftProvider = provider
        }
        draftAcpAgentId = cfg.acpAgentId
        let effectiveProvider = draftProvider

        if let model = cfg.model?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty {
            draftModel = model
            draftModelsByProvider[effectiveProvider] = model
        } else {
            draftModel = nil
            draftModelsByProvider.removeValue(forKey: effectiveProvider)
        }

        if let effort = cfg.effort {
            draftEffort = effort
            draftEffortsByProvider[effectiveProvider] = effort
        } else {
            draftEffort = nil
            draftEffortsByProvider.removeValue(forKey: effectiveProvider)
        }

        if let fast = cfg.fastMode {
            draftFastMode = fast
            draftFastModeByProvider[effectiveProvider] = fast
        }

        if let mode = cfg.mode {
            draftMode = mode
        }
        hasHydratedLiveDraftConfig = true
    }

    /// Hydrates cross-device Composer defaults from `FfiClientUiPreferences` (`activeTurnSendBehavior`,
    /// `defaultProvider`, per-provider model/effort/fastMode, `defaultSessionMode`).
    public func applyComposerUiPreferences(_ prefs: FfiClientUiPreferences) {
        let prevApplying = isApplyingRemoteComposerDraft
        isApplyingRemoteComposerDraft = true
        defer { isApplyingRemoteComposerDraft = prevApplying }

        composer.applyRemoteDeliveryMode(OrbitComposerDeliveryMode.fromFfi(prefs.activeTurnSendBehavior))

        // Rebuild per-provider default maps cleanly so clearing a model/effort back to `"default"`
        // on another device removes stale entries here instead of retaining orphaned values.
        var nextModels: [FfiProviderKind: String] = [:]
        for (rawProvider, rawModel) in prefs.defaultModelByProvider {
            if let provider = Self.parseProviderKind(rawProvider) {
                let clean = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty {
                    nextModels[provider] = clean
                }
            }
        }
        var nextEfforts: [FfiProviderKind: FfiReasoningEffort] = [:]
        for (rawProvider, rawEffort) in prefs.defaultEffortByProvider {
            if let provider = Self.parseProviderKind(rawProvider),
               let effort = Self.parseReasoningEffort(rawEffort) {
                nextEfforts[provider] = effort
            }
        }
        var nextFast: [FfiProviderKind: Bool] = [:]
        for (rawProvider, enabled) in prefs.defaultFastModeByProvider {
            if let provider = Self.parseProviderKind(rawProvider) {
                nextFast[provider] = enabled
            }
        }

        let modeChangedRemotely = lastHydratedUiDefaultSessionMode != prefs.defaultSessionMode
        let providerChangedRemotely = lastHydratedUiDefaultProvider != prefs.defaultProvider
        let modelsChangedRemotely = lastHydratedUiModelByProvider != prefs.defaultModelByProvider
        let effortsChangedRemotely = lastHydratedUiEffortByProvider != prefs.defaultEffortByProvider
        let fastChangedRemotely = lastHydratedUiFastModeByProvider != prefs.defaultFastModeByProvider

        draftModelsByProvider = nextModels
        draftEffortsByProvider = nextEfforts
        draftFastModeByProvider = nextFast

        lastHydratedUiDefaultSessionMode = prefs.defaultSessionMode
        lastHydratedUiDefaultProvider = prefs.defaultProvider
        lastHydratedUiModelByProvider = prefs.defaultModelByProvider
        lastHydratedUiEffortByProvider = prefs.defaultEffortByProvider
        lastHydratedUiFastModeByProvider = prefs.defaultFastModeByProvider

        // Always converge explicit remote `defaultSessionMode` updates (e.g. Tauri Settings or
        // Cloud Sync pull) so Settings → Default Permission Mode stays strictly in sync.
        if (!hasHydratedLiveDraftConfig || modeChangedRemotely),
           let parsedMode = Self.parseSessionMode(prefs.defaultSessionMode) {
            draftMode = parsedMode
        }

        // Converge provider/model/effort/fast defaults on initial hydration OR whenever another
        // device explicitly updates those synced defaults (without letting unrelated UI pref
        // changes like collapsing a sidebar project clobber an active live `"__draft__"` config).
        if !hasHydratedLiveDraftConfig || providerChangedRemotely {
            if let rawProvider = prefs.defaultProvider,
               let parsedProvider = Self.parseProviderKind(rawProvider) {
                draftProvider = parsedProvider
            }
        }
        if !hasHydratedLiveDraftConfig || providerChangedRemotely || modelsChangedRemotely {
            draftModel = draftModelsByProvider[draftProvider]
        }
        if !hasHydratedLiveDraftConfig || providerChangedRemotely || effortsChangedRemotely {
            draftEffort = draftEffortsByProvider[draftProvider]
        }
        if !hasHydratedLiveDraftConfig || providerChangedRemotely || fastChangedRemotely {
            draftFastMode = draftFastModeByProvider[draftProvider] ?? false
        }
    }

    private func isHostOnlineWithDraftSync(hostId: String) -> Bool {
        guard let host = fleet.hostDetailsById[hostId]?.host ?? fleet.hosts.first(where: { $0.hostId == hostId }) else {
            return false
        }
        return isHostOnlineWithDraftSync(host)
    }

    private func isHostOnlineWithDraftSync(_ host: FfiHostCard) -> Bool {
        host.composerDraftSyncSupported
            && (host.connectionState == .onlineDirect || host.connectionState == .onlineRelay)
    }

    // MARK: - Canonical Wire Enum Coders (Matching `orbit-protocol` serde `snake_case`)

    public static func wireProviderKey(_ provider: FfiProviderKind) -> String {
        switch provider {
        case .claudeCode: return "claude_code"
        case .codex: return "codex"
        case .antigravity: return "antigravity"
        case .openCode: return "opencode"
        case .geminiCli: return "gemini_cli"
        case .cursorAgent: return "cursor_agent"
        case .copilot: return "copilot"
        case .goose: return "goose"
        case .pi: return "pi"
        case .kimi: return "kimi"
        case .cline: return "cline"
        case .mistralVibe: return "mistral_vibe"
        case .augment: return "augment"
        case .dsh: return "dsh"
        case .acp: return "acp"
        }
    }

    public static func parseProviderKind(_ raw: String) -> FfiProviderKind? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "claude_code", "claude": return .claudeCode
        case "codex", "openai": return .codex
        case "antigravity", "agy": return .antigravity
        case "open_code", "opencode": return .openCode
        case "gemini_cli", "gemini": return .geminiCli
        case "cursor_agent", "cursor": return .cursorAgent
        case "copilot", "github_copilot": return .copilot
        case "goose": return .goose
        case "pi": return .pi
        case "kimi": return .kimi
        case "cline": return .cline
        case "mistral_vibe", "mistral": return .mistralVibe
        case "augment": return .augment
        case "dsh", "deepseek", "deepseek-harness", "deepseek_harness": return .dsh
        case "acp": return .acp
        default: return nil
        }
    }

    public static func wireEffortKey(_ effort: FfiReasoningEffort) -> String {
        switch effort {
        case .off: return "off"
        case .low: return "low"
        case .medium: return "medium"
        case .high: return "high"
        case .xhigh: return "xhigh"
        case .max: return "max"
        case .ultra: return "ultra"
        }
    }

    public static func parseReasoningEffort(_ raw: String) -> FfiReasoningEffort? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "off", "none": return .off
        case "low": return .low
        case "medium": return .medium
        case "high": return .high
        case "xhigh": return .xhigh
        case "max": return .max
        case "ultra": return .ultra
        default: return nil
        }
    }

    public static func wireSessionModeKey(_ mode: FfiSessionMode) -> String {
        switch mode {
        case .default: return "default"
        case .auto: return "auto"
        case .plan: return "plan"
        case .acceptEdits: return "accept_edits"
        case .fullAccess: return "full_access"
        case let .custom(name): return name
        }
    }

    public static func parseSessionMode(_ raw: String) -> FfiSessionMode? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        switch trimmed.lowercased() {
        case "default": return .default
        case "auto": return .auto
        case "plan": return .plan
        case "accept_edits", "acceptedits": return .acceptEdits
        case "full_access", "fullaccess": return .fullAccess
        default: return .custom(name: trimmed)
        }
    }
}
