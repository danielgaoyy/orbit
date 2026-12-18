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
}
