import Foundation

// MARK: - Core Event Handling, Live Remote Draft Sync & Coalesced Refresh Pipelines

extension OrbitIosStore {

    func handleCoreEvent(_ event: FfiCoreEvent) {
        if isAppInBackground {
            needsForegroundResync = true
            switch event {
            case .fleetChanged:
                break
            case let .hostChanged(_, hostId):
                backgroundChangedHostIds.insert(hostId)
                if let key = openProviderTimelineByHost[hostId] {
                    dirtyProviderTimelines.insert(key)
                }
            case let .timelineChanged(_, hostId, agentId):
                stageState.signalOlderHistory(hostId: hostId, agentId: agentId)
                backgroundChangedHostIds.insert(hostId)
            case let .gitChanged(_, hostId, _):
                if hostId == selectedHostId {
                    isGitReviewStale = true
                    isWorkspaceFilesStale = true
                }
            case .terminalChanged:
                break
            case let .composerDraftChanged(_, hostId, _):
                backgroundChangedHostIds.insert(hostId)
            case .uiPreferencesChanged:
                needsForegroundUiPrefsResync = true
            }
            return
        }

        switch event {
        case .fleetChanged:
            scheduleCoalescedFleetHostReload(
                fleet: true,
                hostId: selectedHostId,
                cloudSync: true
            )

        case let .hostChanged(_, hostId):
            if let key = openProviderTimelineByHost[hostId] {
                if providerTimelineTasks[key] != nil {
                    dirtyProviderTimelines.insert(key)
                } else {
                    scheduleProviderSubagentEventsRefresh(
                        parentAgentId: key.parentAgentId, subagentId: key.subagentId, hostId: hostId
                    )
                }
            }
            scheduleCoalescedFleetHostReload(
                fleet: true,
                hostId: hostId,
                cloudSync: false
            )
            hostChangedSubject.send(hostId)

        case let .timelineChanged(_, hostId, agentId):
            stageState.signalOlderHistory(hostId: hostId, agentId: agentId)
            if hostId == selectedHostId, agentId == selectedAgentId, !stageState.isLoadingOlderTurns {
                scheduleCoalescedStageReload(hostId: hostId, agentId: agentId)
            }
            timelineChangedSubject.send((hostId: hostId, agentId: agentId))

        case let .gitChanged(_, hostId, _):
            if hostId == selectedHostId {
                scheduleCoalescedGitAndFilesRefresh(hostId: hostId)
            }

        case let .terminalChanged(_, hostId, slot):
            let hostDetail = selectedHostDetail
            if hostId == selectedHostId, activeSheet?.isPty == true,
               slot == hostDetail?.activeTerminalSlot || hostDetail == nil {
                scheduleCoalescedTerminalRefresh(hostId: hostId)
            }

        case let .composerDraftChanged(_, hostId, scopeKey):
            handleRemoteComposerDraftChanged(hostId: hostId, scopeKey: scopeKey)

        case .uiPreferencesChanged:
            hydrateUiPreferencesFromCore()
        }
    }

    func currentLiveComposerDraftConfig() -> FfiComposerDraftConfig {
        FfiComposerDraftConfig(
            provider: selectedProvider,
            acpAgentId: nil,
            model: selectedModel,
            effort: selectedEffort,
            fastMode: fastModeEnabled,
            mode: selectedMode
        )
    }

    func publishLiveComposerDraft(immediate: Bool) {
        guard !isApplyingRemoteComposerDraft, let hid = selectedHostId, let core else { return }
        let isDraft = isDraftNewSession || (selectedAgentId?.isEmpty ?? true)
        let wireScope = isDraft ? "__draft__" : (selectedAgentId ?? "__draft__")
        let textSnapshot = composerText
        let cfg: FfiComposerDraftConfig? = isDraft ? currentLiveComposerDraftConfig() : nil
        coreWriteQueue.async {
            core.syncComposerDraft(
                hostId: hid,
                scopeKey: wireScope,
                text: textSnapshot,
                config: cfg,
                immediate: immediate
            )
        }
    }

    func defaultDraftCwd(forHostId hostId: String) -> String {
        if selectedHostId == hostId, !activeCwd.isEmpty, activeCwd != "~" {
            return OrbitPathLogic.normalizePath(activeCwd)
        }
        if let firstPinned = projects.first(where: { $0.hostId == hostId })?.directories.first,
           !firstPinned.isEmpty {
            return OrbitPathLogic.normalizePath(firstPinned)
        }
        if let firstWs = detail(forHostId: hostId)?.workspaces.first?.cwd,
           !firstWs.isEmpty {
            return OrbitPathLogic.normalizePath(firstWs)
        }
        if let firstRepo = detail(forHostId: hostId)?.discoveredProjects.first?.path,
           !firstRepo.isEmpty {
            return OrbitPathLogic.normalizePath(firstRepo)
        }
        if selectedHostId == hostId, !activeCwd.isEmpty {
            return OrbitPathLogic.normalizePath(activeCwd)
        }
        return "~"
    }

    /// Persists the active composer draft strictly to local disk (`composer_drafts.json`)
    /// without publishing a live sync frame to the daemon.
    public func persistComposerDraftLocallyNow() {
        saveCurrentComposerDraft()
        flushPersistedComposerDraftsNow()
    }

    func currentLiveComposerWireKey() -> String? {
        guard let hid = selectedHostId?.trimmingCharacters(in: .whitespacesAndNewlines), !hid.isEmpty else {
            return nil
        }
        let isDraft = isDraftNewSession || (selectedAgentId?.isEmpty ?? true)
        let wireScope = isDraft ? "__draft__" : (selectedAgentId ?? "__draft__")
        return "\(hid)::\(wireScope)"
    }

    func isHostOnlineWithDraftSync(_ hostId: String) -> Bool {
        let cleanHost = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty else { return false }
        let card = hostDetailsByHostId[cleanHost]?.host ?? hosts.first(where: { $0.hostId == cleanHost })
        guard let card, card.composerDraftSyncSupported else { return false }
        return card.connectionState == .onlineDirect || card.connectionState == .onlineRelay
    }

    func trackHostDraftSyncConnectivity(hostId: String, card: FfiHostCard) {
        let isOnlineWithSync = card.composerDraftSyncSupported
            && (card.connectionState == .onlineDirect || card.connectionState == .onlineRelay)
        if isOnlineWithSync {
            let inserted = onlineDraftSyncHostIds.insert(hostId).inserted
            if inserted {
                reconcileRemoteSyncedComposerDrafts(forHostId: hostId)
            }
        } else {
            onlineDraftSyncHostIds.remove(hostId)
        }
    }

    func localDraftIsFromRemote(hostId: String, wireScope: String) -> Bool {
        let isDraft = wireScope == "__draft__"
        let activeMatches = selectedHostId == hostId && (
            (isDraft && isDraftNewSession) || (!isDraft && selectedAgentId == wireScope)
        )
        if activeMatches && composerState.isActiveDraftFromRemote {
            return true
        }
        if isDraft {
            let draftPrefix = "draft::\(hostId)::"
            let wsPrefix = "workspace::\(hostId)::"
            for (k, v) in composerDraftsByScope where k.hasPrefix(draftPrefix) || k.hasPrefix(wsPrefix) {
                if v.isFromRemote { return true }
            }
            return false
        }
        return composerDraftsByScope["agent::\(hostId)::\(wireScope)"]?.isFromRemote == true
    }

    func applyRemoteComposerDraftSnapshot(
        hostId cleanHost: String,
        drafts: [FfiComposerDraftState],
        clearUntaggedPersistedDrafts: Bool
    ) {
        var liveScopes = Set<String>()
        for draft in drafts {
            let s = draft.scopeKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if !s.isEmpty { liveScopes.insert(s) }
            applyRemoteSyncedComposerDraft(hostId: cleanHost, draft: draft)
        }
        let prevScopes = remoteSyncedComposerScopesByHost[cleanHost] ?? Set<String>()
        let hostOnlineWithSync = isHostOnlineWithDraftSync(cleanHost)

        func maybeClearScope(_ wireScope: String) {
            guard !wireScope.isEmpty, !wireScope.hasPrefix("opt_"), !liveScopes.contains(wireScope) else {
                return
            }
            let wireKey = "\(cleanHost)::\(wireScope)"
            let wasInSnapshot = prevScopes.contains(wireScope)
            let isFromRemote = localDraftIsFromRemote(hostId: cleanHost, wireScope: wireScope)
            let wasEditedLocally = locallyEditedComposerWireScopes.contains(wireKey)
            let shouldClear = clearUntaggedPersistedDrafts
                ? (!wasEditedLocally || isFromRemote || wasInSnapshot)
                : OrbitComposerDraftSyncLogic.shouldClearMissingRemoteDraft(
                    isHostOnlineWithDraftSync: hostOnlineWithSync,
                    isDraftFromRemote: isFromRemote,
                    wasPreviouslyInRemoteSnapshot: wasInSnapshot,
                    wasLocallyEditedInSession: wasEditedLocally
                )
            if shouldClear {
                applyRemoteClearedComposerDraft(hostId: cleanHost, scopeKey: wireScope)
            }
        }

        for vanished in prevScopes where !liveScopes.contains(vanished) {
            applyRemoteClearedComposerDraft(hostId: cleanHost, scopeKey: vanished)
        }
        let agentPrefix = "agent::\(cleanHost)::"
        let draftPrefix = "draft::\(cleanHost)::"
        let wsPrefix = "workspace::\(cleanHost)::"
        var checkedDraftScope = false
        for localKey in Array(composerDraftsByScope.keys) {
            if localKey.hasPrefix(agentPrefix) {
                let aid = String(localKey.dropFirst(agentPrefix.count))
                maybeClearScope(aid)
            } else if (localKey.hasPrefix(draftPrefix) || localKey.hasPrefix(wsPrefix)) && !checkedDraftScope {
                checkedDraftScope = true
                maybeClearScope("__draft__")
            }
        }
        if selectedHostId == cleanHost, !composerText.isEmpty {
            if isDraftNewSession {
                maybeClearScope("__draft__")
            } else if let aid = selectedAgentId, !aid.isEmpty {
                maybeClearScope(aid)
            }
        }
        remoteSyncedComposerScopesByHost[cleanHost] = liveScopes
        flushPersistedComposerDraftsNow()
    }

    func reconcileRemoteSyncedComposerDrafts(forHostId hostId: String) {
        guard let core else { return }
        let cleanHost = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty else { return }
        remoteDraftGlobalSequence &+= 1
        let seq = remoteDraftGlobalSequence
        remoteDraftLatestSnapshotSeqByHost[cleanHost] = seq
        coreReadQueue.async { [weak self] in
            let drafts = core.listSyncedComposerDrafts(hostId: cleanHost)
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      self.core === core,
                      self.remoteDraftLatestSnapshotSeqByHost[cleanHost] == seq,
                      self.isHostOnlineWithDraftSync(cleanHost) else {
                    return
                }
                self.applyRemoteComposerDraftSnapshot(
                    hostId: cleanHost,
                    drafts: drafts,
                    clearUntaggedPersistedDrafts: false
                )
            }
        }
    }

    func handleRemoteComposerDraftChanged(hostId: String, scopeKey: String) {
        guard let core else { return }
        let cleanHost = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanScope = scopeKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty, !cleanScope.isEmpty else { return }
        remoteDraftGlobalSequence &+= 1
        let seq = remoteDraftGlobalSequence
        if cleanScope == "*" {
            remoteDraftLatestSnapshotSeqByHost[cleanHost] = seq
            coreReadQueue.async { [weak self] in
                let drafts = core.listSyncedComposerDrafts(hostId: cleanHost)
                DispatchQueue.main.async { [weak self] in
                    guard let self,
                          self.core === core,
                          self.remoteDraftLatestSnapshotSeqByHost[cleanHost] == seq else {
                        return
                    }
                    self.applyRemoteComposerDraftSnapshot(
                        hostId: cleanHost,
                        drafts: drafts,
                        clearUntaggedPersistedDrafts: true
                    )
                }
            }
            return
        }
        let wireKey = "\(cleanHost)::\(cleanScope)"
        remoteDraftLatestSeqByScope[wireKey] = seq
        coreReadQueue.async { [weak self] in
            let single = core.syncedComposerDraft(hostId: cleanHost, scopeKey: cleanScope)
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      self.core === core,
                      (self.remoteDraftLatestSeqByScope[wireKey] ?? 0) <= seq,
                      (self.remoteDraftLatestSnapshotSeqByHost[cleanHost] ?? 0) <= seq else {
                    return
                }
                if let draft = single {
                    var known = self.remoteSyncedComposerScopesByHost[cleanHost] ?? Set<String>()
                    known.insert(cleanScope)
                    self.remoteSyncedComposerScopesByHost[cleanHost] = known
                    self.applyRemoteSyncedComposerDraft(hostId: cleanHost, draft: draft)
                    self.flushPersistedComposerDraftsNow()
                } else {
                    self.remoteSyncedComposerScopesByHost[cleanHost]?.remove(cleanScope)
                    self.applyRemoteClearedComposerDraft(hostId: cleanHost, scopeKey: cleanScope)
                }
            }
        }
    }

    func applyRemoteClearedComposerDraft(hostId: String, scopeKey: String) {
        let cleanHost = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        let wireScope = scopeKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty, !wireScope.isEmpty else { return }
        let isDraft = wireScope == "__draft__"
        let wireKey = "\(cleanHost)::\(wireScope)"
        locallyEditedComposerWireScopes.remove(wireKey)
        let activeMatches = selectedHostId == cleanHost && (
            (isDraft && isDraftNewSession) || (!isDraft && selectedAgentId == wireScope)
        )

        let prevApplying = isApplyingRemoteComposerDraft
        isApplyingRemoteComposerDraft = true
        defer { isApplyingRemoteComposerDraft = prevApplying }

        var didMutate = false
        // Use a plain nested function instead of a local `{ [weak self] ... }` closure:
        // Xcode 26.6's `-O` SIL stack-promotion pass miscompiles stack-promoted weak captures
        // in local non-escaping closures (emitting `swift_weakInit` immediately followed by
        // `swift_weakDestroy` and reusing the stack slot before calling the closure).
        func clearEntryText(_ key: String) {
            guard var existing = composerDraftsByScope[key] else { return }
            if !existing.text.isEmpty || existing.isFromRemote {
                existing.text = ""
                existing.isFromRemote = false
                didMutate = true
            }
            let stillHasAttachments = existing.slashDirective != nil
                || !existing.attachedContexts.isEmpty
                || !existing.quotedDiffSnippets.isEmpty
                || !existing.registeredInlineMentions.isEmpty
            if stillHasAttachments {
                composerDraftsByScope[key] = existing
            } else {
                composerDraftsByScope.removeValue(forKey: key)
                didMutate = true
            }
        }

        if activeMatches {
            composerState.isActiveDraftFromRemote = false
            if !composerText.isEmpty {
                composerText = ""
                didMutate = true
            }
            let activeKey = activeComposerScopeKey.isEmpty ? currentComposerScopeKey() : activeComposerScopeKey
            clearEntryText(activeKey)
        }
        var extraSqliteKeys: [String] = []
        if isDraft {
            let draftPrefix = "draft::\(cleanHost)::"
            let wsPrefix = "workspace::\(cleanHost)::"
            for key in Array(composerDraftsByScope.keys) where key.hasPrefix(draftPrefix) || key.hasPrefix(wsPrefix) {
                extraSqliteKeys.append(key)
                clearEntryText(key)
            }
            let defCwdKey = "draft::\(cleanHost)::\(OrbitPathLogic.normalizePath(defaultDraftCwd(forHostId: cleanHost)))"
            extraSqliteKeys.append(defCwdKey)
        } else {
            clearEntryText("agent::\(cleanHost)::\(wireScope)")
        }

        // Always delete the backing SQLite draft envelope — even for non-active scopes or
        // before `OmniComposerView.onAppear` binds `activeSqliteScopeKey` — so switching back
        // to the session can NEVER resurrect cleared text.
        composerState.clearSqliteDraftNow(
            store: self,
            hostId: cleanHost,
            agentId: isDraft ? nil : wireScope,
            explicitScopeKeys: extraSqliteKeys
        )

        if didMutate {
            flushPersistedComposerDraftsNow()
        }
    }

    func applyRemoteSyncedComposerDraft(hostId: String, draft: FfiComposerDraftState) {
        let cleanHost = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        let wireScope = draft.scopeKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty, !wireScope.isEmpty else { return }
        let isDraft = wireScope == "__draft__"
        let wireKey = "\(cleanHost)::\(wireScope)"
        locallyEditedComposerWireScopes.remove(wireKey)
        let activeMatches = selectedHostId == cleanHost && (
            (isDraft && isDraftNewSession) || (!isDraft && selectedAgentId == wireScope)
        )
        let targetLocalKey: String? = isDraft
            ? (activeMatches ? currentComposerScopeKey() : "draft::\(cleanHost)::\(defaultDraftCwd(forHostId: cleanHost))")
            : "agent::\(cleanHost)::\(wireScope)"

        let prevApplying = isApplyingRemoteComposerDraft
        isApplyingRemoteComposerDraft = true
        defer { isApplyingRemoteComposerDraft = prevApplying }

        if activeMatches {
            composerState.isActiveDraftFromRemote = !draft.text.isEmpty
            if composerText != draft.text {
                composerText = draft.text
            }
            if isDraft, let cfg = draft.config {
                if let prov = cfg.provider, selectedProvider != prov {
                    selectedProvider = prov
                }
                if selectedModel != cfg.model {
                    selectedModel = cfg.model
                }
                if selectedEffort != cfg.effort {
                    selectedEffort = cfg.effort
                }
                if let fm = cfg.fastMode, fastModeEnabled != fm {
                    fastModeEnabled = fm
                }
                if let m = cfg.mode, selectedMode != m {
                    selectedMode = m
                }
                hasUserCustomizedDraftModel = true
                draftSelectionsByHostProvider[draftModelKey(for: selectedProvider)] = (selectedModel, selectedEffort)
                scheduleRefreshResolvedModelSelection()
            }
            saveCurrentComposerDraft()
            if draft.text.isEmpty {
                // Also clear any sibling draft/workspace keys and SQLite envelope (e.g. `__draft__`
                // text cleared on new-session submit while daemon preserves `config`).
                var extraSqliteKeys: [String] = []
                if isDraft {
                    let draftPrefix = "draft::\(cleanHost)::"
                    let wsPrefix = "workspace::\(cleanHost)::"
                    for key in Array(composerDraftsByScope.keys) where key.hasPrefix(draftPrefix) || key.hasPrefix(wsPrefix) {
                        extraSqliteKeys.append(key)
                        if var existing = composerDraftsByScope[key] {
                            existing.text = ""
                            existing.isFromRemote = false
                            let hasExtras = existing.slashDirective != nil
                                || !existing.attachedContexts.isEmpty
                                || !existing.quotedDiffSnippets.isEmpty
                                || !existing.registeredInlineMentions.isEmpty
                            if hasExtras {
                                composerDraftsByScope[key] = existing
                            } else {
                                composerDraftsByScope.removeValue(forKey: key)
                            }
                        }
                    }
                }
                composerState.clearSqliteDraftNow(
                    store: self,
                    hostId: cleanHost,
                    agentId: isDraft ? nil : wireScope,
                    explicitScopeKeys: extraSqliteKeys
                )
                flushPersistedComposerDraftsNow()
            } else {
                scheduleSaveAndPersistComposerDraft()
            }
        } else if draft.text.isEmpty {
            applyRemoteClearedComposerDraft(hostId: cleanHost, scopeKey: wireScope)
        } else if let key = targetLocalKey {
            if var existing = composerDraftsByScope[key] {
                if existing.text != draft.text || !existing.isFromRemote {
                    existing.text = draft.text
                    existing.isFromRemote = true
                    composerDraftsByScope[key] = existing
                    scheduleSaveAndPersistComposerDraft()
                }
            } else {
                composerDraftsByScope[key] = OrbitScopeComposerDraft(
                    text: draft.text,
                    slashDirective: nil,
                    attachedContexts: [],
                    quotedDiffSnippets: [],
                    registeredInlineMentions: [],
                    isFromRemote: true
                )
                scheduleSaveAndPersistComposerDraft()
            }
        }
    }

    func hydrateRemoteSyncedComposerDraft(hostId: String?, agentId: String?) {
        guard let hid = hostId?.trimmingCharacters(in: .whitespacesAndNewlines), !hid.isEmpty, let core else {
            return
        }
        let cleanAgent = agentId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let wireScope = cleanAgent.isEmpty ? "__draft__" : cleanAgent
        let wireKey = "\(hid)::\(wireScope)"
        remoteDraftGlobalSequence &+= 1
        let seq = remoteDraftGlobalSequence
        remoteDraftLatestSeqByScope[wireKey] = seq
        coreReadQueue.async { [weak self] in
            let draft = core.syncedComposerDraft(hostId: hid, scopeKey: wireScope)
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      self.core === core,
                      (self.remoteDraftLatestSeqByScope[wireKey] ?? 0) <= seq,
                      (self.remoteDraftLatestSnapshotSeqByHost[hid] ?? 0) <= seq else {
                    return
                }
                if let draft, draft.updatedAtMs > 0 {
                    var known = self.remoteSyncedComposerScopesByHost[hid] ?? Set<String>()
                    known.insert(wireScope)
                    self.remoteSyncedComposerScopesByHost[hid] = known
                    self.applyRemoteSyncedComposerDraft(hostId: hid, draft: draft)
                } else {
                    let wasInSnapshot = self.remoteSyncedComposerScopesByHost[hid]?.contains(wireScope) == true
                    self.remoteSyncedComposerScopesByHost[hid]?.remove(wireScope)
                    if OrbitComposerDraftSyncLogic.shouldClearMissingRemoteDraft(
                        isHostOnlineWithDraftSync: self.isHostOnlineWithDraftSync(hid),
                        isDraftFromRemote: self.localDraftIsFromRemote(hostId: hid, wireScope: wireScope),
                        wasPreviouslyInRemoteSnapshot: wasInSnapshot,
                        wasLocallyEditedInSession: self.locallyEditedComposerWireScopes.contains(wireKey)
                    ) {
                        self.applyRemoteClearedComposerDraft(hostId: hid, scopeKey: wireScope)
                    }
                }
            }
        }
    }

    func reconcileDraftAgainstObservedStagePrompts(
        hostId: String,
        agentId: String,
        stage: FfiAgentStage,
        agentCard: FfiAgentCard?,
        allowInitialMatchCheck: Bool = false
    ) {
        let wireKey = "\(hostId)::\(agentId)"
        var latestSeq: UInt64 = 0
        var promptCandidates: [String] = []
        for turn in stage.turns.reversed() {
            if case let .userPrompt(seq, _, text, displayText, _, _, _, _, _) = turn.userPrompt, seq > 0 {
                latestSeq = seq
                if !displayText.isEmpty { promptCandidates.append(displayText) }
                if !text.isEmpty && text != displayText { promptCandidates.append(text) }
                break
            }
        }
        let prevMaxSeq = maxSeenUserPromptSeqByAgentKey[wireKey]
        let isNewPrompt = latestSeq > 0 && (prevMaxSeq.map { latestSeq > $0 } ?? false)
        if latestSeq > (prevMaxSeq ?? 0) {
            maxSeenUserPromptSeqByAgentKey[wireKey] = latestSeq
        }

        let serverQueue = agentCard?.queuedPrompts ?? []
        let prevQueueIds = seenServerQueueIdsByAgentKey[wireKey]
        let currentQueueIds = Set(serverQueue.map(\.queueId))
        let newlyQueued = prevQueueIds.map { prev in
            serverQueue.filter { !prev.contains($0.queueId) }
        } ?? []
        seenServerQueueIdsByAgentKey[wireKey] = currentQueueIds

        var allCandidates = promptCandidates
        var newCandidates: [String] = isNewPrompt ? promptCandidates : []
        for q in serverQueue where !q.displayText.isEmpty {
            allCandidates.append(q.displayText)
        }
        for q in newlyQueued where !q.displayText.isEmpty {
            newCandidates.append(q.displayText)
        }
        guard !allCandidates.isEmpty else { return }

        let isActive = selectedHostId == hostId && !isDraftNewSession && selectedAgentId == agentId
        let localScopeKey = "agent::\(hostId)::\(agentId)"
        let draftText = isActive ? composerText : (composerDraftsByScope[localScopeKey]?.text ?? "")
        guard !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

        let isFromRemote = localDraftIsFromRemote(hostId: hostId, wireScope: agentId)
        let wasEditedLocally = locallyEditedComposerWireScopes.contains(wireKey)
        let isInitialLoad = prevMaxSeq == nil || allowInitialMatchCheck

        if !newCandidates.isEmpty,
           OrbitComposerDraftSyncLogic.shouldClearDraftMatchingSubmittedPrompt(
            draftText: draftText,
            submittedCandidates: newCandidates,
            isNewlyObservedPrompt: true,
            isFromRemote: isFromRemote,
            wasLocallyEditedInSession: wasEditedLocally,
            isRemoteDraftAbsentOnOnlineHost: false
           ) {
            remoteSyncedComposerScopesByHost[hostId]?.remove(agentId)
            applyRemoteClearedComposerDraft(hostId: hostId, scopeKey: agentId)
            return
        }

        let candidateList = !newCandidates.isEmpty ? newCandidates : allCandidates
        let shouldVerifyAgainstDaemon = (!newCandidates.isEmpty || isInitialLoad)
            && isHostOnlineWithDraftSync(hostId)
            && OrbitComposerDraftSyncLogic.shouldClearDraftMatchingSubmittedPrompt(
                draftText: draftText,
                submittedCandidates: candidateList,
                isNewlyObservedPrompt: !newCandidates.isEmpty,
                isFromRemote: isFromRemote,
                wasLocallyEditedInSession: wasEditedLocally,
                isRemoteDraftAbsentOnOnlineHost: true
            )
        guard shouldVerifyAgainstDaemon, let core else { return }
        let capturedDraftText = draftText
        coreReadQueue.async { [weak self] in
            let remoteDraft = core.syncedComposerDraft(hostId: hostId, scopeKey: agentId)
            let remoteAbsent = remoteDraft == nil || remoteDraft?.text.isEmpty == true
            guard remoteAbsent else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.core === core else { return }
                let stillActive = self.selectedHostId == hostId && !self.isDraftNewSession && self.selectedAgentId == agentId
                let currentText = stillActive ? self.composerText : (self.composerDraftsByScope[localScopeKey]?.text ?? "")
                guard currentText == capturedDraftText else { return }
                self.remoteSyncedComposerScopesByHost[hostId]?.remove(agentId)
                self.applyRemoteClearedComposerDraft(hostId: hostId, scopeKey: agentId)
            }
        }
    }

    func reconcileQueuedPromptsAgainstDrafts(hostId: String, agents: [FfiAgentCard]) {
        for card in agents {
            let aid = card.agentId
            let wireKey = "\(hostId)::\(aid)"
            let currentIds = Set(card.queuedPrompts.map(\.queueId))
            let prevIds = seenServerQueueIdsByAgentKey[wireKey]
            seenServerQueueIdsByAgentKey[wireKey] = currentIds
            guard let prevIds else { continue }
            let addedTexts = card.queuedPrompts
                .filter { !prevIds.contains($0.queueId) && !$0.displayText.isEmpty }
                .map(\.displayText)
            guard !addedTexts.isEmpty else { continue }

            let isActive = selectedHostId == hostId && !isDraftNewSession && selectedAgentId == aid
            let localScopeKey = "agent::\(hostId)::\(aid)"
            let draftText = isActive ? composerText : (composerDraftsByScope[localScopeKey]?.text ?? "")
            guard !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }

            let isFromRemote = localDraftIsFromRemote(hostId: hostId, wireScope: aid)
            let wasEditedLocally = locallyEditedComposerWireScopes.contains(wireKey)
            if OrbitComposerDraftSyncLogic.shouldClearDraftMatchingSubmittedPrompt(
                draftText: draftText,
                submittedCandidates: addedTexts,
                isNewlyObservedPrompt: true,
                isFromRemote: isFromRemote,
                wasLocallyEditedInSession: wasEditedLocally,
                isRemoteDraftAbsentOnOnlineHost: false
            ) {
                remoteSyncedComposerScopesByHost[hostId]?.remove(aid)
                applyRemoteClearedComposerDraft(hostId: hostId, scopeKey: aid)
            } else if isHostOnlineWithDraftSync(hostId),
                      let core,
                      OrbitComposerDraftSyncLogic.shouldClearDraftMatchingSubmittedPrompt(
                        draftText: draftText,
                        submittedCandidates: addedTexts,
                        isNewlyObservedPrompt: true,
                        isFromRemote: isFromRemote,
                        wasLocallyEditedInSession: wasEditedLocally,
                        isRemoteDraftAbsentOnOnlineHost: true
                      ) {
                let capturedText = draftText
                coreReadQueue.async { [weak self] in
                    let remoteDraft = core.syncedComposerDraft(hostId: hostId, scopeKey: aid)
                    guard remoteDraft == nil || remoteDraft?.text.isEmpty == true else { return }
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.core === core else { return }
                        let stillActive = self.selectedHostId == hostId && !self.isDraftNewSession && self.selectedAgentId == aid
                        let currentText = stillActive ? self.composerText : (self.composerDraftsByScope[localScopeKey]?.text ?? "")
                        guard currentText == capturedText else { return }
                        self.remoteSyncedComposerScopesByHost[hostId]?.remove(aid)
                        self.applyRemoteClearedComposerDraft(hostId: hostId, scopeKey: aid)
                    }
                }
            }
        }
    }

    func applyAuthoritativeAgentConfig(_ card: FfiAgentCard) {
        batchModelSelectionUpdates {
            if selectedProvider != card.provider { selectedProvider = card.provider }
            if selectedModel != card.model { selectedModel = card.model }
            if selectedEffort != card.effort { selectedEffort = card.effort }
            if fastModeEnabled != card.fastMode { fastModeEnabled = card.fastMode }
            if selectedMode != card.mode { selectedMode = card.mode }
        }
    }

    func scheduleCoalescedFleetHostReload(
        fleet: Bool,
        hostId: String?,
        cloudSync: Bool
    ) {
        if fleet { pendingFleetReloadNeeded = true }
        if let hid = hostId { pendingHostDetailRefreshIds.insert(hid) }
        if cloudSync { pendingCloudSyncRefreshNeeded = true }
        guard pendingFleetHostCoalesceWorkItem == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.pendingFleetHostCoalesceWorkItem = nil
                let needFleet = self.pendingFleetReloadNeeded
                let hostIds = self.pendingHostDetailRefreshIds
                let needCloud = self.pendingCloudSyncRefreshNeeded
                self.pendingFleetReloadNeeded = false
                self.pendingHostDetailRefreshIds.removeAll()
                self.pendingCloudSyncRefreshNeeded = false
                if needFleet {
                    self.reloadFleet()
                }
                for hid in hostIds {
                    self.reloadHostDetail(hid)
                }
                if needCloud, let core = self.core {
                    self.coreReadQueue.async { [weak self] in
                        let nextSync = core.cloudSyncStatus()
                        Task { @MainActor [weak self] in
                            guard let self, self.core === core else { return }
                            if self.cloudSyncStatus != nextSync {
                                self.cloudSyncStatus = nextSync
                            }
                        }
                    }
                }
            }
        }
        pendingFleetHostCoalesceWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(65), execute: work)
    }

    func scheduleCoalescedGitAndFilesRefresh(hostId: String) {
        let gitVisible = isPadDiffInspectorVisible || activeSheet?.isGitDiff == true
        let filesVisible = (isPadDiffInspectorVisible && padInspectorTab == .files)
            || activeSheet?.isWorkspaceFiles == true
        if !gitVisible { isGitReviewStale = true }
        if !filesVisible { isWorkspaceFilesStale = true }
        guard gitVisible || filesVisible else { return }
        guard pendingGitRefreshWorkItem == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.pendingGitRefreshWorkItem = nil
                guard self.selectedHostId == hostId, let core = self.core else { return }
                let cwd = self.activeCwd
                let needGit = self.isPadDiffInspectorVisible || self.activeSheet?.isGitDiff == true
                let needFiles = (self.isPadDiffInspectorVisible && self.padInspectorTab == .files)
                    || self.activeSheet?.isWorkspaceFiles == true
                self.gitFetchEpoch &+= 1
                let epoch = self.gitFetchEpoch
                self.coreReadQueue.async { [weak self] in
                    let nextReview = needGit ? core.gitReview(hostId: hostId, cwd: cwd, path: nil) : nil
                    let nextFiles = needFiles ? core.workspaceFiles(hostId: hostId, cwd: cwd) : nil
                    Task { @MainActor [weak self] in
                        guard let self,
                              self.core === core,
                              self.gitFetchEpoch == epoch,
                              self.selectedHostId == hostId,
                              OrbitPathLogic.areCanonicalPathsEqual(self.activeCwd, cwd) else { return }
                        if let nextReview {
                            self.applyGitReviewSnapshot(nextReview)
                        }
                        if let nextFiles {
                            self.applyWorkspaceFiles(nextFiles, hostId: hostId, cwd: cwd)
                        }
                    }
                }
            }
        }
        pendingGitRefreshWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(80), execute: work)
    }

    func scheduleCoalescedTerminalRefresh(hostId: String) {
        pendingTerminalDeltaHostId = hostId
        guard pendingTerminalRefreshWorkItem == nil, !terminalDeltaInFlight else { return }
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.pendingTerminalRefreshWorkItem = nil
                guard let hostId = self.pendingTerminalDeltaHostId else { return }
                self.pendingTerminalDeltaHostId = nil
                guard self.selectedHostId == hostId,
                      self.activeSheet?.isPty == true,
                      let core = self.core else { return }
                guard let detail = self.selectedHostDetail, let terminalId = detail.activeTerminalId else { return }
                let slot = detail.activeTerminalSlot
                let hostEpoch = self.hostSelectionEpoch
                let screenGeneration = self.terminalState.screenGeneration
                let revision = self.terminalState.deltaRevision(hostId: hostId, slot: slot, terminalId: terminalId)
                self.terminalDeltaInFlight = true
                self.terminalFetchEpoch &+= 1
                let epoch = self.terminalFetchEpoch
                self.coreReadQueue.async { [weak self] in
                    let delta = core.terminalScreenDeltaSlot(hostId: hostId, slot: slot, sinceRevision: revision)
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        self.terminalDeltaInFlight = false
                        defer {
                            if let pending = self.pendingTerminalDeltaHostId {
                                self.scheduleCoalescedTerminalRefresh(hostId: pending)
                            }
                        }
                        guard self.core === core,
                              self.terminalFetchEpoch == epoch, self.hostSelectionEpoch == hostEpoch,
                              self.selectedHostId == hostId, self.activeSheet?.isPty == true,
                              self.terminalState.screenGeneration == screenGeneration,
                              self.selectedHostDetail?.activeTerminalSlot == slot,
                              self.selectedHostDetail?.activeTerminalId == terminalId,
                              let delta else { return }
                        self.terminalState.applyDelta(delta, hostId: hostId, terminalId: terminalId)
                    }
                }
            }
        }
        pendingTerminalRefreshWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50), execute: work)
    }
}
