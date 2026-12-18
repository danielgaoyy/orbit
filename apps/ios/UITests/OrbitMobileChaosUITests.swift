import XCTest
import Foundation

final class OrbitMobileChaosUITests: XCTestCase {
    private static let chaosInfoPath = "/tmp/orbit-ios-chaos-daemon/chaos_info.json"
    private static let screenshotDir = "/tmp/orbit-ios-chaos-screenshots"
    private static let probeDir = "/tmp/orbit-ios-chaos-probe"

    struct ChaosInfo: Decodable {
        let pairing_uri_proxied: String
        let pairing_uri_direct: String
        let host_id: String
        let latency_ms: Int
        let seeded: [String: Int]
    }

    struct ProbeSummary {
        var totalEvents = 0
        var mainThreadFFICount = 0
        var mainThreadFFIMaxMs: Double = 0
        var mainThreadFFILabels: [String: Int] = [:]
        var hitchCount = 0
        var hangCount = 0
        var coldLaunchHangCount = 0
        var interactiveHangCount = 0
        var steadyStateHangCount = 0
        var freezeCount = 0
        var inFlightStallCount = 0
        var maxStallMs: Double = 0
        var maxFrameMs: Double = 0
        var droppedFrameTotal = 0
        var agentSelectToTurnsMs: [Double] = []
    }

    private var strictGates: Bool {
        ProcessInfo.processInfo.environment["ORBIT_STRICT_GATES"] == "1"
    }

    override func setUpWithError() throws {
        continueAfterFailure = true
        try FileManager.default.createDirectory(atPath: Self.screenshotDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: Self.probeDir, withIntermediateDirectories: true)
    }

    private func loadChaosInfo() throws -> ChaosInfo {
        let url = URL(fileURLWithPath: Self.chaosInfoPath)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("chaos_info.json not found at \(Self.chaosInfoPath); start chaos_env.py first")
        }
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(ChaosInfo.self, from: data)
    }

    @discardableResult
    private func launchOrbit(
        testName: String,
        pairUri: String,
        selectAgentId: String? = nil,
        resetData: Bool = true
    ) -> (app: XCUIApplication, probePath: String) {
        let probePath = "\(Self.probeDir)/\(testName).jsonl"
        try? FileManager.default.removeItem(atPath: probePath)

        let app = XCUIApplication()
        var args: [String] = []
        if resetData {
            args.append("-orbitResetData")
        }
        args.append(contentsOf: ["-orbitPairUri", pairUri])
        if let selectAgentId {
            args.append(contentsOf: ["-orbitSelectAgent", selectAgentId])
        }
        args.append(contentsOf: ["-orbitPerfProbe", probePath])
        app.launchArguments = args
        app.launch()
        return (app, probePath)
    }

    private func captureScreenshot(name: String) {
        let data = XCUIScreen.main.screenshot().pngRepresentation
        let url = URL(fileURLWithPath: "\(Self.screenshotDir)/\(name).png")
        try? data.write(to: url)
    }

    private func waitForElement(_ element: XCUIElement, timeout: TimeInterval = 25) -> Bool {
        element.waitForExistence(timeout: timeout)
    }

    private func isSidebarContentVisible(_ app: XCUIApplication) -> Bool {
        let predicate = NSPredicate(format: "identifier BEGINSWITH 'orbit.drawer.agent.'")
        let anyAgentRow = app.buttons.matching(predicate).firstMatch
        return anyAgentRow.exists && anyAgentRow.isHittable
    }

    private func openDrawer(_ app: XCUIApplication) -> Bool {
        // On expanded iPad layouts, the persistent sidebar may already be mounted and visible.
        if isSidebarContentVisible(app) {
            return true
        }
        let btn = app.buttons["Toggle Fleet Sidebar"].firstMatch
        if btn.waitForExistence(timeout: 5) && btn.isHittable {
            btn.tap()
            usleep(350_000)
            return true
        }
        // Fallback edge swipe anchored inside the leading 32pt safe edge (works across compact,
        // iPhone Duo Book, and collapsed-sidebar expanded layouts without hitting the right pane).
        let frame = app.frame
        let edgeOffset = frame.width > 0 ? min(0.03, max(0.008, 12.0 / frame.width)) : 0.02
        let dragEndOffset = frame.width >= 580 ? 0.42 : 0.72
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: edgeOffset, dy: 0.45))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: dragEndOffset, dy: 0.45))
        start.press(forDuration: 0.02, thenDragTo: end)
        usleep(350_000)
        return true
    }

    private func closeDrawerIfNeeded(_ app: XCUIApplication) {
        // Prefer the accessible drawer scrim button exposed by `CompactDrawerTransition` so
        // wide iPad / iPhone Duo layouts never accidentally tap an inline right inspector.
        let closeScrim = app.buttons["Close Sidebar"].firstMatch
        if closeScrim.exists && closeScrim.isHittable {
            closeScrim.tap()
            usleep(250_000)
            return
        }
        // If persistent sidebar is docked on expanded viewports or overlay drawer is not visible
        // (e.g. Duo Book with inline right inspector), do NOT fall back to tapping the trailing edge.
        guard app.frame.width < 960, isSidebarContentVisible(app) else {
            return
        }
        let rightTap = app.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5))
        rightTap.tap()
        usleep(250_000)
    }

    private func selectAgentFromDrawer(_ app: XCUIApplication, agentId: String) -> Bool {
        let row = app.buttons["orbit.drawer.agent.\(agentId)"].firstMatch
        if row.waitForExistence(timeout: 1.5) {
            row.tap()
            return true
        }
        let showMorePredicate = NSPredicate(format: "label BEGINSWITH 'Show ' AND label CONTAINS 'more'")
        let showMore = app.buttons.matching(showMorePredicate).firstMatch
        if showMore.exists && showMore.isHittable {
            showMore.tap()
            usleep(220_000)
            if row.waitForExistence(timeout: 1.5) {
                row.tap()
                return true
            }
        }
        // Scroll drawer list if needed
        let scroll = app.scrollViews.firstMatch
        for _ in 0..<2 {
            scroll.swipeUp(velocity: .fast)
            if showMore.exists && showMore.isHittable {
                showMore.tap()
                usleep(220_000)
            }
            if row.waitForExistence(timeout: 1.5) {
                row.tap()
                return true
            }
        }
        return false
    }

    private func parseProbe(at path: String) -> ProbeSummary {
        var summary = ProbeSummary()
        guard let raw = try? String(contentsOfFile: path, encoding: .utf8) else {
            return summary
        }
        var activeSelectStartMs: Double?
        var activeSelectAgent: String?
        var firstStageRenderedMs: Double?
        var firstComposerFocusMs: Double?
        var firstWkWebViewInitMs: Double?
        var parsedEvents: [(tMs: Double, event: String, obj: [String: Any])] = []

        for line in raw.split(separator: "\n") {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let event = obj["event"] as? String else {
                continue
            }
            summary.totalEvents += 1
            let tMs = obj["t_ms"] as? Double ?? 0
            parsedEvents.append((tMs: tMs, event: event, obj: obj))

            if event == "stage_turns_applied",
               (obj["turns_count"] as? Int ?? 0) > 0,
               firstStageRenderedMs == nil {
                firstStageRenderedMs = tMs
            } else if event == "composer_focus_begin", firstComposerFocusMs == nil {
                firstComposerFocusMs = tMs
            } else if event == "wkwebview_init", firstWkWebViewInitMs == nil {
                firstWkWebViewInitMs = tMs
            }
        }

        let steadyStateStartMs: Double? = firstStageRenderedMs.map {
            max($0 + 1500.0, (firstWkWebViewInitMs ?? 0) + 350.0)
        }
        var usedKeyboardWarmupBudget = false
        for (tMs, event, obj) in parsedEvents {
            switch event {
            case "main_thread_ffi":
                let dur = obj["duration_ms"] as? Double ?? 0
                let label = obj["label"] as? String ?? "unknown"
                summary.mainThreadFFICount += 1
                summary.mainThreadFFIMaxMs = max(summary.mainThreadFFIMaxMs, dur)
                summary.mainThreadFFILabels[label, default: 0] += 1
            case "hitch":
                let dur = obj["duration_ms"] as? Double ?? 0
                summary.hitchCount += 1
                summary.maxStallMs = max(summary.maxStallMs, dur)
            case "hang":
                let dur = obj["duration_ms"] as? Double ?? 0
                summary.hangCount += 1
                let renderedAt = firstStageRenderedMs
                if let renderedAt, tMs >= renderedAt {
                    summary.interactiveHangCount += 1
                } else {
                    summary.coldLaunchHangCount += 1
                }
                if let steadyStart = steadyStateStartMs, tMs > steadyStart {
                    let isColdKeyboardWarmup: Bool = {
                        guard !usedKeyboardWarmupBudget, let focusMs = firstComposerFocusMs else {
                            return false
                        }
                        return tMs >= focusMs && tMs < focusMs + 350.0
                    }()
                    if isColdKeyboardWarmup {
                        usedKeyboardWarmupBudget = true
                    } else {
                        summary.steadyStateHangCount += 1
                    }
                }
                summary.maxStallMs = max(summary.maxStallMs, dur)
            case "freeze":
                let dur = obj["duration_ms"] as? Double ?? 0
                summary.freezeCount += 1
                summary.maxStallMs = max(summary.maxStallMs, dur)
            case "in_flight_stall":
                let dur = obj["stalled_ms"] as? Double ?? 0
                summary.inFlightStallCount += 1
                summary.maxStallMs = max(summary.maxStallMs, dur)
            case "frame_summary":
                let dropped = obj["dropped_frames"] as? Int ?? 0
                let maxMs = obj["max_frame_ms"] as? Double ?? 0
                summary.droppedFrameTotal += dropped
                summary.maxFrameMs = max(summary.maxFrameMs, maxMs)
            case "select_agent_start":
                activeSelectStartMs = tMs
                activeSelectAgent = obj["agent_id"] as? String
            case "stage_turns_applied":
                let turns = obj["turns_count"] as? Int ?? 0
                let aid = obj["agent_id"] as? String
                if turns > 0 {
                    if let start = activeSelectStartMs, activeSelectAgent == nil || activeSelectAgent == aid {
                        summary.agentSelectToTurnsMs.append(max(0, tMs - start))
                        activeSelectStartMs = nil
                    }
                }
            default:
                break
            }
        }
        return summary
    }

    private func reportProbe(_ summary: ProbeSummary, testName: String, extra: String = "") {
        let sortedLabels = summary.mainThreadFFILabels
            .sorted { $0.value > $1.value }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: ", ")
        let msg = """
        [PERF SUMMARY \(testName)]
          events=\(summary.totalEvents)
          main_thread_ffi=\(summary.mainThreadFFICount) (max=\(String(format: "%.1f", summary.mainThreadFFIMaxMs))ms) [\(sortedLabels)]
          hitches=\(summary.hitchCount) hangs=\(summary.hangCount) (cold=\(summary.coldLaunchHangCount), interactive=\(summary.interactiveHangCount), steady=\(summary.steadyStateHangCount)) freezes=\(summary.freezeCount) in_flight_stalls=\(summary.inFlightStallCount) max_stall=\(String(format: "%.1f", summary.maxStallMs))ms
          dropped_frames=\(summary.droppedFrameTotal) max_frame=\(String(format: "%.1f", summary.maxFrameMs))ms
          select_to_turns_ms=\(summary.agentSelectToTurnsMs.map { String(format: "%.1f", $0) })
          \(extra)
        """
        print(msg)
        let summaryURL = URL(fileURLWithPath: "\(Self.probeDir)/\(testName).summary.txt")
        try? msg.write(to: summaryURL, atomically: true, encoding: .utf8)
    }

    // MARK: - Chaos Test 1: Mega Session Load & Rapid Switching

    func testMegaSessionLoadAndRapidSwitching() throws {
        let info = try loadChaosInfo()
        let t0 = CFAbsoluteTimeGetCurrent()
        let (app, probePath) = launchOrbit(
            testName: "testMegaSessionLoadAndRapidSwitching",
            pairUri: info.pairing_uri_proxied,
            selectAgentId: "ag_chaos_mega_3000"
        )

        let stageScroll = app.scrollViews["orbit.stage.scrollView"].firstMatch
        let loaded = waitForElement(stageScroll, timeout: 30)
        let wallLoadMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        XCTAssertTrue(loaded, "Mega 3000 stage scrollView failed to render within 30s")
        captureScreenshot(name: "t1_01_mega3000_loaded")

        var candidates = ["ag_chaos_mega_1800", "ag_chaos_stale_3200", "ag_chaos_stream_live", "ag_chaos_mega_3000"]
        if let realKey = info.seeded.keys.first(where: { $0.hasPrefix("real_copy_") }) {
            candidates.insert(realKey, at: 1)
        }

        var switchesSucceeded = 0
        for i in 0..<12 {
            let target = candidates[i % candidates.count]
            _ = openDrawer(app)
            if selectAgentFromDrawer(app, agentId: target) {
                switchesSucceeded += 1
            } else {
                closeDrawerIfNeeded(app)
            }
            // Intentionally brutal minimal pause before next switch on alternating iterations
            usleep(i % 2 == 0 ? 180_000 : 550_000)
            if i == 3 || i == 11 {
                captureScreenshot(name: "t1_switch_\(i)")
            }
        }

        // Wait briefly for final switch to settle
        _ = stageScroll.waitForExistence(timeout: 8)
        captureScreenshot(name: "t1_final")

        let summary = parseProbe(at: probePath)
        reportProbe(
            summary,
            testName: "testMegaSessionLoadAndRapidSwitching",
            extra: "wall_load_ms=\(String(format: "%.1f", wallLoadMs)) switches=\(switchesSucceeded)/12"
        )

        if strictGates {
            XCTAssertEqual(summary.mainThreadFFICount, 0, "Unexpected main-thread FFI calls: \(summary.mainThreadFFILabels)")
            XCTAssertEqual(summary.freezeCount, 0, "Detected UI freezes >= 1000ms")
            XCTAssertEqual(summary.inFlightStallCount, 0, "Detected UI in-flight stalls >= 500ms")
            XCTAssertEqual(summary.steadyStateHangCount, 0, "Detected steady-state UI hangs >= 250ms")
            XCTAssertLessThanOrEqual(summary.coldLaunchHangCount, 2, "Too many cold-launch hangs")
            XCTAssertLessThan(summary.maxStallMs, 400.0, "Max stall exceeded 400ms")
            XCTAssertLessThan(wallLoadMs, 8000, "Mega session initial load exceeded 8s budget")
        }
    }

    // MARK: - Chaos Test 2: Violent Vertical & Horizontal Scrolling

    func testViolentVerticalAndHorizontalScrolling() throws {
        let info = try loadChaosInfo()
        let (app, probePath) = launchOrbit(
            testName: "testViolentVerticalAndHorizontalScrolling",
            pairUri: info.pairing_uri_proxied,
            selectAgentId: "ag_chaos_mega_3000"
        )

        let stageScroll = app.scrollViews["orbit.stage.scrollView"].firstMatch
        XCTAssertTrue(waitForElement(stageScroll, timeout: 30), "Stage scrollView did not appear")
        usleep(800_000)

        // Check composer exists before scroll chaos
        let composer = app.otherElements["orbit.composer.card"].firstMatch
        XCTAssertTrue(composer.waitForExistence(timeout: 5), "Composer card missing")

        // Expand any collapsed step group/turn toggle if visible near bottom first
        let toggleButtons = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'step' OR label CONTAINS[c] 'tool' OR label CONTAINS[c] 'thought'"))
        if toggleButtons.count > 0 {
            let btn = toggleButtons.element(boundBy: 0)
            if btn.isHittable {
                btn.tap()
                usleep(200_000)
            }
        }

        // 32 violent vertical flings & reversals (swipeDown scrolls up into older history)
        for idx in 0..<18 {
            stageScroll.swipeDown(velocity: .fast)
            if idx % 5 == 0 {
                // Abrupt mid-fling reversal
                usleep(80_000)
                stageScroll.swipeUp(velocity: .fast)
                usleep(80_000)
                stageScroll.swipeDown(velocity: .fast)
            } else {
                usleep(90_000)
            }
        }
        captureScreenshot(name: "t2_scrolled_up")

        // Tap Load Earlier Turns if visible
        var tappedLoadOlder = false
        let loadOlder = app.buttons["orbit.stage.loadOlder"].firstMatch
        if loadOlder.exists && loadOlder.isHittable {
            tappedLoadOlder = true
            loadOlder.tap()
            usleep(800_000)
            captureScreenshot(name: "t2_after_load_older")
        }

        // Verify stage isn't force-locked to bottom when scrolled up (even after Load Earlier Turns)
        usleep(700_000)
        let scrollDownPill = app.buttons["Scroll to Latest Turn"].firstMatch
        let stayedScrolledUp = scrollDownPill.exists
        if tappedLoadOlder && strictGates {
            XCTAssertTrue(stayedScrolledUp, "Tapping Load earlier turns snapped timeline to bottom")
        }

        // Horizontal scroll test on center of stage (wide code/table blocks shouldn't trigger drawer)
        let leftToRightStart = stageScroll.coordinate(withNormalizedOffset: CGVector(dx: 0.80, dy: 0.45))
        let leftToRightEnd = stageScroll.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.45))
        for _ in 0..<5 {
            leftToRightStart.press(forDuration: 0.01, thenDragTo: leftToRightEnd)
            usleep(120_000)
            leftToRightEnd.press(forDuration: 0.01, thenDragTo: leftToRightStart)
            usleep(120_000)
        }
        let drawerRowShouldNotShow = !app.buttons["orbit.drawer.agent.ag_chaos_mega_1800"].firstMatch.isHittable

        // Violent fling back down to bottom
        for _ in 0..<16 {
            stageScroll.swipeUp(velocity: .fast)
            usleep(70_000)
        }
        if scrollDownPill.exists && scrollDownPill.isHittable {
            scrollDownPill.tap()
            usleep(400_000)
        }
        captureScreenshot(name: "t2_back_at_bottom")

        let summary = parseProbe(at: probePath)
        reportProbe(
            summary,
            testName: "testViolentVerticalAndHorizontalScrolling",
            extra: "stayedScrolledUp=\(stayedScrolledUp) horizDidNotTriggerDrawer=\(drawerRowShouldNotShow)"
        )

        if strictGates {
            XCTAssertEqual(summary.mainThreadFFICount, 0)
            XCTAssertEqual(summary.freezeCount, 0)
            XCTAssertEqual(summary.inFlightStallCount, 0)
            XCTAssertEqual(summary.steadyStateHangCount, 0, "Detected steady-state UI hangs >= 250ms")
            XCTAssertLessThanOrEqual(summary.coldLaunchHangCount, 2, "Too many cold-launch hangs")
            XCTAssertLessThan(summary.maxStallMs, 400.0, "Max stall exceeded 400ms")
            XCTAssertTrue(stayedScrolledUp, "Timeline snapped back to bottom after scrolling up")
            XCTAssertTrue(drawerRowShouldNotShow, "Mid-screen horizontal code scroll accidentally opened fleet drawer")
        }
    }

    // MARK: - Chaos Test 3: Keyboard Popup / Dismiss & Ghosting Torture

    func testKeyboardPopupDismissAndGhostingTorture() throws {
        let info = try loadChaosInfo()
        let (app, probePath) = launchOrbit(
            testName: "testKeyboardPopupDismissAndGhostingTorture",
            pairUri: info.pairing_uri_proxied,
            selectAgentId: "ag_chaos_stream_live"
        )

        let stageScroll = app.scrollViews["orbit.stage.scrollView"].firstMatch
        XCTAssertTrue(waitForElement(stageScroll, timeout: 25), "Stage did not load")

        let textView = app.textViews["orbit.composer.textView"].firstMatch
        let composerCard = app.otherElements["orbit.composer.card"].firstMatch
        XCTAssertTrue(waitForElement(textView, timeout: 10), "Composer textView not found")
        XCTAssertTrue(composerCard.exists, "Composer card not found")

        func dismissKeyboardCleanly() {
            if app.keyboards.firstMatch.exists {
                let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.21))
                let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.90))
                start.press(forDuration: 0.01, thenDragTo: end)
                usleep(240_000)
            }
            if app.keyboards.firstMatch.exists {
                // Retry firm interactive drag from open upper stage band cleanly past keyboard top
                let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.20, dy: 0.22))
                let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.20, dy: 0.92))
                start.press(forDuration: 0.01, thenDragTo: end)
            }
        }

        // Kick off a live 25Hz mock stream so keyboard cycles happen under active UI updates
        textView.tap()
        _ = app.keyboards.firstMatch.waitForExistence(timeout: 5)
        textView.typeText("Run live chaos 25Hz stream while toggling keyboard")
        let primaryBtn = app.buttons["orbit.composer.primaryAction"].firstMatch
        if primaryBtn.exists && primaryBtn.isHittable {
            primaryBtn.tap()
        }
        // Dismiss keyboard cleanly to capture clean baseline rest frame
        dismissKeyboardCleanly()
        usleep(800_000)
        if app.keyboards.firstMatch.exists {
            dismissKeyboardCleanly()
            usleep(600_000)
        }
        XCTAssertFalse(app.keyboards.firstMatch.exists, "Keyboard must dismiss cleanly before baseline capture")
        let baselineFrame = composerCard.frame
        captureScreenshot(name: "t3_00_baseline_rest")

        var maxFrameDriftY: CGFloat = 0
        var dismissOrShowFailures = 0

        for cycle in 0..<36 {
            textView.tap()
            let kbShown = app.keyboards.firstMatch.waitForExistence(timeout: 3)
            if !kbShown {
                dismissOrShowFailures += 1
            }

            switch cycle % 6 {
            case 0:
                // Type multiline + /re trigger, then interactive drag dismiss
                textView.typeText("line1\nline2 /re")
                captureScreenshot(name: "t3_cycle\(cycle)_open_slash")
                dismissKeyboardCleanly()
            case 1:
                // Interactive downward swipe dismiss after @src autocomplete trigger (start in open upper stage band above popup)
                textView.typeText(" @src")
                let dragStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.21))
                let dragEnd = app.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.90))
                dragStart.press(forDuration: 0.01, thenDragTo: dragEnd)
            case 2:
                // Model picker popover interrupt while keyboard open
                let modelBtn = app.buttons["orbit.composer.modelButton"].firstMatch
                if modelBtn.exists && modelBtn.isHittable {
                    modelBtn.tap()
                    usleep(180_000)
                    app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
                    usleep(120_000)
                }
                dismissKeyboardCleanly()
            case 3:
                // Rapid 120ms open -> dismiss double-tap torture (classic ghost/freeze trigger)
                usleep(120_000)
                dismissKeyboardCleanly()
                usleep(120_000)
                textView.tap()
                usleep(120_000)
                dismissKeyboardCleanly()
            case 4:
                // Open drawer while keyboard is open!
                _ = openDrawer(app)
                usleep(220_000)
                closeDrawerIfNeeded(app)
            default:
                // Fast drag dismiss
                usleep(100_000)
                dismissKeyboardCleanly()
            }

            let isSettledCycle = (cycle % 5 == 0) || (cycle == 35)
            usleep(isSettledCycle ? 700_000 : 180_000)

            if isSettledCycle {
                if app.keyboards.firstMatch.exists {
                    dismissKeyboardCleanly()
                    usleep(450_000)
                }
                if app.keyboards.firstMatch.exists {
                    dismissOrShowFailures += 1
                }
                captureScreenshot(name: "t3_ghost_check_\(cycle)")
                let settledFrame = composerCard.frame
                let drift = abs(settledFrame.maxY - baselineFrame.maxY)
                maxFrameDriftY = max(maxFrameDriftY, drift)
            }
        }

        // Final check: composer MUST still focus and accept input cleanly (not permanently frozen!)
        textView.tap()
        let aliveAfterTorture = app.keyboards.firstMatch.waitForExistence(timeout: 4)
        if aliveAfterTorture {
            textView.typeText(" final_alive")
        }
        dismissKeyboardCleanly()
        usleep(700_000)
        captureScreenshot(name: "t3_99_final_settled")
        let finalFrame = composerCard.frame

        let summary = parseProbe(at: probePath)
        reportProbe(
            summary,
            testName: "testKeyboardPopupDismissAndGhostingTorture",
            extra: "baseline_max_y=\(String(format: "%.1f", baselineFrame.maxY)) final_max_y=\(String(format: "%.1f", finalFrame.maxY)) max_drift_y=\(String(format: "%.1f", maxFrameDriftY)) dismiss_or_show_failures=\(dismissOrShowFailures) alive_after=\(aliveAfterTorture)"
        )

        if strictGates {
            XCTAssertTrue(aliveAfterTorture, "Composer froze and failed to open keyboard after torture cycles")
            XCTAssertEqual(dismissOrShowFailures, 0, "Keyboard failed to show or dismiss cleanly during cycles")
            XCTAssertEqual(summary.mainThreadFFICount, 0)
            XCTAssertEqual(summary.freezeCount, 0)
            XCTAssertEqual(summary.inFlightStallCount, 0)
            XCTAssertEqual(summary.steadyStateHangCount, 0, "Detected steady-state UI hangs >= 250ms")
            XCTAssertLessThanOrEqual(summary.coldLaunchHangCount, 2, "Too many cold-launch hangs")
            XCTAssertLessThan(summary.maxStallMs, 400.0, "Max stall exceeded 400ms")
            XCTAssertLessThan(maxFrameDriftY, 24.0, "Composer stuck displaced vertically after keyboard dismiss")
        }
    }

    // MARK: - Chaos Test 4: Drawer & Sheets Churn Under Live Stream

    func testDrawerAndSheetsChaos() throws {
        let info = try loadChaosInfo()
        let (app, probePath) = launchOrbit(
            testName: "testDrawerAndSheetsChaos",
            pairUri: info.pairing_uri_proxied,
            selectAgentId: "ag_chaos_stream_live"
        )

        let stageScroll = app.scrollViews["orbit.stage.scrollView"].firstMatch
        XCTAssertTrue(waitForElement(stageScroll, timeout: 25), "Stage did not load")

        // Start live stream
        let textView = app.textViews["orbit.composer.textView"].firstMatch
        if textView.waitForExistence(timeout: 5) {
            textView.tap()
            textView.typeText("Stream during sheet churn")
            let send = app.buttons["orbit.composer.primaryAction"].firstMatch
            if send.exists && send.isHittable { send.tap() }
        }
        usleep(300_000)

        // Rapid drawer open/close churn + settings/search if visible
        for i in 0..<10 {
            _ = openDrawer(app)
            if i == 2 {
                let settingsBtn = app.buttons["orbit.drawer.settingsButton"].firstMatch
                XCTAssertTrue(settingsBtn.waitForExistence(timeout: 3) && settingsBtn.isHittable, "Settings button missing in drawer")
                settingsBtn.tap()
                usleep(1_000_000)
                captureScreenshot(name: "t4_settings_sheet")
                let doneBtn = app.buttons["Done"].firstMatch
                let doneZhBtn = app.buttons["完成"].firstMatch
                if doneBtn.exists {
                    doneBtn.tap()
                } else if doneZhBtn.exists {
                    doneZhBtn.tap()
                } else {
                    app.swipeDown(velocity: .fast)
                }
                usleep(300_000)
            } else {
                closeDrawerIfNeeded(app)
            }
            stageScroll.swipeDown(velocity: .fast)
            usleep(150_000)
        }
        captureScreenshot(name: "t4_final")

        let summary = parseProbe(at: probePath)
        reportProbe(summary, testName: "testDrawerAndSheetsChaos")

        if strictGates {
            XCTAssertEqual(summary.mainThreadFFICount, 0)
            XCTAssertEqual(summary.freezeCount, 0)
            XCTAssertEqual(summary.inFlightStallCount, 0)
            XCTAssertEqual(summary.steadyStateHangCount, 0, "Detected steady-state UI hangs >= 250ms")
            XCTAssertLessThanOrEqual(summary.coldLaunchHangCount, 2, "Too many cold-launch hangs")
            XCTAssertLessThan(summary.maxStallMs, 400.0, "Max stall exceeded 400ms")
        }
    }
}
