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
        XCTAssertEqual(store.activeTab?.id, "subagent:sub-1")
        XCTAssertEqual(store.panelWidth, 512, accuracy: 0.01)

        // Switching to another session produces a clean closed scope with zero state bleed.
        store.setActiveScope(hostId: "host-b", agentId: "agent-1")
        XCTAssertFalse(store.isOpen)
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
}
