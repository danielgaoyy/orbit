import AppKit
import OrbitAppleLogic
import SwiftUI

// MARK: - Inspector Dirty-Close Lifecycle, Resource Cleanup & Memoized Overview Pane (`P3-MAC-INSP-01`)

extension OrbitMacInspectorView {
    func toggleSplitPane(
        openTabs: [OrbitSidePanelTab],
        activeTab: OrbitSidePanelTab?,
        secondaryTab: OrbitSidePanelTab?
    ) {
        if secondaryTab != nil {
            store.sidePanel.setSplitSecondaryTab(id: nil)
            store.workbench.focusedInspectorSlot = 0
            return
        }
        if !canSplitTabs {
            store.showToast(OrbitL10n.tr("Widen the side panel to split tabs"), style: .info)
            return
        }
        if let candidate = openTabs.first(where: { $0.id != activeTab?.id }) {
            store.sidePanel.setSplitSecondaryTab(id: candidate.id)
            store.workbench.focusedInspectorSlot = 1
        }
    }

    static func dirtyFileCacheKeys(
        for tab: OrbitSidePanelTab,
        store: OrbitMacAppStore
    ) -> (rawKey: String, normKey: String?, scope: OrbitInspectorTabScopeContext)? {
        guard tab.kind == .fileViewer,
              let path = tab.targetId, !path.isEmpty else {
            return nil
        }
        let scope = OrbitInspectorTabScopeContext.resolve(tab: tab, store: store)
        guard !scope.hostId.isEmpty else { return nil }
        let cwd = scope.effectiveCwd
        let rawKey = OrbitMacAppStore.filePreviewCacheKey(hostId: scope.hostId, cwd: cwd, path: path)
        let relPath = OrbitInspectorTabScopeContext.normalizeWorkspaceRelativePath(
            path,
            cwd: cwd,
            allowLocalSymlinkResolution: scope.isLocalHost
        )
        let normKey: String? = (!relPath.isEmpty && relPath != path)
            ? OrbitMacAppStore.filePreviewCacheKey(hostId: scope.hostId, cwd: cwd, path: relPath)
            : nil
        return (rawKey, normKey, scope)
    }

    func isFileTabDirty(_ tab: OrbitSidePanelTab) -> Bool {
        guard let keys = Self.dirtyFileCacheKeys(for: tab, store: store) else { return false }
        if store.ui.hasDirtyFileDraft(forKey: keys.rawKey) {
            return true
        }
        if let normKey = keys.normKey, store.ui.hasDirtyFileDraft(forKey: normKey) {
            return true
        }
        return false
    }

    func dirtyDraftLookup(
        for tab: OrbitSidePanelTab
    ) -> (key: String, content: String, rawKey: String, normKey: String?, scope: OrbitInspectorTabScopeContext)? {
        guard let keys = Self.dirtyFileCacheKeys(for: tab, store: store) else { return nil }
        if let content = store.ui.dirtyFileDraft(forKey: keys.rawKey) {
            return (keys.rawKey, content, keys.rawKey, keys.normKey, keys.scope)
        }
        if let normKey = keys.normKey, let content = store.ui.dirtyFileDraft(forKey: normKey) {
            return (normKey, content, keys.rawKey, keys.normKey, keys.scope)
        }
        return nil
    }

    func requestCloseWorkbenchTab(
        _ tab: OrbitSidePanelTab,
        unpinOnConfirm: Bool = false,
        unsplitOnConfirm: Bool = false
    ) {
        if isFileTabDirty(tab) {
            let item = PendingDirtyTabClose(
                tab: tab,
                unpinOnConfirm: unpinOnConfirm,
                unsplitOnConfirm: unsplitOnConfirm
            )
            if let existingIdx = pendingUnsavedCloseQueue.firstIndex(where: { $0.id == tab.id }) {
                pendingUnsavedCloseQueue[existingIdx] = item
            } else {
                pendingUnsavedCloseQueue.append(item)
            }
            focusTabForDirtyReview(tab)
            return
        }
        finalizeConfirmedTabClose(tab, unpin: unpinOnConfirm, unsplit: unsplitOnConfirm)
    }

    func focusTabForDirtyReview(_ tab: OrbitSidePanelTab) {
        if store.sidePanel.splitSecondaryTab?.id == tab.id {
            store.workbench.focusedInspectorSlot = 1
        } else {
            let scopeKey = store.activeInspectorScope?.storageKey ?? "__draft__"
            store.workbench.isLaunchpadActiveByScopeKey[scopeKey] = false
            store.sidePanel.selectTab(id: tab.id)
            store.workbench.focusedInspectorSlot = 0
        }
    }

    /// Guarded Save & Close: resolves the loaded ETag from dirty-draft tracking and file preview caches.
    /// Never falls back to silent `force: true` when `etag == nil` — focuses the tab and triggers the
    /// editor's conflict/reload banner so external disk edits are never silently clobbered.
    func saveAndFinalizePendingClose(_ pending: PendingDirtyTabClose) {
        guard let dirty = dirtyDraftLookup(for: pending.tab),
              let path = pending.tab.targetId else {
            pendingUnsavedCloseQueue.removeAll { $0.id == pending.id }
            finalizeConfirmedTabClose(pending.tab, unpin: pending.unpinOnConfirm, unsplit: pending.unsplitOnConfirm)
            advanceToNextPendingDirtyTab()
            return
        }

        let resolvedEtag: String? = [
            store.ui.etagForDirtyFile(forKey: dirty.key),
            store.ui.etagForDirtyFile(forKey: dirty.rawKey),
            dirty.normKey.flatMap { store.ui.etagForDirtyFile(forKey: $0) },
            store.ui.filePreviewsByKey[dirty.key]?.etag,
            store.ui.filePreviewsByKey[dirty.rawKey]?.etag,
            dirty.normKey.flatMap { store.ui.filePreviewsByKey[$0]?.etag },
        ]
        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
        .first(where: { !$0.isEmpty })

        guard let etag = resolvedEtag else {
            store.ui.staleFileKeys.insert(dirty.rawKey)
            if let normKey = dirty.normKey {
                store.ui.staleFileKeys.insert(normKey)
            }
            pendingUnsavedCloseQueue.removeAll { $0.id == pending.id }
            focusTabForDirtyReview(pending.tab)
            store.showToast(
                OrbitL10n.tr("Could not verify file version — review, reload, or explicitly overwrite before closing."),
                style: .warning
            )
            return
        }

        isSavingPendingDirtyTab = true
        Task { @MainActor in
            defer { isSavingPendingDirtyTab = false }
            let result = await OrbitInspectorTabScopeContext.saveWorkspaceFileScoped(
                store: store,
                hostId: dirty.scope.hostId,
                cwd: dirty.scope.effectiveCwd,
                path: path,
                content: dirty.content,
                expectedEtag: etag
            )
            switch result {
            case .success:
                pendingUnsavedCloseQueue.removeAll { $0.id == pending.id }
                finalizeConfirmedTabClose(pending.tab, unpin: pending.unpinOnConfirm, unsplit: pending.unsplitOnConfirm)
                advanceToNextPendingDirtyTab()
            case let .failure(error):
                if case .etagConflict = error as? OrbitWorkbenchFileError {
                    store.ui.staleFileKeys.insert(dirty.rawKey)
                    if let normKey = dirty.normKey {
                        store.ui.staleFileKeys.insert(normKey)
                    }
                    pendingUnsavedCloseQueue.removeAll { $0.id == pending.id }
                }
                focusTabForDirtyReview(pending.tab)
                store.showToast(error.localizedDescription, style: .error)
            }
        }
    }

    func discardAndFinalizePendingClose(_ pending: PendingDirtyTabClose) {
        if let keys = Self.dirtyFileCacheKeys(for: pending.tab, store: store) {
            store.ui.removeDirtyFileDraft(forKey: keys.rawKey)
            if let normKey = keys.normKey {
                store.ui.removeDirtyFileDraft(forKey: normKey)
            }
        }
        pendingUnsavedCloseQueue.removeAll { $0.id == pending.id }
        finalizeConfirmedTabClose(pending.tab, unpin: pending.unpinOnConfirm, unsplit: pending.unsplitOnConfirm)
        advanceToNextPendingDirtyTab()
    }

    func advanceToNextPendingDirtyTab() {
        while let next = pendingUnsavedCloseQueue.first {
            let stillOpen = store.sidePanel.tabs.contains(where: { $0.id == next.tab.id })
            if !stillOpen {
                pendingUnsavedCloseQueue.removeFirst()
                continue
            }
            if !isFileTabDirty(next.tab) {
                pendingUnsavedCloseQueue.removeFirst()
                finalizeConfirmedTabClose(next.tab, unpin: next.unpinOnConfirm, unsplit: next.unsplitOnConfirm)
                continue
            }
            focusTabForDirtyReview(next.tab)
            break
        }
    }

    func finalizeConfirmedTabClose(_ tab: OrbitSidePanelTab, unpin: Bool, unsplit: Bool) {
        if unsplit && store.sidePanel.splitSecondaryTab?.id == tab.id {
            store.sidePanel.setSplitSecondaryTab(id: nil)
            store.workbench.focusedInspectorSlot = 0
        }
        if unpin && tab.isPinned {
            store.sidePanel.setTabPinned(false, id: tab.id)
        }
        closeWorkbenchTab(tab)
    }

    func closeBatchOfTabsSafely(_ removable: [OrbitSidePanelTab]) {
        let dirtyTabs = removable.filter { isFileTabDirty($0) }
        for cleanTab in removable where !isFileTabDirty(cleanTab) {
            closeWorkbenchTab(cleanTab)
        }
        guard !dirtyTabs.isEmpty else { return }
        for dirtyTab in dirtyTabs {
            let item = PendingDirtyTabClose(
                tab: dirtyTab,
                unpinOnConfirm: false,
                unsplitOnConfirm: store.sidePanel.splitSecondaryTab?.id == dirtyTab.id
            )
            if !pendingUnsavedCloseQueue.contains(where: { $0.id == dirtyTab.id }) {
                pendingUnsavedCloseQueue.append(item)
            }
        }
        if let first = pendingUnsavedCloseQueue.first {
            focusTabForDirtyReview(first.tab)
        }
    }

    func closeOtherTabsSafely(keepingId tabId: String) {
        let removable = store.sidePanel.tabs.filter { $0.id != tabId && !$0.isPinned }
        closeBatchOfTabsSafely(removable)
    }

    func closeTabsToRightSafely(ofId tabId: String) {
        let openTabs = store.sidePanel.tabs
        guard let pivot = openTabs.firstIndex(where: { $0.id == tabId }), pivot + 1 < openTabs.count else { return }
        let removable = openTabs[(pivot + 1)...].filter { !$0.isPinned }
        closeBatchOfTabsSafely(removable)
    }

    func closeAllUnpinnedTabsSafely() {
        let removable = store.sidePanel.tabs.filter { !$0.isPinned }
        closeBatchOfTabsSafely(removable)
    }

    /// Cleans up per-tab surfaces while verifying targeted `terminalId` usage across ALL open scopes
    /// (including sibling tabs in the same scope and cached inactive scopes).
    func cleanupResourcesForClosingTab(_ tab: OrbitSidePanelTab) {
        let scope = OrbitInspectorTabScopeContext.resolve(tab: tab, store: store)
        let hostId = scope.hostId
        if tab.kind == .terminal, !hostId.isEmpty {
            let activeScope = store.activeInspectorScope
            var hasOtherGeneralTerminalOnHost = false
            var referencedTerminalIdsElsewhere = Set<String>()

            // 1. Inspect sibling tabs in the active scope.
            for sibling in store.sidePanel.tabs where sibling.id != tab.id && sibling.kind == .terminal {
                let siblingHost = OrbitInspectorTabScopeContext.resolve(tab: sibling, store: store).hostId
                guard siblingHost == hostId else { continue }
                let cleanTarget = sibling.targetId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if cleanTarget.isEmpty {
                    hasOtherGeneralTerminalOnHost = true
                } else {
                    referencedTerminalIdsElsewhere.insert(cleanTarget)
                }
            }

            // 2. Inspect tabs across all other scopes.
            for (entryScope, snapshot) in store.sidePanel.model.scopes where entryScope != activeScope {
                for otherTab in snapshot.tabs where otherTab.kind == .terminal {
                    let otherHost = otherTab.hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let resolvedOtherHost = (otherHost?.isEmpty == false) ? otherHost! : entryScope.hostId
                    guard resolvedOtherHost == hostId else { continue }
                    let cleanTarget = otherTab.targetId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if cleanTarget.isEmpty {
                        hasOtherGeneralTerminalOnHost = true
                    } else {
                        referencedTerminalIdsElsewhere.insert(cleanTarget)
                    }
                }
            }

            var candidateIds = Set<String>()
            let closingTargetId = tab.targetId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !closingTargetId.isEmpty {
                if !hasOtherGeneralTerminalOnHost && !referencedTerminalIdsElsewhere.contains(closingTargetId) {
                    candidateIds.insert(closingTargetId)
                }
            } else if !hasOtherGeneralTerminalOnHost {
                if let hostTabs = store.ui.terminalTabsByHost[hostId] {
                    for slotTab in hostTabs where !slotTab.isDetached && !referencedTerminalIdsElsewhere.contains(slotTab.terminalId) {
                        candidateIds.insert(slotTab.terminalId)
                    }
                }
                if let activeId = store.ui.activeTerminalIdByHost[hostId],
                   !activeId.isEmpty,
                   !referencedTerminalIdsElsewhere.contains(activeId) {
                    candidateIds.insert(activeId)
                }
            }

            for termId in candidateIds {
                if !OrbitTerminalSurfaceRegistry.shared.isDetached(hostId: hostId, terminalId: termId) {
                    OrbitTerminalSurfaceRegistry.shared.closeSurface(hostId: hostId, terminalId: termId)
                }
            }
        } else if tab.kind == .browser {
            OrbitMacBrowserSurfaceRegistry.shared.evictTab(
                tabId: tab.id,
                scopeKey: scope.inspectorScopeKey
            )
        } else if tab.kind == .sideQuestion {
            let cleanThread = (tab.threadKey ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedThread = cleanThread.isEmpty ? "default" : cleanThread
            let closingKey = store.sideQuestionStorageKey(
                hostId: hostId,
                agentId: scope.agentId,
                threadKey: normalizedThread
            )
            let activeScope = store.activeInspectorScope
            var referencedElsewhere = false

            for sibling in store.sidePanel.tabs where sibling.id != tab.id && sibling.kind == .sideQuestion {
                let sibScope = OrbitInspectorTabScopeContext.resolve(tab: sibling, store: store)
                let sibThread = (sibling.threadKey ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let sibKey = store.sideQuestionStorageKey(
                    hostId: sibScope.hostId,
                    agentId: sibScope.agentId,
                    threadKey: sibThread.isEmpty ? "default" : sibThread
                )
                if sibKey == closingKey {
                    referencedElsewhere = true
                    break
                }
            }
            if !referencedElsewhere {
                for (entryScope, snapshot) in store.sidePanel.model.scopes where entryScope != activeScope {
                    for otherTab in snapshot.tabs where otherTab.kind == .sideQuestion {
                        let otherHost = otherTab.hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
                        let resolvedOtherHost = (otherHost?.isEmpty == false ? otherHost : nil) ?? entryScope.hostId
                        let resolvedOtherAgent = OrbitMacAppStore.normalizedSideQuestionWireAgentId(otherTab.parentAgentId)
                            ?? entryScope.agentId
                        let otherThread = (otherTab.threadKey ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        let otherKey = store.sideQuestionStorageKey(
                            hostId: resolvedOtherHost,
                            agentId: resolvedOtherAgent,
                            threadKey: otherThread.isEmpty ? "default" : otherThread
                        )
                        if otherKey == closingKey {
                            referencedElsewhere = true
                            break
                        }
                    }
                    if referencedElsewhere { break }
                }
            }
            if !referencedElsewhere {
                store.evictClosedSideQuestionTabState(
                    hostId: hostId,
                    agentId: scope.agentId,
                    threadKey: normalizedThread
                )
            }
        }
    }

    func closeWorkbenchTab(_ tab: OrbitSidePanelTab) {
        cleanupResourcesForClosingTab(tab)
        let scopeKey = store.activeInspectorScope?.storageKey ?? "__draft__"
        store.sidePanel.closeTab(id: tab.id, keepOpenWhenEmpty: false)
        if store.sidePanel.tabs.isEmpty {
            store.workbench.isLaunchpadActiveByScopeKey[scopeKey] = false
        }
    }
}

// MARK: - Memoized Scoped Session Overview Pane (`P3-MAC-INSP-01`)

struct OrbitInspectorOverviewPaneView: View {
    @Bindable var store: OrbitMacAppStore
    let tab: OrbitSidePanelTab?
    let palette: OrbitPalette

    @State private var cachedHostsById: [String: FfiHostCard] = [:]
    @State private var cachedSubagents: [OrbitOverviewSubagentItem] = []
    @State private var lastMemoFingerprint: Int = 0

    var body: some View {
        let scope = OrbitInspectorTabScopeContext.resolve(tab: tab, store: store)
        let hostId = scope.hostId
        let agentId = scope.agentId
        let hostDetail = store.fleet.hostDetailsById[hostId]
        let stageStore: OrbitStageStore? = {
            if !hostId.isEmpty, !agentId.isEmpty {
                return store.stagePool.existingStore(for: OrbitSessionScopeKey(hostId: hostId, agentId: agentId))
            }
            if scope.matchesActiveStoreHost(store) {
                return store.activeStageStore
            }
            return nil
        }()
        let scopedAgent = (!agentId.isEmpty
            ? hostDetail?.agents.first(where: { $0.agentId == agentId })
            : nil) ?? stageStore?.agentCard
        let insights = stageStore?.insights
        let diffs = stageStore?.sessionTurnDiffs ?? []
        let activeGoal = OrbitMacStageOverviewLogic.activeGoal(for: agentId, in: hostDetail)
        let armedTimers = OrbitMacStageOverviewLogic.armedTimers(for: agentId, in: hostDetail)
        let artifacts = store.artifacts(hostId: hostId, workspaceId: scope.workspaceId)
        let reviewBranch = store.gitReview(hostId: hostId, cwd: scope.validCwd, staged: false)?.branch
            ?? scopedAgent?.worktreeBranch
        let memoFingerprint = computeMemoFingerprint(
            hostId: hostId,
            agentId: agentId,
            insights: insights
        )
        let hostsById = cachedHostsById
        let subagents = cachedSubagents

        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let agent = scopedAgent {
                        OrbitMacSurfaceCard(cornerRadius: 10, fill: palette.elevated) {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 8) {
                                    OrbitProviderIcon(provider: agent.provider, size: 15)
                                    Text(agent.title.isEmpty ? agent.agentId : agent.title)
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(palette.fgPrimary)
                                        .lineLimit(1)
                                    Spacer(minLength: 4)
                                    if agent.isRunningOrAsync {
                                        Circle()
                                            .fill(palette.direct)
                                            .frame(width: 6, height: 6)
                                    }
                                }
                                metadataRow(
                                    OrbitL10n.tr("Host"),
                                    value: hostsById[hostId]?.displayName ?? (hostId.isEmpty ? "—" : hostId)
                                )
                                metadataRow(
                                    OrbitL10n.tr("Model"),
                                    value: agent.model ?? agent.providerLabel
                                )
                                metadataRow(
                                    OrbitL10n.tr("Workspace"),
                                    value: OrbitPathLogic.shortPath(agent.cwd),
                                    monospaced: true
                                )
                                if let branch = reviewBranch, !branch.isEmpty {
                                    metadataRow(OrbitL10n.tr("Branch"), value: branch, monospaced: true)
                                }
                            }
                            .padding(12)
                        }
                    } else {
                        OrbitMacSurfaceCard(cornerRadius: 10, fill: palette.elevated) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(OrbitL10n.tr("New Draft Workspace"))
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(palette.fgPrimary)
                                Text(OrbitPathLogic.shortPath(scope.rawCwd))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(palette.fgMuted)
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }

                    Grid(horizontalSpacing: 6, verticalSpacing: 6) {
                        GridRow {
                            quickCard(title: "Review", icon: OrbitMacInspectorView.iconName(for: .review), kind: .review, scope: scope)
                            quickCard(title: "Files", icon: OrbitMacInspectorView.iconName(for: .files), kind: .files, scope: scope)
                        }
                        GridRow {
                            quickCard(title: "Terminal", icon: OrbitMacInspectorView.iconName(for: .terminal), kind: .terminal, scope: scope)
                            quickCard(title: "Side Question", icon: OrbitMacInspectorView.iconName(for: .sideQuestion), kind: .sideQuestion, scope: scope)
                        }
                        GridRow {
                            quickCard(title: "Board", icon: OrbitMacInspectorView.iconName(for: .board), kind: .board, scope: scope)
                            quickCard(title: "Artifacts", icon: OrbitMacInspectorView.iconName(for: .artifacts), kind: .artifacts, scope: scope)
                        }
                    }

                    if !subagents.isEmpty {
                        Text(OrbitL10n.fmt("Subagents (%d)", subagents.count))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                        VStack(spacing: 4) {
                            ForEach(subagents.prefix(8)) { item in
                                OrbitOverviewHoverButton(cornerRadius: 7, palette: palette) {
                                    if let childId = item.childAgentId {
                                        scope.openInspectorTab(
                                            .subagent,
                                            title: item.title,
                                            targetId: "\(item.hostId)::\(childId)",
                                            parentAgentId: agentId,
                                            store: store
                                        )
                                    } else {
                                        scope.openInspectorTab(
                                            .subagent,
                                            title: item.title,
                                            targetId: item.id,
                                            providerSubagentId: item.providerSubagentId,
                                            parentAgentId: agentId,
                                            store: store
                                        )
                                    }
                                } label: {
                                    HStack(spacing: 8) {
                                        Circle()
                                            .fill(
                                                item.status == .awaitingPermission
                                                    ? palette.warning
                                                    : (item.status == .running ? palette.direct : palette.fgFaint)
                                            )
                                            .frame(width: 6, height: 6)
                                        Text(item.title)
                                            .font(.system(size: 13, weight: .medium))
                                            .foregroundStyle(palette.fgPrimary)
                                            .lineLimit(1)
                                        Spacer()
                                        Text(item.role.isEmpty ? subagentStatusText(item.status) : item.role)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(palette.fgMuted)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                }
                            }
                        }
                    }

                    if activeGoal != nil || !armedTimers.isEmpty {
                        Text(OrbitL10n.tr("Goal & Timers"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                        OrbitMacSurfaceCard(cornerRadius: 8, fill: palette.elevated) {
                            VStack(alignment: .leading, spacing: 6) {
                                if let goal = activeGoal {
                                    HStack(spacing: 6) {
                                        Image(systemName: "target")
                                            .font(.system(size: 11, weight: .semibold))
                                            .foregroundStyle(palette.fgSecondary)
                                        Text(goal.objective)
                                            .font(.system(size: 13, weight: .medium))
                                            .foregroundStyle(palette.fgPrimary)
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                            .help(goal.objective)
                                    }
                                }
                                ForEach(armedTimers.prefix(4), id: \.timerId) { timer in
                                    HStack(spacing: 6) {
                                        Image(systemName: "timer")
                                            .font(.system(size: 11))
                                            .foregroundStyle(palette.fgMuted)
                                        Text(timer.conditionLabel.isEmpty ? timer.prompt : timer.conditionLabel)
                                            .font(.system(size: 11))
                                            .foregroundStyle(palette.fgSecondary)
                                            .lineLimit(1)
                                        Spacer()
                                        Button(OrbitL10n.tr("Run")) {
                                            Task { @MainActor in
                                                await store.fireConditionalTimerNow(hostId: hostId, timerId: timer.timerId)
                                            }
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.mini)
                                    }
                                }
                            }
                            .padding(10)
                        }
                    }

                    if !artifacts.isEmpty {
                        Text(OrbitL10n.fmt("Artifacts (%d)", artifacts.count))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                        VStack(spacing: 4) {
                            ForEach(artifacts.prefix(6), id: \.artifactId) { item in
                                OrbitOverviewHoverButton(cornerRadius: 7, palette: palette) {
                                    scope.openInspectorTab(.artifacts, title: item.title, targetId: item.artifactId, store: store)
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: OrbitMacInspectorView.iconName(for: .artifacts))
                                            .font(.system(size: 11))
                                            .foregroundStyle(palette.fgMuted)
                                        Text(item.title)
                                            .font(.system(size: 13, weight: .medium))
                                            .foregroundStyle(palette.fgPrimary)
                                            .lineLimit(1)
                                        Spacer()
                                        Text("v\(item.version)")
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(palette.fgFaint)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                }
                            }
                        }
                    }

                    if !diffs.isEmpty {
                        Text(OrbitL10n.fmt("Modified Files (%d)", diffs.count))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                        VStack(spacing: 4) {
                            ForEach(diffs, id: \.path) { file in
                                OrbitOverviewHoverButton(cornerRadius: 7, palette: palette) {
                                    scope.openInspectorTab(.review, title: OrbitL10n.tr("sidePanel.actionReview", defaultValue: "Review"), targetId: file.path, store: store)
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: OrbitFileTreeModel.sfSymbolName(forFilename: OrbitPathLogic.basename(file.path)))
                                            .font(.system(size: 11))
                                            .foregroundStyle(palette.fgMuted)
                                        Text(OrbitPathLogic.basename(file.path))
                                            .font(.system(size: 13, design: .monospaced))
                                            .foregroundStyle(palette.fgPrimary)
                                            .lineLimit(1)
                                        Spacer()
                                        Text("+\(file.additions)")
                                            .font(.system(size: 11, design: .monospaced))
                                            .monospacedDigit()
                                            .foregroundStyle(palette.added)
                                        Text("-\(file.deletions)")
                                            .font(.system(size: 11, design: .monospaced))
                                            .monospacedDigit()
                                            .foregroundStyle(palette.removed)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                }
                            }
                        }
                    }
                }
                .padding(12)
            }
            .orbitGlassScrollEdgeEffect(.top)
            .background(palette.canvas)
        }
        .onAppear {
            refreshMemoizedCollectionsIfNeeded(
                fingerprint: memoFingerprint,
                hostId: hostId,
                agentId: agentId,
                insights: insights
            )
        }
        .onChange(of: memoFingerprint) { _, nextFingerprint in
            refreshMemoizedCollectionsIfNeeded(
                fingerprint: nextFingerprint,
                hostId: hostId,
                agentId: agentId,
                insights: insights
            )
        }
    }

    private func computeMemoFingerprint(
        hostId: String,
        agentId: String,
        insights: FfiSessionInsights?
    ) -> Int {
        var hasher = Hasher()
        hasher.combine(hostId)
        hasher.combine(agentId)
        // O(1) snapshot token covers `hosts`, `hostDetailsById`, managed agents, AND `providerSubagents`
        // without sorting or iterating every host's agent roster inside SwiftUI `body`.
        hasher.combine(store.fleet.snapshotToken)
        hasher.combine(insights?.subagents.count ?? 0)
        for sub in insights?.subagents ?? [] {
            hasher.combine(sub.id)
            hasher.combine(sub.status)
        }
        hasher.combine(insights?.backgroundTasks.count ?? 0)
        hasher.combine(store.ui.archivedProviderSubagentKeys.count)
        return hasher.finalize()
    }

    private func refreshMemoizedCollectionsIfNeeded(
        fingerprint: Int,
        hostId: String,
        agentId: String,
        insights: FfiSessionInsights?
    ) {
        guard fingerprint != lastMemoFingerprint || cachedHostsById.isEmpty else { return }
        lastMemoFingerprint = fingerprint
        let hostsMap = store.fleet.hostsById
        cachedHostsById = hostsMap
        cachedSubagents = OrbitMacStageOverviewLogic.collectSubagents(
            hostId: hostId,
            parentAgentId: agentId,
            hostDetailsById: store.fleet.hostDetailsById,
            hostsById: hostsMap,
            insightsSubagents: insights?.subagents ?? [],
            archivedProviderSubagentKeys: store.ui.archivedProviderSubagentKeys,
            backgroundTasks: insights?.backgroundTasks ?? [],
            fleetSnapshotToken: store.fleet.snapshotToken
        )
    }

    private func quickCard(
        title: String,
        icon: String,
        kind: OrbitSidePanelTabKind,
        scope: OrbitInspectorTabScopeContext
    ) -> some View {
        OrbitOverviewHoverButton(cornerRadius: 8, palette: palette) {
            if kind == .sideQuestion {
                scope.openInspectorTab(
                    .sideQuestion,
                    title: "/btw",
                    threadKey: OrbitMacSidePanelLaunchpadView.allocateFreshBtwThreadKey(),
                    store: store
                )
            } else {
                scope.openInspectorTab(kind, title: OrbitL10n.tr(title), store: store)
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.fgSecondary)
                Text(OrbitL10n.tr(title))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
    }

    private func subagentStatusText(_ status: OrbitOverviewSubagentItem.Status) -> String {
        switch status {
        case .running: return OrbitL10n.tr("Running")
        case .awaitingPermission: return OrbitL10n.tr("Approval")
        case .completed: return OrbitL10n.tr("Done")
        case .failed: return OrbitL10n.tr("Failed")
        case .denied: return OrbitL10n.tr("Denied")
        case .idle: return OrbitL10n.tr("Idle")
        }
    }

    @ViewBuilder
    private func metadataRow(_ label: String, value: String, monospaced: Bool = false) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(palette.fgMuted)
            Spacer(minLength: 8)
            Text(value)
                .font(.system(size: 13, weight: .medium, design: monospaced ? .monospaced : .default))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(1)
        }
    }
}
