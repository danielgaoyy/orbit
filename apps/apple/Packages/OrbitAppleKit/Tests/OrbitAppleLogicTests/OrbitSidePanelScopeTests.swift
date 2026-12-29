#if canImport(os)
import os
#endif
import Observation
import OrbitAppleLogic
import XCTest

final class OrbitSidePanelScopeTests: XCTestCase {
    func testMultiHostSessionIsolationAndTabLifecycle() {
        var model = OrbitSidePanelScopeModel()
        let scopeA = OrbitSessionScopeKey(hostId: "host-mac", agentId: "ag-1")
        let scopeB = OrbitSessionScopeKey(hostId: "host-linux", agentId: "ag-1")

        let reviewTab = OrbitSidePanelTab(id: "review", kind: .review, title: "Review")
        let fileTab = OrbitSidePanelTab(id: "file:main.swift", kind: .fileViewer, title: "main.swift", targetId: "main.swift")

        model.openTab(reviewTab, in: scopeA, nowMs: 100)
        model.openTab(fileTab, in: scopeA, nowMs: 101)

        XCTAssertTrue(model.state(for: scopeA).isOpen)
        XCTAssertEqual(model.state(for: scopeA).tabs.count, 2)
        XCTAssertEqual(model.state(for: scopeA).activeTabId, "file:main.swift")

        // Same agentId on another host remains completely isolated and closed.
        XCTAssertFalse(model.state(for: scopeB).isOpen)
        XCTAssertTrue(model.state(for: scopeB).tabs.isEmpty)

        // Split secondary tab works only for another existing tab.
        model.setSplitSecondaryTab(id: "file:main.swift", in: scopeA, nowMs: 102)
        XCTAssertNil(model.state(for: scopeA).splitSecondaryTabId)
        model.setSplitSecondaryTab(id: "review", in: scopeA, nowMs: 103)
        XCTAssertEqual(model.state(for: scopeA).splitSecondaryTabId, "review")

        // Close active tab -> selects neighbor; close last tab -> closes panel; reopen restores.
        model.closeTab(id: "file:main.swift", in: scopeA, nowMs: 104)
        XCTAssertEqual(model.state(for: scopeA).activeTabId, "review")
        model.closeTab(id: "review", in: scopeA, nowMs: 105)
        XCTAssertFalse(model.state(for: scopeA).isOpen)
        XCTAssertNil(model.state(for: scopeA).splitSecondaryTabId)

        let restored = model.reopenLastClosedTab(in: scopeA, nowMs: 106)
        XCTAssertEqual(restored?.id, "review")
        XCTAssertTrue(model.state(for: scopeA).isOpen)
    }

    func testWidthClampingAndLru100Eviction() {
        XCTAssertEqual(OrbitSidePanelScopeModel.clampWidth(100), OrbitSidePanelScopeModel.minWidth)
        XCTAssertEqual(OrbitSidePanelScopeModel.clampWidth(2000), OrbitSidePanelScopeModel.maxWidth)
        XCTAssertEqual(OrbitSidePanelScopeModel.clampWidth(.nan), OrbitSidePanelScopeModel.defaultWidth)
        // Viewport width of 900pt leaves at least 360pt for Stage -> upper bound 540pt.
        XCTAssertEqual(OrbitSidePanelScopeModel.clampWidth(700, viewportWidth: 900), 540)

        var model = OrbitSidePanelScopeModel()
        for idx in 1...105 {
            let scope = OrbitSessionScopeKey(hostId: "host", agentId: "ag-\(idx)")
            model.openTab(
                OrbitSidePanelTab(id: "t-\(idx)", kind: .review, title: "Review"),
                in: scope,
                nowMs: Int64(idx * 10)
            )
        }
        XCTAssertEqual(model.scopes.count, OrbitSidePanelScopeModel.maxScopes)
        XCTAssertNil(model.scopes[OrbitSessionScopeKey(hostId: "host", agentId: "ag-1")])
        XCTAssertNotNil(model.scopes[OrbitSessionScopeKey(hostId: "host", agentId: "ag-105")])
    }

    @MainActor
    func testObservableSidePanelScopeStorePersistenceAndScopeSwitch() {
        let suiteName = "dev.orbit.tests.sidePanelScope.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)
        defer { defaults?.removePersistentDomain(forName: suiteName) }

        var now: Int64 = 1_000
        let store = OrbitSidePanelScopeStore(
            defaults: defaults,
            persistenceKey: "test.scopes",
            clockMs: {
                now += 10
                return now
            }
        )

        store.setActiveScope(hostId: "host-a", agentId: "agent-1")
        // Repeated setActiveScope with the same scope must remain idempotent without changing timestamp.
        store.openTab(OrbitSidePanelTab(id: "review", kind: .review, title: "Review"))
        let stampAfterOpen = store.activeState.lastAccessedMs
        store.setActiveScope(hostId: "host-a", agentId: "agent-1")
        XCTAssertEqual(store.activeState.lastAccessedMs, stampAfterOpen)

        store.openTab(OrbitSidePanelTab(id: "subagent:sub-1", kind: .subagent, title: "Worker", targetId: "sub-1"))
        store.setWidth(512, viewportWidth: 1200, persistImmediately: true)
        XCTAssertTrue(store.isOpen)
        XCTAssertTrue(store.isActiveScopeOpen)
        XCTAssertEqual(store.activeTab?.id, "subagent:sub-1")
        XCTAssertEqual(store.panelWidth, 512, accuracy: 0.01)

        // Switching to another session produces a clean closed scope with zero state bleed.
        store.setActiveScope(hostId: "host-b", agentId: "agent-1")
        XCTAssertFalse(store.isOpen)
        XCTAssertFalse(store.isActiveScopeOpen)
        XCTAssertTrue(store.tabs.isEmpty)

        // Reloading from UserDefaults restores host-a's exact tabs, active selection, and width.
        let reloaded = OrbitSidePanelScopeStore(defaults: defaults, persistenceKey: "test.scopes")
        reloaded.setActiveScope(hostId: "host-a", agentId: "agent-1")
        XCTAssertTrue(reloaded.isOpen)
        XCTAssertEqual(reloaded.tabs.count, 2)
        XCTAssertEqual(reloaded.activeTab?.id, "subagent:sub-1")
        XCTAssertEqual(reloaded.panelWidth, 512, accuracy: 0.01)

        // Closing active tab restores neighbor and reopenLastClosedTab brings it back.
        reloaded.closeTab(id: "subagent:sub-1")
        XCTAssertEqual(reloaded.activeTab?.id, "review")
        let restored = reloaded.reopenLastClosedTab()
        XCTAssertEqual(restored?.id, "subagent:sub-1")
        XCTAssertEqual(reloaded.activeTab?.id, "subagent:sub-1")
    }

    func testLegacyV1CodableDecodingAndExtendedTabFields() throws {
        // Legacy v1 payload missing userDismissed, unseenTabIDs, splitRatio, and new tab focus/subagent fields.
        let legacyJson = """
        {
          "isOpen": true,
          "tabs": [
            {
              "id": "file:App.swift",
              "kind": "fileViewer",
              "title": "App.swift",
              "targetId": "App.swift",
              "isPinned": false
            }
          ],
          "activeTabId": "file:App.swift",
          "splitSecondaryTabId": null,
          "width": 500,
          "lastAccessedMs": 4200
        }
        """
        let decoded = try JSONDecoder().decode(
            OrbitSidePanelScopeState.self,
            from: Data(legacyJson.utf8)
        )
        XCTAssertTrue(decoded.isOpen)
        XCTAssertFalse(decoded.userDismissed)
        XCTAssertTrue(decoded.unseenTabIDs.isEmpty)
        XCTAssertEqual(decoded.splitRatio, OrbitSidePanelScopeModel.defaultSplitRatio, accuracy: 0.001)
        XCTAssertEqual(decoded.tabs.count, 1)
        XCTAssertNil(decoded.tabs[0].focusLine)
        XCTAssertNil(decoded.tabs[0].focusEndLine)
        XCTAssertNil(decoded.tabs[0].focusColumn)
        XCTAssertEqual(decoded.tabs[0].focusNonce, 0)
        XCTAssertNil(decoded.tabs[0].providerSubagentId)
        XCTAssertNil(decoded.tabs[0].parentAgentId)
        XCTAssertNil(decoded.tabs[0].threadKey)

        // Extended tab + state round-trip encoding/decoding.
        let extendedTab = OrbitSidePanelTab(
            id: "file:Main.swift",
            kind: .fileViewer,
            title: "Main.swift",
            targetId: "Sources/Main.swift",
            isPinned: true,
            focusLine: 42,
            focusEndLine: 48,
            focusColumn: 9,
            focusNonce: 7,
            providerSubagentId: "psub_1",
            parentAgentId: "ag_root",
            threadKey: "btw_thread_1"
        )
        let extendedState = OrbitSidePanelScopeState(
            isOpen: false,
            tabs: [extendedTab],
            activeTabId: extendedTab.id,
            width: 520,
            lastAccessedMs: 9999,
            userDismissed: true,
            unseenTabIDs: ["file:Main.swift"],
            splitRatio: 0.65
        )
        let data = try JSONEncoder().encode(extendedState)
        let roundTripped = try JSONDecoder().decode(OrbitSidePanelScopeState.self, from: data)
        XCTAssertEqual(roundTripped, extendedState)
        XCTAssertEqual(roundTripped.tabs[0].focusLine, 42)
        XCTAssertEqual(roundTripped.tabs[0].focusEndLine, 48)
        XCTAssertEqual(roundTripped.tabs[0].focusColumn, 9)
        XCTAssertEqual(roundTripped.tabs[0].focusNonce, 7)
        XCTAssertEqual(roundTripped.tabs[0].providerSubagentId, "psub_1")
        XCTAssertEqual(roundTripped.tabs[0].parentAgentId, "ag_root")
        XCTAssertEqual(roundTripped.tabs[0].threadKey, "btw_thread_1")
    }

    @MainActor
    func testAutoOpenRespectsUserDismissedTracksUnseenAndClearsOnOpen() {
        let store = OrbitSidePanelScopeStore(defaults: nil)
        store.setActiveScope(hostId: "h1", agentId: "ag-1")

        // User opens a tab, then explicitly dismisses the panel.
        store.openTab(OrbitSidePanelTab(id: "review", kind: .review, title: "Review"), source: .user)
        XCTAssertTrue(store.isOpen)
        XCTAssertFalse(store.userDismissed)

        store.setOpen(false)
        XCTAssertFalse(store.isOpen)
        XCTAssertTrue(store.userDismissed)

        // Programmatic auto-open while dismissed must NOT force the panel open; adds to unseenTabIDs instead.
        store.openTab(
            OrbitSidePanelTab(id: "subagent:s1", kind: .subagent, title: "Worker", targetId: "s1"),
            source: .auto
        )
        XCTAssertFalse(store.isOpen)
        XCTAssertFalse(store.isActiveScopeOpen)
        XCTAssertEqual(store.tabs.count, 2)
        XCTAssertTrue(store.unseenTabIDs.contains("subagent:s1"))

        store.markAllTabsSeen()
        XCTAssertTrue(store.unseenTabIDs.isEmpty)

        // Another auto-open records unseen again; opening panel clears unseen and resets userDismissed.
        store.openTab(
            OrbitSidePanelTab(id: "artifacts", kind: .artifacts, title: "Artifacts"),
            source: .auto
        )
        XCTAssertFalse(store.isOpen)
        XCTAssertEqual(store.unseenTabIDs, ["artifacts"])

        store.setOpen(true)
        XCTAssertTrue(store.isOpen)
        XCTAssertFalse(store.userDismissed)
        XCTAssertTrue(store.unseenTabIDs.isEmpty)

        // Auto-open while panel is already open adds tab in background without stealing active focus.
        let activeBefore = store.activeTab?.id
        store.openTab(
            OrbitSidePanelTab(id: "terminal", kind: .terminal, title: "Terminal"),
            source: .auto
        )
        XCTAssertEqual(store.activeTab?.id, activeBefore)
        XCTAssertTrue(store.unseenTabIDs.contains("terminal"))

        store.selectTab(id: "terminal")
        XCTAssertEqual(store.activeTab?.id, "terminal")
        XCTAssertFalse(store.unseenTabIDs.contains("terminal"))
    }

    @MainActor
    func testDraftPromotionOptimisticRemapDropAndSubagentPruning() {
        let store = OrbitSidePanelScopeStore(defaults: nil)
        let draftScope = store.draftScopeKey(hostId: "h1")
        XCTAssertEqual(draftScope.agentId, "__draft__")
        XCTAssertTrue(draftScope.isDraftScope)

        store.setActiveScope(hostId: draftScope.hostId, agentId: draftScope.agentId)
        store.openTab(OrbitSidePanelTab(id: "files", kind: .files, title: "Files"))
        store.setSplitRatio(0.62)

        // Promote draft scope to optimistic agent ID.
        store.promoteDraftScope(hostId: "h1", toAgentId: "opt_42")
        XCTAssertEqual(store.activeScope, OrbitSessionScopeKey(hostId: "h1", agentId: "opt_42"))
        XCTAssertTrue(store.isOpen)
        XCTAssertEqual(store.tabs.map(\.id), ["files"])
        XCTAssertEqual(store.splitRatio, 0.62, accuracy: 0.001)
        XCTAssertTrue(store.state(for: draftScope).tabs.isEmpty)

        // Add optimistic subagent tab, then remap both root and child IDs.
        store.openTab(
            OrbitSidePanelTab(
                id: "subagent:opt_child",
                kind: .subagent,
                title: "Researcher",
                targetId: "opt_child",
                parentAgentId: "opt_42"
            )
        )
        store.remapOptimisticScope(hostId: "h1", oldAgentId: "opt_42", newAgentId: "ag_real")
        store.remapOptimisticScope(hostId: "h1", oldAgentId: "opt_child", newAgentId: "ag_child")

        let realScope = OrbitSessionScopeKey(hostId: "h1", agentId: "ag_real")
        XCTAssertEqual(store.activeScope, realScope)
        XCTAssertEqual(store.tabs.count, 2)
        XCTAssertEqual(store.activeTab?.id, "subagent:ag_child")
        XCTAssertEqual(store.activeTab?.targetId, "ag_child")
        XCTAssertEqual(store.activeTab?.parentAgentId, "ag_real")

        // Prune subagent tab without marking userDismissed.
        store.removeSubagentTabs(hostId: "h1", agentId: "ag_child")
        XCTAssertEqual(store.tabs.map(\.id), ["files"])
        XCTAssertEqual(store.activeTab?.id, "files")
        XCTAssertFalse(store.userDismissed)

        // Dropping another scope also prunes peer tabs targeting that dropped agent.
        let peerScope = OrbitSessionScopeKey(hostId: "h1", agentId: "ag_peer")
        store.openTab(
            OrbitSidePanelTab(id: "peer:ag_peer", kind: .peerSplit, title: "Peer", targetId: "ag_peer")
        )
        store.openTab(OrbitSidePanelTab(id: "review", kind: .review, title: "Review"), in: peerScope)
        store.dropScope(peerScope)
        XCTAssertTrue(store.state(for: peerScope).tabs.isEmpty)
        XCTAssertFalse(store.tabs.contains(where: { $0.id == "peer:ag_peer" }))
    }

    @MainActor
    func testReorderTabsSplitRatioClampingAndDeadClosedTabPruning() {
        let store = OrbitSidePanelScopeStore(defaults: nil)
        store.setActiveScope(hostId: "h1", agentId: "ag-1")

        store.openTab(OrbitSidePanelTab(id: "a", kind: .review, title: "A"))
        store.openTab(OrbitSidePanelTab(id: "b", kind: .files, title: "B"))
        store.openTab(OrbitSidePanelTab(id: "c", kind: .terminal, title: "C"))
        XCTAssertEqual(store.tabs.map(\.id), ["a", "b", "c"])

        store.reorderTabs(sourceId: "c", targetId: "a", insertAfter: false)
        XCTAssertEqual(store.tabs.map(\.id), ["c", "a", "b"])

        store.reorderTabs(sourceId: "c", targetId: "b", insertAfter: true)
        XCTAssertEqual(store.tabs.map(\.id), ["a", "b", "c"])

        // Split ratio clamps strictly to 0.25...0.75 (and recovers from NaN/infinity).
        store.setSplitRatio(0.05)
        XCTAssertEqual(store.splitRatio, 0.25, accuracy: 0.001)
        store.setSplitRatio(0.95)
        XCTAssertEqual(store.splitRatio, 0.75, accuracy: 0.001)
        store.setSplitRatio(.nan)
        XCTAssertEqual(store.splitRatio, 0.50, accuracy: 0.001)

        // Close tabs and reopen with dead-target filtering.
        store.openTab(OrbitSidePanelTab(id: "subagent:dead1", kind: .subagent, title: "Dead 1", targetId: "dead1"))
        store.openTab(OrbitSidePanelTab(id: "subagent:dead2", kind: .subagent, title: "Dead 2", targetId: "dead2"))
        store.closeTab(id: "b")
        store.closeTab(id: "subagent:dead1")
        store.closeTab(id: "subagent:dead2")

        let restored = store.reopenLastClosedTab { tab in
            tab.kind != .subagent
        }
        XCTAssertEqual(restored?.id, "b")
        // Dead entries were pruned; stack is now empty.
        XCTAssertNil(store.reopenLastClosedTab())
    }

    @MainActor
    func testGlobalPanelWidthPinningBatchCloseMruAndZeroFlashScopeSwitch() {
        let suiteName = "dev.orbit.tests.sidePanelScope.v2.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)
        defer { defaults?.removePersistentDomain(forName: suiteName) }

        let store = OrbitSidePanelScopeStore(defaults: defaults, persistenceKey: "test.scopes.v2")
        store.setActiveScope(hostId: "h1", agentId: "ag-1")

        // Global width up to 1400pt persists across sessions and reloads cleanly.
        XCTAssertEqual(OrbitSidePanelScopeModel.maxWidth, 1400)
        store.setWidth(1120, persistImmediately: true)
        XCTAssertEqual(store.panelWidth, 1120, accuracy: 0.01)

        // Open 4 tabs with explicit hostId/cwd and transient focusLine.
        store.openTab(OrbitSidePanelTab(id: "t1", kind: .review, title: "Review", hostId: "h1", cwd: "/repo"))
        store.openTab(OrbitSidePanelTab(id: "t2", kind: .files, title: "Files", hostId: "h1", cwd: "/repo"))
        store.openTab(OrbitSidePanelTab(
            id: "t3",
            kind: .fileViewer,
            title: "App.swift",
            targetId: "App.swift",
            focusLine: 88,
            focusEndLine: 92,
            focusColumn: 4,
            focusNonce: 9,
            hostId: "h1",
            cwd: "/repo"
        ))
        store.openTab(OrbitSidePanelTab(id: "t4", kind: .terminal, title: "Terminal", hostId: "h1", cwd: "/repo"))
        XCTAssertFalse(store.lastOpenTransitionWasScopeSwitch)

        // Pin `t3` -> moves to leading pinned prefix and stays protected during batch closes.
        store.togglePinTab(id: "t3")
        XCTAssertEqual(store.tabs.first?.id, "t3")
        XCTAssertTrue(store.tabs.first?.isPinned == true)

        // MRU fallback: select t2, then t4 -> closing t4 returns to t2 (MRU).
        store.selectTab(id: "t2")
        store.selectTab(id: "t4")
        store.closeTab(id: "t4")
        XCTAssertEqual(store.activeTab?.id, "t2")

        // Step active tab wraps cleanly forward & backward.
        let steppedNext = store.stepActiveTab(delta: 1)
        XCTAssertNotNil(steppedNext)
        let steppedPrev = store.stepActiveTab(delta: -1)
        XCTAssertEqual(steppedPrev?.id, "t2")

        // Close tabs to right / close others / close all unpinned preserve pinned tabs.
        store.openTab(OrbitSidePanelTab(id: "t5", kind: .browser, title: "Browser"))
        store.closeTabsToRight(ofId: "t2")
        XCTAssertFalse(store.tabs.contains(where: { $0.id == "t5" }))
        store.closeAllUnpinnedTabs()
        XCTAssertEqual(store.tabs.map(\.id), ["t3"])
        XCTAssertTrue(store.isOpen)

        // Zero-flash scope switch: switching to closed scope marks `lastOpenTransitionWasScopeSwitch == true`.
        let nonceBefore = store.scopeSwitchNonce
        store.setActiveScope(hostId: "h1", agentId: "ag-2")
        XCTAssertEqual(store.scopeSwitchNonce, nonceBefore + 1)
        XCTAssertFalse(store.isActiveScopeOpen)
        XCTAssertTrue(store.lastOpenTransitionWasScopeSwitch)
        // Global panelWidth remains consistent in the new scope!
        XCTAssertEqual(store.panelWidth, 1120, accuracy: 0.01)

        // Persistence strips transient focusLine/focusNonce so cold restart never replays stale jumps.
        store.persist()
        let reloaded = OrbitSidePanelScopeStore(defaults: defaults, persistenceKey: "test.scopes.v2")
        XCTAssertEqual(reloaded.panelWidth, 1120, accuracy: 0.01)
        reloaded.setActiveScope(hostId: "h1", agentId: "ag-1")
        XCTAssertEqual(reloaded.tabs.first?.id, "t3")
        XCTAssertEqual(reloaded.tabs.first?.hostId, "h1")
        XCTAssertEqual(reloaded.tabs.first?.cwd, "/repo")
        XCTAssertNil(reloaded.tabs.first?.focusLine)
        XCTAssertNil(reloaded.tabs.first?.focusEndLine)
        XCTAssertNil(reloaded.tabs.first?.focusColumn)
        XCTAssertEqual(reloaded.tabs.first?.focusNonce, 0)
    }

    @MainActor
    func testPromoteDraftScopeUpdatesWorkspaceScopedTabCwdsWhilePreservingAbsolutePathsAndTrailingSpaces() {
        let store = OrbitSidePanelScopeStore(defaults: nil)
        let draftScope = store.draftScopeKey(hostId: "h1")
        store.setActiveScope(hostId: draftScope.hostId, agentId: draftScope.agentId)

        let baseCwd = "/Users/jess/Code/orbit"
        let worktreeCwd = "/Users/jess/Code/orbit-wt-trailing "

        store.openTab(OrbitSidePanelTab(id: "files", kind: .files, title: "Files", cwd: baseCwd))
        store.openTab(OrbitSidePanelTab(id: "review", kind: .review, title: "Review", cwd: baseCwd))
        store.openTab(OrbitSidePanelTab(id: "term:1", kind: .terminal, title: "Terminal", cwd: baseCwd))
        store.openTab(
            OrbitSidePanelTab(
                id: "fileViewer:Sources/App.swift",
                kind: .fileViewer,
                title: "App.swift",
                targetId: "Sources/App.swift",
                cwd: baseCwd
            )
        )
        store.openTab(
            OrbitSidePanelTab(
                id: "fileViewer:/etc/hosts",
                kind: .fileViewer,
                title: "hosts",
                targetId: "/etc/hosts",
                cwd: baseCwd
            )
        )
        store.openTab(
            OrbitSidePanelTab(
                id: "browser:docs",
                kind: .browser,
                title: "Docs",
                targetId: "https://example.com",
                cwd: baseCwd
            )
        )

        // Close `term:1` before promotion to verify closed-tab history (`⌘⇧T`) also retargets its cwd.
        store.closeTab(id: "term:1")

        store.promoteDraftScope(hostId: "h1", toAgentId: "opt_wt_1", newCwd: worktreeCwd)
        let promotedTabs = Dictionary(uniqueKeysWithValues: store.tabs.map { ($0.id, $0) })
        XCTAssertEqual(promotedTabs["files"]?.cwd, worktreeCwd)
        XCTAssertEqual(promotedTabs["review"]?.cwd, worktreeCwd)
        XCTAssertEqual(promotedTabs["fileViewer:Sources/App.swift"]?.cwd, worktreeCwd)
        XCTAssertEqual(promotedTabs["fileViewer:/etc/hosts"]?.cwd, baseCwd)
        XCTAssertEqual(promotedTabs["browser:docs"]?.cwd, baseCwd)

        let reopenedTerminal = store.reopenLastClosedTab()
        XCTAssertEqual(reopenedTerminal?.id, "term:1")
        XCTAssertEqual(reopenedTerminal?.cwd, worktreeCwd)
    }

    @MainActor
    func testPinnedOrderGuardUserBackgroundOpenMruCleanupAndCrossHostRemoveSubagentTabs() {
        let store = OrbitSidePanelScopeStore(defaults: nil)
        store.setActiveScope(hostId: "host-a", agentId: "ag-root")

        // 1. Pinned-order guard: `reorderTabs` must NEVER place an unpinned tab before a pinned tab.
        store.openTab(OrbitSidePanelTab(id: "pinned-1", kind: .review, title: "Review", isPinned: true))
        store.openTab(OrbitSidePanelTab(id: "pinned-2", kind: .files, title: "Files", isPinned: true))
        store.openTab(OrbitSidePanelTab(id: "unpinned-1", kind: .terminal, title: "Term 1"))
        store.openTab(OrbitSidePanelTab(id: "unpinned-2", kind: .browser, title: "Docs"))
        XCTAssertEqual(store.tabs.map(\.id), ["pinned-1", "pinned-2", "unpinned-1", "unpinned-2"])

        store.reorderTabs(sourceId: "unpinned-2", targetId: "pinned-1", insertAfter: false)
        XCTAssertEqual(
            Array(store.tabs.prefix(2).map(\.id)),
            ["pinned-1", "pinned-2"],
            "Unpinned tab must never land before pinned tabs"
        )
        XCTAssertEqual(store.tabs.map(\.id), ["pinned-1", "pinned-2", "unpinned-2", "unpinned-1"])

        // Pinned tab dragged past unpinned tab clamps inside the pinned prefix.
        store.reorderTabs(sourceId: "pinned-1", targetId: "unpinned-1", insertAfter: true)
        XCTAssertEqual(store.tabs.map(\.id), ["pinned-2", "pinned-1", "unpinned-2", "unpinned-1"])

        // 2. `activate: false` honored even when `source == .user` (e.g., Cmd+Click background tab open).
        store.selectTab(id: "pinned-2")
        XCTAssertEqual(store.activeTab?.id, "pinned-2")
        store.openTab(
            OrbitSidePanelTab(id: "bg-file", kind: .fileViewer, title: "Main.swift", targetId: "Main.swift"),
            source: .user,
            activate: false
        )
        XCTAssertTrue(store.isOpen)
        XCTAssertEqual(store.activeTab?.id, "pinned-2", "User background open (activate: false) must preserve active tab")
        XCTAssertTrue(store.tabs.contains(where: { $0.id == "bg-file" }))

        // 3. `mruTabIds` remaps optimistic subagent IDs cleanly and strips removed subagent IDs.
        store.openTab(
            OrbitSidePanelTab(id: "subagent:opt_worker", kind: .subagent, title: "Worker", targetId: "opt_worker")
        )
        XCTAssertEqual(store.activeState.mruTabIds.first, "subagent:opt_worker")
        store.remapOptimisticScope(hostId: "host-a", oldAgentId: "opt_worker", newAgentId: "ag_worker")
        XCTAssertFalse(store.activeState.mruTabIds.contains("subagent:opt_worker"))
        XCTAssertTrue(store.activeState.mruTabIds.contains("subagent:ag_worker"))

        // 4. Cross-host `removeSubagentTabs` checks `(tab.hostId ?? scope.hostId) == cleanHost`.
        store.openTab(
            OrbitSidePanelTab(
                id: "peer:ag_worker",
                kind: .peerSplit,
                title: "Remote Peer",
                targetId: "ag_worker",
                hostId: "host-b"
            )
        )
        // Removing `ag_worker` on `host-a` removes ONLY `host-a`'s subagent tab and keeps `host-b`'s peer tab!
        store.removeSubagentTabs(hostId: "host-a", agentId: "ag_worker")
        XCTAssertFalse(store.tabs.contains(where: { $0.id == "subagent:ag_worker" }))
        XCTAssertFalse(store.activeState.mruTabIds.contains("subagent:ag_worker"))
        XCTAssertTrue(
            store.tabs.contains(where: { $0.id == "peer:ag_worker" && $0.hostId == "host-b" }),
            "Cross-host peer tab on host-b must not be deleted when pruning host-a"
        )

        // Removing `ag_worker` on `host-b` finds and removes the cross-host tab hosted inside `host-a`'s scope!
        store.removeSubagentTabs(hostId: "host-b", agentId: "ag_worker")
        XCTAssertFalse(store.tabs.contains(where: { $0.id == "peer:ag_worker" }))
        XCTAssertFalse(store.activeState.mruTabIds.contains("peer:ag_worker"))
    }

    @MainActor
    func testSetActiveScopeSkipsModelObservationWhenTargetHasNoPersistedState() {
        let store = OrbitSidePanelScopeStore(defaults: nil)
        store.setActiveScope(hostId: "host-a", agentId: "ag-1")
        let initialNonce = store.scopeSwitchNonce

        let modelInvalidations = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = store.model
        } onChange: {
            modelInvalidations.withLock { $0 += 1 }
        }

        // Switching to a conversation with no persisted side-panel tabs must NOT mutate `model`
        // (avoiding spurious `@Observable` fan-out across side-panel observers on every switch).
        store.setActiveScope(hostId: "host-a", agentId: "ag-2")
        XCTAssertEqual(store.activeScope, OrbitSessionScopeKey(hostId: "host-a", agentId: "ag-2"))
        XCTAssertEqual(store.scopeSwitchNonce, initialNonce + 1)
        XCTAssertEqual(
            modelInvalidations.withLock { $0 },
            0,
            "Switching to a scope without side-panel state must not fire model invalidation"
        )
        XCTAssertFalse(store.isActiveScopeOpen)

        // Switching to a scope that DOES have persisted state still updates its LRU touch timestamp.
        store.openTab(
            OrbitSidePanelTab(id: "review", kind: .review, title: "Review"),
            in: OrbitSessionScopeKey(hostId: "host-a", agentId: "ag-3")
        )
        let persistedInvalidations = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = store.model
        } onChange: {
            persistedInvalidations.withLock { $0 += 1 }
        }
        store.setActiveScope(hostId: "host-a", agentId: "ag-3")
        XCTAssertTrue(store.isActiveScopeOpen)
        XCTAssertEqual(
            persistedInvalidations.withLock { $0 },
            1,
            "Switching to a scope with persisted tabs must still refresh LRU touch"
        )
    }
}
