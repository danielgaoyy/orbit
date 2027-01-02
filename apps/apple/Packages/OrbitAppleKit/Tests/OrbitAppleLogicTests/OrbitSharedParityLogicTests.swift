import Foundation
import OrbitAppleLogic
import XCTest

final class OrbitSharedParityLogicTests: XCTestCase {
    // MARK: - 1. OrbitFuzzyMatcher, Projects, Name Conflict & Sidebar Filter

    func testFuzzyMatchRankingBoundariesCjkAndHighlightSegments() {
        let exact = OrbitFuzzyMatcher.fuzzyMatch(query: "Settings", target: "Settings")
        let prefix = OrbitFuzzyMatcher.fuzzyMatch(query: "Set", target: "Settings")
        let mid = OrbitFuzzyMatcher.fuzzyMatch(query: "tin", target: "Settings")
        XCTAssertNotNil(exact)
        XCTAssertNotNil(prefix)
        XCTAssertNotNil(mid)
        XCTAssertGreaterThan(exact?.score ?? 0, prefix?.score ?? 0)
        XCTAssertGreaterThan(prefix?.score ?? 0, mid?.score ?? 0)

        // CamelCase & path boundaries beat scattered matches
        let camel = OrbitFuzzyMatcher.fuzzyMatch(query: "omc", target: "OmniComposerView")
        let scattered = OrbitFuzzyMatcher.fuzzyMatch(query: "omc", target: "axoxmxcyyy")
        XCTAssertNotNil(camel)
        XCTAssertNotNil(scattered)
        XCTAssertGreaterThan(camel?.score ?? 0, scattered?.score ?? 0)

        // Multi-token AND with CJK support (contiguous tokens coalesce; separated tokens split cleanly)
        let cjkContiguous = OrbitFuzzyMatcher.fuzzyMatch(query: "设置 代理", target: "打开代理设置")
        XCTAssertNotNil(cjkContiguous)
        let cjkContiguousSegments = OrbitFuzzyMatcher.splitHighlightSegments("打开代理设置", indices: cjkContiguous?.indices)
        XCTAssertEqual(cjkContiguousSegments, [
            OrbitHighlightSegment(text: "打开", matched: false),
            OrbitHighlightSegment(text: "代理设置", matched: true),
        ])

        let cjkSplit = OrbitFuzzyMatcher.fuzzyMatch(query: "打开 设置", target: "打开代理设置")
        XCTAssertNotNil(cjkSplit)
        let cjkSplitSegments = OrbitFuzzyMatcher.splitHighlightSegments("打开代理设置", indices: cjkSplit?.indices)
        XCTAssertEqual(cjkSplitSegments, [
            OrbitHighlightSegment(text: "打开", matched: true),
            OrbitHighlightSegment(text: "代理", matched: false),
            OrbitHighlightSegment(text: "设置", matched: true),
        ])

        // >512 chars uses bounded greedy fallback cleanly
        let longTarget = String(repeating: "x", count: 600) + "orbit"
        let longHit = OrbitFuzzyMatcher.fuzzyMatch(query: "orbit", target: longTarget)
        XCTAssertEqual(longHit?.indices, [600, 601, 602, 603, 604])

        // Palette recents LRU & bonus
        let recents = OrbitFuzzyMatcher.recordPaletteRecent(id: "cmd.b", existing: ["cmd.a", "cmd.b", "cmd.c"])
        XCTAssertEqual(recents, ["cmd.b", "cmd.a", "cmd.c"])
        XCTAssertGreaterThan(
            OrbitFuzzyMatcher.paletteRecencyBonus(id: "cmd.b", recents: recents),
            OrbitFuzzyMatcher.paletteRecencyBonus(id: "cmd.c", recents: recents)
        )
    }

    func testProjectScoringNameConflictAndSidebarFilters() {
        let projects = [
            OrbitProjectDescriptor(name: "my-orbit-tools", path: "/Users/alice/Code/my-orbit-tools"),
            OrbitProjectDescriptor(name: "orbit", path: "/Users/alice/Code/orbit"),
            OrbitProjectDescriptor(name: "orbit-docs", path: "/Users/alice/Work/orbit-docs"),
        ]
        let ranked = OrbitProjectMatcher.filterAndRankProjects(projects, query: "orbit")
        XCTAssertEqual(ranked.map(\.name), ["orbit", "orbit-docs", "my-orbit-tools"])

        let pathRanked = OrbitProjectMatcher.filterAndRankProjects(projects, query: "~/Work/orbit")
        XCTAssertEqual(pathRanked.map(\.name), ["orbit-docs"])

        // Name conflict avoids stacking `-2-2`
        XCTAssertEqual(
            OrbitNameConflictLogic.suggestAvailableName(base: "review", taken: ["review"]),
            "review-2"
        )
        XCTAssertEqual(
            OrbitNameConflictLogic.suggestAvailableName(base: "review-2", taken: ["review", "review-2", "review-3"]),
            "review-4"
        )
        XCTAssertTrue(OrbitNameConflictLogic.isAlreadyExistsError("Error: skill_already_exists"))

        // Sidebar filter query parsing & thread matching
        let parsed = OrbitSidebarFilterLogic.parseSidebarFilterQuery("  @host:mac-mini @provider:codex fix auth  ")
        XCTAssertEqual(parsed.hostFilters, ["mac-mini"])
        XCTAssertEqual(parsed.providerFilters, ["codex"])
        XCTAssertEqual(parsed.freeQuery, "fix auth")

        let threadHit = OrbitSidebarFilterLogic.matchSidebarThread(
            trimmedFilter: "@host:mac @provider:claude refactor",
            effectiveTitle: "Refactor parser",
            projectName: "orbit",
            hostDisplayName: "Mac Studio",
            hostId: "mac-studio",
            provider: "claude_code",
            providerLabel: "Claude Code"
        )
        XCTAssertTrue(threadHit.matched)
        XCTAssertNotNil(threadHit.titleIndices)

        // Subset order merge preserves temporarily hidden item's slot
        let merged = OrbitSidebarFilterLogic.mergeSubsetOrder(
            previousOrder: ["a", "hidden", "b", "c"],
            visibleOrderedIds: ["c", "a", "b"]
        )
        XCTAssertEqual(merged, ["c", "hidden", "a", "b"])

        // No-op linear drop detection
        XCTAssertTrue(OrbitSidebarFilterLogic.isNoOpLinearDrop(orderedIds: ["a", "b", "c"], sourceId: "b", targetId: "a", position: .after))
        XCTAssertTrue(OrbitSidebarFilterLogic.isNoOpLinearDrop(orderedIds: ["a", "b", "c"], sourceId: "b", targetId: "c", position: .before))
        XCTAssertFalse(OrbitSidebarFilterLogic.isNoOpLinearDrop(orderedIds: ["a", "b", "c"], sourceId: "c", targetId: "a", position: .before))

        // Pan clamping
        let clamped = OrbitSidebarFilterLogic.clampPanOffset(
            panX: 500,
            panY: -500,
            contentWidth: 400,
            contentHeight: 300,
            viewportWidth: 200,
            viewportHeight: 200,
            zoom: 2.0,
            edgeSlackPx: 48
        )
        XCTAssertEqual(clamped.x, 348, accuracy: 0.001)
        XCTAssertEqual(clamped.y, -248, accuracy: 0.001)
    }

    // MARK: - 2. OrbitNotificationPolicyLogic

    func testNotificationSafetyPolicyQuietHoursAndSuppression() {
        // Plan approval, human_only, high/critical risk, or missing requestId => NEVER inline approve
        XCTAssertEqual(
            OrbitNotificationSafetyPolicy.resolveActionPolicy(
                permissionRequestId: "req-1",
                isPlanApproval: true,
                humanOnly: false,
                riskLevel: .low
            ),
            .openToReviewOnly
        )
        XCTAssertEqual(
            OrbitNotificationSafetyPolicy.resolveActionPolicy(
                permissionRequestId: "req-1",
                isPlanApproval: false,
                humanOnly: true,
                riskLevel: .low
            ),
            .openToReviewOnly
        )
        XCTAssertEqual(
            OrbitNotificationSafetyPolicy.resolveActionPolicy(
                permissionRequestId: "req-1",
                isPlanApproval: false,
                humanOnly: false,
                riskLevel: .high
            ),
            .openToReviewOnly
        )
        XCTAssertEqual(
            OrbitNotificationSafetyPolicy.resolveActionPolicy(
                permissionRequestId: "req-1",
                isPlanApproval: false,
                humanOnly: false,
                riskLevelString: "CRITICAL"
            ),
            .openToReviewOnly
        )
        XCTAssertEqual(
            OrbitNotificationSafetyPolicy.resolveActionPolicy(
                permissionRequestId: "   ",
                isPlanApproval: false,
                humanOnly: false,
                riskLevel: .low
            ),
            .openToReviewOnly
        )

        // Safe medium/low permission preserves exact wire decision tokens
        let safePolicy = OrbitNotificationSafetyPolicy.resolveActionPolicy(
            permissionRequestId: "req-42",
            isPlanApproval: false,
            humanOnly: false,
            riskLevel: .medium,
            allowDecision: "allow_once",
            denyDecision: "reject"
        )
        XCTAssertEqual(safePolicy, .inlineApproveDeny(allowDecision: "allow_once", denyDecision: "reject"))
        XCTAssertEqual(safePolicy.wireActionsMode, "approve_deny_open")

        // Midnight wrap-around quiet hours (default 23:00–07:00)
        XCTAssertTrue(OrbitNotificationQuietHours.isHourInQuietWindow(hour: 23))
        XCTAssertTrue(OrbitNotificationQuietHours.isHourInQuietWindow(hour: 0))
        XCTAssertTrue(OrbitNotificationQuietHours.isHourInQuietWindow(hour: 6))
        XCTAssertFalse(OrbitNotificationQuietHours.isHourInQuietWindow(hour: 7))
        XCTAssertFalse(OrbitNotificationQuietHours.isHourInQuietWindow(hour: 22))
        XCTAssertFalse(OrbitNotificationQuietHours.isHourInQuietWindow(hour: 10, startHour: 10, endHour: 10))
        XCTAssertTrue(OrbitNotificationQuietHours.isHourInQuietWindow(hour: 13, startHour: 9, endHour: 17))

        // Foreground & quiet hours suppression
        let prefs = OrbitNotificationDeliveryPreferences(
            soundEnabled: true,
            quietHours: OrbitNotificationQuietHours(enabled: true, startHour: 23, endHour: 7)
        )
        let fgSuppressed = OrbitNotificationPolicyLogic.evaluateDispatch(
            trigger: .approval,
            preferences: prefs,
            isAppVisibleAndFocused: true,
            currentHour: 14
        )
        XCTAssertFalse(fgSuppressed.shouldDeliver)
        XCTAssertEqual(fgSuppressed.suppressionReason, .appForegroundFocused)

        let quietSuppressed = OrbitNotificationPolicyLogic.evaluateDispatch(
            trigger: .turnComplete,
            preferences: prefs,
            isAppVisibleAndFocused: false,
            currentHour: 2
        )
        XCTAssertFalse(quietSuppressed.shouldDeliver)
        XCTAssertEqual(quietSuppressed.suppressionReason, .quietHours)

        let delivered = OrbitNotificationPolicyLogic.evaluateDispatch(
            trigger: .agentError,
            preferences: prefs,
            isAppVisibleAndFocused: false,
            currentHour: 14
        )
        XCTAssertTrue(delivered.shouldDeliver)
        XCTAssertTrue(delivered.shouldPlaySound)
        XCTAssertEqual(delivered.soundKind, .error)
    }

    // MARK: - 3. OrbitShortcutRegistryLogic

    func testShortcutRegistry26ActionsReservedChordsConflictsSwapAndJsonRoundTrip() throws {
        XCTAssertEqual(OrbitShortcutRegistryLogic.actions.count, 26)
        XCTAssertEqual(OrbitShortcutActionId.allCases.count, 26)

        // Parsing & macOS display glyphs
        let parsed = OrbitKeyChord(rawChord: "cmd+alt+arrowleft")
        XCTAssertEqual(parsed?.canonicalString, "Mod+Alt+ArrowLeft")
        XCTAssertEqual(parsed?.macDisplayString, "⌘⌥←")

        let fromGlyphs = OrbitKeyChord(rawChord: "⌘⇧F")
        XCTAssertEqual(fromGlyphs?.canonicalString, "Mod+Shift+F")
        XCTAssertNil(OrbitKeyChord(rawChord: "K")) // bare letter requires modifier
        XCTAssertEqual(OrbitKeyChord(rawChord: "f5")?.canonicalString, "F5")

        // OS-reserved chords rejected
        for reserved in ["⌘Q", "⌘W", "⌘H", "⌘M", "⌘C", "⌘V", "⌘X", "⌘A", "⌘Z", "Mod+1", "Mod+Enter"] {
            XCTAssertTrue(OrbitShortcutRegistryLogic.isOsReservedChord(reserved), "Expected \(reserved) to be OS-reserved")
        }
        XCTAssertFalse(OrbitShortcutRegistryLogic.isOsReservedChord("Mod+K"))

        // Conflict detection (including altDefaultChord)
        let conflicts = OrbitShortcutRegistryLogic.findConflicts(for: .newConversation, candidateChord: "Mod+K")
        XCTAssertEqual(conflicts.map(\.id), [.commandPalette])
        let altConflicts = OrbitShortcutRegistryLogic.findConflicts(for: .newConversation, candidateChord: "Ctrl+`")
        XCTAssertEqual(altConflicts.map(\.id), [.toggleTerminal])

        // Swap binding & JSON round-trip
        let swapped = OrbitShortcutRegistryLogic.swapBinding(
            actionId: .newConversation,
            candidateChord: "Mod+K",
            conflictActionId: .commandPalette
        )
        XCTAssertEqual(swapped["new_conversation"], "Mod+K")
        XCTAssertEqual(swapped["command_palette"], "Mod+N")

        let encoded = try OrbitShortcutRegistryLogic.encodeCustomKeybindingsJSON(
            swapped.merging(["open_settings": "Mod+Q"]) { _, new in new }
        )
        let decoded = OrbitShortcutRegistryLogic.decodeCustomKeybindingsJSON(encoded)
        XCTAssertEqual(decoded, swapped)
        XCTAssertNil(decoded["open_settings"]) // OS-reserved override stripped
    }

    // MARK: - 4. OrbitComposerShelvesLogic

    func testPlanShelfGoalShelfSlashCommandsMentionsAndModels() throws {
        // Plan Shelf: 5 activity modes, previous-turn, cold-open hide, auto-collapse, 128-LRU
        XCTAssertEqual(
            OrbitPlanShelfModel.resolveActivityMode(OrbitPlanActivityInput(isForegroundRunning: false, hasArmedTimers: true)),
            .timerWaiting
        )
        XCTAssertEqual(
            OrbitPlanShelfModel.resolveActivityMode(OrbitPlanActivityInput(isForegroundRunning: false, hasPendingDecisions: true)),
            .awaitingDecision
        )
        let steps = [
            OrbitPlanStepItem(id: "s1", title: "Analyze", status: .completed, updatedSeq: 10),
            OrbitPlanStepItem(id: "s2", title: "Implement", status: .inProgress, activeForm: "Implementing", updatedSeq: 10),
        ]
        let activeDesc = OrbitPlanShelfModel.describePlan(steps: steps, activityMode: .foreground, latestTurnAnchorSeq: 5)
        XCTAssertEqual(activeDesc?.headline?.title, "Implementing")
        XCTAssertEqual(activeDesc?.canDismiss, false)

        // Cold-opening stopped historical plan stays hidden
        let stoppedDesc = OrbitPlanShelfModel.describePlan(steps: steps, activityMode: .stopped, latestTurnAnchorSeq: 5)
        let coldPref = OrbitPlanShelfModel.reconcile(previous: nil, plan: stoppedDesc, sourceTurn: 5)
        XCTAssertEqual(coldPref?.dismissed, true)
        XCTAssertEqual(coldPref?.open, false)

        // Manual expand of an auto-collapsed settled or stopped plan MUST survive immediate `reconcile`
        // (regression test for clearing `autoCollapsed = false` on click, which snapped it shut).
        if let activeDesc, let stoppedDesc {
            let livePref = OrbitPlanShelfModel.reconcile(previous: nil, plan: activeDesc, sourceTurn: 5)
            XCTAssertEqual(livePref?.open, true)
            XCTAssertEqual(livePref?.autoCollapsed, false)

            // 1. Live active -> settled (all completed) -> auto-collapses -> user clicks to expand.
            let settledSteps = [
                OrbitPlanStepItem(id: "s1", title: "Analyze", status: .completed, updatedSeq: 12),
                OrbitPlanStepItem(id: "s2", title: "Implement", status: .completed, updatedSeq: 12),
            ]
            let settledRunningDesc = try XCTUnwrap(
                OrbitPlanShelfModel.describePlan(steps: settledSteps, activityMode: .foreground, latestTurnAnchorSeq: 5)
            )
            let settledIdleDesc = try XCTUnwrap(
                OrbitPlanShelfModel.describePlan(steps: settledSteps, activityMode: .stopped, latestTurnAnchorSeq: 5)
            )
            let autoCollapsedSettled = try XCTUnwrap(
                OrbitPlanShelfModel.reconcile(previous: livePref, plan: settledRunningDesc, sourceTurn: 5)
            )
            XCTAssertEqual(autoCollapsedSettled.open, false)
            XCTAssertEqual(autoCollapsedSettled.autoCollapsed, true)
            XCTAssertEqual(autoCollapsedSettled.dismissed, false)

            let expandedSettled = OrbitPlanShelfModel.toggledOpen(preference: autoCollapsedSettled, plan: settledRunningDesc)
            let reconciledExpandedStreaming = OrbitPlanShelfModel.reconcile(
                previous: expandedSettled,
                plan: settledRunningDesc,
                sourceTurn: 5
            )
            XCTAssertEqual(reconciledExpandedStreaming?.open, true)
            let reconciledExpandedIdle = OrbitPlanShelfModel.reconcile(
                previous: reconciledExpandedStreaming,
                plan: settledIdleDesc,
                sourceTurn: 5
            )
            XCTAssertEqual(reconciledExpandedIdle?.open, true)

            let recollapsedSettled = OrbitPlanShelfModel.toggledOpen(
                preference: try XCTUnwrap(reconciledExpandedIdle),
                plan: settledIdleDesc
            )
            let reconciledRecollapsed = OrbitPlanShelfModel.reconcile(
                previous: recollapsedSettled,
                plan: settledIdleDesc,
                sourceTurn: 5
            )
            XCTAssertEqual(reconciledRecollapsed?.open, false)
            XCTAssertEqual(reconciledRecollapsed?.dismissed, false)

            // 2. Live unfinished -> stopped -> auto-collapses -> user clicks to expand.
            let autoCollapsedStopped = try XCTUnwrap(
                OrbitPlanShelfModel.reconcile(previous: livePref, plan: stoppedDesc, sourceTurn: 5)
            )
            XCTAssertEqual(autoCollapsedStopped.open, false)
            XCTAssertEqual(autoCollapsedStopped.autoCollapsed, true)
            let expandedStopped = OrbitPlanShelfModel.toggledOpen(preference: autoCollapsedStopped, plan: stoppedDesc)
            let reconciledExpandedStopped = OrbitPlanShelfModel.reconcile(
                previous: expandedStopped,
                plan: stoppedDesc,
                sourceTurn: 5
            )
            XCTAssertEqual(reconciledExpandedStopped?.open, true)

            // 3. Manually collapsed while running -> plan settles -> first click expands immediately (no double-click).
            let collapsedWhileRunning = OrbitPlanShelfModel.toggledOpen(preference: try XCTUnwrap(livePref), plan: activeDesc)
            XCTAssertEqual(collapsedWhileRunning.open, false)
            XCTAssertEqual(collapsedWhileRunning.autoCollapsed, false)
            let settledAfterManualCollapse = try XCTUnwrap(
                OrbitPlanShelfModel.reconcile(previous: collapsedWhileRunning, plan: settledIdleDesc, sourceTurn: 5)
            )
            let expandedOnFirstClick = OrbitPlanShelfModel.toggledOpen(
                preference: settledAfterManualCollapse,
                plan: settledIdleDesc
            )
            let reconciledFirstClick = OrbitPlanShelfModel.reconcile(
                previous: expandedOnFirstClick,
                plan: settledIdleDesc,
                sourceTurn: 5
            )
            XCTAssertEqual(reconciledFirstClick?.open, true)
        }

        // Plan from previous turn retires on optimistic new turn (anchorSeq == 0)
        let prevTurnDesc = OrbitPlanShelfModel.describePlan(steps: steps, activityMode: .foreground, latestTurnAnchorSeq: 0)
        XCTAssertEqual(prevTurnDesc?.isFromPreviousTurn, true)

        var planCache = OrbitPlanShelfCache(limit: 2)
        if let coldPref {
            planCache.save(scope: "a", preference: coldPref)
            planCache.save(scope: "b", preference: coldPref)
            planCache.save(scope: "c", preference: coldPref)
        }
        XCTAssertNil(planCache.get(scope: "a"))
        XCTAssertNotNil(planCache.get(scope: "c"))

        // Goal Shelf: 10s fresh handoff, 4s hover-safe auto-dismiss, dismiss on next turn
        let goal = OrbitGoalShelfRecord(
            goalId: "g-1",
            status: .succeeded,
            startedAtMs: 1_000,
            updatedAtMs: 9_000,
            finishedAtMs: 9_000
        )
        let freshPref = OrbitGoalShelfModel.reconcile(
            previous: nil,
            goal: goal,
            latestTurnAnchorSeq: 10,
            isDismissed: { _ in false },
            nowMs: 15_000 // 6s <= 10s fresh handoff
        )
        XCTAssertEqual(freshPref?.dismissed, false)
        XCTAssertEqual(freshPref?.settledLive, true)
        XCTAssertTrue(OrbitGoalShelfModel.shouldScheduleAutoDismiss(preference: freshPref, isHovered: false))
        XCTAssertFalse(OrbitGoalShelfModel.shouldScheduleAutoDismiss(preference: freshPref, isHovered: true))

        // Dismisses on subsequent user turn
        let afterNextTurn = OrbitGoalShelfModel.reconcile(
            previous: freshPref,
            goal: goal,
            latestTurnAnchorSeq: 12,
            isDismissed: { _ in false },
            nowMs: 16_000
        )
        XCTAssertEqual(afterNextTurn?.dismissed, true)

        // `.failed` & `.canceled` goals surface without 4s auto-dismiss, patch nil/0 settledTurnAnchorSeq
        // once turns hydrate, and retire cleanly when a subsequent turn starts or when dismissed.
        let failedGoal = OrbitGoalShelfRecord(
            goalId: "g-failed",
            status: .failed,
            startedAtMs: 1_000,
            updatedAtMs: 5_000,
            finishedAtMs: 5_000
        )
        let failedBeforeHydration = OrbitGoalShelfModel.reconcile(
            previous: nil,
            goal: failedGoal,
            latestTurnAnchorSeq: nil,
            isDismissed: { _ in false },
            nowMs: 25_000
        )
        XCTAssertEqual(failedBeforeHydration?.dismissed, false)
        XCTAssertEqual(failedBeforeHydration?.settledLive, false)
        XCTAssertNil(failedBeforeHydration?.settledTurnAnchorSeq)
        XCTAssertFalse(
            OrbitGoalShelfModel.shouldScheduleAutoDismiss(preference: failedBeforeHydration, isHovered: false),
            "Failed goals must stay visible without 4s auto-dismiss"
        )

        let failedHydrated = OrbitGoalShelfModel.reconcile(
            previous: failedBeforeHydration,
            goal: failedGoal,
            latestTurnAnchorSeq: 20,
            isDismissed: { _ in false },
            nowMs: 25_100
        )
        XCTAssertEqual(failedHydrated?.dismissed, false)
        XCTAssertEqual(failedHydrated?.settledTurnAnchorSeq, 20)

        let failedRetiredByNextTurn = OrbitGoalShelfModel.reconcile(
            previous: failedHydrated,
            goal: failedGoal,
            latestTurnAnchorSeq: 21,
            isDismissed: { _ in false },
            nowMs: 26_000
        )
        XCTAssertEqual(failedRetiredByNextTurn?.dismissed, true)

        let canceledGoal = OrbitGoalShelfRecord(
            goalId: "g-canceled",
            status: .canceled,
            startedAtMs: 1_000,
            updatedAtMs: 6_000,
            finishedAtMs: 6_000
        )
        let canceledOptimistic = OrbitGoalShelfModel.reconcile(
            previous: nil,
            goal: canceledGoal,
            latestTurnAnchorSeq: 0,
            isDismissed: { _ in false },
            nowMs: 8_000
        )
        XCTAssertEqual(canceledOptimistic?.dismissed, false)
        XCTAssertEqual(canceledOptimistic?.settledTurnAnchorSeq, 0)

        let canceledPatched = OrbitGoalShelfModel.reconcile(
            previous: canceledOptimistic,
            goal: canceledGoal,
            latestTurnAnchorSeq: 30,
            isDismissed: { _ in false },
            nowMs: 8_200
        )
        XCTAssertEqual(canceledPatched?.dismissed, false)
        XCTAssertEqual(canceledPatched?.settledTurnAnchorSeq, 30)

        // Length-prefixed Plan Shelf `signature` & `version` resist delimiter collisions and distinguish nil vs "".
        let collideA = OrbitPlanShelfModel.describePlan(
            steps: [OrbitPlanStepItem(id: "a;3:b", title: "c", status: .pending, activeForm: nil, updatedSeq: 1)],
            activityMode: .foreground
        )
        let collideB = OrbitPlanShelfModel.describePlan(
            steps: [OrbitPlanStepItem(id: "a", title: "b;1:c", status: .pending, activeForm: "", updatedSeq: 1)],
            activityMode: .foreground
        )
        let emptyActiveForm = OrbitPlanShelfModel.describePlan(
            steps: [OrbitPlanStepItem(id: "a;3:b", title: "c", status: .pending, activeForm: "", updatedSeq: 1)],
            activityMode: .foreground
        )
        XCTAssertNotEqual(collideA?.signature, collideB?.signature)
        XCTAssertEqual(collideA?.signature, emptyActiveForm?.signature)
        XCTAssertNotEqual(collideA?.version, emptyActiveForm?.version)

        var dismissedStore = OrbitDismissedGoalStore()
        dismissedStore.mergeSynced(["g-1", "g-2"])
        XCTAssertTrue(dismissedStore.contains("g-1"))

        // Slash commands: 6 categories, SF symbols, draft session-gating, submission & enter action, 14+ placeholders
        let slashCatalog = [
            OrbitSlashCommandItem(id: "plan", command: "/plan", label: "Plan", description: "Plan"),
            OrbitSlashCommandItem(id: "fork", command: "/fork", label: "Fork", description: "Fork"),
            OrbitSlashCommandItem(id: "orbit-committee", command: "/orbit-committee", label: "Committee", description: "Multi"),
            OrbitSlashCommandItem(id: "skill:ship", command: "/ship", label: "Ship", description: "Release", iconKey: "skill"),
        ]
        XCTAssertEqual(OrbitSlashCommandLogic.resolveGroup(slashCatalog[2]), .orchestration)
        XCTAssertEqual(OrbitSlashCommandLogic.sfSymbolName(id: "fork"), "tuningfork")
        XCTAssertEqual(OrbitSlashCommandLogic.sfSymbolName(id: "skill:ship", iconKey: "skill"), "sparkles")
        let draftFiltered = OrbitSlashCommandLogic.filterCommands(slashCatalog, query: "", isDraftSession: true)
        XCTAssertFalse(draftFiltered.contains(where: { $0.id == "fork" }))

        XCTAssertEqual(
            OrbitSlashCommandLogic.resolveComposerSubmission(directive: nil, draft: "/btw quick check"),
            .btw(text: "quick check")
        )
        XCTAssertEqual(
            OrbitSlashCommandLogic.resolveComposerSubmission(directive: .goal, draft: "stop"),
            .goalClear
        )

        // Enter action: alternate queue/steer
        let primaryQueue = OrbitSlashCommandLogic.resolveComposerEnterAction(
            key: "Enter", metaKey: false, ctrlKey: false, shiftKey: false, altKey: false,
            enterToSend: true, isTurnBusy: true, activeTurnSendBehavior: .queue
        )
        XCTAssertEqual(primaryQueue, OrbitComposerEnterAction(submit: true, steerImmediately: false))
        let altSteer = OrbitSlashCommandLogic.resolveComposerEnterAction(
            key: "Enter", metaKey: true, ctrlKey: false, shiftKey: false, altKey: false,
            enterToSend: true, isTurnBusy: true, activeTurnSendBehavior: .queue
        )
        XCTAssertEqual(altSteer, OrbitComposerEnterAction(submit: true, steerImmediately: true))

        XCTAssertEqual(
            OrbitSlashCommandLogic.resolvePlaceholderState(
                slashDirective: .orbitAdvisor,
                isPersonalAgentSession: false,
                isForegroundRunning: false,
                isAwaitingPermission: false,
                activeTurnSendBehavior: .queue,
                hasCurrentAgent: true,
                isDraft: false
            ),
            .orbitAdvisor
        )

        // Inline & symbol mentions: atomic backspace & disambiguation
        let mentions = [OrbitInlineMentionTarget(token: "@app.swift", kind: "file", path: "src/app.swift")]
        let bs = OrbitInlineMentionsLogic.resolveAtomicBackspace(
            text: "Fix @app.swift now",
            selectionStart: 14,
            selectionEnd: 14,
            mentions: mentions
        )
        XCTAssertEqual(bs?.nextText, "Fix now")
        XCTAssertEqual(bs?.removedToken, "@app.swift")

        let existingSym = [
            OrbitInlineMentionTarget(token: "@run", kind: "code_symbol", path: "a.rs", symbolName: "run", startLine: 10),
        ]
        let disambiguated = OrbitSymbolMentionsLogic.resolveDisambiguatedSymbolToken(
            target: OrbitSymbolMentionTarget(symbolName: "run", path: "b.rs", startLine: 42, container: "Engine"),
            existingInline: existingSym,
            currentDraft: "Compare @run with"
        )
        XCTAssertEqual(disambiguated, "@Engine::run")

        // Model metadata: Antigravity effort suffix, 3-level orchestrator grouping, Claude short-alias
        let agyHigh = OrbitModelMetadataLogic.stripAgyEffortSuffix("gemini-4-neon-high")
        XCTAssertEqual(agyHigh.baseId, "gemini-4-neon")
        XCTAssertEqual(agyHigh.inferredEffort, .high)
        XCTAssertNil(OrbitModelMetadataLogic.stripAgyEffortSuffix("gpt-oss-120b-medium").inferredEffort)

        let leaves = [
            OrbitBrowsedModelLeaf(key: "n", id: "gemini-4-neon", label: "Gemini 4 Neon"),
            OrbitBrowsedModelLeaf(key: "on", id: "orchestrator-neon", label: "Orchestrator (Neon)"),
            OrbitBrowsedModelLeaf(key: "oc", id: "orchestrator-carbon", label: "Orchestrator (Carbon)"),
        ]
        let grouped = OrbitModelMetadataLogic.groupAntigravityOrchestratorModels(provider: "antigravity", leaves: leaves)
        XCTAssertEqual(grouped.count, 2)
        if case let .group(_, label, children) = grouped[1] {
            XCTAssertEqual(label, "Orchestrator")
            XCTAssertEqual(children.map(\.label), ["Gemini 4 Neon", "Carbon"])
        } else {
            XCTFail("Expected Antigravity Orchestrator group")
        }

        let claudeModels = [OrbitModelSpecItem(id: "claude-opus-4-6", label: "Opus 4.6")]
        XCTAssertEqual(
            OrbitModelMetadataLogic.resolveActiveModelSpec(provider: "claude_code", models: claudeModels, rawModelId: "opus")?.id,
            "claude-opus-4-6"
        )

        let dshModels = [
            OrbitModelSpecItem(
                id: "[\"deepseek-spark\",\"DeepSeek-V4.1-Flash-1214\"]",
                label: "DeepSeek-V4.1-Flash-1214",
                isDefault: true
            ),
        ]
        XCTAssertEqual(
            OrbitModelMetadataLogic.unwrapModelSlugTuple("[\"deepseek-spark\",\"DeepSeek-V4.1-Flash-1214\"]"),
            "DeepSeek-V4.1-Flash-1214"
        )
        XCTAssertEqual(
            OrbitModelMetadataLogic.prettifyModelSlug("[\"deepseek-spark\",\"DeepSeek-V4.1-Flash-1214\"]", provider: "dsh"),
            "DeepSeek V4.1 Flash 1214"
        )
        XCTAssertEqual(
            OrbitModelMetadataLogic.resolveActiveModelSpec(
                provider: "dsh",
                models: dshModels,
                rawModelId: "DeepSeek-V4.1-Flash-1214"
            )?.id,
            "[\"deepseek-spark\",\"DeepSeek-V4.1-Flash-1214\"]"
        )
    }

    // MARK: - 5. OrbitStageParityLogic

    func testStageStallDisclosureCleanersArtifactsLinksAndSubagentTree() {
        // Stall thresholds: 90s silent, 90s thinking, 30s queued, offline guard
        let silent = OrbitStageParityLogic.computeLiveStallState(
            nowMs: 100_000, startedAtMs: 0, lastActivityMs: 5_000, queuedNotificationCount: 1
        )
        XCTAssertTrue(silent.isSilentStall)
        XCTAssertTrue(silent.showInterruptContinue)

        let offline = OrbitStageParityLogic.computeLiveStallState(
            nowMs: 200_000, startedAtMs: 0, lastActivityMs: 0, isNetworkOffline: true, queuedNotificationCount: 2
        )
        XCTAssertFalse(offline.isSilentStall)
        XCTAssertFalse(offline.showInterruptContinue)

        let thinking = OrbitStageParityLogic.computeLiveStallState(
            nowMs: 100_000, startedAtMs: 0, lastActivityMs: 95_000, lastVisibleProgressMs: 5_000
        )
        XCTAssertFalse(thinking.isSilentStall)
        XCTAssertTrue(thinking.isThinkingStall)

        // Disclosure LRU store: optimistic promotion & agent migration
        var disclosure = OrbitDisclosureStateStore(maxEntries: 400)
        disclosure.set(agentId: "opt_1", turnIndex: 0, workOrdinal: 0, anchorSeq: 0, expanded: true)
        disclosure.migrateAgent(from: "opt_1", to: "ag_99")
        XCTAssertEqual(disclosure.get(agentId: "ag_99", turnIndex: 0, workOrdinal: 0, anchorSeq: 12), true)
        XCTAssertNil(disclosure.get(agentId: "ag_99", turnIndex: 0, workOrdinal: 0, anchorSeq: 15))

        // Compaction & Account Switch notice parsers
        let autoCompact = OrbitStageParityLogic.parseCompactionLabel("Context compacted automatically (from 142k)")
        XCTAssertEqual(autoCompact.kind, .auto)
        XCTAssertEqual(autoCompact.meta, "142k")

        let acct = OrbitStageParityLogic.parseAccountSwitchNotice("─── Switched to Antigravity · alice@example.com ───")
        XCTAssertEqual(acct, OrbitParsedAccountSwitchNotice(kind: .switched, provider: "Antigravity", account: "alice@example.com"))

        // Clean agent message body & protocol block stripping
        let cleaned = OrbitStageParityLogic.extractCleanAgentMessageBody(
            "<orbit-system kind=\"agent-notification\">Agent ag_1 finished.\n<agent-response>All checks passed.</agent-response></orbit-system>"
        )
        XCTAssertEqual(cleaned, "All checks passed.")

        let stripped = OrbitStageParityLogic.stripLeadingOrbitProtocolBlocks(
            "<orbit-fleet-state>noise</orbit-fleet-state>\n<USER_REQUEST>Build it</USER_REQUEST>"
        )
        XCTAssertTrue(stripped.stripped)
        XCTAssertEqual(stripped.text, "Build it")

        // CommonMark-aware inline artifact directives ignore fences & inline code
        let md = """
        ```html
        <orbit-artifact id="ignored-fence" title="Ignore" />
        ```
        Inline `<agent-embed id="ignored-inline" />` here.
        <orbit-artifact id="art-1" title="Chart > 2026" resource_uri="orbit://art/1" />
        """
        let directives = OrbitInlineArtifactDirectives.extract(from: md)
        XCTAssertEqual(directives.count, 1)
        XCTAssertEqual(directives.first?.id, "art-1")
        XCTAssertEqual(directives.first?.title, "Chart > 2026")

        // Shell snippet classification
        let safeCmd = OrbitStageParityLogic.classifyRunnableShellSnippet(language: "bash", rawCode: "$ swift test")
        XCTAssertTrue(safeCmd.runnable)
        XCTAssertEqual(safeCmd.cleanedCommand, "swift test")
        XCTAssertTrue(safeCmd.safeToAutoExecute)

        let dangerCmd = OrbitStageParityLogic.classifyRunnableShellSnippet(language: "sh", rawCode: "rm -rf /tmp/foo")
        XCTAssertTrue(dangerCmd.isPotentiallyDestructive)
        XCTAssertFalse(dangerCmd.safeToAutoExecute)

        // Link target parser & unique suffix resolution
        XCTAssertEqual(
            OrbitLinkTargetParser.parse("vscode://file//Users/jess/Code/orbit/src/main.rs:42:7"),
            .file(rawPath: "/Users/jess/Code/orbit/src/main.rs", startLine: 42, endLine: nil, column: 7)
        )
        XCTAssertEqual(
            OrbitLinkTargetParser.parse("src/app.ts#L10-L25"),
            .file(rawPath: "src/app.ts", startLine: 10, endLine: 25, column: nil)
        )
        XCTAssertEqual(
            OrbitLinkTargetParser.parse("http://localhost:5173/preview"),
            .browser(url: "http://localhost:5173/preview")
        )
        XCTAssertNil(OrbitLinkTargetParser.parse("javascript:alert(1)"))
        XCTAssertEqual(
            OrbitLinkTargetParser.resolveUniqueWorkspaceFileSuffix(
                candidate: "orbit-cli/src/main.rs",
                workspaceFiles: ["crates/orbit-cli/src/main.rs", "README.md"]
            ),
            "crates/orbit-cli/src/main.rs"
        )

        // Subagent tree DFS, CJK-safe matcher & plan helpers
        let nodes = [
            OrbitSubagentTreeNode(key: "root", callId: "c1", title: "设计评审官", status: .running, childHostId: "h1", childAgentId: "a1", depth: 1, sortOrder: 10),
            OrbitSubagentTreeNode(key: "child", callId: "c2", title: "AuditBot", status: .completed, childHostId: "h1", childAgentId: "a2", parentAgentId: "a1", depth: 2, sortOrder: 5),
        ]
        let ordered = OrbitSubagentTreeLogic.orderSubagentTree(nodes)
        XCTAssertEqual(ordered.map(\.key), ["root", "child"])

        let matcher = OrbitSubagentTreeLogic.buildSubagentNameMatcher(subagents: nodes)
        let segs = matcher?.splitText("请让设计评审官和AuditBot复核，但忽略MyAuditBotName") ?? []
        let linked = segs.compactMap { seg -> String? in
            if case let .subagent(text, _) = seg { return text }
            return nil
        }
        XCTAssertEqual(linked, ["设计评审官", "AuditBot"])

        XCTAssertEqual(
            OrbitSubagentTreeLogic.resolvePlanReviewHeaderTitle(planTitle: "ExitPlanMode", title: "Native Plan", fallbackTitle: "Plan"),
            "Native Plan"
        )
        XCTAssertTrue(
            OrbitSubagentTreeLogic.shouldRenderUserPromptAsDelegatedDirective(
                isProviderSubagent: false, turnIndex: 0, hasParentAgent: true, badgeCount: 0
            )
        )
        let kept = OrbitSubagentTreeLogic.filterPlanNoticeSegments(["Plan:\n[x] Done", "Real notice"], hasPlanSteps: true) { $0 }
        XCTAssertEqual(kept, ["Real notice"])
    }

    // MARK: - 6. OrbitWorkbenchParityLogic

    func testWorkbenchGitPatchBranchPatrolFileTreeAnsiOsc133BoardAndPluginSafety() throws {
        // Git Patch extraction & single hunk patch builder
        let diffLines = [
            OrbitGitDiffLine(kind: .hunkHeader, content: "@@ -1,2 +1,3 @@ fn main()"),
            OrbitGitDiffLine(kind: .context, oldLine: 1, newLine: 1, content: "let a = 1;"),
            OrbitGitDiffLine(kind: .removed, oldLine: 2, content: "let b = 2;"),
            OrbitGitDiffLine(kind: .added, newLine: 2, content: "let b = 3;"),
            OrbitGitDiffLine(kind: .added, newLine: 3, content: "let c = 4;"),
        ]
        let hunks = OrbitGitPatch.extractFileHunks(lines: diffLines)
        XCTAssertEqual(hunks.count, 1)
        XCTAssertFalse(hunks[0].truncated)
        let patch = try OrbitGitPatch.buildSingleHunkPatch(filePath: "src/my file.rs", hunk: hunks[0])
        XCTAssertTrue(patch.contains("diff --git a/src/my file.rs b/src/my file.rs"))
        XCTAssertTrue(patch.contains("@@ -1,2 +1,3 @@ fn main()"))
        XCTAssertThrowsError(try OrbitGitPatch.normalizeAndValidatePatchPath("../.git/config"))

        // Branch picker validation & short worktree path
        XCTAssertTrue(OrbitBranchPickerLogic.validateLocalBranchDraft("feat/macos-parity").valid)
        XCTAssertEqual(OrbitBranchPickerLogic.validateLocalBranchDraft("bad..branch").reason, .invalidSyntax)
        XCTAssertEqual(OrbitBranchPickerLogic.formatWorktreeShortPath("/Users/jess/Code/worktrees/feat-x"), "…/worktrees/feat-x")

        // PR Patrol Codable + verdict + prompt
        let finding = OrbitPatrolFinding(
            id: "f1", severity: .p0, category: .security, filePath: "src/auth.rs",
            startLine: 10, endLine: 12, title: "Token leak", summary: "Do not log secret"
        )
        let report = OrbitPatrolReport(baseRef: "main", headRef: "feat", prNumber: 99, durationMs: 1250, findings: [finding])
        let reportData = try JSONEncoder().encode(report)
        let decodedReport = try JSONDecoder().decode(OrbitPatrolReport.self, from: reportData)
        XCTAssertEqual(decodedReport, report)
        XCTAssertEqual(OrbitPatrolReportModel.computeVerdict(report), .blocked)
        XCTAssertTrue(OrbitPatrolReportModel.formatPatrolFixPrompt(finding: finding).contains("src/auth.rs:L10-L12"))

        // Git Collab prompts
        XCTAssertEqual(OrbitGitCollabLogic.deriveDefaultPrTitle(branch: "feat/native-liquid-glass"), "Native liquid glass")
        let prStatus = OrbitPrStatusSummary(
            number: 42,
            title: "Native macOS",
            checks: [OrbitPrCheckItem(name: "swift-test", state: .failing, rawConclusion: "failure")],
            reviewComments: [OrbitPrReviewCommentItem(author: "alice", body: "Please guard nil", path: "App.swift", line: 20)]
        )
        XCTAssertTrue(OrbitGitCollabLogic.formatFixFailingCiPrompt(prStatus).contains("swift-test"))
        XCTAssertTrue(OrbitGitCollabLogic.formatFixReviewCommentsPrompt(prStatus).contains("App.swift:L20"))

        // File Tree + Semantic SF Symbols + git status bubbling
        XCTAssertEqual(OrbitFileTreeModel.sfSymbolName(forFilename: "Cargo.lock"), "lock.doc")
        XCTAssertEqual(OrbitFileTreeModel.sfSymbolName(forFilename: "OrbitApp.swift"), "chevron.left.forwardslash.chevron.right")
        let tree = OrbitFileTreeModel.buildFileTree(
            paths: ["src/core/main.swift", "README.md"],
            gitStatusByPath: ["src/core/main.swift": "M"]
        )
        XCTAssertEqual(tree.first?.name, "src")
        XCTAssertEqual(tree.first?.hasDirtyDescendants, true)
        XCTAssertEqual(tree.first?.children.first?.hasDirtyDescendants, true)

        // ANSI SGR parser (16/256/truecolor + \r collapse)
        let ansiRaw = "progress 10%\r\u{001B}[1;38;2;255;128;0mDone\u{001B}[0m"
        let ansiLines = OrbitAnsiParser.parseLogLines(ansiRaw)
        XCTAssertEqual(ansiLines.count, 1)
        XCTAssertEqual(ansiLines[0].plain, "Done")
        XCTAssertEqual(ansiLines[0].spans?.first?.style?.bold, true)
        XCTAssertEqual(ansiLines[0].spans?.first?.style?.fg, .rgb(r: 255, g: 128, b: 0))

        // OSC 133 tracker
        var osc = OrbitOsc133Tracker(maxBlocks: 200)
        osc.handleOsc(data: "A", row: 0, col: 0, nowMs: 100)
        osc.handleOsc(data: "B", row: 0, col: 2, nowMs: 110)
        osc.handleOsc(data: "C", row: 1, col: 0, nowMs: 120, readLine: { $0 == 0 ? "$ swift test" : "" })
        let finished = osc.handleOsc(data: "D;0", row: 3, col: 0, nowMs: 500)
        XCTAssertEqual(finished?.count, 1)
        XCTAssertEqual(finished?.first?.commandLine, "swift test")
        XCTAssertEqual(finished?.first?.exitCode, 0)

        // BOARD.md parser
        let board = OrbitBoardParser.parse("""
        # Mission Workspace
        ## Goal
        - Ship native macOS parity
        ## Decisions & Contracts
        - (Record shared APIs here)
        - Zero unsafe Rust
        ## Tasks
        - [x] Batch 0 logic
        """)
        XCTAssertEqual(board.extractedGoal, "Ship native macOS parity")
        XCTAssertEqual(board.sections.map(\.kind), [.decisions, .tasks])
        XCTAssertFalse(board.sections[0].markdown.contains("Record shared APIs"))

        // Plugin UI safety
        XCTAssertTrue(OrbitPluginUiSafety.isSafePluginUrl("https://orbit.dev/docs"))
        XCTAssertTrue(OrbitPluginUiSafety.isSafePluginUrl("mailto:team@orbit.dev"))
        XCTAssertFalse(OrbitPluginUiSafety.isSafePluginUrl("javascript:alert(1)"))
        XCTAssertFalse(OrbitPluginUiSafety.isSafePluginUrl("file:///etc/passwd"))
        let tokens = OrbitPluginUiSafety.tokenizeSafeMarkdownLine("Click [ok](https://orbit.dev) and [bad](javascript:x) **now**")
        XCTAssertEqual(tokens, [
            .text("Click "),
            .link(label: "ok", href: "https://orbit.dev"),
            .text(" and "),
            .text("bad"),
            .text(" "),
            .strong("now"),
        ])
    }

    // MARK: - 7. OrbitSettingsDomainModels

    func testSettingsDomainModelsAndTrilingualSearchCatalog() {
        // Task routing: 10 canonical roles & preset reset preserves custom role
        XCTAssertEqual(OrbitCanonicalTaskRole.allCases.count, 10)
        let customPolicy = OrbitTaskRoutingPolicy(
            preset: .custom,
            roleRules: [
                OrbitTaskRoleRule(role: "coding", preferredProviders: ["codex"]),
                OrbitTaskRoleRule(role: "my_custom_role", preferredProviders: ["claude_code"]),
            ]
        )
        XCTAssertEqual(OrbitTaskRoutingModel.countCustomRoleOverrides(customPolicy), 1)
        let backToAuto = OrbitTaskRoutingModel.buildPresetPolicy(customPolicy, preset: .autoZeroConfig)
        XCTAssertEqual(backToAuto.roleRules.map(\.role), ["my_custom_role"])

        // Permission rules filter & scope grouping
        let rules = [
            OrbitPermissionRuleRecord(
                id: "r1", decision: .allow, scopeKind: .host,
                toolKind: .shell, patternKind: .commandPrefix, pattern: "cargo test", source: .alwaysAllowGrant
            ),
            OrbitPermissionRuleRecord(
                id: "r2", decision: .deny, scopeKind: .project, projectCwd: "/Users/jess/Code/orbit",
                toolKind: .fileWrite, patternKind: .pathGlob, pattern: "*.env", source: .manual
            ),
        ]
        XCTAssertEqual(OrbitPermissionRulesModel.filterRules(rules, query: "", filter: .deny).map(\.id), ["r2"])
        XCTAssertEqual(OrbitPermissionRulesModel.groupRulesByScope(rules).count, 2)

        // IDE migration unexpected overwrite detection
        let preview = [OrbitIdeMigrationItem(source: "a", destination: "/x", decision: .create)]
        let executed = [OrbitIdeMigrationItem(source: "a", destination: "/x", decision: .overwrite)]
        XCTAssertEqual(OrbitIdeMigrationModel.unexpectedOverwrites(preview: preview, result: executed), ["/x"])

        // Hermes credentials grouping
        XCTAssertEqual(OrbitHermesAccountModels.parseHermesSlotId("hermes:custom:lumina:k1")?.pool, "custom:lumina")
        let hermesSlots = [
            OrbitHermesAccountSlotRecord(provider: "acp", slotId: "hermes:openai-codex:s2", label: "Work", isDefault: false, createdAtMs: 20),
            OrbitHermesAccountSlotRecord(provider: "acp", slotId: "hermes:openai-codex:s1", label: "Main", isDefault: true, createdAtMs: 30),
        ]
        let hermesGroups = OrbitHermesAccountModels.groupCredentialsByPool(hermesSlots)
        XCTAssertEqual(hermesGroups.first?.credentials.map(\.slotId), ["hermes:openai-codex:s1", "hermes:openai-codex:s2"])

        // Accounts quota grouping & depletion forecast
        let quotaWindows = [
            OrbitQuotaWindowRecord(label: "Claude & GPT Models · Weekly Limit Remaining", usedPercent: 80),
            OrbitQuotaWindowRecord(label: "Gemini Models · Weekly Limit Remaining", usedPercent: 20),
        ]
        let groupedQuotas = OrbitAccountsQuotaLogic.groupQuotaWindows(provider: "antigravity", windows: quotaWindows)
        XCTAssertEqual(groupedQuotas.map(\.group), ["Gemini Models", "Claude & GPT Models"])
        let forecast = OrbitAccountsQuotaLogic.estimateDepletionForecast(usedPercent: 60, elapsedHours: 3, resetsInHours: 4)
        XCTAssertEqual(forecast?.willDepleteBeforeReset, true)

        // Personal Agent briefing partitioning & router host selection
        let mission = OrbitBriefingMissionRecord(
            root: OrbitBriefingWorkerRecord(hostId: "h1", agentId: "a1", title: "Release", state: "running"),
            workers: [OrbitBriefingWorkerRecord(hostId: "h1", agentId: "a2", title: "Tests", state: "done")]
        )
        let partitioned = OrbitPersonalAgentBriefingModel.partitionBriefingWorkers(
            missions: [mission],
            otherActive: [],
            needsYou: [],
            liveAgentsByKey: [
                "h1::a1": OrbitLiveBriefingAgentRecord(hostId: "h1", agentId: "a1", statusState: "running", isRunning: true),
                "h1::a2": OrbitLiveBriefingAgentRecord(hostId: "h1", agentId: "a2", statusState: "idle", latestSeq: 5),
            ]
        )
        XCTAssertEqual(partitioned.inProgressCount, 1)
        XCTAssertEqual(partitioned.completedWorkers.count, 1)
        XCTAssertEqual(partitioned.completedWorkers.first?.lineage, "Release → Tests")

        let recHost = OrbitPersonalAgentBriefingModel.selectRecommendedRouterHost([
            OrbitRouterHostCapability(hostId: "local", hostName: "Mac", online: true, recommendedScore: 80, hermesInstalled: true, isLocal: true),
            OrbitRouterHostCapability(hostId: "remote", hostName: "Box", online: true, recommendedScore: 80, hermesInstalled: true, isLocal: false),
        ])
        XCTAssertEqual(recHost?.hostId, "remote")

        // Settings 4-group 16-destination map + trilingual search + ComposerFooterBar telemetry toggle
        XCTAssertEqual(OrbitSettingsNavGroupId.allCases.count, 4)
        XCTAssertEqual(OrbitSettingsSearchCatalog.destinations.count, 16)
        XCTAssertTrue(OrbitSettingsSearchCatalog.entries.contains(where: { $0.id == "settings.composerFooter" }))
        XCTAssertTrue(OrbitSettingsSearchCatalog.search("TTFT").contains(where: { $0.entry.id == "settings.composerFooter" }))
        XCTAssertTrue(OrbitSettingsSearchCatalog.search("首字延迟").contains(where: { $0.entry.id == "settings.composerFooter" }))

        let ipv6Route = OrbitSettingsSearchCatalog.parseHostSettingsSection("host:[::1]:6868:guardian")
        XCTAssertEqual(ipv6Route?.hostId, "[::1]:6868")
        XCTAssertEqual(ipv6Route?.tab, .guardian)

        XCTAssertTrue(OrbitSettingsSearchCatalog.search("免打扰").contains(where: { $0.entry.coreSection == .notifications }))
        XCTAssertTrue(OrbitSettingsSearchCatalog.search("ガーディアン").contains(where: { $0.entry.coreSection == .permissions }))
        XCTAssertTrue(OrbitSettingsSearchCatalog.search("worktree").contains(where: { $0.entry.coreSection == .workspace }))
    }

    func testBatch0ReviewRegressionFixes() throws {
        // 1. CRLF patch-injection guard uses Unicode scalars, rejecting embedded `\r\n`
        let injectedHunk = OrbitDiffHunk(
            oldStart: 1, oldCount: 1, newStart: 1, newCount: 1,
            lines: [OrbitGitDiffLine(kind: .added, content: "ok\r\n+evil")]
        )
        XCTAssertThrowsError(try OrbitGitPatch.buildSingleHunkPatch(filePath: "a.txt", hunk: injectedHunk))

        // 2. CRLF Claude command frontmatter expansion preserves body cleanly
        let crlfTemplate = "---\r\nname: test\r\n---\r\nRun $ARGUMENTS now\r\n"
        XCTAssertEqual(
            OrbitInlineMentionsLogic.expandClaudeCommandArguments(templateContent: crlfTemplate, argumentsText: "unit"),
            "Run unit now"
        )

        // 3. CRLF ANSI log parsing splits PTY lines cleanly while preserving standalone `\r` progress overwrite
        let crlfLogs = OrbitAnsiParser.parseLogLines("line1\r\nprog1\rprog2\r\nline3")
        XCTAssertEqual(crlfLogs.map(\.plain), ["line1", "prog2", "line3"])

        // 4. CRLF fenced code blocks do not leak `<orbit-artifact>` directives
        let crlfMarkdown = "```html\r\n<orbit-artifact id=\"fake\" />\r\n```\r\nReal <orbit-artifact id=\"real\" />"
        let artifacts = OrbitInlineArtifactDirectives.extract(from: crlfMarkdown)
        XCTAssertEqual(artifacts.map(\.id), ["real"])

        // 5. Side panel never allows `activeTabId == splitSecondaryTabId` after closeTab / selectTab / openTab
        var panel = OrbitSidePanelScopeModel()
        let scope = OrbitSessionScopeKey(hostId: "h1", agentId: "a1")
        let tabA = OrbitSidePanelTab(id: "review", kind: .review, title: "Review")
        let tabB = OrbitSidePanelTab(id: "files", kind: .files, title: "Files")
        panel.openTab(tabA, in: scope, nowMs: 1)
        panel.openTab(tabB, in: scope, nowMs: 2)
        panel.selectTab(id: "review", in: scope, nowMs: 3)
        panel.setSplitSecondaryTab(id: "files", in: scope, nowMs: 4)
        XCTAssertEqual(panel.state(for: scope).splitSecondaryTabId, "files")
        panel.selectTab(id: "files", in: scope, nowMs: 5)
        XCTAssertNil(panel.state(for: scope).splitSecondaryTabId)
        panel.selectTab(id: "review", in: scope, nowMs: 6)
        panel.setSplitSecondaryTab(id: "files", in: scope, nowMs: 7)
        panel.closeTab(id: "review", in: scope, nowMs: 8)
        XCTAssertEqual(panel.state(for: scope).activeTabId, "files")
        XCTAssertNil(panel.state(for: scope).splitSecondaryTabId)

        // 6. Fuzzy highlight splitting never loses non-BMP emoji characters when matching half a surrogate pair
        let emojiText = "🚀 deploy 😀"
        let segs = OrbitFuzzyMatcher.splitHighlightSegments(emojiText, indices: [0, 10])
        XCTAssertEqual(segs.map(\.text).joined(), emojiText)

        // 7. Patrol duration rollover rounds total seconds before dividing (`119_600ms` -> `"2m 0s"`, never `"1m 60s"`)
        XCTAssertEqual(OrbitPatrolReportModel.formatDuration(119_600), "2m 0s")
    }

    func testMultiAccountProjectPinningPoolTieBreakAndDraftPrecedence() {
        let slots = [
            OrbitAccountSlotRecord(
                provider: "antigravity",
                slotId: "default",
                label: "Antigravity (Default)",
                accountEmail: "main@example.com",
                isDefault: true,
                isSystemDefault: true,
                authState: .ready
            ),
            OrbitAccountSlotRecord(
                provider: "antigravity",
                slotId: "slot_1",
                label: "Work",
                accountEmail: "work@example.com",
                isDefault: false,
                isSystemDefault: false,
                authState: .ready
            ),
            OrbitAccountSlotRecord(
                provider: "antigravity",
                slotId: "slot_2",
                label: "Personal",
                accountEmail: "personal@example.com",
                isDefault: false,
                isSystemDefault: false,
                authState: .ready
            ),
        ]

        // System default does not count toward the 3 extra managed slots cap.
        XCTAssertEqual(OrbitAccountsQuotaLogic.countExtraManagedSlots(slots, provider: "antigravity"), 2)
        XCTAssertEqual(OrbitAccountsQuotaLogic.countSignedInAccounts(slots, provider: "antigravity"), 3)

        let rootKey = OrbitAccountsQuotaLogic.projectAccountSlotKey(
            hostId: "host_1",
            cwd: "/Users/dev/work/",
            provider: "antigravity"
        )
        XCTAssertEqual(rootKey, "host_1::/Users/dev/work::antigravity")
        let nestedKey = OrbitAccountsQuotaLogic.projectAccountSlotKey(
            hostId: "host_1",
            cwd: "/Users/dev/work/subrepo",
            provider: "antigravity"
        )
        let pinMap = [rootKey: "slot_1", nestedKey: "slot_2"]
        XCTAssertEqual(
            OrbitAccountsQuotaLogic.resolveProjectAccountSlotId(
                from: pinMap,
                hostId: "host_1",
                cwd: "/Users/dev/work/apps/macos",
                provider: "antigravity"
            ),
            "slot_1"
        )
        XCTAssertEqual(
            OrbitAccountsQuotaLogic.resolveProjectAccountSlotId(
                from: pinMap,
                hostId: "host_1",
                cwd: "/Users/dev/work/subrepo/pkg",
                provider: "antigravity"
            ),
            "slot_2"
        )

        let quotas = [
            OrbitQuotaSnapshotRecord(
                provider: "antigravity",
                accountSlotId: "slot_1",
                windows: [
                    OrbitQuotaWindowRecord(label: "Claude & GPT Models · Weekly Quota", usedPercent: 20),
                    OrbitQuotaWindowRecord(label: "Claude & GPT Models · 5-Hour Quota", usedPercent: 85),
                ]
            ),
            OrbitQuotaSnapshotRecord(
                provider: "antigravity",
                accountSlotId: "slot_2",
                windows: [
                    OrbitQuotaWindowRecord(label: "Claude & GPT Models · Weekly Quota", usedPercent: 20),
                    OrbitQuotaWindowRecord(label: "Claude & GPT Models · 5-Hour Quota", usedPercent: 10),
                ]
            ),
        ]

        // Weekly tie (both 80%) picks slot_2 due to higher 5h headroom (90% vs 15%).
        let predicted = OrbitAccountsQuotaLogic.predictLeastUsedWeeklySlot(
            slots: slots,
            quotas: quotas,
            model: "claude-opus-4-6",
            nowMs: 1_000
        )
        XCTAssertEqual(predicted?.slotId, "slot_2")

        // Precedence: draftOverride > projectPin > autoLeastUsed > hostDefault
        let draftResolved = OrbitAccountsQuotaLogic.resolveEffectiveDraftAccount(
            draftOverrideSlotId: "default",
            projectPinnedSlotId: "slot_1",
            slotsForProvider: slots,
            quotas: quotas,
            newSessionStrategy: "least_used_weekly",
            model: "claude-opus-4-6",
            nowMs: 1_000
        )
        XCTAssertEqual(draftResolved.source, .draftOverride)
        XCTAssertEqual(draftResolved.explicitRequestSlotId, "default")

        let projectResolved = OrbitAccountsQuotaLogic.resolveEffectiveDraftAccount(
            draftOverrideSlotId: nil,
            projectPinnedSlotId: "slot_1",
            slotsForProvider: slots,
            quotas: quotas,
            newSessionStrategy: "least_used_weekly",
            model: "claude-opus-4-6",
            nowMs: 1_000
        )
        XCTAssertEqual(projectResolved.source, .projectPin)
        XCTAssertEqual(projectResolved.explicitRequestSlotId, "slot_1")

        let autoResolved = OrbitAccountsQuotaLogic.resolveEffectiveDraftAccount(
            draftOverrideSlotId: nil,
            projectPinnedSlotId: nil,
            slotsForProvider: slots,
            quotas: quotas,
            newSessionStrategy: "least_used_weekly",
            model: "claude-opus-4-6",
            nowMs: 1_000
        )
        XCTAssertEqual(autoResolved.source, .autoLeastUsed)
        XCTAssertEqual(autoResolved.slot?.slotId, "slot_2")
        XCTAssertNil(autoResolved.explicitRequestSlotId)

        // SoonestReset + Standby/Paused roles + Exhausted default/project-pin skipping
        let nowMs: Int64 = 1_770_000_000_000
        let hourMs: Int64 = 3_600_000
        let soonQuotas: [OrbitQuotaSnapshotRecord] = [
            OrbitQuotaSnapshotRecord(
                provider: "antigravity",
                accountSlotId: nil,
                windows: [
                    OrbitQuotaWindowRecord(
                        label: "Claude & GPT Models · 5-Hour Quota",
                        usedPercent: 100,
                        resetsAtMs: nowMs + hourMs
                    ),
                ]
            ),
            OrbitQuotaSnapshotRecord(
                provider: "antigravity",
                accountSlotId: "slot_1",
                windows: [
                    OrbitQuotaWindowRecord(
                        label: "Claude & GPT Models · 5-Hour Quota",
                        usedPercent: 45,
                        resetsAtMs: nowMs + 2 * hourMs
                    ),
                    OrbitQuotaWindowRecord(
                        label: "Claude & GPT Models · Weekly Quota",
                        usedPercent: 30,
                        resetsAtMs: nowMs + 96 * hourMs
                    ),
                ]
            ),
            OrbitQuotaSnapshotRecord(
                provider: "antigravity",
                accountSlotId: "slot_2",
                windows: [
                    OrbitQuotaWindowRecord(
                        label: "Claude & GPT Models · 5-Hour Quota",
                        usedPercent: 92, // 8% remaining < 15% safe headroom floor
                        resetsAtMs: nowMs + hourMs / 2
                    ),
                    OrbitQuotaWindowRecord(
                        label: "Claude & GPT Models · Weekly Quota",
                        usedPercent: 20,
                        resetsAtMs: nowMs + 120 * hourMs
                    ),
                ]
            ),
        ]

        // DefaultSlot skips exhausted default -> picks healthy slot_1 with skippedExhaustedPreferred = true
        let defaultSkip = OrbitAccountsQuotaLogic.resolveEffectiveDraftAccount(
            draftOverrideSlotId: nil,
            projectPinnedSlotId: nil,
            slotsForProvider: slots,
            quotas: soonQuotas,
            newSessionStrategy: "default_slot",
            model: "claude-opus-4-6",
            nowMs: nowMs
        )
        XCTAssertEqual(defaultSkip.source, .autoFallback)
        XCTAssertEqual(defaultSkip.slot?.slotId, "slot_1")
        XCTAssertTrue(defaultSkip.skippedExhaustedPreferred)
        XCTAssertNil(defaultSkip.explicitRequestSlotId)

        // Exhausted project pin falls back to healthy spare automatically
        let projectSkip = OrbitAccountsQuotaLogic.resolveEffectiveDraftAccount(
            draftOverrideSlotId: nil,
            projectPinnedSlotId: "default",
            slotsForProvider: slots,
            quotas: soonQuotas,
            newSessionStrategy: "soonest_reset",
            model: "claude-opus-4-6",
            nowMs: nowMs
        )
        XCTAssertEqual(projectSkip.source, .autoFallback)
        XCTAssertEqual(projectSkip.slot?.slotId, "slot_1")
        XCTAssertTrue(projectSkip.skippedExhaustedPreferred)

        // SoonestReset picks slot_1 (55% >= 15% headroom) over low-headroom slot_2 (8%)
        let soonest = OrbitAccountsQuotaLogic.resolveEffectiveDraftAccount(
            draftOverrideSlotId: nil,
            projectPinnedSlotId: nil,
            slotsForProvider: slots,
            quotas: soonQuotas,
            newSessionStrategy: "soonest_reset",
            model: "claude-opus-4-6",
            nowMs: nowMs
        )
        XCTAssertEqual(soonest.source, .autoSoonestReset)
        XCTAssertEqual(soonest.slot?.slotId, "slot_1")

        // Paused slot_1 falls back to remaining slot_2; availability summary counts ready/total
        let roles = ["antigravity::slot_1": "paused"]
        let pausedFallback = OrbitAccountsQuotaLogic.predictAutoSelectedSlot(
            slots: slots,
            quotas: soonQuotas,
            strategy: "soonest_reset",
            slotRoles: roles,
            model: "claude-opus-4-6",
            nowMs: nowMs
        )
        XCTAssertEqual(pausedFallback?.slotId, "slot_2")

        let summary = OrbitAccountsQuotaLogic.summarizeProviderAvailability(
            slots: slots,
            quotas: soonQuotas,
            slotRoles: roles,
            model: "claude-opus-4-6",
            nowMs: nowMs
        )
        XCTAssertEqual(summary.readyCount, 1)
        XCTAssertEqual(summary.totalSignedIn, 3)
        XCTAssertEqual(summary.earliestExhaustedResetAtMs, nowMs + hourMs)

        // Short (15%) and weekly (10%) headroom thresholds must evaluate independently:
        // 80% short + 12% weekly clears safe headroom.
        let indepMetrics = OrbitSlotPoolQuotaMetrics(
            shortRemaining: 80,
            shortResetsAtMs: nowMs + hourMs,
            weeklyRemaining: 12,
            weeklyResetsAtMs: nowMs + 48 * hourMs,
            effectiveRemaining: 12,
            earliestResetAtMs: nowMs + hourMs,
            isExhausted: false
        )
        XCTAssertTrue(indepMetrics.meetsSafeHeadroom)
    }
}
