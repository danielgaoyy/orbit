import AppKit
import Foundation
import OrbitAppleLogic
import SwiftUI

// MARK: - Placeholder Reconciliation, Host-Scoped Lifecycle, Rename, Split Focus & Detached Sync

extension OrbitMacTerminalWorkbenchView {
    func resetTransientHostState() {
        activeTabId = nil
        focusedPaneId = nil
        pendingCloseTab = nil
        renamingTabId = nil
        renameDraftTitle = ""
        isSearchOpen = false
        searchQuery = ""
        isAttachPopoverOpen = false
        isStartingSlot = false
    }

    // MARK: - Placeholder -> Real Daemon `terminal_id` Reconciliation & Dead Tab Pruning

    func reconcilePlaceholdersAndMigrateSurfaces(hostId: String) async {
        guard !hostId.isEmpty else { return }
        let beforeTabs = store.ui.terminalTabsByHost[hostId] ?? []
        var placeholderBySlot: [UInt8: String] = [:]
        for item in beforeTabs where item.terminalId.hasPrefix("slot-") {
            placeholderBySlot[item.slot] = item.terminalId
        }

        if !placeholderBySlot.isEmpty {
            await store.reconcileTerminalPlaceholders(forHostId: hostId)
        }

        var afterTabs = store.ui.terminalTabsByHost[hostId] ?? []
        for item in afterTabs where !item.terminalId.hasPrefix("slot-") {
            if let oldPlaceholder = placeholderBySlot[item.slot], oldPlaceholder != item.terminalId {
                if let migrated = OrbitTerminalSurfaceRegistry.shared.migrateSurface(
                    hostId: hostId,
                    from: oldPlaceholder,
                    to: item.terminalId
                ) {
                    let oldKey = OrbitTerminalSurfaceRegistry.shared.surfaceKey(hostId: hostId, terminalId: oldPlaceholder)
                    let newKey = OrbitTerminalSurfaceRegistry.shared.surfaceKey(hostId: hostId, terminalId: item.terminalId)
                    mountedSurfacesByKey.removeValue(forKey: oldKey)
                    mountedSurfacesByKey[newKey] = migrated
                }
            }
        }

        // Deduplicate any accidental duplicate `terminalId` entries created during placeholder promotion.
        var seenTermIds = Set<String>()
        var deduped: [OrbitMacTerminalTabItem] = []
        var changed = false
        for item in afterTabs {
            if seenTermIds.insert(item.terminalId).inserted {
                deduped.append(item)
            } else {
                changed = true
            }
        }

        // Prune dead non-placeholder tabs whenever `detail` is loaded — even if `detail.terminals` is now empty.
        if let detail = store.fleet.hostDetailsById[hostId], !isStartingSlot {
            let liveDaemonIds = Set(detail.terminals.map(\.terminalId))
            let filtered = deduped.filter { item in
                item.terminalId.hasPrefix("slot-") || liveDaemonIds.contains(item.terminalId)
            }
            if filtered.count != deduped.count {
                for removed in deduped where !filtered.contains(where: { $0.id == removed.id }) {
                    let removedKey = OrbitTerminalSurfaceRegistry.shared.surfaceKey(hostId: hostId, terminalId: removed.terminalId)
                    mountedSurfacesByKey.removeValue(forKey: removedKey)
                    OrbitTerminalSurfaceRegistry.shared.closeSurface(hostId: hostId, terminalId: removed.terminalId)
                }
                deduped = filtered
                changed = true
            }
        }

        if changed {
            afterTabs = deduped
            store.ui.terminalTabsByHost[hostId] = afterTabs
            var panes = splitPanesByHost[hostId] ?? []
            panes.removeAll { entry in !afterTabs.contains(where: { $0.id == entry.tabId }) }
            setSplitPanes(panes, for: hostId)
            if let curId = activeTabId, !afterTabs.contains(where: { $0.id == curId }) {
                activeTabId = afterTabs.first?.id
            }
        }
    }

    func cleanupDetachedLocalStreamsOnPaneClose(hostId: String) {
        guard !hostId.isEmpty else { return }
        // Check ALL live session scopes (not only `store.sidePanel.tabs`, which has already switched to
        // Session B when `.onDisappear` fires!) so switching sessions never destroys Session A's scrollback.
        let anyScopeHasTerminalOnHost = store.sidePanel.model.scopes.contains { entry in
            entry.value.tabs.contains { tabItem in
                tabItem.kind == .terminal && (tabItem.hostId ?? entry.key.hostId) == hostId
            }
        }
        let activeScopeHasTerminal = store.sidePanel.tabs.contains(where: {
            $0.kind == .terminal && OrbitInspectorTabScopeContext.resolve(tab: $0, store: store).hostId == hostId
        }) || (store.sidePanel.splitSecondaryTab.map {
            $0.kind == .terminal && OrbitInspectorTabScopeContext.resolve(tab: $0, store: store).hostId == hostId
        } ?? false)
        guard !anyScopeHasTerminalOnHost && !activeScopeHasTerminal else { return }

        // Close non-popped-out local byte streams so idle background threads exit cleanly
        // while keeping `orbit shim` processes alive on the daemon!
        let tabs = store.ui.terminalTabsByHost[hostId] ?? []
        for item in tabs where !OrbitTerminalSurfaceRegistry.shared.isDetached(hostId: hostId, terminalId: item.terminalId) {
            OrbitTerminalSurfaceRegistry.shared.closeSurface(hostId: hostId, terminalId: item.terminalId)
        }
    }

    func requestFocusForActiveSurface(hostId: String) {
        terminalFocusNonce &+= 1
        if let target = resolvedFocusedTab() {
            OrbitTerminalSurfaceRegistry.shared
                .existingSurface(hostId: hostId, terminalId: target.terminalId)?
                .focusTerminal()
        }
    }

    func closeSearchAndRefocusTerminal(hostId: String, tab: OrbitMacTerminalTabItem) {
        OrbitTerminalSurfaceRegistry.shared
            .existingSurface(hostId: hostId, terminalId: tab.terminalId)?
            .clearSearch()
        isSearchOpen = false
        requestFocusForActiveSurface(hostId: hostId)
    }

    // MARK: - Slot, Rename, Split Focus & Detached Sync Lifecycle Actions

    func markPaneFocused(
        pane: OrbitTerminalPaneEntry,
        paneIndex: Int,
        tab shellTab: OrbitMacTerminalTabItem,
        focusResponder: Bool
    ) {
        store.workbench.isInspectorFocused = true
        store.workbench.focusedInspectorSlot = paneSlot
        focusedPaneId = pane.id
        activeTabId = shellTab.id
        if paneSlot == 0 {
            store.ui.activeTerminalIdByHost[shellTab.hostId] = shellTab.terminalId
        }
        if paneIndex == 0 || paneIndex == 1 {
            lastFocusedTopPaneIndex = paneIndex
        }
        if focusResponder {
            terminalFocusNonce &+= 1
            OrbitTerminalSurfaceRegistry.shared
                .existingSurface(hostId: shellTab.hostId, terminalId: shellTab.terminalId)?
                .focusTerminal()
        }
    }

    func switchSplitPaneFocus(
        direction: OrbitTerminalPaneFocusDirection,
        fromPaneId: String,
        hostId: String
    ) {
        let validPanes = resolvedValidPanes()
        guard validPanes.count > 1 else { return }
        let currentIdx = validPanes.firstIndex(where: { $0.id == fromPaneId })
            ?? validPanes.firstIndex(where: { $0.id == focusedPaneId })
            ?? 0
        guard let nextIdx = OrbitTerminalSplitLayoutLogic.nextPaneIndex(
            paneCount: validPanes.count,
            currentIndex: currentIdx,
            orientation: splitOrientation,
            direction: direction,
            preferredTopIndex: lastFocusedTopPaneIndex
        ) else {
            return
        }
        let targetPane = validPanes[nextIdx]
        guard let targetTab = hostTabs.first(where: { $0.id == targetPane.tabId }) else { return }
        markPaneFocused(pane: targetPane, paneIndex: nextIdx, tab: targetTab, focusResponder: true)
    }

    func resolvedDisplayTitle(for shellTab: OrbitMacTerminalTabItem) -> String {
        let liveTitle = OrbitTerminalSurfaceRegistry.shared
            .existingSurface(hostId: shellTab.hostId, terminalId: shellTab.terminalId)?
            .surfaceState.windowTitle
        return OrbitTerminalTabDisplayLogic.displayTitle(
            tabTitle: shellTab.title,
            liveWindowTitle: liveTitle,
            cwd: shellTab.cwd,
            slot: shellTab.slot,
            isCustomRenamed: shellTab.isCustomTitle
        )
    }

    func beginRenamingTab(_ shellTab: OrbitMacTerminalTabItem) {
        selectTab(shellTab)
        renamingTabId = shellTab.id
        let initial = resolvedDisplayTitle(for: shellTab)
        renameInitialDisplayTitle = initial
        renameDraftTitle = initial
        DispatchQueue.main.async {
            renameFieldFocused = true
        }
    }

    func commitTabRename(tabId: String, hostId: String) {
        guard renamingTabId == tabId else { return }
        let trimmed = renameDraftTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let initial = renameInitialDisplayTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        renamingTabId = nil
        renameDraftTitle = ""
        renameInitialDisplayTitle = ""
        guard !trimmed.isEmpty,
              trimmed != initial,
              var tabs = store.ui.terminalTabsByHost[hostId],
              let idx = tabs.firstIndex(where: { $0.id == tabId }) else {
            requestFocusForActiveSurface(hostId: hostId)
            return
        }
        tabs[idx].title = trimmed
        tabs[idx].isCustomTitle = true
        store.ui.terminalTabsByHost[hostId] = tabs
        OrbitTerminalSurfaceRegistry.shared.updateDetachedWindowTitle(
            hostId: hostId,
            terminalId: tabs[idx].terminalId,
            title: "Orbit Terminal — \(trimmed)"
        )
        requestFocusForActiveSurface(hostId: hostId)
    }

    func cancelTabRename() {
        renamingTabId = nil
        renameDraftTitle = ""
        renameInitialDisplayTitle = ""
        requestFocusForActiveSurface(hostId: effectiveHostId)
    }

    func syncTabDetachedFlag(hostId: String, terminalId: String, isDetached: Bool) {
        guard var tabs = store.ui.terminalTabsByHost[hostId],
              let idx = tabs.firstIndex(where: { $0.terminalId == terminalId }),
              tabs[idx].isDetached != isDetached else {
            return
        }
        tabs[idx].isDetached = isDetached
        store.ui.terminalTabsByHost[hostId] = tabs
    }

    func reconcileDetachedFlags(hostId: String) {
        guard var tabs = store.ui.terminalTabsByHost[hostId], !tabs.isEmpty else { return }
        var changed = false
        for idx in tabs.indices {
            let liveDetached = OrbitTerminalSurfaceRegistry.shared.isDetached(
                hostId: hostId,
                terminalId: tabs[idx].terminalId
            )
            if tabs[idx].isDetached != liveDetached {
                tabs[idx].isDetached = liveDetached
                changed = true
            }
        }
        if changed {
            store.ui.terminalTabsByHost[hostId] = tabs
        }
    }

    func syncDetachedSurfacesTheme(palette: OrbitPalette, fontSize: CGFloat, hostId: String) {
        for shellTab in hostTabs {
            if OrbitTerminalSurfaceRegistry.shared.isDetached(hostId: hostId, terminalId: shellTab.terminalId) {
                OrbitTerminalSurfaceRegistry.shared
                    .existingSurface(hostId: hostId, terminalId: shellTab.terminalId)?
                    .applyTheme(palette: palette, fontSize: fontSize)
            }
        }
    }

    func resolvedFocusedTab() -> OrbitMacTerminalTabItem? {
        if let focusedPaneId,
           let entry = currentHostSplitPanes.first(where: { $0.id == focusedPaneId }),
           let matched = hostTabs.first(where: { $0.id == entry.tabId }) {
            return matched
        }
        return activeTab
    }

    func nextAvailableSlot(in tabs: [OrbitMacTerminalTabItem]) -> UInt8? {
        let used = Set(tabs.map(\.slot))
        for candidate in UInt8(1)...UInt8(Self.maxSlots) {
            if !used.contains(candidate) {
                return candidate
            }
        }
        return nil
    }

    func bootstrapTabsIfNeeded(hostId: String) async {
        guard !hostId.isEmpty else { return }
        reconcileDetachedFlags(hostId: hostId)
        var tabs = store.ui.terminalTabsByHost[hostId] ?? []

        if let requestedId = terminalId, !requestedId.isEmpty {
            if let existing = tabs.first(where: { $0.terminalId == requestedId }) {
                selectTab(existing)
                return
            }
            let slot = nextAvailableSlot(in: tabs) ?? 1
            let title = store.fleet.hostDetailsById[hostId]?.terminals
                .first(where: { $0.terminalId == requestedId })?.title
            let cleanTitle = (title?.isEmpty == false ? title : nil) ?? "Shell \(slot)"
            let created = OrbitMacTerminalTabItem(
                hostId: hostId,
                terminalId: requestedId,
                slot: slot,
                title: cleanTitle,
                cwd: effectiveCwd,
                isDetached: OrbitTerminalSurfaceRegistry.shared.isDetached(hostId: hostId, terminalId: requestedId)
            )
            tabs.append(created)
            store.ui.terminalTabsByHost[hostId] = tabs
            selectTab(created)
            return
        }

        if tabs.isEmpty {
            await spawnNewSlotTab(hostId: hostId, addAsSplit: false)
            return
        }

        // When two Inspector split panes both mount `.terminal` with `terminalId == nil`,
        // ensure the secondary pane (`paneSlot > 0`) picks a distinct slot so both panes never fight over one NSView.
        let primaryActiveTermId: String? = (paneSlot > 0) ? store.ui.activeTerminalIdByHost[hostId] : nil
        if let primaryActiveTermId, !primaryActiveTermId.isEmpty {
            if let currentId = activeTabId,
               let current = tabs.first(where: { $0.id == currentId }),
               current.terminalId != primaryActiveTermId {
                requestFocusForActiveSurface(hostId: hostId)
                return
            }
            if let distinct = tabs.first(where: { $0.terminalId != primaryActiveTermId }) {
                selectTab(distinct)
                return
            }
            if tabs.count < Self.maxSlots {
                await spawnNewSlotTab(hostId: hostId, addAsSplit: false)
                return
            }
        }

        if let targetCwd = scopeContext.validCwd, !targetCwd.isEmpty {
            if let current = activeTab,
               tabs.contains(where: { $0.id == current.id }),
               OrbitPathLogic.areCanonicalPathsEqual(current.cwd, targetCwd) {
                requestFocusForActiveSurface(hostId: hostId)
                return
            }
            if let matchingMounted = tabs.first(where: {
                OrbitPathLogic.areCanonicalPathsEqual($0.cwd, targetCwd)
                    && $0.terminalId != primaryActiveTermId
            }) {
                selectTab(matchingMounted)
                return
            }
            let mountedIds = Set(tabs.map(\.terminalId))
            if tabs.count < Self.maxSlots,
               let matchingDaemon = store.fleet.hostDetailsById[hostId]?.terminals.first(where: {
                   !mountedIds.contains($0.terminalId) && OrbitPathLogic.areCanonicalPathsEqual($0.cwd, targetCwd)
               }) {
                attachExistingTerminal(hostId: hostId, summary: matchingDaemon)
                return
            }
            if tabs.count < Self.maxSlots {
                await spawnNewSlotTab(hostId: hostId, addAsSplit: false)
                return
            }
        }

        if activeTabId == nil || !tabs.contains(where: { $0.id == activeTabId }) {
            if let preferred = tabs.first(where: { $0.terminalId != primaryActiveTermId }) ?? tabs.first {
                selectTab(preferred)
            }
        } else {
            requestFocusForActiveSurface(hostId: hostId)
        }
    }

    func spawnNewSlotTab(hostId: String, addAsSplit: Bool) async {
        guard !hostId.isEmpty, !isStartingSlot else { return }
        let existingTabs = store.ui.terminalTabsByHost[hostId] ?? []
        guard let slot = nextAvailableSlot(in: existingTabs) else {
            store.showToast(OrbitL10n.tr("All 8 terminal slots are currently in use"), style: .warning)
            return
        }
        isStartingSlot = true
        defer { isStartingSlot = false }

        let cwd = effectiveCwd
        let ensuredId = await store.ensureTerminalForSlot(hostId: hostId, cwd: cwd, slot: slot)
        let resolvedTermId = (ensuredId?.isEmpty == false ? ensuredId : nil) ?? "slot-\(slot)"
        var tabs = store.ui.terminalTabsByHost[hostId] ?? []
        if let already = tabs.first(where: { $0.terminalId == resolvedTermId || $0.slot == slot }) {
            selectTab(already, addAsSplit: addAsSplit)
            await reconcilePlaceholdersAndMigrateSurfaces(hostId: hostId)
            return
        }
        let item = OrbitMacTerminalTabItem(
            hostId: hostId,
            terminalId: resolvedTermId,
            slot: slot,
            title: "Shell \(slot)",
            cwd: cwd,
            isDetached: OrbitTerminalSurfaceRegistry.shared.isDetached(hostId: hostId, terminalId: resolvedTermId)
        )
        tabs.append(item)
        store.ui.terminalTabsByHost[hostId] = tabs
        if paneSlot == 0 {
            store.ui.activeTerminalIdByHost[hostId] = resolvedTermId
        }
        selectTab(item, addAsSplit: addAsSplit)
        await reconcilePlaceholdersAndMigrateSurfaces(hostId: hostId)
    }

    func attachExistingTerminal(hostId: String, summary: FfiTerminalSummary) {
        var tabs = store.ui.terminalTabsByHost[hostId] ?? []
        if let existing = tabs.first(where: { $0.terminalId == summary.terminalId }) {
            selectTab(existing)
            return
        }
        guard let slot = nextAvailableSlot(in: tabs) else {
            store.showToast(OrbitL10n.tr("All 8 terminal slots are currently in use"), style: .warning)
            return
        }
        let cleanTitle = summary.title.isEmpty ? "Shell \(slot)" : summary.title
        let item = OrbitMacTerminalTabItem(
            hostId: hostId,
            terminalId: summary.terminalId,
            slot: slot,
            title: cleanTitle,
            cwd: summary.cwd,
            isDetached: OrbitTerminalSurfaceRegistry.shared.isDetached(hostId: hostId, terminalId: summary.terminalId)
        )
        tabs.append(item)
        store.ui.terminalTabsByHost[hostId] = tabs
        selectTab(item)

        if let core = store.session?.core {
            let termId = summary.terminalId
            Task {
                await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                    core.attachTerminal(hostId: hostId, terminalId: termId, slot: slot)
                }
            }
        }
    }

    func selectTab(_ shellTab: OrbitMacTerminalTabItem, addAsSplit: Bool = false) {
        let hostId = shellTab.hostId
        activeTabId = shellTab.id
        if paneSlot == 0 {
            store.ui.activeTerminalIdByHost[hostId] = shellTab.terminalId
        }
        var panes = splitPanesByHost[hostId] ?? []
        if addAsSplit && panes.count < Self.maxSplitPanes {
            if panes.isEmpty, let previous = hostTabs.first(where: { $0.id != shellTab.id }) {
                panes.append(OrbitTerminalPaneEntry(id: "pane-\(previous.id)", tabId: previous.id))
            }
            let newPane = OrbitTerminalPaneEntry(id: "pane-\(shellTab.id)-\(UUID().uuidString.prefix(4))", tabId: shellTab.id)
            panes.append(newPane)
            setSplitPanes(panes, for: hostId)
            focusedPaneId = newPane.id
        } else if let existingPane = panes.first(where: { $0.tabId == shellTab.id }) {
            focusedPaneId = existingPane.id
        } else if panes.count <= 1 {
            let single = OrbitTerminalPaneEntry(id: "pane-\(shellTab.id)", tabId: shellTab.id)
            setSplitPanes([single], for: hostId)
            focusedPaneId = single.id
        } else if let focusedId = focusedPaneId,
                  let idx = panes.firstIndex(where: { $0.id == focusedId }) {
            panes[idx].tabId = shellTab.id
            setSplitPanes(panes, for: hostId)
        } else {
            panes[0].tabId = shellTab.id
            setSplitPanes(panes, for: hostId)
            focusedPaneId = panes[0].id
        }
        terminalFocusNonce &+= 1
        OrbitTerminalSurfaceRegistry.shared
            .existingSurface(hostId: hostId, terminalId: shellTab.terminalId)?
            .focusTerminal()
    }

    func closeSplitPane(_ paneId: String) {
        let hostId = effectiveHostId
        var panes = splitPanesByHost[hostId] ?? []
        panes.removeAll { $0.id == paneId }
        setSplitPanes(panes, for: hostId)
        if focusedPaneId == paneId {
            focusedPaneId = panes.first?.id
            if let firstTabId = panes.first?.tabId {
                activeTabId = firstTabId
            }
        }
        requestFocusForActiveSurface(hostId: hostId)
    }

    func detachTabOnly(_ shellTab: OrbitMacTerminalTabItem) {
        let label = resolvedDisplayTitle(for: shellTab)
        OrbitTerminalSurfaceRegistry.shared.closeSurface(hostId: shellTab.hostId, terminalId: shellTab.terminalId)
        removeTabFromLists(shellTab)
        store.showToast(OrbitL10n.fmt("Detached %@ (still running in shim)", label), style: .info)
    }

    func killAndRemoveTab(_ shellTab: OrbitMacTerminalTabItem) async {
        // Reconcile any placeholder `"slot-N"` right before killing so `killTerminalSession` kills the real daemon PTY!
        await reconcilePlaceholdersAndMigrateSurfaces(hostId: shellTab.hostId)
        let latestTab = (store.ui.terminalTabsByHost[shellTab.hostId] ?? [])
            .first(where: { $0.id == shellTab.id }) ?? shellTab
        OrbitTerminalSurfaceRegistry.shared.closeSurface(hostId: latestTab.hostId, terminalId: latestTab.terminalId)
        await store.killTerminalSession(hostId: latestTab.hostId, terminalId: latestTab.terminalId)
        removeTabFromLists(latestTab)
    }

    func removeTabFromLists(_ shellTab: OrbitMacTerminalTabItem) {
        let hostId = shellTab.hostId
        if renamingTabId == shellTab.id {
            cancelTabRename()
        }
        let surfaceKey = OrbitTerminalSurfaceRegistry.shared.surfaceKey(hostId: hostId, terminalId: shellTab.terminalId)
        mountedSurfacesByKey.removeValue(forKey: surfaceKey)
        var tabs = store.ui.terminalTabsByHost[hostId] ?? []
        tabs.removeAll { $0.id == shellTab.id }
        store.ui.terminalTabsByHost[hostId] = tabs
        var panes = splitPanesByHost[hostId] ?? []
        panes.removeAll { $0.tabId == shellTab.id }
        if activeTabId == shellTab.id {
            activeTabId = tabs.first?.id
            if let nextTermId = tabs.first?.terminalId {
                store.ui.activeTerminalIdByHost[hostId] = nextTermId
            } else {
                store.ui.activeTerminalIdByHost.removeValue(forKey: hostId)
            }
        }
        if panes.isEmpty, let next = tabs.first {
            let pane = OrbitTerminalPaneEntry(id: "pane-\(next.id)", tabId: next.id)
            panes = [pane]
            focusedPaneId = pane.id
        }
        setSplitPanes(panes, for: hostId)
        requestFocusForActiveSurface(hostId: hostId)
    }

    func dockBackWindow(hostId: String, terminalId: String) {
        OrbitTerminalSurfaceRegistry.shared.dockBackFromFloatingWindow(hostId: hostId, terminalId: terminalId)
        syncTabDetachedFlag(hostId: hostId, terminalId: terminalId, isDetached: false)
        detachedRefreshNonce &+= 1
        requestFocusForActiveSurface(hostId: hostId)
    }

    func toggleDetachWindow(hostId: String, tab shellTab: OrbitMacTerminalTabItem, palette: OrbitPalette) {
        let isDetached = OrbitTerminalSurfaceRegistry.shared.isDetached(hostId: hostId, terminalId: shellTab.terminalId)
        if isDetached {
            dockBackWindow(hostId: hostId, terminalId: shellTab.terminalId)
        } else {
            let storeRef = store
            let tabStableId = shellTab.id
            OrbitTerminalSurfaceRegistry.shared.detachToFloatingWindow(
                hostId: hostId,
                terminalId: shellTab.terminalId,
                title: "Orbit Terminal — \(resolvedDisplayTitle(for: shellTab))",
                slotFallback: shellTab.slot,
                desktop: store.desktopBridge,
                isDark: palette.isDark,
                fontSize: effectiveFontSize,
                palette: palette,
                preferredSize: preferences.detachedTerminalSize,
                onSizeChanged: { nextSize in
                    preferences.detachedTerminalSize = nextSize
                },
                onReattachRequested: {
                    if var tabs = storeRef.ui.terminalTabsByHost[hostId],
                       let idx = tabs.firstIndex(where: { $0.id == tabStableId }),
                       tabs[idx].isDetached {
                        tabs[idx].isDetached = false
                        storeRef.ui.terminalTabsByHost[hostId] = tabs
                    }
                    detachedRefreshNonce &+= 1
                }
            )
            syncTabDetachedFlag(hostId: hostId, terminalId: shellTab.terminalId, isDetached: true)
            detachedRefreshNonce &+= 1
        }
    }

    func toggleSearch() {
        isSearchOpen.toggle()
        if isSearchOpen {
            DispatchQueue.main.async {
                searchFieldFocused = true
            }
        } else if let focusedTab = resolvedFocusedTab() {
            closeSearchAndRefocusTerminal(hostId: effectiveHostId, tab: focusedTab)
        }
    }

    func adjustZoom(by delta: CGFloat) {
        fontSizeDelta = min(max(fontSizeDelta + delta, -4.0), 10.0)
    }

    func appendSnippetToComposer(_ snippet: String) {
        let trimmed = snippet.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        orbitAppendInspectorTextToComposer("```\n\(trimmed)\n```", store: store)
        store.showToast(OrbitL10n.tr("Sent terminal output to Composer"), style: .success)
    }
}
