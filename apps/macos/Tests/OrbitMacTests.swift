import AppKit
import os
import OrbitAppleDesign
import OrbitAppleLogic
import SwiftUI
import XCTest
@testable import OrbitMac

final class OrbitMacTests: XCTestCase {
    func testCrossBlockSelectionForwardReverseAndMarkdownReconstruction() {
        let controller = OrbitStageSelectionController()
        controller.updateBlocks([
            ("t1::prompt", "Explain Orbit shim isolation.", "Explain Orbit shim isolation."),
            ("t1::reply::0", "Shim Isolation", "## Shim Isolation"),
            ("t1::reply::1", "Every agent runs inside setsid orbit shim.", "Every agent runs inside `setsid` orbit shim."),
            ("t1::reply::2", "let isolated = true", "```swift\nlet isolated = true\n```"),
        ])

        // Forward drag from middle of block 0 across blocks 1 & 2 into middle of block 3.
        controller.beginSelection(at: OrbitStageSelectionPoint(blockKey: "t1::prompt", utf16Offset: 8))
        controller.extendSelection(to: OrbitStageSelectionPoint(blockKey: "t1::reply::2", utf16Offset: 12))

        let plain = controller.selectedPlainText()
        XCTAssertEqual(
            plain,
            "Orbit shim isolation.\n\nShim Isolation\n\nEvery agent runs inside setsid orbit shim.\n\nlet isolated"
        )

        let md = controller.selectedMarkdownText()
        XCTAssertTrue(md?.contains("## Shim Isolation") == true)
        XCTAssertTrue(md?.contains("`setsid`") == true)
        XCTAssertTrue(md?.hasPrefix("Orbit shim isolation.") == true)
        XCTAssertTrue(md?.hasSuffix("let isolated") == true)

        // Reverse drag (bottom-up) produces identical ordered selection bounds and text.
        controller.beginSelection(at: OrbitStageSelectionPoint(blockKey: "t1::reply::2", utf16Offset: 12))
        controller.extendSelection(to: OrbitStageSelectionPoint(blockKey: "t1::prompt", utf16Offset: 8))
        XCTAssertEqual(controller.selectedPlainText(), plain)

        // O(1) local ranges for each block match exact slices.
        XCTAssertEqual(controller.selectedLocalRange(forBlockKey: "t1::prompt"), NSRange(location: 8, length: 21))
        XCTAssertEqual(controller.selectedLocalRange(forBlockKey: "t1::reply::0"), NSRange(location: 0, length: 14))
        XCTAssertEqual(controller.selectedLocalRange(forBlockKey: "t1::reply::2"), NSRange(location: 0, length: 12))

        // Updating blocks preserves selection if endpoints survive, and clamps cleanly.
        controller.updateBlocks([
            ("t1::prompt", "Explain Orbit shim isolation.", "Explain Orbit shim isolation."),
            ("t1::reply::0", "Shim Isolation", "## Shim Isolation"),
            ("t1::reply::1", "Every agent runs inside setsid orbit shim.", "Every agent runs inside `setsid` orbit shim."),
            ("t1::reply::2", "let iso", "```swift\nlet iso\n```"),
        ])
        XCTAssertEqual(controller.selectedLocalRange(forBlockKey: "t1::reply::2"), NSRange(location: 0, length: 7))
    }

    func testTextFinderBinarySearchAndGlobalRangeMapping() {
        let controller = OrbitStageSelectionController()
        controller.updateBlocks([
            ("b0", "alpha beta gamma", "alpha beta gamma"),
            ("b1", "delta beta epsilon", "delta beta epsilon"),
            ("b2", "zeta omega", "zeta omega"),
        ])

        let matches = controller.findAllMatches(for: "beta")
        XCTAssertEqual(matches.count, 2)

        // First match in b0 ("beta" at offset 6)
        let first = matches[0]
        XCTAssertEqual(first, NSRange(location: 6, length: 4))
        controller.selectGlobalRange(first)
        XCTAssertEqual(controller.selectedPlainText(), "beta")

        // Second match in b1 (after b0(16) + '\n'(1) + "delta "(6) = 23)
        let second = matches[1]
        XCTAssertEqual(second, NSRange(location: 23, length: 4))
        controller.selectGlobalRange(second)
        XCTAssertEqual(controller.selectedPlainText(), "beta")

        let chunk = controller.finderChunk(at: second.location)
        XCTAssertEqual(chunk?.string, "delta beta epsilon")
        XCTAssertEqual(chunk?.effectiveRange.location, 17)
    }

    @MainActor
    func testStageDocumentViewPrependAnchorPreservationZeroDrift() {
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 880, height: 640))
        let docView = OrbitStageDocumentView(frame: NSRect(x: 0, y: 0, width: 880, height: 640))
        scrollView.documentView = docView

        let initialEntries = OrbitStageBenchmarkEngine.makeSyntheticEntries(turnCount: 40, startIndex: 100)
        docView.applyEntries(initialEntries, preserveTopAnchor: false)

        // Scroll midway through the conversation.
        let targetOriginY: CGFloat = 1_420
        scrollView.contentView.setBoundsOrigin(NSPoint(x: 0, y: targetOriginY))
        scrollView.reflectScrolledClipView(scrollView.contentView)

        let beforeAnchor = docView.captureTopVisibleAnchor(at: targetOriginY)
        XCTAssertNotNil(beforeAnchor)

        // Prepend 25 older turns (100 blocks) synchronously while preserving reading anchor!
        let olderEntries = OrbitStageBenchmarkEngine.makeSyntheticEntries(turnCount: 25, startIndex: 75)
        docView.applyEntries(olderEntries + initialEntries, preserveTopAnchor: true)

        let afterOriginY = scrollView.contentView.bounds.origin.y
        XCTAssertGreaterThan(afterOriginY, targetOriginY + 500, "Scroll origin must shift downward to accommodate prepended turns")

        if let beforeAnchor,
           let slotAfter = docView.slots.first(where: { $0.blockKey == beforeAnchor.blockKey }) {
            let drift = abs((afterOriginY - slotAfter.frame.minY) - beforeAnchor.intraOffsetY)
            XCTAssertLessThan(drift, 0.5, "Expected <= 0.5pt prepend anchor drift, got \(drift)pt")
        } else {
            XCTFail("Expected anchored block to survive prepend")
        }
    }

    @MainActor
    func testPhase2Entry1000TurnBenchmarkCustomDocumentViewVsSingleNSTextView() {
        let comparison = OrbitStageBenchmarkEngine.runComparison(turnCount: 1_000, scrollFrames: 120)
        print(comparison.summaryLine)

        // Verify custom virtualized document view meets RFC §5.2 120Hz frame budget (< 8.33ms) and zero-drift prepend!
        XCTAssertEqual(comparison.customDocumentView.blockCount, 4_000)
        XCTAssertLessThan(
            comparison.customDocumentView.prependAnchorDriftPt,
            0.5,
            "Custom document view must preserve reading anchor within 0.5pt on prepend"
        )
        XCTAssertLessThan(
            comparison.customDocumentView.scrollFrameP95Ms,
            16.6,
            "Custom document view p95 scroll frame time exceeded 60fps floor: \(comparison.customDocumentView.scrollFrameP95Ms)ms"
        )
    }

    @MainActor
    func testWindowPreferencesClampingAndPersistence() {
        let suite = "dev.orbit.macos.tests.prefs.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defer { defaults.removePersistentDomain(forName: suite) }

        let prefs = OrbitMacWindowPreferences(defaults: defaults)
        prefs.readingFontSize = 99
        prefs.codeFontSize = 3
        prefs.uiScale = 2.5
        prefs.appearanceMode = .dark

        XCTAssertEqual(prefs.readingFontSize, OrbitPlatformDensity.maxReadingFontSize)
        XCTAssertEqual(prefs.codeFontSize, OrbitPlatformDensity.minCodeFontSize)
        XCTAssertEqual(prefs.uiScale, OrbitPlatformDensity.maxUIScale)
        XCTAssertEqual(prefs.resolvedPalette(for: .light), OrbitPalette.raycastObsidian)

        let reloaded = OrbitMacWindowPreferences(defaults: defaults)
        XCTAssertEqual(reloaded.readingFontSize, OrbitPlatformDensity.maxReadingFontSize)
        XCTAssertEqual(reloaded.codeFontSize, OrbitPlatformDensity.minCodeFontSize)
        XCTAssertEqual(reloaded.appearanceMode, .dark)
    }

    @MainActor
    func testSurrogatePairSafeSelectionZoomReflowAndExactFinderGlyphRects() {
        // 1. Surrogate-pair safe selection across multi-byte emoji ("🚀" = 2 UTF-16 code units).
        let controller = OrbitStageSelectionController()
        controller.updateBlocks([("e0", "Hi 🚀 Orbit", "Hi 🚀 Orbit")])
        // Intentional mid-surrogate offset 4 (inside 🚀 at UTF-16 3..5) must snap cleanly without crashing.
        controller.beginSelection(at: OrbitStageSelectionPoint(blockKey: "e0", utf16Offset: 4))
        controller.extendSelection(to: OrbitStageSelectionPoint(blockKey: "e0", utf16Offset: 11))
        XCTAssertEqual(controller.selectedPlainText(), "🚀 Orbit")

        // 2. Style signature change (zoom/font) & horizontal narrowing must reflow layout cleanly.
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 920, height: 600))
        let docView = OrbitStageDocumentView(frame: NSRect(x: 0, y: 0, width: 920, height: 600))
        scrollView.documentView = docView

        let entriesSmall = OrbitStageRichTextBuilder.buildEntries(
            turns: [],
            isDark: true,
            density: .macOSPointerDefault
        )
        XCTAssertTrue(entriesSmall.isEmpty)

        let sampleEntries = OrbitStageBenchmarkEngine.makeSyntheticEntries(turnCount: 3, startIndex: 0)
        docView.styleSignature = "14|12.5|1.0|1"
        docView.applyEntries(sampleEntries)
        let wideHeight = docView.frame.height

        // Narrowing viewport must shrink width and wrap text taller (never stick at historic max width!).
        scrollView.frame = NSRect(x: 0, y: 0, width: 460, height: 600)
        docView.applyEntries(sampleEntries)
        XCTAssertLessThanOrEqual(docView.frame.width, 461)
        XCTAssertGreaterThan(docView.frame.height, wideHeight)

        // 3. NSTextFinderClient.rects(forCharacterRange:) must return tight glyph rects, not entire textRect.
        let matches = docView.selectionController.findAllMatches(for: "Refactor")
        XCTAssertFalse(matches.isEmpty)
        if let firstMatch = matches.first,
           let rects = docView.rects(forCharacterRange: firstMatch)?.map(\.rectValue),
           let firstGlyphRect = rects.first,
           let slot = docView.slots.first {
            XCTAssertGreaterThan(firstGlyphRect.width, 10)
            XCTAssertLessThan(firstGlyphRect.width, slot.textRect.width * 0.75)
            XCTAssertLessThan(firstGlyphRect.height, slot.textRect.height + 1)
        } else {
            XCTFail("Expected non-empty glyph rects for NSTextFinder match")
        }
    }

    func testComposerSlashAndAtAutocompleteParserRankingAndSpaceQuoting() {
        // 1. Slash command triggers strictly at line start (not mid-line file paths like `a/b`).
        let slashAtStart = OrbitComposerCompletionParser.activeToken(in: "/pl", cursorUtf16Offset: 3)
        XCTAssertEqual(slashAtStart?.trigger, .slash)
        XCTAssertEqual(slashAtStart?.query, "pl")
        XCTAssertEqual(slashAtStart?.replaceRange, NSRange(location: 0, length: 3))

        let slashAfterNewline = OrbitComposerCompletionParser.activeToken(in: "hello\n/rev", cursorUtf16Offset: 10)
        XCTAssertEqual(slashAfterNewline?.trigger, .slash)
        XCTAssertEqual(slashAfterNewline?.query, "rev")

        XCTAssertNil(OrbitComposerCompletionParser.activeToken(in: "check src/app", cursorUtf16Offset: 13))

        // 2. `@` triggers after start/whitespace and rejects emails (`user@domain`).
        XCTAssertNil(OrbitComposerCompletionParser.activeToken(in: "mail user@orbit", cursorUtf16Offset: 15))
        let atWithEmojiPrefix = OrbitComposerCompletionParser.activeToken(in: "🚀 @App", cursorUtf16Offset: 7)
        XCTAssertEqual(atWithEmojiPrefix?.trigger, .at)
        XCTAssertEqual(atWithEmojiPrefix?.query, "App")
        XCTAssertEqual(atWithEmojiPrefix?.replaceRange, NSRange(location: 3, length: 4))

        // 3. Ranking prioritizes prefix > word-boundary > substring, and quotes spaces on insertion.
        let ranked = OrbitComposerCompletionRanker.rank(
            trigger: .at,
            query: "app",
            slashCommands: [],
            workspaceFiles: ["docs/mapping.md", "Sources/App/My App.swift", "Sources/app.swift"],
            agentHandles: [("app-reviewer", "Review", "MacBook")],
            limit: 8
        )
        XCTAssertEqual(ranked.first?.insertionText, "@Sources/app.swift")
        if let spacedFile = ranked.first(where: { $0.insertionText == "@Sources/App/My App.swift" }),
           let token = atWithEmojiPrefix {
            let applied = OrbitComposerCompletionParser.apply(item: spacedFile, replacing: token, in: "🚀 @App")
            XCTAssertEqual(applied.text, "🚀 @\"Sources/App/My App.swift\" ")
            XCTAssertEqual(applied.cursorUtf16Offset, (applied.text as NSString).length)
        } else {
            XCTFail("Expected spaced workspace file in ranked autocomplete results")
        }
    }

    @MainActor
    func testOutlineRailBuilderAndDocumentViewJumpAndActiveTurnTracking() {
        let entries = OrbitStageBenchmarkEngine.makeSyntheticEntries(turnCount: 12, startIndex: 0)
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 920, height: 480))
        let docView = OrbitStageDocumentView(frame: NSRect(x: 0, y: 0, width: 920, height: 480))
        scrollView.documentView = docView
        docView.applyEntries(entries)

        // Jump directly to turn 8's first block and confirm active viewport turn tracks it.
        docView.scrollToBlockKey("bench-turn-8::prompt")
        let visibleTurn = docView.topVisibleTurnKey(at: scrollView.contentView.bounds.origin.y)
        XCTAssertEqual(visibleTurn, "bench-turn-8")

        // Verify outline builder handles empty turns cleanly.
        let emptyOutline = OrbitStageOutlineBuilder.build(turns: [], entries: entries)
        XCTAssertTrue(emptyOutline.isEmpty)
    }

    @MainActor
    func testMediaModalityClassificationAndMediaCardRenderEntry() {
        XCTAssertEqual(OrbitMacMediaModality.classify(mediaKind: "", mimeType: "image/png", pathOrUrl: "x"), .image)
        XCTAssertEqual(OrbitMacMediaModality.classify(mediaKind: "pdf", mimeType: "", pathOrUrl: "spec.bin"), .pdf)
        XCTAssertEqual(OrbitMacMediaModality.classify(mediaKind: "", mimeType: "", pathOrUrl: "https://example.com/demo.mp4"), .video)
        XCTAssertEqual(OrbitMacMediaModality.classify(mediaKind: "", mimeType: "audio/mpeg", pathOrUrl: "clip"), .audio)
        XCTAssertEqual(OrbitMacMediaModality.classify(mediaKind: "", mimeType: "application/octet-stream", pathOrUrl: "archive.bin"), .unknown)

        // Security invariant: raw `file://` URLs must NEVER bypass workspace confinement.
        XCTAssertNil(OrbitMacAppStore.isAllowedDirectRemoteMediaURL("file:///etc/passwd"))
        XCTAssertNil(OrbitMacAppStore.isAllowedDirectRemoteMediaURL("javascript:alert(1)"))
        XCTAssertNotNil(OrbitMacAppStore.isAllowedDirectRemoteMediaURL("https://example.com/demo.png"))

        let mediaEntry = OrbitStageRenderEntry(
            blockKey: "m0",
            turnKey: "t0",
            kind: .mediaCard(pathOrUrl: "screenshots/home.png", alt: "Home Preview", mediaKind: "image"),
            attributedText: NSAttributedString(string: "Home Preview\nscreenshots/home.png"),
            plainText: "Home Preview\nscreenshots/home.png",
            markdownText: "![Home Preview](screenshots/home.png)"
        )
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
        let docView = OrbitStageDocumentView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
        scrollView.documentView = docView
        docView.applyEntries([mediaEntry])

        XCTAssertEqual(docView.slots.count, 1)
        XCTAssertNotNil(docView.slots.first?.previewButtonRect)
    }

    @MainActor
    func testRemoteFirstFleetUpgradePlannerAndUpdaterDefaults() {
        let targets = OrbitMacFleetUpgradePlanner.orderedRemoteFirstTargets(from: [
            OrbitMacFleetUpgradeTarget(hostId: "local", displayName: "MacBook Pro", isLocal: true, isOnline: true),
            OrbitMacFleetUpgradeTarget(hostId: "h-z", displayName: "Zeta GPU", isLocal: false, isOnline: true),
            OrbitMacFleetUpgradeTarget(hostId: "h-off", displayName: "Offline Node", isLocal: false, isOnline: false),
            OrbitMacFleetUpgradeTarget(hostId: "h-a", displayName: "Alpha Build", isLocal: false, isOnline: true),
        ])
        XCTAssertEqual(targets.map(\.hostId), ["h-a", "h-z"])

        let updater = OrbitMacUpdaterController()
        XCTAssertEqual(updater.channel, .beta)
        XCTAssertTrue(updater.feedURLString.contains("appcast.xml"))
        XCTAssertTrue(updater.canCheckForUpdates)
    }

    @MainActor
    func testUpdaterGitHubReleaseTagParsingAndFallbackCheck() async {
        XCTAssertEqual(
            OrbitMacUpdaterController.extractReleaseTag(from: "https://github.com/danielgaoyy/orbit/releases/tag/v0.16.8"),
            "v0.16.8"
        )
        XCTAssertEqual(
            OrbitMacUpdaterController.extractReleaseTag(from: "https://github.com/danielgaoyy/orbit/releases/tag/v0.16.8/?ref=latest#top"),
            "v0.16.8"
        )
        XCTAssertNil(OrbitMacUpdaterController.extractReleaseTag(from: "https://github.com/danielgaoyy/orbit/releases/latest"))
        XCTAssertNil(OrbitMacUpdaterController.extractReleaseTag(from: "https://github.com/danielgaoyy/orbit/releases/tag/.."))

        let newerUpdater = OrbitMacUpdaterController(
            currentVersionOverride: "0.16.7",
            latestTagResolver: { _, _ in "v0.16.8" }
        )
        let newerStatus = await newerUpdater.checkForUpdatesAsync(userInitiated: true)
        XCTAssertEqual(newerStatus, .updateAvailable("0.16.8"))
        XCTAssertEqual(newerUpdater.availableUpdateVersion, "0.16.8")
        XCTAssertEqual(
            newerUpdater.availableUpdateReleaseNotesURL?.absoluteString,
            "https://github.com/danielgaoyy/orbit/releases/tag/v0.16.8"
        )
        XCTAssertNil(newerUpdater.lastCheckError)

        let upToDateUpdater = OrbitMacUpdaterController(
            currentVersionOverride: "0.16.8",
            latestTagResolver: { _, _ in "v0.16.8" }
        )
        let upToDateStatus = await upToDateUpdater.checkForUpdatesAsync(userInitiated: true)
        XCTAssertEqual(upToDateStatus, .upToDate)
        XCTAssertNil(upToDateUpdater.availableUpdateVersion)
        XCTAssertNil(upToDateUpdater.availableUpdateReleaseNotesURL)

        let failingUpdater = OrbitMacUpdaterController(
            currentVersionOverride: "0.16.8",
            latestTagResolver: { _, _ in
                throw NSError(
                    domain: "OrbitTest",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "offline"]
                )
            }
        )
        let failedStatus = await failingUpdater.checkForUpdatesAsync(userInitiated: false)
        XCTAssertEqual(failedStatus, .failed("offline"))
        XCTAssertEqual(failingUpdater.lastCheckError, "offline")
    }

    @MainActor
    func testRemoteFleetPreflightDoesNotEnterReadyToRelaunchWithoutNewerAppUpdate() async throws {
        let core = try OrbitMobileCore.openInMemory()
        let remoteHost = FfiHostCard(
            hostId: "h-devbox",
            displayName: "devbox",
            hostname: "devbox.local",
            customName: nil,
            sshAlias: nil,
            routeMode: .auto,
            remoteDaemonPort: 6868,
            customDirectEndpoint: nil,
            viaSshTunnel: false,
            lastPingMs: 10,
            daemonVersion: "0.16.9",
            daemonProtocolVersion: 4,
            clientProtocolVersion: 4,
            osArch: "linux-x86_64",
            daemonPubkeyB64: "",
            directEndpoints: [],
            relayUrl: nil,
            connectionState: .onlineDirect,
            lastError: nil,
            availableProviders: [.codex],
            workspaceCount: 1,
            agentCount: 1,
            pendingApprovalCount: 0,
            supportsServerQueue: true,
            isLocal: false,
            meshParticipate: false,
            composerDraftSyncSupported: true
        )

        // 1. Already up-to-date app: upgrading remote daemons (or empty remote fleet) must settle back to `.upToDate`, never `.readyToRelaunch`.
        let upToDateUpdater = OrbitMacUpdaterController(
            currentVersionOverride: "0.16.9",
            latestTagResolver: { _, _ in "v0.16.9" }
        )
        upToDateUpdater.remoteHostUpgradeHandlerForTesting = { _, _, _, _ in nil }
        let checkedStatus = await upToDateUpdater.checkForUpdatesAsync(userInitiated: false)
        XCTAssertEqual(checkedStatus, .upToDate)

        let remoteErrors = await upToDateUpdater.runRemoteFirstFleetUpgradePreflight(
            core: core,
            hosts: [remoteHost]
        )
        XCTAssertTrue(remoteErrors.isEmpty)
        XCTAssertEqual(upToDateUpdater.status, .upToDate)
        XCTAssertFalse(upToDateUpdater.hasAvailableAppUpdate)
        XCTAssertNil(
            OrbitMacSidebarUpdatePillModel.resolve(
                updaterStatus: upToDateUpdater.status,
                availableUpdateVersion: upToDateUpdater.availableUpdateVersion,
                dismissedAppUpdateVersion: nil,
                dismissedPausedUpdateSummary: nil,
                upgradingHostIds: upToDateUpdater.upgradingHostIds,
                activeHost: remoteHost,
                allHosts: [remoteHost],
                clientVersion: "0.16.9",
                dismissedVersionMismatchByHost: [:]
            )
        )

        let emptyTargetsErrors = await upToDateUpdater.runRemoteFirstFleetUpgradePreflight(
            core: core,
            hosts: []
        )
        XCTAssertTrue(emptyTargetsErrors.isEmpty)
        XCTAssertEqual(upToDateUpdater.status, .upToDate)

        // 2. Failed remote preflight followed by successful retry still returns to `.upToDate` when no app update exists.
        upToDateUpdater.remoteHostUpgradeHandlerForTesting = { _, _, _, _ in "transient wire error" }
        let failedRemoteErrors = await upToDateUpdater.runRemoteFirstFleetUpgradePreflight(
            core: core,
            hosts: [remoteHost]
        )
        XCTAssertEqual(failedRemoteErrors.count, 1)
        if case .pausedWithFailures = upToDateUpdater.status {
            // expected
        } else {
            XCTFail("Expected pausedWithFailures, got \(upToDateUpdater.status)")
        }

        upToDateUpdater.remoteHostUpgradeHandlerForTesting = { _, _, _, _ in nil }
        let retriedErrors = await upToDateUpdater.runRemoteFirstFleetUpgradePreflight(
            core: core,
            hosts: [remoteHost]
        )
        XCTAssertTrue(retriedErrors.isEmpty)
        XCTAssertEqual(upToDateUpdater.status, .upToDate)
        XCTAssertNil(upToDateUpdater.lastCheckError)

        // 3. Unchecked `.idle` updater or failed release check settles to `.idle` (neither `.readyToRelaunch` nor falsely `.upToDate`).
        let idleUpdater = OrbitMacUpdaterController(
            currentVersionOverride: "0.16.9",
            latestTagResolver: { _, _ in
                throw NSError(domain: "OrbitTest", code: -1, userInfo: [NSLocalizedDescriptionKey: "offline"])
            }
        )
        idleUpdater.remoteHostUpgradeHandlerForTesting = { _, _, _, _ in nil }
        let idlePreflightErrors = await idleUpdater.runRemoteFirstFleetUpgradePreflight(
            core: core,
            hosts: [remoteHost]
        )
        XCTAssertTrue(idlePreflightErrors.isEmpty)
        XCTAssertEqual(idleUpdater.status, .idle)

        _ = await idleUpdater.checkForUpdatesAsync(userInitiated: false)
        XCTAssertEqual(idleUpdater.status, .failed("offline"))
        let afterOfflineCheckErrors = await idleUpdater.runRemoteFirstFleetUpgradePreflight(
            core: core,
            hosts: [remoteHost]
        )
        XCTAssertTrue(afterOfflineCheckErrors.isEmpty)
        XCTAssertEqual(idleUpdater.status, .idle)
        XCTAssertNil(idleUpdater.lastCheckError)

        // 4. When a strictly newer desktop update IS available:
        //    - Standalone remote preflight (non-Sparkle) settles to `.updateAvailable` — NEVER fake `.readyToRelaunch`.
        //    - `installAvailableUpdateWithRemoteGate` runs remote preflight -> downloads/verifies/stages DMG -> requests app termination.
        let newerUpdater = OrbitMacUpdaterController(
            currentVersionOverride: "0.16.9",
            latestTagResolver: { _, _ in "v0.16.10" }
        )
        newerUpdater.remoteHostUpgradeHandlerForTesting = { _, _, _, _ in nil }
        let newerStatus = await newerUpdater.checkForUpdatesAsync(userInitiated: false)
        XCTAssertEqual(newerStatus, .updateAvailable("0.16.10"))
        XCTAssertTrue(newerUpdater.hasAvailableAppUpdate)

        let preflightOnlyErrors = await newerUpdater.runRemoteFirstFleetUpgradePreflight(
            core: core,
            hosts: [remoteHost]
        )
        XCTAssertTrue(preflightOnlyErrors.isEmpty)
        XCTAssertEqual(newerUpdater.status, .updateAvailable("0.16.10"))
        XCTAssertEqual(
            OrbitMacSidebarUpdatePillModel.resolve(
                updaterStatus: newerUpdater.status,
                availableUpdateVersion: newerUpdater.availableUpdateVersion,
                dismissedAppUpdateVersion: nil,
                dismissedPausedUpdateSummary: nil,
                upgradingHostIds: newerUpdater.upgradingHostIds,
                activeHost: remoteHost,
                allHosts: [remoteHost],
                clientVersion: "0.16.9",
                dismissedVersionMismatchByHost: [:]
            ),
            .appUpdate(version: "0.16.10", isReadyToRelaunch: false)
        )

        // Failed DMG download/verify must surface `.failed`, never `.readyToRelaunch`, and must NOT terminate.
        var terminateCount = 0
        newerUpdater.terminateForUpdateHandler = { terminateCount += 1 }
        newerUpdater.appUpdateInstallerForTesting = { _, _, _, onStage in
            onStage(.downloading(progress: 0.4, detail: "Downloading v0.16.10…"))
            throw NSError(
                domain: "OrbitTest",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "SHA-256 mismatch"]
            )
        }
        let failedInstallErrors = await newerUpdater.installAvailableUpdateWithRemoteGate(
            core: core,
            hosts: [remoteHost]
        )
        XCTAssertEqual(failedInstallErrors, ["SHA-256 mismatch"])
        XCTAssertEqual(newerUpdater.status, .failed("SHA-256 mismatch"))
        XCTAssertFalse(newerUpdater.isInstallingUpdate)
        XCTAssertEqual(terminateCount, 0)
        XCTAssertEqual(newerUpdater.availableUpdateVersion, "0.16.10")

        // Successful DMG stage transitions to `.installingAppUpdate` and invokes termination handler.
        newerUpdater.appUpdateInstallerForTesting = { _, targetVer, _, onStage in
            onStage(.downloading(progress: 0.5, detail: "Downloading v\(targetVer)…"))
            onStage(.verifying(detail: "Verifying v\(targetVer)…"))
            onStage(.installing(detail: "Installing v\(targetVer)…"))
        }
        let gatedErrors = await newerUpdater.installAvailableUpdateWithRemoteGate(
            core: core,
            hosts: [remoteHost]
        )
        XCTAssertTrue(gatedErrors.isEmpty)
        if case let .installingAppUpdate(version, _) = newerUpdater.status {
            XCTAssertEqual(version, "0.16.10")
        } else {
            XCTFail("Expected installingAppUpdate, got \(newerUpdater.status)")
        }
        XCTAssertEqual(terminateCount, 1)
    }

    @MainActor
    func testRemoteFleetUpgradeSkipsHostsAlreadyAtTargetVersionAndRetriesOnlyFailedHosts() async throws {
        let targets = OrbitMacFleetUpgradePlanner.orderedRemoteFirstTargets(
            from: [
                OrbitMacFleetUpgradeTarget(hostId: "local", displayName: "Local Mac", isLocal: true, isOnline: true, daemonVersion: "0.16.8"),
                OrbitMacFleetUpgradeTarget(hostId: "h-equal", displayName: "Alpha AlreadyNew", isLocal: false, isOnline: true, daemonVersion: "0.16.10"),
                OrbitMacFleetUpgradeTarget(hostId: "h-ahead", displayName: "Beta Ahead", isLocal: false, isOnline: true, daemonVersion: "0.16.11"),
                OrbitMacFleetUpgradeTarget(hostId: "h-old", displayName: "Gamma Behind", isLocal: false, isOnline: true, daemonVersion: "0.16.9"),
                OrbitMacFleetUpgradeTarget(hostId: "h-unknown", displayName: "Delta Unknown", isLocal: false, isOnline: true, daemonVersion: nil),
                OrbitMacFleetUpgradeTarget(hostId: "h-offline", displayName: "Epsilon Offline", isLocal: false, isOnline: false, daemonVersion: "0.16.8"),
            ],
            targetVersion: "0.16.10"
        )
        XCTAssertEqual(targets.map(\.hostId), ["h-unknown", "h-old"])

        func makeHost(id: String, name: String, version: String?) -> FfiHostCard {
            FfiHostCard(
                hostId: id,
                displayName: name,
                hostname: "\(id).local",
                customName: nil,
                sshAlias: nil,
                routeMode: .auto,
                remoteDaemonPort: 6868,
                customDirectEndpoint: nil,
                viaSshTunnel: false,
                lastPingMs: 10,
                daemonVersion: version,
                daemonProtocolVersion: 4,
                clientProtocolVersion: 4,
                osArch: "linux-x86_64",
                daemonPubkeyB64: "",
                directEndpoints: [],
                relayUrl: nil,
                connectionState: .onlineDirect,
                lastError: nil,
                availableProviders: [.codex],
                workspaceCount: 1,
                agentCount: 1,
                pendingApprovalCount: 0,
                supportsServerQueue: true,
                isLocal: false,
                meshParticipate: false,
                composerDraftSyncSupported: true
            )
        }

        let core = try OrbitMobileCore.openInMemory()
        let hostAlreadyNew = makeHost(id: "h-new", name: "Alpha New", version: "0.16.10")
        let hostOldOk = makeHost(id: "h-ok", name: "Beta OK", version: "0.16.9")
        let hostOldFlaky = makeHost(id: "h-flaky", name: "Gamma Flaky", version: "0.16.9")
        let allHosts = [hostAlreadyNew, hostOldOk, hostOldFlaky]

        let updater = OrbitMacUpdaterController(
            currentVersionOverride: "0.16.9",
            latestTagResolver: { _, _ in "v0.16.10" }
        )
        _ = await updater.checkForUpdatesAsync(userInitiated: false)

        var firstPassIds: [String] = []
        var failFlaky = true
        var appInstallCalls = 0
        var terminateCalls = 0
        updater.remoteHostUpgradeHandlerForTesting = { target, _, _, _ in
            firstPassIds.append(target.hostId)
            if target.hostId == "h-flaky" && failFlaky {
                return "connection reset"
            }
            return nil
        }
        updater.appUpdateInstallerForTesting = { _, _, _, _ in
            appInstallCalls += 1
        }
        updater.terminateForUpdateHandler = { terminateCalls += 1 }

        // Pass 1: h-new skipped, h-ok succeeds, h-flaky fails -> pauses and blocks local DMG install.
        let pass1Errors = await updater.installAvailableUpdateWithRemoteGate(
            core: core,
            hosts: allHosts
        )
        XCTAssertEqual(firstPassIds, ["h-ok", "h-flaky"])
        XCTAssertEqual(pass1Errors.count, 1)
        XCTAssertEqual(appInstallCalls, 0)
        XCTAssertEqual(terminateCalls, 0)
        if case let .pausedWithFailures(failedIds, summary) = updater.status {
            XCTAssertEqual(failedIds, ["h-flaky"])
            XCTAssertTrue(summary.contains("Gamma Flaky"))
        } else {
            XCTFail("Expected pausedWithFailures, got \(updater.status)")
        }

        // Pass 2 (retry): h-new AND already-succeeded h-ok are BOTH skipped; only h-flaky runs, then local app installs!
        firstPassIds.removeAll()
        failFlaky = false
        let pass2Errors = await updater.installAvailableUpdateWithRemoteGate(
            core: core,
            hosts: allHosts
        )
        XCTAssertEqual(firstPassIds, ["h-flaky"])
        XCTAssertTrue(pass2Errors.isEmpty)
        XCTAssertEqual(appInstallCalls, 1)
        XCTAssertEqual(terminateCalls, 1)
    }

    func testMacOSSelfUpdateInstallerValidationChecksumAndScriptSyntax() throws {
        // 1. Channel/asset/bundle ID resolution.
        let beta = OrbitMacSelfUpdateInstaller.resolveAssetAndExpectedBundleId(bundleIdentifier: "dev.orbit.desktop.beta")
        XCTAssertEqual(beta.assetName, "Orbit-macOS-Native-AppleSilicon.dmg")
        XCTAssertEqual(beta.expectedBundleId, "dev.orbit.desktop.beta")
        let ga = OrbitMacSelfUpdateInstaller.resolveAssetAndExpectedBundleId(bundleIdentifier: "dev.orbit.desktop")
        XCTAssertEqual(ga.assetName, "Orbit-macOS-AppleSilicon.dmg")
        XCTAssertEqual(ga.expectedBundleId, "dev.orbit.desktop")

        // 2. Release tag validation & downgrade protection.
        XCTAssertEqual(
            try OrbitMacSelfUpdateInstaller.validateUpgradeTargetTag("0.16.10", currentVersion: "0.16.9"),
            "v0.16.10"
        )
        XCTAssertEqual(
            try OrbitMacSelfUpdateInstaller.validateUpgradeTargetTag("V0.17.0-beta.1", currentVersion: "0.16.10"),
            "v0.17.0-beta.1"
        )
        XCTAssertThrowsError(
            try OrbitMacSelfUpdateInstaller.validateUpgradeTargetTag("0.16.9", currentVersion: "0.16.9")
        )
        XCTAssertThrowsError(
            try OrbitMacSelfUpdateInstaller.validateUpgradeTargetTag("0.16.8", currentVersion: "0.16.9")
        )
        XCTAssertThrowsError(
            try OrbitMacSelfUpdateInstaller.validateUpgradeTargetTag("../v0.16.10", currentVersion: "0.16.9")
        )

        // 3. HTTPS allowlist & fixed download URLs.
        XCTAssertTrue(OrbitMacSelfUpdateInstaller.isAllowedGitHubReleaseDownloadURL(URL(string: "https://github.com/danielgaoyy/orbit/releases/download/v0.16.10/SHA256SUMS.txt")))
        XCTAssertTrue(OrbitMacSelfUpdateInstaller.isAllowedGitHubReleaseDownloadURL(URL(string: "https://objects.githubusercontent.com/some/path")))
        XCTAssertTrue(OrbitMacSelfUpdateInstaller.isAllowedGitHubReleaseDownloadURL(URL(string: "https://release-assets.githubusercontent.com/some/path")))
        XCTAssertFalse(OrbitMacSelfUpdateInstaller.isAllowedGitHubReleaseDownloadURL(URL(string: "http://github.com/danielgaoyy/orbit")))
        XCTAssertFalse(OrbitMacSelfUpdateInstaller.isAllowedGitHubReleaseDownloadURL(URL(string: "https://evil.example/Orbit.dmg")))

        // 4. SHA256SUMS parsing & real file hashing.
        let sampleManifest = """
        # release sums
        aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa  Orbit-macOS-AppleSilicon.dmg
        b94d27b9934d3e08a52e52d7da7dabfac484efe37a5380ee9088f7ace2efcde9  *Orbit-macOS-Native-AppleSilicon.dmg
        """
        XCTAssertEqual(
            OrbitMacSelfUpdateInstaller.parseExpectedSha256(from: sampleManifest, assetName: "Orbit-macOS-Native-AppleSilicon.dmg"),
            "b94d27b9934d3e08a52e52d7da7dabfac484efe37a5380ee9088f7ace2efcde9"
        )
        XCTAssertNil(
            OrbitMacSelfUpdateInstaller.parseExpectedSha256(from: sampleManifest, assetName: "Orbit-Missing.dmg")
        )

        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbit-updater-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let helloFile = tmpRoot.appendingPathComponent("hello.bin")
        try Data("hello world".utf8).write(to: helloFile)
        XCTAssertEqual(
            try OrbitMacSelfUpdateInstaller.computeFileSha256Hex(at: helloFile),
            "b94d27b9934d3e08a52e52d7da7dabfac484efe37a5380ee9088f7ace2efcde9"
        )

        // 5. OS compatibility & Team ID extraction/pinning.
        XCTAssertNoThrow(
            try OrbitMacSelfUpdateInstaller.checkMacOSBundleOSCompatibility(hostOSVersion: "15.2", bundleMinOSVersion: "14.0")
        )
        XCTAssertThrowsError(
            try OrbitMacSelfUpdateInstaller.checkMacOSBundleOSCompatibility(hostOSVersion: "13.6.1", bundleMinOSVersion: "14.0")
        )
        XCTAssertEqual(
            OrbitMacSelfUpdateInstaller.extractTeamIdentifier(fromCodesignOutput: "Executable=/Applications/Orbit.app\nTeamIdentifier=AB12CD34EF\n"),
            "AB12CD34EF"
        )
        XCTAssertNil(
            OrbitMacSelfUpdateInstaller.extractTeamIdentifier(fromCodesignOutput: "TeamIdentifier=not set\n")
        )
        XCTAssertNoThrow(try OrbitMacSelfUpdateInstaller.verifyTeamIdentifier(expectedTeamId: "AB12CD34EF", candidateTeamId: "AB12CD34EF"))
        XCTAssertThrowsError(try OrbitMacSelfUpdateInstaller.verifyTeamIdentifier(expectedTeamId: "AB12CD34EF", candidateTeamId: "ZZZZZ99999"))
        XCTAssertThrowsError(try OrbitMacSelfUpdateInstaller.verifyTeamIdentifier(expectedTeamId: "AB12CD34EF", candidateTeamId: nil))

        // 6. Private staging dir creation, stale sweep & startup reconciliation.
        let staleDir = try OrbitMacSelfUpdateInstaller.createPrivateStagingDirectory(in: tmpRoot)
        let activeDir = try OrbitMacSelfUpdateInstaller.createPrivateStagingDirectory(in: tmpRoot)
        XCTAssertTrue(FileManager.default.fileExists(atPath: staleDir.appendingPathComponent(OrbitMacSelfUpdateInstaller.stagingMarkerFilename).path))
        let removed = OrbitMacSelfUpdateInstaller.sweepStaleStagingDirectories(
            in: tmpRoot,
            maxAgeSeconds: 0,
            activeStagingDir: activeDir
        )
        XCTAssertEqual(removed, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleDir.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: activeDir.path))

        let stateFile = tmpRoot.appendingPathComponent("macos-update-state.json")
        try OrbitMacSelfUpdateInstaller.saveTransactionState(
            OrbitMacUpdateTransactionState(
                state: "installing",
                fromVersion: "0.16.9",
                targetVersion: "0.16.10",
                updatedAtMs: 1_700_000_000_000
            ),
            to: stateFile
        )
        XCTAssertEqual(
            OrbitMacSelfUpdateInstaller.reconcileStartupUpdateState(
                currentVersion: "0.16.10",
                stateFileURL: stateFile,
                stagingBaseDir: tmpRoot
            ),
            .completed(version: "0.16.10")
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: stateFile.path))

        try OrbitMacSelfUpdateInstaller.saveTransactionState(
            OrbitMacUpdateTransactionState(
                state: "failed",
                fromVersion: "0.16.9",
                targetVersion: "0.16.10",
                message: "Code signature verification failed",
                updatedAtMs: 1_700_000_000_000
            ),
            to: stateFile
        )
        XCTAssertEqual(
            OrbitMacSelfUpdateInstaller.reconcileStartupUpdateState(
                currentVersion: "0.16.9",
                stateFileURL: stateFile,
                stagingBaseDir: tmpRoot
            ),
            .failed(message: "Code signature verification failed")
        )

        // 7. Detached atomic-swap updater script contains all invariants and passes `/bin/sh -n`.
        let script = OrbitMacSelfUpdateInstaller.buildMacOSDmgUpdaterScript(
            parentPid: 99999,
            targetApp: URL(fileURLWithPath: "/Applications/Orbit.app"),
            sourceApp: activeDir.appendingPathComponent("mount/Orbit.app"),
            mountDir: activeDir.appendingPathComponent("mount"),
            stagingDir: activeDir,
            fromVersion: "0.16.9",
            targetVersion: "0.16.10",
            expectedBundleIdentifier: "dev.orbit.desktop.beta",
            stateFile: stateFile,
            requireCodesign: true,
            expectedTeamId: "AB12CD34EF"
        )
        XCTAssertTrue(script.contains("EXPECTED_BUNDLE_ID='dev.orbit.desktop.beta'"))
        XCTAssertTrue(script.contains("Print :LSMinimumSystemVersion"))
        XCTAssertTrue(script.contains("codesign --verify --deep --strict"))
        XCTAssertTrue(script.contains("xattr -dr com.apple.quarantine"))
        XCTAssertTrue(script.contains("ACTIVE_PREV"))
        XCTAssertTrue(script.contains("EXISTING_CLI_VER"))

        let shProc = Process()
        shProc.executableURL = URL(fileURLWithPath: "/bin/sh")
        shProc.arguments = ["-n", "-c", script]
        let errPipe = Pipe()
        shProc.standardError = errPipe
        try shProc.run()
        shProc.waitUntilExit()
        let errOut = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        XCTAssertEqual(shProc.terminationStatus, 0, "Updater shell script failed /bin/sh -n syntax check: \(errOut)")
    }

    func testSideBySideDiffBuilderPairsRemovedAndAddedBlocksCleanly() {
        let lines: [FfiDiffLine] = [
            FfiDiffLine(kind: .hunkHeader, oldLine: nil, newLine: nil, content: "@@ -1,3 +1,4 @@"),
            FfiDiffLine(kind: .context, oldLine: 1, newLine: 1, content: "let a = 1"),
            FfiDiffLine(kind: .removed, oldLine: 2, newLine: nil, content: "let b = 2"),
            FfiDiffLine(kind: .added, oldLine: nil, newLine: 2, content: "let b = 20"),
            FfiDiffLine(kind: .added, oldLine: nil, newLine: 3, content: "let c = 30"),
            FfiDiffLine(kind: .context, oldLine: 3, newLine: 4, content: "return a + b"),
        ]
        let rows = OrbitSideBySideDiffBuilder.buildRows(from: lines)
        XCTAssertEqual(rows.count, 5)
        XCTAssertTrue(rows[0].isHunkHeader)
        XCTAssertEqual(rows[1].leftLine?.content, "let a = 1")
        XCTAssertEqual(rows[1].rightLine?.content, "let a = 1")
        XCTAssertEqual(rows[2].leftLine?.content, "let b = 2")
        XCTAssertEqual(rows[2].rightLine?.content, "let b = 20")
        XCTAssertNil(rows[3].leftLine)
        XCTAssertEqual(rows[3].rightLine?.content, "let c = 30")
    }

    func testSandboxedWebPolicyAllowsHttpsAndLoopbackAndBlocksFileAndJavascript() throws {
        XCTAssertTrue(OrbitSandboxedWebPolicy.isAllowedNavigationURL(try XCTUnwrap(URL(string: "https://orbit.dev"))))
        XCTAssertTrue(OrbitSandboxedWebPolicy.isAllowedNavigationURL(try XCTUnwrap(URL(string: "http://127.0.0.1:3000/app"))))
        XCTAssertTrue(OrbitSandboxedWebPolicy.isAllowedNavigationURL(try XCTUnwrap(URL(string: "http://localhost:5173"))))
        XCTAssertTrue(OrbitSandboxedWebPolicy.isAllowedNavigationURL(try XCTUnwrap(URL(string: "about:blank"))))
        XCTAssertFalse(OrbitSandboxedWebPolicy.isAllowedNavigationURL(try XCTUnwrap(URL(string: "file:///etc/passwd"))))
        XCTAssertFalse(OrbitSandboxedWebPolicy.isAllowedNavigationURL(try XCTUnwrap(URL(string: "http://evil.example.com"))))
        XCTAssertFalse(OrbitSandboxedWebPolicy.isAllowedNavigationURL(try XCTUnwrap(URL(string: "javascript:alert(1)"))))
        XCTAssertFalse(OrbitSandboxedWebPolicy.isAllowedNavigationURL(try XCTUnwrap(URL(string: "data:text/html,<h1>hi</h1>"))))
        // Inline HTML artifact mode must allow ONLY `about:blank` (no external/loopback redirects!).
        XCTAssertTrue(OrbitSandboxedWebPolicy.isAllowedNavigationURL(try XCTUnwrap(URL(string: "about:blank")), isInlineHtmlMode: true))
        XCTAssertFalse(OrbitSandboxedWebPolicy.isAllowedNavigationURL(try XCTUnwrap(URL(string: "https://orbit.dev")), isInlineHtmlMode: true))
        XCTAssertFalse(OrbitSandboxedWebPolicy.isAllowedNavigationURL(try XCTUnwrap(URL(string: "http://127.0.0.1:6868")), isInlineHtmlMode: true))
    }

    func testLspDiagnosticsAndFimResponseParsers() {
        let diagJson = #"{"diagnostics":[{"line":4,"severity":"error","message":"cannot find value"}]}"#
        let parsed = OrbitEditorDiagnostic.parse(fromLspJson: diagJson)
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(parsed.first?.line, 5)
        XCTAssertEqual(parsed.first?.severity, "error")
        XCTAssertEqual(parsed.first?.message, "cannot find value")

        let fimJson = #"{"completion":"return true"}"#
        XCTAssertEqual(OrbitFimResponseParser.extractCompletionText(fromJson: fimJson), "return true")
        XCTAssertNil(OrbitFimResponseParser.extractCompletionText(fromJson: "{}"))
    }

    @MainActor
    func testTerminalAnsiStripperAndSurfaceRegistryReparentingLifecycle() {
        let stripped = OrbitTerminalHostNSView.stripAnsiControlSequences("\u{1B}[32mOK\u{1B}[0m\r\nDone\u{1B}]0;title\u{07}")
        XCTAssertEqual(stripped, "OK\nDone")
        XCTAssertEqual(OrbitTerminalHostNSView.effectiveRemoteTerminalId("slot-1"), "")
        XCTAssertEqual(OrbitTerminalHostNSView.effectiveRemoteTerminalId("term_uuid_123"), "term_uuid_123")

        let registry = OrbitTerminalSurfaceRegistry.shared
        let s1 = registry.surface(hostId: "h1", terminalId: "t1", slotFallback: 1, desktop: nil, isDark: true, fontSize: 12.5)
        let s2 = registry.surface(hostId: "h1", terminalId: "t1", slotFallback: 1, desktop: nil, isDark: true, fontSize: 12.5)
        XCTAssertTrue(s1 === s2, "Registry must return identical live NSView instance for zero-replay reparenting")
        registry.closeSurface(hostId: "h1", terminalId: "t1")
    }

    @MainActor
    func testAll16SettingsDestinationsAcrossFourGroupsAndSearchFilter() {
        XCTAssertEqual(OrbitMacSettingsSection.allCases.count, 16)
        XCTAssertEqual(OrbitMacSettingsGroup.allCases.count, 4)
        for group in OrbitMacSettingsGroup.allCases {
            let count = OrbitMacSettingsSection.allCases.filter { $0.group == group }.count
            XCTAssertEqual(count, 4, "Each canonical Settings group should hold 4 destinations")
        }
        // Every Settings sidebar destination uses a unique, simple, valid macOS SF Symbol.
        let symbols = OrbitMacSettingsSection.allCases.map(\.systemImage)
        XCTAssertEqual(Set(symbols).count, 16, "Each Settings sidebar item must have a distinct SF Symbol")
        for section in OrbitMacSettingsSection.allCases {
            XCTAssertNotNil(
                NSImage(systemSymbolName: section.systemImage, accessibilityDescription: nil),
                "Expected valid macOS SF Symbol '\(section.systemImage)' for Settings section '\(section.rawValue)'"
            )
        }
        XCTAssertEqual(OrbitMacSettingsSection.general.systemImage, "gearshape")
        XCTAssertEqual(OrbitMacSettingsSection.appearance.systemImage, "paintbrush")
        XCTAssertEqual(OrbitMacSettingsSection.voice.systemImage, "mic")
        XCTAssertEqual(OrbitMacSettingsSection.quotas.systemImage, "chart.bar")
        XCTAssertEqual(OrbitMacSettingsSection.routing.systemImage, "signpost.right")
        XCTAssertEqual(OrbitMacSettingsSection.sandbox.systemImage, "shield")
        XCTAssertEqual(OrbitMacSettingsSection.security.systemImage, "lock")
        XCTAssertEqual(OrbitMacSettingsSection.plugins.systemImage, "puzzlepiece")
        XCTAssertEqual(OrbitMacSettingsSection.skills.systemImage, "book.closed")
        XCTAssertEqual(OrbitMacSettingsSection.automations.systemImage, "clock")
        XCTAssertEqual(OrbitMacSettingsSection.migration.systemImage, "square.and.arrow.down")

        // Settings sidebar rail aligns with Tauri Desktop's 240pt sidebar width.
        XCTAssertEqual(OrbitMacSettingsWindowController.sidebarMinWidth, 240)
        XCTAssertEqual(OrbitMacSettingsWindowController.sidebarIdealWidth, 240)
        XCTAssertGreaterThanOrEqual(OrbitMacSettingsWindowController.sidebarMaxWidth, 240)

        let quotaMatches = OrbitMacSettingsSection.matching(query: "credits")
        XCTAssertEqual(quotaMatches, [.quotas])
        let hotkeyMatches = OrbitMacSettingsSection.matching(query: "hotkey")
        XCTAssertEqual(hotkeyMatches, [.shortcuts])
    }

    @MainActor
    func testGlobalHotkeyPresetsAndPreferencesPersistence() throws {
        let suiteName = "dev.orbit.tests.hotkey.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let prefs = OrbitMacWindowPreferences(defaults: defaults)
        XCTAssertEqual(prefs.globalHotkeyPreset, .controlOptionSpace)
        XCTAssertTrue(prefs.showMenuBarItem)

        prefs.globalHotkeyPreset = .optionSpace
        prefs.showMenuBarItem = false

        let reloaded = OrbitMacWindowPreferences(defaults: defaults)
        XCTAssertEqual(reloaded.globalHotkeyPreset, .optionSpace)
        XCTAssertFalse(reloaded.showMenuBarItem)
    }

    func testLegacyTauriLaunchAgentMigrationPreservesDaemonPlist() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("orbit-launch-agents-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let legacyDesktopPlist = tempDir.appendingPathComponent("dev.orbit.desktop.plist")
        let daemonPlist = tempDir.appendingPathComponent("dev.orbit.daemon.plist")
        try Data("<plist/>".utf8).write(to: legacyDesktopPlist)
        try Data("<plist/>".utf8).write(to: daemonPlist)

        let detected = OrbitMacLaunchAtLoginService.detectLegacyTauriLaunchAgents(in: tempDir)
        XCTAssertEqual(detected.map(\.lastPathComponent), ["dev.orbit.desktop.plist"])

        let migrated = OrbitMacLaunchAtLoginService.migrateLegacyTauriAutostartIfNeeded(
            launchAgentsDir: tempDir,
            registerNativeService: false,
            runLaunchctlBootout: false
        )
        XCTAssertEqual(migrated.count, 1)
        XCTAssertFalse(fm.fileExists(atPath: legacyDesktopPlist.path))
        XCTAssertTrue(fm.fileExists(atPath: daemonPlist.path), "Daemon LaunchAgent must NEVER be removed!")
    }

    @MainActor
    func testSidebarToolbarPlacesSearchInSidebarAndRemovesRightPaneNewSession() throws {
        let identifiers = MainWorkspaceWindowController.defaultToolbarItemIdentifiers
        let separatorIdx = try XCTUnwrap(identifiers.firstIndex(of: .sidebarTrackingSeparator))
        let inspectorSepIdx = try XCTUnwrap(
            identifiers.firstIndex(of: MainWorkspaceWindowController.ToolbarID.workbenchTrackingSeparator)
        )
        let sidebarToggleIdx = try XCTUnwrap(identifiers.firstIndex(of: .toggleSidebar))
        let searchIdx = try XCTUnwrap(identifiers.firstIndex(of: MainWorkspaceWindowController.ToolbarID.commandPalette))
        let inspectorIdx = try XCTUnwrap(identifiers.firstIndex(of: MainWorkspaceWindowController.ToolbarID.toggleInspector))

        // Search lives at the trailing edge of the sidebar toolbar (between toggleSidebar + flexibleSpace and separator).
        XCTAssertLessThan(sidebarToggleIdx, searchIdx)
        XCTAssertLessThan(searchIdx, separatorIdx)
        XCTAssertEqual(identifiers[sidebarToggleIdx + 1], .flexibleSpace)

        // Stage pane toolbar (between sidebar and inspector tracking separators) anchors Breadcrumb + Overview + Actions.
        let stageIdentifiers = Array(identifiers[(separatorIdx + 1)..<inspectorSepIdx])
        XCTAssertEqual(
            stageIdentifiers,
            [
                MainWorkspaceWindowController.ToolbarID.titleBreadcrumb,
                .flexibleSpace,
                MainWorkspaceWindowController.ToolbarID.toggleOverview,
                MainWorkspaceWindowController.ToolbarID.conversationActions,
            ]
        )

        // Inspector segment keeps the Inspector toggle pinned to the window's top-right corner (Apple HIG / Raycast Agents parity).
        let inspectorIdentifiers = Array(identifiers[(inspectorSepIdx + 1)...])
        XCTAssertEqual(
            inspectorIdentifiers,
            [
                .flexibleSpace,
                MainWorkspaceWindowController.ToolbarID.toggleInspector,
            ]
        )
        XCTAssertGreaterThan(inspectorIdx, inspectorSepIdx)

        // Instantiating MainWorkspaceWindowController verifies AppKit toolbar assembly & Search panel trigger.
        let suite = "dev.orbit.macos.tests.toolbar.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = OrbitMacAppStore()
        let prefs = OrbitMacWindowPreferences(defaults: defaults)
        var paletteOpenCount = 0
        let controller = MainWorkspaceWindowController(
            store: store,
            preferences: prefs,
            isPrimaryWindow: false,
            onOpenCommandPalette: { paletteOpenCount += 1 },
            onOpenSettings: {}
        )
        defer { controller.close() }

        let toolbar = try XCTUnwrap(controller.window?.toolbar)
        let searchItem = try XCTUnwrap(
            toolbar.items.first { $0.itemIdentifier == MainWorkspaceWindowController.ToolbarID.commandPalette }
        )
        let target = try XCTUnwrap(searchItem.target)
        let action = try XCTUnwrap(searchItem.action)
        _ = target.perform(action, with: searchItem)
        XCTAssertEqual(paletteOpenCount, 1, "Clicking sidebar Search toolbar item must invoke Command Palette / Search panel")

        controller.focusSidebarSearch()
        XCTAssertEqual(paletteOpenCount, 2, "⇧⌘F sidebar search shortcut must also open the floating Search panel")

        XCTAssertFalse(store.isDraftNewSession)
        controller.startNewSession()
        XCTAssertTrue(store.isDraftNewSession, "Starting a new conversation from sidebar must activate new-session draft state")
    }

    @MainActor
    func testInspectorToolbarSegmentationAndResizePerformancePrimitives() throws {
        // 1. Dynamic update pill inserts inside Stage pane (strictly before `.inspectorTrackingSeparator`).
        let suite = "dev.orbit.macos.tests.resize.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = OrbitMacAppStore()
        let prefs = OrbitMacWindowPreferences(defaults: defaults)
        let controller = MainWorkspaceWindowController(
            store: store,
            preferences: prefs,
            isPrimaryWindow: false,
            windowAutosaveName: "",
            splitViewAutosaveName: "",
            sidebarMigrationDefaultsKey: "orbit.test.sidebar.\(UUID().uuidString)",
            onOpenCommandPalette: {},
            onOpenSettings: {}
        )
        defer { controller.close() }

        // 1. Dynamic `conversationActions` re-insertion stays inside Stage pane (strictly before `workbenchTrackingSeparator`).
        let toolbar = try XCTUnwrap(controller.window?.toolbar)
        if let existingActionsIdx = toolbar.items.firstIndex(where: { $0.itemIdentifier == MainWorkspaceWindowController.ToolbarID.conversationActions }) {
            toolbar.removeItem(at: existingActionsIdx)
        }
        controller.syncDynamicToolbarItems()
        let itemIds = toolbar.items.map(\.itemIdentifier)
        let inspSepIdx = try XCTUnwrap(
            itemIds.firstIndex(of: MainWorkspaceWindowController.ToolbarID.workbenchTrackingSeparator)
        )
        let overviewIdx = try XCTUnwrap(itemIds.firstIndex(of: MainWorkspaceWindowController.ToolbarID.toggleOverview))
        let actionsIdx = try XCTUnwrap(itemIds.firstIndex(of: MainWorkspaceWindowController.ToolbarID.conversationActions))
        let inspectorIdx = try XCTUnwrap(itemIds.firstIndex(of: MainWorkspaceWindowController.ToolbarID.toggleInspector))
        XCTAssertLessThan(overviewIdx, inspSepIdx)
        XCTAssertLessThan(actionsIdx, inspSepIdx)
        XCTAssertGreaterThan(inspectorIdx, inspSepIdx)

        // 2. Overview hosting view keeps `sizingOptions = [.intrinsicContentSize]` constant (never flipped to `[]`).
        XCTAssertEqual(controller.stageController.overviewPanelHostingView?.sizingOptions, [.intrinsicContentSize])
        XCTAssertEqual(controller.stageController.overviewPanelHostingView?.isInteractiveForHitTest, false)

        // 3. `OrbitInspectorTabWidthStore` caches measured widths without SwiftUI `@State` invalidation.
        let tabWidthStore = OrbitInspectorTabWidthStore()
        XCTAssertEqual(tabWidthStore.width(for: "missing"), 80)
        tabWidthStore.widthsById["tab-a"] = 142
        XCTAssertEqual(tabWidthStore.width(for: "tab-a"), 142)

        // 4. `OrbitInlineLinkTextView.measureTightSize` short-circuits single-line unwrapped width probes in O(1).
        let storage = NSTextStorage()
        let lm = NSLayoutManager()
        storage.addLayoutManager(lm)
        let tc = NSTextContainer(containerSize: NSSize(width: 600, height: CGFloat.greatestFiniteMagnitude))
        tc.lineFragmentPadding = 0
        tc.widthTracksTextView = false
        lm.addTextContainer(tc)
        let tv = OrbitInlineLinkTextView(frame: .zero, textContainer: tc)
        let attr = NSAttributedString(
            string: "Short heading",
            attributes: [.font: NSFont.systemFont(ofSize: 15, weight: .semibold)]
        )
        tv.applyAttributedContent(attr, signature: 99_001, isDark: false)
        let base = tv.measureTightSize(forWidth: 600, minHeight: 20)
        let wider = tv.measureTightSize(forWidth: 920, minHeight: 20)
        let narrowerStillFits = tv.measureTightSize(forWidth: 320, minHeight: 20)
        XCTAssertEqual(base.width, wider.width, accuracy: 0.5)
        XCTAssertEqual(base.height, wider.height, accuracy: 0.5)
        XCTAssertEqual(base.width, narrowerStillFits.width, accuracy: 0.5)
        XCTAssertEqual(base.height, narrowerStillFits.height, accuracy: 0.5)

        // 5. True left/right docked Overview layout guarantees zero overlap with conversation & Composer.
        let stageVC = OrbitStageContainerViewController(store: store, preferences: prefs)
        stageVC.loadViewIfNeeded()
        let stageHostWin = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        stageHostWin.contentViewController = stageVC
        stageHostWin.setContentSize(NSSize(width: 1200, height: 800))
        store.workspacePanel = .conversation
        store.selectSession(hostId: "h1", agentId: "ag_split", revealInSidebar: false)
        prefs.isOverviewPanelOpen = true
        stageVC.syncOverviewLayout(deferStoreMutations: false)
        stageVC.view.layoutSubtreeIfNeeded()
        XCTAssertTrue(stageVC.isBottomDockInsideConversationLane)
        XCTAssertEqual(
            stageVC.conversationController.overviewReserveWidth,
            OrbitMacStageOverviewLogic.dockReserveWidth,
            accuracy: 0.5,
            "Full-width conversation stream reserves Overview width internally while keeping its scrollbar pinned to the far-right edge"
        )
        XCTAssertEqual(
            stageVC.conversationHostingFrameForTest.maxX,
            stageVC.view.bounds.maxX,
            accuracy: 0.5,
            "Conversation scroll view must span to the far-right Stage edge so its overlay scrollbar never floats beneath Overview"
        )
        let laneFrame = stageVC.conversationLaneView.frame
        let overviewHost = try XCTUnwrap(stageVC.overviewPanelHostingView)
        let visibleCardMinX = overviewHost.frame.minX + OrbitOverviewHostBleedLayout.leading
        let visibleCardWidth = overviewHost.frame.width - OrbitOverviewHostBleedLayout.leading - OrbitOverviewHostBleedLayout.trailing
        XCTAssertEqual(visibleCardWidth, OrbitMacStageOverviewLogic.panelWidth, accuracy: 0.5)
        XCTAssertEqual(overviewHost.isDockedColumnMode, false, "Liquid Glass card keeps shadow-bleed pass-through")
        XCTAssertLessThanOrEqual(
            laneFrame.maxX,
            visibleCardMinX + 0.5,
            "Left conversation+Composer lane must NEVER overlap the visible Overview Liquid Glass card"
        )
        // Narrow window switches cleanly to full-width lane + popover mode.
        stageHostWin.setContentSize(NSSize(width: 820, height: 800))
        store.isOverviewPopoverOpen = true
        stageVC.syncOverviewLayout(deferStoreMutations: false)
        stageVC.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(stageVC.conversationLaneView.frame.width, 820, accuracy: 0.5)
        XCTAssertEqual(stageVC.overviewPanelHostingView?.isDockedColumnMode, false)
        store.isOverviewPopoverOpen = false

        // 6. Direct `frameDidChangeNotification` keeps `bottomDockInset` synced when Composer shrinks
        //    after Send / draft clear WITHOUT resizing the outer window.
        stageVC.setBottomDockFrameHeightForTest(260)
        stageVC.syncBottomDockHeightIfNeeded(immediate: true)
        XCTAssertEqual(
            stageVC.conversationController.bottomDockInset,
            OrbitStageBottomDockLayout.visibleDockHeight(forHostingViewHeight: 260),
            accuracy: 1.5
        )
        stageVC.setBottomDockFrameHeightForTest(112)
        let dockSyncDeadline = Date(timeIntervalSinceNow: 2.0)
        while abs(stageVC.conversationController.bottomDockInset - stageVC.visibleBottomDockHeightForTest) > 1.5,
              Date() < dockSyncDeadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        XCTAssertEqual(
            stageVC.conversationController.bottomDockInset,
            stageVC.visibleBottomDockHeightForTest,
            accuracy: 1.5,
            "Direct frameDidChangeNotification must shrink bottomDockInset immediately to match real Composer height"
        )
        XCTAssertLessThan(stageVC.conversationController.bottomDockInset, 140)
    }

    @MainActor
    func testStageScrollObserverPreservesBottomPinOnWindowShrink() {
        // 1. Pure resize-pin decision contract: preserve lock on live resize or clip-view resize
        //    unless the user issued an explicit upward scroll-wheel gesture.
        XCTAssertTrue(
            OrbitMacScrollViewObserver.shouldPreserveBottomPinOnResize(
                isLiveResize: true,
                visibleHeightDelta: 0,
                hasUpwardWheelIntent: false
            )
        )
        XCTAssertTrue(
            OrbitMacScrollViewObserver.shouldPreserveBottomPinOnResize(
                isLiveResize: false,
                visibleHeightDelta: -120,
                hasUpwardWheelIntent: false
            )
        )
        XCTAssertFalse(
            OrbitMacScrollViewObserver.shouldPreserveBottomPinOnResize(
                isLiveResize: true,
                visibleHeightDelta: -120,
                hasUpwardWheelIntent: true
            )
        )
        XCTAssertFalse(
            OrbitMacScrollViewObserver.shouldPreserveBottomPinOnResize(
                isLiveResize: false,
                visibleHeightDelta: 0,
                hasUpwardWheelIntent: false
            )
        )

        // 2. Real NSScrollView + NSClipView flipped geometry: shrinking vertically AND wrapping
        //    content taller horizontally must stay pinned at the exact bottom (`0.0pt` drift).
        final class FlippedDocView: NSView {
            override var isFlipped: Bool { true }
        }
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 760, height: 600))
        let docView = FlippedDocView(frame: NSRect(x: 0, y: 0, width: 760, height: 1400))
        scrollView.documentView = docView

        var nearBottomEvents: [Bool] = []
        let observer = OrbitMacScrollViewObserver(
            scopeKey: "h::resize-pin",
            turnsCount: 6,
            turnsOrderVersion: 1,
            contentRevision: 1,
            latestSeq: 6,
            oldestLoadedSeq: 1,
            prependCommitVersion: 0,
            canPaginateTop: false,
            isLoadingOlderTurns: false,
            scrollToBottomNonce: 0,
            scrollToTurnKey: nil,
            scrollToTurnNonce: 0,
            orderedTurnKeys: ["t1", "t2", "t3", "t4", "t5", "t6"],
            anchorRegistry: OrbitMacStageTurnAnchorRegistry(),
            onNearBottomChanged: { nearBottomEvents.append($0) },
            onActiveTurnChanged: { _ in },
            onVisibleTurnWindowChanged: { _ in },
            onFallbackScrollToTurn: { _ in },
            onReachedTop: { _ in }
        )
        let coordinator = observer.makeCoordinator()
        let probe = NSView(frame: .zero)
        docView.addSubview(probe)
        coordinator.syncFromSwiftUI(observer, probeView: probe)
        // Pin cleanly to bottom at initial geometry: 1400 - 600 = 800.
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.08))
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 800, accuracy: 1.0)

        // Horizontal shrink wraps text taller (1400 -> 1850): must stay pinned at 1850 - 600 = 1250.
        docView.setFrameSize(NSSize(width: 520, height: 1850))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 1250, accuracy: 1.0)

        // Vertical shrink (600 -> 420): must stay pinned at 1850 - 420 = 1430 via clip-view frame observer.
        scrollView.setFrameSize(NSSize(width: 520, height: 420))
        scrollView.tile()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.04))
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 1430, accuracy: 1.0)

        // Manual upward scroll detaches bottom lock; subsequent shrink must NOT jump back to bottom.
        scrollView.contentView.setBoundsOrigin(NSPoint(x: 0, y: 400))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        docView.setFrameSize(NSSize(width: 480, height: 2100))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 400, accuracy: 1.0)
        _ = nearBottomEvents
    }

    @MainActor
    func testUnifiedGpuActivitySpinnerScalesAndSizing() {
        XCTAssertEqual(OrbitMacActivitySpinner.Scale.inline.diameter, 13)
        XCTAssertEqual(OrbitMacActivitySpinner.Scale.compact.diameter, 14)
        XCTAssertEqual(OrbitMacActivitySpinner.Scale.regular.diameter, 20)
        XCTAssertGreaterThan(OrbitMacActivitySpinner.Scale.inline.lineWidth, 1.4)
        XCTAssertGreaterThan(OrbitMacActivitySpinner.Scale.compact.lineWidth, 1.5)
        XCTAssertGreaterThan(OrbitMacActivitySpinner.Scale.regular.lineWidth, 1.8)

        let host = NSHostingView(rootView: OrbitMacActivitySpinner(.inline))
        let fitting = host.fittingSize
        XCTAssertEqual(fitting.width, 13, accuracy: 0.5)
        XCTAssertEqual(fitting.height, 13, accuracy: 0.5)
    }

    @MainActor
    func testComposerContextOccupancyPopoverLayoutAndFormatting() {
        let breakdown = FfiContextOccupancyBreakdown(
            agentId: "ag_ctx",
            model: "claude-opus-4-6",
            contextWindowTokens: 200_000,
            totalUsedTokens: 64_000,
            occupancyPercent: 32.0,
            level: .normal,
            segments: [
                FfiContextSegment(category: "system", label: "System", tokens: 12_000, percent: 6.0),
                FfiContextSegment(category: "tools", label: "Tools", tokens: 18_000, percent: 9.0),
                FfiContextSegment(category: "messages", label: "Messages", tokens: 34_000, percent: 17.0),
                FfiContextSegment(category: "free", label: "Free", tokens: 136_000, percent: 68.0),
            ]
        )
        var hovered: String? = nil
        let binding = Binding(get: { hovered }, set: { hovered = $0 })
        let host = NSHostingView(
            rootView: OrbitMacContextOccupancyPopoverView(
                breakdown: breakdown,
                palette: .light,
                hoveredCategory: binding
            )
        )
        let sz = host.fittingSize
        XCTAssertEqual(sz.width, 260, accuracy: 1.0)
        XCTAssertGreaterThan(sz.height, 100)
        XCTAssertEqual(OrbitContextOccupancyLogic.formatTokenCount(200_000), "200.0k")
        XCTAssertEqual(OrbitMacContextOccupancyPopoverView.segmentLabel(category: "tools", fallback: "Tools"), OrbitL10n.tr("Tools"))
    }

    @MainActor
    func testSidebarQuotaSummaryAndPopoverLayout() {
        let qNormal = FfiProviderQuota(
            provider: .claudeCode,
            providerLabel: "Claude Code",
            status: .ready,
            accountSlotId: "slot1",
            accountLabel: "Pro",
            windows: [
                FfiQuotaWindow(label: "5h", usedPercent: 42.0, resetsAtRfc3339: nil, unknown: false),
                FfiQuotaWindow(label: "7d", usedPercent: 18.0, resetsAtRfc3339: nil, unknown: false),
            ],
            creditsRemaining: nil,
            error: nil
        )
        let normalSummary = OrbitMacSidebarQuotaSummary.resolve(from: [qNormal])
        XCTAssertTrue(normalSummary.hasKnownWindow)
        XCTAssertEqual(normalSummary.minRemainingPercent, 58.0, accuracy: 0.5)
        XCTAssertEqual(normalSummary.tier, .normal)

        let qWarn = FfiProviderQuota(
            provider: .codex,
            providerLabel: "Codex",
            status: .ready,
            accountSlotId: "slot2",
            accountLabel: nil,
            windows: [
                FfiQuotaWindow(label: "5h", usedPercent: 78.0, resetsAtRfc3339: nil, unknown: false),
            ],
            creditsRemaining: 12.5,
            error: nil
        )
        let warnSummary = OrbitMacSidebarQuotaSummary.resolve(from: [qNormal, qWarn])
        XCTAssertEqual(warnSummary.tier, .warning)
        XCTAssertEqual(warnSummary.minRemainingPercent, 22.0, accuracy: 0.5)

        // Multi-account parity: one exhausted slot (0%) alongside a healthy slot (91%) for the same
        // provider must stay `.normal` (no false red alarm while usable quota remains).
        let qAgyHealthy = FfiProviderQuota(
            provider: .antigravity,
            providerLabel: "Antigravity",
            status: .ready,
            accountSlotId: "agy1",
            accountLabel: "a@example.com",
            windows: [
                FfiQuotaWindow(label: "Gemini Models · Weekly Limit Remaining", usedPercent: 9.0, resetsAtRfc3339: nil, unknown: false),
            ],
            creditsRemaining: nil,
            error: nil
        )
        let qAgyExhausted = FfiProviderQuota(
            provider: .antigravity,
            providerLabel: "Antigravity",
            status: .ready,
            accountSlotId: "agy2",
            accountLabel: "b@example.com",
            windows: [
                FfiQuotaWindow(label: "Gemini Models · Weekly Limit Remaining", usedPercent: 100.0, resetsAtRfc3339: nil, unknown: false),
            ],
            creditsRemaining: nil,
            error: nil
        )
        let multiAgySummary = OrbitMacSidebarQuotaSummary.resolve(from: [qAgyHealthy, qAgyExhausted])
        XCTAssertEqual(multiAgySummary.tier, .normal)
        XCTAssertEqual(multiAgySummary.minRemainingPercent, 91.0, accuracy: 0.5)

        // Multi-pool & multi-account parity: Antigravity accounts whose Claude/GPT pool is exhausted
        // (0%) while Gemini pool is still healthy (84%) must stay `.normal` for Gemini / unscoped,
        // and only turn `.critical` (red) when EVERY account for the active provider/model is <= 10%.
        let qAgyGeminiHealthyClaudeDead = FfiProviderQuota(
            provider: .antigravity,
            providerLabel: "Antigravity",
            status: .ready,
            accountSlotId: "agy_slot_2",
            accountLabel: "active@example.com",
            windows: [
                FfiQuotaWindow(label: "Gemini Models · Weekly Limit Remaining", usedPercent: 16.0, resetsAtRfc3339: nil, unknown: false),
                FfiQuotaWindow(label: "Claude and GPT models · 5-Hour Limit Remaining", usedPercent: 100.0, resetsAtRfc3339: nil, unknown: false),
            ],
            creditsRemaining: nil,
            error: nil
        )
        let qAgyAllDead = FfiProviderQuota(
            provider: .antigravity,
            providerLabel: "Antigravity",
            status: .ready,
            accountSlotId: "agy_slot_1",
            accountLabel: "backup@example.com",
            windows: [
                FfiQuotaWindow(label: "Gemini Models · Weekly Limit Remaining", usedPercent: 100.0, resetsAtRfc3339: nil, unknown: false),
                FfiQuotaWindow(label: "Claude and GPT models · 5-Hour Limit Remaining", usedPercent: 100.0, resetsAtRfc3339: nil, unknown: false),
            ],
            creditsRemaining: nil,
            error: nil
        )
        let qClaudeDead = FfiProviderQuota(
            provider: .claudeCode,
            providerLabel: "Claude Code",
            status: .ready,
            accountSlotId: "claude_1",
            accountLabel: "claude@example.com",
            windows: [
                FfiQuotaWindow(label: "5h", usedPercent: 100.0, resetsAtRfc3339: nil, unknown: false),
            ],
            creditsRemaining: nil,
            error: nil
        )
        // Active Gemini session stays `.normal` (84%) even when Claude/GPT pool + Claude Code are 0%.
        let activeGeminiSummary = OrbitMacSidebarQuotaSummary.resolve(
            from: [qAgyAllDead, qAgyGeminiHealthyClaudeDead, qClaudeDead],
            activeProvider: .antigravity,
            activeModel: "gemini-4-carbon"
        )
        XCTAssertEqual(activeGeminiSummary.tier, .normal)
        XCTAssertEqual(activeGeminiSummary.minRemainingPercent, 84.0, accuracy: 0.5)

        // Unscoped multi-account summary never turns `.critical` (red) while any account still has quota.
        let unscopedMultiPoolSummary = OrbitMacSidebarQuotaSummary.resolve(
            from: [qAgyAllDead, qAgyGeminiHealthyClaudeDead, qClaudeDead]
        )
        XCTAssertNotEqual(unscopedMultiPoolSummary.tier, .critical)

        // Turns `.critical` (red) ONLY when ALL accounts for the active provider/model are exhausted.
        let activeClaudeOnAgyAllDead = OrbitMacSidebarQuotaSummary.resolve(
            from: [qAgyAllDead, qAgyGeminiHealthyClaudeDead],
            activeProvider: .antigravity,
            activeModel: "claude-opus-5-5"
        )
        XCTAssertEqual(activeClaudeOnAgyAllDead.tier, .critical)
        XCTAssertEqual(activeClaudeOnAgyAllDead.minRemainingPercent, 0.0, accuracy: 0.5)

        // Turns `.critical` (red) unscoped when ALL signed-in accounts across all providers are exhausted.
        let allProvidersDead = OrbitMacSidebarQuotaSummary.resolve(from: [qAgyAllDead, qClaudeDead])
        XCTAssertEqual(allProvidersDead.tier, .critical)

        XCTAssertEqual(
            OrbitMacSidebarQuotaPopoverView.conciseWindowLabel("Gemini Models · Weekly Limit Remaining", providerName: "Antigravity"),
            "Gemini · Weekly"
        )

        let host = NSHostingView(
            rootView: OrbitMacSidebarQuotaPopoverView(
                items: OrbitKeyedProviderQuota.build(from: [qNormal, qWarn]),
                palette: .light,
                onOpenSettings: {}
            )
        )
        XCTAssertEqual(host.fittingSize.width, OrbitMacSidebarQuotaPopoverView.popoverWidth, accuracy: 1.0)
        XCTAssertGreaterThan(host.fittingSize.height, 80)
        XCTAssertEqual(
            OrbitMacSidebarQuotaPopoverView.conciseWindowLabel("Codex · Rate Window", providerName: "Codex"),
            "Rate Window"
        )
        XCTAssertEqual(
            OrbitMacSidebarQuotaPopoverView.conciseWindowLabel("Claude and GPT models · Five Hour", providerName: "Antigravity"),
            "Claude / GPT · 5h"
        )
        XCTAssertEqual(
            OrbitMacSidebarQuotaPopoverView.conciseWindowLabel("Gemini Models · Weekly", providerName: "Antigravity"),
            "Gemini · Weekly"
        )
    }

    @MainActor
    func testSidebarWidthDefaultsNativeNavIconsAndWorkspacePanelRouting() throws {
        // 1. All 3 top sidebar nav items use simple native macOS SF Symbols matching Tauri layout.
        XCTAssertEqual(OrbitMacSidebarNavIcon.newConversation, "plus")
        XCTAssertEqual(OrbitMacSidebarNavIcon.automations, "clock")
        XCTAssertEqual(OrbitMacSidebarNavIcon.personalAgent, "sparkles")
        for symbol in [
            OrbitMacSidebarNavIcon.newConversation,
            OrbitMacSidebarNavIcon.automations,
            OrbitMacSidebarNavIcon.personalAgent,
        ] {
            XCTAssertNotNil(
                NSImage(systemSymbolName: symbol, accessibilityDescription: nil),
                "Expected native macOS SF Symbol '\(symbol)' to resolve cleanly"
            )
        }

        // 2. Sidebar default width is widened to 280pt within 240–420pt bounds.
        let suite = "dev.orbit.macos.tests.sidebar.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = OrbitMacAppStore()
        let prefs = OrbitMacWindowPreferences(defaults: defaults)
        let controller = MainWorkspaceWindowController(
            store: store,
            preferences: prefs,
            isPrimaryWindow: false,
            windowAutosaveName: "",
            splitViewAutosaveName: "",
            sidebarMigrationDefaultsKey: "orbit.test.sidebar.\(UUID().uuidString)",
            onOpenCommandPalette: {},
            onOpenSettings: {}
        )
        defer { controller.close() }

        XCTAssertEqual(MainWorkspaceWindowController.defaultSidebarWidth, 280)
        XCTAssertEqual(controller.sidebarThicknessLimits.min, 240)
        XCTAssertEqual(controller.sidebarThicknessLimits.max, 420)
        XCTAssertGreaterThanOrEqual(
            controller.currentSidebarWidth,
            270,
            "Default sidebar width should open around 280pt (allowing Tahoe floating glass inset; got \(controller.currentSidebarWidth)pt)"
        )
        XCTAssertLessThanOrEqual(
            controller.currentSidebarWidth,
            290,
            "Default sidebar width should not exceed ~280pt (got \(controller.currentSidebarWidth)pt)"
        )

        // 3. Automations & Personal Agent workspace panel routing invariants.
        store.openAutomations()
        XCTAssertEqual(store.workspacePanel, .automations)
        XCTAssertFalse(store.isDraftNewSession)
        XCTAssertNil(store.activeScope)

        store.openPersonalAgent()
        XCTAssertEqual(store.workspacePanel, .personalAgentOverview)
        XCTAssertTrue(store.isPersonalAgentSelected)

        // When a Personal Agent session exists in the briefing, opening Personal Agent jumps directly to it.
        let paRef = FfiBriefingAgentRef(
            hostId: "host-local",
            hostName: "MacBook",
            agentId: "agent-router-1",
            title: "Personal Agent",
            provider: .claudeCode,
            statusLabel: "Idle",
            isBusy: false,
            isAwaiting: false
        )
        store.personalAgentBriefing = FfiPersonalAgentBriefing(
            personalAgent: paRef,
            needsYou: [],
            missions: [],
            otherActive: [],
            waiting: [],
            hosts: [],
            counts: FfiBriefingCounts(needsYou: 2, running: 1, doneRecent: 0, hostsOnline: 1, hostsTotal: 1),
            sinceLastVisit: FfiBriefingSinceLastVisit(completed: 0, autoHandled: 0),
            goalSnapshots: []
        )
        XCTAssertEqual(store.personalAgentNeedsYouCount, 2)

        store.openPersonalAgent()
        XCTAssertEqual(store.workspacePanel, .conversation)
        XCTAssertEqual(store.fleet.selectedHostId, "host-local")
        XCTAssertEqual(store.fleet.selectedAgentId, "agent-router-1")
        XCTAssertTrue(store.isPersonalAgentSelected)

        store.startNewSessionDraft()
        XCTAssertEqual(store.workspacePanel, .conversation)
        XCTAssertTrue(store.isDraftNewSession)
        XCTAssertFalse(store.isPersonalAgentSelected)
    }

    @MainActor
    func testSidebarConversationGlyphPriorityCollapsedBadgesTimeFormatAndProjectControls() {
        func makeAgent(
            id: String = "a1",
            title: String = "Fix sidebar",
            statusLabel: String = "Idle",
            isForegroundRunning: Bool = false,
            hasArmedTimers: Bool = false,
            hasRunningSubagents: Bool = false,
            isAwaitingPermission: Bool = false,
            worktreeBranch: String? = nil,
            isUnread: Bool = false,
            parentAgentId: String? = nil,
            archivedAt: String? = nil
        ) -> FfiAgentCard {
            FfiAgentCard(
                agentId: id,
                workspaceId: "ws1",
                cwd: "/Users/jess/Code/orbit",
                title: title,
                provider: .claudeCode,
                providerLabel: "Claude Code",
                model: nil,
                effort: nil,
                fastMode: false,
                mode: .acceptEdits,
                statusLabel: statusLabel,
                isRunning: isForegroundRunning || hasRunningSubagents,
                hasBackgroundTasks: false,
                hasArmedTimers: hasArmedTimers,
                hasRunningSubagents: hasRunningSubagents,
                hasPendingAsyncWork: hasArmedTimers || hasRunningSubagents,
                isAwaitingPermission: isAwaitingPermission,
                parentAgentId: parentAgentId,
                parentHostId: nil,
                archivedAtRfc3339: archivedAt,
                handle: nil,
                clusterSuggestion: nil,
                worktreeBranch: worktreeBranch,
                taskSummary: nil,
                forkedFromAgentId: nil,
                forkedAtSeq: nil,
                acpAgentId: nil,
                attentionLabel: nil,
                latestSeq: 10,
                createdAtRfc3339: "2026-12-18T10:00:00Z",
                lastHumanPromptAtRfc3339: "2026-12-18T10:00:00Z",
                updatedAtRfc3339: "2026-12-18T12:00:00Z",
                isPinned: false,
                seenSeq: 5,
                isUnread: isUnread,
                queuedPrompts: [],
                labels: [:],
                isPersonalRouter: false,
                isForegroundRunning: isForegroundRunning
            )
        }

        // 1. Left status glyph priority & right spinner / quick-archive rules match Tauri 1:1.
        let awaiting = makeAgent(id: "a-perm", isAwaitingPermission: true)
        XCTAssertEqual(OrbitMacSidebarPresentation.resolveLeftGlyph(agent: awaiting, isWorktree: false, isUnread: true), .awaitingPermissionDot)
        XCTAssertFalse(awaiting.canQuickArchive)

        let errored = makeAgent(id: "a-err", statusLabel: "Error")
        XCTAssertEqual(OrbitMacSidebarPresentation.resolveLeftGlyph(agent: errored, isWorktree: false, isUnread: false), .errorDot)

        let running = makeAgent(id: "a-run", isForegroundRunning: true)
        XCTAssertTrue(running.isRunningOrAsync)
        XCTAssertFalse(running.canQuickArchive)
        XCTAssertEqual(OrbitMacSidebarPresentation.resolveLeftGlyph(agent: running, isWorktree: false, isUnread: false), .none)
        XCTAssertEqual(OrbitMacSidebarPresentation.resolveLeftGlyph(agent: running, isWorktree: true, isUnread: false), .worktreeIcon)

        let timerAgent = makeAgent(id: "a-timer", hasArmedTimers: true)
        XCTAssertTrue(timerAgent.isTimerWaiting)
        XCTAssertFalse(timerAgent.isRunningOrAsync)
        XCTAssertTrue(timerAgent.canQuickArchive)
        XCTAssertEqual(OrbitMacSidebarPresentation.resolveLeftGlyph(agent: timerAgent, isWorktree: false, isUnread: true), .timerIcon)

        let finishedUnread = makeAgent(id: "a-unread", isUnread: true)
        XCTAssertTrue(finishedUnread.canQuickArchive)
        XCTAssertEqual(OrbitMacSidebarPresentation.resolveLeftGlyph(agent: finishedUnread, isWorktree: false, isUnread: true), .unreadDot)

        let worktreeIdle = makeAgent(id: "a-wt", worktreeBranch: "feat/sidebar")
        XCTAssertEqual(OrbitMacSidebarPresentation.resolveLeftGlyph(agent: worktreeIdle, isWorktree: true, isUnread: false), .worktreeIcon)

        // Selected conversation suppresses unread dot.
        let convUnread = FfiSidebarConversation(hostId: "h1", agent: finishedUnread, isWorktree: false, isPinned: false, isUnread: true, seenSeq: 5)
        XCTAssertFalse(
            OrbitMacSidebarPresentation.isEffectiveUnread(
                conversation: convUnread,
                selectedHostId: "h1",
                selectedAgentId: "a-unread",
                isConversationMode: true,
                isDraftNewSession: false
            )
        )
        XCTAssertTrue(
            OrbitMacSidebarPresentation.isEffectiveUnread(
                conversation: convUnread,
                selectedHostId: "h1",
                selectedAgentId: "other",
                isConversationMode: true,
                isDraftNewSession: false
            )
        )

        // 2. Collapsed project badge priority: approval > running > unread > timer > count.
        let convIdle = FfiSidebarConversation(hostId: "h1", agent: makeAgent(id: "a-idle"), isWorktree: false, isPinned: false, isUnread: false, seenSeq: 10)
        let convTimer = FfiSidebarConversation(hostId: "h1", agent: timerAgent, isWorktree: false, isPinned: false, isUnread: false, seenSeq: 10)
        let convRun = FfiSidebarConversation(hostId: "h1", agent: running, isWorktree: false, isPinned: false, isUnread: false, seenSeq: 10)
        let convPerm = FfiSidebarConversation(hostId: "h1", agent: awaiting, isWorktree: false, isPinned: false, isUnread: false, seenSeq: 10)

        XCTAssertEqual(
            OrbitMacSidebarPresentation.resolveCollapsedProjectBadge(conversations: [convIdle], selectedHostId: nil, selectedAgentId: nil, isConversationMode: true, isDraftNewSession: false),
            .count(1)
        )
        XCTAssertEqual(
            OrbitMacSidebarPresentation.resolveCollapsedProjectBadge(conversations: [convIdle, convTimer], selectedHostId: nil, selectedAgentId: nil, isConversationMode: true, isDraftNewSession: false),
            .timer
        )
        XCTAssertEqual(
            OrbitMacSidebarPresentation.resolveCollapsedProjectBadge(conversations: [convTimer, convUnread], selectedHostId: nil, selectedAgentId: nil, isConversationMode: true, isDraftNewSession: false),
            .unread
        )
        XCTAssertEqual(
            OrbitMacSidebarPresentation.resolveCollapsedProjectBadge(conversations: [convUnread, convRun], selectedHostId: nil, selectedAgentId: nil, isConversationMode: true, isDraftNewSession: false),
            .running
        )
        XCTAssertEqual(
            OrbitMacSidebarPresentation.resolveCollapsedProjectBadge(conversations: [convRun, convPerm], selectedHostId: nil, selectedAgentId: nil, isConversationMode: true, isDraftNewSession: false),
            .approval
        )

        // 3. Compact relative time formatting mirrors Tauri.
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let iso = ISO8601DateFormatter()
        XCTAssertEqual(OrbitMacSidebarPresentation.formatCompactRelativeTime(rfc3339: iso.string(from: now.addingTimeInterval(-20)), now: now), "now")
        XCTAssertEqual(OrbitMacSidebarPresentation.formatCompactRelativeTime(rfc3339: iso.string(from: now.addingTimeInterval(-300)), now: now), "5m")
        XCTAssertEqual(OrbitMacSidebarPresentation.formatCompactRelativeTime(rfc3339: iso.string(from: now.addingTimeInterval(-7_200)), now: now), "2h")
        XCTAssertEqual(OrbitMacSidebarPresentation.formatCompactRelativeTime(rfc3339: iso.string(from: now.addingTimeInterval(-3 * 86_400)), now: now), "3d")

        // 4. Promoted deduplication & subagent exclusion inside project conversation list.
        let childConv = FfiSidebarConversation(hostId: "h1", agent: makeAgent(id: "a-sub", parentAgentId: "a-idle"), isWorktree: false, isPinned: false, isUnread: false, seenSeq: 0)
        let project = FfiSidebarProjectGroup(
            id: "h1::/Users/jess/Code/orbit",
            hostId: "h1",
            name: "orbit",
            primaryCwd: "/Users/jess/Code/orbit",
            directories: ["/Users/jess/Code/orbit"],
            gitBranch: "main",
            isGitRepo: true,
            nestedGitRepos: [],
            pinnedProjectId: nil,
            isHomeWorkspace: false,
            sortWeightMs: 100,
            sortOrderKey: "h1::/Users/jess/Code/orbit",
            conversations: [convIdle, convUnread, childConv],
            workspaces: [],
            unclassifiedConversations: [convIdle, convUnread, childConv]
        )
        let filtered = OrbitMacSidebarPresentation.visibleUnclassifiedConversations(
            for: project,
            promotedKeys: [OrbitMacSidebarPresentation.threadKey(hostId: "h1", agentId: "a-unread")]
        )
        XCTAssertEqual(filtered.map(\.agent.agentId), ["a-idle"])

        // 5. Store sort/filter/collapse mutations (activeUnread filter forces projects open).
        let store = OrbitMacAppStore()
        store.setSidebarSort(.alphabetical)
        XCTAssertEqual(store.fleet.sort, .alphabetical)

        store.toggleProjectCollapsed(project.id)
        XCTAssertTrue(store.isProjectCollapsed(project))

        store.setSidebarFilter(.activeUnread)
        XCTAssertEqual(store.fleet.filter, .activeUnread)
        XCTAssertFalse(store.isProjectCollapsed(project), "Active & unread filter must auto-expand collapsed projects")

        store.setSidebarFilter(.all)
        XCTAssertTrue(store.isProjectCollapsed(project))

        store.setAllProjectsCollapsed([project.id], collapsed: false)
        XCTAssertFalse(store.isProjectCollapsed(project))
    }

    @MainActor
    func testSidebarConversationLeftGlyphSlotAlwaysReservesWidthWhenEmpty() {
        let glyphs: [OrbitMacSidebarLeftGlyph] = [
            .none,
            .timerIcon,
            .unreadDot,
            .awaitingPermissionDot,
            .errorDot,
            .worktreeIcon,
        ]
        var measuredTitleMinX: [CGFloat] = []

        for glyph in glyphs {
            var recordedX: CGFloat = -1
            let row = HStack(spacing: 7) {
                OrbitMacSidebarLeftGlyphSlot(glyph: glyph, worktreeBranch: "feat/test")
                Text("Conversation Title")
                    .font(.system(size: 12.5))
                    .background(
                        GeometryReader { proxy in
                            Color.clear.onAppear {
                                recordedX = proxy.frame(in: .named("row")).minX
                            }
                        }
                    )
                Spacer(minLength: 4)
            }
            .padding(.horizontal, 8)
            .frame(width: 240, height: 28)
            .coordinateSpace(name: "row")
            .environment(\.orbitPalette, OrbitPalette.light)

            let host = NSHostingView(rootView: row)
            host.frame = NSRect(x: 0, y: 0, width: 240, height: 28)
            let window = NSWindow(
                contentRect: host.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            window.orderOut(nil)

            XCTAssertGreaterThan(recordedX, 0, "Expected layout measurement for glyph \(glyph)")
            measuredTitleMinX.append(recordedX)
        }

        // Expected X: 8pt leading padding + 16pt reserved icon slot + 7pt HStack spacing = 31pt.
        let baseline = measuredTitleMinX[0]
        XCTAssertEqual(baseline, 31, accuracy: 0.5, "Empty glyph slot must still reserve 16pt + 7pt spacing")
        for (idx, minX) in measuredTitleMinX.enumerated() {
            XCTAssertEqual(
                minX,
                baseline,
                accuracy: 0.5,
                "Title minX drifted for glyph \(glyphs[idx]): got \(minX), expected \(baseline)"
            )
        }
    }

    @MainActor
    func testFirstLaunchWindowAspectRatioAndToolbarHeaderLiquidGlassPadding() {
        // 1. Default widescreen resolution across large, laptop, and narrow screens.
        let large = MainWorkspaceWindowController.resolveInitialWindowSize(
            visibleScreenSize: NSSize(width: 2560, height: 1410)
        )
        XCTAssertEqual(large.width, 1440)
        XCTAssertEqual(large.height, 880)
        XCTAssertGreaterThan(large.width / large.height, 1.55)

        let compact = MainWorkspaceWindowController.resolveInitialWindowSize(
            visibleScreenSize: NSSize(width: 1100, height: 1200)
        )
        XCTAssertGreaterThanOrEqual(compact.width / compact.height, 1.45)
        XCTAssertLessThanOrEqual(compact.width, 1100)

        // 2. Real MainWorkspaceWindowController must retain the first-launch widescreen size
        //    even after assigning `splitViewController` and `NSToolbar`.
        let suiteName = "dev.orbit.macos.windowsize.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = OrbitMacAppStore()
        store.openAutomations()
        let prefs = OrbitMacWindowPreferences(defaults: defaults)
        let controller = MainWorkspaceWindowController(
            store: store,
            preferences: prefs,
            isPrimaryWindow: false,
            windowAutosaveName: "",
            splitViewAutosaveName: "",
            sidebarMigrationDefaultsKey: "orbit.test.sidebar.\(UUID().uuidString)",
            onOpenCommandPalette: {},
            onOpenSettings: {}
        )
        defer { controller.close() }

        let expectedSize = MainWorkspaceWindowController.resolveInitialWindowSize(
            visibleScreenSize: (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame.size
        )
        let actualFrame = controller.window?.frame.size ?? .zero
        XCTAssertEqual(actualFrame.width, expectedSize.width, accuracy: 2.0)
        XCTAssertGreaterThanOrEqual(
            actualFrame.width - controller.currentSidebarWidth,
            680,
            "Right main stage should have generous width on first launch"
        )
        XCTAssertGreaterThanOrEqual(
            actualFrame.width / max(1, actualFrame.height),
            1.45,
            "First-launch window must maintain a balanced widescreen aspect ratio"
        )

        // 3. Right-pane toolbar header (`OrbitMacToolbarBreadcrumbView`) must have symmetric
        //    internal horizontal padding inside the Liquid Glass capsule and hug short content.
        let toolbarItem = controller.window?.toolbar?.items.first {
            $0.itemIdentifier == MainWorkspaceWindowController.ToolbarID.titleBreadcrumb
        }
        XCTAssertNotNil(toolbarItem?.view)
        let headerSize = toolbarItem?.view?.fittingSize ?? .zero
        XCTAssertGreaterThan(headerSize.width, 60)
        XCTAssertLessThan(
            headerSize.width,
            260,
            "Short header like Automations should hug its content instead of stretching to 320pt"
        )
        XCTAssertEqual(OrbitMacToolbarBreadcrumbView.horizontalPadding, 12)

        // 4. Right-clicking the window Header/Toolbar must not offer display-mode or customization menus.
        let toolbar = controller.window?.toolbar
        XCTAssertEqual(toolbar?.allowsUserCustomization, false)
        if #available(macOS 15.0, *) {
            XCTAssertEqual(toolbar?.allowsDisplayModeCustomization, false)
        }
        if let window = controller.window,
           let themeFrame = window.contentView?.superview,
           let event = NSEvent.mouseEvent(
               with: .rightMouseDown,
               location: NSPoint(x: window.frame.width * 0.5, y: window.frame.height - 18),
               modifierFlags: [],
               timestamp: 0,
               windowNumber: window.windowNumber,
               context: nil,
               eventNumber: 0,
               clickCount: 1,
               pressure: 1
           ) {
            let hit = themeFrame.hitTest(event.locationInWindow)
            let contextMenu = hit?.menu(for: event)
            XCTAssertTrue(
                contextMenu == nil || contextMenu?.items.isEmpty == true,
                "Header/Toolbar right-click should not show display-mode menu; got: \(contextMenu?.items.map(\.title) ?? [])"
            )
        }
    }

    @MainActor
    func testComposerWrappedAutoGrowMaxHeightAndModelEffortModeLogic() {
        // 1. Real AppKit NSTextView wrapped-line measurement & Tauri-aligned height/padding tokens:
        //    resting editor area = 8 + 30 + 2 = 40pt, max = 200pt, text px = 14pt, bottom bar px = 10pt / py = 8pt.
        XCTAssertEqual(OrbitMacComposerLogic.minEditorHeight, 30)
        XCTAssertEqual(OrbitMacComposerLogic.maxEditorHeight, 200)
        XCTAssertEqual(OrbitMacComposerLogic.editorHorizontalPadding, 14)
        XCTAssertEqual(OrbitMacComposerLogic.editorTopPadding + OrbitMacComposerLogic.minEditorHeight + OrbitMacComposerLogic.editorBottomPadding, 40)
        XCTAssertEqual(OrbitMacComposerLogic.bottomBarHorizontalPadding, 10)
        XCTAssertEqual(OrbitMacComposerLogic.bottomBarVerticalPadding, 8)

        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: 30))
        let textView = OrbitMacComposerTextView()
        textView.frame = NSRect(x: 0, y: 0, width: 420, height: 30)
        textView.font = NSFont.systemFont(ofSize: 13.5, weight: .regular)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.textContainer?.widthTracksTextView = true
        scrollView.documentView = textView

        // Empty-editor caret must have positive horizontal clearance inside NSClipView so the
        // 2pt macOS insertion indicator is never clipped in half at x = 0.
        XCTAssertGreaterThanOrEqual(textView.textContainerInset.width, 3)
        textView.string = ""
        textView.layoutManager?.ensureLayout(for: textView.textContainer!)
        let emptyCaretX = (textView.layoutManager?.extraLineFragmentUsedRect.minX ?? 0)
            + textView.textContainerOrigin.x
        XCTAssertGreaterThanOrEqual(emptyCaretX, 3.0, "Empty caret must not sit flush at clip origin x=0")

        textView.string = "Hello"
        let singleLineRaw = textView.measureWrappedContentHeight(forAvailableWidth: 420)
        XCTAssertEqual(
            OrbitMacComposerLogic.clampedEditorHeight(measuredHeight: singleLineRaw),
            OrbitMacComposerLogic.minEditorHeight
        )

        // Long paragraph with ZERO explicit newlines — must still grow via soft wrapping!
        textView.string = Array(repeating: "SwiftUI AppKit Liquid Glass Composer wrapping test", count: 8)
            .joined(separator: " ")
        let wrappedRaw = textView.measureWrappedContentHeight(forAvailableWidth: 420)
        let wrappedClamped = OrbitMacComposerLogic.clampedEditorHeight(measuredHeight: wrappedRaw)
        XCTAssertGreaterThan(
            wrappedClamped,
            OrbitMacComposerLogic.minEditorHeight + 24,
            "Soft-wrapped multi-line text without newlines must expand composer height (got \(wrappedRaw))"
        )
        XCTAssertLessThan(wrappedClamped, OrbitMacComposerLogic.maxEditorHeight)

        // Very long multi-line text must exceed maxEditorHeight and clamp for internal scrolling.
        textView.string = Array(repeating: "Line of prompt context", count: 24).joined(separator: "\n")
        let overflowRaw = textView.measureWrappedContentHeight(forAvailableWidth: 420)
        XCTAssertGreaterThan(overflowRaw, OrbitMacComposerLogic.maxEditorHeight)
        XCTAssertEqual(
            OrbitMacComposerLogic.clampedEditorHeight(measuredHeight: overflowRaw),
            OrbitMacComposerLogic.maxEditorHeight
        )

        // 2. Permission mode parity with Tauri (4 modes + `.plan` normalized to `.default`).
        XCTAssertEqual(
            OrbitMacComposerLogic.standardPermissionModes,
            [.default, .auto, .acceptEdits, .fullAccess]
        )
        XCTAssertEqual(OrbitMacComposerLogic.normalizePermissionMode(.plan), .default)
        XCTAssertEqual(OrbitMacComposerLogic.permissionModeSymbol(.default), "shield")
        XCTAssertEqual(OrbitMacComposerLogic.permissionModeSymbol(.auto), "checkmark.shield")
        XCTAssertEqual(OrbitMacComposerLogic.permissionModeSymbol(.acceptEdits), "pencil.line")
        XCTAssertEqual(OrbitMacComposerLogic.permissionModeSymbol(.fullAccess), "shield.slash")

        // 3. Model catalog, thinking effort, and Fast mode parity.
        let agySpec = FfiProviderModelSpec(
            id: "gemini-4-neon",
            label: "Gemini 4 Neon",
            description: "",
            isDefault: true,
            defaultEffort: .high,
            thinkingOptions: [
                FfiThinkingOptionSpec(effort: .low, label: "Low", description: nil, isDefault: false),
                FfiThinkingOptionSpec(effort: .high, label: "High", description: nil, isDefault: true),
            ],
            supportsFastMode: true
        )
        let agyCatalog = FfiProviderModelCatalog(
            provider: .antigravity,
            models: [agySpec],
            configuredDefaultModel: "gemini-4-neon",
            configuredDefaultEffort: .high
        )
        let resolvedAgy = OrbitMacComposerLogic.resolveActiveModelSpec(
            modelId: "gemini-4-neon-high",
            catalog: agyCatalog
        )
        XCTAssertEqual(resolvedAgy?.id, "gemini-4-neon")
        XCTAssertFalse(
            OrbitMacComposerLogic.modelSupportsFastMode(provider: .antigravity, spec: agySpec),
            "Antigravity must never advertise Fast Mode"
        )
        XCTAssertTrue(
            OrbitMacComposerLogic.modelSupportsFastMode(provider: .claudeCode, spec: agySpec)
        )
        XCTAssertEqual(
            OrbitMacComposerLogic.resolveSupportedEffort(spec: agySpec, desired: .max, catalogDefault: .low),
            .high,
            "Unsupported effort must fall back to model default effort"
        )

        // 4. Draft state updates on OrbitMacAppStore.
        let store = OrbitMacAppStore()
        store.startNewSessionDraft()
        store.selectComposerProvider(.codex)
        XCTAssertEqual(store.draftProvider, .codex)
        store.selectComposerModel("gpt-5.4")
        XCTAssertEqual(store.draftModel, "gpt-5.4")
        store.selectComposerEffort(.high)
        XCTAssertEqual(store.draftEffort, .high)
        store.selectComposerMode(.fullAccess)
        XCTAssertEqual(store.draftMode, .fullAccess)
        XCTAssertEqual(store.effectiveComposerMode, .fullAccess)
    }

    @MainActor
    func testStage740ptColumnAlignmentAndNativeOverviewDockingAndLogic() throws {
        // 1. Main stage reading width is tightened to 740pt (1:1 Tauri parity) and centers cleanly
        //    both with and without the 320pt docked Overview reserve.
        XCTAssertEqual(OrbitPlatformDensity.macOSPointerDefault.stageMaxReadingWidth, 740)

        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 1160, height: 760))
        let docView = OrbitStageDocumentView(frame: NSRect(x: 0, y: 0, width: 1160, height: 760))
        XCTAssertEqual(docView.maxReadingWidth, 740)
        scrollView.documentView = docView

        let entries = OrbitStageBenchmarkEngine.makeSyntheticEntries(turnCount: 2, startIndex: 0)
        docView.trailingReservedWidth = OrbitMacStageOverviewLogic.dockReserveWidth // 320pt
        docView.applyEntries(entries)

        let dockedSlot = try XCTUnwrap(docView.slots.first)
        XCTAssertEqual(dockedSlot.frame.width, 740, accuracy: 0.5)
        // 1160 - 320 = 840pt unobstructed lane -> (840 - 740) / 2 = 50pt symmetric gutters!
        XCTAssertEqual(dockedSlot.frame.minX, 50, accuracy: 0.5)

        // Closing Overview drops reserve to 0 and re-centers the 740pt column inside full 1160pt stage.
        docView.trailingReservedWidth = 0
        docView.rebuildLayout(forWidth: 1160)
        let undockedSlot = try XCTUnwrap(docView.slots.first)
        XCTAssertEqual(undockedSlot.frame.width, 740, accuracy: 0.5)
        XCTAssertEqual(undockedSlot.frame.minX, 210, accuracy: 0.5)

        // 2. Overview docking breakpoint + 40pt hysteresis (996pt leave / 1036pt enter) + narrow popover.
        let spacious = OrbitMacStageOverviewLogic.resolveDockLayout(
            stageWidth: 1160,
            stageHeight: 820,
            topInset: 64,
            wasDocked: false,
            isDesktopOpenPref: true,
            isPopoverOpen: false,
            hasActiveConversation: true
        )
        XCTAssertTrue(spacious.canDock)
        XCTAssertTrue(spacious.isVisible)
        XCTAssertTrue(spacious.isDocked)
        XCTAssertEqual(spacious.reserveWidth, 320)
        XCTAssertEqual(spacious.maxHeight, 640)

        // Hysteresis keeps docked at 1010pt if previously docked, but stays undocked if entering from narrow.
        let stayDocked = OrbitMacStageOverviewLogic.resolveDockLayout(
            stageWidth: 1010,
            stageHeight: 720,
            topInset: 64,
            wasDocked: true,
            isDesktopOpenPref: true,
            isPopoverOpen: false,
            hasActiveConversation: true
        )
        XCTAssertTrue(stayDocked.canDock)
        XCTAssertEqual(stayDocked.reserveWidth, 320)

        let enterFromNarrow = OrbitMacStageOverviewLogic.resolveDockLayout(
            stageWidth: 1010,
            stageHeight: 720,
            topInset: 64,
            wasDocked: false,
            isDesktopOpenPref: true,
            isPopoverOpen: true,
            hasActiveConversation: true
        )
        XCTAssertFalse(enterFromNarrow.canDock)
        XCTAssertTrue(enterFromNarrow.isVisible)
        XCTAssertFalse(enterFromNarrow.isDocked)
        XCTAssertEqual(enterFromNarrow.reserveWidth, 0)

        // Draft / non-conversation hides Overview cleanly.
        let draftLayout = OrbitMacStageOverviewLogic.resolveDockLayout(
            stageWidth: 1200,
            stageHeight: 820,
            topInset: 64,
            wasDocked: true,
            isDesktopOpenPref: true,
            isPopoverOpen: true,
            hasActiveConversation: false
        )
        XCTAssertFalse(draftLayout.isVisible)
        XCTAssertEqual(draftLayout.reserveWidth, 0)

        // 3. Touched files merge, minimal disambiguating dir hints, and modified vs read splitting.
        let mergedFiles = OrbitMacStageOverviewLogic.mergeAndFormatTouchedFiles(
            insightsFiles: [
                FfiSessionTouchedFile(path: "Sources/App/Index.swift", displayPath: "Sources/App/Index.swift", action: .edited, additions: 12, deletions: 3, lastSeq: 10),
                FfiSessionTouchedFile(path: "Sources/Stage/Index.swift", displayPath: "Sources/Stage/Index.swift", action: .created, additions: 40, deletions: 0, lastSeq: 12),
                FfiSessionTouchedFile(path: "README.md", displayPath: "README.md", action: .read, additions: 0, deletions: 0, lastSeq: 9),
            ],
            sessionTurnDiffs: [
                FfiDiffFile(path: "Sources/App/Index.swift", additions: 18, deletions: 5, lines: []),
            ]
        )
        let split = OrbitMacStageOverviewLogic.splitTouchedFiles(mergedFiles)
        XCTAssertEqual(split.modified.count, 2)
        XCTAssertEqual(split.read.count, 1)
        XCTAssertEqual(split.modified.first(where: { $0.path == "Sources/App/Index.swift" })?.dirHint, "App")
        XCTAssertEqual(split.modified.first(where: { $0.path == "Sources/Stage/Index.swift" })?.dirHint, "Stage")
        XCTAssertEqual(split.modified.first(where: { $0.path == "Sources/App/Index.swift" })?.additions, 18)
        XCTAssertNil(split.read.first?.dirHint)

        // 4. Links prioritize local previews and deduplicate trailing slashes case-insensitively.
        let links = OrbitMacStageOverviewLogic.buildLinks(
            localUrls: ["http://localhost:3000/"],
            externalLinks: [
                FfiSessionLink(url: "HTTP://LOCALHOST:3000", label: "Local", host: "localhost:3000", lastSeq: 1),
                FfiSessionLink(url: "https://github.com/orbit-app/orbit", label: "Orbit Repo", host: "github.com", lastSeq: 2),
            ]
        )
        XCTAssertEqual(links.count, 2)
        XCTAssertEqual(links[0].kind, .local)
        XCTAssertEqual(links[0].label, "localhost:3000")
        XCTAssertEqual(links[1].kind, .external)
        XCTAssertEqual(links[1].label, "Orbit Repo")

        // 5. Countdown, duration, background output cleaning, and toolbar toggle persistence.
        XCTAssertEqual(OrbitMacStageOverviewLogic.formatTimerCountdown(fireAtMs: 125_000, nowMs: 0), "2m 05s")
        XCTAssertEqual(OrbitMacStageOverviewLogic.formatDurationCompact(milliseconds: 65_000), "1m 5s")
        XCTAssertEqual(
            OrbitMacStageOverviewLogic.cleanBackgroundOutputPreview(
                "Created At: 2026-12-18\nLog output:\nCompiling orbit-cli...\n<truncated 12 lines>"
            ),
            "Compiling orbit-cli..."
        )

        let suite = "dev.orbit.macos.tests.overview.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let prefs = OrbitMacWindowPreferences(defaults: defaults)
        XCTAssertTrue(prefs.isOverviewPanelOpen)
        XCTAssertTrue(prefs.isOverviewSectionCollapsed(.touchedFiles))
        XCTAssertFalse(prefs.isOverviewSectionCollapsed(.subagents))

        let store = OrbitMacAppStore()
        store.stageCanDockOverview = true
        store.toggleOverviewPanel(preferences: prefs)
        XCTAssertFalse(prefs.isOverviewPanelOpen)

        store.stageCanDockOverview = false
        store.toggleOverviewPanel(preferences: prefs)
        XCTAssertTrue(store.isOverviewPopoverOpen)
        XCTAssertFalse(prefs.isOverviewPanelOpen, "Narrow popover toggle must not mutate desktop docked preference")

        prefs.toggleOverviewSection(.touchedFiles)
        let reloaded = OrbitMacWindowPreferences(defaults: defaults)
        XCTAssertFalse(reloaded.isOverviewPanelOpen)
        XCTAssertFalse(reloaded.isOverviewSectionCollapsed(.touchedFiles))
    }

    @MainActor
    func testMainWindowSupportsInteractiveResizing() throws {
        let suite = "dev.orbit.macos.tests.resize.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = OrbitMacAppStore()
        let prefs = OrbitMacWindowPreferences(defaults: defaults)
        let controller = MainWorkspaceWindowController(
            store: store,
            preferences: prefs,
            isPrimaryWindow: false,
            windowAutosaveName: "",
            splitViewAutosaveName: "",
            sidebarMigrationDefaultsKey: "orbit.test.sidebar.\(UUID().uuidString)",
            onOpenCommandPalette: {},
            onOpenSettings: {}
        )
        defer { controller.close() }

        let window = try XCTUnwrap(controller.window)
        window.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        window.layoutIfNeeded()

        XCTAssertTrue(window.styleMask.contains(.resizable))
        if let cv = window.contentView {
            let lockingConstraints = (
                cv.constraintsAffectingLayout(for: .horizontal)
                + cv.constraintsAffectingLayout(for: .vertical)
            ).filter {
                $0.identifier?.contains("preferredContentSize") == true
                    && $0.priority.rawValue > NSLayoutConstraint.Priority.windowSizeStayPut.rawValue
            }
            XCTAssertTrue(
                lockingConstraints.isEmpty,
                "Window contentView must never carry priority > 500 preferredContentSize constraints that block user resizing: \(lockingConstraints)"
            )
        }

        // Resize narrower, shorter, wider, and taller cleanly without snapping back.
        let targets: [NSSize] = [
            NSSize(width: 1020, height: 640),
            NSSize(width: 1680, height: 960),
            NSSize(width: 1200, height: 720),
        ]
        for target in targets {
            let origin = window.frame.origin
            window.setFrame(NSRect(origin: origin, size: target), display: true)
            window.layoutIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            window.layoutIfNeeded()
            XCTAssertEqual(window.frame.size.width, target.width, accuracy: 2.0, "Window failed to resize width to \(target.width), stayed at \(window.frame.size.width)")
            XCTAssertEqual(window.frame.size.height, target.height, accuracy: 2.0, "Window failed to resize height to \(target.height), stayed at \(window.frame.size.height)")
        }
    }

    @MainActor
    func testUnifiedCascadingModelEffortPickerRowsDirectClickDefaultsAndFlyoutGeometry() throws {
        let opusSpec = FfiProviderModelSpec(
            id: "claude-opus-4-6",
            label: "Claude Opus 4.6",
            description: "Deep reasoning",
            isDefault: true,
            defaultEffort: .high,
            thinkingOptions: [
                FfiThinkingOptionSpec(effort: .low, label: "Low", description: nil, isDefault: false),
                FfiThinkingOptionSpec(effort: .medium, label: "Medium", description: nil, isDefault: false),
                FfiThinkingOptionSpec(effort: .high, label: "High", description: nil, isDefault: true),
                FfiThinkingOptionSpec(effort: .max, label: "Max", description: nil, isDefault: false),
            ],
            supportsFastMode: true
        )
        let sonnetSpec = FfiProviderModelSpec(
            id: "claude-sonnet-4-6",
            label: "Claude Sonnet 4.6",
            description: "Balanced",
            isDefault: false,
            defaultEffort: .medium,
            thinkingOptions: [
                FfiThinkingOptionSpec(effort: .low, label: "Low", description: nil, isDefault: false),
                FfiThinkingOptionSpec(effort: .medium, label: "Medium", description: nil, isDefault: true),
                FfiThinkingOptionSpec(effort: .high, label: "High", description: nil, isDefault: false),
            ],
            supportsFastMode: false
        )
        let catalog = FfiProviderModelCatalog(
            provider: .claudeCode,
            models: [opusSpec, sonnetSpec],
            configuredDefaultModel: "claude-opus-4-6",
            configuredDefaultEffort: .high
        )

        // 1. Level-1 rows strip leading "Claude " prefix matching Tauri and expose flyout metadata.
        let rows = OrbitMacComposerLogic.buildModelPickerRows(
            for: .claudeCode,
            catalog: catalog,
            activeProvider: .claudeCode,
            activeModelId: "claude-opus-4-6"
        )
        XCTAssertEqual(rows.map(\.label), ["Opus 4.6", "Sonnet 4.6"])
        XCTAssertTrue(rows[0].hasFlyout)
        XCTAssertTrue(rows[0].supportsFastMode)
        XCTAssertFalse(rows[1].supportsFastMode)

        // 2. Active model displays its active effort; inactive model displays its own default effort!
        let activeRowEffort = OrbitMacComposerLogic.resolveRowTargetEffort(
            row: rows[0],
            isModelActive: true,
            activeEffort: .max,
            catalogDefault: .high
        )
        XCTAssertEqual(activeRowEffort, .max)

        let inactiveRowEffort = OrbitMacComposerLogic.resolveRowTargetEffort(
            row: rows[1],
            isModelActive: false,
            activeEffort: .max,
            catalogDefault: .high
        )
        XCTAssertEqual(inactiveRowEffort, .medium, "Inactive Level-1 row must show and directly commit its own default thinking effort")

        let inactiveSecondary = OrbitMacComposerLogic.rowSecondaryLabel(
            row: rows[1],
            isModelActive: false,
            activeEffort: .max,
            isFastActive: true,
            catalogDefault: .high
        )
        XCTAssertEqual(inactiveSecondary, OrbitMacComposerLogic.effortLabel(.medium, compact: true))

        // 3. Atomic Level-1 direct click commits `(model, modelDefaultEffort)`; Level-2 commits `(model, explicitEffort)`.
        let store = OrbitMacAppStore()
        store.startNewSessionDraft()
        store.selectComposerProvider(.claudeCode)
        store.selectComposerModelAndEffort(
            provider: .claudeCode,
            modelId: rows[1].id,
            effort: inactiveRowEffort,
            fastMode: false
        )
        XCTAssertEqual(store.draftModel, "claude-sonnet-4-6")
        XCTAssertEqual(store.draftEffort, .medium)
        XCTAssertFalse(store.draftFastMode)

        store.selectComposerModelAndEffort(
            provider: .claudeCode,
            modelId: rows[0].id,
            effort: .low,
            fastMode: true
        )
        XCTAssertEqual(store.draftModel, "claude-opus-4-6")
        XCTAssertEqual(store.draftEffort, .low)

        // 4. Genuine AppKit NSMenu assembly: section headers, native subtitle/badge, Level-2 submenus,
        //    zero Refresh Models button, and deepest-highlight direct-click resolution!
        let suite = "dev.orbit.macos.tests.nativemenu.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let prefs = OrbitMacWindowPreferences(defaults: defaults)
        let hostCard = FfiHostCard(
            hostId: "h1",
            displayName: "Local Mac",
            hostname: "localhost",
            customName: nil,
            sshAlias: nil,
            routeMode: .auto,
            remoteDaemonPort: 6868,
            customDirectEndpoint: nil,
            viaSshTunnel: false,
            lastPingMs: 1,
            daemonVersion: "0.15.47",
            daemonProtocolVersion: 2,
            clientProtocolVersion: 2,
            osArch: "macos-arm64",
            daemonPubkeyB64: "",
            directEndpoints: [],
            relayUrl: nil,
            connectionState: .onlineDirect,
            lastError: nil,
            availableProviders: [.claudeCode, .codex],
            workspaceCount: 1,
            agentCount: 0,
            pendingApprovalCount: 0,
            supportsServerQueue: true,
            isLocal: true,
            meshParticipate: false
        )
        let codexSpec = FfiProviderModelSpec(
            id: "gpt-5.4",
            label: "GPT-5.4",
            description: "Codex flagship",
            isDefault: true,
            defaultEffort: .high,
            thinkingOptions: [
                FfiThinkingOptionSpec(effort: .medium, label: "Medium", description: nil, isDefault: false),
                FfiThinkingOptionSpec(effort: .high, label: "High", description: nil, isDefault: true),
            ],
            supportsFastMode: true
        )
        let codexCatalog = FfiProviderModelCatalog(
            provider: .codex,
            models: [codexSpec],
            configuredDefaultModel: "gpt-5.4",
            configuredDefaultEffort: .high
        )
        let detail = FfiHostDetail(
            revision: 1,
            host: hostCard,
            discoveredProjects: [],
            directoryListing: nil,
            providerCatalogs: [catalog, codexCatalog],
            workspaces: [],
            agents: [],
            archivedAgents: [],
            lastCreatedAgentId: nil,
            replacedOptimisticAgents: [:],
            quotas: [],
            terminals: [],
            activeTerminalId: nil,
            activeTerminalSlot: 1,
            schedules: [],
            providerSubagents: [:],
            gitReposByCwd: [:],
            workspaceBoards: [:],
            workspaceEvents: [:],
            workspaceOrganizeStatus: [:],
            acpAgents: [],
            artifacts: [],
            conditionalTimers: [],
            goalRuns: [],
            monitorWatches: [],
            workflowRuns: []
        )
        store.fleet.applyHostDetail(detail, forHostId: "h1")
        store.fleet.selectSession(hostId: "h1", agentId: nil)
        store.selectComposerModelAndEffort(provider: .claudeCode, modelId: "claude-opus-4-6", effort: .max, fastMode: false)

        let controller = OrbitMacModelEffortMenuController()
        let rootMenu = controller.buildMenu(store: store, preferences: prefs)

        // Zero Refresh Models button anywhere in the native NSMenu tree.
        func collectTitles(_ menu: NSMenu) -> [String] {
            menu.items.flatMap { item in
                [item.title] + (item.submenu.map(collectTitles) ?? [])
            }
        }
        let allTitles = collectTitles(rootMenu)
        XCTAssertFalse(allTitles.contains(OrbitL10n.tr("Refresh Models")), "Bottom Refresh Models item must not appear")

        // Clean header-free native Level-1 model items (no sectionHeader, no stacked subtitle/badge, no direct-click override)
        // + pure Level-2 thinking submenus!
        XCTAssertFalse(rootMenu.items.first?.isSectionHeader == true)
        let opusItem = try XCTUnwrap(rootMenu.items.first(where: { $0.title == "Opus 4.6" }))
        let sonnetItem = try XCTUnwrap(rootMenu.items.first(where: { $0.title == "Sonnet 4.6" }))
        XCTAssertEqual(opusItem.state, .on)
        XCTAssertEqual(sonnetItem.state, .off)
        XCTAssertNil(opusItem.badge)
        XCTAssertNil(sonnetItem.badge)
        if #available(macOS 14.4, *) {
            XCTAssertNil(opusItem.subtitle, "Level-1 model item must stay single-line with model name only")
            XCTAssertNil(sonnetItem.subtitle, "Level-1 model item must stay single-line with model name only")
        }
        XCTAssertNil(opusItem.representedObject, "Cascading Level-1 item has no direct-click default payload")
        XCTAssertNil(sonnetItem.representedObject, "Cascading Level-1 item has no direct-click default payload")

        // Level-2 submenu holds thinking options + Fast Mode (for Opus, not Sonnet), and clicking commits atomically.
        let opusSub = try XCTUnwrap(opusItem.submenu)
        let sonnetSub = try XCTUnwrap(sonnetItem.submenu)
        XCTAssertTrue(opusSub.items.contains(where: { $0.title == OrbitL10n.tr("Fast Mode") }))
        XCTAssertFalse(sonnetSub.items.contains(where: { $0.title == OrbitL10n.tr("Fast Mode") }))

        let sonnetHighItem = try XCTUnwrap(sonnetSub.items.first(where: { $0.title == OrbitMacComposerLogic.effortLabel(.high) }))
        let sonnetTarget = try XCTUnwrap(sonnetHighItem.target)
        let sonnetAction = try XCTUnwrap(sonnetHighItem.action)
        _ = sonnetTarget.perform(sonnetAction, with: sonnetHighItem)
        XCTAssertEqual(store.draftModel, "claude-sonnet-4-6")
        XCTAssertEqual(store.draftEffort, .high)

        // Option-A unified popover width & unclipped adaptive layout height (both active & multi-provider draft).
        XCTAssertEqual(
            OrbitMacModelEffortPopoverView.resolvedPopoverWidth(canSwitchProvider: false, providerCount: 1, isAcp: false),
            248
        )
        XCTAssertEqual(
            OrbitMacModelEffortPopoverView.resolvedPopoverWidth(canSwitchProvider: true, providerCount: 3, isAcp: false),
            276
        )
        XCTAssertEqual(
            OrbitMacModelEffortPopoverView.resolvedPopoverWidth(canSwitchProvider: true, providerCount: 3, isAcp: true),
            296
        )
        XCTAssertEqual(
            OrbitMacModelEffortPopoverView.resolvedPopoverWidth(
                canSwitchProvider: false,
                providerCount: 1,
                isAcp: false,
                hasLongModelLabels: true
            ),
            296
        )
        XCTAssertTrue(
            OrbitMacModelEffortPopoverView.hasLongModelLabels([
                "DeepSeek-V4.1-Flash-1214",
                "DeepSeek-V4.1-Flash-1214-DERISKED"
            ])
        )
        XCTAssertFalse(
            OrbitMacModelEffortPopoverView.hasLongModelLabels(["Opus 4.6", "V4.1-1214 标准版"])
        )

        let popoverHost = NSHostingController(
            rootView: OrbitMacModelEffortPopoverView(
                store: store,
                preferences: prefs,
                profiles: [],
                selectedProfileId: nil,
                onSelectProfile: nil,
                onDismiss: {}
            )
        )
        popoverHost.sizingOptions = []
        let popoverSize = popoverHost.sizeThatFits(in: CGSize(width: 276, height: 600))
        XCTAssertGreaterThan(popoverSize.height, 90, "Option-A model popover must render single-line models + effort bar without height collapse")
        XCTAssertLessThan(popoverSize.height, 420, "Option-A model popover should stay compact")

        // New-conversation provider bar must strictly filter to installed host `availableProviders`
        // (never leak uninstalled fallback catalogs like OpenCode or Gemini CLI).
        let openCodeCatalog = FfiProviderModelCatalog(
            provider: .openCode,
            models: [
                FfiProviderModelSpec(
                    id: "opencode/default",
                    label: "OpenCode Default",
                    description: "",
                    isDefault: true,
                    defaultEffort: nil,
                    thinkingOptions: [],
                    supportsFastMode: false
                ),
            ],
            configuredDefaultModel: "opencode/default",
            configuredDefaultEffort: nil
        )
        let installedFiltered = OrbitMacComposerLogic.selectableProviders(
            from: [catalog, openCodeCatalog],
            availableProviders: [.claudeCode, .codex],
            currentProvider: .claudeCode,
            acpAgents: []
        )
        XCTAssertEqual(installedFiltered, [.claudeCode, .codex])
        XCTAssertFalse(installedFiltered.contains(.openCode), "Uninstalled provider catalogs must not appear in new-conversation picker")
    }

    @MainActor
    func testStageContainerRendersConversationTurnsAfterSelectionAndLiveSegmentFallback() throws {
        let suite = "dev.orbit.macos.tests.stagehydration.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = OrbitMacAppStore()
        let prefs = OrbitMacWindowPreferences(defaults: defaults)
        let stageVC = OrbitStageContainerViewController(store: store, preferences: prefs)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1100, height: 760),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = stageVC
        window.layoutIfNeeded()
        stageVC.viewDidAppear()
        defer { window.orderOut(nil) }

        // Select a conversation (initially 0 turns while waiting for daemon TimelineCatchup).
        store.selectSession(hostId: "h1", agentId: "ag_1")
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(stageVC.renderedDocumentEntriesCount, 0)
        XCTAssertTrue(stageVC.isEmptyStateVisible)

        // Hydrate turns into the pooled stage store (including streaming liveSegment without terminalReply).
        let liveReply = FfiTimelineItem.assistantMessage(
            seq: 2,
            itemId: "msg_2",
            text: "Streaming answer from daemon.",
            streaming: true,
            blocks: [],
            timestampMs: 1_700_000_002
        )
        let turn = FfiStageTurn(
            key: "turn_1",
            turnIndex: 0,
            anchorSeq: 1,
            userPrompt: .userPrompt(
                seq: 1,
                messageId: "u_1",
                text: "Hello Orbit",
                displayText: "Hello Orbit",
                slashDirective: nil,
                badges: [],
                inferredBadges: [],
                blocks: [],
                timestampMs: 1_700_000_001
            ),
            agentMessage: nil,
            isCompactionCommand: false,
            foldedSteps: [],
            workCounts: FfiTurnWorkCounts(
                editedFileCount: 0,
                createdFileCount: 0,
                commandCount: 0,
                readFileCount: 0,
                searchCount: 0,
                subagentCount: 0,
                mcpServerCount: 0,
                otherToolCount: 0,
                thoughtCount: 0,
                narrationCount: 0,
                actionSteps: 0,
                totalSteps: 0,
                failedCount: 0,
                deniedCount: 0,
                unrecoveredFailureCount: 0,
                additions: 0,
                deletions: 0
            ),
            workSummaryLabel: "",
            workSummaryLiveLabel: "",
            workSummaryLiveDetail: nil,
            workSummaryIncludesFailure: false,
            thoughtDurationMs: nil,
            workDurationMs: nil,
            turnDurationMs: nil,
            terminalReply: nil,
            lastAssistantReply: nil,
            notices: [],
            compactions: [],
            liveSegments: [.assistantMessage(key: "seg_1", item: liveReply)],
            turnDiffs: [],
            hasError: false,
            hasUnrecoveredError: false,
            hasActiveItem: true,
            startedAtMs: 1_700_000_001,
            completedAtMs: nil,
            latestActivityMs: 1_700_000_002,
            latestVisibleProgressMs: 1_700_000_002
        )

        let stageStore = try XCTUnwrap(store.activeStageStore)
        stageStore.applyFullStage(
            FfiAgentStage(
                revision: 0, // Intentionally 0 to prove turn-count/seq invalidation still triggers render!
                hostId: "h1",
                agent: nil,
                turns: [turn],
                pendingPermissions: [],
                pendingQuestions: [],
                sessionTurnDiffs: [],
                insights: FfiSessionInsights(
                    touchedFiles: [],
                    backgroundTasks: [],
                    subagents: [],
                    detectedLocalUrls: []
                ),
                latestSeq: 2
            )
        )
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))

        XCTAssertEqual(stageVC.renderedDocumentEntriesCount, 2, "Expected both user prompt and live assistant reply to render")
        XCTAssertFalse(stageVC.isEmptyStateVisible, "Empty state overlay must hide once conversation turns hydrate")
    }

    func testNativeStageConversationLogicFoldingPromptBadgesSearchAndActivityWave() {
        let zeroCounts = FfiTurnWorkCounts(
            editedFileCount: 1,
            createdFileCount: 0,
            commandCount: 1,
            readFileCount: 1,
            searchCount: 0,
            subagentCount: 0,
            mcpServerCount: 0,
            otherToolCount: 0,
            thoughtCount: 1,
            narrationCount: 0,
            actionSteps: 3,
            totalSteps: 4,
            failedCount: 0,
            deniedCount: 0,
            unrecoveredFailureCount: 0,
            additions: 12,
            deletions: 3
        )
        let shellStep = FfiTimelineItem.toolCall(
            seq: 2,
            callId: "call_sh",
            status: .completed,
            summaryTitle: "Run cargo test",
            previewBody: nil,
            detail: .shell(command: "cargo test", cwd: "/repo", exitCode: 0, outputPreview: "ok"),
            stepDescriptor: nil,
            diffFiles: [],
            timestampMs: 1_700_000_002
        )
        let editStep = FfiTimelineItem.toolCall(
            seq: 3,
            callId: "call_edit",
            status: .completed,
            summaryTitle: "Edit App.swift",
            previewBody: nil,
            detail: .fileEdit(
                path: "/repo/Sources/App.swift",
                unifiedDiff: "@@ -1,2 +1,2 @@\n-let old = 1\n+let next = 2\n"
            ),
            stepDescriptor: nil,
            diffFiles: [],
            timestampMs: 1_700_000_003
        )
        let summary = FfiWorkSummaryResult(
            counts: zeroCounts,
            label: "Edited 1 file, ran 1 command",
            liveLabel: "Running cargo test",
            liveDetail: nil,
            labelIncludesFailure: false
        )
        let replyItem = FfiTimelineItem.assistantMessage(
            seq: 4,
            itemId: "msg_4",
            text: "Updated `App.swift` and verified tests pass.",
            streaming: false,
            blocks: [],
            timestampMs: 1_700_000_015
        )
        let promptItem = FfiTimelineItem.userPrompt(
            seq: 1,
            messageId: "u_1",
            text: "<ATTACHED_CONTEXT>\nFile: foo.png\n</ATTACHED_CONTEXT>\n<USER_REQUEST>\nFix the crash in App.swift\n</USER_REQUEST>",
            displayText: "",
            slashDirective: nil,
            badges: [
                FfiPromptBadge(kind: "image", label: "screenshot.png", path: "/tmp/screenshot.png"),
                FfiPromptBadge(kind: "file", label: "App.swift", path: "/repo/Sources/App.swift"),
                FfiPromptBadge(kind: "slash", label: "/review", path: nil),
            ],
            inferredBadges: [],
            blocks: [],
            timestampMs: 1_700_000_000
        )

        // 1. Prompt presentation strips wire wrappers & classifies badges cleanly.
        let promptPres = OrbitMacStageLogic.extractPromptPresentation(from: promptItem)
        XCTAssertEqual(promptPres.cleanText, "Fix the crash in App.swift")
        XCTAssertEqual(promptPres.slashDirective, "/review")
        XCTAssertEqual(promptPres.imageBadges.count, 1)
        XCTAssertEqual(promptPres.attachmentBadges.count, 1)
        XCTAssertFalse(promptPres.shouldAllowCollapse)

        let longPrompt = FfiTimelineItem.userPrompt(
            seq: 10,
            messageId: "u_long",
            text: String(repeating: "Line of text\n", count: 12),
            displayText: String(repeating: "Line of text\n", count: 12),
            slashDirective: nil,
            badges: [],
            inferredBadges: [],
            blocks: [],
            timestampMs: nil
        )
        XCTAssertTrue(OrbitMacStageLogic.extractPromptPresentation(from: longPrompt).shouldAllowCollapse)

        // 2. Completed-turn work fold wraps leading step groups before terminal reply (inactive only).
        let segments: [FfiTurnLiveSegment] = [
            .stepGroup(
                key: "sg_1",
                firstSeq: 2,
                items: [shellStep, editStep],
                summary: summary,
                thoughtDurationMs: 2_000,
                workDurationMs: 12_000,
                startedAtMs: 1_700_000_002,
                latestActivityMs: 1_700_000_014,
                hasFollowingContent: true,
                hasRunningStep: false,
                workOrdinal: 0,
                foldHint: nil
            ),
            .assistantMessage(key: "am_1", item: replyItem),
        ]
        let completedTurn = FfiStageTurn(
            key: "turn_fold",
            turnIndex: 0,
            anchorSeq: 1,
            userPrompt: promptItem,
            agentMessage: nil,
            isCompactionCommand: false,
            foldedSteps: [shellStep, editStep],
            workCounts: zeroCounts,
            workSummaryLabel: summary.label,
            workSummaryLiveLabel: summary.liveLabel,
            workSummaryLiveDetail: nil,
            workSummaryIncludesFailure: false,
            thoughtDurationMs: 2_000,
            workDurationMs: 12_000,
            turnDurationMs: 15_000,
            terminalReply: replyItem,
            lastAssistantReply: replyItem,
            notices: [],
            compactions: [],
            liveSegments: segments,
            turnDiffs: [FfiTurnFileDiffSummary(path: "/repo/Sources/App.swift", additions: 1, deletions: 1)],
            hasError: false,
            hasUnrecoveredError: false,
            hasActiveItem: false,
            startedAtMs: 1_700_000_000,
            completedAtMs: 1_700_000_015,
            latestActivityMs: 1_700_000_015,
            latestVisibleProgressMs: 1_700_000_015,
            displaySegments: segments,
            hasVisibleBody: true,
            forkUpToSeq: 4,
            footerReplyText: "Updated `App.swift` and verified tests pass.",
            effectiveWorkDurationMs: 12_000
        )

        let activeFold = OrbitMacStageLogic.resolveCompletedTurnWorkFold(
            turn: completedTurn,
            segments: segments,
            isTurnActive: true
        )
        XCTAssertFalse(activeFold.shouldWrap)

        let settledFold = OrbitMacStageLogic.resolveCompletedTurnWorkFold(
            turn: completedTurn,
            segments: segments,
            isTurnActive: false
        )
        XCTAssertTrue(settledFold.shouldWrap)
        XCTAssertEqual(settledFold.items.count, 2)
        XCTAssertEqual(settledFold.durationMs, 12_000)

        // 3. Earlier-step folding hides > 12 steps down to latest 8, then reveals all when expanded.
        let foldedVis = OrbitMacStageLogic.resolveStepListVisibility(totalCount: 15, revealedEarlier: false, foldHint: nil)
        XCTAssertEqual(foldedVis.hiddenCount, 7)
        XCTAssertEqual(foldedVis.visibleStartIndex, 7)
        let revealedVis = OrbitMacStageLogic.resolveStepListVisibility(totalCount: 15, revealedEarlier: true, foldHint: nil)
        XCTAssertEqual(revealedVis.hiddenCount, 0)

        // 4. Turn footer hides while active and surfaces Copy + Fork + Timestamp when settled.
        XCTAssertNil(OrbitMacStageLogic.resolveTurnFooter(turn: completedTurn, isTurnActive: true, canFork: true))
        let footer = OrbitMacStageLogic.resolveTurnFooter(turn: completedTurn, isTurnActive: false, canFork: true)
        XCTAssertEqual(footer?.replyText, "Updated `App.swift` and verified tests pass.")
        XCTAssertEqual(footer?.forkUpToSeq, 4)
        XCTAssertEqual(footer?.showFork, true)
        XCTAssertEqual(footer?.completedAtMs, 1_700_000_015)

        // 5. Fallback unified diff parser & workspace prefix stripping.
        let diffLines = OrbitMacStageLogic.parseUnifiedDiffFallback("@@ -1,2 +1,2 @@\n-let old = 1\n+let next = 2\n")
        XCTAssertEqual(diffLines.map(\.kind), [.hunkHeader, .removed, .added])
        XCTAssertEqual(OrbitMacStageLogic.stripWorkspacePrefix("/repo/Sources/App.swift", cwd: "/repo"), "Sources/App.swift")

        // 6. Stage activity wave hides while foreground runs and summarizes background work when idle.
        XCTAssertNil(
            OrbitMacStageLogic.resolveActivityWave(
                isForegroundRunning: true,
                runningSubagentCount: 2,
                runningBackgroundTaskCount: 1,
                armedTimerCount: 1,
                hasActiveGoal: true
            )
        )
        let wave = OrbitMacStageLogic.resolveActivityWave(
            isForegroundRunning: false,
            runningSubagentCount: 2,
            runningBackgroundTaskCount: 1,
            armedTimerCount: 1,
            hasActiveGoal: false
        )
        XCTAssertNotNil(wave)
        XCTAssertTrue(wave?.hasRunningWork == true)

        // 7. In-stage `⌘F` find matches prompts, assistant prose, and nested tool calls.
        let shellMatches = OrbitMacStageLogic.findMatches(query: "cargo test", in: [completedTurn])
        XCTAssertEqual(shellMatches.map(\.turnKey), ["turn_fold"])
        let replyMatches = OrbitMacStageLogic.findMatches(query: "verified tests", in: [completedTurn])
        XCTAssertEqual(replyMatches.map(\.turnKey), ["turn_fold"])
        XCTAssertTrue(OrbitMacStageLogic.findMatches(query: "nonexistent-needle", in: [completedTurn]).isEmpty)

        // 8. Direct outline builder works cleanly without legacy CoreText entries.
        let directOutline = OrbitStageOutlineBuilder.build(turns: [completedTurn])
        XCTAssertEqual(directOutline.count, 1)
        XCTAssertEqual(directOutline[0].title, "Fix the crash in App.swift")
        XCTAssertTrue(directOutline[0].hasDiff)
    }

    @MainActor
    func testComposerCrossDeviceSyncDraftTextConfigSnapshotClearAndLiveHostAgentPriority() async throws {
        // 1. Canonical wire-key <-> local-draft-key mapping matches daemon `__draft__` and `<agentId>` contract.
        XCTAssertEqual(
            OrbitComposerDomainStore.localDraftKey(hostId: "h1", wireScope: "__draft__"),
            "draft::h1"
        )
        XCTAssertEqual(
            OrbitComposerDomainStore.localDraftKey(hostId: "h1", wireScope: "ag_42"),
            "h1::ag_42"
        )
        let draftWire = try XCTUnwrap(OrbitComposerDomainStore.wireTarget(forLocalDraftKey: "draft::h1"))
        XCTAssertEqual(draftWire.hostId, "h1")
        XCTAssertEqual(draftWire.scopeKey, "__draft__")
        XCTAssertTrue(draftWire.isNewSession)

        let agentWire = try XCTUnwrap(OrbitComposerDomainStore.wireTarget(forLocalDraftKey: "h1::ag_42"))
        XCTAssertEqual(agentWire.hostId, "h1")
        XCTAssertEqual(agentWire.scopeKey, "ag_42")
        XCTAssertFalse(agentWire.isNewSession)

        // 2. Live remote draft text sync updates both active session composer & background cached scopes.
        let store = OrbitMacAppStore()
        let hostCard = FfiHostCard(
            hostId: "h1",
            displayName: "Studio",
            hostname: "localhost",
            customName: nil,
            sshAlias: nil,
            routeMode: .auto,
            remoteDaemonPort: 6868,
            customDirectEndpoint: nil,
            viaSshTunnel: false,
            lastPingMs: 1,
            daemonVersion: "0.15.47",
            daemonProtocolVersion: 2,
            clientProtocolVersion: 2,
            osArch: "macos-arm64",
            daemonPubkeyB64: "",
            directEndpoints: [],
            relayUrl: nil,
            connectionState: .onlineDirect,
            lastError: nil,
            availableProviders: [.claudeCode, .codex],
            workspaceCount: 1,
            agentCount: 1,
            pendingApprovalCount: 0,
            supportsServerQueue: true,
            isLocal: true,
            meshParticipate: false,
            composerDraftSyncSupported: true
        )
        store.fleet.applyOverview(
            FfiFleetOverview(
                revision: 1,
                totalPendingApprovals: 0,
                hosts: [hostCard],
                projects: [],
                projectOrder: []
            )
        )
        store.selectSession(hostId: "h1", agentId: "ag_1")
        await store.composer.switchScope(to: "h1::ag_1", core: nil)

        store.applyRemoteSyncedComposerDraft(
            hostId: "h1",
            scopeKey: "ag_1",
            draft: FfiComposerDraftState(
                scopeKey: "ag_1",
                text: "Typed on iPhone while away",
                config: nil,
                revision: 3,
                updatedAtMs: 1_700_000_003,
                originClientId: "ios-peer"
            )
        )
        XCTAssertEqual(store.composer.text, "Typed on iPhone while away")
        XCTAssertTrue(store.composer.isDraftFromRemote(forKey: "h1::ag_1"))

        // Remote snapshot without `ag_1` (e.g., submitted on peer device) clears the remote-origin draft!
        store.applyRemoteComposerDraftSnapshot(hostId: "h1", drafts: [], clearUntaggedLocal: false)
        XCTAssertEqual(store.composer.text, "")

        // 3. New-session `"__draft__"` sync propagates BOTH draft text AND provider/model/effort/fastMode/mode!
        store.startNewSessionDraft(hostId: "h1", cwd: "/repo")
        await store.composer.switchScope(to: "draft::h1", core: nil)
        store.applyRemoteSyncedComposerDraft(
            hostId: "h1",
            scopeKey: "__draft__",
            draft: FfiComposerDraftState(
                scopeKey: "__draft__",
                text: "Draft prompt from Tauri",
                config: FfiComposerDraftConfig(
                    provider: .codex,
                    acpAgentId: nil,
                    model: "gpt-5.4",
                    effort: .xhigh,
                    fastMode: true,
                    mode: .fullAccess
                ),
                revision: 4,
                updatedAtMs: 1_700_000_004,
                originClientId: "tauri-peer"
            )
        )
        XCTAssertEqual(store.composer.text, "Draft prompt from Tauri")
        XCTAssertEqual(store.draftProvider, .codex)
        XCTAssertEqual(store.draftModel, "gpt-5.4")
        XCTAssertEqual(store.draftEffort, .xhigh)
        XCTAssertTrue(store.draftFastMode)
        XCTAssertEqual(store.draftMode, .fullAccess)

        // Switching draft provider preserves per-provider model/effort choices cleanly.
        store.selectComposerProvider(.claudeCode)
        XCTAssertEqual(store.draftProvider, .claudeCode)
        XCTAssertNil(store.draftModel)
        store.selectComposerProvider(.codex)
        XCTAssertEqual(store.draftModel, "gpt-5.4")
        XCTAssertEqual(store.draftEffort, .xhigh)
        XCTAssertTrue(store.draftFastMode)

        // 4. Active-conversation `activeAgent` prefers fresh `hostDetail.agents` over stale `stage.agent`
        //    so peer-device model/effort/fastMode/mode changes reflect immediately in Composer!
        store.selectSession(hostId: "h1", agentId: "ag_1")
        func makeSyncAgent(model: String, effort: FfiReasoningEffort, fastMode: Bool, mode: FfiSessionMode) -> FfiAgentCard {
            FfiAgentCard(
                agentId: "ag_1",
                workspaceId: "ws1",
                cwd: "/repo",
                title: "Session",
                provider: .claudeCode,
                providerLabel: "Claude Code",
                model: model,
                effort: effort,
                fastMode: fastMode,
                mode: mode,
                statusLabel: "Idle",
                isRunning: false,
                hasBackgroundTasks: false,
                hasArmedTimers: false,
                hasRunningSubagents: false,
                hasPendingAsyncWork: false,
                isAwaitingPermission: false,
                parentAgentId: nil,
                parentHostId: nil,
                archivedAtRfc3339: nil,
                handle: nil,
                clusterSuggestion: nil,
                worktreeBranch: nil,
                taskSummary: nil,
                forkedFromAgentId: nil,
                forkedAtSeq: nil,
                acpAgentId: nil,
                attentionLabel: nil,
                latestSeq: 2,
                createdAtRfc3339: "2026-12-18T10:00:00Z",
                lastHumanPromptAtRfc3339: "2026-12-18T10:00:00Z",
                updatedAtRfc3339: "2026-12-18T12:00:00Z",
                isPinned: false,
                seenSeq: 2,
                isUnread: false,
                queuedPrompts: [],
                labels: [:],
                isPersonalRouter: false,
                isForegroundRunning: false
            )
        }
        let staleStageAgent = makeSyncAgent(model: "claude-sonnet-4-6", effort: .low, fastMode: false, mode: .default)
        let freshHostAgent = makeSyncAgent(model: "claude-opus-4-6", effort: .max, fastMode: true, mode: .fullAccess)
        let stageStore = store.stagePool.store(for: OrbitSessionScopeKey(hostId: "h1", agentId: "ag_1"))
        stageStore.applyFullStage(
            FfiAgentStage(
                revision: 1,
                hostId: "h1",
                agent: staleStageAgent,
                turns: [],
                pendingPermissions: [],
                pendingQuestions: [],
                sessionTurnDiffs: [],
                insights: FfiSessionInsights(
                    touchedFiles: [],
                    backgroundTasks: [],
                    subagents: [],
                    detectedLocalUrls: []
                ),
                latestSeq: 2
            )
        )
        store.fleet.applyHostDetail(
            FfiHostDetail(
                revision: 2,
                host: hostCard,
                discoveredProjects: [],
                directoryListing: nil,
                providerCatalogs: [],
                workspaces: [],
                agents: [freshHostAgent],
                archivedAgents: [],
                lastCreatedAgentId: nil,
                replacedOptimisticAgents: [:],
                quotas: [],
                terminals: [],
                activeTerminalId: nil,
                activeTerminalSlot: 1,
                schedules: [],
                providerSubagents: [:],
                gitReposByCwd: [:],
                workspaceBoards: [:],
                workspaceEvents: [:],
                workspaceOrganizeStatus: [:],
                acpAgents: [],
                artifacts: [],
                conditionalTimers: [],
                goalRuns: [],
                monitorWatches: [],
                workflowRuns: []
            ),
            forHostId: "h1"
        )
        XCTAssertEqual(store.activeAgent?.model, "claude-opus-4-6")
        XCTAssertEqual(store.activeAgent?.effort, .max)
        XCTAssertEqual(store.activeAgent?.fastMode, true)
        XCTAssertEqual(store.activeAgent?.mode, .fullAccess)

        // 5. UI preferences hydrate `activeTurnSendBehavior` (Queue/Steer) cleanly.
        let uiPrefs = FfiClientUiPreferences(
            revision: 5,
            updatedAtMs: 1_700_000_005,
            sidebarSortMode: .recent,
            sidebarFilterMode: .all,
            collapsedProjectIds: [],
            collapsedWorkspaceIds: [],
            hiddenProjectKeys: [],
            threadManualOrder: [:],
            activeTurnSendBehavior: .steer,
            stepDisplayMode: .expandActive,
            coalesceExploration: true,
            defaultSessionMode: "accept_edits",
            defaultProvider: "codex",
            defaultModelByProvider: ["codex": "gpt-5.4"],
            defaultEffortByProvider: ["codex": "high"],
            defaultFastModeByProvider: ["codex": true],
            defaultUseWorktree: false,
            worktreeBranchPrefix: "orbit/",
            themeMode: "system",
            locale: "en",
            enterToSend: true,
            notifyOnApproval: true,
            notifyOnTurnComplete: false,
            notifyOnAgentError: true,
            notifyOnGoalFinished: true,
            notifySoundEnabled: true,
            notifyQuietHoursEnabled: false,
            notifyQuietStartHour: 22,
            notifyQuietEndHour: 8,
            paLastVisitMs: [:],
            dismissedGoalIds: []
        )
        store.applyComposerUiPreferences(uiPrefs)
        XCTAssertEqual(store.composer.deliveryMode, .steer)
    }

    @MainActor
    func testSettingsPresentsAsInWindowSheetWithAdaptiveSizeAndCleanDismissal() throws {
        // 1. Adaptive sheet sizing aligns with Tauri Desktop (`min(1180, 92vw) × min(820, 88vh)`)
        // across default, compact, narrow, standalone, and ultrawide parent windows.
        let standaloneSheet = OrbitMacSettingsWindowController.resolveSheetSize(forParentSize: nil)
        XCTAssertEqual(standaloneSheet.width, 1180)
        XCTAssertEqual(standaloneSheet.height, 820)

        let defaultSheet = OrbitMacSettingsWindowController.resolveSheetSize(
            forParentSize: NSSize(width: 1440, height: 880)
        )
        XCTAssertEqual(defaultSheet.width, 1180)
        XCTAssertEqual(defaultSheet.height, 774)

        let compactSheet = OrbitMacSettingsWindowController.resolveSheetSize(
            forParentSize: NSSize(width: 960, height: 600)
        )
        XCTAssertEqual(compactSheet.width, 883)
        XCTAssertEqual(compactSheet.height, 528)
        XCTAssertLessThan(compactSheet.width, 960)
        XCTAssertLessThan(compactSheet.height, 600)

        let narrowSheet = OrbitMacSettingsWindowController.resolveSheetSize(
            forParentSize: NSSize(width: 700, height: 500)
        )
        XCTAssertLessThanOrEqual(narrowSheet.width, 700 - 40)
        XCTAssertLessThanOrEqual(narrowSheet.height, 500 - 64)

        let ultrawideSheet = OrbitMacSettingsWindowController.resolveSheetSize(
            forParentSize: NSSize(width: 2200, height: 1200)
        )
        XCTAssertEqual(ultrawideSheet.width, 1180)
        XCTAssertEqual(ultrawideSheet.height, 820)

        // 2. Real AppKit sheet attachment & Esc / ⌘W dismissal without closing the parent workspace window.
        let suite = "dev.orbit.macos.tests.settingssheet.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = OrbitMacAppStore()
        let prefs = OrbitMacWindowPreferences(defaults: defaults)
        let hotkey = OrbitMacGlobalHotkeyController()
        let parentWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1440, height: 880),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        parentWindow.isReleasedWhenClosed = false
        parentWindow.orderBack(nil)
        defer { parentWindow.orderOut(nil) }

        let settingsController = OrbitMacSettingsWindowController(
            store: store,
            preferences: prefs,
            hotkeyController: hotkey,
            onHotkeyPresetChanged: { _ in },
            onMenuBarVisibilityChanged: { _ in }
        )

        settingsController.presentAsSheet(in: parentWindow)
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))

        let sheetWindow = try XCTUnwrap(settingsController.window as? OrbitMacSettingsSheetWindow)
        XCTAssertTrue(settingsController.isPresentedAsSheet)
        XCTAssertTrue(parentWindow.attachedSheet === sheetWindow, "Settings must attach as an in-window modal sheet")
        let expectedSheetSize = OrbitMacSettingsWindowController.resolveSheetSize(
            forParentSize: parentWindow.frame.size
        )
        XCTAssertEqual(sheetWindow.frame.width, expectedSheetSize.width, accuracy: 2.0)
        XCTAssertEqual(sheetWindow.frame.height, expectedSheetSize.height, accuracy: 2.0)

        // Custom two-column sheet omits `window.toolbar` so macOS never reserves a phantom 52pt
        // traffic-light void above the sidebar search field; left "Settings" title & right section
        // title + independent Liquid Glass host/close capsules share one crisp 52pt header baseline.
        XCTAssertNil(sheetWindow.toolbar, "In-window Settings sheet should not attach a traffic-light NSToolbar")
        XCTAssertEqual(sheetWindow.titleVisibility, .hidden)
        XCTAssertTrue(sheetWindow.titlebarAppearsTransparent)

        // Pressing Esc dismisses the sheet without closing the parent window.
        sheetWindow.cancelOperation(nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        XCTAssertFalse(settingsController.isPresentedAsSheet)
        XCTAssertNil(parentWindow.attachedSheet)
        XCTAssertTrue(parentWindow.isVisible, "Dismissing Settings sheet via Esc must never close the parent window")

        // Re-present and press ⌘W (`performClose`): must close ONLY the Settings sheet, keeping parent intact.
        settingsController.presentAsSheet(in: parentWindow)
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        XCTAssertTrue(parentWindow.attachedSheet === sheetWindow)

        sheetWindow.performClose(nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        XCTAssertFalse(settingsController.isPresentedAsSheet)
        XCTAssertNil(parentWindow.attachedSheet)
        XCTAssertTrue(parentWindow.isVisible, "Pressing ⌘W in Settings sheet must dismiss only the sheet")
    }

    @MainActor
    func testSheetBackdropClickDismissesSettingsAndRespectsOnboardingBusyAndNestedSheets() throws {
        func makeLeftMouseDown(in window: NSWindow, screenPoint: NSPoint) throws -> NSEvent {
            let localPoint = window.convertPoint(fromScreen: screenPoint)
            return try XCTUnwrap(
                NSEvent.mouseEvent(
                    with: .leftMouseDown,
                    location: localPoint,
                    modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber,
                    context: nil,
                    eventNumber: 1,
                    clickCount: 1,
                    pressure: 1.0
                )
            )
        }

        func outsidePoint(on parent: NSWindow, avoiding sheet: NSWindow) -> NSPoint {
            let candidates: [NSPoint] = [
                NSPoint(x: parent.frame.minX + 8, y: parent.frame.midY),
                NSPoint(x: parent.frame.maxX - 8, y: parent.frame.midY),
                NSPoint(x: parent.frame.midX, y: parent.frame.minY + 8),
                NSPoint(x: parent.frame.midX, y: parent.frame.maxY - 8),
            ]
            return candidates.first { !sheet.frame.contains($0) } ?? NSPoint(x: parent.frame.minX + 4, y: parent.frame.minY + 4)
        }

        let monitor = OrbitSheetBackdropDismissMonitor.shared
        let suite = "dev.orbit.macos.tests.backdrop.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = OrbitMacAppStore()
        let prefs = OrbitMacWindowPreferences(defaults: defaults)
        let hotkey = OrbitMacGlobalHotkeyController()

        let parentWindow = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 1280, height: 840),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        parentWindow.isReleasedWhenClosed = false
        parentWindow.orderBack(nil)
        defer { parentWindow.orderOut(nil) }

        let settingsController = OrbitMacSettingsWindowController(
            store: store,
            preferences: prefs,
            hotkeyController: hotkey,
            onHotkeyPresetChanged: { _ in },
            onMenuBarVisibilityChanged: { _ in }
        )

        // 1. Settings sheet: click inside sheet passes through; click on parent backdrop dismisses Settings only.
        settingsController.presentAsSheet(in: parentWindow)
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        let settingsSheet = try XCTUnwrap(settingsController.window as? OrbitMacSettingsSheetWindow)
        XCTAssertTrue(parentWindow.attachedSheet === settingsSheet)

        let insideEvent = try makeLeftMouseDown(
            in: parentWindow,
            screenPoint: NSPoint(x: settingsSheet.frame.midX, y: settingsSheet.frame.midY)
        )
        XCTAssertNotNil(monitor.handleMouseDown(insideEvent), "Clicks inside sheet bounds must pass through")
        XCTAssertTrue(settingsController.isPresentedAsSheet)

        // 2. While recording a shortcut, backdrop clicks are consumed without dismissing Settings.
        store.shortcuts.isRecordingShortcut = true
        let outsideWhileRecording = try makeLeftMouseDown(
            in: parentWindow,
            screenPoint: outsidePoint(on: parentWindow, avoiding: settingsSheet)
        )
        XCTAssertNil(monitor.handleMouseDown(outsideWhileRecording), "Backdrop click must be consumed")
        RunLoop.current.run(until: Date().addingTimeInterval(0.06))
        XCTAssertTrue(settingsController.isPresentedAsSheet, "Recording shortcut must block backdrop dismissal")
        store.shortcuts.isRecordingShortcut = false

        // 3. Nested sheet stack: clicking grandparent backdrop consumes event without closing Settings;
        //    clicking Settings backdrop closes only the nested sheet.
        let nestedSheet = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        nestedSheet.isReleasedWhenClosed = false
        var nestedDismissed = false
        let nestedHost = NSHostingView(
            rootView: Text("Nested")
                .frame(width: 320, height: 200)
        )
        nestedSheet.contentView = nestedHost
        settingsSheet.beginSheet(nestedSheet) { _ in nestedDismissed = true }
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        XCTAssertTrue(settingsSheet.attachedSheet === nestedSheet)

        let grandparentClick = try makeLeftMouseDown(
            in: parentWindow,
            screenPoint: outsidePoint(on: parentWindow, avoiding: settingsSheet)
        )
        XCTAssertNil(monitor.handleMouseDown(grandparentClick))
        RunLoop.current.run(until: Date().addingTimeInterval(0.06))
        XCTAssertTrue(settingsController.isPresentedAsSheet, "Grandparent click must never bypass nested sheet")
        XCTAssertTrue(settingsSheet.attachedSheet === nestedSheet)

        settingsSheet.endSheet(nestedSheet)
        RunLoop.current.run(until: Date().addingTimeInterval(0.06))
        XCTAssertTrue(nestedDismissed)
        XCTAssertNil(settingsSheet.attachedSheet)

        // 4. Now with no nested sheet, clicking dimmed parent backdrop dismisses Settings cleanly.
        let settingsBackdropClick = try makeLeftMouseDown(
            in: parentWindow,
            screenPoint: outsidePoint(on: parentWindow, avoiding: settingsSheet)
        )
        XCTAssertNil(monitor.handleMouseDown(settingsBackdropClick))
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        XCTAssertFalse(settingsController.isPresentedAsSheet)
        XCTAssertNil(parentWindow.attachedSheet)
        XCTAssertTrue(parentWindow.isVisible)

        // 5. SwiftUI `.sheet` with `.orbitSheetBackdropDismissDisabled(true)` blocks backdrop dismiss
        //    (covers Onboarding & busy save/execute guards); setting `false` enables clean binding dismissal.
        var isPresented = true
        var onDismissCount = 0
        var isBlocked = true

        struct GuardedSheetHost: View {
            @Binding var isPresented: Bool
            let isBlocked: Bool
            let onDismiss: () -> Void
            var body: some View {
                Color.clear
                    .frame(width: 900, height: 680)
                    .sheet(isPresented: $isPresented, onDismiss: onDismiss) {
                        Text("Guarded")
                            .frame(width: 300, height: 200)
                            .orbitSheetBackdropDismissDisabled(isBlocked)
                    }
            }
        }

        let swiftUIParent = NSWindow(
            contentRect: NSRect(x: 120, y: 120, width: 900, height: 680),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        swiftUIParent.isReleasedWhenClosed = false
        let hostView = NSHostingView(
            rootView: GuardedSheetHost(
                isPresented: Binding(get: { isPresented }, set: { isPresented = $0 }),
                isBlocked: isBlocked,
                onDismiss: { onDismissCount += 1 }
            )
        )
        swiftUIParent.contentView = hostView
        swiftUIParent.orderBack(nil)
        defer { swiftUIParent.orderOut(nil) }
        RunLoop.current.run(until: Date().addingTimeInterval(0.14))

        let guardedSheet = try XCTUnwrap(swiftUIParent.attachedSheet)
        XCTAssertTrue(OrbitSheetBackdropDismissPolicy.shared.isDisabled(for: guardedSheet))

        let blockedClick = try makeLeftMouseDown(
            in: swiftUIParent,
            screenPoint: outsidePoint(on: swiftUIParent, avoiding: guardedSheet)
        )
        XCTAssertNil(monitor.handleMouseDown(blockedClick))
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        XCTAssertTrue(isPresented, "Backdrop-disabled sheet must remain open on outside click")
        XCTAssertEqual(onDismissCount, 0)

        // Flip to dismissible in-place (same as isSaving becoming false) -> updates binding & fires onDismiss.
        isBlocked = false
        hostView.rootView = GuardedSheetHost(
            isPresented: Binding(get: { isPresented }, set: { isPresented = $0 }),
            isBlocked: isBlocked,
            onDismiss: { onDismissCount += 1 }
        )
        RunLoop.current.run(until: Date().addingTimeInterval(0.10))
        let dismissibleSheet = try XCTUnwrap(swiftUIParent.attachedSheet)
        XCTAssertFalse(OrbitSheetBackdropDismissPolicy.shared.isDisabled(for: dismissibleSheet))

        let allowClick = try makeLeftMouseDown(
            in: swiftUIParent,
            screenPoint: outsidePoint(on: swiftUIParent, avoiding: dismissibleSheet)
        )
        XCTAssertNil(monitor.handleMouseDown(allowClick))
        RunLoop.current.run(until: Date().addingTimeInterval(0.14))
        XCTAssertFalse(isPresented, "Dismissible SwiftUI sheet must update binding on backdrop click")
        XCTAssertEqual(onDismissCount, 1, "Dismissible SwiftUI sheet must fire onDismiss")

        // 6. Onboarding sheet explicitly opts out of backdrop click dismissal.
        var onboardingPresented = true
        let onboardingParent = NSWindow(
            contentRect: NSRect(x: 140, y: 140, width: 960, height: 760),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        onboardingParent.isReleasedWhenClosed = false
        onboardingParent.contentView = NSHostingView(
            rootView: Color.clear
                .frame(width: 960, height: 760)
                .sheet(
                    isPresented: Binding(get: { onboardingPresented }, set: { onboardingPresented = $0 })
                ) {
                    OrbitMacOnboardingSheet(
                        store: store,
                        preferences: prefs,
                        onDismiss: { onboardingPresented = false }
                    )
                }
        )
        onboardingParent.orderBack(nil)
        defer { onboardingParent.orderOut(nil) }
        RunLoop.current.run(until: Date().addingTimeInterval(0.16))

        let onboardingSheet = try XCTUnwrap(onboardingParent.attachedSheet)
        XCTAssertTrue(
            OrbitSheetBackdropDismissPolicy.shared.isDisabled(for: onboardingSheet),
            "Onboarding sheet must opt out of backdrop click dismissal"
        )
        let onboardingClick = try makeLeftMouseDown(
            in: onboardingParent,
            screenPoint: outsidePoint(on: onboardingParent, avoiding: onboardingSheet)
        )
        XCTAssertNil(monitor.handleMouseDown(onboardingClick))
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        XCTAssertTrue(onboardingPresented, "Clicking backdrop must never dismiss Onboarding")
        onboardingParent.endSheet(onboardingSheet)
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    }

    @MainActor
    func testStageScrollGeometryAndLiveConversationViewNeverBouncesUpAtBottom() throws {
        // 1. Pure scroll-geometry invariants (including 52pt unified toolbar topInset).
        let atBottom = OrbitMacStageScrollGeometry(
            documentHeight: 2400,
            visibleHeight: 700,
            contentOriginY: 1700,
            topInset: 52,
            bottomInset: 0,
            isFlipped: true
        )
        XCTAssertEqual(atBottom.minOriginY, -52)
        XCTAssertEqual(atBottom.maxOriginY, 1700)
        XCTAssertEqual(atBottom.bottomOriginY, 1700)
        XCTAssertEqual(atBottom.distanceFromBottom, 0)
        XCTAssertTrue(atBottom.isNearBottom)
        XCTAssertTrue(atBottom.isInPinReengageZone)
        XCTAssertNil(atBottom.forwardAutoFollowOriginY, "Already at bottom must never trigger upward scroll")
        XCTAssertFalse(atBottom.shouldTriggerTopPagination(initialScrollSettled: true))

        // Streaming grows document by +80pt while origin stays at 1700 -> forward auto-follow advances to 1780.
        let afterGrowth = OrbitMacStageScrollGeometry(
            documentHeight: 2480,
            visibleHeight: 700,
            contentOriginY: 1700,
            topInset: 52,
            bottomInset: 0,
            isFlipped: true
        )
        XCTAssertEqual(afterGrowth.forwardAutoFollowOriginY, 1780)

        // Elastic overscroll past bottom (originY = 1740 > maxOriginY = 1700) must NEVER trigger upward auto-follow.
        let overscrolled = OrbitMacStageScrollGeometry(
            documentHeight: 2400,
            visibleHeight: 700,
            contentOriginY: 1740,
            topInset: 52,
            bottomInset: 0,
            isFlipped: true
        )
        XCTAssertEqual(overscrolled.distanceFromBottom, 0)
        XCTAssertNil(overscrolled.forwardAutoFollowOriginY)

        // Top pagination is strictly gated until initial scroll settles and user scrolls near top.
        let atTop = OrbitMacStageScrollGeometry(
            documentHeight: 2400,
            visibleHeight: 700,
            contentOriginY: -52,
            topInset: 52,
            bottomInset: 0,
            isFlipped: true
        )
        XCTAssertEqual(atTop.distanceFromTop, 0)
        XCTAssertFalse(atTop.shouldTriggerTopPagination(initialScrollSettled: false), "Must not paginate before initial settle")
        XCTAssertTrue(atTop.shouldTriggerTopPagination(initialScrollSettled: true))

        // Prepend compensation shifts origin downward by exact addedHeight with 0.0pt drift.
        let afterPrepend = OrbitMacStageScrollGeometry(
            documentHeight: 3200,
            visibleHeight: 700,
            contentOriginY: 40,
            topInset: 52,
            bottomInset: 0,
            isFlipped: true
        )
        XCTAssertEqual(afterPrepend.compensatedOriginYAfterPrepend(previousOriginY: 40, addedHeight: 800), 840)

        // Turn scroll target clears the 52pt unified toolbar + 16pt breathing room.
        XCTAssertEqual(atBottom.originYForTurn(frameMinY: 600, topPadding: 16), 532)

        // Outline Rail active turn resolution tracks reading viewport cleanly.
        let turnFrames: [String: CGRect] = [
            "t1": CGRect(x: 0, y: 20, width: 700, height: 220),
            "t2": CGRect(x: 0, y: 262, width: 700, height: 300),
            "t3": CGRect(x: 0, y: 584, width: 700, height: 280),
        ]
        XCTAssertEqual(
            OrbitMacStageLogic.resolveActiveVisibleTurnKey(framesByKey: turnFrames, orderedTurnKeys: ["t1", "t2", "t3"], viewportAnchorY: 120),
            "t1"
        )
        XCTAssertEqual(
            OrbitMacStageLogic.resolveActiveVisibleTurnKey(framesByKey: turnFrames, orderedTurnKeys: ["t1", "t2", "t3"], viewportAnchorY: 400),
            "t2"
        )
        XCTAssertEqual(
            OrbitMacStageLogic.resolveActiveVisibleTurnKey(framesByKey: turnFrames, orderedTurnKeys: ["t1", "t2", "t3"], viewportAnchorY: 700),
            "t3"
        )

        // 2. Real mounted OrbitMacStageConversationView inside NSWindow:
        //    Verify stable document height, exact bottom settle (never stopping 150pt short!),
        //    no upward bounce on subsequent stage updates, and user upward scroll not hijacked.
        func makeSyntheticTurn(index: Int) -> FfiStageTurn {
            let seq = UInt64(index * 2 + 1)
            let prompt = FfiTimelineItem.userPrompt(
                seq: seq,
                messageId: "m-\(index)",
                text: "User question #\(index): please inspect the stage scroll behavior and make sure it stays completely stable.",
                displayText: "User question #\(index): please inspect the stage scroll behavior and make sure it stays completely stable.",
                slashDirective: nil,
                badges: [],
                inferredBadges: [],
                blocks: [],
                timestampMs: 1_700_000_000_000 + Int64(index * 1000)
            )
            let reply = FfiTimelineItem.assistantMessage(
                seq: seq + 1,
                itemId: "a-\(index)",
                text: "Detailed answer #\(index):\nLine one of explanation.\nLine two with additional context so each turn has realistic multi-line height.",
                streaming: false,
                blocks: [],
                timestampMs: 1_700_000_000_500 + Int64(index * 1000)
            )
            return FfiStageTurn(
                key: "turn-\(index)",
                turnIndex: UInt32(index),
                anchorSeq: seq,
                userPrompt: prompt,
                agentMessage: nil,
                isCompactionCommand: false,
                foldedSteps: [],
                workCounts: FfiTurnWorkCounts(
                    editedFileCount: 0,
                    createdFileCount: 0,
                    commandCount: 0,
                    readFileCount: 0,
                    searchCount: 0,
                    subagentCount: 0,
                    mcpServerCount: 0,
                    otherToolCount: 0,
                    thoughtCount: 0,
                    narrationCount: 0,
                    actionSteps: 0,
                    totalSteps: 0,
                    failedCount: 0,
                    deniedCount: 0,
                    unrecoveredFailureCount: 0,
                    additions: 0,
                    deletions: 0
                ),
                workSummaryLabel: "",
                workSummaryLiveLabel: "",
                workSummaryLiveDetail: nil,
                workSummaryIncludesFailure: false,
                thoughtDurationMs: nil,
                workDurationMs: nil,
                turnDurationMs: nil,
                terminalReply: reply,
                lastAssistantReply: reply,
                notices: [],
                compactions: [],
                liveSegments: [.assistantMessage(key: "turn-\(index):reply", item: reply)],
                turnDiffs: [],
                hasError: false,
                hasUnrecoveredError: false,
                hasActiveItem: false,
                startedAtMs: 1_700_000_000_000 + Int64(index * 1000),
                completedAtMs: 1_700_000_000_500 + Int64(index * 1000),
                latestActivityMs: 1_700_000_000_500 + Int64(index * 1000),
                latestVisibleProgressMs: 1_700_000_000_500 + Int64(index * 1000),
                foldHint: nil,
                displaySegments: [.assistantMessage(key: "turn-\(index):reply", item: reply)],
                hasVisibleBody: true,
                forkUpToSeq: seq + 1,
                footerReplyText: "Detailed answer #\(index)",
                effectiveWorkDurationMs: nil,
                trailingActivityStartedAtMs: nil
            )
        }

        let suite = "dev.orbit.macos.tests.stagescroll.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = OrbitMacAppStore()
        let prefs = OrbitMacWindowPreferences(defaults: defaults)
        let controller = OrbitMacStageConversationController()
        controller.bottomDockInset = 140

        let scope = OrbitSessionScopeKey(hostId: "h1", agentId: "a1")
        let initialTurns = (0..<18).map(makeSyntheticTurn)
        let stageStore = store.stagePool.store(for: scope)
        stageStore.applyFullStage(
            FfiAgentStage(
                revision: 1,
                hostId: "h1",
                agent: nil,
                turns: initialTurns,
                pendingPermissions: [],
                pendingQuestions: [],
                sessionTurnDiffs: [],
                insights: FfiSessionInsights(
                    touchedFiles: [],
                    backgroundTasks: [],
                    subagents: [],
                    detectedLocalUrls: []
                ),
                latestSeq: 36,
                pendingPlanApproval: nil
            )
        )

        let view = OrbitMacStageConversationView(
            store: store,
            preferences: prefs,
            controller: controller,
            explicitScope: scope,
            compactMode: false
        )
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: 820, height: 600)
        let window = NSWindow(
            contentRect: host.frame,
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.orderOut(nil) }

        RunLoop.current.run(until: Date().addingTimeInterval(0.16))

        func findScrollView(in root: NSView) -> NSScrollView? {
            if let sv = root as? NSScrollView { return sv }
            for sub in root.subviews {
                if let found = findScrollView(in: sub) { return found }
            }
            return nil
        }

        let scrollView = try XCTUnwrap(findScrollView(in: host), "Stage view must host an NSScrollView")
        let docView = try XCTUnwrap(scrollView.documentView)
        // Wait for progressive tail backfill + initial bottom settle to quiesce deterministically even on slower CI VMs.
        var lastObservedHeight = docView.frame.height
        var stablePasses = 0
        let settleDeadline = Date().addingTimeInterval(1.0)
        while Date() < settleDeadline && stablePasses < 2 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.08))
            let nextHeight = docView.frame.height
            if abs(nextHeight - lastObservedHeight) <= 0.5 && nextHeight > 0 {
                stablePasses += 1
            } else {
                stablePasses = 0
                lastObservedHeight = nextHeight
            }
        }
        let initialDocHeight = docView.frame.height
        let visibleHeight = scrollView.contentView.bounds.height
        XCTAssertGreaterThan(initialDocHeight, visibleHeight + 400, "18 multi-line turns must overflow viewport")

        let settledOriginY = scrollView.contentView.bounds.origin.y
        let settledMaxY = max(-scrollView.contentView.contentInsets.top, initialDocHeight + scrollView.contentView.contentInsets.bottom - visibleHeight)
        XCTAssertEqual(
            settledOriginY,
            settledMaxY,
            accuracy: 2.0,
            "Initial settle must land at exact true document bottom (origin=\(settledOriginY), max=\(settledMaxY)), never stopping bottomInset (~156pt) short!"
        )
        XCTAssertTrue(controller.isNearBottom)

        // Append a new turn while pinned at bottom -> must advance smoothly downward, NEVER bounce upward.
        var nextTurns = initialTurns
        nextTurns.append(makeSyntheticTurn(index: 18))
        stageStore.applyFullStage(
            FfiAgentStage(
                revision: 2,
                hostId: "h1",
                agent: nil,
                turns: nextTurns,
                pendingPermissions: [],
                pendingQuestions: [],
                sessionTurnDiffs: [],
                insights: FfiSessionInsights(
                    touchedFiles: [],
                    backgroundTasks: [],
                    subagents: [],
                    detectedLocalUrls: []
                ),
                latestSeq: 38,
                pendingPlanApproval: nil
            )
        )
        RunLoop.current.run(until: Date().addingTimeInterval(0.12))

        let grownDocHeight = docView.frame.height
        let afterAppendOriginY = scrollView.contentView.bounds.origin.y
        let afterAppendMaxY = max(-scrollView.contentView.contentInsets.top, grownDocHeight + scrollView.contentView.contentInsets.bottom - scrollView.contentView.bounds.height)
        XCTAssertGreaterThan(grownDocHeight, initialDocHeight + 40)
        XCTAssertGreaterThanOrEqual(
            afterAppendOriginY,
            settledOriginY,
            "Appending a turn while at bottom must NEVER bounce upward"
        )
        XCTAssertEqual(afterAppendOriginY, afterAppendMaxY, accuracy: 2.0)
        XCTAssertTrue(controller.isNearBottom)

        // Manual upward scroll disengages pinning so subsequent updates never hijack the user's scroll position.
        let manualUpY = max(0, afterAppendMaxY - 420)
        scrollView.contentView.setBoundsOrigin(NSPoint(x: 0, y: manualUpY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        RunLoop.current.run(until: Date().addingTimeInterval(0.06))
        XCTAssertFalse(controller.isNearBottom, "Scrolling up 420pt must reveal Jump-to-Latest")
        // Verify eager VStack document height stays rock-solid when scrolling up (no LazyVStack height jump).
        XCTAssertEqual(docView.frame.height, grownDocHeight, accuracy: 1.0, "Scroll height must stay completely stable during scrolling")

        var thirdTurns = nextTurns
        thirdTurns.append(makeSyntheticTurn(index: 19))
        stageStore.applyFullStage(
            FfiAgentStage(
                revision: 3,
                hostId: "h1",
                agent: nil,
                turns: thirdTurns,
                pendingPermissions: [],
                pendingQuestions: [],
                sessionTurnDiffs: [],
                insights: FfiSessionInsights(
                    touchedFiles: [],
                    backgroundTasks: [],
                    subagents: [],
                    detectedLocalUrls: []
                ),
                latestSeq: 40,
                pendingPlanApproval: nil
            )
        )
        RunLoop.current.run(until: Date().addingTimeInterval(0.10))
        XCTAssertEqual(
            scrollView.contentView.bounds.origin.y,
            manualUpY,
            accuracy: 2.0,
            "Incoming turns while scrolled up must never hijack the user's viewport back to bottom"
        )
    }

    @MainActor
    func testSidebarColdLaunchAutoSelectExpandsCollapsedParentAndReClickIsStrictNoOp() {
        let store = OrbitMacAppStore()
        func makeCard(id: String, title: String, isRunning: Bool = false, isPersonalRouter: Bool = false) -> FfiAgentCard {
            FfiAgentCard(
                agentId: id,
                workspaceId: "ws1",
                cwd: "/Users/jess/Code/orbit",
                title: title,
                provider: .claudeCode,
                providerLabel: "Claude Code",
                model: "claude-opus-4-6",
                effort: .medium,
                fastMode: false,
                mode: .acceptEdits,
                statusLabel: isRunning ? "Running" : "Idle",
                isRunning: isRunning,
                hasBackgroundTasks: false,
                hasArmedTimers: false,
                hasRunningSubagents: false,
                hasPendingAsyncWork: false,
                isAwaitingPermission: false,
                parentAgentId: nil,
                parentHostId: nil,
                archivedAtRfc3339: nil,
                handle: nil,
                clusterSuggestion: nil,
                worktreeBranch: nil,
                taskSummary: nil,
                forkedFromAgentId: nil,
                forkedAtSeq: nil,
                acpAgentId: nil,
                attentionLabel: nil,
                latestSeq: 12,
                createdAtRfc3339: "2026-12-18T10:00:00Z",
                lastHumanPromptAtRfc3339: "2026-12-18T10:04:00Z",
                updatedAtRfc3339: "2026-12-18T10:05:00Z",
                isPinned: false,
                seenSeq: 12,
                isUnread: !isRunning,
                queuedPrompts: [],
                labels: [:],
                isPersonalRouter: isPersonalRouter,
                isForegroundRunning: isRunning
            )
        }

        let convCollapsed = FfiSidebarConversation(
            hostId: "h1",
            agent: makeCard(id: "ag-collapsed", title: "Collapsed Project Thread"),
            isWorktree: false,
            isPinned: false,
            isUnread: false,
            seenSeq: 12
        )
        let convRunning = FfiSidebarConversation(
            hostId: "h1",
            agent: makeCard(id: "ag-running", title: "Active Running Thread", isRunning: true),
            isWorktree: false,
            isPinned: false,
            isUnread: false,
            seenSeq: 12
        )
        let collapsedProject = FfiSidebarProjectGroup(
            id: "h1::/Users/jess/Code/collapsed",
            hostId: "h1",
            name: "collapsed",
            primaryCwd: "/Users/jess/Code/collapsed",
            directories: ["/Users/jess/Code/collapsed"],
            gitBranch: "main",
            isGitRepo: true,
            nestedGitRepos: [],
            pinnedProjectId: nil,
            isHomeWorkspace: false,
            sortWeightMs: 200,
            sortOrderKey: "a",
            conversations: [convCollapsed],
            workspaces: [],
            unclassifiedConversations: [convCollapsed]
        )
        let expandedProject = FfiSidebarProjectGroup(
            id: "h1::/Users/jess/Code/orbit",
            hostId: "h1",
            name: "orbit",
            primaryCwd: "/Users/jess/Code/orbit",
            directories: ["/Users/jess/Code/orbit"],
            gitBranch: "main",
            isGitRepo: true,
            nestedGitRepos: [],
            pinnedProjectId: nil,
            isHomeWorkspace: false,
            sortWeightMs: 100,
            sortOrderKey: "b",
            conversations: [convRunning],
            workspaces: [],
            unclassifiedConversations: [convRunning]
        )
        let sidebar = FfiFleetSidebar(
            revision: 1,
            projects: [collapsedProject, expandedProject],
            launchpadProjects: [],
            needsAttention: [],
            pinnedConversations: [],
            sort: .recent,
            filter: .all
        )
        store.fleet.applySidebar(sidebar)

        // Bug 1A: When the first project is collapsed, autoSelect prefers an expanded visible project.
        store.collapsedProjectIds = [collapsedProject.id]
        store.autoSelectInitialSessionIfNeeded()
        XCTAssertEqual(store.activeScope, OrbitSessionScopeKey(hostId: "h1", agentId: "ag-running"))
        XCTAssertGreaterThan(store.sidebarScrollToSelectedNonce, 0)

        // Bug 1B: When ALL projects are collapsed, autoSelect picks the first thread AND expands its parent!
        let storeAllCollapsed = OrbitMacAppStore()
        storeAllCollapsed.fleet.applySidebar(sidebar)
        storeAllCollapsed.collapsedProjectIds = [collapsedProject.id, expandedProject.id]
        storeAllCollapsed.autoSelectInitialSessionIfNeeded()
        XCTAssertEqual(storeAllCollapsed.activeScope, OrbitSessionScopeKey(hostId: "h1", agentId: "ag-collapsed"))
        XCTAssertFalse(
            storeAllCollapsed.collapsedProjectIds.contains(collapsedProject.id),
            "Auto-selecting a conversation inside a collapsed project must expand that project so the selection is visible"
        )

        // Bug 1C: Selecting a Personal Agent marks `isPersonalAgentSelected == true` even before briefing arrives.
        let personalCard = makeCard(id: "ag-personal", title: "Personal Agent", isPersonalRouter: true)
        let personalStore = OrbitMacAppStore()
        let hostCard = FfiHostCard(
            hostId: "h1",
            displayName: "Local",
            hostname: "localhost",
            customName: nil,
            sshAlias: nil,
            routeMode: .auto,
            remoteDaemonPort: 6868,
            customDirectEndpoint: nil,
            viaSshTunnel: false,
            lastPingMs: 1,
            daemonVersion: "0.15.47",
            daemonProtocolVersion: 2,
            clientProtocolVersion: 2,
            osArch: "macos-arm64",
            daemonPubkeyB64: "",
            directEndpoints: [],
            relayUrl: nil,
            connectionState: .onlineDirect,
            lastError: nil,
            availableProviders: [.claudeCode],
            workspaceCount: 1,
            agentCount: 1,
            pendingApprovalCount: 0,
            supportsServerQueue: true,
            isLocal: true,
            meshParticipate: false,
            composerDraftSyncSupported: true
        )
        personalStore.fleet.applyOverview(
            FfiFleetOverview(revision: 1, totalPendingApprovals: 0, hosts: [hostCard], projects: [], projectOrder: [])
        )
        personalStore.fleet.applyHostDetail(
            FfiHostDetail(
                revision: 1,
                host: hostCard,
                discoveredProjects: [],
                directoryListing: nil,
                providerCatalogs: [],
                workspaces: [],
                agents: [personalCard],
                archivedAgents: [],
                lastCreatedAgentId: nil,
                replacedOptimisticAgents: [:],
                quotas: [],
                terminals: [],
                activeTerminalId: nil,
                activeTerminalSlot: 1,
                schedules: [],
                providerSubagents: [:],
                gitReposByCwd: [:],
                workspaceBoards: [:],
                workspaceEvents: [:],
                workspaceOrganizeStatus: [:],
                acpAgents: [],
                artifacts: [],
                conditionalTimers: [],
                goalRuns: [],
                monitorWatches: [],
                workflowRuns: [],
                archivedWorkspaces: [],
                workspaceScripts: nil
            ),
            forHostId: "h1"
        )
        personalStore.selectSession(hostId: "h1", agentId: "ag-personal")
        XCTAssertTrue(
            personalStore.isPersonalAgentSelected,
            "Personal router conversation must highlight Personal Agent in sidebar even before briefing hydrates"
        )

        // Bug 2: Re-clicking the already-selected conversation must be a strict no-op (no git/file wipe!).
        let fakeReview = FfiGitReview(
            revision: 5,
            hostId: "h1",
            cwd: "/Users/jess/Code/orbit",
            isGitRepo: true,
            branch: "feat/perf",
            upstream: nil,
            ahead: 0,
            behind: 0,
            selectedPath: nil,
            statusReverifyPending: false,
            rawDiff: "",
            changedFiles: [],
            diffFiles: [],
            staged: false,
            diffRevision: 5,
            diffInFlight: false,
            statusRevision: 5
        )
        store.activeGitReview = fakeReview
        store.syncDerivedActiveState()
        XCTAssertTrue(store.activeRepoIsGit)
        let activeStoreRef = store.activeStageStore
        store.selectSession(hostId: "h1", agentId: "ag-running")
        XCTAssertEqual(store.activeGitReview?.branch, "feat/perf", "Re-clicking the active session must NOT clear activeGitReview")
        XCTAssertTrue(store.activeStageStore === activeStoreRef, "Re-clicking the active session must keep the exact stage store instance")
    }

    @MainActor
    func testStageStoreNoOpDeltaDoesNotInvalidateAndPrependDeltaBumpsVersion() {
        let scope = OrbitSessionScopeKey(hostId: "h1", agentId: "ag-1")
        let stageStore = OrbitStageStore(scope: scope, defaultTurnLimit: 40)

        func makeTurn(key: String, idx: UInt32, seq: UInt64) -> FfiStageTurn {
            FfiStageTurn(
                key: key,
                turnIndex: idx,
                anchorSeq: seq,
                userPrompt: nil,
                agentMessage: nil,
                isCompactionCommand: false,
                foldedSteps: [],
                workCounts: FfiTurnWorkCounts(
                    editedFileCount: 0,
                    createdFileCount: 0,
                    commandCount: 0,
                    readFileCount: 0,
                    searchCount: 0,
                    subagentCount: 0,
                    mcpServerCount: 0,
                    otherToolCount: 0,
                    thoughtCount: 0,
                    narrationCount: 0,
                    actionSteps: 0,
                    totalSteps: 0,
                    failedCount: 0,
                    deniedCount: 0,
                    unrecoveredFailureCount: 0,
                    additions: 0,
                    deletions: 0
                ),
                workSummaryLabel: "",
                workSummaryLiveLabel: "",
                workSummaryLiveDetail: nil,
                workSummaryIncludesFailure: false,
                thoughtDurationMs: nil,
                workDurationMs: nil,
                turnDurationMs: nil,
                terminalReply: nil,
                lastAssistantReply: nil,
                notices: [],
                compactions: [],
                liveSegments: [],
                turnDiffs: [],
                hasError: false,
                hasUnrecoveredError: false,
                hasActiveItem: false,
                startedAtMs: 1_700_000_000_000,
                completedAtMs: 1_700_000_001_000,
                latestActivityMs: 1_700_000_001_000,
                latestVisibleProgressMs: 1_700_000_001_000,
                foldHint: nil,
                displaySegments: [],
                hasVisibleBody: true,
                forkUpToSeq: nil,
                footerReplyText: nil,
                effectiveWorkDurationMs: nil,
                trailingActivityStartedAtMs: nil
            )
        }

        let emptyInsights = FfiSessionInsights(touchedFiles: [], backgroundTasks: [], subagents: [], detectedLocalUrls: [])
        let initialDelta = FfiAgentStageDelta(
            revision: 10,
            hostId: "h1",
            agent: nil,
            replaceFromTurnIndex: 0,
            changedTurns: [makeTurn(key: "t-2", idx: 0, seq: 20)],
            totalTurnCount: 1,
            pendingPermissions: [],
            pendingQuestions: [],
            sessionTurnDiffs: [],
            insights: emptyInsights,
            latestSeq: 20,
            reset: false,
            auxRevision: 3,
            auxUnchanged: false,
            windowStartTurnIndex: 0,
            hasOlderTurns: true,
            oldestLoadedSeq: 20,
            hasOlderHistory: true,
            activeTurnKey: nil,
            pendingPlanApproval: nil
        )
        XCTAssertTrue(stageStore.applyDelta(initialDelta, isFullRead: true))
        XCTAssertEqual(stageStore.turns.count, 1)
        XCTAssertTrue(stageStore.hasTurns)

        // 1. No-op delta with identical revision & empty changedTurns must NOT fire `@Observable` invalidation.
        let invalidated = OSAllocatedUnfairLock<Bool>(initialState: false)
        withObservationTracking {
            _ = stageStore.stage
            _ = stageStore.turns
            _ = stageStore.pendingPermissions
        } onChange: {
            invalidated.withLock { $0 = true }
        }
        let noOpDelta = FfiAgentStageDelta(
            revision: 10,
            hostId: "h1",
            agent: nil,
            replaceFromTurnIndex: 1,
            changedTurns: [],
            totalTurnCount: 1,
            pendingPermissions: [],
            pendingQuestions: [],
            sessionTurnDiffs: [],
            insights: emptyInsights,
            latestSeq: 20,
            reset: false,
            auxRevision: 3,
            auxUnchanged: true,
            windowStartTurnIndex: 0,
            hasOlderTurns: true,
            oldestLoadedSeq: 20,
            hasOlderHistory: true,
            activeTurnKey: nil,
            pendingPlanApproval: nil
        )
        XCTAssertTrue(stageStore.applyDelta(noOpDelta, isFullRead: false))
        XCTAssertFalse(invalidated.withLock { $0 }, "Identical no-op delta must never trigger @Observable invalidations")

        // 2. Streaming text delta with `auxUnchanged == true` must NOT invalidate `pendingPermissions` or `insights`.
        let auxInvalidated = OSAllocatedUnfairLock<Bool>(initialState: false)
        withObservationTracking {
            _ = stageStore.pendingPermissions
            _ = stageStore.insights
            _ = stageStore.sessionTurnDiffs
        } onChange: {
            auxInvalidated.withLock { $0 = true }
        }
        let streamDelta = FfiAgentStageDelta(
            revision: 11,
            hostId: "h1",
            agent: nil,
            replaceFromTurnIndex: 0,
            changedTurns: [makeTurn(key: "t-2", idx: 0, seq: 21)],
            totalTurnCount: 1,
            pendingPermissions: [],
            pendingQuestions: [],
            sessionTurnDiffs: [],
            insights: emptyInsights,
            latestSeq: 21,
            reset: false,
            auxRevision: 3,
            auxUnchanged: true,
            windowStartTurnIndex: 0,
            hasOlderTurns: true,
            oldestLoadedSeq: 20,
            hasOlderHistory: true,
            activeTurnKey: nil,
            pendingPlanApproval: nil
        )
        XCTAssertTrue(stageStore.applyDelta(streamDelta, isFullRead: false))
        XCTAssertFalse(auxInvalidated.withLock { $0 }, "Streaming text delta with auxUnchanged=true must never invalidate Overview/PendingDecisions observers")

        // 3. Full/reset delta arriving with older turns prepended ahead of `t-2` must bump `prependCommitVersion`.
        let prevPrependVer = stageStore.prependCommitVersion
        let remotePrependedDelta = FfiAgentStageDelta(
            revision: 12,
            hostId: "h1",
            agent: nil,
            replaceFromTurnIndex: 0,
            changedTurns: [makeTurn(key: "t-0", idx: 0, seq: 5), makeTurn(key: "t-1", idx: 1, seq: 10), makeTurn(key: "t-2", idx: 2, seq: 21)],
            totalTurnCount: 3,
            pendingPermissions: [],
            pendingQuestions: [],
            sessionTurnDiffs: [],
            insights: emptyInsights,
            latestSeq: 21,
            reset: true,
            auxRevision: 3,
            auxUnchanged: false,
            windowStartTurnIndex: 0,
            hasOlderTurns: false,
            oldestLoadedSeq: 5,
            hasOlderHistory: false,
            activeTurnKey: nil,
            pendingPlanApproval: nil
        )
        XCTAssertTrue(stageStore.applyDelta(remotePrependedDelta, isFullRead: true))
        XCTAssertEqual(stageStore.prependCommitVersion, prevPrependVer + 1)
        XCTAssertEqual(stageStore.lastPrependAddedTurnCount, 2)
    }

    @MainActor
    func testBatch1ReviewFixesTurnLimitStabilityOwnerPinningAndPromotedCollapse() {
        // 1. B1 fix: Owner-keyed pinning keeps a scope pinned across multiple owners without double-counting repeated calls.
        let pool = OrbitStageStorePool(maxActiveStores: 4, defaultTurnLimit: 40)
        let scopeA = OrbitSessionScopeKey(hostId: "h1", agentId: "ag-a")
        let scopeB = OrbitSessionScopeKey(hostId: "h1", agentId: "ag-b")
        let storeA = pool.store(for: scopeA)
        XCTAssertNotNil(pool.existingStore(for: scopeA))

        pool.pin(scopeA, owner: "main")
        pool.pin(scopeA, owner: "main") // duplicate pin from same owner must be idempotent
        pool.pin(scopeA, owner: "pane-1")
        XCTAssertTrue(pool.isPinned(scopeA))

        pool.unpin(scopeA, owner: "main")
        XCTAssertTrue(pool.isPinned(scopeA), "Scope must remain pinned while another owner ('pane-1') still holds it")
        pool.unpin(scopeA, owner: "pane-1")
        XCTAssertFalse(pool.isPinned(scopeA), "Scope must unpin once all distinct owners release it")

        // Verify resolvedTurnLimit never inflates past `turns.count` (preserves Rust DeltaWindow::Relative invariant).
        let emptyInsights = FfiSessionInsights(touchedFiles: [], backgroundTasks: [], subagents: [], detectedLocalUrls: [])
        let turns55: [FfiStageTurn] = (0..<55).map { idx in
            FfiStageTurn(
                key: "t-\(idx)",
                turnIndex: UInt32(idx),
                anchorSeq: UInt64(idx + 1),
                userPrompt: nil,
                agentMessage: nil,
                isCompactionCommand: false,
                foldedSteps: [],
                workCounts: FfiTurnWorkCounts(
                    editedFileCount: 0, createdFileCount: 0, commandCount: 0, readFileCount: 0,
                    searchCount: 0, subagentCount: 0, mcpServerCount: 0, otherToolCount: 0,
                    thoughtCount: 0, narrationCount: 0, actionSteps: 0, totalSteps: 0,
                    failedCount: 0, deniedCount: 0, unrecoveredFailureCount: 0, additions: 0, deletions: 0
                ),
                workSummaryLabel: "", workSummaryLiveLabel: "", workSummaryLiveDetail: nil,
                workSummaryIncludesFailure: false, thoughtDurationMs: nil, workDurationMs: nil,
                turnDurationMs: nil, terminalReply: nil, lastAssistantReply: nil,
                notices: [], compactions: [], liveSegments: [], turnDiffs: [],
                hasError: false, hasUnrecoveredError: false, hasActiveItem: false,
                startedAtMs: 0, completedAtMs: 0, latestActivityMs: 0, latestVisibleProgressMs: 0,
                foldHint: nil, displaySegments: [], hasVisibleBody: true,
                forkUpToSeq: nil, footerReplyText: nil, effectiveWorkDurationMs: nil, trailingActivityStartedAtMs: nil
            )
        }
        _ = storeA.applyDelta(
            FfiAgentStageDelta(
                revision: 1,
                hostId: "h1",
                agent: nil,
                replaceFromTurnIndex: 0,
                changedTurns: turns55,
                totalTurnCount: 100,
                pendingPermissions: [],
                pendingQuestions: [],
                sessionTurnDiffs: [],
                insights: emptyInsights,
                latestSeq: 55,
                reset: true,
                auxRevision: 1,
                auxUnchanged: false,
                windowStartTurnIndex: 45,
                hasOlderTurns: true,
                oldestLoadedSeq: 1,
                hasOlderHistory: true,
                activeTurnKey: nil,
                pendingPlanApproval: nil
            ),
            isFullRead: true
        )
        XCTAssertEqual(storeA.turns.count, 55)
        XCTAssertEqual(
            storeA.resolvedTurnLimit(),
            55,
            "resolvedTurnLimit must equal exact turns.count (55), never turns.count + 24 which breaks Rust incremental delta windowing"
        )

        // Ensure pool trimForMemoryPressure retains pinned scopeB and evicts unpinned stores.
        _ = pool.store(for: scopeB)
        pool.pin(scopeB, owner: "main")
        pool.trimForMemoryPressure()
        XCTAssertNotNil(pool.existingStore(for: scopeB))
        XCTAssertNil(pool.existingStore(for: scopeA))

        // 2. B9 fix: Selecting a promoted (pinned/needsAttention) conversation must NOT expand its collapsed parent project.
        let store = OrbitMacAppStore()
        let promotedAgent = FfiAgentCard(
            agentId: "ag-promoted",
            workspaceId: "ws1",
            cwd: "/Users/jess/Code/orbit",
            title: "Pinned Thread",
            provider: .claudeCode,
            providerLabel: "Claude Code",
            model: nil,
            effort: nil,
            fastMode: false,
            mode: .default,
            statusLabel: "Idle",
            isRunning: false,
            hasBackgroundTasks: false,
            hasArmedTimers: false,
            hasRunningSubagents: false,
            hasPendingAsyncWork: false,
            isAwaitingPermission: true,
            parentAgentId: nil,
            parentHostId: nil,
            archivedAtRfc3339: nil,
            handle: nil,
            clusterSuggestion: nil,
            worktreeBranch: nil,
            taskSummary: nil,
            forkedFromAgentId: nil,
            forkedAtSeq: nil,
            acpAgentId: nil,
            attentionLabel: "Approval",
            latestSeq: 5,
            createdAtRfc3339: "2026-12-19T00:00:00Z",
            lastHumanPromptAtRfc3339: "2026-12-19T00:00:00Z",
            updatedAtRfc3339: "2026-12-19T00:00:00Z",
            isPinned: true,
            seenSeq: 5,
            isUnread: false,
            queuedPrompts: [],
            labels: [:],
            isPersonalRouter: false,
            isForegroundRunning: false
        )
        let promotedConv = FfiSidebarConversation(
            hostId: "h1",
            agent: promotedAgent,
            isWorktree: false,
            isPinned: true,
            isUnread: false,
            seenSeq: 5
        )
        let project = FfiSidebarProjectGroup(
            id: "h1::/Users/jess/Code/orbit",
            hostId: "h1",
            name: "orbit",
            primaryCwd: "/Users/jess/Code/orbit",
            directories: ["/Users/jess/Code/orbit"],
            gitBranch: "main",
            isGitRepo: true,
            nestedGitRepos: [],
            pinnedProjectId: nil,
            isHomeWorkspace: false,
            sortWeightMs: 100,
            sortOrderKey: "a",
            conversations: [promotedConv],
            workspaces: [],
            unclassifiedConversations: [promotedConv]
        )
        store.fleet.applySidebar(
            FfiFleetSidebar(
                revision: 1,
                projects: [project],
                launchpadProjects: [],
                needsAttention: [promotedConv],
                pinnedConversations: [],
                sort: .recent,
                filter: .all
            )
        )
        store.collapsedProjectIds = [project.id]
        store.selectSession(hostId: "h1", agentId: "ag-promoted")
        XCTAssertTrue(
            store.collapsedProjectIds.contains(project.id),
            "Selecting a conversation already promoted into Needs Attention / Pinned must NOT force-expand its collapsed parent project"
        )
    }

    @MainActor
    func testBatch2Stage120HzCachesBinarySearchAndOverviewVisibilityGate() {
        // 1. NSColor.orbitHex cache returns identical cached object and differentiates alpha.
        let c1 = NSColor.orbitHex("#6FA8FF")
        let c2 = NSColor.orbitHex("#6FA8FF")
        let c3 = NSColor.orbitHex("#6FA8FF", alpha: 0.5)
        XCTAssertTrue(c1 === c2, "orbitHex must return cached NSColor instance on repeated lookups")
        XCTAssertFalse(c1 === c3, "orbitHex with distinct alpha must not collide")

        // 2. Zero-alloc lineCountExceeds accuracy across edge cases.
        XCTAssertFalse(OrbitMacStageLogic.lineCountExceeds("", threshold: 1))
        XCTAssertFalse(OrbitMacStageLogic.lineCountExceeds("a\nb\nc", threshold: 3))
        XCTAssertTrue(OrbitMacStageLogic.lineCountExceeds("a\nb\nc\nd", threshold: 3))
        XCTAssertTrue(OrbitMacStageLogic.lineCountExceeds("a\r\nb\r\nc\r\nd", threshold: 3))
        XCTAssertTrue(OrbitMacStageLogic.lineCountExceeds("a\n\n\n", threshold: 3))

        // 3. O(log N) binary-search resolveActiveVisibleTurnKey across 200 turns.
        var orderedKeys: [String] = []
        var frames: [String: CGRect] = [:]
        for i in 0..<200 {
            let key = "turn-\(i)"
            orderedKeys.append(key)
            frames[key] = CGRect(x: 0, y: CGFloat(i * 100), width: 700, height: 80)
        }
        XCTAssertEqual(
            OrbitMacStageLogic.resolveActiveVisibleTurnKey(framesByKey: frames, orderedTurnKeys: orderedKeys, viewportAnchorY: 0),
            "turn-0"
        )
        XCTAssertEqual(
            OrbitMacStageLogic.resolveActiveVisibleTurnKey(framesByKey: frames, orderedTurnKeys: orderedKeys, viewportAnchorY: 12_340),
            "turn-123"
        )
        XCTAssertEqual(
            OrbitMacStageLogic.resolveActiveVisibleTurnKey(framesByKey: frames, orderedTurnKeys: orderedKeys, viewportAnchorY: 25_000),
            "turn-199"
        )

        // 4. OrbitStageMarkdownCache hits without re-invoking builder and invalidates on clearAll().
        OrbitStageMarkdownCache.clearAll()
        var plainBuilds = 0
        let firstPlain = OrbitStageMarkdownCache.cachedPlain(text: "hello world", fontSize: 14, highlightQuery: "") {
            plainBuilds += 1
            return AttributedString("hello world")
        }
        let secondPlain = OrbitStageMarkdownCache.cachedPlain(text: "hello world", fontSize: 14, highlightQuery: "") {
            plainBuilds += 1
            return AttributedString("hello world")
        }
        XCTAssertEqual(plainBuilds, 1)
        XCTAssertEqual(firstPlain, secondPlain)
        OrbitStageMarkdownCache.clearAll()
        _ = OrbitStageMarkdownCache.cachedPlain(text: "hello world", fontSize: 14, highlightQuery: "") {
            plainBuilds += 1
            return AttributedString("hello world")
        }
        XCTAssertEqual(plainBuilds, 2, "clearAll() must evict cached markdown entries")

        var codeBuilds = 0
        _ = OrbitStageMarkdownCache.cachedCode(contentHash: "h1", rawCode: "let x = 1", lineCount: 1, codeFontSize: 12.5, isDark: true, highlightQuery: "") {
            codeBuilds += 1
            return AttributedString("let x = 1")
        }
        _ = OrbitStageMarkdownCache.cachedCode(contentHash: "h1", rawCode: "let x = 1", lineCount: 1, codeFontSize: 12.5, isDark: true, highlightQuery: "") {
            codeBuilds += 1
            return AttributedString("let x = 1")
        }
        XCTAssertEqual(codeBuilds, 1)

        // 5. OrbitStageDocumentView CTFrame cache works across repeated hit-tests and clearCaches().
        let docView = OrbitStageDocumentView(frame: NSRect(x: 0, y: 0, width: 760, height: 400))
        let attr = OrbitStageRichTextBuilder.attributedParagraph(
            text: "Hello cached CoreText frame world",
            font: .systemFont(ofSize: 14),
            color: .labelColor,
            lineSpacing: 4
        )
        let entry = OrbitStageRenderEntry(
            blockKey: "b-1",
            turnKey: "t-1",
            kind: .assistantProse,
            attributedText: attr,
            plainText: "Hello cached CoreText frame world",
            markdownText: "Hello cached CoreText frame world"
        )
        docView.applyEntries([entry])
        let slot = docView.slots[0]
        let rects1 = docView.viewRects(forLocalRange: NSRange(location: 0, length: 5), in: slot)
        let rects2 = docView.viewRects(forLocalRange: NSRange(location: 0, length: 5), in: slot)
        XCTAssertEqual(rects1, rects2)
        XCTAssertFalse(rects1.isEmpty)
        docView.clearCaches()
        let rects3 = docView.viewRects(forLocalRange: NSRange(location: 0, length: 5), in: slot)
        XCTAssertEqual(rects1, rects3)

        // 6. Outline model & Overview host state mutate cleanly in place without rootView replacement.
        let outlineModel = OrbitStageOutlineRailModel()
        XCTAssertTrue(outlineModel.entries.isEmpty)
        outlineModel.activeTurnKey = "turn-1"
        XCTAssertEqual(outlineModel.activeTurnKey, "turn-1")

        let overviewState = OrbitStageOverviewHostState()
        XCTAssertFalse(overviewState.isVisible)
        overviewState.isVisible = true
        overviewState.isDocked = true
        XCTAssertTrue(overviewState.isVisible && overviewState.isDocked)
    }

    @MainActor
    func testBatch3ComposerPreIndexedTopKAutocompleteAndSinglePassModelPresentation() {
        // 1. Pre-indexed workspace file search + Top-K matches exact reference ranking across 2,000+ files.
        var files: [String] = []
        files.reserveCapacity(2_005)
        for i in 0..<2_000 {
            files.append("apps/macos/Sources/Module\(i % 20)/File\(i).swift")
        }
        files.append("apps/macos/Sources/Composer/OrbitMacComposerView.swift")
        files.append("apps/macos/Sources/Composer/composer.swift")
        files.append("docs/composer-guide.md")

        let fileIndex = OrbitComposerCompletionRanker.buildWorkspaceFileIndex(files)
        XCTAssertEqual(fileIndex.entries.count, files.count)
        let agents = OrbitComposerCompletionRanker.buildAgentHandleIndex([
            (handle: "composer-bot", title: "Composer Helper", hostName: "Studio"),
        ])

        let indexedTop = OrbitComposerCompletionRanker.rankIndexed(
            trigger: .at,
            query: "composer",
            slashEntries: [],
            agentEntries: agents,
            fileEntries: fileIndex.entries,
            limit: 8
        )
        let directTop = OrbitComposerCompletionRanker.rank(
            trigger: .at,
            query: "composer",
            slashCommands: [],
            workspaceFiles: files,
            agentHandles: [(handle: "composer-bot", title: "Composer Helper", hostName: "Studio")],
            limit: 8
        )
        XCTAssertEqual(indexedTop, directTop, "Pre-indexed Top-K ranker must match reference ranking 1:1")
        XCTAssertEqual(indexedTop.count, 4)
        XCTAssertEqual(indexedTop.first?.title, "@composer-bot")

        // 2. Isolated OrbitMacComposerAutocompleteState selection wraps cleanly and dismisses.
        let state = OrbitMacComposerAutocompleteState()
        let token = OrbitComposerActiveToken(trigger: .at, query: "composer", replaceRange: NSRange(location: 0, length: 9))
        state.setActiveToken(token)
        state.recomputeItems(
            for: token,
            slashCommands: [],
            slashCommandsVersion: 0,
            workspaceFiles: files,
            workspaceFilesVersion: 1,
            sidebarSnapshotVersion: 1,
            agentHandlesProvider: { [(handle: "composer-bot", title: "Composer Helper", hostName: "Studio")] }
        )
        XCTAssertTrue(state.isVisible)
        XCTAssertEqual(state.items.count, 4)
        XCTAssertEqual(state.clampedSelectedIndex, 0)
        state.moveSelection(delta: -1)
        XCTAssertEqual(state.clampedSelectedIndex, 3)
        state.moveSelection(delta: 1)
        XCTAssertEqual(state.clampedSelectedIndex, 0)
        state.dismissCurrent()
        XCTAssertFalse(state.isVisible)
        state.recomputeItems(
            for: token,
            slashCommands: [],
            slashCommandsVersion: 0,
            workspaceFiles: files,
            workspaceFilesVersion: 1,
            sidebarSnapshotVersion: 1,
            agentHandlesProvider: { [] }
        )
        XCTAssertTrue(state.items.isEmpty, "Dismissed token range must stay suppressed until text changes")

        // 3. Single-pass ComposerModelPresentation resolves label, effort, fast mode, and tooltip cleanly.
        let spec = FfiProviderModelSpec(
            id: "claude-opus-4-6",
            label: "Claude Opus 4.6",
            description: "Flagship",
            isDefault: true,
            defaultEffort: .high,
            thinkingOptions: [
                FfiThinkingOptionSpec(effort: .medium, label: "Medium", description: nil, isDefault: false),
                FfiThinkingOptionSpec(effort: .high, label: "High", description: nil, isDefault: true),
            ],
            supportsFastMode: true
        )
        let catalog = FfiProviderModelCatalog(
            provider: .claudeCode,
            models: [spec],
            configuredDefaultModel: "claude-opus-4-6",
            configuredDefaultEffort: .medium
        )
        let pres = OrbitMacComposerLogic.resolveModelPresentation(
            provider: .claudeCode,
            rawModel: "claude-opus-4-6",
            providerLabel: "Claude Code",
            activeEffort: .medium,
            activeFastMode: true,
            catalog: catalog
        )
        XCTAssertEqual(pres.modelLabel, "Opus 4.6")
        XCTAssertEqual(pres.effort, .medium)
        XCTAssertTrue(pres.isFastActive)
        XCTAssertTrue(pres.tooltip.contains("Opus 4.6"))
    }

    @MainActor
    func testBatch3SidebarFlatVirtualizationSnapshotAndCachedRfc3339() {
        func makeCard(id: String, title: String, updated: String = "2026-12-19T00:00:00Z") -> FfiAgentCard {
            FfiAgentCard(
                agentId: id,
                workspaceId: "ws1",
                cwd: "/Users/jess/Code/orbit",
                title: title,
                provider: .claudeCode,
                providerLabel: "Claude Code",
                model: nil,
                effort: nil,
                fastMode: false,
                mode: .default,
                statusLabel: "Idle",
                isRunning: false,
                hasBackgroundTasks: false,
                hasArmedTimers: false,
                hasRunningSubagents: false,
                hasPendingAsyncWork: false,
                isAwaitingPermission: false,
                parentAgentId: nil,
                parentHostId: nil,
                archivedAtRfc3339: nil,
                handle: nil,
                clusterSuggestion: nil,
                worktreeBranch: nil,
                taskSummary: nil,
                forkedFromAgentId: nil,
                forkedAtSeq: nil,
                acpAgentId: nil,
                attentionLabel: nil,
                latestSeq: 5,
                createdAtRfc3339: updated,
                lastHumanPromptAtRfc3339: updated,
                updatedAtRfc3339: updated,
                isPinned: false,
                seenSeq: 5,
                isUnread: false,
                queuedPrompts: [],
                labels: [:],
                isPersonalRouter: false,
                isForegroundRunning: false
            )
        }

        let convs: [FfiSidebarConversation] = (0..<8).map { i in
            FfiSidebarConversation(
                hostId: "h1",
                agent: makeCard(id: "ag-\(i)", title: "Thread \(i)"),
                isWorktree: false,
                isPinned: i == 0,
                isUnread: i == 2,
                seenSeq: 5
            )
        }
        let project = FfiSidebarProjectGroup(
            id: "h1::/Users/jess/Code/orbit",
            hostId: "h1",
            name: "orbit",
            primaryCwd: "/Users/jess/Code/orbit",
            directories: ["/Users/jess/Code/orbit"],
            gitBranch: "main",
            isGitRepo: true,
            nestedGitRepos: [],
            pinnedProjectId: nil,
            isHomeWorkspace: false,
            sortWeightMs: 100,
            sortOrderKey: "a",
            conversations: convs,
            workspaces: [],
            unclassifiedConversations: convs
        )
        let sidebar = FfiFleetSidebar(
            revision: 7,
            projects: [project],
            launchpadProjects: [],
            needsAttention: [],
            pinnedConversations: [convs[0]],
            sort: .recent,
            filter: .all
        )
        let index = OrbitMacSidebarStructuralIndex(
            sidebar: sidebar,
            hosts: [],
            hostsSignature: OrbitMacSidebarStructuralIndex.hostsFingerprint([])
        )

        let rowsSel1 = index.buildFlatRows(
            selectedHostId: "h1",
            selectedAgentId: "ag-1",
            isConversationMode: true,
            isDraftNewSession: false,
            hasFilterActive: false,
            bootIsReady: true,
            isProjectCollapsed: { _ in false },
            collapsedWorkspaceIds: [],
            expandedMoreProjectIds: []
        )
        let rowsSel3 = index.buildFlatRows(
            selectedHostId: "h1",
            selectedAgentId: "ag-3",
            isConversationMode: true,
            isDraftNewSession: false,
            hasFilterActive: false,
            bootIsReady: true,
            isProjectCollapsed: { _ in false },
            collapsedWorkspaceIds: [],
            expandedMoreProjectIds: []
        )

        // Switching selection from ag-1 to ag-3 must mutate ONLY those 2 flat rows (every other Equatable row stays identical).
        XCTAssertEqual(rowsSel1.count, rowsSel3.count)
        let changedCount = zip(rowsSel1, rowsSel3).filter { $0 != $1 }.count
        XCTAssertEqual(changedCount, 2, "Selection switch must change strictly the old and new conversation rows")

        // Promoted ag-0 must appear once (under Pinned) with canonical ScrollViewProxy threadKey id.
        let ag0Rows = rowsSel1.filter { $0.id == "h1::ag-0" }
        XCTAssertEqual(ag0Rows.count, 1)

        // Cached RFC-3339 parser + epoch relative time formatter accuracy.
        let epoch = OrbitMacSidebarPresentation.parseRfc3339EpochSec("2026-12-19T00:00:00Z")
        XCTAssertNotNil(epoch)
        if let epoch {
            XCTAssertEqual(OrbitMacSidebarPresentation.formatCompactRelativeTime(epochSec: epoch, nowEpochSec: epoch + 10), "now")
            XCTAssertEqual(OrbitMacSidebarPresentation.formatCompactRelativeTime(epochSec: epoch, nowEpochSec: epoch + 300), "5m")
            XCTAssertEqual(OrbitMacSidebarPresentation.formatCompactRelativeTime(epochSec: epoch, nowEpochSec: epoch + 7_200), "2h")
        }
    }

    @MainActor
    func testBatch4HiddenWindowsUnmountInspectorVisibilityGateAndCachedAssets() throws {
        let store = OrbitMacAppStore()
        let prefs = OrbitMacWindowPreferences()

        // 1. Settings sheet mounts SwiftUI lazily on present and unmounts when dismissed.
        let settingsController = OrbitMacSettingsWindowController(
            store: store,
            preferences: prefs,
            hotkeyController: OrbitMacGlobalHotkeyController(),
            onHotkeyPresetChanged: { _ in },
            onMenuBarVisibilityChanged: { _ in }
        )
        XCTAssertNil(settingsController.window?.contentViewController, "Settings sheet must not mount SwiftUI while hidden")

        let hostWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        hostWindow.isReleasedWhenClosed = false
        hostWindow.orderBack(nil)
        defer { hostWindow.orderOut(nil) }

        settingsController.presentAsSheet(in: hostWindow)
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        XCTAssertNotNil(settingsController.window?.contentViewController, "Settings sheet must mount SwiftUI when presented")

        settingsController.dismissSheet()
        let dismissDeadline = Date().addingTimeInterval(2.0)
        while settingsController.window?.contentViewController != nil && Date() < dismissDeadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertNil(settingsController.window?.contentViewController, "Settings sheet must release SwiftUI content after dismissal")

        // 2. Command Palette lazily mounts on presentCentered and tears down on orderOut.
        let palettePanel = OrbitMacCommandPalettePanel(store: store, preferences: prefs, onAction: { _ in })
        XCTAssertEqual(palettePanel.mountedContentHostCountForTest, 0, "Hidden Command Palette must not host SwiftUI views")
        palettePanel.presentCentered()
        XCTAssertEqual(palettePanel.mountedContentHostCountForTest, 1)
        palettePanel.orderOut(nil)
        XCTAssertEqual(palettePanel.mountedContentHostCountForTest, 0, "Dismissed Command Palette must tear down SwiftUI host")

        // 3. Media Preview releases contentViewController on windowWillClose.
        let mediaController = OrbitMacMediaPreviewWindowController(preferences: prefs, onSaveItem: { _, _ in })
        let mediaItem = OrbitMacMediaPreviewItem(
            sourcePathOrUrl: "file:///tmp/nonexistent-test.png",
            resolvedURL: URL(fileURLWithPath: "/tmp/nonexistent-test.png"),
            displayTitle: "test.png",
            modality: .unknown,
            mimeType: "application/octet-stream",
            hostId: nil,
            cwd: nil
        )
        mediaController.present(item: mediaItem)
        XCTAssertNotNil(mediaController.window?.contentViewController)
        mediaController.close()
        XCTAssertNil(mediaController.window?.contentViewController, "Media Preview must drop contentViewController on close to free decoded assets")

        // 4. Inspector visibility host state defaults to hidden.
        let inspectorHostState = OrbitMacInspectorHostState()
        XCTAssertFalse(inspectorHostState.isVisible)

        // 5. OrbitProviderIcon.nsImage returns identical cached NSImage instance.
        let iconA = OrbitProviderIcon.nsImage(for: .claudeCode, size: 16, displayScale: 2.0, isDark: true)
        let iconB = OrbitProviderIcon.nsImage(for: .claudeCode, size: 16, displayScale: 2.0, isDark: true)
        XCTAssertTrue(iconA === iconB, "OrbitProviderIcon.nsImage must return cached NSImage instance")

        // 6. OrbitAvatarRasterizer pre-clips corners to transparent (alpha == 0 at pixel 0,0).
        let asset = try XCTUnwrap(OrbitSubagentAvatarRoster.all.first)
        let cgImage = try XCTUnwrap(OrbitAvatarRasterizer.shared.cgImage(for: asset, size: 32, displayScale: 2.0, isDark: true))
        let dataProvider = try XCTUnwrap(cgImage.dataProvider)
        let pixelData = try XCTUnwrap(dataProvider.data as Data?)
        XCTAssertGreaterThanOrEqual(pixelData.count, 4)
        XCTAssertEqual(pixelData[3], 0, "Pre-clipped circular avatar CGImage must have transparent corner at (0,0)")
    }

    @MainActor
    func testBatch3ReviewFixesEffortSsotSidebarVersionAndMultiHostDedup() {
        // 1. Effort SSOT precedence: `catalog.configuredDefaultEffort` beats fallback `option.isDefault`.
        let fallbackPres = OrbitMacComposerLogic.resolveModelPresentation(
            provider: .claudeCode,
            rawModel: "custom-model",
            providerLabel: "Claude Code",
            activeEffort: nil,
            activeFastMode: false,
            catalog: FfiProviderModelCatalog(
                provider: .claudeCode,
                models: [],
                configuredDefaultModel: nil,
                configuredDefaultEffort: .low
            )
        )
        XCTAssertEqual(
            fallbackPres.effort,
            .low,
            "Catalog configuredDefaultEffort (.low) must take precedence over fallback option.isDefault (.medium)"
        )

        // 2. OrbitFleetStore.sidebarSnapshotVersion bumps even when `FfiFleetSidebar.revision` is unchanged (e.g. search).
        let fleet = OrbitFleetStore()
        let sidebarA = FfiFleetSidebar(
            revision: 42,
            projects: [],
            launchpadProjects: [],
            needsAttention: [],
            pinnedConversations: [],
            sort: .recent,
            filter: .all
        )
        fleet.applySidebar(sidebarA)
        let v1 = fleet.sidebarSnapshotVersion
        let sidebarB = FfiFleetSidebar(
            revision: 42,
            projects: [],
            launchpadProjects: [],
            needsAttention: [],
            pinnedConversations: [],
            sort: .alphabetical,
            filter: .activeUnread
        )
        fleet.applySidebar(sidebarB)
        XCTAssertGreaterThan(
            fleet.sidebarSnapshotVersion,
            v1,
            "Same-revision sidebar snapshot mutation must bump sidebarSnapshotVersion"
        )

        // 3. Multi-host duplicate workspaceId & duplicate conversation rows never emit duplicate LazyVStack IDs,
        // and collapsed curated workspaces force-expand under `.activeUnread` filter.
        func makeAgent(_ id: String) -> FfiAgentCard {
            FfiAgentCard(
                agentId: id,
                workspaceId: "shared-ws",
                cwd: "/repo",
                title: "Agent \(id)",
                provider: .claudeCode,
                providerLabel: "Claude Code",
                model: nil,
                effort: nil,
                fastMode: false,
                mode: .default,
                statusLabel: "Idle",
                isRunning: false,
                hasBackgroundTasks: false,
                hasArmedTimers: false,
                hasRunningSubagents: false,
                hasPendingAsyncWork: false,
                isAwaitingPermission: false,
                parentAgentId: nil,
                parentHostId: nil,
                archivedAtRfc3339: nil,
                handle: nil,
                clusterSuggestion: nil,
                worktreeBranch: nil,
                taskSummary: nil,
                forkedFromAgentId: nil,
                forkedAtSeq: nil,
                acpAgentId: nil,
                attentionLabel: nil,
                latestSeq: 1,
                createdAtRfc3339: "2026-12-19T00:00:00Z",
                lastHumanPromptAtRfc3339: "2026-12-19T00:00:00Z",
                updatedAtRfc3339: "2026-12-19T00:00:00Z",
                isPinned: false,
                seenSeq: 1,
                isUnread: true,
                queuedPrompts: [],
                labels: [:],
                isPersonalRouter: false,
                isForegroundRunning: false
            )
        }
        let conv1 = FfiSidebarConversation(hostId: "h1", agent: makeAgent("a1"), isWorktree: false, isPinned: false, isUnread: true, seenSeq: 1)
        let conv2 = FfiSidebarConversation(hostId: "h2", agent: makeAgent("a2"), isWorktree: false, isPinned: false, isUnread: true, seenSeq: 1)
        let ws1 = FfiSidebarWorkspaceGroup(
            workspaceId: "shared-ws",
            title: "Mission",
            missionGoal: "",
            cwd: "/repo",
            gitBranch: "main",
            isWorktree: false,
            boardRevision: 1,
            hasConflict: false,
            peerCount: 1,
            runningCount: 0,
            unreadCount: 1,
            isMultiAgent: false,
            isCurated: true,
            conversations: [conv1],
            scopeKey: "ws:h1::shared-ws",
            isCollapsed: true
        )
        let ws2 = FfiSidebarWorkspaceGroup(
            workspaceId: "shared-ws",
            title: "Mission",
            missionGoal: "",
            cwd: "/repo",
            gitBranch: "main",
            isWorktree: false,
            boardRevision: 1,
            hasConflict: false,
            peerCount: 1,
            runningCount: 0,
            unreadCount: 1,
            isMultiAgent: false,
            isCurated: true,
            conversations: [conv2],
            scopeKey: "ws:h2::shared-ws",
            isCollapsed: true
        )
        let proj1 = FfiSidebarProjectGroup(
            id: "h1::/repo", hostId: "h1", name: "repo", primaryCwd: "/repo", directories: ["/repo"],
            gitBranch: "main", isGitRepo: true, nestedGitRepos: [], pinnedProjectId: nil,
            isHomeWorkspace: false, sortWeightMs: 10, sortOrderKey: "a",
            conversations: [conv1], workspaces: [ws1], unclassifiedConversations: [conv1]
        )
        let proj2 = FfiSidebarProjectGroup(
            id: "h2::/repo", hostId: "h2", name: "repo", primaryCwd: "/repo", directories: ["/repo"],
            gitBranch: "main", isGitRepo: true, nestedGitRepos: [], pinnedProjectId: nil,
            isHomeWorkspace: false, sortWeightMs: 9, sortOrderKey: "b",
            conversations: [conv2], workspaces: [ws2], unclassifiedConversations: []
        )
        let multiSidebar = FfiFleetSidebar(
            revision: 9, projects: [proj1, proj2], launchpadProjects: [],
            needsAttention: [], pinnedConversations: [], sort: .recent, filter: .activeUnread
        )
        let idx = OrbitMacSidebarStructuralIndex(sidebar: multiSidebar, hosts: [])
        let flat = idx.buildFlatRows(
            selectedHostId: nil, selectedAgentId: nil, isConversationMode: true,
            isDraftNewSession: false, hasFilterActive: true, bootIsReady: true,
            isProjectCollapsed: { _ in false }, collapsedWorkspaceIds: ["shared-ws"], expandedMoreProjectIds: []
        )
        let ids = flat.map(\OrbitSidebarFlatRow.id)
        XCTAssertEqual(ids.count, Set(ids).count, "Flat sidebar rows must never contain duplicate LazyVStack IDs")
        XCTAssertTrue(ids.contains("h1::a1"), "Collapsed curated workspace must force-expand under activeUnread filter")
        XCTAssertTrue(ids.contains("h2::a2"), "Second host's identically named workspaceId must stay unique and expanded")

        // 4. Non-finite relative time inputs return empty string instead of trapping.
        XCTAssertEqual(OrbitMacSidebarPresentation.formatCompactRelativeTime(epochSec: .nan, nowEpochSec: 100), "")
        XCTAssertEqual(OrbitMacSidebarPresentation.formatCompactRelativeTime(epochSec: 100, nowEpochSec: .infinity), "")

        // 5. Autocomplete index deduplicates duplicate file paths & colliding agent host display names.
        let dupFiles = OrbitComposerCompletionRanker.buildWorkspaceFileIndex(["a.swift", "a.swift", "b.swift"])
        XCTAssertEqual(dupFiles.entries.count, 2)
        let dupAgents = OrbitComposerCompletionRanker.buildAgentHandleIndex([
            (handle: "bot", title: "Bot 1", hostName: "Studio"),
            (handle: "bot", title: "Bot 2", hostName: "Studio"),
        ])
        XCTAssertEqual(Set(dupAgents.map(\.item.id)).count, 2)

        // 6. Trigger-aware dismissed token: dismissing `@` at {0,1} does not suppress `/` at {0,1}.
        let acState = OrbitMacComposerAutocompleteState()
        let atTok = OrbitComposerActiveToken(trigger: .at, query: "", replaceRange: NSRange(location: 0, length: 1))
        acState.setActiveToken(atTok)
        acState.dismissCurrent()
        let slashTok = OrbitComposerActiveToken(trigger: .slash, query: "", replaceRange: NSRange(location: 0, length: 1))
        acState.setActiveToken(slashTok)
        acState.recomputeItems(
            for: slashTok,
            slashCommands: [],
            slashCommandsVersion: 0,
            workspaceFiles: [],
            workspaceFilesVersion: 0,
            sidebarSnapshotVersion: 0,
            agentHandlesProvider: { [] }
        )
        XCTAssertFalse(acState.items.isEmpty, "Dismissed @ token at {0,1} must not block / token at {0,1}")
    }

    @MainActor
    func testBatch5WorkbenchCodeEditorWebPolicyFilesFilterAndTerminalRegistry() {
        // 1. Zero-allocation UTF-16 lineAndColumn across empty, multi-line, CRLF, and emoji surrogate pairs.
        XCTAssertEqual(OrbitCodeEditorLogic.lineAndColumn(in: "" as NSString, utf16Offset: 0).line, 1)
        XCTAssertEqual(OrbitCodeEditorLogic.lineAndColumn(in: "" as NSString, utf16Offset: 0).column, 1)

        let multi = "abc\ndef\r\n🚀x" as NSString
        let afterFirstNewline = OrbitCodeEditorLogic.lineAndColumn(in: multi, utf16Offset: 4)
        XCTAssertEqual(afterFirstNewline.line, 2)
        XCTAssertEqual(afterFirstNewline.column, 1)
        let afterEmoji = OrbitCodeEditorLogic.lineAndColumn(in: multi, utf16Offset: multi.length - 1)
        XCTAssertEqual(afterEmoji.line, 3)
        XCTAssertEqual(afterEmoji.column, 3) // 🚀 is 2 UTF-16 code units

        // 2. Zero-copy UTF-8 inline HTML detector (including UTF-8 BOM).
        XCTAssertTrue(OrbitSandboxedWebPolicy.looksLikeInlineHtml("  \n\t <!DOCTYPE html><html></html>"))
        XCTAssertTrue(OrbitSandboxedWebPolicy.looksLikeInlineHtml("\u{FEFF}  <HTML><body>hi</body></html>"))
        XCTAssertFalse(OrbitSandboxedWebPolicy.looksLikeInlineHtml("{\"hello\": \"<html>\"}"))
        XCTAssertFalse(OrbitSandboxedWebPolicy.looksLikeInlineHtml("   \n\t  "))

        // 2b. Stateful terminal decoder preserves split multi-byte UTF-8 (CJK/emoji) and split CSI/OSC escapes.
        var streamDecoder = OrbitTerminalStreamDecoder()
        let cjkBytes = Array("你好🚀".utf8)
        let part1 = streamDecoder.decodeAndStrip(Data(cjkBytes[0..<2])) // incomplete 3-byte '你'
        let part2 = streamDecoder.decodeAndStrip(Data(cjkBytes[2..<8])) // finishes '你', '好', + partial 4-byte 🚀
        let part3 = streamDecoder.decodeAndStrip(Data(cjkBytes[8...]))  // finishes 🚀
        XCTAssertEqual(part1 + part2 + part3, "你好🚀", "Split UTF-8 bytes across PTY chunks must never corrupt into U+FFFD")

        let ansi1 = streamDecoder.decodeAndStrip(Data("\u{001B}[38;5;".utf8))
        let ansi2 = streamDecoder.decodeAndStrip(Data("208mHello\u{001B}]0;win".utf8))
        let ansi3 = streamDecoder.decodeAndStrip(Data("title\u{001B}\\World".utf8))
        XCTAssertEqual(ansi1 + ansi2 + ansi3, "HelloWorld", "Split CSI and OSC escape sequences across chunks must not leak garbage")

        // 3. Early-exit Files Explorer filter caps at limit and deduplicates.
        let tenThousand = (0..<1_000).map { "src/Module/File\($0).swift" } + ["src/Module/File0.swift"]
        let capped = OrbitMacFilesExplorerLogic.filterFiles(tenThousand, query: "file", limit: 250)
        XCTAssertEqual(capped.count, 250)
        XCTAssertEqual(Set(capped).count, 250)
        XCTAssertEqual(OrbitMacFilesExplorerLogic.filterFiles(tenThousand, query: "File999", limit: 250), ["src/Module/File999.swift"])

        // 4. Terminal incremental NSTextStorage append + resync clear + UTF-16 boundary-safe trim.
        let hostView = OrbitTerminalHostNSView(
            hostId: "test-host",
            terminalId: "term-test",
            slotFallback: nil,
            desktop: nil,
            isDark: true,
            fontSize: 12
        )
        hostView.appendCleanedTextToStorage("line1\n", isResync: false)
        hostView.appendCleanedTextToStorage("line2\n", isResync: false)
        XCTAssertEqual(hostView.displayedText, "line1\nline2\n")
        hostView.appendCleanedTextToStorage("fresh\n", isResync: true)
        XCTAssertEqual(hostView.displayedText, "fresh\n")
        hostView.teardown()

        // 5. Terminal surface registry enforces LRU eviction cap (`maxCachedSurfaces`).
        let registry = OrbitTerminalSurfaceRegistry.shared
        registry.closeAll()
        defer { registry.closeAll() }
        let totalToCreate = OrbitTerminalSurfaceRegistry.maxCachedSurfaces + 4
        for i in 0..<totalToCreate {
            _ = registry.surface(
                hostId: "test-host",
                terminalId: "term-\(i)",
                slotFallback: nil,
                desktop: nil,
                isDark: true,
                fontSize: 12
            )
        }
        XCTAssertEqual(registry.activeSurfaceCount, OrbitTerminalSurfaceRegistry.maxCachedSurfaces)
    }

    @MainActor
    func testSidebarUsesNativeAppKitSourceListRowHeightsAcrossSystemSizes() {
        // 1. Live singleton matches AppKit's real NSOutlineView(.sourceList, .default) height on this macOS.
        let probe = NSOutlineView(frame: NSRect(x: 0, y: 0, width: 260, height: 400))
        probe.style = .sourceList
        probe.rowSizeStyle = .default
        let liveSizing = OrbitMacNativeSidebarMetrics.shared.sizing
        XCTAssertEqual(
            liveSizing.rowHeight,
            probe.rowHeight.rounded(),
            "Sidebar row height must track AppKit NSOutlineView(.sourceList) rather than hardcoded Tauri px"
        )

        // 2. macOS 26+ Liquid Glass Small / Medium / Large canonical metrics.
        let small26 = OrbitMacNativeSidebarSizing.resolve(rowSizeStyle: .small, systemRowHeight: 24, isLiquidGlassMacOS: true)
        XCTAssertEqual(small26.rowHeight, 24)
        XCTAssertEqual(small26.titleFontSize, 12)
        XCTAssertEqual(small26.rowCornerRadius, 8)

        let med26 = OrbitMacNativeSidebarSizing.resolve(rowSizeStyle: .medium, systemRowHeight: 32, isLiquidGlassMacOS: true)
        XCTAssertEqual(med26.rowHeight, 32)
        XCTAssertEqual(med26.titleFontSize, NSFont.systemFontSize)
        XCTAssertEqual(med26.rowCornerRadius, 10)
        XCTAssertEqual(med26.secondaryRowHeight, 28)

        let large26 = OrbitMacNativeSidebarSizing.resolve(rowSizeStyle: .large, systemRowHeight: 40, isLiquidGlassMacOS: true)
        XCTAssertEqual(large26.rowHeight, 40)
        XCTAssertEqual(large26.titleFontSize, 14)

        // 3. macOS 14–15 Sonoma/Sequoia fallback & NaN safety.
        let med15 = OrbitMacNativeSidebarSizing.resolve(rowSizeStyle: .medium, systemRowHeight: .nan, isLiquidGlassMacOS: false)
        XCTAssertEqual(med15.rowHeight, 28)
        XCTAssertEqual(med15.rowCornerRadius, 8)
    }

    @MainActor
    func testLeadingEdgeOutlineRailPartitionOpticalWavePassThroughHitTestAndPlacement() throws {
        // 1. Canonical 17-tick partition & O(1) earlier lookup.
        func makeEntries(_ count: Int) -> [OrbitStageOutlineEntry] {
            (1...count).map { i in
                OrbitStageOutlineEntry(
                    index: i,
                    turnKey: "turn-\(i)",
                    firstBlockKey: "turn-\(i)",
                    title: "Prompt number \(i) with descriptive context",
                    hasDiff: i % 5 == 0,
                    hasError: i % 9 == 0
                )
            }
        }

        let seventeen = OrbitStageOutlinePartition.partition(makeEntries(17))
        XCTAssertFalse(seventeen.hasEarlier)
        XCTAssertTrue(seventeen.earlier.isEmpty)
        XCTAssertEqual(seventeen.recent.count, 17)
        XCTAssertEqual(seventeen.firstRecentNumber, 1)

        let twentyFive = OrbitStageOutlinePartition.partition(makeEntries(25))
        XCTAssertTrue(twentyFive.hasEarlier)
        XCTAssertEqual(twentyFive.earlier.count, 8)
        XCTAssertEqual(twentyFive.recent.count, 17)
        XCTAssertEqual(twentyFive.firstRecentNumber, 9)
        XCTAssertEqual(twentyFive.earlier.first?.turnKey, "turn-1")
        XCTAssertEqual(twentyFive.earlier.last?.turnKey, "turn-8")
        XCTAssertEqual(twentyFive.recent.first?.turnKey, "turn-9")
        XCTAssertEqual(twentyFive.recent.last?.turnKey, "turn-25")
        XCTAssertTrue(twentyFive.isActiveInEarlier("turn-4"))
        XCTAssertFalse(twentyFive.isActiveInEarlier("turn-9"))
        XCTAssertFalse(twentyFive.isActiveInEarlier(nil))

        // 2. Rail model precomputes partition on assignment and auto-closes popover when folding disappears.
        let model = OrbitStageOutlineRailModel(entries: makeEntries(25), activeTurnKey: "turn-20", isVisible: true)
        XCTAssertEqual(model.partition.earlier.count, 8)
        model.isEarlierPopoverOpen = true
        model.entries = makeEntries(10)
        XCTAssertFalse(model.partition.hasEarlier)
        XCTAssertFalse(model.isEarlierPopoverOpen, "Shrinking <= 17 turns must close Earlier popover cleanly")
        model.entries = makeEntries(25)
        model.isEarlierPopoverOpen = true
        model.isVisible = false
        XCTAssertFalse(model.isEarlierPopoverOpen, "Hiding the rail must reset transient popover state")

        // 3. Optical neighbor cascade tick metrics (restrained monochrome widths & heights).
        let hovered = OrbitStageOutlineLayout.tickMetrics(index: 5, hoveredIndex: 5, isActive: false, isJumping: false)
        let near = OrbitStageOutlineLayout.tickMetrics(index: 6, hoveredIndex: 5, isActive: false, isJumping: false)
        let far = OrbitStageOutlineLayout.tickMetrics(index: 7, hoveredIndex: 5, isActive: false, isJumping: false)
        let resting = OrbitStageOutlineLayout.tickMetrics(index: 12, hoveredIndex: 5, isActive: false, isJumping: false)
        let active = OrbitStageOutlineLayout.tickMetrics(index: 12, hoveredIndex: nil, isActive: true, isJumping: false)
        let jumping = OrbitStageOutlineLayout.tickMetrics(index: 12, hoveredIndex: nil, isActive: false, isJumping: true)
        XCTAssertEqual(hovered, .init(width: 16, height: 3.0, emphasis: .hovered))
        XCTAssertEqual(near, .init(width: 11, height: 2.25, emphasis: .neighborNear))
        XCTAssertEqual(far, .init(width: 8.5, height: 2.0, emphasis: .neighborFar))
        XCTAssertEqual(resting, .init(width: 6, height: 2.0, emphasis: .resting))
        XCTAssertEqual(active, .init(width: 12, height: 2.5, emphasis: .active))
        XCTAssertEqual(jumping, .init(width: 13, height: 2.5, emphasis: .jumping))

        // 4. Gliding preview Y progression and Earlier popover bridge continuity.
        let hostSize = CGSize(width: OrbitStageOutlineLayout.hostWidth, height: 520)
        let y0 = OrbitStageOutlineLayout.previewCenterY(inHostSize: hostSize, tickIndex: 0, recentCount: 17, hasEarlier: true)
        let y8 = OrbitStageOutlineLayout.previewCenterY(inHostSize: hostSize, tickIndex: 8, recentCount: 17, hasEarlier: true)
        let y16 = OrbitStageOutlineLayout.previewCenterY(inHostSize: hostSize, tickIndex: 16, recentCount: 17, hasEarlier: true)
        XCTAssertLessThan(y0, y8)
        XCTAssertLessThan(y8, y16)
        let popBridge = OrbitStageOutlineLayout.popoverInteractiveHitRect(inHostSize: hostSize, earlierCount: 8, recentCount: 17)
        XCTAssertLessThanOrEqual(
            popBridge.minX,
            OrbitStageOutlineLayout.railStripHitMaxX,
            "Popover interactive hit area must overlap rail strip so moving across the gap never drops hover"
        )
        XCTAssertGreaterThanOrEqual(
            OrbitStageOutlineLayout.popoverHitBridgeMinX,
            OrbitStageOutlineLayout.railLeadingPadding + OrbitStageOutlineLayout.railHitWidth,
            "Earlier popover hover bridge must start flush at tick trailing edge and never cover clickable ticks"
        )
        // Appending turns past 17 shifts recent indices by 1; O(1) turnKey lookup stays exact without stale slots.
        let twentySix = OrbitStageOutlinePartition.partition(makeEntries(26))
        XCTAssertEqual(twentyFive.recentIndex(of: "turn-12"), 3)
        XCTAssertEqual(twentySix.recentIndex(of: "turn-12"), 2)
        XCTAssertNil(twentySix.recentIndex(of: "turn-9"))
        XCTAssertTrue(twentySix.isActiveInEarlier("turn-9"))

        // 5. Real AppKit OrbitOutlineRailHostingView pass-through hitTest verification in a live NSWindow.
        let liveModel = OrbitStageOutlineRailModel(entries: makeEntries(25), activeTurnKey: "turn-25", isVisible: true)
        let testWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 640),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        defer { testWindow.orderOut(nil) }
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 640))
        testWindow.contentView = container
        let stageUnderneath = NSView(frame: container.bounds)
        container.addSubview(stageUnderneath)

        let host = OrbitOutlineRailHostingView(
            rootView: OrbitStageOutlineRailView(model: liveModel, onJumpToBlock: { _ in })
        )
        host.railModel = liveModel
        host.sizingOptions = []
        host.frame = NSRect(x: 0, y: 108, width: OrbitStageOutlineLayout.hostWidth, height: 480)
        container.addSubview(host)
        container.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))

        let railTopDown = OrbitStageOutlineLayout.railHitRect(
            inHostSize: host.bounds.size,
            recentCount: liveModel.partition.recent.count,
            hasEarlier: liveModel.partition.hasEarlier
        )
        let hostCenterYInContainer = host.frame.minY + host.bounds.height * 0.5

        // Left rail strip intercepts clicks; floating preview region & top/bottom margin pass straight through.
        XCTAssertNotNil(
            host.hitTest(NSPoint(x: 14, y: hostCenterYInContainer)),
            "Left rail tick strip must accept pointer hits"
        )
        XCTAssertNil(
            host.hitTest(NSPoint(x: 120, y: hostCenterYInContainer)),
            "Gliding preview region must pass clicks/selection straight through to conversation stage"
        )
        XCTAssertNil(
            host.hitTest(NSPoint(x: 14, y: host.frame.maxY - 4)),
            "Transparent margin above/below centered ticks must pass hits through"
        )
        XCTAssertTrue(
            OrbitStageOutlineLayout.shouldInterceptHit(
                at: CGPoint(x: 14, y: railTopDown.midY),
                hostSize: host.bounds.size,
                partition: liveModel.partition,
                isEarlierPopoverOpen: false
            )
        )
        XCTAssertTrue(
            container.hitTest(NSPoint(x: 120, y: hostCenterYInContainer)) === stageUnderneath,
            "Stage underneath must receive hits that pass through the outline host"
        )

        // Opening the Earlier popover accepts hits inside the popover rect while still passing outside hits through.
        liveModel.isEarlierPopoverOpen = true
        container.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        let popVisual = OrbitStageOutlineLayout.popoverVisualRect(
            inHostSize: host.bounds.size,
            earlierCount: liveModel.partition.earlier.count,
            recentCount: liveModel.partition.recent.count
        )
        let popCenterYInContainer = host.frame.minY + (host.bounds.height - popVisual.midY)
        XCTAssertNotNil(
            host.hitTest(NSPoint(x: popVisual.midX, y: popCenterYInContainer)),
            "Open Earlier Liquid Glass popover must intercept hits inside its visual frame"
        )
        XCTAssertNil(
            host.hitTest(NSPoint(x: popVisual.midX, y: host.frame.minY + 4)),
            "Region below open Earlier popover must continue passing hits through to conversation stage"
        )
        liveModel.resetTransientState()
        host.teardownEventMonitor()

        // 6. Stage container pins the outline rail strictly to the leading edge (never trailing).
        let store = OrbitMacAppStore()
        let prefs = OrbitMacWindowPreferences()
        let stageVC = OrbitStageContainerViewController(store: store, preferences: prefs)
        stageVC.view.frame = NSRect(x: 0, y: 0, width: 960, height: 720)
        stageVC.view.layoutSubtreeIfNeeded()
        let mountedOutlineHost = try XCTUnwrap(stageVC.outlineRailHostingView)
        XCTAssertEqual(mountedOutlineHost.frame.minX, 0, accuracy: 1.0, "Outline rail must be pinned to Stage leading edge")
        XCTAssertEqual(
            mountedOutlineHost.frame.width,
            OrbitStageOutlineLayout.hostWidth,
            accuracy: 1.0,
            "Outline rail host keeps a stable fixed width for zero-churn Liquid Glass popovers"
        )
        XCTAssertLessThan(mountedOutlineHost.frame.maxX, stageVC.view.bounds.width * 0.5)

        // 7. Outline jump requests pure scroll without altering turn background or layout.
        let scrollController = OrbitMacStageConversationController()
        scrollController.requestScrollToTurn("turn-3", highlight: true)
        XCTAssertEqual(scrollController.highlightedTurnKey, "turn-3")
        scrollController.requestScrollToTurn("turn-8", highlight: false)
        XCTAssertEqual(scrollController.scrollToTurnKey, "turn-8")
        XCTAssertNil(
            scrollController.highlightedTurnKey,
            "Outline anchor jump must scroll cleanly without highlighting or shifting turn layout"
        )
    }

    @MainActor
    func testBatch1And2ShellNotificationSafetyMenuShortcutsAndSidebarParity() throws {
        // 1. P0 Notification Safety: PlanApproval, humanOnly, and high/critical risk MUST use
        //    ORBIT_REVIEW_ONLY_CATEGORY and NEVER expose blind Approve/Deny tokens.
        let planPayload = OrbitMacNotificationPayload(
            trigger: .approval,
            hostId: "h1",
            agentId: "a1",
            title: "Plan ready",
            body: "Review architecture plan",
            permissionRequestId: "req-plan-1",
            isPlanApproval: true,
            humanOnly: false,
            riskLevel: .low,
            allowDecision: "allow_once",
            denyDecision: "deny"
        )
        let (planCategory, planPolicy) = OrbitMacNotificationController.resolveCategoryAndPolicy(for: planPayload)
        XCTAssertEqual(planCategory, OrbitMacNotificationController.reviewOnlyCategoryId)
        XCTAssertEqual(planPolicy, .openToReviewOnly)

        let highRiskPayload = OrbitMacNotificationPayload(
            trigger: .approval,
            hostId: "h1",
            agentId: "a1",
            title: "Shell command",
            body: "rm -rf /tmp/build",
            permissionRequestId: "req-high-1",
            isPlanApproval: false,
            humanOnly: false,
            riskLevel: .critical,
            allowDecision: "allow_once",
            denyDecision: "reject"
        )
        let (highCategory, highPolicy) = OrbitMacNotificationController.resolveCategoryAndPolicy(for: highRiskPayload)
        XCTAssertEqual(highCategory, OrbitMacNotificationController.reviewOnlyCategoryId)
        XCTAssertEqual(highPolicy, .openToReviewOnly)

        let safePayload = OrbitMacNotificationPayload(
            trigger: .approval,
            hostId: "h1",
            agentId: "a1",
            title: "Read file",
            body: "README.md",
            permissionRequestId: "req-safe-1",
            isPlanApproval: false,
            humanOnly: false,
            riskLevel: .low,
            allowDecision: "allow_once",
            denyDecision: "reject_once"
        )
        let (safeCategory, safePolicy) = OrbitMacNotificationController.resolveCategoryAndPolicy(for: safePayload)
        XCTAssertEqual(safeCategory, OrbitMacNotificationController.approvalCategoryId)
        XCTAssertEqual(safePolicy, .inlineApproveDeny(allowDecision: "allow_once", denyDecision: "reject_once"))

        // 2. MenuBar status tooltip (trilingual en / zh-Hans / ja parity) & fail-closed permission evaluator
        let priorLanguage = OrbitLocalizationState.shared.preferredLanguage
        defer { OrbitLocalizationState.shared.setLanguage(priorLanguage) }
        OrbitLocalizationState.shared.setLanguage("en")
        XCTAssertEqual(
            OrbitMacMenuBarController.formatStatusTooltip(runningCount: 2, pendingApprovalCount: 1),
            "Orbit — 2 running · 1 approval"
        )
        OrbitLocalizationState.shared.setLanguage("zh-Hans")
        XCTAssertEqual(
            OrbitMacMenuBarController.formatStatusTooltip(runningCount: 2, pendingApprovalCount: 1),
            "Orbit — 2 运行中 · 1 项审批"
        )
        OrbitLocalizationState.shared.setLanguage("ja")
        XCTAssertTrue(
            OrbitMacMenuBarController.formatStatusTooltip(runningCount: 2, pendingApprovalCount: 1).hasPrefix("Orbit — ")
        )

        // 2b. MenuBar template icon preserves 53x36 (@2x -> 26.5x18pt) aspect ratio instead of squishing into 18x18
        let trayRep = try XCTUnwrap(
            NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: 53,
                pixelsHigh: 36,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            )
        )
        // Simulate 288 DPI PNG metadata (13.25x9pt) matching TrayTemplate@2x.png.
        trayRep.size = NSSize(width: 13.25, height: 9.0)
        let rawTrayImage = NSImage(size: trayRep.size)
        rawTrayImage.addRepresentation(trayRep)
        let resolvedTray = OrbitMacMenuBarController.resolvedTrayTemplateImage(from: rawTrayImage)
        XCTAssertEqual(resolvedTray.size.height, 18.0, accuracy: 0.01)
        XCTAssertEqual(resolvedTray.size.width, 26.5, accuracy: 0.01)
        XCTAssertEqual(trayRep.size.width, 26.5, accuracy: 0.01)
        XCTAssertEqual(trayRep.size.height, 18.0, accuracy: 0.01)
        XCTAssertTrue(resolvedTray.isTemplate)
        if let bundledTray = OrbitMacMenuBarController.loadTrayTemplateImage() {
            XCTAssertEqual(bundledTray.size.height, 18.0, accuracy: 0.01)
            XCTAssertEqual(bundledTray.size.width, 26.5, accuracy: 0.01)
            XCTAssertTrue(bundledTray.isTemplate)
        }

        // 3. MainMenu fixes: Zoom In uses "=" (not "+"), Filter Sidebar uses ⌘⇧F, Help menu exists
        let delegate = OrbitMacAppDelegate()
        let mainMenu = OrbitMacMainMenu.build(delegate: delegate)
        let viewMenu = mainMenu.items.compactMap(\.submenu).first { submenu in
            submenu.items.contains(where: { $0.action == #selector(OrbitMacAppDelegate.zoomInAction(_:)) })
        }
        let zoomInItem = viewMenu?.items.first(where: { $0.action == #selector(OrbitMacAppDelegate.zoomInAction(_:)) })
        XCTAssertEqual(zoomInItem?.keyEquivalent, "=", "Zoom In must use ⌘= (never ⌘+)")
        let filterSidebarItem = mainMenu.items.compactMap(\.submenu).flatMap(\.items).first(where: {
            $0.action == #selector(OrbitMacAppDelegate.toggleSidebarFilterAction(_:))
        })
        XCTAssertEqual(filterSidebarItem?.keyEquivalent.lowercased(), "f")
        XCTAssertTrue(filterSidebarItem?.keyEquivalentModifierMask.contains([.command, .shift]) == true)

        // 4. Sidebar parity: unread suppressed during awaitingPermission, cap = 6, @host/@provider filter,
        //    curated workspace signal priority, unsent draft badge, drag payload round-trip
        XCTAssertEqual(OrbitMacSidebarPresentation.maxVisibleUnclassified, 6)
        let awaitingAgent = FfiAgentCard(
            agentId: "a-perm",
            workspaceId: "ws1",
            cwd: "/Users/jess/Code/orbit",
            title: "Deploy Fix",
            provider: .claudeCode,
            providerLabel: "Claude Code",
            model: "claude-opus-4-6",
            effort: .medium,
            fastMode: false,
            mode: .acceptEdits,
            statusLabel: "Awaiting Approval",
            isRunning: false,
            hasBackgroundTasks: false,
            hasArmedTimers: false,
            hasRunningSubagents: false,
            hasPendingAsyncWork: false,
            isAwaitingPermission: true,
            parentAgentId: nil,
            parentHostId: nil,
            archivedAtRfc3339: nil,
            handle: nil,
            clusterSuggestion: nil,
            worktreeBranch: "feat/deploy",
            taskSummary: nil,
            forkedFromAgentId: nil,
            forkedAtSeq: nil,
            acpAgentId: nil,
            attentionLabel: nil,
            latestSeq: 12,
            createdAtRfc3339: nil,
            lastHumanPromptAtRfc3339: nil,
            updatedAtRfc3339: "2026-12-18T10:00:00Z",
            isPinned: false,
            seenSeq: 0,
            isUnread: true,
            queuedPrompts: [],
            labels: [:],
            isPersonalRouter: false,
            isForegroundRunning: false,
            isBackgroundWaiting: false,
            supportsFastMode: false
        )
        let awaitingConv = FfiSidebarConversation(
            hostId: "h1",
            agent: awaitingAgent,
            isWorktree: false,
            isPinned: false,
            isUnread: true,
            seenSeq: 0
        )
        XCTAssertFalse(
            OrbitMacSidebarPresentation.isEffectiveUnread(
                conversation: awaitingConv,
                selectedHostId: nil,
                selectedAgentId: nil,
                isConversationMode: true,
                isDraftNewSession: false
            ),
            "Unread indicator must defer to awaiting-permission glyph priority"
        )
        XCTAssertTrue(
            OrbitMacSidebarPresentation.hasUnsentDraft(
                hostId: "h1",
                agentId: "a-perm",
                isSelected: false,
                nonEmptyDraftKeys: ["h1::a-perm"]
            )
        )
        let parsedFilter = OrbitMacSidebarPresentation.parseFilterQuery("@host:studio @provider:claude deploy")
        XCTAssertEqual(parsedFilter.hostFilters, ["studio"])
        XCTAssertEqual(parsedFilter.providerFilters, ["claude"])
        XCTAssertEqual(parsedFilter.freeQuery, "deploy")

        let dragPayload = OrbitSidebarDragPayload.conversation(
            threadKey: "h1::a-perm",
            hostId: "h1",
            agentId: "a-perm",
            projectId: "p1",
            sourceWorkspaceId: "ws1",
            scopeKey: "h1::/Users/jess/Code/orbit"
        )
        let dragEncoded = dragPayload.encodeWireString()
        XCTAssertEqual(OrbitSidebarDragPayload.decode(from: dragEncoded), dragPayload)

        // 5. Active agent busy reflects foreground-only status (never stuck busy on background subagents)
        let store = OrbitMacAppStore()
        XCTAssertFalse(store.isActiveAgentBusy)
    }

    @MainActor
    func testBatch3StageParitySanitizerOutlineFailoverAndOverviewLogic() throws {
        // 1. Fail-closed XMLParser SVG sanitizer blocks XSS, DTD, foreignObject, and malformed XML.
        let cleanSvg = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 100 100\"><rect x=\"0\" y=\"0\" width=\"50\" height=\"50\" fill=\"#3b82f6\"/></svg>"
        let sanitizedClean = try XCTUnwrap(OrbitOffscreenWebKitSnapshotter.sanitizeSVG(cleanSvg))
        XCTAssertTrue(sanitizedClean.contains("<svg"))
        XCTAssertTrue(sanitizedClean.contains("<rect"))

        let xssSvg = "<svg viewBox=\"0 0 10 10\" onload=\"alert(1)\"><script>alert(1)</script><foreignObject><body>hi</body></foreignObject><rect x=\"1\" y=\"1\" width=\"5\" height=\"5\" onclick=\"evil()\"/></svg>"
        let sanitizedXss = try XCTUnwrap(OrbitOffscreenWebKitSnapshotter.sanitizeSVG(xssSvg))
        XCTAssertFalse(sanitizedXss.localizedCaseInsensitiveContains("script"))
        XCTAssertFalse(sanitizedXss.localizedCaseInsensitiveContains("foreignObject"))
        XCTAssertFalse(sanitizedXss.localizedCaseInsensitiveContains("onload"))
        XCTAssertFalse(sanitizedXss.localizedCaseInsensitiveContains("onclick"))
        XCTAssertTrue(sanitizedXss.contains("<rect"))

        XCTAssertNil(
            OrbitOffscreenWebKitSnapshotter.sanitizeSVG("<!DOCTYPE svg [<!ENTITY xxe SYSTEM \"file:///etc/passwd\">]><svg>&xxe;</svg>"),
            "DTD/entity declarations must fail closed"
        )
        XCTAssertNil(
            OrbitOffscreenWebKitSnapshotter.sanitizeSVG("<html><body>not svg</body></html>"),
            "Non-SVG root element must fail closed"
        )
        XCTAssertNil(
            OrbitOffscreenWebKitSnapshotter.sanitizeSVG("<svg><rect></svg>"),
            "Malformed XML must fail closed"
        )

        // 2. Outline builder reconciles unloaded full-history prompts with loaded turns.
        let loadedTurn = FfiStageTurn(
            key: "turn-loaded-2",
            turnIndex: 1,
            anchorSeq: 20,
            userPrompt: nil,
            agentMessage: nil,
            isCompactionCommand: false,
            foldedSteps: [],
            workCounts: FfiTurnWorkCounts(
                editedFileCount: 1, createdFileCount: 0, commandCount: 0, readFileCount: 0,
                searchCount: 0, subagentCount: 0, mcpServerCount: 0, otherToolCount: 0,
                thoughtCount: 0, narrationCount: 0, actionSteps: 1, totalSteps: 1,
                failedCount: 0, deniedCount: 0, unrecoveredFailureCount: 0, additions: 5, deletions: 2
            ),
            workSummaryLabel: "1 file", workSummaryLiveLabel: "", workSummaryLiveDetail: nil,
            workSummaryIncludesFailure: false, thoughtDurationMs: nil, workDurationMs: nil,
            turnDurationMs: nil, terminalReply: nil, lastAssistantReply: nil,
            notices: [], compactions: [], liveSegments: [], turnDiffs: [],
            hasError: true, hasUnrecoveredError: true, hasActiveItem: false,
            startedAtMs: 0, completedAtMs: 0, latestActivityMs: 0, latestVisibleProgressMs: 0,
            foldHint: nil, displaySegments: [], hasVisibleBody: true,
            forkUpToSeq: nil, footerReplyText: nil, effectiveWorkDurationMs: nil, trailingActivityStartedAtMs: nil
        )
        let outlineEntries = OrbitStageOutlineBuilder.build(
            turns: [loadedTurn],
            outlinePrompts: [
                SessionOutlinePromptView(seq: 5, preview: "Earlier unloaded prompt"),
                SessionOutlinePromptView(seq: 20, preview: "Second loaded prompt"),
            ]
        )
        XCTAssertEqual(outlineEntries.count, 2)
        XCTAssertFalse(outlineEntries[0].isLoaded)
        XCTAssertEqual(OrbitStageOutlineBuilder.parseUnloadedSeqJumpToken(outlineEntries[0].firstBlockKey), 5)
        XCTAssertTrue(outlineEntries[1].isLoaded)
        XCTAssertTrue(outlineEntries[1].hasError)
        XCTAssertEqual(outlineEntries[1].title, "Second loaded prompt")

        // 3. Stage Failover logic decodes snapshots and round-trips provider wire slugs.
        let snapshotJson = """
        {
          "slots": [
            {
              "slot_id": "slot-1",
              "provider": "claude_code",
              "label": "Work Account",
              "account_email": "dev@orbit.test",
              "is_default": true,
              "auth_state": "authenticated"
            }
          ],
          "active_failovers": []
        }
        """
        let snapshot = try XCTUnwrap(OrbitStageFailoverLogic.decodeSnapshot(fromJson: snapshotJson))
        XCTAssertEqual(snapshot.slots.count, 1)
        XCTAssertEqual(snapshot.slots[0].slotId, "slot-1")
        XCTAssertEqual(OrbitStageFailoverLogic.parseProviderKind(from: "claude_code"), .claudeCode)
        XCTAssertEqual(OrbitStageFailoverLogic.wireProviderSlug(for: .claudeCode), "claude_code")
        XCTAssertEqual(
            OrbitStageFailoverLogic.decodeSwitchTransferTier(fromJson: "{\"transfer_tier\":\"seamless\",\"to_slot_id\":\"slot-2\"}"),
            "seamless"
        )
        let deferredResult = OrbitStageFailoverLogic.decodeSwitchResult(
            fromJson: "{\"transfer_tier\":\"deferred\",\"to_slot_id\":\"slot-2\",\"deferred\":true}"
        )
        XCTAssertEqual(deferredResult?.transferTier, "deferred")
        XCTAssertEqual(deferredResult?.deferred, true)
        let pendingSnapJson = """
        {
          "slots": [],
          "capabilities": [],
          "active_failovers": [
            {
              "agent_id": "ag-1",
              "provider": "codex",
              "current_slot_id": "slot-1",
              "status": "idle",
              "pending_switch_slot_id": "slot-2"
            }
          ]
        }
        """
        let pendingSnap = try XCTUnwrap(OrbitStageFailoverLogic.decodeSnapshot(fromJson: pendingSnapJson))
        XCTAssertEqual(pendingSnap.activeFailovers.first?.pendingSwitchSlotId, "slot-2")

        // Image hyperlink classification & right side panel collapse-when-empty semantics.
        XCTAssertEqual(OrbitMacMediaModality.classify(mediaKind: "", mimeType: "", pathOrUrl: "docs/shot.PNG"), .image)
        XCTAssertEqual(OrbitMacMediaModality.classify(mediaKind: "", mimeType: "", pathOrUrl: "/tmp/render.webp"), .image)
        XCTAssertEqual(OrbitMacMediaModality.classify(mediaKind: "", mimeType: "", pathOrUrl: "Sources/Main.swift"), .unknown)
        var panelModel = OrbitSidePanelScopeModel()
        let testScope = OrbitSessionScopeKey(hostId: "h1", agentId: "ag-1")
        panelModel.openTab(
            OrbitSidePanelTab(id: "review:file", kind: .review, title: "Review", targetId: "src/app.rs"),
            in: testScope,
            nowMs: 1_000,
            source: .user,
            activate: true
        )
        XCTAssertTrue(panelModel.scopes[testScope]?.isOpen == true)
        panelModel.closeTab(id: "review:file", in: testScope, nowMs: 2_000, keepOpenWhenEmpty: false)
        XCTAssertEqual(panelModel.scopes[testScope]?.tabs.isEmpty, true)
        XCTAssertEqual(panelModel.scopes[testScope]?.isOpen, false)

        // 4. Overview indicator priority (approval > running > goal > none) & wakeup timer detection.
        let wakeupTask = FfiSessionBackgroundTask(
            id: "bg-1",
            kind: .wakeup,
            title: "Build watchdog",
            subtitle: "in 2m",
            status: .running,
            startedAtMs: 1_000,
            command: nil,
            outputPreview: nil,
            logPath: nil
        )
        XCTAssertTrue(OrbitMacStageOverviewLogic.isTimerBackgroundTask(wakeupTask))

        let approvalSubagent = OrbitOverviewSubagentItem(
            id: "sub-1",
            hostId: "h1",
            hostName: "Studio",
            childAgentId: "c1",
            title: "Reviewer",
            role: "reviewer",
            provider: .claudeCode,
            model: nil,
            status: .awaitingPermission,
            isManaged: true,
            updatedAtMs: 2_000,
            depth: 12
        )
        XCTAssertEqual(
            approvalSubagent.depth,
            OrbitSubagentTreeLogic.maxLineageDepth,
            "Subagent tree depth must clamp cleanly to maxLineageDepth (8)"
        )
        XCTAssertEqual(
            OrbitMacStageOverviewLogic.resolveIndicatorTone(
                activeGoal: nil,
                armedTimers: [],
                backgroundTasks: [wakeupTask],
                subagents: [approvalSubagent],
                hasForegroundPendingPermission: false
            ),
            .approval
        )
        XCTAssertEqual(
            OrbitMacStageOverviewLogic.resolveIndicatorTone(
                activeGoal: nil,
                armedTimers: [],
                backgroundTasks: [wakeupTask],
                subagents: [],
                hasForegroundPendingPermission: false
            ),
            .running
        )
    }

    @MainActor
    func testBatch4ComposerParityAcpSlashIconsPlanShelfPasteAndFileSchemeGuard() {
        // 1. ACP provider appears in selectableProviders iff enabled + installed ACP agents exist.
        let acpSpec = FfiAcpAgentSpec(
            id: "codex-acp",
            name: "Codex ACP",
            description: "ACP provider",
            command: "codex-acp",
            args: [],
            env: [:],
            installHint: nil,
            homepage: nil,
            version: "1.0.0",
            source: .builtinCatalog,
            enabled: true
        )
        let installedAcp = FfiAcpAgentAvailability(
            spec: acpSpec,
            installed: true,
            resolvedPath: "/usr/local/bin/codex-acp",
            availableModels: []
        )
        let withoutAcp = OrbitMacComposerLogic.selectableProviders(
            from: [],
            currentProvider: .claudeCode,
            acpAgents: []
        )
        XCTAssertFalse(withoutAcp.contains(.acp))
        let withAcp = OrbitMacComposerLogic.selectableProviders(
            from: [],
            currentProvider: .claudeCode,
            acpAgents: [installedAcp]
        )
        XCTAssertTrue(withAcp.contains(.acp))

        // 2. Semantic SF Symbols on ALL slash commands (never bare generic "command" fallback).
        let slashIds = [
            "plan", "review", "compact", "goal", "btw", "fork",
            "supervised", "auto", "edits", "full", "fast", "new",
            "diff", "files", "terminal", "browser", "export", "copy", "settings",
            "orbit", "orbit-handoff", "orbit-committee", "orbit-advisor",
            "cmd:custom", "skill:refactor",
        ]
        for id in slashIds {
            let symbol = OrbitSlashCommandLogic.sfSymbolName(id: id)
            XCTAssertFalse(symbol.isEmpty, "Slash command '\(id)' must have a non-empty SF Symbol")
            XCTAssertNotEqual(symbol, "command", "Slash command '\(id)' must use a semantic SF Symbol, never generic 'command'")
        }

        // 3. Plan/ToDo Shelf parses TodoWrite tool calls cleanly from stage turns.
        let todoJson = """
        {"todos":[
          {"content":"Audit Tauri ledger","status":"completed"},
          {"content":"Verify macOS parity","status":"in_progress","activeForm":"Verifying macOS parity"},
          {"content":"Publish v0.16.0","status":"pending"}
        ]}
        """
        let todoItem = FfiTimelineItem.toolCall(
            seq: 42,
            callId: "call-todo-1",
            status: .completed,
            summaryTitle: "TodoWrite",
            previewBody: nil,
            detail: .generic(toolName: "TodoWrite", argumentsJson: todoJson),
            stepDescriptor: nil,
            diffFiles: [],
            timestampMs: 4_200
        )
        let planTurn = FfiStageTurn(
            key: "turn-plan",
            turnIndex: 0,
            anchorSeq: 40,
            userPrompt: nil,
            agentMessage: nil,
            isCompactionCommand: false,
            foldedSteps: [todoItem],
            workCounts: FfiTurnWorkCounts(
                editedFileCount: 0, createdFileCount: 0, commandCount: 0, readFileCount: 0,
                searchCount: 0, subagentCount: 0, mcpServerCount: 0, otherToolCount: 1,
                thoughtCount: 0, narrationCount: 0, actionSteps: 1, totalSteps: 1,
                failedCount: 0, deniedCount: 0, unrecoveredFailureCount: 0, additions: 0, deletions: 0
            ),
            workSummaryLabel: "", workSummaryLiveLabel: "", workSummaryLiveDetail: nil,
            workSummaryIncludesFailure: false, thoughtDurationMs: nil, workDurationMs: nil,
            turnDurationMs: nil, terminalReply: nil, lastAssistantReply: nil,
            notices: [], compactions: [], liveSegments: [], turnDiffs: [],
            hasError: false, hasUnrecoveredError: false, hasActiveItem: false,
            startedAtMs: 0, completedAtMs: 0, latestActivityMs: 0, latestVisibleProgressMs: 0,
            foldHint: nil, displaySegments: [], hasVisibleBody: true,
            forkUpToSeq: nil, footerReplyText: nil, effectiveWorkDurationMs: nil, trailingActivityStartedAtMs: nil
        )
        let extractedPlan = OrbitComposerPlanShelfLogic.extractPlanShelf(from: [planTurn])
        XCTAssertEqual(extractedPlan.count, 3)
        XCTAssertEqual(extractedPlan[0].title, "Audit Tauri ledger")
        XCTAssertEqual(extractedPlan[0].status, .completed)
        XCTAssertEqual(extractedPlan[1].status, .inProgress)
        XCTAssertEqual(extractedPlan[1].activeForm, "Verifying macOS parity")
        XCTAssertEqual(extractedPlan[2].status, .pending)

        // 4. Composer parity helpers: large-paste collapse, line counting, branch slugify, file: guard.
        XCTAssertEqual(OrbitMacComposerParityLogic.lineCount(of: "a\r\nb\nc"), 3)
        XCTAssertFalse(OrbitMacComposerParityLogic.shouldCollapseLargePaste("short text"))
        XCTAssertTrue(
            OrbitMacComposerParityLogic.shouldCollapseLargePaste(
                Array(repeating: "line", count: 65).joined(separator: "\n")
            )
        )
        XCTAssertEqual(OrbitMacComposerParityLogic.parseLineNumber(from: "L128-L140"), 128)
        XCTAssertEqual(OrbitMacComposerParityLogic.slugifyPrefixedBranch(prefix: "feat", seed: "Add Liquid Glass!"), "feat/add-liquid-glass")
        XCTAssertTrue(OrbitMacComposerParityLogic.isImageURL(URL(fileURLWithPath: "/tmp/shot.png")))
        XCTAssertFalse(OrbitMacComposerParityLogic.isImageURL(URL(fileURLWithPath: "/tmp/main.swift")))

        // Single-slash and double-slash file: schemes must both be blocked.
        XCTAssertTrue(OrbitMacAppStore.isFileSchemeURL("file:///etc/passwd"))
        XCTAssertTrue(OrbitMacAppStore.isFileSchemeURL("file:/etc/passwd"))
        XCTAssertTrue(OrbitMacAppStore.isFileSchemeURL("FILE://localhost/etc/hosts"))
        XCTAssertFalse(OrbitMacAppStore.isFileSchemeURL("https://orbit.dev"))
        XCTAssertFalse(OrbitMacAppStore.isFileSchemeURL("/Users/jess/Code/orbit/README.md"))
    }

    @MainActor
    func testBatch5WorkbenchParityFimUtf16SandboxedWebPolicyBtwAndLspFormat() throws {
        // 1. FIM UTF-16 alignment with non-BMP emoji + exact snake_case wire payload keys.
        let source = "let 🚀 = 42\nprint(🚀)"
        // "let " = 4 UTF-16 units; "🚀" = 2 UTF-16 units; col 7 (1-based) lands immediately after 🚀.
        let split = OrbitFimProtocol.splitPrefixSuffix(content: source, cursorLine: 1, cursorCol: 7)
        XCTAssertEqual(split.prefix, "let 🚀")
        XCTAssertEqual(split.suffix, " = 42\nprint(🚀)")
        XCTAssertEqual(split.cursorLine, 1)
        XCTAssertEqual(split.cursorCol, 7)

        // Mid-surrogate col 6 snaps cleanly to scalar start before 🚀 (col 5).
        let snapped = OrbitFimProtocol.splitPrefixSuffix(content: source, cursorLine: 1, cursorCol: 6)
        XCTAssertEqual(snapped.prefix, "let ")
        XCTAssertEqual(snapped.cursorCol, 5)

        let fimPayload = OrbitFimProtocol.Payload(
            cwd: "/Users/jess/Code/orbit",
            filePath: "Sources/App.swift",
            language: OrbitFimProtocol.inferLanguage(forPath: "Sources/App.swift"),
            prefix: split.prefix,
            suffix: split.suffix,
            cursorLine: split.cursorLine,
            cursorCol: split.cursorCol
        )
        let encodedFim = try JSONEncoder().encode(fimPayload)
        let fimDict = try XCTUnwrap(JSONSerialization.jsonObject(with: encodedFim) as? [String: Any])
        XCTAssertEqual(fimDict["file_path"] as? String, "Sources/App.swift")
        XCTAssertEqual(fimDict["language"] as? String, "swift")
        XCTAssertEqual(fimDict["cursor_line"] as? Int, 1)
        XCTAssertEqual(fimDict["cursor_col"] as? Int, 7)

        // 2. Sandboxed WKWebView policy blocks hostless https:, about:srcdoc, file:, javascript:.
        XCTAssertTrue(OrbitSandboxedWebPolicy.isAllowedNavigationURL(try XCTUnwrap(URL(string: "https://example.com/docs"))))
        XCTAssertTrue(OrbitSandboxedWebPolicy.isAllowedNavigationURL(try XCTUnwrap(URL(string: "http://127.0.0.1:3000"))))
        XCTAssertTrue(OrbitSandboxedWebPolicy.isAllowedNavigationURL(try XCTUnwrap(URL(string: "about:blank")), isInlineHtmlMode: true))
        XCTAssertFalse(OrbitSandboxedWebPolicy.isAllowedNavigationURL(try XCTUnwrap(URL(string: "https:///etc/passwd"))))
        XCTAssertFalse(OrbitSandboxedWebPolicy.isAllowedNavigationURL(try XCTUnwrap(URL(string: "about:srcdoc"))))
        XCTAssertFalse(OrbitSandboxedWebPolicy.isAllowedNavigationURL(try XCTUnwrap(URL(string: "file:///etc/passwd"))))
        XCTAssertFalse(OrbitSandboxedWebPolicy.isAllowedNavigationURL(try XCTUnwrap(URL(string: "javascript:alert(1)"))))
        XCTAssertFalse(OrbitSandboxedWebPolicy.isAllowedNavigationURL(try XCTUnwrap(URL(string: "http://example.com"))))
        XCTAssertFalse(OrbitSandboxedWebPolicy.isAllowedNavigationURL(try XCTUnwrap(URL(string: "https://example.com")), isInlineHtmlMode: true))

        // 3. /btw wire agentId normalization prevents sending empty or sentinel "__draft__" IDs.
        XCTAssertNil(OrbitMacAppStore.normalizedSideQuestionWireAgentId(nil))
        XCTAssertNil(OrbitMacAppStore.normalizedSideQuestionWireAgentId(""))
        XCTAssertNil(OrbitMacAppStore.normalizedSideQuestionWireAgentId("   "))
        XCTAssertNil(OrbitMacAppStore.normalizedSideQuestionWireAgentId("__draft__"))
        XCTAssertEqual(OrbitMacAppStore.normalizedSideQuestionWireAgentId("ag_123"), "ag_123")

        // 4. LSP format extractor picks preferred format code action and rejects non-format actions.
        let actionsJson = """
        [
          {"title":"Organize Imports","kind":"source.organizeImports","is_preferred":false,"edit":{"file_edits":[{"path":"a.swift"}]}},
          {"title":"Format Document","kind":"source.formatDocument","is_preferred":true,"edit":{"file_edits":[{"path":"a.swift","edits":[]}]}}
        ]
        """
        let extractedEdit = try XCTUnwrap(OrbitMacAppStore.extractFormattingEditJson(fromCodeActionsJson: actionsJson))
        XCTAssertTrue(extractedEdit.contains("file_edits"))
        XCTAssertNil(OrbitMacAppStore.extractFormattingEditJson(fromCodeActionsJson: "[{\"title\":\"QuickFix\",\"kind\":\"quickfix\"}]"))

        // 5. Browser smart URL normalizer avoids treating ".local." subdomains as loopback HTTP.
        XCTAssertEqual(OrbitMacBrowserWorkbenchView.normalizeSmartURL(":3000")?.absoluteString, "http://localhost:3000")
        XCTAssertEqual(OrbitMacBrowserWorkbenchView.normalizeSmartURL("localhost:5173")?.absoluteString, "http://localhost:5173")
        XCTAssertEqual(OrbitMacBrowserWorkbenchView.normalizeSmartURL("mybox.local:8080")?.absoluteString, "http://mybox.local:8080")
        XCTAssertEqual(OrbitMacBrowserWorkbenchView.normalizeSmartURL("app.local.example.com")?.absoluteString, "https://app.local.example.com")
        let jsUrl = try XCTUnwrap(OrbitMacBrowserWorkbenchView.normalizeSmartURL("javascript:alert(1)"))
        XCTAssertFalse(OrbitSandboxedWebPolicy.isAllowedNavigationURL(jsUrl))
    }

    @MainActor
    func testBatch6SettingsParityUrlGuardPrivateExportTrilingualSearchAndSheetGeometry() async throws {
        // 1. Settings URL guard permits only clean http/https with host and no credentials.
        XCTAssertEqual(
            OrbitSettingsURLGuard.validatedWebURL("https://orbit.dev/docs")?.absoluteString,
            "https://orbit.dev/docs"
        )
        XCTAssertEqual(
            OrbitSettingsURLGuard.validatedWebURL("http://127.0.0.1:6868")?.absoluteString,
            "http://127.0.0.1:6868"
        )
        XCTAssertNil(OrbitSettingsURLGuard.validatedWebURL("file:///etc/passwd"))
        XCTAssertNil(OrbitSettingsURLGuard.validatedWebURL("javascript:alert(1)"))
        XCTAssertNil(OrbitSettingsURLGuard.validatedWebURL("https://user:secret@example.com"))
        XCTAssertNil(OrbitSettingsURLGuard.validatedWebURL("https:///no-host"))

        // 2. Private export writes atomically off-main with strict 0o600 POSIX permissions.
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbit-private-export-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let secretURL = tempDir.appendingPathComponent("relay-bundle.json")
        let payload1 = Data("{\"secret\":\"first\"}".utf8)
        try await OrbitSettingsSecureExport.writePrivateFile(data: payload1, to: secretURL)
        let attrs1 = try FileManager.default.attributesOfItem(atPath: secretURL.path)
        XCTAssertEqual((attrs1[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual(try Data(contentsOf: secretURL), payload1)

        // Overwriting existing file preserves 0o600 and updates content atomically.
        let payload2 = Data("{\"secret\":\"rotated\"}".utf8)
        try await OrbitSettingsSecureExport.writePrivateFile(data: payload2, to: secretURL)
        let attrs2 = try FileManager.default.attributesOfItem(atPath: secretURL.path)
        XCTAssertEqual((attrs2[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual(try Data(contentsOf: secretURL), payload2)

        // 3. Trilingual row-level Settings search matches Chinese, Japanese, and English entries.
        XCTAssertTrue(OrbitMacSettingsSection.matching(query: "免打扰").contains(.general))
        XCTAssertTrue(OrbitMacSettingsSection.matching(query: "ガーディアン").contains(.sandbox))
        XCTAssertTrue(OrbitMacSettingsSection.matching(query: "監査ログ").contains(.security))
        XCTAssertTrue(OrbitMacSettingsSection.matching(query: "Hermes").contains(.providers))
        XCTAssertTrue(OrbitMacSettingsSection.matching(query: "hotkey").contains(.shortcuts))

        // 4. Settings modal sheet sizing aligns with Tauri (`min(1180, 92%) × min(820, 88%)`) and clamps on compact windows.
        let generous = OrbitMacSettingsWindowController.resolveSheetSize(forParentSize: NSSize(width: 1440, height: 900))
        XCTAssertEqual(generous.width, 1180)
        XCTAssertEqual(generous.height, 792)
        let fullCap = OrbitMacSettingsWindowController.resolveSheetSize(forParentSize: NSSize(width: 1600, height: 1000))
        XCTAssertEqual(fullCap.width, 1180)
        XCTAssertEqual(fullCap.height, 820)
        let compact = OrbitMacSettingsWindowController.resolveSheetSize(forParentSize: NSSize(width: 760, height: 520))
        XCTAssertLessThanOrEqual(compact.width, 760)
        XCTAssertLessThanOrEqual(compact.height, 520)
    }

    @MainActor
    func testStagePerformanceInvariantsAndRegressionFixes() throws {
        func makePerfCard(
            agentId: String,
            title: String,
            latestSeq: UInt64,
            updatedAtRfc3339: String,
            isForegroundRunning: Bool
        ) -> FfiAgentCard {
            FfiAgentCard(
                agentId: agentId,
                workspaceId: "ws1",
                cwd: "/Users/jess/Code/orbit",
                title: title,
                provider: .claudeCode,
                providerLabel: "Claude Code",
                model: "claude-opus-4-6",
                effort: .medium,
                fastMode: false,
                mode: .acceptEdits,
                statusLabel: isForegroundRunning ? "Running" : "Idle",
                isRunning: isForegroundRunning,
                hasBackgroundTasks: false,
                hasArmedTimers: false,
                hasRunningSubagents: false,
                hasPendingAsyncWork: false,
                isAwaitingPermission: false,
                parentAgentId: nil,
                parentHostId: nil,
                archivedAtRfc3339: nil,
                handle: nil,
                clusterSuggestion: nil,
                worktreeBranch: nil,
                taskSummary: nil,
                forkedFromAgentId: nil,
                forkedAtSeq: nil,
                acpAgentId: nil,
                attentionLabel: nil,
                latestSeq: latestSeq,
                createdAtRfc3339: "2026-12-19T00:00:00Z",
                lastHumanPromptAtRfc3339: "2026-12-19T00:00:00Z",
                updatedAtRfc3339: updatedAtRfc3339,
                isPinned: false,
                seenSeq: latestSeq,
                isUnread: false,
                queuedPrompts: [],
                labels: [:],
                isPersonalRouter: false,
                isForegroundRunning: isForegroundRunning
            )
        }

        func makePerfTurn(key: String, turnIndex: UInt32, anchorSeq: UInt64, prompt: String, reply: String) -> FfiStageTurn {
            let promptItem = FfiTimelineItem.userPrompt(
                seq: anchorSeq,
                messageId: "u-\(key)",
                text: prompt,
                displayText: prompt,
                slashDirective: nil,
                badges: [],
                inferredBadges: [],
                blocks: [],
                timestampMs: 1_700_000_000_000
            )
            let replyItem = FfiTimelineItem.assistantMessage(
                seq: anchorSeq + 1,
                itemId: "a-\(key)",
                text: reply,
                streaming: false,
                blocks: [],
                timestampMs: 1_700_000_001_000
            )
            let replySeg = FfiTurnLiveSegment.assistantMessage(key: "\(key):reply", item: replyItem)
            return FfiStageTurn(
                key: key,
                turnIndex: turnIndex,
                anchorSeq: anchorSeq,
                userPrompt: promptItem,
                agentMessage: nil,
                isCompactionCommand: false,
                foldedSteps: [],
                workCounts: FfiTurnWorkCounts(
                    editedFileCount: 0,
                    createdFileCount: 0,
                    commandCount: 0,
                    readFileCount: 0,
                    searchCount: 0,
                    subagentCount: 0,
                    mcpServerCount: 0,
                    otherToolCount: 0,
                    thoughtCount: 0,
                    narrationCount: 0,
                    actionSteps: 0,
                    totalSteps: 0,
                    failedCount: 0,
                    deniedCount: 0,
                    unrecoveredFailureCount: 0,
                    additions: 0,
                    deletions: 0
                ),
                workSummaryLabel: "",
                workSummaryLiveLabel: "",
                workSummaryLiveDetail: nil,
                workSummaryIncludesFailure: false,
                thoughtDurationMs: nil,
                workDurationMs: nil,
                turnDurationMs: nil,
                terminalReply: replyItem,
                lastAssistantReply: replyItem,
                notices: [],
                compactions: [],
                liveSegments: [replySeg],
                turnDiffs: [],
                hasError: false,
                hasUnrecoveredError: false,
                hasActiveItem: false,
                startedAtMs: 1_700_000_000_000,
                completedAtMs: 1_700_000_001_000,
                latestActivityMs: 1_700_000_001_000,
                latestVisibleProgressMs: 1_700_000_001_000,
                foldHint: nil,
                displaySegments: [replySeg],
                hasVisibleBody: true,
                forkUpToSeq: nil,
                footerReplyText: reply,
                effectiveWorkDurationMs: nil,
                trailingActivityStartedAtMs: nil
            )
        }

        // 1. OrbitStageStore O(1) turnVersion stability & structural agentCard comparison
        let scope = OrbitSessionScopeKey(hostId: "h1", agentId: "ag1")
        let stageStore = OrbitStageStore(scope: scope, defaultTurnLimit: 40)
        let card1 = makePerfCard(
            agentId: "ag1",
            title: "Perf Test",
            latestSeq: 10,
            updatedAtRfc3339: "2026-12-19T00:00:01Z",
            isForegroundRunning: true
        )
        var card1SeqOnly = card1
        card1SeqOnly.latestSeq = 99
        card1SeqOnly.updatedAtRfc3339 = "2026-12-19T00:00:09Z"
        XCTAssertTrue(
            OrbitStageStore.agentCardEqualsStructurally(card1, card1SeqOnly),
            "Pure per-token latestSeq/updatedAt bumps must not invalidate agentCard observers"
        )
        var card1StatusChanged = card1SeqOnly
        card1StatusChanged.isForegroundRunning = false
        XCTAssertFalse(
            OrbitStageStore.agentCardEqualsStructurally(card1, card1StatusChanged),
            "Structural agent state changes must still invalidate agentCard observers"
        )

        let emptyInsights = FfiSessionInsights(touchedFiles: [], backgroundTasks: [], subagents: [], detectedLocalUrls: [])
        let turn1 = makePerfTurn(key: "t1", turnIndex: 0, anchorSeq: 1, prompt: "hello", reply: "world")
        let turn2v1 = makePerfTurn(key: "t2", turnIndex: 1, anchorSeq: 5, prompt: "build", reply: "streaming...")
        let initialStage = FfiAgentStage(
            revision: 1,
            hostId: "h1",
            agent: card1,
            turns: [turn1, turn2v1],
            pendingPermissions: [],
            pendingQuestions: [],
            sessionTurnDiffs: [],
            insights: emptyInsights,
            latestSeq: 10,
            pendingPlanApproval: nil
        )
        stageStore.applyFullStage(initialStage)
        let v1Before = stageStore.turnVersion(for: "t1")
        let v2Before = stageStore.turnVersion(for: "t2")
        XCTAssertGreaterThan(v1Before, 0)
        XCTAssertGreaterThan(v2Before, 0)
        XCTAssertEqual(stageStore.cachedOrderedTurnKeys, ["t1", "t2"])

        // Incremental tail delta mutating ONLY turn 2 must preserve turn 1's O(1) version!
        let turn2v2 = makePerfTurn(key: "t2", turnIndex: 1, anchorSeq: 5, prompt: "build", reply: "streaming... done")
        let delta = FfiAgentStageDelta(
            revision: 2,
            hostId: "h1",
            agent: card1SeqOnly,
            replaceFromTurnIndex: 1,
            changedTurns: [turn2v2],
            totalTurnCount: 2,
            pendingPermissions: [],
            pendingQuestions: [],
            sessionTurnDiffs: [],
            insights: emptyInsights,
            latestSeq: 11,
            reset: false,
            auxRevision: 0,
            auxUnchanged: true,
            windowStartTurnIndex: 0,
            hasOlderTurns: false,
            oldestLoadedSeq: 1,
            hasOlderHistory: false,
            activeTurnKey: "t2",
            pendingPlanApproval: nil
        )
        XCTAssertTrue(stageStore.applyDelta(delta))
        XCTAssertEqual(stageStore.turnVersion(for: "t1"), v1Before, "Historical turn version must remain stable")
        XCTAssertGreaterThan(stageStore.turnVersion(for: "t2"), v2Before, "Mutated tail turn must bump version")
        XCTAssertEqual(stageStore.cachedOrderedTurnKeys, ["t1", "t2"])

        // 2. OrbitStageStorePool untracked lookup matches tracked store and clears cleanly on eviction
        let pool = OrbitStageStorePool(maxActiveStores: 4)
        let pooled = pool.store(for: scope)
        XCTAssertTrue(pool.existingStoreUntracked(for: scope) === pooled)
        pool.evict(scope)
        XCTAssertNil(pool.existingStoreUntracked(for: scope))

        // 3. OrbitFleetStore revision-only bumps do not trigger false sidebarSnapshotVersion churn
        let fleet = OrbitFleetStore()
        let sidebar1 = FfiFleetSidebar(
            revision: 10,
            projects: [],
            launchpadProjects: [],
            needsAttention: [],
            pinnedConversations: [],
            sort: .recent,
            filter: .all
        )
        fleet.applySidebar(sidebar1)
        let verAfterFirst = fleet.sidebarSnapshotVersion
        var sidebarRevOnly = sidebar1
        sidebarRevOnly.revision = 11
        fleet.applySidebar(sidebarRevOnly)
        XCTAssertEqual(
            fleet.sidebarSnapshotVersion,
            verAfterFirst,
            "Revision-only sidebar snapshot must not trigger false Sidebar re-renders"
        )

        // 4. OrbitSubagentNameMatcher precompiled regex & signature + ASCII directive fast path
        let nodes = [
            OrbitSubagentTreeNode(
                key: "sub-1",
                callId: "c1",
                title: "Codebase Researcher",
                status: .running,
                childHostId: "h1",
                childAgentId: "ag-sub-1",
                parentHostId: "h1",
                parentAgentId: "ag1",
                depth: 1
            ),
        ]
        let matcher = try XCTUnwrap(OrbitSubagentTreeLogic.buildSubagentNameMatcher(subagents: nodes))
        XCTAssertNotEqual(matcher.signature, 0)
        XCTAssertNotNil(matcher.matchExact("Codebase Researcher"))
        let directives = OrbitInlineArtifactDirectives.extract(
            from: "Check <ORBIT-ARTIFACT id=\"art-1\" title=\"Report\" /> now."
        )
        XCTAssertEqual(directives.count, 1)
        XCTAssertEqual(directives.first?.id, "art-1")
        XCTAssertTrue(OrbitInlineArtifactDirectives.extract(from: "Plain streaming text without tags").isEmpty)

        // 5. parseWaitAgentsToolCall fast-path rejects unrelated tools before JSON parsing
        XCTAssertNil(OrbitStageParityLogic.parseWaitAgentsToolCall(toolName: "read_file", argumentsJson: "{invalid-json"))
        XCTAssertEqual(
            OrbitStageParityLogic.parseWaitAgentsToolCall(
                toolName: "wait_agents",
                argumentsJson: #"{"agent_ids":["a","b"]}"#
            ),
            2
        )

        // 6. OrbitMacStageLogic single-pass findMatchesWithOccurrences + >64KB diff cache + unflipped originYForTurn
        let findTurns = [
            makePerfTurn(key: "ft-1", turnIndex: 0, anchorSeq: 10, prompt: "alpha beta alpha", reply: "alpha again"),
            makePerfTurn(key: "ft-2", turnIndex: 1, anchorSeq: 20, prompt: "unrelated", reply: "nothing here"),
        ]
        let findSummaries = OrbitMacStageLogic.findMatchesWithOccurrences(
            query: "alpha",
            in: findTurns,
            maxOccurrencesPerTurn: 25
        )
        XCTAssertEqual(findSummaries.count, 1)
        XCTAssertEqual(findSummaries.first?.turnKey, "ft-1")
        XCTAssertEqual(findSummaries.first?.occurrenceCount, 3)

        let largeDiff = "@@ -1,2 +1,2 @@\n" + String(repeating: "+let line = 12345678901234567890\n", count: 2_500)
        XCTAssertGreaterThan(largeDiff.utf8.count, 65_536)
        let parsedLarge1 = OrbitMacStageLogic.parseUnifiedDiffFallback(largeDiff)
        let parsedLarge2 = OrbitMacStageLogic.parseUnifiedDiffFallback(largeDiff)
        XCTAssertEqual(parsedLarge1.count, parsedLarge2.count)
        XCTAssertGreaterThan(parsedLarge1.count, 2_000)

        let unflipped = OrbitMacStageScrollGeometry(
            documentHeight: 2000,
            visibleHeight: 500,
            contentOriginY: 0,
            topInset: 40,
            bottomInset: 20,
            isFlipped: false
        )
        // maxOriginY = 2000 + 20 - 500 = 1520; at frameMinY = 300, topPadding = 16 -> 1520 - 284 = 1236
        XCTAssertEqual(unflipped.originYForTurn(frameMinY: 300, topPadding: 16), 1236)

        // 7. Inline `$...$` math splitter rejects currency ranges & env vars while matching real LaTeX
        let currencyParts = OrbitMacRichInlineTextView.splitInlineDollarMath("Budget is $10-$20 or $5 to $10.")
        XCTAssertFalse(currencyParts.contains(where: \.isMath), "Currency ranges must not trigger inline math")
        let envParts = OrbitMacRichInlineTextView.splitInlineDollarMath("Path is $HOME/$USER/bin.")
        XCTAssertFalse(envParts.contains(where: \.isMath), "Shell env vars must not trigger inline math")
        let latexParts = OrbitMacRichInlineTextView.splitInlineDollarMath("Formula $x^2 + y^2$ and $x$的平方.")
        let mathChunks = latexParts.filter(\.isMath).map(\.text)
        XCTAssertEqual(mathChunks, ["x^2 + y^2", "x"])
    }

    @MainActor
    func testRightInspectorRefactorModulesM1ThroughM10() throws {
        // M1/M2: Draft Scope (`__draft__`), promotion, cleanup, and Launchpad enhanced URL detection
        let store = OrbitMacAppStore()
        store.startNewSessionDraft(hostId: "host-a", cwd: "/repo")
        let draftScope = try XCTUnwrap(store.activeInspectorScope)
        XCTAssertTrue(draftScope.isDraftScope)
        XCTAssertEqual(draftScope.hostId, "host-a")
        store.openInspectorTab(.files, title: "Files")
        XCTAssertTrue(store.sidePanel.isActiveScopeOpen)
        XCTAssertEqual(store.sidePanel.tabs.map(\.kind), [.files])

        store.promoteDraftSidePanelScope(hostId: "host-a", toAgentId: "ag-promoted")
        XCTAssertEqual(store.sidePanel.activeScope, OrbitSessionScopeKey(hostId: "host-a", agentId: "ag-promoted"))
        XCTAssertEqual(store.sidePanel.tabs.map(\.kind), [.files])

        let promotedScope = OrbitSessionScopeKey(hostId: "host-a", agentId: "ag-promoted")
        store.cleanupInspectorResources(for: promotedScope)
        XCTAssertTrue(store.sidePanel.state(for: promotedScope).tabs.isEmpty)

        XCTAssertEqual(OrbitMacSidePanelLaunchpadView.detectBrowserURL(from: ":5173"), "http://127.0.0.1:5173")
        XCTAssertEqual(OrbitMacSidePanelLaunchpadView.detectBrowserURL(from: "192.168.1.5:3000"), "http://192.168.1.5:3000")
        XCTAssertEqual(OrbitMacSidePanelLaunchpadView.detectBrowserURL(from: "docs.dev/guide"), "https://docs.dev/guide")
        XCTAssertNil(OrbitMacSidePanelLaunchpadView.detectBrowserURL(from: "MainWorkspaceWindowController.swift"))
        XCTAssertEqual(
            OrbitMacSidePanelLaunchpadView.primaryRestingEntryIds,
            ["review", "files", "terminal", "browser"],
            "Minimalist Launchpad resting primary list must stay focused on the 4 core workbench tools"
        )
        XCTAssertEqual(
            OrbitMacSidePanelLaunchpadView.secondaryRestingEntryIds,
            ["sideQuestion", "board", "artifacts"],
            "Secondary resting entries must omit redundant Overview and Quick Open cards"
        )
        XCTAssertNil(
            OrbitMacSidePanelLaunchpadView.defaultSelectionIndex(forQuery: ""),
            "Focusing an empty Launchpad omnibox must NEVER pre-highlight row 0 (Review)"
        )
        XCTAssertEqual(
            OrbitMacSidePanelLaunchpadView.defaultSelectionIndex(forQuery: "App"),
            0,
            "Active search query highlights top result for instant Enter launch"
        )
        XCTAssertEqual(OrbitMacSidePanelLaunchpadView.nextSelectionIndex(current: nil, delta: 1, totalCount: 7), 0)
        XCTAssertEqual(OrbitMacSidePanelLaunchpadView.nextSelectionIndex(current: nil, delta: -1, totalCount: 7), 6)
        XCTAssertEqual(OrbitMacInspectorView.iconName(for: .review), "plus.forwardslash.minus")
        XCTAssertEqual(OrbitMacInspectorView.iconName(for: .sideQuestion), "text.bubble")
        XCTAssertEqual(OrbitMacInspectorView.iconName(for: .board), "note.text")
        XCTAssertEqual(OrbitMacInspectorView.iconName(for: .artifacts), "square.stack")
        XCTAssertEqual(OrbitMacInspectorView.iconName(for: .scripts), "play.circle")

        // M4: Intraline diff, Shift+Click multi-line range comments & O(1) indexing
        let pair = OrbitDiffIntralineLogic.computeChangedSpans(
            oldLine: "let timeout = 30",
            newLine: "let timeout = 60"
        )
        XCTAssertFalse(pair.removedSpans.isEmpty)
        XCTAssertFalse(pair.addedSpans.isEmpty)

        let diffLines: [FfiDiffLine] = [
            FfiDiffLine(kind: .added, oldLine: nil, newLine: 10, content: "line 10", tokens: [], inlineChanges: []),
            FfiDiffLine(kind: .added, oldLine: nil, newLine: 11, content: "line 11", tokens: [], inlineChanges: []),
            FfiDiffLine(kind: .added, oldLine: nil, newLine: 12, content: "line 12", tokens: [], inlineChanges: []),
        ]
        let anchor1 = OrbitDiffCommentRangeLogic.selectLine(
            existing: nil,
            filePath: "Sources/App.swift",
            lines: diffLines,
            lineIndex: 0,
            side: .new,
            lineNumber: 10,
            isShiftHeld: false
        )
        let anchorRange = OrbitDiffCommentRangeLogic.selectLine(
            existing: anchor1,
            filePath: "Sources/App.swift",
            lines: diffLines,
            lineIndex: 2,
            side: .new,
            lineNumber: 12,
            isShiftHeld: true
        )
        XCTAssertEqual(anchorRange.startLine, 10)
        XCTAssertEqual(anchorRange.endLine, 12)

        let indexedComments = OrbitDiffInlineIndexing.indexComments([
            OrbitReviewCommentDraft(
                id: "c1",
                path: "Sources/App.swift",
                side: .new,
                lineNumber: 12,
                startLine: 10,
                endLine: 12,
                code: "line 10\nline 11\nline 12",
                comment: "Check bounds"
            ),
        ])
        let commentKey = OrbitDiffInlineIndexing.commentLineKey(path: "Sources/App.swift", side: .new, lineNumber: 12)
        XCTAssertEqual(indexedComments[commentKey]?.count, 1)

        // M5: Files Explorer hidden filter, reparent ancestor-loop guard, collision-free naming
        XCTAssertTrue(OrbitMacFilesExplorerTreeLogic.isHiddenWorkspacePath(".git/config"))
        XCTAssertTrue(OrbitMacFilesExplorerTreeLogic.isHiddenWorkspacePath("src/.env"))
        XCTAssertFalse(OrbitMacFilesExplorerTreeLogic.isHiddenWorkspacePath("src/main.swift"))
        XCTAssertNil(OrbitMacFilesExplorerTreeLogic.reparentDestination(sourcePath: "src/ui", targetFolderPath: "src/ui/nested"))
        XCTAssertEqual(
            OrbitMacFilesExplorerTreeLogic.reparentDestination(sourcePath: "src/a.swift", targetFolderPath: "src/ui"),
            "src/ui/a.swift"
        )
        XCTAssertEqual(
            OrbitMacFilesExplorerTreeLogic.uniqueDestinationFilename(desiredName: "note.md", existingNames: ["note.md", "note 2.md"]),
            "note 3.md"
        )

        // M6: Code Editor O(log N) lineAndColumn, Go-to-Line, Breadcrumbs, Comment Toggle, Fallback Symbols & Selection /btw
        let sampleCode = "func greet() {\n    let x = 1\n}\n" as NSString
        let lineStarts = OrbitCodeEditorLogic.computeLineStartOffsets(in: sampleCode)
        let pos = OrbitCodeEditorLogic.lineAndColumn(utf16Offset: 19, lineStarts: lineStarts, textLength: sampleCode.length)
        XCTAssertEqual(pos.line, 2)
        XCTAssertEqual(pos.column, 5)
        let parsedJump = try XCTUnwrap(OrbitCodeEditorLogic.parseGoToLineSpec("L42:7", maxLine: 100))
        XCTAssertEqual(parsedJump.line, 42)
        XCTAssertEqual(parsedJump.column, 7)
        let crumbs = OrbitCodeEditorLogic.breadcrumbSegments(for: "apps/macos/Sources/App.swift")
        XCTAssertEqual(crumbs.map(\.name), ["apps", "macos", "Sources", "App.swift"])
        let toggled = try XCTUnwrap(
            OrbitCodeEditorEditingLogic.toggleLineComment(
                in: "let a = 1",
                selectedRange: NSRange(location: 0, length: 0),
                language: "swift",
                path: "App.swift"
            )
        )
        XCTAssertEqual(toggled.text, "// let a = 1")
        let symbols = OrbitCodeEditorSymbolOutlineLogic.extractFallbackSymbols(
            from: "struct Foo {\n    func bar() {}\n}",
            path: "Foo.swift",
            language: "swift"
        )
        XCTAssertGreaterThanOrEqual(symbols.count, 2)
        let quoteText = "line1\nline2\nline3"
        let quoteLineStarts = OrbitCodeEditorLogic.computeLineStartOffsets(in: quoteText as NSString)
        let quoteSnippet = OrbitCodeEditorLogic.sideQuestionContextSnippet(
            path: "Sources/Foo.swift",
            text: quoteText,
            selectionStart: 6,
            selectionLength: 5,
            lineStarts: quoteLineStarts
        )
        XCTAssertTrue(quoteSnippet.contains("Sources/Foo.swift:L2"))
        XCTAssertTrue(quoteSnippet.contains("line2"))

        // M7: Terminal VT100 `\r` overwrite, CSI K, Alt-Screen `?1049h/l`, O(1) line index, polling & split nav
        var screen = OrbitTerminalVt100Screen(cols: 80, rows: 24)
        screen.feed("hello world\rHI")
        XCTAssertEqual(screen.line(at: 0), "HIllo world")
        screen.feed("\u{1B}[K")
        XCTAssertEqual(screen.line(at: 0), "HI")
        screen.feed("\nnext")
        XCTAssertEqual(screen.trackedLineCount, 2)
        screen.feed("\u{1B}[?1049hALT SCREEN")
        XCTAssertTrue(screen.isAlternateScreen)
        XCTAssertTrue(screen.text.contains("ALT SCREEN"))
        screen.feed("\u{1B}[?1049l")
        XCTAssertFalse(screen.isAlternateScreen)
        XCTAssertEqual(screen.line(at: 0), "HI")
        XCTAssertEqual(screen.line(at: 1), "next")
        XCTAssertGreaterThan(
            OrbitTerminalPollingPolicy.pollTimeoutMs(isVisible: false, hasBufferedOutput: false),
            OrbitTerminalPollingPolicy.pollTimeoutMs(isVisible: true, hasBufferedOutput: false)
        )
        XCTAssertEqual(
            OrbitTerminalSplitLayoutLogic.nextPaneIndex(paneCount: 2, currentIndex: 0, orientation: .horizontal, direction: .right),
            1
        )

        // M8/M9: Side Question suggestions, Trace path extraction, Overview aggregation, Artifact diff, MCP unbound & Tunnels
        let dirtyPrompts = OrbitSideQuestionSuggestionsLogic.prompts(
            isRunning: false,
            hasError: false,
            hasDirtyGit: true,
            activeFile: "Sources/App.swift"
        )
        XCTAssertFalse(dirtyPrompts.isEmpty)
        let traceLocs = OrbitSideQuestionTracePathLogic.extractLocations(from: "Checked Sources/App.swift:42 and README.md")
        XCTAssertEqual(traceLocs.first?.path, "Sources/App.swift")
        XCTAssertEqual(traceLocs.first?.line, 42)

        let aggregated = OrbitOverviewSideQuestionAggregationLogic.collectEntries(
            hostId: "h1",
            agentId: "ag1",
            sideQuestionsByThreadKey: [
                "h1::ag1::default": [OrbitSideQuestionMessage(isUser: true, text: "First?")],
                "h1::ag1::btw-2": [OrbitSideQuestionMessage(isUser: true, text: "Second?")],
            ],
            streamingByThreadKey: ["h1::ag1::btw-2": true],
            legacyMessages: [],
            legacyIsStreaming: false
        )
        XCTAssertEqual(aggregated.entries.count, 2)
        XCTAssertTrue(aggregated.anyStreaming)

        let revDiff = OrbitArtifactRevisionDiffLogic.diff(oldText: "alpha\nbeta", newText: "alpha\ngamma")
        XCTAssertEqual(revDiff.deletions, 1)
        XCTAssertEqual(revDiff.additions, 1)
        XCTAssertTrue(OrbitMcpUnboundErrorLogic.isUnboundServerError("Tool call rejected: artifact has no owning MCP server"))
        let tunnels = OrbitActivePreviewTunnelLogic.parseTunnels(from: ["h1::5173": "http://127.0.0.1:49152"])
        XCTAssertEqual(tunnels.first?.port, 5173)
    }

    @MainActor
    func testStepWorkFoldAndThoughtSummaryAlignWithTauriContract() {
        func makeCounts(
            actionSteps: UInt32 = 0,
            thoughtCount: UInt32 = 0,
            unrecoveredFailures: UInt32 = 0
        ) -> FfiTurnWorkCounts {
            FfiTurnWorkCounts(
                editedFileCount: 0,
                createdFileCount: 0,
                commandCount: actionSteps,
                readFileCount: 0,
                searchCount: 0,
                subagentCount: 0,
                mcpServerCount: 0,
                otherToolCount: 0,
                thoughtCount: thoughtCount,
                narrationCount: 0,
                actionSteps: actionSteps,
                totalSteps: actionSteps + thoughtCount,
                failedCount: unrecoveredFailures,
                deniedCount: 0,
                unrecoveredFailureCount: unrecoveredFailures,
                additions: 0,
                deletions: 0
            )
        }

        func makeTurn(
            segments: [FfiTurnLiveSegment],
            hasUnrecoveredError: Bool = false,
            foldHint: FfiTurnFoldHint? = nil
        ) -> FfiStageTurn {
            FfiStageTurn(
                key: "t_fold",
                turnIndex: 0,
                anchorSeq: 1,
                userPrompt: nil,
                agentMessage: nil,
                isCompactionCommand: false,
                foldedSteps: [],
                workCounts: makeCounts(),
                workSummaryLabel: "Ran a command",
                workSummaryLiveLabel: "Running command…",
                workSummaryLiveDetail: nil,
                workSummaryIncludesFailure: false,
                thoughtDurationMs: 5_000,
                workDurationMs: 12_000,
                turnDurationMs: 14_000,
                terminalReply: nil,
                lastAssistantReply: nil,
                notices: [],
                compactions: [],
                liveSegments: segments,
                turnDiffs: [],
                hasError: hasUnrecoveredError,
                hasUnrecoveredError: hasUnrecoveredError,
                hasActiveItem: false,
                startedAtMs: 1_700_000_000,
                completedAtMs: 1_700_000_014,
                latestActivityMs: 1_700_000_014,
                latestVisibleProgressMs: 1_700_000_014,
                foldHint: foldHint,
                displaySegments: segments,
                hasVisibleBody: true,
                forkUpToSeq: 10,
                footerReplyText: "Done.",
                effectiveWorkDurationMs: 12_000
            )
        }

        let thoughtItem = FfiTimelineItem.assistantThinking(
            seq: 2,
            itemId: "th_1",
            text: "Checking layout bounds",
            headline: "",
            timestampMs: 1_700_000_001
        )
        let shellItem = FfiTimelineItem.toolCall(
            seq: 3,
            callId: "c_1",
            status: .completed,
            summaryTitle: "Run swift test",
            previewBody: nil,
            detail: .shell(command: "swift test", cwd: "/repo", exitCode: 0, outputPreview: "ok"),
            stepDescriptor: nil,
            diffFiles: [],
            timestampMs: 1_700_000_002
        )
        let interimReply = FfiTimelineItem.assistantMessage(
            seq: 4,
            itemId: "m_interim",
            text: "Checking the second file next.",
            streaming: false,
            blocks: [],
            timestampMs: 1_700_000_004
        )
        let finalReply = FfiTimelineItem.assistantMessage(
            seq: 5,
            itemId: "m_final",
            text: "All checks passed.",
            streaming: false,
            blocks: [],
            timestampMs: 1_700_000_014
        )
        let streamingReply = FfiTimelineItem.assistantMessage(
            seq: 6,
            itemId: "m_stream",
            text: "Still typing…",
            streaming: true,
            blocks: [],
            timestampMs: 1_700_000_015
        )

        // 1. Thought-only detection & Tauri-aligned thought summary labels.
        let thoughtSummary = FfiWorkSummaryResult(
            counts: makeCounts(actionSteps: 0, thoughtCount: 1),
            label: "Thought about it",
            liveLabel: "Thinking…",
            liveDetail: nil,
            labelIncludesFailure: false
        )
        let toolSummary = FfiWorkSummaryResult(
            counts: makeCounts(actionSteps: 1, thoughtCount: 1, unrecoveredFailures: 1),
            label: "Ran a command",
            liveLabel: "Running swift test",
            liveDetail: nil,
            labelIncludesFailure: false
        )
        XCTAssertTrue(OrbitMacStageLogic.isThoughtOnlyStepGroup(items: [thoughtItem], summary: thoughtSummary))
        XCTAssertFalse(OrbitMacStageLogic.isThoughtOnlyStepGroup(items: [thoughtItem, shellItem], summary: toolSummary))
        XCTAssertEqual(
            OrbitMacStageLogic.formatThoughtSummaryLabel(durationMs: 5_000, thoughtCount: 1),
            OrbitL10n.fmt("Thought for %@", OrbitMacStageLogic.formatCompactDuration(ms: 5_000))
        )
        XCTAssertEqual(
            OrbitMacStageLogic.formatThoughtSummaryLabel(durationMs: nil, thoughtCount: 1),
            OrbitL10n.tr("Thought about it")
        )
        XCTAssertEqual(
            OrbitMacStageLogic.formatThoughtSummaryLabel(durationMs: nil, thoughtCount: 3),
            OrbitL10n.tr("Thought process")
        )

        // 2. Pure thinking-only turns do NOT wrap behind `Worked for` (keep dedicated Thought disclosure).
        let thoughtOnlySegments: [FfiTurnLiveSegment] = [
            .stepGroup(
                key: "sg_thought",
                firstSeq: 2,
                items: [thoughtItem],
                summary: thoughtSummary,
                thoughtDurationMs: 5_000,
                workDurationMs: nil,
                startedAtMs: 1_700_000_001,
                latestActivityMs: 1_700_000_006,
                hasFollowingContent: true,
                hasRunningStep: false,
                workOrdinal: 0,
                foldHint: nil
            ),
            .assistantMessage(key: "am_final", item: finalReply),
        ]
        XCTAssertFalse(
            OrbitMacStageLogic.resolveCompletedTurnWorkFold(
                turn: makeTurn(segments: thoughtOnlySegments),
                segments: thoughtOnlySegments,
                isTurnActive: false
            ).shouldWrap
        )

        // 3. Interim assistant replies stay top-level and prevent `Worked for` wrapping.
        let toolSeg: FfiTurnLiveSegment = .stepGroup(
            key: "sg_tool",
            firstSeq: 3,
            items: [shellItem],
            summary: toolSummary,
            thoughtDurationMs: nil,
            workDurationMs: 12_000,
            startedAtMs: 1_700_000_002,
            latestActivityMs: 1_700_000_014,
            hasFollowingContent: true,
            hasRunningStep: false,
            workOrdinal: 0,
            foldHint: nil
        )
        let multiReplySegments: [FfiTurnLiveSegment] = [
            toolSeg,
            .assistantMessage(key: "am_interim", item: interimReply),
            .assistantMessage(key: "am_final", item: finalReply),
        ]
        XCTAssertFalse(
            OrbitMacStageLogic.resolveCompletedTurnWorkFold(
                turn: makeTurn(segments: multiReplySegments),
                segments: multiReplySegments,
                isTurnActive: false
            ).shouldWrap
        )

        // 4. Streaming final replies or explicit `isWorkedOnlyFoldable == false` foldHints skip wrapping.
        let streamingSegments: [FfiTurnLiveSegment] = [
            toolSeg,
            .assistantMessage(key: "am_stream", item: streamingReply),
        ]
        XCTAssertFalse(
            OrbitMacStageLogic.resolveCompletedTurnWorkFold(
                turn: makeTurn(segments: streamingSegments),
                segments: streamingSegments,
                isTurnActive: false
            ).shouldWrap
        )
        let settledSegments: [FfiTurnLiveSegment] = [
            toolSeg,
            .assistantMessage(key: "am_final", item: finalReply),
        ]
        let blockedHint = FfiTurnFoldHint(
            threshold: 12,
            recentVisible: 8,
            hiddenCount: 0,
            isWorkedOnlyFoldable: false,
            trailingFailureStart: nil
        )
        XCTAssertFalse(
            OrbitMacStageLogic.resolveCompletedTurnWorkFold(
                turn: makeTurn(segments: settledSegments, foldHint: blockedHint),
                segments: settledSegments,
                isTurnActive: false
            ).shouldWrap
        )

        // 5. Pure pre-final tool step group wraps cleanly and respects `turn.hasUnrecoveredError`.
        let recoveredFold = OrbitMacStageLogic.resolveCompletedTurnWorkFold(
            turn: makeTurn(segments: settledSegments, hasUnrecoveredError: false),
            segments: settledSegments,
            isTurnActive: false
        )
        XCTAssertTrue(recoveredFold.shouldWrap)
        XCTAssertEqual(recoveredFold.unrecoveredFailureCount, 0)
        XCTAssertFalse(recoveredFold.autoOpenForError)

        let failedFold = OrbitMacStageLogic.resolveCompletedTurnWorkFold(
            turn: makeTurn(segments: settledSegments, hasUnrecoveredError: true),
            segments: settledSegments,
            isTurnActive: false
        )
        XCTAssertTrue(failedFold.shouldWrap)
        XCTAssertEqual(failedFold.unrecoveredFailureCount, 1)
        XCTAssertTrue(failedFold.autoOpenForError)
    }

    @MainActor
    func testTopAnchoredDisclosureLayoutClampedScrollBoxAndRightSideChevronGeometry() {
        func renderAndMeasure<V: View>(_ view: V, size: NSSize = NSSize(width: 480, height: 320)) {
            let host = NSHostingView(rootView: view)
            host.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(
                contentRect: host.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.03))
            host.layoutSubtreeIfNeeded()
            window.orderOut(nil)
        }

        // 1. Top-anchored disclosure layout interpolates height cleanly 0 -> 0.5 -> 1.0 with zero overlap
        // against following sibling content and strict top pinning.
        let naturalContentHeight: CGFloat = 120
        for progress in [CGFloat(0.0), CGFloat(0.5), CGFloat(1.0)] {
            var disclosureRect: CGRect = .zero
            var innerRect: CGRect = .zero
            var siblingRect: CGRect = .zero

            let stack = VStack(alignment: .leading, spacing: 0) {
                OrbitMacTopAnchoredDisclosureLayout(progress: progress) {
                    Color.clear
                        .frame(width: 300, height: naturalContentHeight)
                        .background(
                            GeometryReader { proxy in
                                let rect = proxy.frame(in: .named("stage"))
                                Color.clear
                                    .onAppear { innerRect = rect }
                                    .onChange(of: rect) { _, next in innerRect = next }
                            }
                        )
                }
                .clipped()
                .background(
                    GeometryReader { proxy in
                        let rect = proxy.frame(in: .named("stage"))
                        Color.clear
                            .onAppear { disclosureRect = rect }
                            .onChange(of: rect) { _, next in disclosureRect = next }
                    }
                )

                Text("Following assistant reply")
                    .frame(height: 24)
                    .background(
                        GeometryReader { proxy in
                            let rect = proxy.frame(in: .named("stage"))
                            Color.clear
                                .onAppear { siblingRect = rect }
                                .onChange(of: rect) { _, next in siblingRect = next }
                        }
                    )
            }
            .coordinateSpace(name: "stage")
            .frame(width: 360, alignment: .topLeading)

            renderAndMeasure(stack)

            let expectedHeight = naturalContentHeight * progress
            XCTAssertEqual(
                disclosureRect.height,
                expectedHeight,
                accuracy: 1.0,
                "Disclosure height at progress \(progress) should equal \(expectedHeight)"
            )
            XCTAssertEqual(
                innerRect.minY,
                disclosureRect.minY,
                accuracy: 1.0,
                "Expanding/collapsing child must stay pinned at top edge"
            )
            XCTAssertGreaterThanOrEqual(
                siblingRect.minY,
                disclosureRect.maxY - 0.5,
                "Following sibling must never overlap disclosure bounds at progress \(progress)"
            )
        }

        // 2. `OrbitMacBoundedScrollBox` caps tall outputs strictly at `maxHeight` with zero sibling overlap,
        // while keeping short outputs compact.
        var shortBoxRect: CGRect = .zero
        var tallBoxRect: CGRect = .zero
        var afterTallRect: CGRect = .zero
        let longOutput = (1...50).map { "Output line \($0): swift test verification" }.joined(separator: "\n")

        let boundedHarness = VStack(alignment: .leading, spacing: 6) {
            OrbitMacBoundedScrollBox(maxHeight: 120) {
                Text("Short output")
                    .font(.system(size: 12, design: .monospaced))
                    .padding(6)
            }
            .background(
                GeometryReader { proxy in
                    let rect = proxy.frame(in: .named("bounded"))
                    Color.clear
                        .onAppear { shortBoxRect = rect }
                        .onChange(of: rect) { _, next in shortBoxRect = next }
                }
            )

            OrbitMacBoundedScrollBox(maxHeight: 120) {
                Text(longOutput)
                    .font(.system(size: 12, design: .monospaced))
                    .padding(6)
            }
            .background(
                GeometryReader { proxy in
                    let rect = proxy.frame(in: .named("bounded"))
                    Color.clear
                        .onAppear { tallBoxRect = rect }
                        .onChange(of: rect) { _, next in tallBoxRect = next }
                }
            )

            Text("Next step row")
                .frame(height: 20)
                .background(
                    GeometryReader { proxy in
                        let rect = proxy.frame(in: .named("bounded"))
                        Color.clear
                            .onAppear { afterTallRect = rect }
                            .onChange(of: rect) { _, next in afterTallRect = next }
                    }
                )
        }
        .coordinateSpace(name: "bounded")
        .frame(width: 400, alignment: .topLeading)

        renderAndMeasure(boundedHarness, size: NSSize(width: 440, height: 420))

        XCTAssertGreaterThan(shortBoxRect.height, 14)
        XCTAssertLessThan(shortBoxRect.height, 80, "Short step output must not inflate to maxHeight")
        XCTAssertLessThanOrEqual(tallBoxRect.height, 120.5, "Tall step output must stay strictly <= maxHeight")
        XCTAssertGreaterThanOrEqual(
            afterTallRect.minY,
            tallBoxRect.maxY + 5.0,
            "Next step row must start strictly below capped scroll box with zero overlap"
        )

        // 3. Trailing disclosure chevron always lays out to the right of the label even under truncation.
        var labelRect: CGRect = .zero
        var chevronRect: CGRect = .zero
        let triggerRow = HStack(spacing: 5) {
            Text("Edited apps/macos/Sources/Stage/OrbitMacStageStepTraceView.swift")
                .font(.system(size: 12.5, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
                .background(
                    GeometryReader { proxy in
                        let rect = proxy.frame(in: .named("trigger"))
                        Color.clear
                            .onAppear { labelRect = rect }
                            .onChange(of: rect) { _, next in labelRect = next }
                    }
                )
            OrbitMacDisclosureChevron(isExpanded: false, isHovered: false, size: 9.5)
                .background(
                    GeometryReader { proxy in
                        let rect = proxy.frame(in: .named("trigger"))
                        Color.clear
                            .onAppear { chevronRect = rect }
                            .onChange(of: rect) { _, next in chevronRect = next }
                    }
                )
        }
        .frame(maxWidth: 220, alignment: .leading)
        .coordinateSpace(name: "trigger")

        renderAndMeasure(triggerRow, size: NSSize(width: 240, height: 32))

        XCTAssertGreaterThan(labelRect.width, 40)
        XCTAssertGreaterThan(chevronRect.width, 4, "Chevron must keep non-zero fixed width under truncation")
        XCTAssertGreaterThanOrEqual(
            chevronRect.minX,
            labelRect.maxX - 0.5,
            "Step disclosure chevron must sit on the right side of the label"
        )
    }

    @MainActor
    func testSidebarHiddenProjectOverlayAndLocalHostProjectsParity() {
        func makeCard(id: String, cwd: String, archivedAt: String? = nil) -> FfiAgentCard {
            FfiAgentCard(
                agentId: id,
                workspaceId: "ws_\(id)",
                cwd: cwd,
                title: "Session \(id)",
                provider: .claudeCode,
                providerLabel: "Claude Code",
                model: nil,
                effort: nil,
                fastMode: false,
                mode: .default,
                statusLabel: "Idle",
                isRunning: false,
                hasBackgroundTasks: false,
                hasArmedTimers: false,
                hasRunningSubagents: false,
                hasPendingAsyncWork: false,
                isAwaitingPermission: false,
                parentAgentId: nil,
                parentHostId: nil,
                archivedAtRfc3339: archivedAt,
                handle: nil,
                clusterSuggestion: nil,
                worktreeBranch: nil,
                taskSummary: nil,
                forkedFromAgentId: nil,
                forkedAtSeq: nil,
                acpAgentId: nil,
                attentionLabel: nil,
                latestSeq: 2,
                createdAtRfc3339: "2026-12-19T00:00:00Z",
                lastHumanPromptAtRfc3339: "2026-12-19T00:00:00Z",
                updatedAtRfc3339: "2026-12-19T00:00:00Z",
                isPinned: false,
                seenSeq: 2,
                isUnread: false,
                queuedPrompts: [],
                labels: [:],
                isPersonalRouter: false,
                isForegroundRunning: false
            )
        }

        // 1. Canonical lookup key & multi-format candidate set match Tauri + Rust Core.
        XCTAssertEqual(
            OrbitMacSidebarPresentation.projectHiddenLookupKey(
                hostId: "h_local",
                primaryCwd: "/Users/jess/Code/orbit/"
            ),
            "h_local::/Users/jess/Code/orbit"
        )
        let candidates = OrbitMacSidebarPresentation.projectHiddenKeyCandidates(
            hostId: "h_local",
            primaryCwd: "/Users/jess/Code/orbit/",
            projectId: "proj_id_1",
            scopeKey: "proj:h_local::/Users/jess/Code/orbit"
        )
        XCTAssertTrue(candidates.contains("h_local::/Users/jess/Code/orbit"))
        XCTAssertTrue(candidates.contains("proj:h_local::/Users/jess/Code/orbit"))
        XCTAssertTrue(candidates.contains("h_local::/Users/jess/Code/orbit/"))
        XCTAssertTrue(candidates.contains("proj_id_1"))

        let activeConv = FfiSidebarConversation(
            hostId: "h_local",
            agent: makeCard(id: "ag_active", cwd: "/Users/jess/Code/active-app"),
            isWorktree: false,
            isPinned: false,
            isUnread: false,
            seenSeq: 2
        )
        let archivedConv = FfiSidebarConversation(
            hostId: "h_local",
            agent: makeCard(id: "ag_arch", cwd: "/Users/jess/Code/archived-only", archivedAt: "2026-12-19T01:00:00Z"),
            isWorktree: false,
            isPinned: false,
            isUnread: false,
            seenSeq: 2
        )
        let curatedWs = FfiSidebarWorkspaceGroup(
            workspaceId: "ws_curated",
            title: "Launch",
            missionGoal: "",
            cwd: "/Users/jess/Code/curated-app",
            gitBranch: "main",
            isWorktree: false,
            boardRevision: 1,
            hasConflict: false,
            peerCount: 0,
            runningCount: 0,
            unreadCount: 0,
            isMultiAgent: false,
            isCurated: true,
            conversations: [],
            scopeKey: "ws:h_local::ws_curated",
            isCollapsed: false
        )

        let pinnedLocal = FfiSidebarProjectGroup(
            id: "h_local::/Users/jess/Code/pinned-app",
            hostId: "h_local",
            name: "pinned-app",
            primaryCwd: "/Users/jess/Code/pinned-app",
            directories: ["/Users/jess/Code/pinned-app"],
            gitBranch: "main",
            isGitRepo: true,
            nestedGitRepos: [],
            pinnedProjectId: "h_local::/Users/jess/Code/pinned-app",
            isHomeWorkspace: false,
            sortWeightMs: 100,
            sortOrderKey: "a",
            conversations: [],
            workspaces: [],
            unclassifiedConversations: [],
            scopeKey: "proj:h_local::/Users/jess/Code/pinned-app"
        )
        let activeConvsLocal = FfiSidebarProjectGroup(
            id: "h_local::/Users/jess/Code/active-app",
            hostId: "h_local",
            name: "active-app",
            primaryCwd: "/Users/jess/Code/active-app",
            directories: ["/Users/jess/Code/active-app"],
            gitBranch: "main",
            isGitRepo: true,
            nestedGitRepos: [],
            pinnedProjectId: nil,
            isHomeWorkspace: false,
            sortWeightMs: 99,
            sortOrderKey: "b",
            conversations: [activeConv],
            workspaces: [],
            unclassifiedConversations: [activeConv],
            scopeKey: "proj:h_local::/Users/jess/Code/active-app"
        )
        let curatedLocal = FfiSidebarProjectGroup(
            id: "h_local::/Users/jess/Code/curated-app",
            hostId: "h_local",
            name: "curated-app",
            primaryCwd: "/Users/jess/Code/curated-app",
            directories: ["/Users/jess/Code/curated-app"],
            gitBranch: "main",
            isGitRepo: true,
            nestedGitRepos: [],
            pinnedProjectId: nil,
            isHomeWorkspace: false,
            sortWeightMs: 98,
            sortOrderKey: "c",
            conversations: [],
            workspaces: [curatedWs],
            unclassifiedConversations: [],
            scopeKey: "proj:h_local::/Users/jess/Code/curated-app"
        )
        let activeTargetEmptyLocal = FfiSidebarProjectGroup(
            id: "h_local::/Users/jess/Code/draft-target",
            hostId: "h_local",
            name: "draft-target",
            primaryCwd: "/Users/jess/Code/draft-target",
            directories: ["/Users/jess/Code/draft-target"],
            gitBranch: "main",
            isGitRepo: true,
            nestedGitRepos: [],
            pinnedProjectId: nil,
            isHomeWorkspace: false,
            sortWeightMs: 97,
            sortOrderKey: "d",
            conversations: [],
            workspaces: [],
            unclassifiedConversations: [],
            scopeKey: "proj:h_local::/Users/jess/Code/draft-target"
        )
        let hiddenEmptyLocal = FfiSidebarProjectGroup(
            id: "h_local::/Users/jess/Code/hidden-empty",
            hostId: "h_local",
            name: "hidden-empty",
            primaryCwd: "/Users/jess/Code/hidden-empty",
            directories: ["/Users/jess/Code/hidden-empty"],
            gitBranch: "main",
            isGitRepo: true,
            nestedGitRepos: [],
            pinnedProjectId: nil,
            isHomeWorkspace: false,
            sortWeightMs: 96,
            sortOrderKey: "e",
            conversations: [],
            workspaces: [],
            unclassifiedConversations: [],
            scopeKey: "proj:h_local::/Users/jess/Code/hidden-empty"
        )
        let allArchivedLocal = FfiSidebarProjectGroup(
            id: "h_local::/Users/jess/Code/archived-only",
            hostId: "h_local",
            name: "archived-only",
            primaryCwd: "/Users/jess/Code/archived-only",
            directories: ["/Users/jess/Code/archived-only"],
            gitBranch: "main",
            isGitRepo: true,
            nestedGitRepos: [],
            pinnedProjectId: nil,
            isHomeWorkspace: false,
            sortWeightMs: 95,
            sortOrderKey: "f",
            conversations: [archivedConv],
            workspaces: [],
            unclassifiedConversations: [archivedConv],
            scopeKey: "proj:h_local::/Users/jess/Code/archived-only"
        )

        let sidebar = FfiFleetSidebar(
            revision: 12,
            projects: [
                pinnedLocal,
                activeConvsLocal,
                curatedLocal,
                activeTargetEmptyLocal,
                hiddenEmptyLocal,
                allArchivedLocal,
            ],
            launchpadProjects: [],
            needsAttention: [],
            pinnedConversations: [],
            sort: .recent,
            filter: .all
        )
        let index = OrbitMacSidebarStructuralIndex(sidebar: sidebar, hosts: [])
        // Even if every local project's key exists in `hiddenProjectKeys` (via Tauri or legacy macOS format),
        // pinned, active-conversation, curated-workspace, and active-target local projects MUST stay visible.
        let hiddenKeys: Set<String> = [
            "proj:h_local::/Users/jess/Code/pinned-app",
            "h_local::/Users/jess/Code/active-app",
            "proj:h_local::/Users/jess/Code/curated-app",
            "h_local::/Users/jess/Code/draft-target",
            "h_local::/Users/jess/Code/hidden-empty",
        ]
        let rows = index.buildFlatRows(
            selectedHostId: "h_local",
            selectedAgentId: nil,
            activeCwd: "/Users/jess/Code/draft-target/",
            isConversationMode: true,
            isDraftNewSession: true,
            hasFilterActive: false,
            bootIsReady: true,
            isProjectCollapsed: { _ in false },
            collapsedWorkspaceIds: [],
            expandedMoreProjectIds: [],
            hiddenProjectKeys: hiddenKeys
        )
        let visibleProjectIds = Set(
            rows.compactMap { row -> String? in
                if case let .projectHeader(model) = row { return model.projectId }
                return nil
            }
        )

        XCTAssertTrue(visibleProjectIds.contains(pinnedLocal.id), "Pinned local project must never be hidden by stale hiddenProjectKeys")
        XCTAssertTrue(visibleProjectIds.contains(activeConvsLocal.id), "Local project with active conversations must stay visible")
        XCTAssertTrue(visibleProjectIds.contains(curatedLocal.id), "Local project with curated workspace must stay visible")
        XCTAssertTrue(visibleProjectIds.contains(activeTargetEmptyLocal.id), "Active-target local project must stay visible")
        XCTAssertFalse(visibleProjectIds.contains(hiddenEmptyLocal.id), "Empty unpinned non-active project in hiddenProjectKeys stays hidden")
        XCTAssertFalse(visibleProjectIds.contains(allArchivedLocal.id), "All-archived unpinned non-active project stays hidden")
    }

    @MainActor
    func testStartNewSessionDraftEvictsHiddenEmptyProjectCwdAndPreventsSidebarResurrection() {
        let store = OrbitMacAppStore()
        store.fleet.selectSession(hostId: "h_local", agentId: nil, cwd: "/Users/jess/Code/deleted-repo")
        store.draftCwd = "/Users/jess/Code/deleted-repo"
        store.sidebarPrefs.hiddenProjectKeys = ["h_local::/Users/jess/Code/deleted-repo"]

        XCTAssertTrue(
            OrbitMacSidebarPresentation.matchesProjectDirectories(
                ["/Users/jess/Code/deleted-repo"],
                cwd: "/Users/jess/Code/deleted-repo/packages/api"
            ),
            "Nested subdirectories inside a deleted project must match project directories"
        )

        // Pressing `⌘N` / New Conversation without an explicit cwd must NOT retain a deleted empty
        // project's `draftCwd` (which would satisfy `isActiveTarget` and resurrect it in the sidebar).
        store.startNewSessionDraft(hostId: "h_local", cwd: nil)
        XCTAssertEqual(store.draftCwd, "~")
        XCTAssertEqual(store.fleet.activeCwd, "~")
    }

    @MainActor
    func testPrimaryWindowDefaultSidebarWidthMatchesTauriAndMigratesLegacyAutosave() throws {
        // 1. Pure migration decision tests matching Tauri's 280px default and legacy width migration.
        XCTAssertEqual(MainWorkspaceWindowController.defaultSidebarWidth, 280)
        XCTAssertEqual(
            MainWorkspaceWindowController.savedSidebarWidth(
                fromAutosavedFrames: ["0.000000, 0.000000, 240.000000, 949.000000, NO, NO"]
            ),
            240
        )
        XCTAssertTrue(
            MainWorkspaceWindowController.shouldApplyDefaultSidebarWidth(
                autosavedFrames: nil,
                hasMigratedDefaultWidth: false
            )
        )
        for legacy in [240, 248, 256, 260, 276] {
            XCTAssertTrue(
                MainWorkspaceWindowController.shouldApplyDefaultSidebarWidth(
                    autosavedFrames: ["0.000000, 0.000000, \(legacy).000000, 900.000000, NO, NO"],
                    hasMigratedDefaultWidth: false
                ),
                "Legacy default width \(legacy)pt should migrate once to 280pt"
            )
        }
        XCTAssertFalse(
            MainWorkspaceWindowController.shouldApplyDefaultSidebarWidth(
                autosavedFrames: ["0.000000, 0.000000, 340.000000, 900.000000, NO, NO"],
                hasMigratedDefaultWidth: false
            ),
            "Custom user-dragged sidebar width (340pt) must be preserved during migration"
        )
        XCTAssertFalse(
            MainWorkspaceWindowController.shouldApplyDefaultSidebarWidth(
                autosavedFrames: ["0.000000, 0.000000, 240.000000, 900.000000, NO, NO"],
                hasMigratedDefaultWidth: true
            ),
            "Intentional post-migration drag to 240pt must be respected"
        )

        // 2. Real primary window with isolated autosave keys: fresh launch opens at 280pt (not 240pt).
        let token = UUID().uuidString
        let prefsSuite = "dev.orbit.macos.tests.primarySidebar.\(token)"
        let prefsDefaults = try XCTUnwrap(UserDefaults(suiteName: prefsSuite))
        let winAutosave = NSWindow.FrameAutosaveName("OrbitTestWin_\(token)")
        let splitAutosave = NSSplitView.AutosaveName("OrbitTestSplit_\(token)")
        let migrationKey = "orbit.macos.test.migratedSidebar.\(token)"
        let savedSplitKey = "NSSplitView Subview Frames \(splitAutosave)"
        let savedWindowKey = "NSWindow Frame \(winAutosave)"
        defer {
            prefsDefaults.removePersistentDomain(forName: prefsSuite)
            UserDefaults.standard.removeObject(forKey: savedSplitKey)
            UserDefaults.standard.removeObject(forKey: savedWindowKey)
            UserDefaults.standard.removeObject(forKey: migrationKey)
        }

        let store = OrbitMacAppStore()
        let prefs = OrbitMacWindowPreferences(defaults: prefsDefaults)

        do {
            let fresh = MainWorkspaceWindowController(
                store: store,
                preferences: prefs,
                isPrimaryWindow: true,
                windowAutosaveName: winAutosave,
                splitViewAutosaveName: splitAutosave,
                sidebarMigrationDefaultsKey: migrationKey,
                onOpenCommandPalette: {},
                onOpenSettings: {}
            )
            defer { fresh.close() }
            XCTAssertEqual(fresh.currentSidebarWidth, 280, accuracy: 2.0)
            XCTAssertTrue(UserDefaults.standard.bool(forKey: migrationKey))
        }

        // 3. Legacy polluted 240pt autosaved split frame (unmigrated) upgrades cleanly to 280pt.
        UserDefaults.standard.removeObject(forKey: migrationKey)
        UserDefaults.standard.set(
            [
                "0.000000, 0.000000, 240.000000, 880.000000, NO, NO",
                "240.000000, 0.000000, 1200.000000, 880.000000, NO, NO",
                "0.000000, 0.000000, 320.000000, 0.000000, YES, NO",
            ],
            forKey: savedSplitKey
        )
        do {
            let migrated = MainWorkspaceWindowController(
                store: store,
                preferences: prefs,
                isPrimaryWindow: true,
                windowAutosaveName: winAutosave,
                splitViewAutosaveName: splitAutosave,
                sidebarMigrationDefaultsKey: migrationKey,
                onOpenCommandPalette: {},
                onOpenSettings: {}
            )
            defer { migrated.close() }
            XCTAssertEqual(migrated.currentSidebarWidth, 280, accuracy: 2.0)
            XCTAssertTrue(UserDefaults.standard.bool(forKey: migrationKey))
        }

        // 4. Custom 340pt autosaved split frame is preserved even when unmigrated.
        UserDefaults.standard.removeObject(forKey: migrationKey)
        UserDefaults.standard.set(
            [
                "0.000000, 0.000000, 340.000000, 880.000000, NO, NO",
                "340.000000, 0.000000, 1100.000000, 880.000000, NO, NO",
                "0.000000, 0.000000, 320.000000, 0.000000, YES, NO",
            ],
            forKey: savedSplitKey
        )
        do {
            let custom = MainWorkspaceWindowController(
                store: store,
                preferences: prefs,
                isPrimaryWindow: true,
                windowAutosaveName: winAutosave,
                splitViewAutosaveName: splitAutosave,
                sidebarMigrationDefaultsKey: migrationKey,
                onOpenCommandPalette: {},
                onOpenSettings: {}
            )
            defer { custom.close() }
            XCTAssertEqual(custom.currentSidebarWidth, 340, accuracy: 2.0)
        }

        // 5. Post-migration intentional 240pt frame is preserved.
        UserDefaults.standard.set(true, forKey: migrationKey)
        UserDefaults.standard.set(
            [
                "0.000000, 0.000000, 240.000000, 880.000000, NO, NO",
                "240.000000, 0.000000, 1200.000000, 880.000000, NO, NO",
                "0.000000, 0.000000, 320.000000, 0.000000, YES, NO",
            ],
            forKey: savedSplitKey
        )
        do {
            let narrowed = MainWorkspaceWindowController(
                store: store,
                preferences: prefs,
                isPrimaryWindow: true,
                windowAutosaveName: winAutosave,
                splitViewAutosaveName: splitAutosave,
                sidebarMigrationDefaultsKey: migrationKey,
                onOpenCommandPalette: {},
                onOpenSettings: {}
            )
            defer { narrowed.close() }
            // macOS 26 clamps floating sidebar pane at 240pt; macOS 14/15 clamps wrapper pane at 248pt (240pt content + 8pt margin).
            let narrowedDividerX = narrowed.currentSidebarWidth
            XCTAssertEqual(narrowedDividerX, 244, accuracy: 6.0)

            // Double-clicking the sidebar split divider below the titlebar resets sidebar back to 280pt.
            if let window = narrowed.window,
               let splitEvent = NSEvent.mouseEvent(
                   with: .leftMouseDown,
                   location: NSPoint(x: narrowedDividerX, y: window.contentLayoutRect.midY),
                   modifierFlags: [],
                   timestamp: 0,
                   windowNumber: window.windowNumber,
                   context: nil,
                   eventNumber: 1,
                   clickCount: 2,
                   pressure: 1
               ) {
                XCTAssertTrue(narrowed.handleDoubleClickOnSplitDividerIfHit(splitEvent))
                RunLoop.main.run(until: Date().addingTimeInterval(0.28))
                XCTAssertEqual(narrowed.currentSidebarWidth, 280, accuracy: 2.0)
            }
        }
    }

    @MainActor
    func testTitlebarDoubleClickMaximizesWindowWithoutHijackingToolbarControls() throws {
        let suite = "dev.orbit.macos.tests.titlebarZoom.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = OrbitMacAppStore()
        let prefs = OrbitMacWindowPreferences(defaults: defaults)
        let controller = MainWorkspaceWindowController(
            store: store,
            preferences: prefs,
            isPrimaryWindow: false,
            windowAutosaveName: "",
            splitViewAutosaveName: "",
            sidebarMigrationDefaultsKey: "orbit.test.sidebar.\(UUID().uuidString)",
            onOpenCommandPalette: {},
            onOpenSettings: {}
        )
        defer { controller.close() }

        let window = try XCTUnwrap(controller.window)
        let initialFrame = NSRect(x: 120, y: 120, width: 1120, height: 700)
        window.setFrame(initialFrame, display: true)
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        let titlebarMidY = (window.contentLayoutRect.maxY + window.frame.height) * 0.5
        XCTAssertGreaterThan(window.frame.height - window.contentLayoutRect.maxY, 20)

        // 1. Standard frame fills the active screen's visible frame.
        if let screen = window.screen {
            let standard = controller.windowWillUseStandardFrame(window, defaultFrame: NSRect(x: 0, y: 0, width: 800, height: 600))
            XCTAssertEqual(standard, screen.visibleFrame)
        }

        // 2. Empty titlebar regions (stage flexible space & sidebar flexible space) qualify for zoom.
        let stageFlexiblePoint = NSPoint(x: window.frame.width * 0.65, y: titlebarMidY)
        XCTAssertTrue(
            controller.isNonInteractiveTitlebarHit(at: stageFlexiblePoint),
            "Empty unified toolbar space over Stage must trigger maximize on double-click"
        )
        let sidebarEmptyPoint = NSPoint(x: 180, y: titlebarMidY)
        XCTAssertTrue(
            controller.isNonInteractiveTitlebarHit(at: sidebarEmptyPoint),
            "Empty titlebar space over Sidebar must trigger maximize on double-click"
        )

        // 3. Interactive controls & content below titlebar must NOT trigger titlebar maximize.
        XCTAssertFalse(
            controller.isNonInteractiveTitlebarHit(at: NSPoint(x: window.frame.width * 0.65, y: window.contentLayoutRect.midY)),
            "Clicks inside Stage content below titlebar must never trigger titlebar maximize"
        )
        if let closeBtn = window.standardWindowButton(.closeButton) {
            let closeRect = closeBtn.convert(closeBtn.bounds, to: nil)
            XCTAssertFalse(
                controller.isNonInteractiveTitlebarHit(at: NSPoint(x: closeRect.midX, y: closeRect.midY)),
                "Traffic light close button must not trigger titlebar maximize"
            )
        }
        if let toolbar = window.toolbar {
            for item in toolbar.items {
                if let itemView = item.view, itemView.window === window {
                    let rect = itemView.convert(itemView.bounds, to: nil)
                    if rect.width > 4, rect.height > 4 {
                        XCTAssertFalse(
                            controller.isNonInteractiveTitlebarHit(at: NSPoint(x: rect.midX, y: rect.midY)),
                            "Custom toolbar item \(item.itemIdentifier.rawValue) must not be hijacked by raw titlebar monitor"
                        )
                    }
                }
            }
        }
        // Check trailing native toolbar action buttons near right edge (Overview / Inspector / Actions).
        if let themeFrame = window.contentView?.superview {
            var verifiedInteractiveButtonCount = 0
            for x in stride(from: window.frame.width - 140, through: window.frame.width - 12, by: 6) {
                let pt = NSPoint(x: x, y: titlebarMidY)
                if let hit = themeFrame.hitTest(pt),
                   hit is NSControl || hit.accessibilityRole() == .button || hit.accessibilityRole() == .menuButton {
                    verifiedInteractiveButtonCount += 1
                    XCTAssertFalse(
                        controller.isNonInteractiveTitlebarHit(at: pt),
                        "Interactive toolbar button at x=\(x) (\(type(of: hit))) must not trigger maximize"
                    )
                }
            }
            XCTAssertGreaterThan(verifiedInteractiveButtonCount, 0, "Expected to find interactive right-edge toolbar buttons")
        }

        // 4. Double-clicking empty titlebar space maximizes to screen.visibleFrame, and a second
        //    double-click restores cleanly back to the prior window frame.
        if let screen = window.screen,
           screen.visibleFrame.width > initialFrame.width + 20 || screen.visibleFrame.height > initialFrame.height + 20,
           let dblClickEvent = NSEvent.mouseEvent(
               with: .leftMouseDown,
               location: stageFlexiblePoint,
               modifierFlags: [],
               timestamp: 0,
               windowNumber: window.windowNumber,
               context: nil,
               eventNumber: 2,
               clickCount: 2,
               pressure: 1
           ) {
            XCTAssertFalse(window.isZoomed)
            XCTAssertTrue(controller.handleDoubleClickInTitlebarIfHit(dblClickEvent))
            XCTAssertTrue(window.isZoomed, "First titlebar double-click should maximize the window")
            XCTAssertEqual(window.frame.width, screen.visibleFrame.width, accuracy: 2.0)
            XCTAssertEqual(window.frame.height, screen.visibleFrame.height, accuracy: 2.0)

            let zoomedMidY = (window.contentLayoutRect.maxY + window.frame.height) * 0.5
            let restorePoint = NSPoint(x: window.frame.width * 0.65, y: zoomedMidY)
            if let restoreEvent = NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: restorePoint,
                modifierFlags: [],
                timestamp: 0.5,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 3,
                clickCount: 2,
                pressure: 1
            ) {
                XCTAssertTrue(controller.handleDoubleClickInTitlebarIfHit(restoreEvent))
                XCTAssertFalse(window.isZoomed, "Second titlebar double-click should restore the window")
                XCTAssertEqual(window.frame.width, initialFrame.width, accuracy: 2.0)
                XCTAssertEqual(window.frame.height, initialFrame.height, accuracy: 2.0)
            }
        }
    }

    @MainActor
    func testComposerPlanShelfExpandsAndGrowsWhenToggledAfterSettlingOrStopping() throws {
        let suite = "dev.orbit.macos.tests.planShelfExpand.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = OrbitMacAppStore()
        let prefs = OrbitMacWindowPreferences(defaults: defaults)
        let scope = OrbitSessionScopeKey(hostId: "host-local", agentId: "agent-plan-expand")
        let stageStore = store.stagePool.store(for: scope)

        let settledSteps: [SessionPlanStepView] = [
            SessionPlanStepView(id: "p1", title: "Audit default sidebar width", status: .completed, activeForm: nil, updatedSeq: 20),
            SessionPlanStepView(id: "p2", title: "Enable titlebar double-click maximize", status: .completed, activeForm: nil, updatedSeq: 20),
            SessionPlanStepView(id: "p3", title: "Verify plan checklist expansion", status: .completed, activeForm: nil, updatedSeq: 20),
        ]
        stageStore.applyFullStage(
            FfiAgentStage(
                revision: 1,
                hostId: scope.hostId,
                agent: nil,
                turns: [],
                pendingPermissions: [],
                pendingQuestions: [],
                sessionTurnDiffs: [],
                insights: FfiSessionInsights(
                    touchedFiles: [],
                    backgroundTasks: [],
                    subagents: [],
                    detectedLocalUrls: [],
                    planSteps: settledSteps
                ),
                latestSeq: 20
            )
        )

        let planItems = OrbitComposerPlanShelfLogic.extractPlanShelf(from: [], insightsPlanSteps: settledSteps)
        let activeDesc = try XCTUnwrap(
            OrbitPlanShelfModel.describePlan(
                steps: [
                    OrbitPlanStepItem(id: "p1", title: "Audit default sidebar width", status: .completed, updatedSeq: 20),
                    OrbitPlanStepItem(id: "p2", title: "Enable titlebar double-click maximize", status: .inProgress, updatedSeq: 20),
                    OrbitPlanStepItem(id: "p3", title: "Verify plan checklist expansion", status: .pending, updatedSeq: 20),
                ],
                activityMode: .foreground,
                latestTurnAnchorSeq: 10
            )
        )
        let settledDesc = try XCTUnwrap(
            OrbitPlanShelfModel.describePlan(
                steps: planItems,
                activityMode: .stopped,
                latestTurnAnchorSeq: 10
            )
        )
        let livePref = try XCTUnwrap(OrbitPlanShelfModel.reconcile(previous: nil, plan: activeDesc, sourceTurn: 1))
        let autoCollapsedPref = try XCTUnwrap(OrbitPlanShelfModel.reconcile(previous: livePref, plan: settledDesc, sourceTurn: 1))
        XCTAssertFalse(autoCollapsedPref.open)
        XCTAssertTrue(autoCollapsedPref.autoCollapsed)
        XCTAssertFalse(autoCollapsedPref.dismissed)

        // Seed cache with the auto-collapsed settled preference and mount the real Plan Shelf view.
        store.composerParity.planShelfCache.save(scope: scope.storageKey, preference: autoCollapsedPref)
        let host = NSHostingView(
            rootView: OrbitMacComposerPlanShelfView(
                store: store,
                preferences: prefs,
                stageStore: stageStore
            )
            .frame(width: 680)
        )
        host.sizingOptions = [.intrinsicContentSize]
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 500),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 720, height: 500))
        window.contentView = root
        host.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            host.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -20),
        ])
        defer { window.close() }

        root.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        root.layoutSubtreeIfNeeded()
        let collapsedHeight = host.fittingSize.height
        XCTAssertGreaterThanOrEqual(collapsedHeight, 32, "Collapsed Plan Shelf pill should be visible")
        XCTAssertLessThan(collapsedHeight, 56, "Collapsed Plan Shelf pill should remain single-line")

        // Simulate user click via `OrbitPlanShelfModel.toggledOpen` and verify expanded body mounts & grows.
        let toggled = OrbitPlanShelfModel.toggledOpen(preference: autoCollapsedPref, plan: settledDesc)
        XCTAssertTrue(toggled.open)
        XCTAssertTrue(toggled.autoCollapsed)
        let reconciledAfterToggle = OrbitPlanShelfModel.reconcile(previous: toggled, plan: settledDesc, sourceTurn: 1)
        XCTAssertEqual(reconciledAfterToggle?.open, true, "Toggled-open settled Plan Shelf must remain open after reconcile")

        store.composerParity.planShelfCache.save(scope: scope.storageKey, preference: toggled)
        let expandedHost = NSHostingView(
            rootView: OrbitMacComposerPlanShelfView(
                store: store,
                preferences: prefs,
                stageStore: stageStore
            )
            .frame(width: 680)
        )
        expandedHost.sizingOptions = [.intrinsicContentSize]
        expandedHost.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(expandedHost)
        NSLayoutConstraint.activate([
            expandedHost.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            expandedHost.topAnchor.constraint(equalTo: root.topAnchor, constant: 20),
        ])
        root.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        root.layoutSubtreeIfNeeded()
        let expandedHeight = expandedHost.fittingSize.height
        XCTAssertGreaterThan(
            expandedHeight,
            collapsedHeight + 50,
            "Expanded Plan Shelf checklist must grow to display its rows (collapsed=\(collapsedHeight), expanded=\(expandedHeight))"
        )
    }

    @MainActor
    func testCollapsibleRegionAnimatesHeightSmoothlyWithoutFrameZeroDropForTopAndBottomAnchors() throws {
        // 1. Top-anchored (`OrbitMacCollapsibleRegion(anchor: .top)` — Stage step disclosures):
        //    collapsing must smoothly interpolate live layout height every frame (NOT drop to 0 on
        //    Frame 0), keep child content pinned at top edge, never overlap following siblings, and
        //    support mid-flight interruption cleanly.
        final class ToggleModel: ObservableObject {
            @Published var isExpanded: Bool = true
        }
        struct TopAnchoredProbe: View {
            @ObservedObject var model: ToggleModel
            let onMeasure: (CGRect, CGRect, CGRect) -> Void
            @State private var disclosureRect: CGRect = .zero
            @State private var innerRect: CGRect = .zero
            @State private var siblingRect: CGRect = .zero

            var body: some View {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Worked for 12s")
                        .frame(height: 24)

                    OrbitMacCollapsibleRegion(
                        isExpanded: model.isExpanded,
                        anchor: .top,
                        animation: .linear(duration: 0.18)
                    ) {
                        Color.clear
                            .frame(width: 300, height: 120)
                            .background(
                                GeometryReader { proxy in
                                    let rect = proxy.frame(in: .named("collapseProbe"))
                                    Color.clear
                                        .onAppear {
                                            innerRect = rect
                                            onMeasure(disclosureRect, innerRect, siblingRect)
                                        }
                                        .onChange(of: rect) { _, next in
                                            innerRect = next
                                            onMeasure(disclosureRect, innerRect, siblingRect)
                                        }
                                }
                            )
                    }
                    .background(
                        GeometryReader { proxy in
                            let rect = proxy.frame(in: .named("collapseProbe"))
                            Color.clear
                                .onAppear {
                                    disclosureRect = rect
                                    onMeasure(disclosureRect, innerRect, siblingRect)
                                }
                                .onChange(of: rect) { _, next in
                                    disclosureRect = next
                                    onMeasure(disclosureRect, innerRect, siblingRect)
                                }
                        }
                    )

                    Text("Assistant response below")
                        .frame(height: 24)
                        .background(
                            GeometryReader { proxy in
                                let rect = proxy.frame(in: .named("collapseProbe"))
                                Color.clear
                                    .onAppear {
                                        siblingRect = rect
                                        onMeasure(disclosureRect, innerRect, siblingRect)
                                    }
                                    .onChange(of: rect) { _, next in
                                        siblingRect = next
                                        onMeasure(disclosureRect, innerRect, siblingRect)
                                    }
                            }
                        )
                }
                .coordinateSpace(name: "collapseProbe")
                .frame(width: 360, alignment: .topLeading)
            }
        }

        let topModel = ToggleModel()
        var lastDisclosureRect: CGRect = .zero
        var lastInnerRect: CGRect = .zero
        var lastSiblingRect: CGRect = .zero
        let topHost = NSHostingView(
            rootView: TopAnchoredProbe(model: topModel) { d, i, s in
                lastDisclosureRect = d
                lastInnerRect = i
                lastSiblingRect = s
            }
        )
        topHost.sizingOptions = [.intrinsicContentSize]
        let topWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 320),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        topWindow.isReleasedWhenClosed = false
        topWindow.contentView = topHost
        topWindow.orderFront(nil)
        defer { topWindow.close() }

        topHost.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(topHost.fittingSize.height, 168, accuracy: 2.0)

        topModel.isExpanded = false
        var observedIntermediateTopHeight = false
        for _ in 0..<8 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.035))
            let h = topHost.fittingSize.height
            if h > 56 && h < 160 {
                observedIntermediateTopHeight = true
                XCTAssertEqual(
                    lastInnerRect.minY,
                    lastDisclosureRect.minY,
                    accuracy: 1.5,
                    "Top-anchored disclosure content must never slide downward during collapse"
                )
                XCTAssertGreaterThanOrEqual(
                    lastSiblingRect.minY,
                    lastDisclosureRect.maxY - 1.0,
                    "Following sibling must never overlap collapsing disclosure"
                )
            }
        }
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            XCTAssertTrue(
                observedIntermediateTopHeight,
                "Collapsing top-anchored disclosure must animate height smoothly rather than snapping on Frame 0"
            )
        }
        XCTAssertEqual(topHost.fittingSize.height, 48, accuracy: 2.0)

        // Re-expand from unmounted state and verify full height restores cleanly.
        topModel.isExpanded = true
        RunLoop.main.run(until: Date().addingTimeInterval(0.26))
        XCTAssertEqual(topHost.fittingSize.height, 168, accuracy: 2.0)

        // 2. Bottom-anchored (`OrbitMacCollapsibleRegion(anchor: .bottom)` — Plan / Goal shelves):
        //    pins inner content to `bounds.maxY` so checklist items remain motionless above Composer
        //    while the card header glides smoothly downward.
        for progress in [CGFloat(0.25), CGFloat(0.5), CGFloat(1.0)] {
            var shelfRect: CGRect = .zero
            var bodyRect: CGRect = .zero
            let bottomProbe = VStack(alignment: .leading, spacing: 0) {
                Text("Plan")
                    .frame(height: 34)
                OrbitMacTopAnchoredDisclosureLayout(progress: progress, anchor: .bottom) {
                    Color.clear
                        .frame(width: 300, height: 120)
                        .background(
                            GeometryReader { proxy in
                                let rect = proxy.frame(in: .named("bottomShelf"))
                                Color.clear
                                    .onAppear { bodyRect = rect }
                                    .onChange(of: rect) { _, next in bodyRect = next }
                            }
                        )
                }
                .clipped()
                .background(
                    GeometryReader { proxy in
                        let rect = proxy.frame(in: .named("bottomShelf"))
                        Color.clear
                            .onAppear { shelfRect = rect }
                            .onChange(of: rect) { _, next in shelfRect = next }
                    }
                )
            }
            .coordinateSpace(name: "bottomShelf")
            .frame(width: 360, alignment: .bottomLeading)

            let host = NSHostingView(rootView: bottomProbe)
            let win = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 420, height: 320),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            win.isReleasedWhenClosed = false
            win.contentView = host
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            host.layoutSubtreeIfNeeded()
            win.close()

            XCTAssertEqual(shelfRect.height, 120 * progress, accuracy: 1.0)
            XCTAssertEqual(
                bodyRect.maxY,
                shelfRect.maxY,
                accuracy: 1.0,
                "Bottom-anchored shelf content must stay pinned to bottom edge at progress \(progress)"
            )
        }
    }

    @MainActor
    func testSubagentAvatarGpuRigLifecycleVisibilityGatingAndOverviewAssignmentParity() {
        // 1. Overview avatar assignment must seed by canonical `childAgentId` (matching Tauri
        //    `session-selectors.ts`), prefer authoritative `avatarSlug`, and stay collision-free.
        let subagents: [OrbitOverviewSubagentItem] = [
            OrbitOverviewSubagentItem(
                id: "host-a::hello",
                hostId: "host-a",
                hostName: nil,
                childAgentId: "hello",
                title: "Researcher",
                role: "research",
                provider: .claudeCode,
                model: "sonnet",
                status: .running,
                isManaged: true,
                updatedAtMs: 100
            ),
            OrbitOverviewSubagentItem(
                id: "host-a::worker-explicit",
                hostId: "host-a",
                hostName: nil,
                childAgentId: "worker-explicit",
                title: "Reviewer",
                role: "review",
                provider: .codex,
                model: "gpt-5",
                status: .awaitingPermission,
                isManaged: true,
                updatedAtMs: 200,
                avatarSlug: "red-fox"
            ),
            OrbitOverviewSubagentItem(
                id: "host-a::worker-stopped",
                hostId: "host-a",
                hostName: nil,
                childAgentId: "worker-stopped",
                title: "Stopped",
                role: "audit",
                provider: .claudeCode,
                model: nil,
                status: .denied,
                isManaged: true,
                updatedAtMs: 300
            ),
        ]
        let assigned = OrbitMacStageOverviewLogic.assignSubagentAvatars(subagents)
        XCTAssertEqual(assigned["host-a::hello"]?.id, "giant-panda")
        XCTAssertEqual(assigned["host-a::worker-explicit"]?.id, "red-fox")
        XCTAssertEqual(Set(assigned.values.map(\.id)).count, 3)
        XCTAssertEqual(subagents[0].avatarStatus, .running)
        XCTAssertEqual(subagents[1].avatarStatus, .awaitingPermission)
        XCTAssertEqual(subagents[2].avatarStatus, .canceled)

        // 2. Live GPU CALayer rig mounts ONLY for active statuses (.running / .awaitingPermission),
        //    stays hit-test transparent, pauses when hidden/offscreen, and unmounts completely
        //    for terminal statuses (falling back to single-blit static CGImage).
        func findRigView(in root: NSView) -> OrbitAnimatedAvatarNSView? {
            if let match = root as? OrbitAnimatedAvatarNSView { return match }
            for child in root.subviews {
                if let found = findRigView(in: child) { return found }
            }
            return nil
        }

        final class AvatarState: ObservableObject {
            @Published var status: OrbitSubagentAvatarStatus = .running
            @Published var reduceMotionOverride: Bool = false
        }
        struct AvatarProbeHost: View {
            @ObservedObject var state: AvatarState
            var body: some View {
                OrbitSubagentAvatarView(
                    seed: "hello",
                    size: 24,
                    status: state.status,
                    showStatusBadge: !state.status.isActive,
                    reduceMotionOverride: state.reduceMotionOverride
                )
                .padding(8)
            }
        }

        let state = AvatarState()
        let host = NSHostingView(rootView: AvatarProbeHost(state: state))
        let win = NSWindow(
            contentRect: NSRect(x: 80, y: 80, width: 120, height: 120),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        win.isReleasedWhenClosed = false
        win.contentView = host
        win.orderFrontRegardless()
        defer { win.close() }

        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        host.layoutSubtreeIfNeeded()

        let runningRig = findRigView(in: host)
        XCTAssertNotNil(runningRig, "Active .running avatar must mount GPU CALayer rig")
        XCTAssertNil(
            runningRig?.hitTest(NSPoint(x: 12, y: 12)),
            "Animated avatar NSView must stay hit-test transparent to parent buttons"
        )
        if win.occlusionState.contains(.visible) && !NSApp.isHidden {
            XCTAssertEqual(runningRig?.hasActiveRigAnimations, true)
        }

        // Hiding the view must immediately stop GPU rig animations (zero WindowServer wakeups).
        runningRig?.isHidden = true
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        XCTAssertEqual(runningRig?.hasActiveRigAnimations, false)
        runningRig?.isHidden = false
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))

        // Switching to .awaitingPermission keeps the GPU rig mounted.
        state.status = .awaitingPermission
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        let awaitingRig = findRigView(in: host)
        XCTAssertNotNil(awaitingRig, "Active .awaitingPermission avatar must mount GPU CALayer rig")
        if win.occlusionState.contains(.visible) && !NSApp.isHidden {
            XCTAssertEqual(awaitingRig?.hasActiveRigAnimations, true)
        }

        // Honoring Reduce Motion on an active avatar must unmount the GPU rig (static 1-blit fast path).
        state.reduceMotionOverride = true
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertNil(
            findRigView(in: host),
            "Reduce-motion active avatar must fall back to static cached CGImage"
        )
        state.reduceMotionOverride = false
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertNotNil(findRigView(in: host))

        // Switching to .completed must completely unmount the NSView rig (static 1-blit fast path).
        state.status = .completed
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertNil(
            findRigView(in: host),
            "Settled .completed avatar must use static cached CGImage with zero NSView/CALayer overhead"
        )

        // Switching to .canceled also stays strictly static.
        state.status = .canceled
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertNil(findRigView(in: host))
    }

    func testStageLucideIconMappingsAlignWithTauriDesktop() {
        XCTAssertEqual(OrbitMacStageLogic.lucideGlyph(for: .shell), .terminal)
        XCTAssertEqual(OrbitMacStageLogic.lucideGlyph(for: .fileRead), .fileText)
        XCTAssertEqual(OrbitMacStageLogic.lucideGlyph(for: .fileCreate), .filePlus2)
        XCTAssertEqual(OrbitMacStageLogic.lucideGlyph(for: .fileEdit), .filePenLine)
        XCTAssertEqual(OrbitMacStageLogic.lucideGlyph(for: .searchText), .search)
        XCTAssertEqual(OrbitMacStageLogic.lucideGlyph(for: .searchFiles), .fileSearch)
        XCTAssertEqual(OrbitMacStageLogic.lucideGlyph(for: .web), .globe)
        XCTAssertEqual(OrbitMacStageLogic.lucideGlyph(for: .subagent), .gitBranch)
        XCTAssertEqual(OrbitMacStageLogic.lucideGlyph(for: .timer), .timer)
        XCTAssertEqual(OrbitMacStageLogic.lucideGlyph(for: .message), .messageSquareText)
        XCTAssertEqual(OrbitMacStageLogic.lucideGlyph(for: .plan), .scrollText)
        XCTAssertEqual(OrbitMacStageLogic.lucideGlyph(for: .mcp), .blocks)
        XCTAssertEqual(OrbitMacStageLogic.lucideGlyph(for: .generic), .wrench)

        XCTAssertEqual(OrbitMacStageLogic.lucideGlyph(for: .skill), .sparkles)
        XCTAssertEqual(OrbitMacStageLogic.lucideGlyph(for: .gitDiff, label: "staged changes"), .gitCompareArrows)
        XCTAssertEqual(OrbitMacStageLogic.lucideGlyph(for: .gitDiff, label: "working tree"), .fileDiff)
        XCTAssertEqual(OrbitMacStageLogic.lucideGlyph(for: .slash), .command)
    }

    @MainActor
    func testSettingsSheetSidebarWidthMatchesTauri240() {
        let store = OrbitMacAppStore()
        let prefs = OrbitMacWindowPreferences()
        let settingsController = OrbitMacSettingsWindowController(
            store: store,
            preferences: prefs,
            hotkeyController: OrbitMacGlobalHotkeyController(),
            onHotkeyPresetChanged: { _ in },
            onMenuBarVisibilityChanged: { _ in }
        )
        let parentWindow = NSWindow(
            contentRect: NSRect(x: 40, y: 40, width: 1440, height: 900),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        parentWindow.isReleasedWhenClosed = false
        parentWindow.orderBack(nil)
        defer {
            settingsController.dismissSheet()
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
            parentWindow.close()
        }

        settingsController.presentAsSheet(in: parentWindow)
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))

        guard let sheetRoot = settingsController.window?.contentView else {
            XCTFail("Expected settings sheet contentView")
            return
        }
        sheetRoot.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        sheetRoot.layoutSubtreeIfNeeded()

        func findSidebarMarker(in view: NSView) -> OrbitSettingsSidebarColumnMarkerView? {
            if let marker = view as? OrbitSettingsSidebarColumnMarkerView { return marker }
            for child in view.subviews {
                if let found = findSidebarMarker(in: child) { return found }
            }
            return nil
        }

        guard let sidebarMarker = findSidebarMarker(in: sheetRoot) else {
            XCTFail("Expected Settings sidebar column marker view inside Settings sheet")
            return
        }
        XCTAssertEqual(
            sidebarMarker.frame.width,
            240,
            accuracy: 2.0,
            "Settings sidebar width must match Tauri 240px from Frame 0 (got \(sidebarMarker.frame.width))"
        )
    }

    @MainActor
    func testSidebarConversationMenuMatchesTauriStructureAndOmitsExcludedItems() {
        let store = OrbitMacAppStore()
        store.fleet.selectedHostId = "local"
        store.fleet.selectedAgentId = "other-active"
        let router = OrbitMacSidebarActionRouter()
        router.store = store

        func makeModel(
            isWorktree: Bool = false,
            isGit: Bool = true,
            isSubagent: Bool = false,
            isRouted: Bool = false,
            isRunning: Bool = false
        ) -> OrbitSidebarConversationRowModel {
            OrbitSidebarConversationRowModel(
                threadKey: "local::conv-1",
                hostId: "local",
                agentId: "conv-1",
                title: "Build Feature",
                contextLabel: nil,
                isPinned: false,
                isSelected: false,
                isUnread: false,
                isRunning: isRunning,
                isAlertOrActive: false,
                canQuickArchive: true,
                leftGlyph: .none,
                worktreeBranch: isWorktree ? "feat/test" : nil,
                updatedEpochSec: nil,
                leadingIndent: 0,
                projectId: "proj-1",
                workspaceId: nil,
                scopeKey: "proj-1",
                sectionKind: .unclassified,
                cwd: "/tmp/repo",
                isWorktree: isWorktree,
                isProjectGitRepo: isGit,
                isSubagent: isSubagent,
                isRoutedConversation: isRouted,
                isForegroundRunning: isRunning,
                hasUnsentDraft: false,
                isKeyboardFocused: false,
                isGroupedChild: false,
                matchedTitleIndices: nil,
                tooltip: ""
            )
        }

        // 1. Normal git conversation: Rename, Pin, Mark Unread | Open in Split, Fork (submenu), More (Export, Copy Transcript, Copy ID) | Archive, Delete.
        let normalMenu = OrbitMacSidebarNativeMenuController.shared.buildConversationMenu(
            model: makeModel(),
            router: router
        )
        let normalTitles = normalMenu.items.filter { !$0.isSeparatorItem }.map(\.title)
        XCTAssertEqual(
            normalTitles,
            [
                OrbitL10n.tr("Rename"),
                OrbitL10n.tr("Pin"),
                OrbitL10n.tr("Mark Unread"),
                OrbitL10n.tr("Open in Peer Split"),
                OrbitL10n.tr("Fork"),
                OrbitL10n.tr("More"),
                OrbitL10n.tr("Archive"),
                OrbitL10n.tr("Delete"),
            ]
        )
        let moreSub = normalMenu.items.first(where: { $0.title == OrbitL10n.tr("More") })?.submenu
        XCTAssertEqual(
            moreSub?.items.filter { !$0.isSeparatorItem }.map(\.title),
            [
                OrbitL10n.tr("Export Transcript"),
                OrbitL10n.tr("Copy Transcript"),
                OrbitL10n.tr("Copy Session ID"),
            ]
        )

        // 2. Conditional items appear strictly when applicable: Worktree -> Apply to Local, Subagent -> Detach, Routed -> Reclaim, Running -> hides Mark Unread & Reclaim.
        let worktreeSubagentMenu = OrbitMacSidebarNativeMenuController.shared.buildConversationMenu(
            model: makeModel(isWorktree: true, isSubagent: true, isRouted: true, isRunning: false),
            router: router
        )
        let richTitles = worktreeSubagentMenu.items.filter { !$0.isSeparatorItem }.map(\.title)
        XCTAssertTrue(richTitles.contains(OrbitL10n.tr("Apply to Local…")))
        XCTAssertTrue(richTitles.contains(OrbitL10n.tr("Detach")))
        XCTAssertTrue(richTitles.contains(OrbitL10n.tr("Reclaim Conversation")))

        let runningRoutedMenu = OrbitMacSidebarNativeMenuController.shared.buildConversationMenu(
            model: makeModel(isRouted: true, isRunning: true),
            router: router
        )
        let runningTitles = runningRoutedMenu.items.filter { !$0.isSeparatorItem }.map(\.title)
        XCTAssertFalse(runningTitles.contains(OrbitL10n.tr("Mark Unread")))
        XCTAssertFalse(runningTitles.contains(OrbitL10n.tr("Reclaim Conversation")))
    }

    @MainActor
    func testStageMarkdownTypographyRhythmAndMacOSReadingDefaults() {
        // 1. Default macOS reading/code sizes align with Tauri's comfortable 15pt / 13pt editorial baseline.
        let macDefault = OrbitPlatformDensity.macOSPointerDefault
        XCTAssertEqual(macDefault.readingFontSize, 15)
        XCTAssertEqual(macDefault.codeFontSize, 13)
        XCTAssertEqual(macDefault.scaledReadingFontSize, 15)
        XCTAssertEqual(macDefault.scaledCodeFontSize, 13)
        let zoomed = macDefault.withOverrides(uiScale: 1.2)
        XCTAssertEqual(zoomed.scaledReadingFontSize, 18)
        XCTAssertEqual(zoomed.scaledCodeFontSize, 16)

        // 2. Semantic Markdown inter-block spacing rhythm.
        let span = FfiInlineSpan(
            text: "hello",
            bold: false,
            italic: false,
            strikethrough: false,
            inlineCode: false,
            linkUrl: nil,
            mathMl: nil,
            mathUnicode: nil
        )
        let para = FfiRichBlock.paragraph(spans: [span])
        let h1 = FfiRichBlock.heading(level: 1, spans: [span])
        let h2 = FfiRichBlock.heading(level: 2, spans: [span])
        let h3 = FfiRichBlock.heading(level: 3, spans: [span])
        let list0 = FfiRichBlock.listItem(ordered: false, index: 1, checked: nil, depth: 0, spans: [span])
        let list1 = FfiRichBlock.listItem(ordered: false, index: 1, checked: nil, depth: 1, spans: [span])
        let code = FfiRichBlock.codeBlock(language: "swift", rawCode: "let x = 1", lines: [], diagramKind: nil, contentHash: "h")
        let quote = FfiRichBlock.blockQuote(spans: [span])

        // Consecutive list items group cleanly with inter-item gap exceeding intra-item line spacing
        // (after subtracting `minimumLineHeight`'s baked extra leading), tighter when nested or inside
        // a prompt bubble, and natural lead-in attachment after a paragraph.
        XCTAssertEqual(OrbitMacStageMarkdownView.interBlockSpacing(previous: list0, current: list0, compact: false, isBubble: false), 10.0)
        XCTAssertEqual(OrbitMacStageMarkdownView.interBlockSpacing(previous: list0, current: list1, compact: false, isBubble: false), 8.0)
        XCTAssertEqual(OrbitMacStageMarkdownView.interBlockSpacing(previous: list0, current: list0, compact: false, isBubble: true), 7.5)
        XCTAssertEqual(OrbitMacStageMarkdownView.interBlockSpacing(previous: list0, current: list0, compact: true, isBubble: false), 5.0)
        XCTAssertEqual(OrbitMacStageMarkdownView.interBlockSpacing(previous: para, current: list0, compact: false, isBubble: false), 10.0)
        XCTAssertEqual(OrbitMacStageMarkdownView.interBlockSpacing(previous: list0, current: para, compact: false, isBubble: false), 11.0)

        // Headings attach closely to following body while opening generous space above.
        XCTAssertEqual(OrbitMacStageMarkdownView.interBlockSpacing(previous: h2, current: para, compact: false, isBubble: false), 6.0)
        XCTAssertEqual(OrbitMacStageMarkdownView.interBlockSpacing(previous: para, current: h1, compact: false, isBubble: false), 20.0)
        XCTAssertEqual(OrbitMacStageMarkdownView.interBlockSpacing(previous: para, current: h2, compact: false, isBubble: false), 17.0)
        XCTAssertEqual(OrbitMacStageMarkdownView.interBlockSpacing(previous: para, current: h3, compact: false, isBubble: false), 14.0)

        // Heavy blocks (code, tables, math, media) get extra breathing room around prose.
        XCTAssertEqual(OrbitMacStageMarkdownView.interBlockSpacing(previous: para, current: code, compact: false, isBubble: false), 14.0)
        XCTAssertEqual(OrbitMacStageMarkdownView.interBlockSpacing(previous: code, current: para, compact: false, isBubble: false), 14.0)
        XCTAssertEqual(OrbitMacStageMarkdownView.interBlockSpacing(previous: para, current: quote, compact: false, isBubble: false), 13.0)

        // Paragraphs breathe at 12pt in main stage, 8pt in user prompt bubbles, and 6pt in compact traces.
        XCTAssertEqual(OrbitMacStageMarkdownView.interBlockSpacing(previous: para, current: para, compact: false, isBubble: false), 12.0)
        XCTAssertEqual(OrbitMacStageMarkdownView.interBlockSpacing(previous: para, current: para, compact: false, isBubble: true), 8.0)
        XCTAssertEqual(OrbitMacStageMarkdownView.interBlockSpacing(previous: para, current: para, compact: true, isBubble: false), 6.0)

        // 3. Inline code attributed string respects light & dark mode without crashing or dropping text.
        let codeSpan = FfiInlineSpan(
            text: "orbit",
            bold: false,
            italic: false,
            strikethrough: false,
            inlineCode: true,
            linkUrl: nil,
            mathMl: nil,
            mathUnicode: nil
        )
        let darkAttr = OrbitMacStageMarkdownView.buildAttributedString(
            from: [codeSpan],
            baseSize: 15,
            baseWeight: .regular,
            codeSize: 13,
            isDark: true,
            highlightQuery: ""
        )
        let lightAttr = OrbitMacStageMarkdownView.buildAttributedString(
            from: [codeSpan],
            baseSize: 15,
            baseWeight: .regular,
            codeSize: 13,
            isDark: false,
            highlightQuery: ""
        )
        XCTAssertEqual(String(darkAttr.characters), "orbit")
        XCTAssertEqual(String(lightAttr.characters), "orbit")
        XCTAssertNotEqual(darkAttr, lightAttr, "Inline code pill background should adapt between light and dark palettes")

        // 4. Linear-inspired hyperlink styling: calm indigo-periwinkle ink, translucent underline on prose links,
        // no underline on inline-code file links, dotted underline on agent:// links, and matching AppKit style context.
        let proseLinkSpan = FfiInlineSpan(
            text: "Linear",
            bold: false,
            italic: false,
            strikethrough: false,
            inlineCode: false,
            linkUrl: "https://linear.app",
            mathMl: nil,
            mathUnicode: nil
        )
        let codeLinkSpan = FfiInlineSpan(
            text: "OrbitMacStageMarkdownView.swift",
            bold: false,
            italic: false,
            strikethrough: false,
            inlineCode: true,
            linkUrl: "file:///tmp/OrbitMacStageMarkdownView.swift",
            mathMl: nil,
            mathUnicode: nil
        )
        let agentLinkSpan = FfiInlineSpan(
            text: "reviewer",
            bold: false,
            italic: false,
            strikethrough: false,
            inlineCode: false,
            linkUrl: "agent://sub-123",
            mathMl: nil,
            mathUnicode: nil
        )

        let darkProseLink = OrbitMacStageMarkdownView.buildAttributedString(
            from: [proseLinkSpan],
            baseSize: 15,
            baseWeight: .regular,
            codeSize: 13,
            isDark: true,
            highlightQuery: ""
        )
        let lightProseLink = OrbitMacStageMarkdownView.buildAttributedString(
            from: [proseLinkSpan],
            baseSize: 15,
            baseWeight: .regular,
            codeSize: 13,
            isDark: false,
            highlightQuery: ""
        )
        let darkCodeLink = OrbitMacStageMarkdownView.buildAttributedString(
            from: [codeLinkSpan],
            baseSize: 15,
            baseWeight: .regular,
            codeSize: 13,
            isDark: true,
            highlightQuery: ""
        )
        let darkAgentLink = OrbitMacStageMarkdownView.buildAttributedString(
            from: [agentLinkSpan],
            baseSize: 15,
            baseWeight: .regular,
            codeSize: 13,
            isDark: true,
            highlightQuery: ""
        )

        let darkProseRun = darkProseLink.runs.first
        let lightProseRun = lightProseLink.runs.first
        let darkCodeRun = darkCodeLink.runs.first
        let darkAgentRun = darkAgentLink.runs.first

        XCTAssertEqual(darkProseRun?.foregroundColor, OrbitPalette.linkColor(isDark: true))
        XCTAssertEqual(lightProseRun?.foregroundColor, OrbitPalette.linkColor(isDark: false))
        XCTAssertNotNil(darkProseRun?.underlineStyle, "Prose links should carry a subtle translucent underline")
        XCTAssertNotNil(darkProseRun?.link)

        XCTAssertEqual(darkCodeRun?.foregroundColor, OrbitPalette.linkColor(isDark: true))
        XCTAssertNil(darkCodeRun?.underlineStyle, "Inline-code file links should stay clean without an underline")
        XCTAssertNotNil(darkCodeRun?.link)

        XCTAssertEqual(darkAgentRun?.foregroundColor, OrbitPalette.linkColor(isDark: true))
        XCTAssertNotNil(darkAgentRun?.underlineStyle, "Agent links should use a subtle dotted underline")
        XCTAssertNotEqual(darkAgentRun?.underlineStyle, darkProseRun?.underlineStyle)

        let darkBuilderStyle = OrbitStageRichTextBuilder.StyleContext(isDark: true, density: .macOSPointerDefault)
        let lightBuilderStyle = OrbitStageRichTextBuilder.StyleContext(isDark: false, density: .macOSPointerDefault)
        XCTAssertEqual(darkBuilderStyle.linkColor, NSColor.orbitHex(OrbitPalette.darkLinkHex))
        XCTAssertEqual(lightBuilderStyle.linkColor, NSColor.orbitHex(OrbitPalette.lightLinkHex))
    }

    @MainActor
    func testLinearCraftLinksCursorsPillsToastHoverPauseKbdBadgesAndMenuShortcuts() async throws {
        // 1. Keycap tokenizer splits multi-modifier shortcuts & preserves named keys.
        XCTAssertEqual(OrbitMacKbdBadge.tokenize("⌘⇧T"), ["⌘", "⇧", "T"])
        XCTAssertEqual(OrbitMacKbdBadge.tokenize("⇧Tab"), ["⇧", "Tab"])
        XCTAssertEqual(OrbitMacKbdBadge.tokenize("Esc"), ["Esc"])
        XCTAssertEqual(OrbitMacKbdBadge.tokenize("↑ ↓"), ["↑", "↓"])

        // 2. Interactive AppKit NSAttributedString & OrbitInlineLinkTextView hit-testing / pointingHand / tooltips / pills.
        let spans: [FfiInlineSpan] = [
            FfiInlineSpan(
                text: "Read ",
                bold: false, italic: false, strikethrough: false, inlineCode: false,
                linkUrl: nil, mathMl: nil, mathUnicode: nil
            ),
            FfiInlineSpan(
                text: "Linear",
                bold: false, italic: false, strikethrough: false, inlineCode: false,
                linkUrl: "https://linear.app", mathMl: nil, mathUnicode: nil
            ),
            FfiInlineSpan(
                text: " and ",
                bold: false, italic: false, strikethrough: false, inlineCode: false,
                linkUrl: nil, mathMl: nil, mathUnicode: nil
            ),
            FfiInlineSpan(
                text: "Stage.swift",
                bold: false, italic: false, strikethrough: false, inlineCode: true,
                linkUrl: "file:///Users/jess/Code/orbit/Stage.swift#L12-L20", mathMl: nil, mathUnicode: nil
            ),
            FfiInlineSpan(
                text: " with ",
                bold: false, italic: false, strikethrough: false, inlineCode: false,
                linkUrl: nil, mathMl: nil, mathUnicode: nil
            ),
            FfiInlineSpan(
                text: "reviewer",
                bold: false, italic: false, strikethrough: false, inlineCode: false,
                linkUrl: "agent://sub-9", mathMl: nil, mathUnicode: nil
            ),
        ]

        let nsAttr = OrbitMacStageMarkdownView.buildInteractiveNSAttributedString(
            from: spans,
            baseSize: 15,
            baseWeight: .regular,
            codeSize: 13,
            lineSpacing: 6.2,
            textAlignment: .leading,
            baseInkNSColor: NSColor(OrbitPalette.raycastObsidian.fgPrimary),
            inkTag: 1,
            isDark: true,
            highlightQuery: ""
        )
        let fullStr = nsAttr.string as NSString
        let linearRange = fullStr.range(of: "Linear")
        let fileRange = fullStr.range(of: "Stage.swift")
        let agentRange = fullStr.range(of: "reviewer")

        XCTAssertEqual(nsAttr.attribute(.orbitLinkKind, at: linearRange.location, effectiveRange: nil) as? String, "prose")
        XCTAssertEqual(nsAttr.attribute(.orbitLinkTooltip, at: linearRange.location, effectiveRange: nil) as? String, "https://linear.app")
        XCTAssertNotNil(nsAttr.attribute(.underlineStyle, at: linearRange.location, effectiveRange: nil))

        XCTAssertEqual(nsAttr.attribute(.orbitLinkKind, at: fileRange.location, effectiveRange: nil) as? String, "code")
        XCTAssertNotNil(nsAttr.attribute(.orbitInlineCodePill, at: fileRange.location, effectiveRange: nil))
        XCTAssertNil(nsAttr.attribute(.underlineStyle, at: fileRange.location, effectiveRange: nil))
        let fileTip = nsAttr.attribute(.orbitLinkTooltip, at: fileRange.location, effectiveRange: nil) as? String ?? ""
        XCTAssertTrue(fileTip.hasSuffix("Stage.swift#L12-L20"), "Unexpected file tooltip: \(fileTip)")

        XCTAssertEqual(nsAttr.attribute(.orbitLinkKind, at: agentRange.location, effectiveRange: nil) as? String, "agent")
        XCTAssertNotNil(nsAttr.attribute(.underlineStyle, at: agentRange.location, effectiveRange: nil))

        // Mount a real TextKit 1 OrbitInlineLinkTextView and verify exact glyph hit-testing & pointingHand cursor.
        let storage = NSTextStorage()
        let lm = NSLayoutManager()
        storage.addLayoutManager(lm)
        let tc = NSTextContainer(containerSize: NSSize(width: 600, height: CGFloat.greatestFiniteMagnitude))
        tc.lineFragmentPadding = 0
        lm.addTextContainer(tc)
        let tv = OrbitInlineLinkTextView(frame: NSRect(x: 0, y: 0, width: 600, height: 60), textContainer: tc)
        tv.isEditable = false
        tv.isSelectable = true
        tv.textContainerInset = .zero
        tv.linkTextAttributes = [.cursor: NSCursor.pointingHand]
        tv.applyAttributedContent(nsAttr, signature: 42, isDark: true)
        lm.ensureLayout(for: tc)

        XCTAssertEqual(tv.linkTextAttributes?[.cursor] as? NSCursor, NSCursor.pointingHand)
        let linearGlyphRange = lm.glyphRange(forCharacterRange: linearRange, actualCharacterRange: nil)
        let linearRect = lm.boundingRect(forGlyphRange: linearGlyphRange, in: tc)
        let hit = tv.linkHit(at: NSPoint(x: linearRect.midX, y: linearRect.midY))
        XCTAssertEqual(hit?.kind, "prose")
        XCTAssertEqual(hit?.tooltip, "https://linear.app")
        // Empty whitespace far to the right of the line must NOT false-hit the trailing link.
        XCTAssertNil(tv.linkHit(at: NSPoint(x: 590, y: linearRect.midY)))

        // 2b. Live NSHostingView layout regression: OrbitMacStageMarkdownView inside ScrollView + VStack + HStack
        // must wrap horizontally to the reading column width (never collapse to 1-character-per-line width!).
        let longRichSpans: [FfiInlineSpan] = [
            FfiInlineSpan(
                text: "已完成对话页排版优化，详见 ",
                bold: false, italic: false, strikethrough: false, inlineCode: false,
                linkUrl: nil, mathMl: nil, mathUnicode: nil
            ),
            FfiInlineSpan(
                text: "OrbitMacStageMarkdownView.swift",
                bold: false, italic: false, strikethrough: false, inlineCode: true,
                linkUrl: "file:///tmp/OrbitMacStageMarkdownView.swift#L10", mathMl: nil, mathUnicode: nil
            ),
            FfiInlineSpan(
                text: " 以及 Linear 官方设计规范，确保长段落自然换行且短气泡紧贴内容宽度。",
                bold: false, italic: false, strikethrough: false, inlineCode: false,
                linkUrl: nil, mathMl: nil, mathUnicode: nil
            ),
        ]
        let shortRichSpans: [FfiInlineSpan] = [
            FfiInlineSpan(
                text: "查看 ",
                bold: false, italic: false, strikethrough: false, inlineCode: false,
                linkUrl: nil, mathMl: nil, mathUnicode: nil
            ),
            FfiInlineSpan(
                text: "Linear",
                bold: false, italic: false, strikethrough: false, inlineCode: false,
                linkUrl: "https://linear.app", mathMl: nil, mathUnicode: nil
            ),
        ]
        let mdView = ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 12) {
                OrbitMacStageMarkdownView(
                    blocks: [
                        .paragraph(spans: longRichSpans),
                        .listItem(ordered: false, index: 1, checked: nil, depth: 0, spans: longRichSpans),
                        .paragraph(spans: shortRichSpans),
                    ],
                    fallbackText: "",
                    density: .macOSPointerDefault,
                    router: OrbitMacStageActionRouter()
                )
            }
            .frame(maxWidth: 672, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .frame(width: 740, height: 420)
        let layoutHost = NSHostingView(rootView: mdView)
        let layoutWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 740, height: 420),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        layoutWindow.isReleasedWhenClosed = false
        layoutWindow.contentView = layoutHost
        layoutHost.layoutSubtreeIfNeeded()
        try? await Task.sleep(nanoseconds: 100_000_000)
        defer { layoutWindow.close() }

        func collectInlineLinkTextViews(in root: NSView) -> [OrbitInlineLinkTextView] {
            var out: [OrbitInlineLinkTextView] = []
            if let v = root as? OrbitInlineLinkTextView { out.append(v) }
            for sub in root.subviews { out.append(contentsOf: collectInlineLinkTextViews(in: sub)) }
            return out
        }
        let mountedTVs = collectInlineLinkTextViews(in: layoutHost)
        // Layer 1 merges contiguous [paragraph, listItem, paragraph] into one unified native prose NSTextView
        // for seamless cross-paragraph / cross-list selection while preserving wrapping and tight baseline spacing.
        XCTAssertEqual(mountedTVs.count, 1, "Contiguous prose blocks should coalesce into one unified OrbitInlineLinkTextView")
        if let unified = mountedTVs.first {
            XCTAssertTrue(unified.string.contains("已完成对话页排版优化"))
            XCTAssertTrue(unified.string.contains("•\t"))
            XCTAssertTrue(unified.string.contains("Linear"))
            XCTAssertGreaterThan(unified.frame.width, 350, "Long paragraph/list item must NOT collapse to 1-char-wide column")
            XCTAssertLessThan(unified.frame.height, 220, "Merged paragraph + list item + short paragraph must wrap cleanly without phantom vertical drop")
        }

        // Standalone short paragraph must still shrink-wrap tightly to a single line.
        let shortOnlyView = OrbitMacStageMarkdownView(
            blocks: [.paragraph(spans: shortRichSpans)],
            fallbackText: "",
            density: .macOSPointerDefault,
            router: OrbitMacStageActionRouter()
        )
        let shortOnlyHost = NSHostingView(rootView: shortOnlyView)
        shortOnlyHost.sizingOptions = [.intrinsicContentSize]
        let shortOnlySize = shortOnlyHost.fittingSize
        XCTAssertGreaterThan(shortOnlySize.width, 40)
        XCTAssertLessThan(shortOnlySize.width, 200, "Short paragraph should shrink-wrap tightly")
        XCTAssertLessThan(shortOnlySize.height, 40, "Short paragraph should stay single-line")

        // 3. Toast hover pauses auto-dismissal cleanly and resumes upon exit.
        let store = OrbitMacAppStore()
        store.showToast("Archived conversation", style: .info, actionLabel: "Undo", durationSeconds: 1.5)
        XCTAssertNotNil(store.ui.activeToast)
        store.setToastHoverPaused(true)
        XCTAssertTrue(store.isToastHoverPaused)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertNotNil(store.ui.activeToast, "Hovered toast must remain visible while paused")
        store.setToastHoverPaused(false)
        XCTAssertFalse(store.isToastHoverPaused)
        store.dismissToast()
        XCTAssertNil(store.ui.activeToast)

        // 4. Sidebar conversation menu teaches native shortcuts (Rename ⇧⌘R, Pin ⌥⌘P, Archive ⇧⌘E).
        let router = OrbitMacSidebarActionRouter()
        let prefs = OrbitMacWindowPreferences()
        router.bind(
            store: store,
            preferences: prefs,
            structuralIndex: OrbitMacSidebarStructuralIndex(sidebar: nil, hosts: []),
            onNewSession: { _, _ in }
        )
        let rowModel = OrbitSidebarConversationRowModel(
            threadKey: "local::conv-sc",
            hostId: "local",
            agentId: "conv-sc",
            title: "Linear Craft",
            contextLabel: nil,
            isPinned: false,
            isSelected: true,
            isUnread: false,
            isRunning: false,
            isAlertOrActive: false,
            canQuickArchive: true,
            leftGlyph: .none,
            worktreeBranch: nil,
            updatedEpochSec: nil,
            leadingIndent: 0,
            projectId: "proj-1",
            workspaceId: nil,
            scopeKey: "proj-1",
            sectionKind: .unclassified,
            cwd: "/tmp/repo",
            isWorktree: false,
            isProjectGitRepo: true,
            isSubagent: false,
            isRoutedConversation: false,
            isForegroundRunning: false,
            hasUnsentDraft: false,
            isKeyboardFocused: false,
            isGroupedChild: false,
            matchedTitleIndices: nil,
            tooltip: ""
        )
        let menu = OrbitMacSidebarNativeMenuController.shared.buildConversationMenu(model: rowModel, router: router)
        let renameItem = menu.items.first(where: { $0.title == OrbitL10n.tr("Rename") })
        let pinItem = menu.items.first(where: { $0.title == OrbitL10n.tr("Pin") })
        let archiveItem = menu.items.first(where: { $0.title == OrbitL10n.tr("Archive") })
        XCTAssertEqual(renameItem?.keyEquivalent, "r")
        XCTAssertEqual(renameItem?.keyEquivalentModifierMask, [.command, .shift])
        XCTAssertEqual(pinItem?.keyEquivalent, "p")
        XCTAssertEqual(pinItem?.keyEquivalentModifierMask, [.command, .option])
        XCTAssertEqual(archiveItem?.keyEquivalent, "e")
        XCTAssertEqual(archiveItem?.keyEquivalentModifierMask, [.command, .shift])
    }

    @MainActor
    func testSingleLineUserPromptBubbleHugsContentAndInWindowMediaLightboxPresentsWithoutSpawningWindow() {
        // 1. Single-line user prompt bubble must hug its text content width instead of expanding to 80% maxWidth
        // on BOTH the plain-text path and the precomputed Markdown paragraph path, while capping multi-line text.
        let shortText = "然后是这个弹窗中左侧为什么留有这么大的间距"
        let plainPromptItem = FfiTimelineItem.userPrompt(
            seq: 1,
            messageId: "msg-1",
            text: shortText,
            displayText: shortText,
            slashDirective: nil,
            badges: [],
            inferredBadges: [],
            blocks: [],
            timestampMs: nil
        )
        let richPromptItem = FfiTimelineItem.userPrompt(
            seq: 2,
            messageId: "msg-2",
            text: shortText,
            displayText: shortText,
            slashDirective: nil,
            badges: [],
            inferredBadges: [],
            blocks: [
                .paragraph(spans: [
                    FfiInlineSpan(
                        text: shortText,
                        bold: false,
                        italic: false,
                        strikethrough: false,
                        inlineCode: false,
                        linkUrl: nil,
                        mathMl: nil,
                        mathUnicode: nil
                    )
                ])
            ],
            timestampMs: nil
        )
        let longText = String(repeating: "这是一段足够长的多行用户消息内容用于验证最大宽度限制不会超过八成阅读列宽。", count: 3)
        let longPromptItem = FfiTimelineItem.userPrompt(
            seq: 3,
            messageId: "msg-3",
            text: longText,
            displayText: longText,
            slashDirective: nil,
            badges: [],
            inferredBadges: [],
            blocks: [],
            timestampMs: nil
        )
        let density = OrbitPlatformDensity.macOSPointerDefault
        let maxBubbleWidth = density.stageMaxReadingWidth * 0.80
        let router = OrbitMacStageActionRouter()

        func measureRealPillWidth(for item: FfiTimelineItem) -> CGFloat {
            let presentation = OrbitMacStageLogic.extractPromptPresentation(from: item)
            let blocks: [FfiRichBlock] = {
                if case let .userPrompt(_, _, _, _, _, _, _, b, _) = item { return b }
                return []
            }()
            var measuredWidth: CGFloat = 0
            let host = NSHostingView(
                rootView: OrbitMacUserPromptPillView(
                    presentation: presentation,
                    precomputedBlocks: blocks,
                    rawPromptContainsWireScaffolding: false,
                    density: density,
                    highlightQuery: "",
                    router: router,
                    badgeChip: { _ in EmptyView() }
                )
                .background(
                    GeometryReader { geo in
                        Color.clear
                            .onAppear { measuredWidth = geo.size.width }
                            .onChange(of: geo.size.width) { _, w in measuredWidth = w }
                    }
                )
                .frame(maxWidth: maxBubbleWidth, alignment: .trailing)
                .frame(width: 740, alignment: .trailing)
                .environment(\.orbitPalette, .raycastObsidian)
            )
            let probeWindow = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 740, height: 220),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            probeWindow.isReleasedWhenClosed = false
            probeWindow.contentView = host
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.08))
            probeWindow.close()
            return measuredWidth
        }

        let plainWidth = measureRealPillWidth(for: plainPromptItem)
        XCTAssertGreaterThan(plainWidth, 220)
        XCTAssertLessThan(
            plainWidth,
            460,
            "Single-line plain user bubble should hug its content width instead of stretching to 592pt maxWidth (got \(plainWidth))"
        )

        let richWidth = measureRealPillWidth(for: richPromptItem)
        XCTAssertGreaterThan(richWidth, 220)
        XCTAssertLessThan(
            richWidth,
            460,
            "Single-line Markdown user bubble should hug its content width instead of stretching to 592pt maxWidth (got \(richWidth))"
        )

        let longWidth = measureRealPillWidth(for: longPromptItem)
        XCTAssertGreaterThan(longWidth, 460)
        XCTAssertLessThanOrEqual(
            longWidth,
            maxBubbleWidth + 1.0,
            "Multi-line user bubble must remain capped at 80% stage reading width (got \(longWidth))"
        )

        // 2. In-window media lightbox controller presents multi-image gallery without creating any NSWindow.
        let hostWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 740, height: 480),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        hostWindow.isReleasedWhenClosed = false
        defer { hostWindow.close() }

        let beforeWindowCount = NSApp.windows.count
        let lightbox = OrbitMacInWindowMediaLightboxController(hostWindow: hostWindow, onSaveItem: { _, _ in })
        XCTAssertFalse(lightbox.isPresented)

        let img1 = OrbitMacMediaPreviewItem(
            sourcePathOrUrl: "shot1.png",
            resolvedURL: URL(string: "http://127.0.0.1:6868/m/1")!,
            displayTitle: "shot1.png",
            modality: .image,
            mimeType: "image/png",
            hostId: "local",
            cwd: "/tmp"
        )
        let img2 = OrbitMacMediaPreviewItem(
            sourcePathOrUrl: "shot2.png",
            resolvedURL: URL(string: "http://127.0.0.1:6868/m/2")!,
            displayTitle: "shot2.png",
            modality: .image,
            mimeType: "image/png",
            hostId: "local",
            cwd: "/tmp"
        )
        let gallery = OrbitMacMediaPreviewItem(
            sourcePathOrUrl: img2.sourcePathOrUrl,
            resolvedURL: img2.resolvedURL,
            displayTitle: img2.displayTitle,
            modality: .image,
            mimeType: "image/png",
            hostId: "local",
            cwd: "/tmp",
            galleryItems: [img1, img2],
            initialIndex: 1
        )
        lightbox.present(item: gallery)
        XCTAssertTrue(lightbox.isPresented)
        XCTAssertEqual(lightbox.previewState.gallery.count, 2)
        XCTAssertEqual(lightbox.previewState.currentIndex, 1)
        XCTAssertEqual(NSApp.windows.count, beforeWindowCount, "In-window lightbox must never spawn a separate NSWindow")

        lightbox.dismiss()
        XCTAssertFalse(lightbox.isPresented)
        XCTAssertTrue(lightbox.previewState.gallery.isEmpty)
    }

    @MainActor
    func testActiveTurnQueueSteerDispatchGlobalDeliveryModePersistenceAndCrossDeviceUiPrefsSync() async {
        // 1. Global deliveryMode (`steer` / `queue`) MUST survive conversation scope switches and remote drafts.
        let composer = OrbitComposerDomainStore()
        await composer.switchScope(to: "h1::a1")
        composer.text = "draft one"
        composer.applyRemoteDeliveryMode(.steer)
        XCTAssertEqual(composer.deliveryMode, .steer)

        // Switching to a fresh empty scope must NOT reset deliveryMode back to `.queue`.
        await composer.switchScope(to: "h1::a2")
        XCTAssertEqual(composer.deliveryMode, .steer, "Empty scope switch must preserve global steer preference")
        composer.text = "draft two"

        // Switching back to a cached scope saved before switching to `.steer` must still preserve `.steer`.
        await composer.switchScope(to: "h1::a1")
        XCTAssertEqual(composer.text, "draft one")
        XCTAssertEqual(composer.deliveryMode, .steer, "Cached draft must not clobber global deliveryMode")

        // Remote draft sync on active scope must also preserve global deliveryMode.
        composer.applyRemoteDraft(forKey: "h1::a1", text: "remote edit", isFromRemote: true)
        XCTAssertEqual(composer.text, "remote edit")
        XCTAssertEqual(composer.deliveryMode, .steer)

        // 2. Canonical prompt dispatch mode matches Tauri's `resolvePromptDispatchMode` matrix.
        XCTAssertEqual(
            OrbitMacComposerLogic.resolvePromptDispatchMode(
                isForegroundRunning: false,
                isAwaitingPermission: false,
                isPersonalRouter: false,
                supportsServerQueue: true,
                wantsSteer: true
            ),
            .sendIdle
        )
        XCTAssertEqual(
            OrbitMacComposerLogic.resolvePromptDispatchMode(
                isForegroundRunning: true,
                isAwaitingPermission: false,
                isPersonalRouter: false,
                supportsServerQueue: true,
                wantsSteer: false
            ),
            .enqueueServer
        )
        XCTAssertEqual(
            OrbitMacComposerLogic.resolvePromptDispatchMode(
                isForegroundRunning: true,
                isAwaitingPermission: false,
                isPersonalRouter: false,
                supportsServerQueue: false,
                wantsSteer: false
            ),
            .sendQueueFallback
        )
        XCTAssertEqual(
            OrbitMacComposerLogic.resolvePromptDispatchMode(
                isForegroundRunning: true,
                isAwaitingPermission: false,
                isPersonalRouter: false,
                supportsServerQueue: true,
                wantsSteer: true
            ),
            .steer
        )
        // Option A invariant: awaiting permission MUST queue even when steer is selected.
        XCTAssertEqual(
            OrbitMacComposerLogic.resolvePromptDispatchMode(
                isForegroundRunning: true,
                isAwaitingPermission: true,
                isPersonalRouter: false,
                supportsServerQueue: true,
                wantsSteer: true
            ),
            .enqueueServer
        )
        // Personal Router invariant: busy Personal Agent follow-ups always queue non-destructively.
        XCTAssertEqual(
            OrbitMacComposerLogic.resolvePromptDispatchMode(
                isForegroundRunning: true,
                isAwaitingPermission: false,
                isPersonalRouter: true,
                supportsServerQueue: true,
                wantsSteer: true
            ),
            .enqueueServer
        )

        // 3. Cross-device UI preferences seed payload & remote reconciliation.
        let store = OrbitMacAppStore()
        let testDefaults = UserDefaults(suiteName: "orbit.test.sync.\(UUID().uuidString)")!
        let prefs = OrbitMacWindowPreferences(defaults: testDefaults)
        prefs.appearanceMode = .dark
        prefs.sendOnEnter = false
        prefs.stepDisplayMode = .alwaysCollapsed
        prefs.defaultUseWorktree = true
        prefs.worktreeBranchPrefix = "feat/"
        store.windowPreferences = prefs
        store.composer.applyRemoteDeliveryMode(.steer)
        store.draftMode = .auto
        store.draftProvider = .codex
        store.draftModelsByProvider[.codex] = "gpt-5.4"
        store.draftEffortsByProvider[.codex] = .high
        store.draftFastModeByProvider[.codex] = true
        store.sidebarPrefs.paLastVisitMsByHost["h1"] = 1_700_000_123

        let seed = store.buildLocalUiPreferencesSeedPayload()
        XCTAssertEqual(seed["active_turn_send_behavior"] as? String, "steer")
        XCTAssertEqual(seed["default_session_mode"] as? String, "auto")
        XCTAssertNil(seed["default_permission_mode"], "Must use canonical wire key default_session_mode")
        XCTAssertEqual(seed["default_provider"] as? String, "codex")
        XCTAssertEqual(seed["theme_mode"] as? String, "dark")
        XCTAssertEqual(seed["enter_to_send"] as? Bool, false)
        XCTAssertEqual(seed["step_display_mode"] as? String, "always_collapsed")
        XCTAssertEqual(seed["default_use_worktree"] as? Bool, true)
        XCTAssertEqual(seed["worktree_branch_prefix"] as? String, "feat/")
        XCTAssertNotNil(seed["notify_on_approval"])
        XCTAssertNotNil(seed["notify_quiet_start_hour"])

        // Remote update after live draft hydration must STILL converge default_session_mode and clear reset models.
        store.applyRemoteDraftConfig(
            FfiComposerDraftConfig(
                provider: .codex,
                acpAgentId: nil,
                model: "gpt-5.4",
                effort: .high,
                fastMode: true,
                mode: .acceptEdits
            )
        )
        let remotePrefs = FfiClientUiPreferences(
            revision: 5,
            updatedAtMs: 1_700_000_999,
            sidebarSortMode: .alphabetical,
            sidebarFilterMode: .all,
            collapsedProjectIds: [],
            collapsedWorkspaceIds: [],
            hiddenProjectKeys: [],
            threadManualOrder: [:],
            activeTurnSendBehavior: .queue,
            stepDisplayMode: .alwaysExpanded,
            coalesceExploration: false,
            defaultSessionMode: "full_access",
            defaultProvider: "claude_code",
            defaultModelByProvider: ["claude_code": "claude-opus-4-6"],
            defaultEffortByProvider: [:],
            defaultFastModeByProvider: ["claude_code": false],
            defaultUseWorktree: false,
            worktreeBranchPrefix: "orbit/",
            themeMode: "light",
            locale: "zh-CN",
            enterToSend: true,
            notifyOnApproval: true,
            notifyOnTurnComplete: false,
            notifyOnAgentError: true,
            notifyOnGoalFinished: true,
            notifySoundEnabled: true,
            notifyQuietHoursEnabled: true,
            notifyQuietStartHour: 23,
            notifyQuietEndHour: 7,
            paLastVisitMs: ["h1": 1_700_000_500, "h2": 1_700_000_800],
            dismissedGoalIds: ["g-1"]
        )
        store.applyExtendedUiPreferences(remotePrefs, rawJson: "{}")
        store.applyComposerUiPreferences(remotePrefs)

        XCTAssertEqual(store.composer.deliveryMode, .queue)
        XCTAssertEqual(store.draftMode, .fullAccess, "Remote default_session_mode must converge even after live draft hydration")
        XCTAssertEqual(store.draftProvider, .claudeCode)
        XCTAssertEqual(store.draftModel, "claude-opus-4-6")
        XCTAssertNil(store.draftModelsByProvider[.codex], "Cleared provider models on remote must be removed locally")
        XCTAssertNil(store.draftEffortsByProvider[.codex], "Cleared provider efforts on remote must be removed locally")
        XCTAssertEqual(store.sidebarPrefs.paLastVisitMsByHost["h1"], 1_700_000_500)
        XCTAssertEqual(store.sidebarPrefs.paLastVisitMsByHost["h2"], 1_700_000_800)
        XCTAssertEqual(store.sidebarPrefs.paLastVisitMs, 1_700_000_800)
        XCTAssertEqual(prefs.appearanceMode, .light)
        XCTAssertEqual(prefs.sendOnEnter, true)
        XCTAssertEqual(prefs.stepDisplayMode, .alwaysExpanded)
        XCTAssertEqual(prefs.defaultUseWorktree, false)
        XCTAssertEqual(prefs.worktreeBranchPrefix, "orbit/")
    }

    @MainActor
    func testStepFoldLiveContinuityNoMidTurnFlickerOptimisticAnchorPromotionAndStepDisplayModes() {
        let counts = FfiTurnWorkCounts(
            editedFileCount: 0,
            createdFileCount: 0,
            commandCount: 0,
            readFileCount: 1,
            searchCount: 0,
            subagentCount: 0,
            mcpServerCount: 0,
            otherToolCount: 0,
            thoughtCount: 1,
            narrationCount: 0,
            actionSteps: 1,
            totalSteps: 2,
            failedCount: 0,
            deniedCount: 0,
            unrecoveredFailureCount: 0,
            additions: 0,
            deletions: 0
        )
        let summary = FfiWorkSummaryResult(
            counts: counts,
            label: "Read 1 file",
            liveLabel: "Working…",
            liveDetail: nil,
            labelIncludesFailure: false
        )
        let runningTool = FfiTimelineItem.toolCall(
            seq: 2,
            callId: "c1",
            status: .running,
            summaryTitle: "Read file",
            previewBody: nil,
            detail: .fileRead(path: "main.swift", startLine: nil, endLine: nil),
            stepDescriptor: nil,
            diffFiles: [],
            timestampMs: 1_700_000_002
        )
        let completedTool = FfiTimelineItem.toolCall(
            seq: 3,
            callId: "c2",
            status: .completed,
            summaryTitle: "Read file",
            previewBody: nil,
            detail: .fileRead(path: "main.swift", startLine: nil, endLine: nil),
            stepDescriptor: nil,
            diffFiles: [],
            timestampMs: 1_700_000_003
        )
        let failedTool1 = FfiTimelineItem.toolCall(
            seq: 1,
            callId: "f1",
            status: .failed,
            summaryTitle: "Bash",
            previewBody: "err1",
            detail: .shell(command: "false", cwd: "/tmp", exitCode: 1, outputPreview: "err1"),
            stepDescriptor: nil,
            diffFiles: [],
            timestampMs: 1_700_000_001
        )
        let failedTool2 = FfiTimelineItem.toolCall(
            seq: 4,
            callId: "f2",
            status: .failed,
            summaryTitle: "Bash",
            previewBody: "err2",
            detail: .shell(command: "false", cwd: "/tmp", exitCode: 1, outputPreview: "err2"),
            stepDescriptor: nil,
            diffFiles: [],
            timestampMs: 1_700_000_004
        )

        // 1. Mid-turn between tools (`hasRunningStep == false`, `hasFollowingContent == false`):
        //    `resolveNeedsTrailingActivity` MUST stay `false` so `isTrailingLatest` never flaps
        //    and the active step group NEVER expands then immediately collapses mid-turn!
        let trailingStepBetweenTools = FfiTurnLiveSegment.stepGroup(
            key: "sg_live",
            firstSeq: 2,
            items: [completedTool],
            summary: summary,
            thoughtDurationMs: nil,
            workDurationMs: nil,
            startedAtMs: 1_700_000_002,
            latestActivityMs: 1_700_000_003,
            hasFollowingContent: false,
            hasRunningStep: false,
            workOrdinal: 0,
            foldHint: nil
        )
        XCTAssertFalse(
            OrbitMacStageLogic.resolveNeedsTrailingActivity(
                isTurnActive: true,
                isWaitingOnlyOnBackgroundTasks: false,
                lastSegment: trailingStepBetweenTools
            ),
            "Trailing step group between tool calls must own live activity instead of spawning trailing spinner and collapsing fold"
        )
        let trailingStepWithRunningTool = FfiTurnLiveSegment.stepGroup(
            key: "sg_live",
            firstSeq: 2,
            items: [runningTool],
            summary: summary,
            thoughtDurationMs: nil,
            workDurationMs: nil,
            startedAtMs: 1_700_000_002,
            latestActivityMs: 1_700_000_003,
            hasFollowingContent: false,
            hasRunningStep: true,
            workOrdinal: 0,
            foldHint: nil
        )
        XCTAssertFalse(
            OrbitMacStageLogic.resolveNeedsTrailingActivity(
                isTurnActive: true,
                isWaitingOnlyOnBackgroundTasks: false,
                lastSegment: trailingStepWithRunningTool
            )
        )
        // Empty turn or finalized assistant message while active SHOULD show trailing activity.
        XCTAssertTrue(
            OrbitMacStageLogic.resolveNeedsTrailingActivity(
                isTurnActive: true,
                isWaitingOnlyOnBackgroundTasks: false,
                lastSegment: nil
            )
        )
        let settledReply = FfiTurnLiveSegment.assistantMessage(
            key: "am1",
            item: .assistantMessage(seq: 5, itemId: "m1", text: "hi", streaming: false, blocks: [], timestampMs: 1_700_000_005)
        )
        XCTAssertTrue(
            OrbitMacStageLogic.resolveNeedsTrailingActivity(
                isTurnActive: true,
                isWaitingOnlyOnBackgroundTasks: false,
                lastSegment: settledReply
            )
        )
        let streamingReply = FfiTurnLiveSegment.assistantMessage(
            key: "am2",
            item: .assistantMessage(seq: 6, itemId: "m2", text: "hi", streaming: true, blocks: [], timestampMs: 1_700_000_006)
        )
        XCTAssertFalse(
            OrbitMacStageLogic.resolveNeedsTrailingActivity(
                isTurnActive: true,
                isWaitingOnlyOnBackgroundTasks: false,
                lastSegment: streamingReply
            )
        )

        // 2. Optimistic `anchorSeq: 0 -> 42` promotion stays in the SAME scope (zero fold snap/reset),
        //    whereas a real rewind (`42 -> 99`) or turn change starts a fresh scope.
        let promoted = OrbitMacStageLogic.resolveDisclosureScopeTransition(
            previousStructuralKey: "ag1::t3::w0",
            previousConfirmedAnchorSeq: 0,
            nextStructuralKey: "ag1::t3::w0",
            nextAnchorSeq: 42
        )
        XCTAssertTrue(promoted.isSameScope)
        XCTAssertEqual(promoted.nextConfirmedAnchorSeq, 42)

        let rewound = OrbitMacStageLogic.resolveDisclosureScopeTransition(
            previousStructuralKey: "ag1::t3::w0",
            previousConfirmedAnchorSeq: 42,
            nextStructuralKey: "ag1::t3::w0",
            nextAnchorSeq: 99
        )
        XCTAssertFalse(rewound.isSameScope)
        XCTAssertEqual(rewound.nextConfirmedAnchorSeq, 99)

        let switchedTurn = OrbitMacStageLogic.resolveDisclosureScopeTransition(
            previousStructuralKey: "ag1::t3::w0",
            previousConfirmedAnchorSeq: 42,
            nextStructuralKey: "ag1::t4::w0",
            nextAnchorSeq: 42
        )
        XCTAssertFalse(switchedTurn.isSameScope)

        // 3. Trailing unrecovered failure start index skips earlier recovered failures.
        let recoveredThenFailed = [failedTool1, completedTool, failedTool2]
        XCTAssertEqual(
            OrbitMacStageLogic.findTrailingUnrecoveredFailureStartIndex(items: recoveredThenFailed, foldHint: nil),
            2
        )
        let allRecovered = [failedTool1, completedTool]
        XCTAssertEqual(
            OrbitMacStageLogic.findTrailingUnrecoveredFailureStartIndex(items: allRecovered, foldHint: nil),
            2
        )

        // 4. All three StepDisplayMode defaults align with Tauri (`always_collapsed`, `expand_active`, `always_expanded`).
        XCTAssertFalse(OrbitMacDisclosureCoordinator.defaultExpanded(mode: .alwaysCollapsed, isWorkActive: true, autoOpenForError: false))
        XCTAssertTrue(OrbitMacDisclosureCoordinator.defaultExpanded(mode: .alwaysCollapsed, isWorkActive: false, autoOpenForError: true))
        XCTAssertTrue(OrbitMacDisclosureCoordinator.defaultExpanded(mode: .expandActive, isWorkActive: true, autoOpenForError: false))
        XCTAssertFalse(OrbitMacDisclosureCoordinator.defaultExpanded(mode: .expandActive, isWorkActive: false, autoOpenForError: false))
        XCTAssertTrue(OrbitMacDisclosureCoordinator.defaultExpanded(mode: .expandActive, isWorkActive: false, autoOpenForError: true))
        XCTAssertTrue(OrbitMacDisclosureCoordinator.defaultExpanded(mode: .alwaysExpanded, isWorkActive: false, autoOpenForError: false))
        XCTAssertTrue(OrbitMacDisclosureCoordinator.defaultExpanded(mode: .alwaysExpanded, isWorkActive: true, autoOpenForError: false))
    }

    @MainActor
    func testStepDisclosureStaleReattachActiveTurnKeyHandoffAndWrappedInlineCodePills() throws {
        // 1. `isTurnLiveActive` honors Rust SSOT `activeTurnKey` & keeps turns active while awaiting permission/questions.
        XCTAssertTrue(
            OrbitMacStageLogic.isTurnLiveActive(
                turnKey: "t-latest",
                isLastTurn: true,
                activeTurnKey: "t-latest",
                isForegroundRunning: false,
                isAwaitingPermission: false,
                hasPendingDecisions: false
            )
        )
        XCTAssertFalse(
            OrbitMacStageLogic.isTurnLiveActive(
                turnKey: "t-old",
                isLastTurn: false,
                activeTurnKey: "t-latest",
                isForegroundRunning: true,
                isAwaitingPermission: false,
                hasPendingDecisions: false
            )
        )
        XCTAssertTrue(
            OrbitMacStageLogic.isTurnLiveActive(
                turnKey: "t-latest",
                isLastTurn: true,
                activeTurnKey: nil,
                isForegroundRunning: false,
                isAwaitingPermission: true,
                hasPendingDecisions: false
            ),
            "AwaitingPermission fallback must keep the latest turn active so step disclosures do not collapse"
        )
        XCTAssertFalse(
            OrbitMacStageLogic.isTurnLiveActive(
                turnKey: "t-latest",
                isLastTurn: true,
                activeTurnKey: nil,
                isForegroundRunning: false,
                isAwaitingPermission: false,
                hasPendingDecisions: false
            )
        )

        // 2. Re-attaching a cached stale `OrbitStageStore` synchronously reconciles settled fleet status
        //    and sets `isAwaitingStaleRefresh` until the authoritative delta arrives.
        let scope = OrbitSessionScopeKey(hostId: "local", agentId: "ag-stale-reattach")
        let stageStore = OrbitStageStore(scope: scope)
        let runningCard = FfiAgentCard(
            agentId: scope.agentId,
            workspaceId: "ws1",
            cwd: "/Users/jess/Code/orbit",
            title: "Stale Reattach",
            provider: .claudeCode,
            providerLabel: "Claude Code",
            model: "claude-sonnet-4-6",
            effort: .medium,
            fastMode: false,
            mode: .acceptEdits,
            statusLabel: "Working",
            isRunning: true,
            hasBackgroundTasks: false,
            hasArmedTimers: false,
            hasRunningSubagents: false,
            hasPendingAsyncWork: false,
            isAwaitingPermission: false,
            parentAgentId: nil,
            parentHostId: nil,
            archivedAtRfc3339: nil,
            handle: nil,
            clusterSuggestion: nil,
            worktreeBranch: nil,
            taskSummary: nil,
            forkedFromAgentId: nil,
            forkedAtSeq: nil,
            acpAgentId: nil,
            attentionLabel: nil,
            latestSeq: 10,
            createdAtRfc3339: nil,
            lastHumanPromptAtRfc3339: nil,
            updatedAtRfc3339: "2026-12-21T14:00:00Z",
            isPinned: false,
            seenSeq: 10,
            isUnread: false,
            queuedPrompts: [],
            labels: [:],
            isPersonalRouter: false,
            isForegroundRunning: true
        )
        var settledCard = runningCard
        settledCard.statusLabel = "Idle"
        settledCard.isRunning = false
        settledCard.isForegroundRunning = false
        settledCard.latestSeq = 18

        let emptyInsights = FfiSessionInsights(
            touchedFiles: [],
            backgroundTasks: [],
            subagents: [],
            detectedLocalUrls: []
        )
        let runningDelta = FfiAgentStageDelta(
            revision: 1,
            hostId: scope.hostId,
            agent: runningCard,
            replaceFromTurnIndex: 0,
            changedTurns: [],
            totalTurnCount: 0,
            pendingPermissions: [],
            pendingQuestions: [],
            sessionTurnDiffs: [],
            insights: emptyInsights,
            latestSeq: 10,
            reset: true,
            auxRevision: 1,
            auxUnchanged: false,
            windowStartTurnIndex: 0,
            hasOlderTurns: false,
            oldestLoadedSeq: 0,
            hasOlderHistory: false,
            activeTurnKey: "turn-0",
            pendingPlanApproval: nil
        )
        XCTAssertTrue(stageStore.applyDelta(runningDelta, isFullRead: true))
        XCTAssertEqual(stageStore.activeTurnKey, "turn-0")
        XCTAssertTrue(stageStore.agentCard?.isForegroundRunning == true)
        XCTAssertFalse(stageStore.isAwaitingStaleRefresh)

        stageStore.prepareForReattach(latestKnownAgentCard: settledCard)
        XCTAssertTrue(stageStore.isAwaitingStaleRefresh)
        XCTAssertEqual(stageStore.agentCard?.isForegroundRunning, false)
        XCTAssertNil(stageStore.activeTurnKey)

        let settledDelta = FfiAgentStageDelta(
            revision: 2,
            hostId: scope.hostId,
            agent: settledCard,
            replaceFromTurnIndex: 0,
            changedTurns: [],
            totalTurnCount: 0,
            pendingPermissions: [],
            pendingQuestions: [],
            sessionTurnDiffs: [],
            insights: emptyInsights,
            latestSeq: 18,
            reset: false,
            auxRevision: 1,
            auxUnchanged: true,
            windowStartTurnIndex: 0,
            hasOlderTurns: false,
            oldestLoadedSeq: 0,
            hasOlderHistory: false,
            activeTurnKey: nil,
            pendingPlanApproval: nil
        )
        XCTAssertTrue(stageStore.applyDelta(settledDelta))
        XCTAssertFalse(stageStore.isAwaitingStaleRefresh)

        // 3. `OrbitMacTurnWorkedDisclosure` inherits manual expansion from merged source StepGroup (`workOrdinal = 0`).
        let handoffAgent = "ag-worked-handoff-\(UUID().uuidString)"
        OrbitMacDisclosureCoordinator.shared.set(
            agentId: handoffAgent,
            turnIndex: 3,
            workOrdinal: 0,
            anchorSeq: 42,
            expanded: true
        )
        XCTAssertEqual(
            OrbitMacTurnWorkedDisclosure.resolveSavedExpansion(
                agentId: handoffAgent,
                turnIndex: 3,
                anchorSeq: 42,
                mergedWorkOrdinals: [0],
                touchLRU: false
            ),
            true,
            "Settling into Worked-for disclosure must inherit user's manual expansion on workOrdinal=0"
        )
        OrbitMacDisclosureCoordinator.shared.set(
            agentId: handoffAgent,
            turnIndex: 3,
            workOrdinal: -1,
            anchorSeq: 42,
            expanded: false
        )
        XCTAssertEqual(
            OrbitMacTurnWorkedDisclosure.resolveSavedExpansion(
                agentId: handoffAgent,
                turnIndex: 3,
                anchorSeq: 42,
                mergedWorkOrdinals: [0],
                touchLRU: false
            ),
            false,
            "Explicit toggle on Worked-for header (-1) takes precedence over inherited workOrdinal=0"
        )

        // 4. Wrapped inline-code pills inside a bulleted list preserve `headIndent` on continuation lines
        //    and hug glyph bounds instead of bleeding left into the bullet margin or stretching right.
        let storage = NSTextStorage()
        let lm = NSLayoutManager()
        let tc = NSTextContainer(size: NSSize(width: 220, height: 1000))
        tc.lineFragmentPadding = 0
        lm.addTextContainer(tc)
        storage.addLayoutManager(lm)

        let headIndent: CGFloat = 20.0
        let para = NSMutableParagraphStyle()
        para.firstLineHeadIndent = 0
        para.headIndent = headIndent
        para.tabStops = [NSTextTab(textAlignment: .left, location: headIndent)]
        para.lineBreakMode = .byWordWrapping

        let doc = NSMutableAttributedString(
            string: "•\t前面有一些很长的中文文字然后 ",
            attributes: [.font: NSFont.systemFont(ofSize: 15), .paragraphStyle: para]
        )
        let codeStart = doc.length
        doc.append(
            NSAttributedString(
                string: "image.size = NSSize(width: 18, height: 18)",
                attributes: [.font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular), .paragraphStyle: para]
            )
        )
        let codeCharRange = NSRange(location: codeStart, length: doc.length - codeStart)
        doc.append(
            NSAttributedString(
                string: " 后面文字",
                attributes: [.font: NSFont.systemFont(ofSize: 15), .paragraphStyle: para]
            )
        )
        storage.setAttributedString(doc)
        lm.ensureLayout(for: tc)

        let codeGlyphRange = lm.glyphRange(forCharacterRange: codeCharRange, actualCharacterRange: nil)
        let pillRects = OrbitInlineCodePillLayout.pillRects(
            in: lm,
            textContainer: tc,
            textStorage: storage,
            glyphRange: codeGlyphRange,
            origin: .zero
        )
        XCTAssertGreaterThanOrEqual(pillRects.count, 2, "Wrapped inline code must split into per-line pill rects")
        for (idx, rect) in pillRects.enumerated() where idx > 0 {
            XCTAssertGreaterThanOrEqual(
                rect.minX,
                headIndent - 2.5,
                "Wrapped continuation line \(idx) must respect list headIndent (\(headIndent)) instead of bleeding to x=0"
            )
        }
        XCTAssertLessThan(
            pillRects[0].maxX,
            tc.size.width - 10.0,
            "First wrapped line pill must hug its glyphs instead of stretching to the container right edge"
        )
    }

    @MainActor
    func testStageActivityWaveUnifiesBackgroundWorkApprovalsDirectSubagentJumpAndOverviewRestraint() throws {
        let priorLanguage = OrbitLocalizationState.shared.preferredLanguage
        defer { OrbitLocalizationState.shared.setLanguage(priorLanguage) }
        OrbitLocalizationState.shared.setLanguage("en")

        let completedSub = OrbitOverviewSubagentItem(
            id: "sub-done",
            hostId: "local",
            hostName: nil,
            childAgentId: "c-done",
            title: "Finished Explorer",
            role: "explorer",
            provider: .claudeCode,
            model: "sonnet",
            status: .completed,
            isManaged: true,
            updatedAtMs: 1_000
        )
        let queuedShell = FfiSessionBackgroundTask(
            id: "bg-shell-queued",
            kind: .shell,
            title: "cargo test",
            subtitle: "queued",
            status: .queued,
            startedAtMs: 1_000,
            command: "cargo test",
            outputPreview: nil,
            logPath: nil
        )

        // 1. Settled subagents and non-running queued shells return nil (0pt chrome).
        XCTAssertNil(
            OrbitMacStageOverviewLogic.resolveActivityWave(
                isForegroundRunning: false,
                subagents: [completedSub],
                backgroundTasks: [queuedShell],
                armedTimers: [],
                activeGoal: nil
            )
        )

        let runningSub = OrbitOverviewSubagentItem(
            id: "sub-run",
            hostId: "local",
            hostName: nil,
            childAgentId: "c-run",
            title: "Codebase Researcher",
            role: "researcher",
            provider: .claudeCode,
            model: "sonnet",
            status: .running,
            isManaged: true,
            updatedAtMs: 2_000
        )
        let awaitingSub = OrbitOverviewSubagentItem(
            id: "sub-wait",
            hostId: "local",
            hostName: nil,
            childAgentId: "c-wait",
            title: "Migration Runner",
            role: "runner",
            provider: .codex,
            model: "gpt-5.4",
            status: .awaitingPermission,
            isManaged: true,
            updatedAtMs: 3_000
        )
        let runningShell = FfiSessionBackgroundTask(
            id: "bg-shell-run",
            kind: .shell,
            title: "xcodebuild test",
            subtitle: "running",
            status: .running,
            startedAtMs: 2_500,
            command: "xcodebuild test",
            outputPreview: "Compiling...",
            logPath: "/tmp/build.log"
        )

        // 2. While foreground runs, routine background work stays hidden; blocking approval surfaces immediately.
        XCTAssertNil(
            OrbitMacStageOverviewLogic.resolveActivityWave(
                isForegroundRunning: true,
                subagents: [runningSub],
                backgroundTasks: [runningShell],
                armedTimers: [],
                activeGoal: nil
            )
        )
        let liveApprovalWave = try XCTUnwrap(
            OrbitMacStageOverviewLogic.resolveActivityWave(
                isForegroundRunning: true,
                subagents: [runningSub, awaitingSub],
                backgroundTasks: [runningShell],
                armedTimers: [],
                activeGoal: nil
            )
        )
        XCTAssertTrue(liveApprovalWave.hasApprovalAlert)
        XCTAssertEqual(liveApprovalWave.directSubagent?.id, awaitingSub.id)
        XCTAssertEqual(
            OrbitMacStageOverviewLogic.resolveActivityWaveTapAction(model: liveApprovalWave, isOverviewVisible: true),
            .openSubagent(awaitingSub),
            "Blocking approval must stay directly actionable even when Overview is already open"
        )

        // 3. Idle foreground with mixed active work orders approval before running subagents & shells.
        let combinedWave = try XCTUnwrap(
            OrbitMacStageOverviewLogic.resolveActivityWave(
                isForegroundRunning: false,
                subagents: [completedSub, runningSub, awaitingSub],
                backgroundTasks: [queuedShell, runningShell],
                armedTimers: [],
                activeGoal: nil
            )
        )
        XCTAssertEqual(
            combinedWave.headline,
            "1 subagent needs approval · 1 subagent working · 1 background task running"
        )
        XCTAssertEqual(combinedWave.detail, "Migration Runner")
        XCTAssertEqual(combinedWave.directSubagent?.id, awaitingSub.id)

        // 4. Shell-only wave has no noisy fallback text, stays passive when Overview is open,
        //    and jumps straight to Overview `.tasks` when Overview is hidden.
        let shellWave = try XCTUnwrap(
            OrbitMacStageOverviewLogic.resolveActivityWave(
                isForegroundRunning: false,
                subagents: [completedSub],
                backgroundTasks: [runningShell],
                armedTimers: [],
                activeGoal: nil
            )
        )
        XCTAssertEqual(shellWave.headline, "1 background task running")
        XCTAssertEqual(shellWave.detail, "xcodebuild test")
        XCTAssertNil(shellWave.directSubagent)
        XCTAssertEqual(
            OrbitMacStageOverviewLogic.resolveActivityWaveTapAction(model: shellWave, isOverviewVisible: true),
            .none
        )
        XCTAssertEqual(
            OrbitMacStageOverviewLogic.resolveActivityWaveTapAction(model: shellWave, isOverviewVisible: false),
            .openOverviewSection(.tasks)
        )

        let untitledShell = FfiSessionBackgroundTask(
            id: "bg-shell-blank",
            kind: .shell,
            title: "",
            subtitle: "",
            status: .running,
            startedAtMs: 2_500,
            command: nil,
            outputPreview: nil,
            logPath: nil
        )
        let untitledWave = try XCTUnwrap(
            OrbitMacStageOverviewLogic.resolveActivityWave(
                isForegroundRunning: false,
                subagents: [],
                backgroundTasks: [untitledShell],
                armedTimers: [],
                activeGoal: nil
            )
        )
        XCTAssertNil(untitledWave.detail, "Wave must never inject noisy 'Open Overview for live status' placeholder copy")
    }

    @MainActor
    func testComposerClipboardImagePasteQueuedLiveSwapMathAndQueuedImageRestore() throws {
        // 1. Composer clipboard image detection & format extraction (using isolated scratch pasteboards
        //    so unit tests never touch the user's real NSPasteboard.general).
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        // 1a. PNG-only clipboard enables paste and extracts direct PNG bytes.
        let fakePng = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02])
        pb.clearContents()
        pb.setData(fakePng, forType: .png)
        XCTAssertTrue(OrbitMacComposerTextView.canPasteImageOrFiles(from: pb))
        if case let .imageBytes(data, filename, needsPngConversion) = OrbitMacComposerTextView.inspectClipboardImageOrFiles(from: pb) {
            XCTAssertEqual(data, fakePng)
            XCTAssertTrue(filename.hasSuffix(".png"))
            XCTAssertFalse(needsPngConversion)
        } else {
            XCTFail("Expected PNG imageBytes payload")
        }

        // 1b. JPEG-only clipboard extracts direct JPG bytes.
        let fakeJpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])
        pb.clearContents()
        pb.setData(fakeJpeg, forType: NSPasteboard.PasteboardType("public.jpeg"))
        XCTAssertTrue(OrbitMacComposerTextView.canPasteImageOrFiles(from: pb))
        if case let .imageBytes(data, filename, needsPngConversion) = OrbitMacComposerTextView.inspectClipboardImageOrFiles(from: pb) {
            XCTAssertEqual(data, fakeJpeg)
            XCTAssertTrue(filename.hasSuffix(".jpg"))
            XCTAssertFalse(needsPngConversion)
        } else {
            XCTFail("Expected JPEG imageBytes payload")
        }

        // 1c. Finder-style copy containing BOTH a real local file URL AND a `.tiff` icon MUST prefer
        //     `.fileURLs` so the full-resolution file is attached instead of Finder's thumbnail icon.
        let tempImgURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbit-test-paste-\(UUID().uuidString).png")
        try fakePng.write(to: tempImgURL)
        defer { try? FileManager.default.removeItem(at: tempImgURL) }

        pb.clearContents()
        pb.writeObjects([tempImgURL as NSURL])
        pb.setData(Data([0x49, 0x49, 0x2A, 0x00]), forType: .tiff)
        if case let .fileURLs(urls) = OrbitMacComposerTextView.inspectClipboardImageOrFiles(from: pb) {
            XCTAssertEqual(urls.map(\.standardizedFileURL), [tempImgURL.standardizedFileURL])
        } else {
            XCTFail("Expected local fileURLs payload to take priority over Finder TIFF icon")
        }

        // 1d. Spreadsheet/rich-text copy (`.rtf` + plain text + `.tiff` preview) preserves plain-text paste.
        pb.clearContents()
        pb.setString("ColA\tColB\n1\t2", forType: .string)
        pb.setData(Data("{\\rtf1 ColA}".utf8), forType: .rtf)
        pb.setData(Data([0x49, 0x49, 0x2A, 0x00]), forType: .tiff)
        XCTAssertNil(OrbitMacComposerTextView.inspectClipboardImageOrFiles(from: pb))

        // 1e. Pure TIFF-only image copy (no RTF/plain text) converts via PNG path.
        pb.clearContents()
        pb.setData(Data([0x49, 0x49, 0x2A, 0x00, 0x08]), forType: .tiff)
        if case let .imageBytes(_, filename, needsPngConversion) = OrbitMacComposerTextView.inspectClipboardImageOrFiles(from: pb) {
            XCTAssertTrue(filename.hasSuffix(".png"))
            XCTAssertTrue(needsPngConversion)
        } else {
            XCTFail("Expected TIFF imageBytes payload requiring PNG conversion")
        }

        // 2. Plan-A live-swap queued prompt reorder math.
        let pitch = OrbitMacQueuedReorderMath.rowPitch // 30pt (28 + 2)
        // Single queued prompt cannot drag or shift.
        XCTAssertEqual(OrbitMacQueuedReorderMath.clampDelta(45, fromIndex: 0, count: 1), 0)
        XCTAssertEqual(OrbitMacQueuedReorderMath.targetIndex(fromIndex: 0, translationY: 45, count: 1), 0)
        XCTAssertEqual(OrbitMacQueuedReorderMath.neighborOffset(index: 0, fromIndex: 0, overIndex: 0), 0)

        // Multi-item drag down from index 0 across 3 items: crosses slot 1 at +15pt, slot 2 at +45pt.
        XCTAssertEqual(OrbitMacQueuedReorderMath.targetIndex(fromIndex: 0, translationY: 14, count: 3), 0)
        XCTAssertEqual(OrbitMacQueuedReorderMath.targetIndex(fromIndex: 0, translationY: 16, count: 3), 1)
        XCTAssertEqual(OrbitMacQueuedReorderMath.neighborOffset(index: 1, fromIndex: 0, overIndex: 1), -pitch)
        XCTAssertEqual(OrbitMacQueuedReorderMath.neighborOffset(index: 2, fromIndex: 0, overIndex: 1), 0)
        XCTAssertEqual(OrbitMacQueuedReorderMath.targetIndex(fromIndex: 0, translationY: 46, count: 3), 2)
        XCTAssertEqual(OrbitMacQueuedReorderMath.clampDelta(120, fromIndex: 0, count: 3), pitch * 2)
        XCTAssertEqual(OrbitMacQueuedReorderMath.neighborOffset(index: 1, fromIndex: 0, overIndex: 2), -pitch)
        XCTAssertEqual(OrbitMacQueuedReorderMath.neighborOffset(index: 2, fromIndex: 0, overIndex: 2), -pitch)

        // Multi-item drag up from index 2 across 3 items.
        XCTAssertEqual(OrbitMacQueuedReorderMath.targetIndex(fromIndex: 2, translationY: -16, count: 3), 1)
        XCTAssertEqual(OrbitMacQueuedReorderMath.neighborOffset(index: 1, fromIndex: 2, overIndex: 1), pitch)
        XCTAssertEqual(OrbitMacQueuedReorderMath.neighborOffset(index: 0, fromIndex: 2, overIndex: 1), 0)
        XCTAssertEqual(OrbitMacQueuedReorderMath.clampDelta(-120, fromIndex: 2, count: 3), -pitch * 2)
        XCTAssertEqual(OrbitMacQueuedReorderMath.targetIndex(fromIndex: 2, translationY: -120, count: 3), 0)
        XCTAssertEqual(OrbitMacQueuedReorderMath.neighborOffset(index: 0, fromIndex: 2, overIndex: 0), pitch)
        XCTAssertEqual(OrbitMacQueuedReorderMath.neighborOffset(index: 1, fromIndex: 2, overIndex: 0), pitch)

        XCTAssertEqual(OrbitMacQueuedReorderMath.reordered(["q1", "q2", "q3"], fromIndex: 0, toIndex: 2), ["q2", "q3", "q1"])
        XCTAssertEqual(OrbitMacQueuedReorderMath.reordered(["q1", "q2", "q3"], fromIndex: 2, toIndex: 0), ["q3", "q1", "q2"])
        XCTAssertEqual(OrbitMacQueuedReorderMath.reordered(["q1"], fromIndex: 0, toIndex: 0), ["q1"])

        // 3. Queued prompt Edit badge restoration preserves images & files and skips slash/duplicates.
        let badges: [FfiPromptBadge] = [
            FfiPromptBadge(kind: "slash", label: "/plan", path: nil),
            FfiPromptBadge(kind: "image", label: "shot.png", path: "/Users/jess/.orbit/attachments/shot.png"),
            FfiPromptBadge(kind: "image", label: "dup.png", path: "/Users/jess/.orbit/attachments/already.png"),
            FfiPromptBadge(kind: "pdf", label: "spec.pdf", path: "/Users/jess/.orbit/attachments/spec.pdf"),
            FfiPromptBadge(kind: "image", label: "missing.png", path: nil),
        ]
        let restored = OrbitMacAppStore.restoredRichAttachments(
            from: badges,
            existingPaths: ["/Users/jess/.orbit/attachments/already.png"]
        )
        XCTAssertEqual(restored.count, 2)
        XCTAssertTrue(restored[0].isImage)
        XCTAssertEqual(restored[0].displayName, "shot.png")
        XCTAssertEqual(restored[0].referencePath, "/Users/jess/.orbit/attachments/shot.png")
        XCTAssertTrue(restored[0].wasStagedToHost)
        XCTAssertFalse(restored[1].isImage)
        XCTAssertEqual(restored[1].displayName, "spec.pdf")
        XCTAssertEqual(restored[1].referencePath, "/Users/jess/.orbit/attachments/spec.pdf")
        XCTAssertTrue(restored[1].wasStagedToHost)
    }

    @MainActor
    func testMarkdownTableColumnSolverAndNonOverlappingMultilineCellLayout() {
        // 1. Narrow table expands proportionally to fill 100% viewport width (`w-full` parity).
        let narrow = OrbitMacTableColumnWidthSolver.resolveColumnWidths(
            naturalWidths: [110, 140],
            viewportWidth: 692
        )
        XCTAssertEqual(narrow.count, 2)
        XCTAssertEqual(narrow.reduce(0, +), 692, accuracy: 0.5)
        XCTAssertGreaterThan(narrow[1], narrow[0])

        // 2. Two-column rich description table fills full 692pt without artificial 340pt cap,
        // giving description column generous width while keeping key column balanced.
        let twoCol = OrbitMacTableColumnWidthSolver.resolveColumnWidths(
            naturalWidths: [430, 1600],
            viewportWidth: 692
        )
        XCTAssertEqual(twoCol.reduce(0, +), 692, accuracy: 0.5)
        XCTAssertGreaterThan(twoCol[1], 380)
        XCTAssertGreaterThan(twoCol[0], 200)

        // 3. Narrow index column next to long description never wastes horizontal budget.
        let idxDesc = OrbitMacTableColumnWidthSolver.resolveColumnWidths(
            naturalWidths: [48, 900],
            viewportWidth: 692
        )
        XCTAssertEqual(idxDesc[0], 48, accuracy: 0.5)
        XCTAssertEqual(idxDesc[1], 644, accuracy: 0.5)

        // 4. Wide 8-column table exceeds viewport cleanly to activate horizontal scroll without crushing columns.
        let wide8 = OrbitMacTableColumnWidthSolver.resolveColumnWidths(
            naturalWidths: Array(repeating: 180, count: 8),
            viewportWidth: 692
        )
        XCTAssertEqual(wide8.count, 8)
        XCTAssertGreaterThan(wide8.reduce(0, +), 692)
        XCTAssertTrue(wide8.allSatisfy { $0 >= OrbitMacTableColumnWidthSolver.minComfortableColumnWidth })

        // 5. Real SwiftUI + AppKit `OrbitInlineLinkTextView` table layout verification:
        // Reproduces the exact 4-row Chinese + inline-code table structure and verifies zero row overlap,
        // non-collapsed height, and zero right-edge clipping inside a 692pt reading column.
        func plain(_ s: String, bold: Bool = false) -> FfiInlineSpan {
            FfiInlineSpan(
                text: s,
                bold: bold,
                italic: false,
                strikethrough: false,
                inlineCode: false,
                linkUrl: nil,
                mathMl: nil,
                mathUnicode: nil
            )
        }
        func code(_ s: String) -> FfiInlineSpan {
            FfiInlineSpan(
                text: s,
                bold: false,
                italic: false,
                strikethrough: false,
                inlineCode: true,
                linkUrl: nil,
                mathMl: nil,
                mathUnicode: nil
            )
        }

        let tableBlock = FfiRichBlock.table(
            alignments: [.left, .left],
            headers: [
                FfiTableCell(spans: [plain("并行赛道")]),
                FfiTableCell(spans: [plain("职责与交付")]),
            ],
            rows: [
                FfiTableRow(cells: [
                    FfiTableCell(spans: [plain("赛道 1 | 飞书文档① 导师级教程", bold: true)]),
                    FfiTableCell(spans: [
                        plain("总结本次 V3.5 后训练主链路 (SFT -> 自博弈 -> DAPO -> Field-Mask DPOP -> Static FP8 + MTP-3)、完整拆解三条修模路线 (慢速+Blender / 慢速+~10手术刀 / 快速+~10手术刀) 核心细节，并深度精炼 "),
                        code("LoRA"),
                        plain(" 原理/优缺点/适用场景与工程化验收标准"),
                    ]),
                ]),
                FfiTableRow(cells: [
                    FfiTableCell(spans: [
                        plain("赛道 2 | ", bold: true),
                        code("eval_prod_400"),
                        plain(" 人工修模师同口径基准 + 慢速兜底漏斗", bold: true),
                    ]),
                    FfiTableCell(spans: [
                        plain("只读对接中台/生产库 ("),
                        code("NineData"),
                        plain(" "),
                        code("shop-app-live"),
                        plain(" 等)，拉取 "),
                        code("eval_prod_400"),
                        plain(" 人工修模终版交付件，与 V3.5 完全相同的无偏物理标尺 + 6x 视觉质量 ABBA 盲评，确保同口径对比"),
                    ]),
                ]),
                FfiTableRow(cells: [
                    FfiTableCell(spans: [plain("赛道 3 | 文档③ 18+5 多样性案例画廊制图", bold: true)]),
                    FfiTableCell(spans: [
                        plain("从 764 单真实闭卷集中精选 18 个跨尺寸/跨品类成功翻盘案例 + 5 个诚实表达/边界案例，生成全中文标注高清对比卡片 (去英文黑话，面向供应链老板直观可读)"),
                    ]),
                ]),
                FfiTableRow(cells: [
                    FfiTableCell(spans: [plain("赛道 4 | Agent Workstation 代码全量调研", bold: true)]),
                    FfiTableCell(spans: [
                        plain("调研 "),
                        code("repair-service"),
                        plain(" 现状，摸清页面布局、创建细化修模入口、前置 2D (含去特效)、订单备注清洗、Funko Pop 特殊业务逻辑、"),
                        code("mc-decimate"),
                        plain(" 全链路"),
                    ]),
                ]),
            ]
        )

        let mdView = OrbitMacStageMarkdownView(
            blocks: [tableBlock],
            fallbackText: "",
            density: .macOSPointerDefault,
            router: OrbitMacStageActionRouter()
        )
        .frame(width: 692, alignment: .topLeading)

        let host = NSHostingView(rootView: mdView)
        host.frame = NSRect(x: 0, y: 0, width: 692, height: 1200)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 1200),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = host
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        window.layoutIfNeeded()

        // Total table height MUST accommodate all wrapped multi-line rows (never collapsed to 5*36=180pt).
        XCTAssertGreaterThan(host.fittingSize.height, 260)

        var linkTextRects: [(rect: CGRect, text: String)] = []
        func collectTextViews(_ view: NSView) {
            if let tv = view as? OrbitInlineLinkTextView {
                let rectInHost = tv.convert(tv.bounds, to: host)
                linkTextRects.append((rectInHost, tv.string))
            }
            for sub in view.subviews {
                collectTextViews(sub)
            }
        }
        collectTextViews(host)

        // Every non-empty table cell (header + body) mounts OrbitInlineLinkTextView for full cross-cell selection.
        XCTAssertGreaterThanOrEqual(linkTextRects.count, 8)

        // Group right-column cells (minX > 180) and verify strict vertical non-overlap & right-edge containment.
        let rightCol = linkTextRects
            .filter { $0.rect.minX > 180 }
            .sorted { $0.rect.minY < $1.rect.minY }
        XCTAssertGreaterThanOrEqual(rightCol.count, 4)
        var wrappedBodyCount = 0
        for item in rightCol {
            XCTAssertLessThanOrEqual(item.rect.maxX, 692.5, "Cell must never clip past table right edge")
            if item.text.count > 20 {
                XCTAssertGreaterThan(item.rect.height, 36, "Long right-column cell must wrap across multiple lines: \(item.text.prefix(24))")
                wrappedBodyCount += 1
            }
        }
        XCTAssertGreaterThanOrEqual(wrappedBodyCount, 3, "All long right-column body cells must wrap across multiple lines")
        for idx in 0..<(rightCol.count - 1) {
            XCTAssertLessThanOrEqual(
                rightCol[idx].rect.maxY,
                rightCol[idx + 1].rect.minY + 0.5,
                "Adjacent table rows must never vertically overlap"
            )
        }
    }

    @MainActor
    func testComposerHistoryScrollSyncAndVisualLineNavigation() {
        // 1. Font-scaled height bounds match `clampedEditorHeight(fontScale:)` exactly.
        let bounds15 = OrbitMacComposerLogic.scaledEditorHeightBounds(forReadingFontSize: 15.0)
        XCTAssertEqual(bounds15.min, 33)
        XCTAssertEqual(bounds15.max, 215)

        // 2. Shared `OrbitMacComposerScrollView` defers scroll until resize completes and shrinks documentView cleanly.
        let scrollView = OrbitMacComposerScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: bounds15.min))
        XCTAssertFalse(scrollView.automaticallyAdjustsContentInsets)

        let textView = OrbitMacComposerTextView()
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: 420, height: CGFloat.greatestFiniteMagnitude)
        _ = textView.updateHeightBounds(minHeight: bounds15.min, maxHeight: bounds15.max)
        _ = textView.applyFontIfNeeded(15.0)
        scrollView.documentView = textView

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 320),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView?.addSubview(scrollView)
        window.layoutIfNeeded()

        // 2a. Empty (33pt) -> 18-line history prompt (> 215pt): MUST NOT yank clipView while viewport is still 33pt!
        let longPrompt = (1...18).map { "第 \($0) 行：测试 Composer 历史记录回溯的滚动同步" }.joined(separator: "\n")
        textView.string = longPrompt
        textView.setSelectedRange(NSRange(location: (longPrompt as NSString).length, length: 0))
        let longMeasure = textView.reportMeasuredHeightIfNeeded(
            forAvailableWidth: scrollView.contentSize.width,
            allowMaxHeightFastPath: false
        )
        XCTAssertEqual(longMeasure.clampedHeight, bounds15.max)
        XCTAssertGreaterThan(longMeasure.rawHeight, bounds15.max)

        scrollView.syncAfterTextChange(
            targetHeight: longMeasure.clampedHeight,
            rawContentHeight: longMeasure.rawHeight,
            isEmpty: false
        )
        XCTAssertEqual(scrollView.pendingScrollSync, .revealSelection)
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 0, accuracy: 0.5)

        // Once SwiftUI grows scrollView to 215pt, layout flushes pending scroll cleanly to reveal bottom caret.
        scrollView.frame = NSRect(x: 0, y: 0, width: 420, height: bounds15.max)
        scrollView.layoutSubtreeIfNeeded()
        XCTAssertEqual(scrollView.pendingScrollSync, .none)
        let expectedMaxOrigin = max(0, textView.frame.height - scrollView.contentSize.height)
        XCTAssertGreaterThan(scrollView.contentView.bounds.origin.y, 20)
        XCTAssertLessThanOrEqual(scrollView.contentView.bounds.origin.y, expectedMaxOrigin + 0.5)

        // 2b. 18-line prompt (215pt, scrolled down) -> 2-line prompt: resets origin to 0 immediately AND shrinks doc height.
        let shortPrompt = "第一行历史消息\n第二行历史消息"
        textView.string = shortPrompt
        textView.setSelectedRange(NSRange(location: (shortPrompt as NSString).length, length: 0))
        let shortMeasure = textView.reportMeasuredHeightIfNeeded(
            forAvailableWidth: scrollView.contentSize.width,
            allowMaxHeightFastPath: false
        )
        XCTAssertLessThan(shortMeasure.clampedHeight, bounds15.max)
        scrollView.syncAfterTextChange(
            targetHeight: shortMeasure.clampedHeight,
            rawContentHeight: shortMeasure.rawHeight,
            isEmpty: false
        )
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 0, accuracy: 0.5)

        scrollView.frame = NSRect(x: 0, y: 0, width: 420, height: shortMeasure.clampedHeight)
        scrollView.layoutSubtreeIfNeeded()
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 0, accuracy: 0.5)
        XCTAssertLessThanOrEqual(textView.frame.height, shortMeasure.clampedHeight + 1.0)

        // 3. Visual-line Up/Down boundary detection on soft-wrapped CJK paragraph (NO `\n`!) and trailing newline.
        let softWrapped = String(repeating: "这是一段没有换行符但会在输入框内自动折行显示多行的中文历史消息内容，", count: 6)
        textView.string = softWrapped
        _ = textView.measureWrappedContentHeight(forAvailableWidth: scrollView.contentSize.width)
        let totalLen = (softWrapped as NSString).length

        textView.setSelectedRange(NSRange(location: totalLen, length: 0))
        XCTAssertFalse(textView.isSelectionOnFirstVisualLine(), "End of soft-wrapped paragraph must NOT be treated as first line")
        XCTAssertTrue(textView.isSelectionOnLastVisualLine())

        textView.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertTrue(textView.isSelectionOnFirstVisualLine())
        XCTAssertFalse(textView.isSelectionOnLastVisualLine(), "Start of soft-wrapped paragraph must NOT be treated as last line")

        textView.setSelectedRange(NSRange(location: totalLen / 2, length: 0))
        XCTAssertFalse(textView.isSelectionOnFirstVisualLine())
        XCTAssertFalse(textView.isSelectionOnLastVisualLine())

        // Single-line text: caret at end is on BOTH first and last visual lines.
        textView.string = "单行消息"
        _ = textView.measureWrappedContentHeight(forAvailableWidth: scrollView.contentSize.width)
        textView.setSelectedRange(NSRange(location: ("单行消息" as NSString).length, length: 0))
        XCTAssertTrue(textView.isSelectionOnFirstVisualLine())
        XCTAssertTrue(textView.isSelectionOnLastVisualLine())

        // Trailing newline (`"hello\n"`): caret at end sits on extra line fragment -> NOT first line, IS last line.
        textView.string = "hello\n"
        _ = textView.measureWrappedContentHeight(forAvailableWidth: scrollView.contentSize.width)
        textView.setSelectedRange(NSRange(location: ("hello\n" as NSString).length, length: 0))
        XCTAssertFalse(textView.isSelectionOnFirstVisualLine())
        XCTAssertTrue(textView.isSelectionOnLastVisualLine())
    }

    @MainActor
    func testPass1RefactorInvariantsStreamingScrollInspectorScopeWebPolicyAndSettingsRouting() throws {
        // 1. P1-PERF-01: Plain prose & backticks MUST NOT mount AppKit NSTextView merely because `subagentMatcher != nil`.
        let matcher = try XCTUnwrap(
            OrbitSubagentTreeLogic.buildSubagentNameMatcher(subagents: [
                OrbitSubagentTreeNode(
                    key: "host-a::sub-1",
                    callId: "call-1",
                    title: "Database Debugger",
                    status: .running,
                    childHostId: "host-a",
                    childAgentId: "sub-1",
                    parentHostId: "host-a",
                    parentAgentId: "parent-1"
                )
            ])
        )
        let plainSpans = [
            FfiInlineSpan(text: "Streaming prose with ", bold: false, italic: false, strikethrough: false, inlineCode: false, linkUrl: nil, mathMl: nil, mathUnicode: nil),
            FfiInlineSpan(text: "inline_code()", bold: false, italic: false, strikethrough: false, inlineCode: true, linkUrl: nil, mathMl: nil, mathUnicode: nil),
        ]
        XCTAssertFalse(
            OrbitMacRichInlineTextView.shouldUseInteractiveAppKitText(
                spans: plainSpans,
                subagentMatcher: matcher,
                prefersAppKitInlineCodePills: false
            ),
            "Plain prose + inline code must stay on zero-NSTextView SwiftUI.Text even when subagentMatcher is active"
        )
        let matchedSubagentSpans = [
            FfiInlineSpan(text: "Inspect @Database Debugger output", bold: false, italic: false, strikethrough: false, inlineCode: false, linkUrl: nil, mathMl: nil, mathUnicode: nil),
        ]
        XCTAssertTrue(
            OrbitMacRichInlineTextView.shouldUseInteractiveAppKitText(
                spans: matchedSubagentSpans,
                subagentMatcher: matcher,
                prefersAppKitInlineCodePills: false
            ),
            "Spans mentioning an actual subagent name must enable interactive click handling"
        )

        // 2. P1-PERF-04: OrbitOverviewSubagentItem equality ignores volatile `updatedAtMs` during 32ms streaming ticks.
        let subTick1 = OrbitOverviewSubagentItem(
            id: "host-a::sub-1",
            hostId: "host-a",
            hostName: "Mac Studio",
            childAgentId: "sub-1",
            title: "Worker",
            role: "Worker",
            provider: .claudeCode,
            model: "claude-sonnet-4-6",
            status: .running,
            isManaged: true,
            updatedAtMs: 1_000,
            parentAgentId: "parent-1"
        )
        let subTick2 = OrbitOverviewSubagentItem(
            id: "host-a::sub-1",
            hostId: "host-a",
            hostName: "Mac Studio",
            childAgentId: "sub-1",
            title: "Worker",
            role: "Worker",
            provider: .claudeCode,
            model: "claude-sonnet-4-6",
            status: .running,
            isManaged: true,
            updatedAtMs: 2_500,
            parentAgentId: "parent-1"
        )
        XCTAssertEqual(subTick1, subTick2, "Volatile updatedAtMs bumps must not invalidate settled historical turn Equatable checks")

        // 3. P1-INSP-05: Normalized workspace-relative path matching resolves absolute, relative, and `./` paths.
        XCTAssertTrue(
            OrbitInspectorTabScopeContext.pathsMatchWorkspaceFile(
                requestedPath: "/Users/jess/Code/orbit/crates/orbit-cli/src/main.rs",
                candidatePath: "crates/orbit-cli/src/main.rs",
                cwd: "/Users/jess/Code/orbit"
            )
        )
        XCTAssertTrue(
            OrbitInspectorTabScopeContext.pathsMatchWorkspaceFile(
                requestedPath: "./apps/macos/Sources/App/OrbitMacApp.swift",
                candidatePath: "apps/macos/Sources/App/OrbitMacApp.swift",
                cwd: "/Users/jess/Code/orbit"
            )
        )
        XCTAssertFalse(
            OrbitInspectorTabScopeContext.pathsMatchWorkspaceFile(
                requestedPath: "/Users/jess/Code/orbit/src/other_main.rs",
                candidatePath: "src/main.rs",
                cwd: "/Users/jess/Code/orbit"
            )
        )

        // 4. P1-INSP-08: OrbitSandboxedWebPolicy allows `*.localhost` and `[::1]` dev proxies while blocking `javascript:` / `file:` / remote `http:`.
        XCTAssertTrue(
            OrbitSandboxedWebPolicy.isAllowedNavigationURL(
                try XCTUnwrap(URL(string: "http://my-service.localhost:4321/dashboard")),
                isInlineHtmlMode: false
            )
        )
        XCTAssertTrue(
            OrbitSandboxedWebPolicy.isAllowedNavigationURL(
                try XCTUnwrap(URL(string: "http://[::1]:5173/")),
                isInlineHtmlMode: false
            )
        )
        XCTAssertFalse(
            OrbitSandboxedWebPolicy.isAllowedNavigationURL(
                try XCTUnwrap(URL(string: "http://example.com/insecure")),
                isInlineHtmlMode: false
            )
        )
        XCTAssertFalse(
            OrbitSandboxedWebPolicy.isAllowedNavigationURL(
                try XCTUnwrap(URL(string: "file:///etc/passwd")),
                isInlineHtmlMode: false
            )
        )

        // 5. P1-SET-01: Scoped `ui.settingsHostId` routes Settings reads/mutations independently of `fleet.selectedHostId`.
        let store = OrbitMacAppStore()
        store.ui.settingsHostId = "remote-gpu-host"
        XCTAssertEqual(store.effectiveSettingsHostId, "remote-gpu-host")
    }

    @MainActor
    func testPass2RefactorInvariantsScrollPinFooterMediaNotificationsOptimisticReconcileAndComposer() throws {
        // 1. P2-STAGE-01: Content-shrink AppKit bounds clamp preserves bottom pin; genuine upward scroll detaches it.
        XCTAssertTrue(
            OrbitMacScrollViewObserver.isContentShrinkBoundsClamp(
                heightDelta: -180,
                deltaFromLast: -180,
                distanceFromBottom: 0,
                hasUpwardWheelIntent: false
            ),
            "Auto-collapsing step group shrinking document height by 180pt must NOT detach bottom pin"
        )
        XCTAssertFalse(
            OrbitMacScrollViewObserver.isContentShrinkBoundsClamp(
                heightDelta: -180,
                deltaFromLast: -180,
                distanceFromBottom: 0,
                hasUpwardWheelIntent: true
            ),
            "Explicit upward wheel gesture during shrink must detach bottom pin"
        )
        XCTAssertFalse(
            OrbitMacScrollViewObserver.isContentShrinkBoundsClamp(
                heightDelta: 0,
                deltaFromLast: -40,
                distanceFromBottom: 40,
                hasUpwardWheelIntent: false
            ),
            "Scrolling upward while document height is unchanged must detach bottom pin"
        )

        // 2. P2-STAGE-03: `resolveTurnFooter` falls back to `maxTurnSeq` when `forkUpToSeq == nil`
        //    and suppresses footer when a turn has no visible body.
        let replyItem = FfiTimelineItem.assistantMessage(
            seq: 42,
            itemId: "msg_42",
            text: "Done refactoring.",
            streaming: false,
            blocks: [],
            timestampMs: 1_700_000_042
        )
        let zeroCounts = FfiTurnWorkCounts(
            editedFileCount: 0,
            createdFileCount: 0,
            commandCount: 0,
            readFileCount: 0,
            searchCount: 0,
            subagentCount: 0,
            mcpServerCount: 0,
            otherToolCount: 0,
            thoughtCount: 0,
            narrationCount: 0,
            actionSteps: 0,
            totalSteps: 0,
            failedCount: 0,
            deniedCount: 0,
            unrecoveredFailureCount: 0,
            additions: 0,
            deletions: 0
        )
        let settledTurnNoExplicitFork = FfiStageTurn(
            key: "turn_42",
            turnIndex: 0,
            anchorSeq: 41,
            userPrompt: nil,
            agentMessage: nil,
            isCompactionCommand: false,
            foldedSteps: [],
            workCounts: zeroCounts,
            workSummaryLabel: "",
            workSummaryLiveLabel: "",
            workSummaryLiveDetail: nil,
            workSummaryIncludesFailure: false,
            thoughtDurationMs: nil,
            workDurationMs: nil,
            turnDurationMs: 500,
            terminalReply: replyItem,
            lastAssistantReply: replyItem,
            notices: [],
            compactions: [],
            liveSegments: [.assistantMessage(key: "seg_42", item: replyItem)],
            turnDiffs: [],
            hasError: false,
            hasUnrecoveredError: false,
            hasActiveItem: false,
            startedAtMs: 1_700_000_000,
            completedAtMs: 1_700_000_042,
            latestActivityMs: 1_700_000_042,
            latestVisibleProgressMs: 1_700_000_042
        )
        let footer = try XCTUnwrap(
            OrbitMacStageLogic.resolveTurnFooter(
                turn: settledTurnNoExplicitFork,
                isTurnActive: false,
                isLastTurn: false,
                canFork: true
            )
        )
        XCTAssertTrue(footer.showFork, "Settled historical turn must show Fork Here using fallback max seq")
        XCTAssertEqual(footer.forkUpToSeq, 42)

        let emptyTurn = FfiStageTurn(
            key: "turn_empty",
            turnIndex: 1,
            anchorSeq: 50,
            userPrompt: nil,
            agentMessage: nil,
            isCompactionCommand: false,
            foldedSteps: [],
            workCounts: zeroCounts,
            workSummaryLabel: "",
            workSummaryLiveLabel: "",
            workSummaryLiveDetail: nil,
            workSummaryIncludesFailure: false,
            thoughtDurationMs: nil,
            workDurationMs: nil,
            turnDurationMs: nil,
            terminalReply: nil,
            lastAssistantReply: nil,
            notices: [],
            compactions: [],
            liveSegments: [],
            turnDiffs: [],
            hasError: false,
            hasUnrecoveredError: false,
            hasActiveItem: false,
            startedAtMs: 1_700_000_050,
            completedAtMs: 1_700_000_051,
            latestActivityMs: 1_700_000_051,
            latestVisibleProgressMs: 1_700_000_051
        )
        XCTAssertNil(
            OrbitMacStageLogic.resolveTurnFooter(turn: emptyTurn, isTurnActive: false, isLastTurn: true, canFork: true),
            "Body-less turn must never render an orphan footer bar"
        )

        // 3. P2-MEDIA-01: Zoomed (3.0x) Lightbox image rect extends outside unzoomed fit bounds for full-viewport hit testing.
        let rect3x = OrbitMacMediaPreviewGeometry.transformedImageRect(
            viewportSize: CGSize(width: 1000, height: 800),
            fitSize: CGSize(width: 400, height: 300),
            zoom: 3.0,
            pan: CGSize(width: 40, height: -20),
            verticalBias: 10
        )
        XCTAssertEqual(rect3x.width, 1200, accuracy: 0.5)
        XCTAssertEqual(rect3x.height, 900, accuracy: 0.5)
        XCTAssertTrue(rect3x.contains(CGPoint(x: 920, y: 120)), "Outer viewport regions of a 3x zoomed image must register as inside image bounds")

        // 4. P2-SHELL-05: Foreground notification suppression fails open (never suppresses) without unobstructed workspace window.
        XCTAssertFalse(
            OrbitMacNotificationController.shouldSuppressForegroundNotification(
                isAppActive: true,
                hasUnobstructedWorkspaceWindow: false,
                activeVisibleSession: (hostId: "h1", agentId: "ag_1"),
                targetHostId: "h1",
                targetAgentId: "ag_1"
            )
        )
        XCTAssertFalse(
            OrbitMacNotificationController.shouldSuppressForegroundNotification(
                isAppActive: true,
                hasUnobstructedWorkspaceWindow: true,
                activeVisibleSession: nil,
                targetHostId: "h1",
                targetAgentId: "ag_1"
            )
        )
        XCTAssertTrue(
            OrbitMacNotificationController.shouldSuppressForegroundNotification(
                isAppActive: true,
                hasUnobstructedWorkspaceWindow: true,
                activeVisibleSession: (hostId: "h1", agentId: "ag_1"),
                targetHostId: "h1",
                targetAgentId: "ag_1"
            )
        )

        // 5. P2-STATE-01 & P2-STATE-09: `reconcileReplacedOptimisticAgents` migrates opt_* -> ag_* end-to-end,
        //    and `ui.dirtyFileKeys` only bumps `dirtyFileDraftsVersion` on clean <-> dirty transitions!
        let store = OrbitMacAppStore()
        let hostCard = FfiHostCard(
            hostId: "h1",
            displayName: "Local Mac",
            hostname: "localhost",
            customName: nil,
            sshAlias: nil,
            routeMode: .auto,
            remoteDaemonPort: 6868,
            customDirectEndpoint: nil,
            viaSshTunnel: false,
            lastPingMs: 1,
            daemonVersion: "0.16.3",
            daemonProtocolVersion: 2,
            clientProtocolVersion: 2,
            osArch: "macos-arm64",
            daemonPubkeyB64: "",
            directEndpoints: [],
            relayUrl: nil,
            connectionState: .onlineDirect,
            lastError: nil,
            availableProviders: [.claudeCode],
            workspaceCount: 1,
            agentCount: 1,
            pendingApprovalCount: 0,
            supportsServerQueue: true,
            isLocal: true,
            meshParticipate: false
        )
        let optScope = OrbitSessionScopeKey(hostId: "h1", agentId: "opt_123")
        let realScope = OrbitSessionScopeKey(hostId: "h1", agentId: "ag_real_456")
        store.fleet.selectSession(hostId: "h1", agentId: "opt_123", cwd: "/tmp/repo")
        store.sidePanel.openTab(
            OrbitSidePanelTab(id: "review::opt", kind: .review, title: "Review"),
            in: optScope,
            source: .user
        )
        let detail = FfiHostDetail(
            revision: 2,
            host: hostCard,
            discoveredProjects: [],
            directoryListing: nil,
            providerCatalogs: [],
            workspaces: [],
            agents: [],
            archivedAgents: [],
            lastCreatedAgentId: "ag_real_456",
            replacedOptimisticAgents: ["opt_123": "ag_real_456"],
            quotas: [],
            terminals: [],
            activeTerminalId: nil,
            activeTerminalSlot: 1,
            schedules: [],
            providerSubagents: [:],
            gitReposByCwd: [:],
            workspaceBoards: [:],
            workspaceEvents: [:],
            workspaceOrganizeStatus: [:],
            acpAgents: [],
            artifacts: [],
            conditionalTimers: [],
            goalRuns: [],
            monitorWatches: [],
            workflowRuns: []
        )
        store.reconcileReplacedOptimisticAgents(forHostId: "h1", detail: detail)
        XCTAssertEqual(store.fleet.selectedAgentId, "ag_real_456")
        XCTAssertNil(store.sidePanel.model.scopes[optScope])
        XCTAssertEqual(store.sidePanel.model.scopes[realScope]?.tabs.first?.kind, .review)

        let versionBefore = store.ui.dirtyFileDraftsVersion
        store.ui.setDirtyFileDraft("draft v1", forKey: "h1::/tmp/repo::main.swift")
        let versionAfterDirty = store.ui.dirtyFileDraftsVersion
        XCTAssertEqual(versionAfterDirty, versionBefore + 1)
        store.ui.setDirtyFileDraft("draft v2 keystroke", forKey: "h1::/tmp/repo::main.swift")
        XCTAssertEqual(
            store.ui.dirtyFileDraftsVersion,
            versionAfterDirty,
            "Subsequent keystrokes on an already-dirty file must NOT bump dirtyFileDraftsVersion"
        )
        _ = store.ui.removeDirtyFileDraft(forKey: "h1::/tmp/repo::main.swift")
        XCTAssertEqual(store.ui.dirtyFileDraftsVersion, versionAfterDirty + 1)

        // 6. P2-COMP-04: `/goal` rejects empty submission while `/review`, `/compact`, `/btw` allow it.
        XCTAssertFalse(OrbitMacComposerLogic.directiveChipPresentation(for: .goal).allowsEmptySubmission)
        XCTAssertTrue(OrbitMacComposerLogic.directiveChipPresentation(for: .review).allowsEmptySubmission)
        XCTAssertTrue(OrbitMacComposerLogic.directiveChipPresentation(for: .compact).allowsEmptySubmission)
        XCTAssertTrue(OrbitMacComposerLogic.directiveChipPresentation(for: .btw).allowsEmptySubmission)

        // 7. P2-SEC-01: Compound/piped/redirect shell commands are classified at least `.high`,
        //    and force-push / pipe-to-shell are `.critical`.
        XCTAssertEqual(
            OrbitShellRiskAnalyzer.assessRisk(title: "Run shell", commandOrPath: "echo ok | sh", toolName: "bash"),
            .critical
        )
        XCTAssertEqual(
            OrbitShellRiskAnalyzer.assessRisk(title: "Run shell", commandOrPath: "ls && rm -rf /tmp/foo", toolName: "bash"),
            .critical
        )
        XCTAssertEqual(
            OrbitShellRiskAnalyzer.assessRisk(title: "Run shell", commandOrPath: "git push --force-with-lease origin main", toolName: "bash"),
            .critical
        )
        XCTAssertEqual(
            OrbitShellRiskAnalyzer.assessRisk(title: "Run shell", commandOrPath: "echo a && echo b", toolName: "bash"),
            .high
        )
        XCTAssertEqual(
            OrbitShellRiskAnalyzer.assessRisk(title: "Run shell", commandOrPath: "git status", toolName: "bash"),
            .medium
        )
        XCTAssertEqual(
            OrbitShellRiskAnalyzer.assessRisk(title: "Read file", commandOrPath: "README.md", toolName: "read_file"),
            .low
        )
    }

    @MainActor
    func testPass3ScrollPhysicsGpuAnimationsDirtyEtagPathMatchingAndMultiHostInvariants() throws {
        // 1. P3-SCROLL-01: AppKit line-scroll calibration matches WebKit/Tauri 40pt step,
        //    and preserves custom larger line-scroll values.
        XCTAssertEqual(OrbitMacScrollPhysicsDecision.calibratedLineScroll(current: 10.0), 40.0)
        XCTAssertEqual(OrbitMacScrollPhysicsDecision.calibratedLineScroll(current: 0.0), 40.0)
        XCTAssertEqual(OrbitMacScrollPhysicsDecision.calibratedLineScroll(current: 24.0), 40.0)
        XCTAssertEqual(OrbitMacScrollPhysicsDecision.calibratedLineScroll(current: 48.0), 48.0)

        let sv = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        sv.verticalLineScroll = 10
        sv.horizontalLineScroll = 10
        OrbitMacScrollPhysicsController.calibrateScrollView(sv)
        XCTAssertEqual(sv.verticalLineScroll, 40.0)
        XCTAssertEqual(sv.horizontalLineScroll, 40.0)

        // Non-overflowing nested horizontal scroll views always forward vertical motion.
        XCTAssertTrue(
            OrbitMacScrollPhysicsDecision.shouldForwardNestedHorizontalScrollToOuterVertical(
                deltaX: -6,
                deltaY: -4,
                innerDocumentWidth: 240,
                innerViewportWidth: 400,
                hasModifierKeys: false
            )
        )
        // Overflowing nested horizontal scroll views forward vertical-dominant swipes
        // while preserving intentional horizontal scrolling and modifier combos.
        XCTAssertTrue(
            OrbitMacScrollPhysicsDecision.shouldForwardNestedHorizontalScrollToOuterVertical(
                deltaX: -4,
                deltaY: -15,
                innerDocumentWidth: 1200,
                innerViewportWidth: 400,
                hasModifierKeys: false
            )
        )
        XCTAssertFalse(
            OrbitMacScrollPhysicsDecision.shouldForwardNestedHorizontalScrollToOuterVertical(
                deltaX: -18,
                deltaY: -4,
                innerDocumentWidth: 1200,
                innerViewportWidth: 400,
                hasModifierKeys: false
            )
        )
        XCTAssertFalse(
            OrbitMacScrollPhysicsDecision.shouldForwardNestedHorizontalScrollToOuterVertical(
                deltaX: 0,
                deltaY: -20,
                innerDocumentWidth: 240,
                innerViewportWidth: 400,
                hasModifierKeys: true
            )
        )

        // GPU-composited spinner & pulse views construct cleanly with 0-CPU CoreAnimation layers.
        let spinnerHost = NSHostingView(
            rootView: OrbitMacGpuSpinnerView(size: 12, color: .secondaryLabelColor, isAnimating: true)
        )
        spinnerHost.frame = NSRect(x: 0, y: 0, width: 12, height: 12)
        spinnerHost.layoutSubtreeIfNeeded()
        let pulseHost = NSHostingView(
            rootView: OrbitMacGpuPulseDotView(size: 6, color: .systemGreen, isAnimating: true)
        )
        pulseHost.frame = NSRect(x: 0, y: 0, width: 6, height: 6)
        pulseHost.layoutSubtreeIfNeeded()

        // 2. P3-MAC-INSP-01: Dirty file ETag tracking preserves ETag across edits and clears on discard.
        let store = OrbitMacAppStore()
        let fileKey = "h1::/tmp/repo::src/main.swift"
        store.ui.setDirtyFileDraft("let x = 1", etag: "etag-v1", forKey: fileKey)
        XCTAssertEqual(store.ui.etagForDirtyFile(forKey: fileKey), "etag-v1")
        // Subsequent keystroke with nil etag preserves the previously recorded base ETag.
        store.ui.setDirtyFileDraft("let x = 2", forKey: fileKey)
        XCTAssertEqual(store.ui.etagForDirtyFile(forKey: fileKey), "etag-v1")
        _ = store.ui.removeDirtyFileDraft(forKey: fileKey)
        XCTAssertNil(store.ui.etagForDirtyFile(forKey: fileKey))

        // 3. P3-MAC-INSP-01: `pathsMatchWorkspaceFile` never false-matches nested `/a/index.ts`
        //    against root `index.ts`.
        XCTAssertFalse(
            OrbitInspectorTabScopeContext.pathsMatchWorkspaceFile(
                requestedPath: "/repo/packages/a/index.ts",
                candidatePath: "index.ts",
                cwd: "/repo"
            )
        )
        XCTAssertTrue(
            OrbitInspectorTabScopeContext.pathsMatchWorkspaceFile(
                requestedPath: "/repo/packages/a/index.ts",
                candidatePath: "packages/a/index.ts",
                cwd: "/repo"
            )
        )
        XCTAssertTrue(
            OrbitInspectorTabScopeContext.pathsMatchWorkspaceFile(
                requestedPath: "src/main.swift",
                candidatePath: "./src/main.swift",
                cwd: "/repo"
            )
        )

        // 4. P3-STATE-01: `pruneRemovedHosts(keeping: [])` cleans up caches when last host is removed
        //    once bootstrap has completed, and `workspaceFilesRevisionByKey` bumps monotonically.
        store.workbench.setWorkspaceFiles(["src/a.swift"], forKey: "h_old::/tmp/repo")
        let rev1 = store.workbench.workspaceFilesRevisionByKey["h_old::/tmp/repo"] ?? 0
        store.workbench.setWorkspaceFiles(["src/b.swift"], forKey: "h_old::/tmp/repo")
        let rev2 = store.workbench.workspaceFilesRevisionByKey["h_old::/tmp/repo"] ?? 0
        XCTAssertEqual(rev2, rev1 + 1)

        store.workbench.sideQuestionDraftByThreadKey["h_old::ag_1::sq_1"] = "unsaved btw draft"
        store.ui.setDirtyFileDraft("dirty", etag: "e1", forKey: "h_old::/tmp/repo::a.swift")
        store.pruneRemovedHosts(keeping: ["h_keep"])
        XCTAssertNil(store.workbench.workspaceFilesByKey["h_old::/tmp/repo"])
        XCTAssertNil(store.workbench.sideQuestionDraftByThreadKey["h_old::ag_1::sq_1"])
        XCTAssertNil(store.ui.dirtyFileDraft(forKey: "h_old::/tmp/repo::a.swift"))
        XCTAssertNil(store.ui.etagForDirtyFile(forKey: "h_old::/tmp/repo::a.swift"))
    }

    @MainActor
    func testComposerBottomFadeVeilGeometryScrollbarClearanceAndZeroPhantomDockSpacing() throws {
        // 1. Hosting view top shadow-bleed padding is subtracted so `bottomDockInset` equals
        //    the exact visible top rim of the Composer / Plan Shelf / Decision Dock.
        XCTAssertEqual(
            OrbitStageBottomDockLayout.visibleDockHeight(forHostingViewHeight: 130),
            130 - OrbitStageBottomDockLayout.topShadowBleedPadding,
            accuracy: 0.01
        )
        XCTAssertEqual(
            OrbitStageBottomDockLayout.visibleDockHeight(forHostingViewHeight: 8),
            0,
            accuracy: 0.01
        )
        XCTAssertEqual(
            OrbitStageBottomDockLayout.visibleDockHeight(forHostingViewHeight: .nan),
            0,
            accuracy: 0.01
        )

        // 2. Bottom fade veil tucks 2pt seamlessly under the Composer/Plan rim with solid
        //    canvas backing down to y=0 (zero gap where dark text snaps back) and clears
        //    the macOS vertical scrollbar track when Overview is hidden.
        let withoutOverview = OrbitMacStageBottomFadeMetrics.resolve(
            visibleDockHeight: 118,
            overviewReserveWidth: 0
        )
        XCTAssertEqual(withoutOverview.fadeHeight, OrbitMacStageBottomFadeMetrics.defaultFadeHeight, accuracy: 0.01)
        XCTAssertEqual(
            withoutOverview.solidBackingHeight,
            118 - OrbitMacStageBottomFadeMetrics.topRimTuckOverlap,
            accuracy: 0.01
        )
        XCTAssertEqual(
            withoutOverview.trailingInset,
            OrbitMacStageBottomFadeMetrics.scrollbarClearance,
            accuracy: 0.01
        )

        // 3. When the Overview HUD is docked (320pt), trailing inset clears both Overview
        //    and the far-right vertical scrollbar.
        let withOverview = OrbitMacStageBottomFadeMetrics.resolve(
            visibleDockHeight: 296,
            overviewReserveWidth: OrbitMacStageOverviewLogic.dockReserveWidth
        )
        XCTAssertEqual(
            withOverview.solidBackingHeight,
            296 - OrbitMacStageBottomFadeMetrics.topRimTuckOverlap,
            accuracy: 0.01
        )
        XCTAssertEqual(
            withOverview.trailingInset,
            OrbitMacStageOverviewLogic.dockReserveWidth,
            accuracy: 0.01
        )

        // 4. Hidden LiveStall / Failover / PendingDecisions / PlanShelf views inside a `spacing: 0`
        //    bottom dock stack contribute 0pt phantom vertical height above the Composer.
        let store = OrbitMacAppStore()
        let prefs = OrbitMacWindowPreferences()
        let scope = OrbitSessionScopeKey(hostId: "local", agentId: "ag-fade-test")
        let stageStore = OrbitStageStore(scope: scope)

        let baselineHost = NSHostingView(
            rootView: Color.clear
                .frame(width: 600, height: 100)
                .padding(.top, OrbitStageBottomDockLayout.topShadowBleedPadding)
                .padding(.bottom, OrbitStageBottomDockLayout.bottomPadding)
        )
        let stackedHost = NSHostingView(
            rootView: VStack(spacing: 0) {
                OrbitMacStageLiveStallBanner(
                    store: store,
                    stageStore: stageStore,
                    scope: scope,
                    bottomSpacing: 10
                )
                .frame(maxWidth: 600)
                OrbitMacStageFailoverDock(
                    store: store,
                    preferences: prefs,
                    hostId: scope.hostId,
                    agentId: scope.agentId,
                    bottomSpacing: 10
                )
                .frame(maxWidth: 600)
                OrbitMacStagePendingDecisionsDeck(
                    store: store,
                    preferences: prefs,
                    stageStore: stageStore,
                    hostId: scope.hostId,
                    agentId: scope.agentId,
                    bottomSpacing: 10
                )
                .frame(maxWidth: 600)
                OrbitMacComposerPlanShelfView(
                    store: store,
                    preferences: prefs,
                    stageStore: stageStore,
                    bottomSpacing: 8
                )
                .frame(maxWidth: 600)
                Color.clear
                    .frame(width: 600, height: 100)
            }
            .padding(.top, OrbitStageBottomDockLayout.topShadowBleedPadding)
            .padding(.bottom, OrbitStageBottomDockLayout.bottomPadding)
        )
        XCTAssertEqual(
            stackedHost.fittingSize.height,
            baselineHost.fittingSize.height,
            accuracy: 0.5,
            "Inactive bottom-dock banners/decks/plan-shelf must contribute 0pt phantom height above the Composer"
        )
    }

    @MainActor
    func testUpwardPrependAnchorStabilizationMultiPassLayoutLiveScrollAndKeyStableWindow() throws {
        // 1. Key-stable `OrbitVisibleTurnWindow` shifts mounted indices instantaneously on Frame 0
        //    when 24 older turns prepend at index 0 (never collapsing the user's visible turns!).
        let visibleWindow = OrbitVisibleTurnWindow(firstKey: "turn_100", lastKey: "turn_103")
        let postPrependKeys = (76..<140).map { "turn_\($0)" }
        let indexByKey = Dictionary(uniqueKeysWithValues: postPrependKeys.enumerated().map { ($0.element, $0.offset) })
        let shiftedRange = OrbitMacStageConversationView.resolveMountedWindowRange(
            visibleTurnWindow: visibleWindow,
            turnCount: postPrependKeys.count,
            indexOfKey: { indexByKey[$0] }
        )
        // turn_100 is at index 24, turn_103 is at index 27 -> [14...37] window (10 above / 10 below overscan) keeps all visible turns mounted.
        XCTAssertEqual(shiftedRange, 14...37)
        XCTAssertTrue(shiftedRange?.contains(24) == true)
        XCTAssertTrue(shiftedRange?.contains(27) == true)

        // 2. Multi-pass layout refinement + live upward inertia during prepend stabilization:
        //    Before prepend: documentHeight = 10_000, viewportTopY = 200, anchor turn_100 at minY = 180 (intra = +20).
        var anchor = OrbitPrependAnchorState(
            anchorTurnKey: "turn_100",
            lastAnchorMinY: 180,
            anchorIntraOffsetY: 20,
            lastDocHeight: 10_000,
            lastObservedTopY: 200,
            token: 1,
            startedAtMediaTime: 100.0
        )

        // Pass 1: document grows +8,000pt before GeometryReader reports turn_100's new minY.
        let pass1Geo = OrbitMacStageScrollGeometry(
            documentHeight: 18_000,
            visibleHeight: 800,
            contentOriginY: 200,
            topInset: 0,
            bottomInset: 0,
            isFlipped: true
        )
        let pass1Origin = anchor.compensateForDocumentHeightChange(geometry: pass1Geo, anchorFrame: nil)
        XCTAssertEqual(pass1Origin ?? -1, 8_200, accuracy: 0.01)
        XCTAssertTrue(anchor.hasAppliedInitialShift)

        // GeometryReader settles Pass 1 with +24pt new topGap on turn_100 (minY = 8,204).
        let pass1AnchorGeo = OrbitMacStageScrollGeometry(
            documentHeight: 18_000,
            visibleHeight: 800,
            contentOriginY: 8_200,
            topInset: 0,
            bottomInset: 0,
            isFlipped: true
        )
        let pass1ExactOrigin = anchor.compensateForAnchorFrameUpdate(
            turnKey: "turn_100",
            rect: CGRect(x: 0, y: 8_204, width: 740, height: 320),
            geometry: pass1AnchorGeo
        )
        XCTAssertEqual(pass1ExactOrigin ?? -1, 8_224, accuracy: 0.01)

        // User continues scrolling upward by -120pt with trackpad inertia during stabilization!
        anchor.recordUserScroll(currentTopY: 8_104)
        XCTAssertEqual(anchor.anchorIntraOffsetY, -100, accuracy: 0.01)

        // Pass 2: prepended markdown/code/tables refine +3,200pt taller (turn_100 minY moves 8,204 -> 11,404).
        let pass2Geo = OrbitMacStageScrollGeometry(
            documentHeight: 21_200,
            visibleHeight: 800,
            contentOriginY: 8_104,
            topInset: 0,
            bottomInset: 0,
            isFlipped: true
        )
        let pass2Origin = anchor.compensateForAnchorFrameUpdate(
            turnKey: "turn_100",
            rect: CGRect(x: 0, y: 11_404, width: 740, height: 320),
            geometry: pass2Geo
        )
        // Expected: 11,404 + (-100) = 11,304 (exact 0pt drift while preserving full -120pt upward scroll!).
        XCTAssertEqual(pass2Origin ?? -1, 11_304, accuracy: 0.01)

        // Pass 3: streaming tail grows +450pt BELOW the anchor (turn_100 minY unchanged at 11,404):
        // must NOT disturb viewport!
        let pass3BelowGeo = OrbitMacStageScrollGeometry(
            documentHeight: 21_650,
            visibleHeight: 800,
            contentOriginY: 11_304,
            topInset: 0,
            bottomInset: 0,
            isFlipped: true
        )
        let pass3Origin = anchor.compensateForDocumentHeightChange(
            geometry: pass3BelowGeo,
            anchorFrame: CGRect(x: 0, y: 11_404, width: 740, height: 320)
        )
        XCTAssertNil(pass3Origin)

        // 3. Early `frameDidChangeNotification` race before `syncFromSwiftUI`:
        //    even when `lastKnownContentHeight` was overwritten to the post-prepend 18,000pt,
        //    `didPrependLayoutAlreadyShift` still detects the shift via `stableAnchor.lastDocHeight`
        //    and `lastAnchorMinY` so the pre-prepend anchor is preserved instead of jumping to turn 0.
        let prePrependStable = OrbitPrependAnchorState(
            anchorTurnKey: "turn_100",
            lastAnchorMinY: 180,
            anchorIntraOffsetY: 20,
            lastDocHeight: 10_000,
            lastObservedTopY: 200,
            token: 1,
            startedAtMediaTime: 100.0
        )
        XCTAssertTrue(
            OrbitPrependAnchorState.didPrependLayoutAlreadyShift(
                stableAnchor: prePrependStable,
                currentDocHeight: 18_000,
                currentAnchorFrame: nil,
                lastKnownContentHeight: 18_000
            )
        )
        XCTAssertTrue(
            OrbitPrependAnchorState.didPrependLayoutAlreadyShift(
                stableAnchor: prePrependStable,
                currentDocHeight: 10_000,
                currentAnchorFrame: CGRect(x: 0, y: 6_180, width: 740, height: 320),
                lastKnownContentHeight: 10_000
            )
        )

        // 4. Placeholder materialization above viewport can shrink OR grow document height on Pass 1.
        var materializeAnchor = OrbitPrependAnchorState(
            anchorTurnKey: "turn_100",
            lastAnchorMinY: 1_200,
            anchorIntraOffsetY: 40,
            lastDocHeight: 12_000,
            lastObservedTopY: 1_240,
            token: 2,
            startedAtMediaTime: 101.0
        )
        let shrunkGeo = OrbitMacStageScrollGeometry(
            documentHeight: 11_700,
            visibleHeight: 800,
            contentOriginY: 1_240,
            topInset: 0,
            bottomInset: 0,
            isFlipped: true
        )
        let shrunkOrigin = materializeAnchor.compensateForDocumentHeightChange(
            geometry: shrunkGeo,
            anchorFrame: nil,
            allowShrinkOnInitialPass: true
        )
        XCTAssertEqual(shrunkOrigin ?? -1, 940, accuracy: 0.01)
    }

    @MainActor
    func testConversationSwitchLayoutLatencyAndMountedNodeBudget() throws {
        func makeRichTurn(prefix: String, index: Int) -> FfiStageTurn {
            let seqBase = UInt64(index * 10 + 1)
            let paraBlocks: [FfiRichBlock] = (0..<4).map { pIdx in
                .paragraph(spans: [
                    FfiInlineSpan(
                        text: "Turn \(index) paragraph \(pIdx): Inspecting ",
                        bold: false, italic: false, strikethrough: false, inlineCode: false,
                        linkUrl: nil, mathMl: nil, mathUnicode: nil
                    ),
                    FfiInlineSpan(
                        text: "OrbitStage_\(prefix)_\(index)_\(pIdx).swift",
                        bold: false, italic: false, strikethrough: false, inlineCode: true,
                        linkUrl: "file:///Users/jess/Code/orbit/apps/macos/Sources/Stage/File\(index)_\(pIdx).swift",
                        mathMl: nil, mathUnicode: nil
                    ),
                    FfiInlineSpan(
                        text: " and verifying layout invariants, scroll anchor continuity, and token streaming across multi-host sessions.",
                        bold: false, italic: false, strikethrough: false, inlineCode: false,
                        linkUrl: nil, mathMl: nil, mathUnicode: nil
                    ),
                ])
            }
            let codeLines: [FfiHighlightedLine] = (0..<14).map { lineIdx in
                FfiHighlightedLine(lineNumber: UInt32(lineIdx + 1), tokens: [
                    FfiHighlightedToken(
                        text: "let value_\(index)_\(lineIdx) = computeStageMetric(\(lineIdx)) // \(prefix)",
                        fgHex: "#C9D1D9",
                        bold: false,
                        italic: false,
                        lightFgHex: "#24292F"
                    ),
                ])
            }
            let codeBlock: FfiRichBlock = .codeBlock(
                language: "swift",
                rawCode: (0..<14).map { "let value_\(index)_\($0) = computeStageMetric(\($0)) // \(prefix)" }.joined(separator: "\n"),
                lines: codeLines,
                diagramKind: nil,
                contentHash: "hash-\(prefix)-\(index)"
            )
            let reply = FfiTimelineItem.assistantMessage(
                seq: seqBase + 2,
                itemId: "\(prefix)_msg_\(index)",
                text: "Summary for \(prefix) turn \(index).",
                streaming: false,
                blocks: paraBlocks + [codeBlock],
                timestampMs: 1_700_000_000 + Int64(index * 1_000)
            )
            let zeroCounts = FfiTurnWorkCounts(
                editedFileCount: 1, createdFileCount: 0, commandCount: 1, readFileCount: 2,
                searchCount: 0, subagentCount: 0, mcpServerCount: 0, otherToolCount: 0,
                thoughtCount: 1, narrationCount: 0, actionSteps: 4, totalSteps: 5,
                failedCount: 0, deniedCount: 0, unrecoveredFailureCount: 0,
                additions: 12, deletions: 4
            )
            return FfiStageTurn(
                key: "\(prefix)_turn_\(index)",
                turnIndex: UInt32(index),
                anchorSeq: seqBase,
                userPrompt: .userPrompt(
                    seq: seqBase,
                    messageId: "\(prefix)_u_\(index)",
                    text: "Please optimize sidebar switching latency for \(prefix) turn \(index).",
                    displayText: "Please optimize sidebar switching latency for \(prefix) turn \(index).",
                    slashDirective: nil,
                    badges: [],
                    inferredBadges: [],
                    blocks: [],
                    timestampMs: 1_700_000_000 + Int64(index * 1_000)
                ),
                agentMessage: nil,
                isCompactionCommand: false,
                foldedSteps: [],
                workCounts: zeroCounts,
                workSummaryLabel: "Worked for 4s",
                workSummaryLiveLabel: "Working",
                workSummaryLiveDetail: nil,
                workSummaryIncludesFailure: false,
                thoughtDurationMs: 1_200,
                workDurationMs: 4_000,
                turnDurationMs: 5_200,
                terminalReply: reply,
                lastAssistantReply: reply,
                notices: [],
                compactions: [],
                liveSegments: [.assistantMessage(key: "\(prefix)_seg_\(index)", item: reply)],
                turnDiffs: [],
                hasError: false,
                hasUnrecoveredError: false,
                hasActiveItem: false,
                startedAtMs: 1_700_000_000 + Int64(index * 1_000),
                completedAtMs: 1_700_005_200 + Int64(index * 1_000),
                latestActivityMs: 1_700_005_200 + Int64(index * 1_000),
                latestVisibleProgressMs: 1_700_005_200 + Int64(index * 1_000)
            )
        }

        func countInlineLinkTextViews(in root: NSView) -> Int {
            var count = (root is OrbitInlineLinkTextView) ? 1 : 0
            for sub in root.subviews {
                count += countInlineLinkTextViews(in: sub)
            }
            return count
        }

        let store = OrbitMacAppStore()
        let prefs = OrbitMacWindowPreferences()
        let controller = OrbitMacStageConversationController()

        let scopeA = OrbitSessionScopeKey(hostId: "h1", agentId: "ag_a")
        let scopeB = OrbitSessionScopeKey(hostId: "h1", agentId: "ag_b")
        let turnsA = (0..<40).map { makeRichTurn(prefix: "A", index: $0) }
        let turnsB = (0..<40).map { makeRichTurn(prefix: "B", index: $0) }

        let emptyInsights = FfiSessionInsights(
            touchedFiles: [],
            backgroundTasks: [],
            subagents: [],
            detectedLocalUrls: []
        )
        store.stagePool.store(for: scopeA).applyFullStage(FfiAgentStage(
            revision: 1, hostId: "h1", agent: nil, turns: turnsA,
            pendingPermissions: [], pendingQuestions: [], sessionTurnDiffs: [],
            insights: emptyInsights, latestSeq: 400
        ))
        store.stagePool.store(for: scopeB).applyFullStage(FfiAgentStage(
            revision: 1, hostId: "h1", agent: nil, turns: turnsB,
            pendingPermissions: [], pendingQuestions: [], sessionTurnDiffs: [],
            insights: emptyInsights, latestSeq: 400
        ))

        store.selectSession(hostId: "h1", agentId: "ag_a")
        let stageView = OrbitMacStageConversationView(
            store: store,
            preferences: prefs,
            controller: controller
        )
        let host = NSHostingView(rootView: stageView)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 920, height: 760),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }

        let tMount0 = CFAbsoluteTimeGetCurrent()
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        let mountMs = (CFAbsoluteTimeGetCurrent() - tMount0) * 1000.0
        let mountedTVsA = countInlineLinkTextViews(in: host)

        let tSwitchAB0 = CFAbsoluteTimeGetCurrent()
        store.selectSession(hostId: "h1", agentId: "ag_b")
        host.layoutSubtreeIfNeeded()
        let switchABSyncMs = (CFAbsoluteTimeGetCurrent() - tSwitchAB0) * 1000.0
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        let switchABTotalMs = (CFAbsoluteTimeGetCurrent() - tSwitchAB0) * 1000.0
        let mountedTVsB = countInlineLinkTextViews(in: host)

        let tSwitchBA0 = CFAbsoluteTimeGetCurrent()
        store.selectSession(hostId: "h1", agentId: "ag_a")
        host.layoutSubtreeIfNeeded()
        let switchBASyncMs = (CFAbsoluteTimeGetCurrent() - tSwitchBA0) * 1000.0
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        let switchBATotalMs = (CFAbsoluteTimeGetCurrent() - tSwitchBA0) * 1000.0
        let mountedTVsA2 = countInlineLinkTextViews(in: host)

        print(
            String(
                format: "[BENCH-SWITCH] mountA=%.1fms (TVs=%d) | A->B sync=%.1fms total=%.1fms (TVs=%d) | B->A sync=%.1fms total=%.1fms (TVs=%d)",
                mountMs, mountedTVsA, switchABSyncMs, switchABTotalMs, mountedTVsB, switchBASyncMs, switchBATotalMs, mountedTVsA2
            )
        )
        // Tail-first viewport windowing must mount only the visible bottom slice (not all 40 turns / 160 NSTextViews).
        XCTAssertGreaterThan(mountedTVsA, 0)
        XCTAssertLessThanOrEqual(mountedTVsA, 32, "Initial 40-turn mount must stay tail-windowed (expected <= 8 turns / 32 TVs)")
        XCTAssertGreaterThan(mountedTVsB, 0)
        XCTAssertLessThanOrEqual(mountedTVsB, 32, "Switching A -> B must stay tail-windowed (expected <= 8 turns / 32 TVs)")
        XCTAssertGreaterThan(mountedTVsA2, 0)
        XCTAssertLessThanOrEqual(mountedTVsA2, 32, "Switching B -> A must stay tail-windowed (expected <= 8 turns / 32 TVs)")

        // Mounted tail turns must populate `OrbitStageTurnHeightCache` so return switches preserve exact heights.
        let widthBucket = OrbitStageTurnHeightCache.widthBucket(for: prefs.density.stageMaxReadingWidth)
        let fontBucket = OrbitStageTurnHeightCache.fontBucket(for: prefs.density)
        let tailVersionA = store.stagePool.store(for: scopeA).turnVersion(for: "A_turn_39")
        let cachedTailHeightA = OrbitStageTurnHeightCache.shared.peek(
            scopeKey: scopeA.storageKey,
            turnKey: "A_turn_39",
            turnVersion: tailVersionA,
            widthBucket: widthBucket,
            fontBucket: fontBucket
        )
        XCTAssertNotNil(cachedTailHeightA, "Expected mounted tail turn A_turn_39 height to be cached across switches")
        XCTAssertGreaterThan(cachedTailHeightA ?? 0, 100)
    }

    @MainActor
    func testStageTurnHeightEstimatorInitialTailWindowAndHeightCacheLRU() {
        // 1. Rich coding turns (~480pt each) stop at `initialTailMinimumTurns` (4 turns >= 1600pt).
        let richHeights = Array(repeating: CGFloat(480), count: 40)
        let richStart = OrbitMacStageConversationView.resolveInitialTailStartIndex(turnHeights: richHeights)
        XCTAssertEqual(richStart, 36, "Expected 4 rich turns (~1920pt >= 1600pt) mounted on Frame 0")

        // 2. Ultra-short 1-line turns (~80pt each) widen up to `initialTailMaximumTurns` (12 turns).
        let shortHeights = Array(repeating: CGFloat(80), count: 40)
        let shortStart = OrbitMacStageConversationView.resolveInitialTailStartIndex(turnHeights: shortHeights)
        XCTAssertEqual(shortStart, 28, "Expected short turns to cap at 12 mounted turns on Frame 0")

        // 3. Conversations with <= initialTailMinimumTurns mount from index 0.
        XCTAssertEqual(OrbitMacStageConversationView.resolveInitialTailStartIndex(turnHeights: [200, 200, 200]), 0)

        // 4. `isTurnWithinMountedWindow` mounts ONLY tail turns on Frame 0 (nil visibleTurnWindow)
        //    while always keeping Find highlight & Outline jump targets mounted immediately.
        XCTAssertFalse(
            OrbitMacStageConversationView.isTurnWithinMountedWindow(
                index: 5,
                totalCount: 40,
                shouldWindowTurns: true,
                isNearBottom: true,
                initialTailStartIndex: 36,
                mountedWindowRange: nil,
                isHighlighted: false,
                isJumpTarget: false
            )
        )
        XCTAssertTrue(
            OrbitMacStageConversationView.isTurnWithinMountedWindow(
                index: 36,
                totalCount: 40,
                shouldWindowTurns: true,
                isNearBottom: true,
                initialTailStartIndex: 36,
                mountedWindowRange: nil,
                isHighlighted: false,
                isJumpTarget: false
            )
        )
        XCTAssertTrue(
            OrbitMacStageConversationView.isTurnWithinMountedWindow(
                index: 5,
                totalCount: 40,
                shouldWindowTurns: true,
                isNearBottom: true,
                initialTailStartIndex: 36,
                mountedWindowRange: nil,
                isHighlighted: true,
                isJumpTarget: false
            )
        )
        XCTAssertTrue(
            OrbitMacStageConversationView.isTurnWithinMountedWindow(
                index: 2,
                totalCount: 40,
                shouldWindowTurns: true,
                isNearBottom: true,
                initialTailStartIndex: 36,
                mountedWindowRange: nil,
                isHighlighted: false,
                isJumpTarget: true
            )
        )

        // 5. `OrbitStageTurnHeightCache` records, peeks, ignores invalid heights, and clears cleanly.
        let cache = OrbitStageTurnHeightCache(maxEntries: 64)
        cache.record(height: 0, scopeKey: "h1::a1", turnKey: "t1", turnVersion: 1, widthBucket: 42, fontBucket: 150013)
        XCTAssertNil(cache.peek(scopeKey: "h1::a1", turnKey: "t1", turnVersion: 1, widthBucket: 42, fontBucket: 150013))
        cache.record(height: 312.5, scopeKey: "h1::a1", turnKey: "t1", turnVersion: 1, widthBucket: 42, fontBucket: 150013)
        XCTAssertEqual(
            cache.peek(scopeKey: "h1::a1", turnKey: "t1", turnVersion: 1, widthBucket: 42, fontBucket: 150013) ?? 0,
            312.5,
            accuracy: 0.01
        )
        cache.clear()
        XCTAssertNil(cache.peek(scopeKey: "h1::a1", turnKey: "t1", turnVersion: 1, widthBucket: 42, fontBucket: 150013))
    }

    @MainActor
    func testSidebarClickDragBridgeInstantSelectSubThresholdJitterAndDisabledHitTest() throws {
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 260, height: 60),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        win.isReleasedWhenClosed = false
        defer { win.close() }

        let view = OrbitMacSidebarClickDragNSView(frame: NSRect(x: 0, y: 0, width: 240, height: 32))
        view.isEnabled = true
        view.canDrag = true
        view.dragTitle = "Optimize switch"
        win.contentView?.addSubview(view)

        var pressEvents: [Bool] = []
        var pointerDownCount = 0
        var selectCount = 0
        var dragPayloadCount = 0
        view.onPressChanged = { pressEvents.append($0) }
        view.onPointerDown = { pointerDownCount += 1 }
        view.onSelect = { selectCount += 1 }
        view.onBeginDragPayload = {
            dragPayloadCount += 1
            return "drag-wire-payload"
        }

        XCTAssertTrue(view.acceptsFirstMouse(for: nil))
        XCTAssertTrue(view.hitTest(NSPoint(x: 120, y: 16)) === view)

        // 1. Stationary click with tiny 2pt trackpad jitter (< 4pt threshold) fires onPointerDown + onSelect synchronously
        //    with ZERO drag payload encoding.
        let down = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 120, y: 16),
            modifierFlags: [],
            timestamp: 1.0,
            windowNumber: win.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1.0
        ))
        let tinyMove = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: NSPoint(x: 122, y: 16),
            modifierFlags: [],
            timestamp: 1.01,
            windowNumber: win.windowNumber,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 1.0
        ))
        let up = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: NSPoint(x: 122, y: 16),
            modifierFlags: [],
            timestamp: 1.02,
            windowNumber: win.windowNumber,
            context: nil,
            eventNumber: 3,
            clickCount: 1,
            pressure: 0.0
        ))

        view.mouseDown(with: down)
        XCTAssertEqual(pointerDownCount, 1)
        XCTAssertEqual(pressEvents, [true])
        XCTAssertEqual(selectCount, 0)

        view.mouseDragged(with: tinyMove)
        XCTAssertEqual(dragPayloadCount, 0, "Sub-4pt micro-movement must never start a drag")

        view.mouseUp(with: up)
        XCTAssertEqual(pressEvents, [true, false])
        XCTAssertEqual(selectCount, 1, "Clean click must invoke onSelect synchronously on mouseUp with 0ms delay")
        XCTAssertEqual(dragPayloadCount, 0)

        // 2. Releasing well outside row bounds cancels selection cleanly.
        let outUp = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: NSPoint(x: 120, y: 200),
            modifierFlags: [],
            timestamp: 2.02,
            windowNumber: win.windowNumber,
            context: nil,
            eventNumber: 5,
            clickCount: 1,
            pressure: 0.0
        ))
        view.mouseDown(with: down)
        view.mouseUp(with: outUp)
        XCTAssertEqual(selectCount, 1, "Releasing outside row bounds must not trigger selection")

        // 3. Disabled mode (inline rename) passes hit-testing through completely.
        view.isEnabled = false
        XCTAssertNil(view.hitTest(NSPoint(x: 120, y: 16)))
    }

    @MainActor
    func testSidebarClickRevealPolicyStagePoolDefaultsAndSingleHopOpenAndRefreshDelta() async throws {
        let store = OrbitMacAppStore()
        XCTAssertEqual(store.stagePool.defaultTurnLimit, 24, "macOS stagePool must align with Tauri INITIAL_STAGE_TURN_WINDOW (24)")
        XCTAssertEqual(store.stagePool.maxActiveStores, 12)

        // 1. Clicking a sidebar row (`revealInSidebar: false`) switches selection WITHOUT bumping `sidebarScrollToSelectedNonce`.
        let initialNonce = store.sidebarScrollToSelectedNonce
        store.selectSession(hostId: "h1", agentId: "ag_1", revealInSidebar: false)
        XCTAssertEqual(store.activeScope, OrbitSessionScopeKey(hostId: "h1", agentId: "ag_1"))
        XCTAssertEqual(store.sidebarScrollToSelectedNonce, initialNonce)

        // 2. External navigation (default `revealInSidebar: true`, e.g., ⌘K / deep link) still reveals & scrolls when sidebar is populated.
        let core = try OrbitMobileCore.openInMemory()
        let stageStore = OrbitStageStore(scope: OrbitSessionScopeKey(hostId: "h1", agentId: "ag_1"), defaultTurnLimit: 24)
        await stageStore.openAndRefreshDelta(core: core, shouldConnectHost: false)
        XCTAssertTrue(stageStore.hasLoadedStage, "Single-hop openAndRefreshDelta must hydrate stage store cleanly")
        XCTAssertFalse(stageStore.isHydrating)
    }

    @MainActor
    func testOverviewLiquidGlassSurfaceGeometryAndBleedPassThroughHitTest() throws {
        // 1. Canonical concentric Liquid Glass corner radius & exact unclipped bleed geometry math.
        XCTAssertEqual(OrbitOverviewSurfaceStyle.cornerRadius, 18)
        XCTAssertEqual(
            OrbitOverviewHostBleedLayout.hostWidth,
            OrbitMacStageOverviewLogic.panelWidth
                + OrbitOverviewHostBleedLayout.leading
                + OrbitOverviewHostBleedLayout.trailing
        )
        // Visual card trailing edge = root.width + hostTrailingConstant - trailing == root.width - rightInset (16pt)
        XCTAssertEqual(
            -OrbitOverviewHostBleedLayout.hostTrailingConstant + OrbitOverviewHostBleedLayout.trailing,
            OrbitMacStageOverviewLogic.rightInset
        )
        // Visual card top edge = safeArea.top + hostTopConstant + top == safeArea.top + 12pt
        XCTAssertEqual(
            OrbitOverviewHostBleedLayout.hostTopConstant + OrbitOverviewHostBleedLayout.top,
            12
        )

        let bounds = CGRect(x: 0, y: 0, width: OrbitOverviewHostBleedLayout.hostWidth, height: 320)
        let flippedCard = OrbitOverviewHostBleedLayout.visibleCardRect(inBounds: bounds, isFlipped: true)
        XCTAssertEqual(flippedCard.origin.x, OrbitOverviewHostBleedLayout.leading, accuracy: 0.5)
        XCTAssertEqual(flippedCard.origin.y, OrbitOverviewHostBleedLayout.top, accuracy: 0.5)
        XCTAssertEqual(flippedCard.width, OrbitMacStageOverviewLogic.panelWidth, accuracy: 0.5)
        XCTAssertEqual(
            flippedCard.height,
            bounds.height - OrbitOverviewHostBleedLayout.top - OrbitOverviewHostBleedLayout.bottom,
            accuracy: 0.5
        )

        let unflippedCard = OrbitOverviewHostBleedLayout.visibleCardRect(inBounds: bounds, isFlipped: false)
        XCTAssertEqual(unflippedCard.origin.y, OrbitOverviewHostBleedLayout.bottom, accuracy: 0.5)
        XCTAssertEqual(unflippedCard.width, OrbitMacStageOverviewLogic.panelWidth, accuracy: 0.5)

        // 2. Unified Liquid Glass surface modifier uses identical concentric radius in docked & popover modes.
        let dockedModifier = OrbitOverviewSurfaceModifier(isDocked: true, palette: .raycastObsidian)
        let popoverModifier = OrbitOverviewSurfaceModifier(isDocked: false, palette: .light)
        XCTAssertEqual(dockedModifier.cornerRadius, OrbitOverviewSurfaceStyle.cornerRadius)
        XCTAssertEqual(popoverModifier.cornerRadius, OrbitOverviewSurfaceStyle.cornerRadius)

        // 3. Inline Stage Activity Wave directly opens a sole running subagent when Overview is hidden,
        //    and degrades to calm non-interactive text whenever Overview is already visible.
        let suite = "dev.orbit.macos.tests.overview.glass.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = OrbitMacWindowPreferences(defaults: defaults)
        let store = OrbitMacAppStore()
        store.workspacePanel = .conversation
        store.selectSession(hostId: "h1", agentId: "ag_glass", revealInSidebar: false)
        store.stageCanDockOverview = true
        prefs.isOverviewPanelOpen = false

        let liveSub = OrbitOverviewSubagentItem(
            id: "sub_1",
            hostId: "h1",
            hostName: nil,
            childAgentId: "ag_child_1",
            title: "Build Auditor",
            role: "auditor",
            provider: .codex,
            model: "gpt-5",
            status: .running,
            isManaged: true,
            updatedAtMs: 1_700_000_000_000,
            parentAgentId: "ag_glass"
        )
        let soleWave = try XCTUnwrap(
            OrbitMacStageOverviewLogic.resolveActivityWave(
                isForegroundRunning: false,
                subagents: [liveSub],
                backgroundTasks: [],
                armedTimers: [],
                activeGoal: nil
            )
        )
        XCTAssertEqual(
            OrbitMacStageOverviewLogic.resolveActivityWaveTapAction(
                model: soleWave,
                isOverviewVisible: prefs.isOverviewPanelOpen
            ),
            .openSubagent(liveSub),
            "Clicking a sole running subagent wave while Overview is hidden must jump straight into that subagent"
        )
        store.toggleOverviewPanel(preferences: prefs, openOverride: true)
        XCTAssertTrue(prefs.isOverviewPanelOpen)
        XCTAssertEqual(
            OrbitMacStageOverviewLogic.resolveActivityWaveTapAction(
                model: soleWave,
                isOverviewVisible: prefs.isOverviewPanelOpen
            ),
            .none,
            "Non-blocking Stage Activity Wave must stay passive text while Overview panel is already visible"
        )
    }

    @MainActor
    func testOverviewSectionRightChevronLayoutBriefingPersistenceAndCollapsibleTaskRow() throws {
        // 1. Briefing string-keyed section collapse state persists cleanly alongside `OrbitOverviewSectionID`.
        let suite = "dev.orbit.macos.tests.overview.sections.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let prefs = OrbitMacWindowPreferences(defaults: defaults)
        XCTAssertTrue(prefs.isOverviewSectionCollapsed(.touchedFiles))
        XCTAssertFalse(prefs.isOverviewSectionCollapsed(key: "briefing_completed"))
        prefs.toggleOverviewSection(key: "briefing_completed")
        prefs.toggleOverviewSection(key: "briefing_hosts")
        XCTAssertTrue(prefs.isOverviewSectionCollapsed(key: "briefing_completed"))
        XCTAssertTrue(prefs.isOverviewSectionCollapsed(key: "briefing_hosts"))

        let reloaded = OrbitMacWindowPreferences(defaults: defaults)
        XCTAssertTrue(reloaded.isOverviewSectionCollapsed(.touchedFiles))
        XCTAssertTrue(reloaded.isOverviewSectionCollapsed(key: "briefing_completed"))
        XCTAssertTrue(reloaded.isOverviewSectionCollapsed(key: "briefing_hosts"))

        // 2. Render real `OrbitOverviewSection` at 288pt inner card width and assert Tauri-aligned geometry:
        //    `[EYEBROW] [count] ... [headerAction] [trailingMeta] [20pt trailing chevron]`
        //    with exact right-edge chevron reservation (`288 - 3 - 20 - 4 = 261pt`) and clean collapse delta.
        var headerActionRect: CGRect = .zero
        var trailingMetaRect: CGRect = .zero
        var expandedBodyRect: CGRect = .zero

        let expandedSection = OrbitOverviewSection(
            title: "Modified Files",
            count: 4,
            isCollapsed: false,
            showTopDivider: true,
            onToggle: {},
            headerActionVisibility: .always,
            trailingMeta: {
                OrbitOverviewDiffStat(additions: 18, deletions: 5, palette: .raycastObsidian)
                    .background(
                        GeometryReader { proxy in
                            let rect = proxy.frame(in: .named("sec"))
                            Color.clear
                                .onAppear { trailingMetaRect = rect }
                                .onChange(of: rect) { _, next in trailingMetaRect = next }
                        }
                    )
            },
            headerAction: {
                Text("Action")
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 6)
                    .background(
                        GeometryReader { proxy in
                            let rect = proxy.frame(in: .named("sec"))
                            Color.clear
                                .onAppear { headerActionRect = rect }
                                .onChange(of: rect) { _, next in headerActionRect = next }
                        }
                    )
            }
        ) {
            Text("OrbitMacStageOverviewPanel.swift")
                .frame(height: 26)
                .background(
                    GeometryReader { proxy in
                        let rect = proxy.frame(in: .named("sec"))
                        Color.clear
                            .onAppear { expandedBodyRect = rect }
                            .onChange(of: rect) { _, next in expandedBodyRect = next }
                    }
                )
        }
        .frame(width: 288, alignment: .topLeading)
        .coordinateSpace(name: "sec")
        .environment(\.orbitPalette, .raycastObsidian)

        let collapsedSection = OrbitOverviewSection(
            title: "Modified Files",
            count: 4,
            isCollapsed: true,
            showTopDivider: true,
            onToggle: {},
            trailingMeta: {
                OrbitOverviewDiffStat(additions: 18, deletions: 5, palette: .raycastObsidian)
            }
        ) {
            Text("OrbitMacStageOverviewPanel.swift")
                .frame(height: 26)
        }
        .frame(width: 288, alignment: .topLeading)
        .environment(\.orbitPalette, .raycastObsidian)

        let host = NSHostingView(rootView: expandedSection)
        host.frame = NSRect(x: 0, y: 0, width: 288, height: 120)
        let win = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 288, height: 120),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.isReleasedWhenClosed = false
        win.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.03))
        host.layoutSubtreeIfNeeded()
        win.orderOut(nil)

        let collapsedSectionHost = NSHostingView(rootView: collapsedSection)

        XCTAssertGreaterThan(trailingMetaRect.width, 20, "Trailing DiffStat meta must render inside section header")
        XCTAssertGreaterThan(headerActionRect.width, 20, "Header action must render left of trailingMeta and chevron")
        XCTAssertLessThan(
            headerActionRect.maxX,
            trailingMetaRect.minX,
            "Header action must sit to the left of trailingMeta"
        )
        // Right-edge geometry proof: 288pt width - 3pt trailing inset - 20pt right-side chevron - 4pt gap = 261pt.
        XCTAssertEqual(
            trailingMetaRect.maxX,
            261.0,
            accuracy: 1.5,
            "Trailing meta must end immediately before the 20pt right-side disclosure chevron"
        )
        XCTAssertGreaterThan(
            expandedBodyRect.minY,
            32.0,
            "Expanded body must lay out cleanly beneath the top divider + 28pt section header"
        )
        XCTAssertGreaterThan(
            host.fittingSize.height,
            collapsedSectionHost.fittingSize.height + 20.0,
            "Expanded section must be taller than collapsed section by at least the body height"
        )

        // 3. `OrbitOverviewBackgroundTaskRow` renders cleanly in both collapsed and expanded disclosure states.
        let sampleTask = FfiSessionBackgroundTask(
            id: "bg_1",
            kind: .shell,
            title: "Build macOS target",
            subtitle: "xcodebuild",
            status: .running,
            startedAtMs: 1_000,
            command: "xcodebuild -scheme OrbitMac build",
            outputPreview: "Compiling OrbitMacStageOverviewPanel.swift...",
            logPath: "/tmp/orbit-build.log"
        )
        let collapsedHost = NSHostingView(
            rootView: OrbitOverviewBackgroundTaskRow(
                task: sampleTask,
                isExpanded: false,
                palette: .raycastObsidian,
                onToggleExpand: {},
                onOpenLog: { _ in }
            )
            .frame(width: 288)
        )
        let expandedHost = NSHostingView(
            rootView: OrbitOverviewBackgroundTaskRow(
                task: sampleTask,
                isExpanded: true,
                palette: .raycastObsidian,
                onToggleExpand: {},
                onOpenLog: { _ in }
            )
            .frame(width: 288)
        )
        XCTAssertGreaterThan(
            expandedHost.fittingSize.height,
            collapsedHost.fittingSize.height + 12,
            "Expanded background task row must reveal collapsible command/output details smoothly"
        )
    }

    @MainActor
    func testLinkHTMLMetadataParserFeishuPublicAuthRedirectEntitiesFaviconRankingAndSSRF() throws {
        // 1. Feishu-style public doc: bare shell `<title>飞书云文档</title>` upgraded via `og:title`
        //    with HTML entity decoding & protocol-relative CDN favicon resolution.
        let feishuURL = try XCTUnwrap(URL(string: "https://team.feishu.cn/docx/S12345abc"))
        let feishuPublicHTML = """
        <!doctype html>
        <html>
          <head>
            <meta charset="utf-8" />
            <title>飞书云文档</title>
            <meta property="og:site_name" content="飞书云文档" />
            <meta content="2026 Q4 &#x67b6;&#x6784;&#x8bc4;&#x5ba1; &amp; 规划 &mdash; Orbit" property="og:title" />
            <link rel="icon" type="image/svg+xml" href="/icon.svg" />
            <link rel="shortcut icon" sizes="32x32" href="//lf1-cdn-tos.bytegoofy.com/goofy/feishu/favicon.png" />
          </head>
          <body></body>
        </html>
        """
        let feishuMeta = OrbitLinkHTMLMetadataParser.parse(
            html: feishuPublicHTML,
            originalURL: feishuURL,
            finalURL: feishuURL
        )
        XCTAssertEqual(feishuMeta.title, "2026 Q4 架构评审 & 规划 — Orbit")
        XCTAssertEqual(feishuMeta.siteName, "飞书云文档")
        XCTAssertEqual(
            feishuMeta.faviconCandidates.first?.absoluteString,
            "https://lf1-cdn-tos.bytegoofy.com/goofy/feishu/favicon.png",
            "32x32 raster PNG/ICO icon must outrank SVG and resolve protocol-relative CDN URL"
        )

        // 2. Private auth-redirected Feishu doc: rejects login title (`登录 - 飞书`) while keeping Feishu favicon!
        let accountsURL = try XCTUnwrap(URL(string: "https://accounts.feishu.cn/accounts/page/login?redirect_uri=foo"))
        let feishuLoginHTML = """
        <html>
          <head>
            <title>登录 - 飞书</title>
            <link rel="icon" href="//sf1-cdn.feishucdn.com/obj/feishu/favicon.ico" />
          </head>
        </html>
        """
        let loginMeta = OrbitLinkHTMLMetadataParser.parse(
            html: feishuLoginHTML,
            originalURL: feishuURL,
            finalURL: accountsURL
        )
        XCTAssertNil(loginMeta.title, "Auth-redirected login page must never overwrite link title with '登录 - 飞书'")
        XCTAssertEqual(
            loginMeta.faviconCandidates.first?.absoluteString,
            "https://sf1-cdn.feishucdn.com/obj/feishu/favicon.ico",
            "Auth-redirected page must still extract the authentic site favicon"
        )

        // 3. Unhelpful / bot-challenge / error titles are filtered cleanly.
        XCTAssertTrue(OrbitLinkHTMLMetadataParser.isUnhelpfulPageTitle("Just a moment..."))
        XCTAssertTrue(OrbitLinkHTMLMetadataParser.isUnhelpfulPageTitle("403 Forbidden"))
        XCTAssertTrue(OrbitLinkHTMLMetadataParser.isUnhelpfulPageTitle("Sign in to GitHub"))
        XCTAssertTrue(OrbitLinkHTMLMetadataParser.isUnhelpfulPageTitle("登录 - 飞书"))
        XCTAssertFalse(OrbitLinkHTMLMetadataParser.isUnhelpfulPageTitle("Orbit Engineering Docs"))

        // 4. GB18030 / GBK Chinese HTML charset decoding works cleanly.
        let gbkEncoding = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringConvertIANACharSetNameToEncoding("gb18030" as CFString)
            )
        )
        let gbkHTML = "<html><head><meta charset=\"gbk\"><title>中文技术文档</title></head></html>"
        if let gbkData = gbkHTML.data(using: gbkEncoding) {
            let decoded = OrbitLinkHTMLMetadataParser.decodeHTMLString(data: gbkData, headerEncodingName: nil)
            let gbkMeta = OrbitLinkHTMLMetadataParser.parse(
                html: decoded,
                originalURL: try XCTUnwrap(URL(string: "https://legacy.example.cn/doc")),
                finalURL: try XCTUnwrap(URL(string: "https://legacy.example.cn/doc"))
            )
            XCTAssertEqual(gbkMeta.title, "中文技术文档")
        }

        // 5. SSRF redirect guard: blocks public -> loopback/metadata/private-LAN, permits normal & local previews.
        let publicOrigin = try XCTUnwrap(URL(string: "https://example.com/article"))
        XCTAssertFalse(
            OrbitLinkHTMLMetadataParser.isAllowedRedirect(
                from: publicOrigin,
                to: try XCTUnwrap(URL(string: "http://127.0.0.1:6868/api")),
                allowLoopback: false
            )
        )
        XCTAssertFalse(
            OrbitLinkHTMLMetadataParser.isAllowedRedirect(
                from: publicOrigin,
                to: try XCTUnwrap(URL(string: "http://169.254.169.254/latest/meta-data")),
                allowLoopback: false
            )
        )
        XCTAssertFalse(
            OrbitLinkHTMLMetadataParser.isAllowedRedirect(
                from: publicOrigin,
                to: try XCTUnwrap(URL(string: "http://10.0.0.1/admin")),
                allowLoopback: false
            )
        )
        XCTAssertTrue(
            OrbitLinkHTMLMetadataParser.isAllowedRedirect(
                from: feishuURL,
                to: accountsURL,
                allowLoopback: false
            )
        )
        XCTAssertTrue(
            OrbitLinkHTMLMetadataParser.isAllowedFetchURL(
                try XCTUnwrap(URL(string: "http://localhost:3000/")),
                allowLoopback: true
            )
        )
    }

    @MainActor
    func testOverviewLinkMetadataServiceEndToEndFetchFaviconDecodeHostShareAndDiskCacheReload() async throws {
        // Generate a real 32x32 PNG favicon in memory.
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 32,
            pixelsHigh: 32,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .calibratedRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.systemTeal.setFill()
        NSRect(x: 0, y: 0, width: 32, height: 32).fill()
        NSGraphicsContext.restoreGraphicsState()
        let pngData = try XCTUnwrap(rep.representation(using: .png, properties: [:]))

        let docURLString = "https://mockteam.feishu.cn/docx/OrbitSpec"
        let siblingURLString = "https://mockteam.feishu.cn/docx/OtherDoc"
        let iconURLString = "https://mockcdn.feishucdn.com/feishu-icon.png"
        let htmlBytes = Data("""
        <!doctype html>
        <html>
          <head>
            <meta charset="utf-8" />
            <title>Orbit 架构设计文档 - 飞书云文档</title>
            <link rel="icon" type="image/png" sizes="32x32" href="\(iconURLString)" />
          </head>
          <body><p>Hello</p></body>
        </html>
        """.utf8)

        OrbitMockLinkURLProtocol.setResponses([
            docURLString: (200, "text/html; charset=utf-8", htmlBytes),
            iconURLString: (200, "image/png", pngData),
        ])
        defer { OrbitMockLinkURLProtocol.clear() }

        let tempCacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbit-link-meta-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempCacheDir) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OrbitMockLinkURLProtocol.self]

        let service = OrbitOverviewLinkMetadataService(
            cacheDirectory: tempCacheDir,
            sessionConfiguration: config
        )
        await service.resolveNow(url: docURLString, isLocal: false)

        let meta = try XCTUnwrap(service.metadata(for: docURLString))
        XCTAssertEqual(meta.title, "Orbit 架构设计文档 - 飞书云文档")
        XCTAssertEqual(meta.faviconURL, iconURLString)
        XCTAssertNotNil(service.favicon(for: docURLString), "Decoded Retina favicon must be available for resolved URL")
        XCTAssertNotNil(
            service.favicon(for: siblingURLString),
            "Sibling URL on same host must immediately inherit cached host favicon while loading"
        )

        // Allow debounced disk index + icon write to flush, then reload from a fresh service instance.
        try await Task.sleep(nanoseconds: 550_000_000)
        let reloadedService = OrbitOverviewLinkMetadataService(
            cacheDirectory: tempCacheDir,
            sessionConfiguration: config
        )
        XCTAssertEqual(
            reloadedService.metadata(for: docURLString)?.title,
            "Orbit 架构设计文档 - 飞书云文档",
            "Title metadata must reload immediately from bounded disk cache"
        )
        // Cold disk favicon reload is intentionally asynchronous off the main thread so
        // `OrbitOverviewLinkRow.body` never blocks on disk I/O during layout/scrolling.
        _ = reloadedService.favicon(for: docURLString)
        let deadline = Date().addingTimeInterval(1.0)
        while reloadedService.favicon(for: docURLString) == nil && Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertNotNil(
            reloadedService.favicon(for: docURLString),
            "Favicon PNG must reload cleanly off the main thread from bounded disk cache"
        )
    }

    @MainActor
    func testCollapsedThinkingRowNeverLeaksHeadlineAndLocalizesAcrossLocales() {
        let langKey = OrbitL10n.languageDefaultsKey
        let previousPref = UserDefaults.standard.object(forKey: langKey)
        defer {
            if let previousPref {
                UserDefaults.standard.set(previousPref, forKey: langKey)
            } else {
                UserDefaults.standard.removeObject(forKey: langKey)
            }
            OrbitL10n.invalidateCache()
        }

        let setLocale: (String) -> Void = { code in
            UserDefaults.standard.set(code, forKey: langKey)
            OrbitL10n.invalidateCache()
        }

        let thoughtWithVerboseHeadline = FfiTimelineItem.assistantThinking(
            seq: 10,
            itemId: "think-10",
            text: "这是一段非常详细的内部思考过程，不应该在折叠态直接展示出来。",
            headline: "这是一段非常详细的内部思考过程，不应该在折叠态直接展示出来。",
            timestampMs: 1_000
        )
        let followUpTool = FfiTimelineItem.toolCall(
            seq: 11,
            callId: "tool-11",
            status: .completed,
            summaryTitle: "Read file",
            previewBody: nil,
            detail: .fileRead(path: "/repo/Sources/App.swift", startLine: 1, endLine: 20),
            stepDescriptor: nil,
            diffFiles: [],
            timestampMs: 6_000
        )
        let resolvedDuration = OrbitMacStageLogic.resolveThinkingDurationMs(
            in: [thoughtWithVerboseHeadline, followUpTool],
            at: 0,
            groupThoughtDurationMs: nil
        )
        XCTAssertEqual(resolvedDuration, 5_000)

        let singleThoughtDuration = OrbitMacStageLogic.resolveThinkingDurationMs(
            in: [thoughtWithVerboseHeadline],
            at: 0,
            groupThoughtDurationMs: 12_000
        )
        XCTAssertEqual(singleThoughtDuration, 12_000)

        setLocale("en")
        XCTAssertEqual(
            OrbitMacStageLogic.resolveThinkingRowLabel(isActivelyThinking: true, thoughtDurationMs: nil),
            "Thinking…"
        )
        XCTAssertEqual(
            OrbitMacStageLogic.resolveThinkingRowLabel(isActivelyThinking: false, thoughtDurationMs: nil),
            "Thought about it"
        )
        XCTAssertEqual(
            OrbitMacStageLogic.resolveThinkingRowLabel(isActivelyThinking: false, thoughtDurationMs: resolvedDuration),
            "Thought for 5s"
        )

        setLocale("zh-Hans")
        XCTAssertEqual(
            OrbitMacStageLogic.resolveThinkingRowLabel(isActivelyThinking: true, thoughtDurationMs: nil),
            "思考中…"
        )
        XCTAssertEqual(
            OrbitMacStageLogic.resolveThinkingRowLabel(isActivelyThinking: false, thoughtDurationMs: nil),
            "已思考"
        )
        XCTAssertEqual(
            OrbitMacStageLogic.resolveThinkingRowLabel(isActivelyThinking: false, thoughtDurationMs: resolvedDuration),
            "思考用时 5秒"
        )
        XCTAssertFalse(
            OrbitMacStageLogic.resolveThinkingRowLabel(isActivelyThinking: false, thoughtDurationMs: nil)
                .contains("不应该在折叠态")
        )

        setLocale("ja")
        XCTAssertEqual(
            OrbitMacStageLogic.resolveThinkingRowLabel(isActivelyThinking: true, thoughtDurationMs: nil),
            "思考中…"
        )
        XCTAssertEqual(
            OrbitMacStageLogic.resolveThinkingRowLabel(isActivelyThinking: false, thoughtDurationMs: nil),
            "思考完了"
        )
        XCTAssertEqual(
            OrbitMacStageLogic.resolveThinkingRowLabel(isActivelyThinking: false, thoughtDurationMs: resolvedDuration),
            "5秒間思考"
        )
    }

    @MainActor
    func testDynamicStageLocalizationAndTauriCopyParityAcrossEnZhJa() {
        let langKey = OrbitL10n.languageDefaultsKey
        let previousPref = UserDefaults.standard.object(forKey: langKey)
        defer {
            if let previousPref {
                UserDefaults.standard.set(previousPref, forKey: langKey)
            } else {
                UserDefaults.standard.removeObject(forKey: langKey)
            }
            OrbitL10n.invalidateCache()
        }

        let setLocale: (String) -> Void = { code in
            UserDefaults.standard.set(code, forKey: langKey)
            OrbitL10n.invalidateCache()
        }

        let rustEditDescriptor = FfiToolStepDescriptor(
            kind: .fileEdit,
            verb: "Edited",
            target: "/repo/Sources/App.swift",
            secondaryMeta: nil,
            openPath: "/repo/Sources/App.swift",
            additions: 4,
            deletions: 1,
            exitCode: nil,
            isRunning: false,
            isFailed: false,
            isDenied: false,
            hasExpandableDetail: true,
            iconKind: .fileEdit
        )
        let editDetail = FfiToolCallDetail.fileEdit(
            path: "/repo/Sources/App.swift",
            unifiedDiff: "@@ -1 +1 @@\n-old\n+new\n"
        )
        let editItem = FfiTimelineItem.toolCall(
            seq: 1,
            callId: "c1",
            status: .completed,
            summaryTitle: "Edit App.swift",
            previewBody: nil,
            detail: editDetail,
            stepDescriptor: rustEditDescriptor,
            diffFiles: [],
            timestampMs: 1_000
        )
        let shellItem = FfiTimelineItem.toolCall(
            seq: 2,
            callId: "c2",
            status: .completed,
            summaryTitle: "Run tests",
            previewBody: nil,
            detail: .shell(command: "swift test", cwd: "/repo", exitCode: 0, outputPreview: "ok"),
            stepDescriptor: nil,
            diffFiles: [],
            timestampMs: 2_000
        )
        let liveReadItem = FfiTimelineItem.toolCall(
            seq: 3,
            callId: "c3",
            status: .running,
            summaryTitle: "Read main.rs",
            previewBody: nil,
            detail: .fileRead(path: "/repo/src/main.rs", startLine: 1, endLine: 40),
            stepDescriptor: nil,
            diffFiles: [],
            timestampMs: 3_000
        )

        // English
        setLocale("en")
        XCTAssertEqual(OrbitMacStageLogic.formatCompactDuration(ms: 125_000), "2m 5s")
        XCTAssertEqual(
            OrbitMacStageLogic.resolveToolStep(
                status: .completed,
                summaryTitle: "Edit App.swift",
                detail: editDetail,
                descriptor: rustEditDescriptor,
                diffFiles: [],
                cwd: "/repo"
            ).verb,
            "Edited"
        )
        XCTAssertEqual(OrbitL10n.tr("overview.review", defaultValue: "Review"), "Review")
        XCTAssertEqual(OrbitL10n.tr("overview.archiveDone", defaultValue: "Archive done"), "Archive done")
        XCTAssertEqual(OrbitL10n.fmtKey("media.savedTo", defaultValue: "Saved %@", "diagram.png"), "Saved diagram.png")
        XCTAssertEqual(OrbitL10n.tr("accounts.loginCopyCode", defaultValue: "Copy code"), "Copy code")
        XCTAssertEqual(OrbitL10n.tr("Needs You"), "Needs you")
        XCTAssertEqual(OrbitL10n.tr("Handled For You"), "Handled for you")
        XCTAssertEqual(OrbitL10n.tr("Fork Conversation"), "Fork conversation")
        XCTAssertEqual(OrbitL10n.tr("Reclaim Conversation"), "Reclaim conversation")

        // Simplified Chinese (1:1 with Tauri zh-CN.ts)
        setLocale("zh-Hans")
        XCTAssertEqual(OrbitMacStageLogic.formatCompactDuration(ms: 125_000), "2分5秒")
        XCTAssertEqual(OrbitMacStageLogic.formatCompactDuration(ms: 4_500_000), "1小时15分")
        XCTAssertEqual(
            OrbitMacStageLogic.resolveToolStep(
                status: .completed,
                summaryTitle: "Edit App.swift",
                detail: editDetail,
                descriptor: rustEditDescriptor,
                diffFiles: [],
                cwd: "/repo"
            ).verb,
            "已修改"
        )
        let zhSummary = OrbitMacStageLogic.localizeWorkSummary(items: [editItem, shellItem])
        XCTAssertEqual(zhSummary.label, "已编辑文件、已运行命令")
        let zhLiveSummary = OrbitMacStageLogic.localizeWorkSummary(items: [editItem, liveReadItem])
        XCTAssertEqual(zhLiveSummary.liveLabel, "正在读取 main.rs…")
        XCTAssertEqual(OrbitMacStageLogic.localizeWakeupLabel("Heartbeat wakeup"), "心跳唤醒")
        XCTAssertEqual(OrbitMacStageLogic.localizeWakeupLabel("Resumed from background task"), "已从后台任务恢复")
        XCTAssertEqual(OrbitL10n.tr("overview.review", defaultValue: "Review"), "审查变更")
        XCTAssertEqual(OrbitL10n.tr("sidePanel.actionReview", defaultValue: "Review"), "代码审查")
        XCTAssertEqual(OrbitL10n.tr("briefing.reviewAction", defaultValue: "Review"), "审阅")
        XCTAssertEqual(OrbitL10n.fmtKey("media.savedTo", defaultValue: "Saved %@", "diagram.png"), "已保存 diagram.png")
        XCTAssertEqual(OrbitL10n.tr("accounts.loginCopyCode", defaultValue: "Copy code"), "复制验证码")
        XCTAssertEqual(OrbitL10n.tr("overview.archiveDone", defaultValue: "Archive done"), "归档已完成")
        XCTAssertEqual(OrbitL10n.tr("Needs You"), "需要你")
        XCTAssertEqual(OrbitL10n.tr("Handled For You"), "已替你处理")
        XCTAssertEqual(OrbitL10n.tr("Fork Conversation"), "分叉对话")
        XCTAssertEqual(OrbitL10n.tr("Reclaim Conversation"), "收回会话")
        XCTAssertEqual(OrbitL10n.tr("Send Output to Composer"), "发送输出到输入框")
        XCTAssertEqual(OrbitL10n.tr("Unlock Vault"), "解锁保管库")
        XCTAssertEqual(OrbitL10n.tr("permissionRules.toolShell", defaultValue: "Shell"), "终端命令")
        XCTAssertEqual(OrbitL10n.tr("memory.catArchitecture", defaultValue: "Architecture"), "架构")
        XCTAssertEqual(OrbitL10n.tr("im.larkLabel", defaultValue: "Lark / Feishu"), "飞书 / Lark")
        XCTAssertEqual(OrbitL10n.fmtKey("stage.workedFor", defaultValue: "Worked for %@", "5秒"), "处理用时 5秒")

        // Japanese (1:1 with Tauri ja.ts)
        setLocale("ja")
        XCTAssertEqual(OrbitMacStageLogic.formatCompactDuration(ms: 125_000), "2分5秒")
        XCTAssertEqual(OrbitMacStageLogic.formatCompactDuration(ms: 4_500_000), "1時間15分")
        XCTAssertEqual(
            OrbitMacStageLogic.resolveToolStep(
                status: .completed,
                summaryTitle: "Edit App.swift",
                detail: editDetail,
                descriptor: rustEditDescriptor,
                diffFiles: [],
                cwd: "/repo"
            ).verb,
            "編集済み"
        )
        let jaSummary = OrbitMacStageLogic.localizeWorkSummary(items: [editItem, shellItem])
        XCTAssertEqual(jaSummary.label, "ファイルを編集、コマンドを実行")
        let jaLiveSummary = OrbitMacStageLogic.localizeWorkSummary(items: [editItem, liveReadItem])
        XCTAssertEqual(jaLiveSummary.liveLabel, "main.rs を読み取り中…")
        XCTAssertEqual(OrbitMacStageLogic.localizeWakeupLabel("Heartbeat wakeup"), "ハートビートで再開")
        XCTAssertEqual(OrbitMacStageLogic.localizeWakeupLabel("Resumed from background task"), "バックグラウンドタスクから再開")
        XCTAssertEqual(OrbitL10n.tr("overview.review", defaultValue: "Review"), "変更レビュー")
        XCTAssertEqual(OrbitL10n.tr("sidePanel.actionReview", defaultValue: "Review"), "レビュー")
        XCTAssertEqual(OrbitL10n.tr("briefing.reviewAction", defaultValue: "Review"), "確認")
        XCTAssertEqual(OrbitL10n.fmtKey("media.savedTo", defaultValue: "Saved %@", "diagram.png"), "diagram.png を保存しました")
        XCTAssertEqual(OrbitL10n.tr("overview.archiveDone", defaultValue: "Archive done"), "完了をアーカイブ")
        XCTAssertEqual(OrbitL10n.tr("Reclaim Conversation"), "会話を回収")
        XCTAssertEqual(OrbitL10n.tr("Send Output to Composer"), "出力を入力欄に送る")
        XCTAssertEqual(OrbitL10n.tr("Unlock Vault"), "保管庫のロック解除")
        XCTAssertEqual(OrbitL10n.fmtKey("stage.workedFor", defaultValue: "Worked for %@", "5秒"), "5秒間作業")
    }

    @MainActor
    func testTurnFooterCopyForkAndTimestampShareUnifiedRestingColorInLightAndDarkModes() throws {
        let footer = OrbitStageTurnFooterModel(
            replyText: "Verified reply text",
            forkUpToSeq: 42,
            showFork: true,
            completedAtMs: Int64(Date().timeIntervalSince1970 * 1_000) - 120_000
        )
        let router = OrbitMacStageActionRouter()
        router.onRequestFork = { _, _ in }

        func findPopUpButtons(in view: NSView) -> [NSPopUpButton] {
            var found: [NSPopUpButton] = []
            if let popup = view as? NSPopUpButton {
                found.append(popup)
            }
            for child in view.subviews {
                found.append(contentsOf: findPopUpButtons(in: child))
            }
            return found
        }

        func verifyAppearance(palette: OrbitPalette, appearanceName: NSAppearance.Name, label: String) throws {
            let hoverState = OrbitTurnHoverState()
            let view = OrbitMacTurnFooterView(
                footer: footer,
                isLastTurn: true,
                hoverState: hoverState,
                canForkWorktree: true,
                router: router
            )
            .padding(.horizontal, 8)
            .frame(width: 180, height: 32, alignment: .leading)
            .background(palette.canvas)
            .environment(\.orbitPalette, palette)

            let win = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 180, height: 32),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            win.appearance = NSAppearance(named: appearanceName)
            let host = NSHostingView(rootView: view)
            host.frame = NSRect(x: 0, y: 0, width: 180, height: 32)
            win.contentView = host
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.08))

            XCTAssertTrue(
                findPopUpButtons(in: host).isEmpty,
                "\(label): Fork control must not use AppKit NSPopUpButton/Menu(.borderlessButton) which overrides foregroundStyle"
            )

            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)

            let scaleX = Double(rep.pixelsWide) / 180.0
            let bgPixel = try XCTUnwrap(rep.colorAt(x: 2, y: 2)?.usingColorSpace(.sRGB))

            func peakRGB(ptStart: Double, ptEnd: Double) -> (r: Int, g: Int, b: Int, dist: Double) {
                let x0 = max(0, Int(floor(ptStart * scaleX)))
                let x1 = min(rep.pixelsWide, Int(ceil(ptEnd * scaleX)))
                var bestDist = -1.0
                var best = (0, 0, 0)
                for y in 0..<rep.pixelsHigh {
                    for x in x0..<x1 {
                        guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                        let d = abs(Double(c.redComponent - bgPixel.redComponent))
                            + abs(Double(c.greenComponent - bgPixel.greenComponent))
                            + abs(Double(c.blueComponent - bgPixel.blueComponent))
                        if d > bestDist {
                            bestDist = d
                            best = (
                                Int(round(c.redComponent * 255)),
                                Int(round(c.greenComponent * 255)),
                                Int(round(c.blueComponent * 255))
                            )
                        }
                    }
                }
                return (best.0, best.1, best.2, bestDist)
            }

            // Layout inside 8pt leading padding: Copy [8..30], Fork [34..56], Timestamp [62..170]
            let copyPeak = peakRGB(ptStart: 8, ptEnd: 30)
            let forkPeak = peakRGB(ptStart: 34, ptEnd: 56)
            let timePeak = peakRGB(ptStart: 62, ptEnd: 170)

            XCTAssertGreaterThan(copyPeak.dist, 0.1, "\(label): Copy icon must visibly render")
            XCTAssertGreaterThan(forkPeak.dist, 0.1, "\(label): Fork icon must visibly render")
            XCTAssertGreaterThan(timePeak.dist, 0.1, "\(label): Timestamp label must visibly render")

            XCTAssertLessThanOrEqual(
                abs(copyPeak.r - forkPeak.r) + abs(copyPeak.g - forkPeak.g) + abs(copyPeak.b - forkPeak.b),
                12,
                "\(label): Copy \(copyPeak) and Fork \(forkPeak) must share the exact same resting tint"
            )
            XCTAssertLessThanOrEqual(
                abs(forkPeak.r - timePeak.r) + abs(forkPeak.g - timePeak.g) + abs(forkPeak.b - timePeak.b),
                18,
                "\(label): Fork \(forkPeak) and Timestamp \(timePeak) must share the exact same resting tint"
            )
        }

        try verifyAppearance(palette: .light, appearanceName: .aqua, label: "Light")
        try verifyAppearance(palette: .raycastObsidian, appearanceName: .darkAqua, label: "Dark")
    }

    @MainActor
    func testSidebarProjectHostBadgeHidesLocalHostAndMatchesTauriMultiHostRule() {
        let localHost = FfiHostCard(
            hostId: "host-local",
            displayName: "Jess MacBook",
            hostname: "jess-mbp.local",
            customName: nil,
            sshAlias: nil,
            routeMode: .auto,
            remoteDaemonPort: 6868,
            customDirectEndpoint: nil,
            viaSshTunnel: false,
            lastPingMs: 1,
            daemonVersion: "0.16.4",
            daemonProtocolVersion: 1,
            clientProtocolVersion: 1,
            osArch: "macos-aarch64",
            daemonPubkeyB64: "pk-local",
            directEndpoints: ["http://127.0.0.1:6868"],
            relayUrl: nil,
            connectionState: .onlineDirect,
            lastError: nil,
            availableProviders: [.claudeCode],
            workspaceCount: 1,
            agentCount: 1,
            pendingApprovalCount: 0,
            supportsServerQueue: true,
            isLocal: true,
            meshParticipate: false
        )
        let remoteHost = FfiHostCard(
            hostId: "host-remote",
            displayName: "Linux Devbox",
            hostname: "devbox.internal",
            customName: nil,
            sshAlias: "devbox",
            routeMode: .sshTunnel,
            remoteDaemonPort: 6868,
            customDirectEndpoint: nil,
            viaSshTunnel: true,
            lastPingMs: 18,
            daemonVersion: "0.16.4",
            daemonProtocolVersion: 1,
            clientProtocolVersion: 1,
            osArch: "linux-x86_64",
            daemonPubkeyB64: "pk-remote",
            directEndpoints: ["http://10.0.0.12:6868"],
            relayUrl: nil,
            connectionState: .onlineDirect,
            lastError: nil,
            availableProviders: [.codex],
            workspaceCount: 1,
            agentCount: 1,
            pendingApprovalCount: 0,
            supportsServerQueue: true,
            isLocal: false,
            meshParticipate: true
        )

        // Direct rule checks matching Tauri `showRemoteHostTag = !singleHostMode && !isLocalHostCard(host)`.
        XCTAssertFalse(OrbitMacSidebarPresentation.shouldShowProjectHostBadge(host: localHost, multiHost: false))
        XCTAssertFalse(OrbitMacSidebarPresentation.shouldShowProjectHostBadge(host: localHost, multiHost: true))
        XCTAssertFalse(OrbitMacSidebarPresentation.shouldShowProjectHostBadge(host: remoteHost, multiHost: false))
        XCTAssertTrue(OrbitMacSidebarPresentation.shouldShowProjectHostBadge(host: remoteHost, multiHost: true))
        XCTAssertFalse(OrbitMacSidebarPresentation.shouldShowProjectHostBadge(host: nil, multiHost: true))

        // End-to-end verification through `OrbitMacSidebarStructuralIndex.buildRows`.
        let localProj = FfiSidebarProjectGroup(
            id: "proj-local",
            hostId: localHost.hostId,
            name: "orbit",
            primaryCwd: "/Users/jess/Code/orbit",
            directories: ["/Users/jess/Code/orbit"],
            gitBranch: "main",
            isGitRepo: true,
            nestedGitRepos: [],
            pinnedProjectId: "pin-local",
            isHomeWorkspace: false,
            sortWeightMs: 200,
            sortOrderKey: "01",
            conversations: [],
            workspaces: [],
            unclassifiedConversations: []
        )
        let remoteProj = FfiSidebarProjectGroup(
            id: "proj-remote",
            hostId: remoteHost.hostId,
            name: "backend",
            primaryCwd: "/srv/backend",
            directories: ["/srv/backend"],
            gitBranch: "main",
            isGitRepo: true,
            nestedGitRepos: [],
            pinnedProjectId: "pin-remote",
            isHomeWorkspace: false,
            sortWeightMs: 100,
            sortOrderKey: "02",
            conversations: [],
            workspaces: [],
            unclassifiedConversations: []
        )
        let sidebar = FfiFleetSidebar(
            revision: 1,
            projects: [localProj, remoteProj],
            launchpadProjects: [],
            needsAttention: [],
            pinnedConversations: [],
            sort: .recent,
            filter: .all
        )

        let index = OrbitMacSidebarStructuralIndex(
            sidebar: sidebar,
            hosts: [localHost, remoteHost],
            hostsSignature: 1
        )
        let rows = index.buildFlatRows(
            selectedHostId: nil,
            selectedAgentId: nil,
            isConversationMode: true,
            isDraftNewSession: false,
            hasFilterActive: false,
            bootIsReady: true,
            isProjectCollapsed: { _ in false },
            collapsedWorkspaceIds: [],
            expandedMoreProjectIds: []
        )

        let projectModels: [String: OrbitSidebarProjectHeaderModel] = rows.reduce(into: [:]) { acc, row in
            if case let .projectHeader(model) = row {
                acc[model.projectId] = model
            }
        }
        XCTAssertEqual(projectModels["proj-local"]?.showHostName, false, "Local host project must never show host badge")
        XCTAssertEqual(projectModels["proj-remote"]?.showHostName, true, "Remote host project must show host badge in multi-host mode")
    }

    @MainActor
    func testToolbarBranchPrefersFullDisplayAndStageTraceHierarchyMaintainsFourTiers() {
        // 1. Toolbar breadcrumb reserves generous width so long branch names display without premature truncation.
        XCTAssertGreaterThanOrEqual(OrbitMacToolbarBreadcrumbView.maxPreferredWidth, 900)
        XCTAssertGreaterThanOrEqual(OrbitMacToolbarBreadcrumbView.maxBranchDisplayWidth, 320)
        XCTAssertGreaterThanOrEqual(OrbitMacToolbarBreadcrumbView.minTitleDisplayWidth, 96)

        // 1a. Deterministic width allocation across all toolbar scenarios.
        let spacing: CGFloat = 7
        let maxBranch: CGFloat = OrbitMacToolbarBreadcrumbView.maxBranchDisplayWidth
        let minTitle: CGFloat = OrbitMacToolbarBreadcrumbView.minTitleDisplayWidth

        // Short branch + long title: branch NEVER expands beyond natural width; title takes the rest.
        let shortBranchAlloc = OrbitToolbarTitleAndBranchLayout.allocateWidths(
            availableWidth: 420,
            titleNaturalWidth: 360,
            branchNaturalWidth: 56,
            spacing: spacing,
            maxBranchWidth: maxBranch,
            minTitleFloor: minTitle
        )
        XCTAssertEqual(shortBranchAlloc.branchWidth, 56, accuracy: 0.5)
        XCTAssertEqual(shortBranchAlloc.titleWidth, 357, accuracy: 0.5)

        // Long title + normal branch on generous toolbar: branch renders 100% full, title stays wide.
        let fullBranchAlloc = OrbitToolbarTitleAndBranchLayout.allocateWidths(
            availableWidth: 540,
            titleNaturalWidth: 400,
            branchNaturalWidth: 245,
            spacing: spacing,
            maxBranchWidth: maxBranch,
            minTitleFloor: minTitle
        )
        XCTAssertEqual(fullBranchAlloc.branchWidth, 245, accuracy: 0.5)
        XCTAssertEqual(fullBranchAlloc.titleWidth, 288, accuracy: 0.5)

        // Narrow window: title NEVER collapses to zero; both title and branch remain visible.
        let narrowAlloc = OrbitToolbarTitleAndBranchLayout.allocateWidths(
            availableWidth: 260,
            titleNaturalWidth: 400,
            branchNaturalWidth: 245,
            spacing: spacing,
            maxBranchWidth: maxBranch,
            minTitleFloor: minTitle
        )
        XCTAssertGreaterThanOrEqual(narrowAlloc.titleWidth, 95)
        XCTAssertGreaterThanOrEqual(narrowAlloc.branchWidth, 120)
        XCTAssertLessThanOrEqual(narrowAlloc.totalWidth, 260.5)

        // Short title + short branch: total width hugs natural sum tightly (zero empty expansion).
        let compactAlloc = OrbitToolbarTitleAndBranchLayout.allocateWidths(
            availableWidth: 600,
            titleNaturalWidth: 64,
            branchNaturalWidth: 56,
            spacing: spacing,
            maxBranchWidth: maxBranch,
            minTitleFloor: minTitle
        )
        XCTAssertEqual(compactAlloc.titleWidth, 64, accuracy: 0.5)
        XCTAssertEqual(compactAlloc.branchWidth, 56, accuracy: 0.5)
        XCTAssertEqual(compactAlloc.totalWidth, 127, accuracy: 0.5)

        // 1b. Real AppKit + SwiftUI NSHostingView rendered-geometry verification (catches greedy frame bugs).
        final class FrameProbeBox {
            var titleWidth: CGFloat = 0
            var branchWidth: CGFloat = 0
            var titleMaxX: CGFloat = 0
            var branchMinX: CGFloat = 0
        }

        func measureRenderedToolbarPair(
            title: String,
            branch: String,
            containerWidth: CGFloat
        ) -> (titleWidth: CGFloat, branchWidth: CGFloat, titleMaxX: CGFloat, branchMinX: CGFloat, fittingWidth: CGFloat) {
            let probe = FrameProbeBox()
            let view = OrbitToolbarTitleAndBranchLayout(
                spacing: 7,
                maxBranchWidth: OrbitMacToolbarBreadcrumbView.maxBranchDisplayWidth,
                minTitleFloor: OrbitMacToolbarBreadcrumbView.minTitleDisplayWidth
            ) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .background(
                        GeometryReader { geo in
                            Color.clear.onAppear {
                                let frame = geo.frame(in: .named("toolbar-pair"))
                                probe.titleWidth = frame.width
                                probe.titleMaxX = frame.maxX
                            }
                        }
                    )
                HStack(spacing: 3) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 10, weight: .medium))
                        .fixedSize()
                    Text(branch)
                        .font(.system(size: 11, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .padding(.horizontal, 7)
                .frame(height: 20)
                .background(Color(nsColor: .quaternarySystemFill), in: Capsule())
                .background(
                    GeometryReader { geo in
                        Color.clear.onAppear {
                            let frame = geo.frame(in: .named("toolbar-pair"))
                            probe.branchWidth = frame.width
                            probe.branchMinX = frame.minX
                        }
                    }
                )
            }
            .coordinateSpace(name: "toolbar-pair")
            .frame(height: 28)

            let hosting = NSHostingView(rootView: view)
            hosting.sizingOptions = [.intrinsicContentSize]
            let fittingWidth = hosting.fittingSize.width
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: containerWidth, height: 40),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            hosting.frame = NSRect(x: 0, y: 6, width: containerWidth, height: 28)
            window.contentView = hosting
            window.layoutIfNeeded()
            hosting.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            return (probe.titleWidth, probe.branchWidth, probe.titleMaxX, probe.branchMinX, fittingWidth)
        }

        // Case A: Short branch (`main`) must hug `main` tightly (< 80pt) and NEVER starve the title.
        let shortBranchRendered = measureRenderedToolbarPair(
            title: "优化一下侧边栏项目列表",
            branch: "main",
            containerWidth: 480
        )
        XCTAssertGreaterThan(shortBranchRendered.titleWidth, 120, "Title must remain fully rendered beside short branch")
        XCTAssertGreaterThan(shortBranchRendered.branchWidth, 35)
        XCTAssertLessThan(shortBranchRendered.branchWidth, 85, "Short branch pill must hug its text instead of stretching to maxBranchDisplayWidth")
        XCTAssertLessThanOrEqual(shortBranchRendered.titleMaxX, shortBranchRendered.branchMinX + 0.5)

        // Case B: Long branch (`perf/macos-sidebar-switch-latency`) renders in full on generous width while title stays clearly visible.
        let longBranchWide = measureRenderedToolbarPair(
            title: "拉一下远程主分支最新的代码，基于主分支帮我做一些性能优化",
            branch: "perf/macos-sidebar-switch-latency",
            containerWidth: 560
        )
        XCTAssertGreaterThan(longBranchWide.titleWidth, 200, "Title must stay wide and visible alongside full branch")
        XCTAssertGreaterThan(longBranchWide.branchWidth, 220, "Normal long branch should display in full without premature truncation")
        XCTAssertLessThan(longBranchWide.branchWidth, 300, "Branch pill must hug its actual text width without extra empty space")
        XCTAssertLessThanOrEqual(longBranchWide.titleMaxX, longBranchWide.branchMinX + 0.5)

        // Case C: Tight width (`260pt`) keeps BOTH title and branch visible with zero overlap.
        let longBranchNarrow = measureRenderedToolbarPair(
            title: "拉一下远程主分支最新的代码，基于主分支帮我做一些性能优化",
            branch: "perf/macos-sidebar-switch-latency",
            containerWidth: 260
        )
        XCTAssertGreaterThanOrEqual(longBranchNarrow.titleWidth, 95, "Title must never vanish on narrow toolbar widths")
        XCTAssertGreaterThanOrEqual(longBranchNarrow.branchWidth, 120, "Branch must remain readable on narrow toolbar widths")
        XCTAssertLessThanOrEqual(longBranchNarrow.titleMaxX, longBranchNarrow.branchMinX + 0.5)

        // 2. Native macOS 4-tier Stage reading & step-trace contrast hierarchy across Light and Dark palettes.
        for palette in [OrbitPalette.light, OrbitPalette.raycastObsidian] {
            let settledFold = OrbitStageTraceHierarchy.foldHeaderForeground(
                isActive: false, isHovered: false, hasFailure: false, in: palette
            )
            let activeFold = OrbitStageTraceHierarchy.foldHeaderForeground(
                isActive: true, isHovered: false, hasFailure: false, in: palette
            )
            let hoveredFold = OrbitStageTraceHierarchy.foldHeaderForeground(
                isActive: false, isHovered: true, hasFailure: false, in: palette
            )
            let failedFold = OrbitStageTraceHierarchy.foldHeaderForeground(
                isActive: false, isHovered: false, hasFailure: true, in: palette
            )
            XCTAssertEqual(settledFold, palette.fgMuted, "Settled step fold header must recede to fgMuted")
            XCTAssertEqual(activeFold, palette.fgSecondary, "Active running step header uses fgSecondary")
            XCTAssertEqual(hoveredFold, palette.fgPrimary, "Hovered step fold elevates to fgPrimary")
            XCTAssertEqual(failedFold, palette.danger, "Failed step fold preserves danger tint")

            // Inside step rows: verb/icon/detail recede to fgMuted; target uses fgSecondary (never harsh fgPrimary at rest);
            // metadata and resting chevrons use fgFaint.
            XCTAssertEqual(
                OrbitStageTraceHierarchy.stepVerbForeground(isHovered: false, isError: false, in: palette),
                palette.fgMuted
            )
            XCTAssertEqual(
                OrbitStageTraceHierarchy.stepTargetForeground(isHovered: false, isError: false, in: palette),
                palette.fgSecondary
            )
            XCTAssertEqual(
                OrbitStageTraceHierarchy.stepTargetForeground(isHovered: true, isError: false, in: palette),
                palette.fgPrimary
            )
            XCTAssertEqual(OrbitStageTraceHierarchy.stepMetaForeground(in: palette), palette.fgFaint)
            XCTAssertEqual(OrbitStageTraceHierarchy.stepDetailBodyForeground(in: palette), palette.fgMuted)
            XCTAssertEqual(
                OrbitStageTraceHierarchy.chevronForeground(isHovered: false, isError: false, in: palette),
                palette.fgFaint
            )
            XCTAssertEqual(
                OrbitMacStageMarkdownView.proseInk(palette, isBubble: false, isMutedTrace: true),
                palette.fgSecondary,
                "Interim trace markdown must use calm fgSecondary rather than full hero prose ink"
            )
        }
    }

    @MainActor
    func testFloatingGlassConnectionBannerHugsContentAndAvoidsFullWidthBar() {
        // 1. Short floating glass banner must hug content tightly (never stretch edge-to-edge).
        let shortBanner = OrbitMacContextBanner(
            icon: "arrow.up.circle.fill",
            tint: OrbitPalette.light.warning,
            title: "macOS daemon is behind this Orbit build",
            subtitle: "Daemon v0.16.3 · App v0.16.4",
            actionTitle: "Upgrade",
            onAction: {},
            onDismiss: {},
            style: .floatingGlass
        )
        .environment(\.orbitPalette, .light)

        let shortHost = NSHostingView(rootView: shortBanner)
        shortHost.sizingOptions = [.intrinsicContentSize]
        let shortSize = shortHost.fittingSize
        XCTAssertGreaterThan(shortSize.width, 220)
        XCTAssertLessThan(shortSize.width, OrbitMacContextBanner.floatingMaxWidth)
        XCTAssertGreaterThan(shortSize.height, 26)
        XCTAssertLessThan(shortSize.height, 44)

        // 2. Healthy connection banner collapses cleanly to near-zero so hitTest passes through.
        let healthyStore = OrbitMacAppStore()
        let healthyHost = OrbitAutoPassThroughHostingView(
            rootView: OrbitMacShellConnectionBannerHost(
                store: healthyStore,
                preferences: OrbitMacWindowPreferences()
            )
        )
        healthyHost.sizingOptions = [.intrinsicContentSize]
        healthyHost.frame = NSRect(origin: .zero, size: healthyHost.fittingSize)
        XCTAssertLessThanOrEqual(healthyHost.fittingSize.height, 1.0)
        XCTAssertNil(healthyHost.hitTest(NSPoint(x: 0, y: 0)))

        // 3. Offline banner materializes cleanly as a compact floating glass pill (not a full-width strip).
        healthyStore.ui.isNetworkOffline = true
        let offlineHost = NSHostingView(
            rootView: OrbitMacShellConnectionBannerHost(
                store: healthyStore,
                preferences: OrbitMacWindowPreferences()
            )
        )
        offlineHost.sizingOptions = [.intrinsicContentSize]
        let offlineSize = offlineHost.fittingSize
        XCTAssertGreaterThan(offlineSize.width, 180)
        XCTAssertLessThan(offlineSize.height, 44)
    }

    @MainActor
    func testTwoLayerNativeCrossParagraphAndCrossBlockTextSelection() {
        func span(_ text: String, bold: Bool = false, code: Bool = false, link: String? = nil) -> FfiInlineSpan {
            FfiInlineSpan(
                text: text,
                bold: bold,
                italic: false,
                strikethrough: false,
                inlineCode: code,
                linkUrl: link,
                mathMl: nil,
                mathUnicode: nil
            )
        }

        // 1. Layer 1 segmenter coalesces contiguous prose blocks when settled, isolates tail while streaming,
        //    and splits cleanly around code blocks / tables / horizontal rules.
        let blocks: [FfiRichBlock] = [
            .heading(level: 2, spans: [span("Section Title")]),
            .paragraph(spans: [span("First paragraph with "), span("code", code: true), span(" and "), span("Orbit", link: "https://orbit.dev")]),
            .listItem(ordered: false, index: 1, checked: nil, depth: 0, spans: [span("Bullet one")]),
            .listItem(ordered: true, index: 1, checked: nil, depth: 0, spans: [span("Numbered one")]),
            .blockQuote(spans: [span("Quoted insight")]),
            .codeBlock(language: "swift", rawCode: "let x = 42", lines: [], diagramKind: nil, contentHash: "h1"),
            .paragraph(spans: [span("Closing paragraph")]),
        ]

        let settledSegments = OrbitStageMarkdownSegmenter.segmentBlocks(
            blocks,
            compact: false,
            isBubble: false,
            isStreaming: false
        )
        XCTAssertEqual(settledSegments.count, 3, "Expected [proseRun(5 blocks), standalone(code), proseRun(1 block)]")
        if case let .proseRun(runBlocks, startIndex, _) = settledSegments[0] {
            XCTAssertEqual(startIndex, 0)
            XCTAssertEqual(runBlocks.count, 5)
        } else {
            XCTFail("Expected leading proseRun")
        }
        if case let .standalone(block, idx, _) = settledSegments[1] {
            XCTAssertEqual(idx, 5)
            if case .codeBlock = block {} else { XCTFail("Expected standalone codeBlock") }
        } else {
            XCTFail("Expected standalone codeBlock")
        }

        let streamingSegments = OrbitStageMarkdownSegmenter.segmentBlocks(
            blocks,
            compact: false,
            isBubble: false,
            isStreaming: true
        )
        XCTAssertEqual(streamingSegments.count, 3)
        if case .standalone(_, let idx, _) = streamingSegments[2] {
            XCTAssertEqual(idx, 6, "Streaming tail paragraph must remain standalone for O(1) 30Hz updates")
        } else {
            XCTFail("Expected streaming tail block to remain standalone")
        }

        // 2. Unified Prose NSAttributedString merges heading + paragraph + lists + blockquote with styles & links.
        let proseBlocks = Array(blocks[0..<5])
        let unifiedAttr = OrbitStageProseDocumentBuilder.buildAttributedString(
            blocks: proseBlocks,
            baseFontSize: 15,
            codeFontSize: 13,
            bodyLineSpacing: OrbitMacStageMarkdownView.bodyLineSpacing(compact: false),
            compact: false,
            isBubble: false,
            isMutedTrace: false,
            palette: .light,
            highlightQuery: "",
            subagentMatcher: nil,
            subagentKeyTag: 0
        )
        let unifiedString = unifiedAttr.string
        XCTAssertTrue(unifiedString.contains("Section Title\nFirst paragraph"))
        XCTAssertTrue(unifiedString.contains("•\tBullet one"))
        XCTAssertTrue(unifiedString.contains("1.\tNumbered one"))
        XCTAssertTrue(unifiedString.contains("Quoted insight"))

        var foundQuoteAccent = false
        var foundCodePill = false
        var foundLink = false
        let fullRange = NSRange(location: 0, length: unifiedAttr.length)
        unifiedAttr.enumerateAttributes(in: fullRange, options: []) { attrs, _, _ in
            if attrs[.orbitBlockQuoteAccent] != nil { foundQuoteAccent = true }
            if attrs[.orbitInlineCodePill] != nil { foundCodePill = true }
            if attrs[.link] != nil { foundLink = true }
        }
        XCTAssertTrue(foundQuoteAccent, "Blockquote must carry .orbitBlockQuoteAccent for vertical bar rendering")
        XCTAssertTrue(foundCodePill, "Inline code must carry .orbitInlineCodePill inside unified prose")
        XCTAssertTrue(foundLink, "Links must remain interactive inside unified prose")

        // 3. Layer 2 pure range allocation across forward, reverse, and single-view word-anchor drags.
        let forwardRanges = OrbitStageCrossBlockSelectionCoordinator.computeParticipantRanges(
            anchorViewIndex: 0,
            anchorRange: NSRange(location: 5, length: 0),
            focusViewIndex: 2,
            focusRange: NSRange(location: 4, length: 0),
            lengths: [12, 10, 15]
        )
        XCTAssertEqual(forwardRanges[0], NSRange(location: 5, length: 7))
        XCTAssertEqual(forwardRanges[1], NSRange(location: 0, length: 10))
        XCTAssertEqual(forwardRanges[2], NSRange(location: 0, length: 4))

        let reverseRanges = OrbitStageCrossBlockSelectionCoordinator.computeParticipantRanges(
            anchorViewIndex: 2,
            anchorRange: NSRange(location: 4, length: 3),
            focusViewIndex: 0,
            focusRange: NSRange(location: 2, length: 0),
            lengths: [12, 10, 15]
        )
        XCTAssertEqual(reverseRanges[0], NSRange(location: 2, length: 10))
        XCTAssertEqual(reverseRanges[1], NSRange(location: 0, length: 10))
        XCTAssertEqual(reverseRanges[2], NSRange(location: 0, length: 7))

        // 4. Smart pasteboard assembly: verbatim single code block, fenced mixed code block, TSV tables, list tabs.
        XCTAssertEqual(
            OrbitStageCrossBlockSelectionCoordinator.assembleCopiedText(from: [
                ("let x = 42", .codeBlock(language: "swift"))
            ]),
            "let x = 42"
        )
        XCTAssertEqual(
            OrbitStageCrossBlockSelectionCoordinator.assembleCopiedText(from: [
                ("•\tAlpha\n1.\tBeta\n☑\tDone", .prose)
            ]),
            "• Alpha\n1. Beta\n[x] Done"
        )
        XCTAssertEqual(
            OrbitStageCrossBlockSelectionCoordinator.assembleCopiedText(from: [
                ("Before code", .prose),
                ("let x = 42", .codeBlock(language: "swift")),
                ("After code", .prose),
            ]),
            "Before code\n\n```swift\nlet x = 42\n```\n\nAfter code"
        )
        XCTAssertEqual(
            OrbitStageCrossBlockSelectionCoordinator.assembleCopiedText(from: [
                ("Name", .tableCell(tableKey: "t1", row: 0, col: 0)),
                ("Score", .tableCell(tableKey: "t1", row: 0, col: 1)),
                ("Orbit", .tableCell(tableKey: "t1", row: 1, col: 0)),
                ("100", .tableCell(tableKey: "t1", row: 1, col: 1)),
            ]),
            "Name\tScore\nOrbit\t100"
        )

        // 5. Real AppKit NSScrollView + nested horizontal code scrollView + 3 OrbitInlineLinkTextViews integration.
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let outerScroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        final class FlippedDocView: NSView {
            override var isFlipped: Bool { true }
        }
        let docView = FlippedDocView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        outerScroll.documentView = docView
        window.contentView = outerScroll
        let coordinator = OrbitStageCrossBlockSelectionCoordinator.attach(to: outerScroll)

        func makeTextView(text: String, role: OrbitStageSelectableRole, frame: NSRect) -> OrbitInlineLinkTextView {
            let storage = NSTextStorage(string: text)
            let lm = NSLayoutManager()
            storage.addLayoutManager(lm)
            let tc = NSTextContainer(containerSize: NSSize(width: frame.width, height: CGFloat.greatestFiniteMagnitude))
            lm.addTextContainer(tc)
            let tv = OrbitInlineLinkTextView(frame: frame, textContainer: tc)
            tv.isEditable = false
            tv.isSelectable = true
            tv.selectionRole = role
            return tv
        }

        let prose1 = makeTextView(text: "Paragraph One", role: .prose, frame: NSRect(x: 20, y: 20, width: 500, height: 30))
        let innerHorizontalScroll = NSScrollView(frame: NSRect(x: 20, y: 70, width: 500, height: 40))
        let codeDoc = FlippedDocView(frame: NSRect(x: 0, y: 0, width: 800, height: 40))
        let codeTV = makeTextView(text: "print(\"hello\")", role: .codeBlock(language: "swift"), frame: NSRect(x: 0, y: 0, width: 800, height: 30))
        codeDoc.addSubview(codeTV)
        innerHorizontalScroll.documentView = codeDoc
        let prose2 = makeTextView(text: "Paragraph Two", role: .prose, frame: NSRect(x: 20, y: 130, width: 500, height: 30))

        docView.addSubview(prose2) // intentionally out-of-order subview insertion to verify coordinate sort!
        docView.addSubview(innerHorizontalScroll)
        docView.addSubview(prose1)

        let sorted = coordinator.sortedParticipants()
        XCTAssertEqual(sorted.count, 3, "Code block inside nested horizontal scroll view must still register with outer Stage coordinator")
        XCTAssertTrue(sorted[0].view === prose1)
        XCTAssertTrue(sorted[1].view === codeTV)
        XCTAssertTrue(sorted[2].view === prose2)

        // Simulate cross-block selection across prose1 -> codeTV -> prose2.
        prose1.setSelectedRange(NSRange(location: 10, length: 3)) // "One"
        codeTV.setSelectedRange(NSRange(location: 0, length: 14)) // print("hello")
        prose2.setSelectedRange(NSRange(location: 0, length: 9))  // "Paragraph"
        XCTAssertTrue(coordinator.hasCrossBlockSelection)
        XCTAssertEqual(
            coordinator.selectedTextForCopy(),
            "One\n\n```swift\nprint(\"hello\")\n```\n\nParagraph"
        )

        coordinator.clearAllSelections()
        XCTAssertFalse(coordinator.hasAnySelection)
        XCTAssertEqual(prose1.selectedRange().length, 0)
        XCTAssertEqual(codeTV.selectedRange().length, 0)
        XCTAssertEqual(prose2.selectedRange().length, 0)
        OrbitStageCrossBlockSelectionCoordinator.detach(from: outerScroll)

        // 6. Pre-attach mount resilience: views already mounted before `attach(to:)` runs must be discovered.
        let lateAttachScroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 500, height: 300))
        let lateDoc = FlippedDocView(frame: NSRect(x: 0, y: 0, width: 500, height: 300))
        lateAttachScroll.documentView = lateDoc
        window.contentView = lateAttachScroll
        let preMountedA = makeTextView(text: "Alpha", role: .prose, frame: NSRect(x: 10, y: 10, width: 200, height: 24))
        let preMountedB = makeTextView(text: "Beta", role: .prose, frame: NSRect(x: 10, y: 50, width: 200, height: 24))
        lateDoc.addSubview(preMountedA)
        lateDoc.addSubview(preMountedB)
        let lateCoordinator = OrbitStageCrossBlockSelectionCoordinator.attach(to: lateAttachScroll)
        XCTAssertEqual(lateCoordinator.sortedParticipants().count, 2, "Pre-mounted text views must be reconciled on attach(to:)")
        OrbitStageCrossBlockSelectionCoordinator.detach(from: lateAttachScroll)

        // 7. Code block AppKit text view height matches `OrbitMacCodeLineNumberGutterView` to exact 0pt!
        let thirtyLines = (1...30).map { "let line\($0) = \($0) * 2" }.joined(separator: "\n")
        let gutterHost = NSHostingView(
            rootView: OrbitMacCodeLineNumberGutterView(
                lineCount: 30,
                codeFontSize: 13,
                lineSpacing: 5.0,
                minWidth: 28,
                inkColor: .secondaryLabelColor
            )
        )
        gutterHost.sizingOptions = [.intrinsicContentSize]
        let gutterHeight = gutterHost.fittingSize.height

        let codeAttr = OrbitStageMarkdownCache.buildHighlightedCodeNSAttributedString(
            lines: [],
            rawFallback: thirtyLines,
            codeFontSize: 13,
            lineSpacing: 5.0,
            defaultInkColor: .labelColor,
            isDark: false,
            highlightQuery: ""
        )
        let codeHost = NSHostingView(
            rootView: OrbitMacInteractiveInlineTextView(
                attributed: codeAttr,
                signature: thirtyLines.hashValue,
                isDark: false,
                textAlignment: .leading,
                minLineHeight: 15,
                selectionRole: .codeBlock(language: "swift"),
                allowsHorizontalUnboundedWidth: true,
                onOpenURL: { _ in }
            )
        )
        codeHost.sizingOptions = [.intrinsicContentSize]
        let codeHeight = codeHost.fittingSize.height
        XCTAssertEqual(
            codeHeight,
            gutterHeight,
            accuracy: 0.5,
            "Code block AppKit text height (\(codeHeight)) must match line-number gutter (\(gutterHeight)) to 0pt"
        )

        // 8. Pixel-verified vertical centering inside AppKit selection rects (CJK prose + Monospace code).
        func measureTopMinusBottomPadding(for attr: NSAttributedString, line1Length: Int) -> CGFloat {
            let storage = NSTextStorage(attributedString: attr)
            let lm = NSLayoutManager()
            storage.addLayoutManager(lm)
            let tc = NSTextContainer(containerSize: NSSize(width: 500, height: 120))
            tc.lineFragmentPadding = 0
            lm.addTextContainer(tc)
            let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 500, height: 80), textContainer: tc)
            tv.drawsBackground = true
            tv.backgroundColor = .white
            tv.textContainerInset = .zero
            let win = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 500, height: 80),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            win.contentView = tv
            tv.layoutSubtreeIfNeeded()
            lm.ensureLayout(for: tc)
            let selGlyphs = lm.glyphRange(forCharacterRange: NSRange(location: 0, length: line1Length), actualCharacterRange: nil)
            var selRect = NSRect.zero
            lm.enumerateEnclosingRects(
                forGlyphRange: selGlyphs,
                withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                in: tc
            ) { r, _ in
                selRect = selRect.isEmpty ? r : selRect.union(r)
            }
            guard let rep = tv.bitmapImageRepForCachingDisplay(in: tv.bounds) else { return 999 }
            tv.cacheDisplay(in: tv.bounds, to: rep)
            let scale = max(1, rep.pixelsHigh / Int(tv.bounds.height))
            var inkMinY = Int.max
            var inkMaxY = -1
            for y in max(0, Int(floor(selRect.minY)) * scale)..<min(rep.pixelsHigh, Int(ceil(selRect.maxY)) * scale) {
                for x in 0..<min(rep.pixelsWide, 460 * scale) {
                    guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    if c.redComponent < 0.35 && c.greenComponent < 0.35 && c.blueComponent < 0.35 {
                        inkMinY = min(inkMinY, y)
                        inkMaxY = max(inkMaxY, y)
                    }
                }
            }
            let topPad = CGFloat(inkMinY) / CGFloat(scale) - selRect.minY
            let botPad = selRect.maxY - CGFloat(inkMaxY + 1) / CGFloat(scale)
            return abs(topPad - botPad)
        }

        let cjkSample = "同步变灰），以及点击外部空白处自动清除旧选区；\n第二行文字"
        let cjkAttr = OrbitMacStageMarkdownView.buildPlainProseNSAttributedString(
            cjkSample,
            fontSize: 15,
            lineSpacing: 6.2,
            inkColor: .black,
            highlightQuery: ""
        )
        let cjkLine1Len = (cjkSample as NSString).range(of: "\n").location
        XCTAssertLessThanOrEqual(
            measureTopMinusBottomPadding(for: cjkAttr, line1Length: cjkLine1Len),
            1.5,
            "CJK prose glyphs must sit optically centered inside AppKit selection rect"
        )

        let codeSample = "let result = computeValue(42)\nreturn result"
        let centeredCodeAttr = OrbitStageMarkdownCache.buildHighlightedCodeNSAttributedString(
            lines: [],
            rawFallback: codeSample,
            codeFontSize: 13,
            lineSpacing: 5.0,
            defaultInkColor: .black,
            isDark: false,
            highlightQuery: ""
        )
        let codeLine1Len = (codeSample as NSString).range(of: "\n").location
        XCTAssertLessThanOrEqual(
            measureTopMinusBottomPadding(for: centeredCodeAttr, line1Length: codeLine1Len),
            1.5,
            "Monospace code glyphs must sit optically centered inside AppKit selection rect"
        )
    }

    @MainActor
    func testMarkdownFilePreviewVirtualizationChunkingLightweightTablesAndScrollPhysics() async throws {
        func span(_ text: String, link: String? = nil, code: Bool = false) -> FfiInlineSpan {
            FfiInlineSpan(
                text: text,
                bold: false,
                italic: false,
                strikethrough: false,
                inlineCode: code,
                linkUrl: link,
                mathMl: nil,
                mathUnicode: nil
            )
        }

        // 1. Bounded prose-run chunking splits long documents into small virtualizable chunks and
        //    prefers breaking cleanly before headings once past half capacity.
        var longProseBlocks: [FfiRichBlock] = []
        for section in 0..<6 {
            longProseBlocks.append(.heading(level: 2, spans: [span("Section \(section)")]))
            for para in 0..<7 {
                longProseBlocks.append(.paragraph(spans: [
                    span("Paragraph \(section).\(para) covering architecture notes with "),
                    span("inline_symbol_\(section)_\(para)", code: true),
                    span(" and additional prose context."),
                ]))
            }
        }
        let chunkedSegments = OrbitStageMarkdownSegmenter.segmentBlocks(
            longProseBlocks,
            compact: false,
            isBubble: false,
            isStreaming: false,
            maxBlocksPerProseRun: OrbitMacStageMarkdownView.virtualizedMaxBlocksPerProseRun,
            maxCharsPerProseRun: OrbitMacStageMarkdownView.virtualizedMaxCharsPerProseRun
        )
        XCTAssertGreaterThanOrEqual(chunkedSegments.count, 5, "48 prose blocks must split into multiple bounded chunks")
        for seg in chunkedSegments {
            if case let .proseRun(runBlocks, _, _) = seg {
                XCTAssertLessThanOrEqual(
                    runBlocks.count,
                    OrbitMacStageMarkdownView.virtualizedMaxBlocksPerProseRun,
                    "Every virtualized prose chunk must obey maxBlocksPerProseRun"
                )
            }
        }

        // 2. Large Markdown tables (>24 cells) AND virtualized document tables mount 0 NSTextViews
        //    (lightweight cached SwiftUI Text cells), while compact Stage tables (<=24 cells) preserve
        //    interactive AppKit cells for cross-block drag selection.
        func collectInlineLinkTextViews(in root: NSView) -> [OrbitInlineLinkTextView] {
            var out: [OrbitInlineLinkTextView] = []
            if let v = root as? OrbitInlineLinkTextView { out.append(v) }
            for sub in root.subviews { out.append(contentsOf: collectInlineLinkTextViews(in: sub)) }
            return out
        }

        let headers = (0..<5).map { col in FfiTableCell(spans: [span("Col \(col)")]) }
        let largeRows = (0..<25).map { row in
            FfiTableRow(cells: (0..<5).map { col in
                FfiTableCell(spans: [
                    span("R\(row)C\(col) "),
                    span("sym_\(row)_\(col)", link: "https://example.com/\(row)/\(col)", code: true),
                ])
            })
        }
        let largeTableView = OrbitMacStageTableView(
            alignments: Array(repeating: .left, count: 5),
            headers: headers,
            rows: largeRows,
            fontSize: 13,
            codeSize: 12,
            palette: .light,
            highlightQuery: "",
            subagentMatcher: nil,
            subagentKeyTag: 0,
            preferLightweightCells: false
        )
        .frame(width: 620)
        let largeTableHost = NSHostingView(rootView: largeTableView)
        let tableWin = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 600),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        tableWin.isReleasedWhenClosed = false
        tableWin.contentView = largeTableHost
        largeTableHost.layoutSubtreeIfNeeded()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(
            collectInlineLinkTextViews(in: largeTableHost).count,
            0,
            "Large 25x5 table (130 cells) must use lightweight Text cells (0 NSTextView allocations)"
        )

        let smallRows = Array(largeRows.prefix(2))
        let smallTableView = OrbitMacStageTableView(
            alignments: Array(repeating: .left, count: 5),
            headers: headers,
            rows: smallRows,
            fontSize: 13,
            codeSize: 12,
            palette: .light,
            highlightQuery: "",
            subagentMatcher: nil,
            subagentKeyTag: 0,
            preferLightweightCells: false
        )
        .frame(width: 620)
        let smallTableHost = NSHostingView(rootView: smallTableView)
        tableWin.contentView = smallTableHost
        smallTableHost.layoutSubtreeIfNeeded()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(
            collectInlineLinkTextViews(in: smallTableHost).count,
            15,
            "Compact 3x5 Stage table (15 cells <= 24) keeps AppKit cross-block selectable cells"
        )
        tableWin.close()

        // 3. Real LazyVStack virtualization + scroll physics calibration + coordinator attach on a
        //    large 280+ block Markdown document mounted inside OrbitMacMarkdownFilePreviewPane.
        var docBlocks: [FfiRichBlock] = []
        for idx in 0..<24 {
            docBlocks.append(.heading(level: 2, spans: [span("Chapter \(idx)")]))
            for p in 0..<9 {
                docBlocks.append(.paragraph(spans: [
                    span("Chapter \(idx) paragraph \(p): long technical prose detailing multi-host daemon sync, zero-copy framing, and native AppKit text layout."),
                ]))
            }
            if idx % 4 == 0 {
                docBlocks.append(.table(
                    alignments: Array(repeating: .left, count: 5),
                    headers: headers,
                    rows: Array(largeRows.prefix(10))
                ))
            }
            if idx % 3 == 0 {
                docBlocks.append(.codeBlock(
                    language: "swift",
                    rawCode: "struct Sample\(idx) {\n    let value = \(idx)\n}\n",
                    lines: [],
                    diagramKind: nil,
                    contentHash: "hash-\(idx)"
                ))
            }
        }
        let router = OrbitMacStageActionRouter()
        let previewPane = OrbitMacMarkdownFilePreviewPane(
            blocks: docBlocks,
            blocksRevision: 1,
            fallbackDirectivesText: "",
            isLoading: false,
            fileName: "SPEC.md",
            density: .macOSPointerDefault,
            compact: false,
            highlightQuery: "",
            palette: .light,
            router: router
        )
        let previewHost = NSHostingView(rootView: previewPane.frame(width: 640, height: 480))
        let previewWin = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        previewWin.isReleasedWhenClosed = false
        previewWin.contentView = previewHost
        previewHost.layoutSubtreeIfNeeded()
        try await Task.sleep(nanoseconds: 120_000_000)
        defer { previewWin.close() }

        let mountedPreviewTVs = collectInlineLinkTextViews(in: previewHost)
        XCTAssertGreaterThan(mountedPreviewTVs.count, 0, "Visible markdown content must be mounted")
        XCTAssertLessThan(
            mountedPreviewTVs.count,
            16,
            "LazyVStack must virtualize offscreen chapters instead of eagerly mounting all 24 chapters + 300 table cells (mounted \(mountedPreviewTVs.count))"
        )

        func findVerticalScrollView(in root: NSView) -> NSScrollView? {
            if let sv = root as? NSScrollView, sv.hasVerticalScroller { return sv }
            for sub in root.subviews {
                if let found = findVerticalScrollView(in: sub) { return found }
            }
            return nil
        }
        if let previewScroll = findVerticalScrollView(in: previewHost) {
            XCTAssertGreaterThanOrEqual(
                previewScroll.verticalLineScroll,
                OrbitMacScrollPhysicsDecision.targetLineScroll,
                "OrbitMacMarkdownScrollViewBridge must calibrate verticalLineScroll to 40pt on mount"
            )
            if let firstTV = mountedPreviewTVs.first {
                XCTAssertNotNil(
                    OrbitStageCrossBlockSelectionCoordinator.coordinator(for: firstTV),
                    "Markdown file preview ScrollView must attach OrbitStageCrossBlockSelectionCoordinator"
                )
            }
        } else {
            XCTFail("Expected enclosing vertical NSScrollView in OrbitMacMarkdownFilePreviewPane")
        }

        // 4. O(1) Equatable short-circuit via blocksRevision & contentVersion.
        let samePane = OrbitMacMarkdownFilePreviewPane(
            blocks: docBlocks,
            blocksRevision: 1,
            fallbackDirectivesText: "",
            isLoading: false,
            fileName: "SPEC.md",
            density: .macOSPointerDefault,
            compact: false,
            highlightQuery: "",
            palette: .light,
            router: router
        )
        let queryChangedPane = OrbitMacMarkdownFilePreviewPane(
            blocks: docBlocks,
            blocksRevision: 1,
            fallbackDirectivesText: "",
            isLoading: false,
            fileName: "SPEC.md",
            density: .macOSPointerDefault,
            compact: false,
            highlightQuery: "daemon",
            palette: .light,
            router: router
        )
        XCTAssertEqual(previewPane, samePane)
        XCTAssertNotEqual(previewPane, queryChangedPane)

        // 5. OrbitInlineLinkTextView preserves leading containerWidth across tight-width setFrameSize
        //    so TextKit does not invalidate & re-layout glyphs twice per mounted block.
        let measureStorage = NSTextStorage()
        let measureLM = NSLayoutManager()
        measureStorage.addLayoutManager(measureLM)
        let measureTC = NSTextContainer(containerSize: NSSize(width: 10_000, height: CGFloat.greatestFiniteMagnitude))
        measureTC.lineFragmentPadding = 0
        measureTC.widthTracksTextView = false
        measureLM.addTextContainer(measureTC)
        let measureTV = OrbitInlineLinkTextView(frame: .zero, textContainer: measureTC)
        measureTV.preservesLeadingContainerWidth = true
        let sampleAttr = NSAttributedString(
            string: "A moderately long line that wraps cleanly inside a 560pt column with a small trailing margin.",
            attributes: [.font: NSFont.systemFont(ofSize: 15)]
        )
        measureTV.applyAttributedContent(sampleAttr, signature: 12345, isDark: false)
        let tight = measureTV.measureTightSize(forWidth: 560, minHeight: 20)
        XCTAssertEqual(measureTC.containerSize.width, 560, accuracy: 0.5)
        measureTV.setFrameSize(NSSize(width: tight.width, height: tight.height))
        XCTAssertEqual(
            measureTC.containerSize.width,
            560,
            accuracy: 0.5,
            "Tight leading setFrameSize must preserve TextKit containerSize.width without invalidating glyphs"
        )
        measureTV.setFrameSize(NSSize(width: 200, height: tight.height))
        XCTAssertEqual(
            measureTC.containerSize.width,
            200,
            accuracy: 0.5,
            "Shrinking narrower than tightWidth must still update containerSize.width to re-wrap"
        )
    }

    @MainActor
    func testArtifactsJsonFlattenerCsvColumnWidthsAndStandardProseRunCap() {
        // 1. Small JSON auto-expands cleanly into flat LazyVStack rows.
        let smallJson = #"{"name":"Orbit","items":[1,2,3],"meta":{"ok":true}}"#
        guard let smallRoot = OrbitJsonTreeValue.parse(smallJson) else {
            XCTFail("Expected valid small JSON parse")
            return
        }
        let smallExpanded = OrbitJsonTreeFlattener.defaultExpandedPaths(for: smallRoot)
        let smallRows = OrbitJsonTreeFlattener.flatten(root: smallRoot, expandedPaths: smallExpanded)
        XCTAssertTrue(smallRows.contains(where: { $0.key == "name" }))
        XCTAssertTrue(smallRows.contains(where: { $0.key == "ok" }))
        XCTAssertEqual(Set(smallRows.map(\.id)).count, smallRows.count, "All flat JSON row IDs must be unique")

        // 2. Large nested JSON bounds initial expansion instead of eagerly expanding thousands of nodes.
        var nestedEntries: [String] = []
        for i in 0..<60 {
            let fields = (0..<20).map { j in "\"k\(j)\":\"val_\(i)_\(j)\"" }.joined(separator: ",")
            nestedEntries.append("{\(fields)}")
        }
        let hugeJson = "{\"records\":[\(nestedEntries.joined(separator: ","))]}"
        guard let hugeRoot = OrbitJsonTreeValue.parse(hugeJson) else {
            XCTFail("Expected valid huge JSON parse")
            return
        }
        let hugeExpanded = OrbitJsonTreeFlattener.defaultExpandedPaths(for: hugeRoot, maxInitialNodes: 80)
        let hugeRows = OrbitJsonTreeFlattener.flatten(root: hugeRoot, expandedPaths: hugeExpanded)
        XCTAssertLessThan(
            hugeRows.count,
            200,
            "Huge nested JSON (1200+ leaf nodes) must bound initial expanded flat rows instead of mounting all 1200+ nodes"
        )

        // Toggling a collapsed child object expands its 20 keys cleanly.
        if let collapsedHeader = hugeRows.first(where: {
            if case let .objectHeader(count, isExpanded) = $0.kind {
                return count == 20 && !isExpanded
            }
            return false
        }) {
            var toggled = hugeExpanded
            toggled.insert(collapsedHeader.id)
            let expandedRows = OrbitJsonTreeFlattener.flatten(root: hugeRoot, expandedPaths: toggled)
            XCTAssertEqual(expandedRows.count, hugeRows.count + 20)
        } else {
            XCTFail("Expected deep record objects to start collapsed past budget")
        }

        // 3. CSV column width precomputation clamps between 110pt and 280pt for stable LazyVStack alignment.
        let csvWidths = OrbitArtifactCsvTableView.computeColumnWidths(rows: [
            ["id", "short", String(repeating: "x", count: 120)],
            ["1", "medium_column_value", "y"],
        ])
        XCTAssertEqual(csvWidths.count, 3)
        XCTAssertEqual(csvWidths[0], 110, accuracy: 0.1)
        XCTAssertGreaterThan(csvWidths[1], 110)
        XCTAssertLessThanOrEqual(csvWidths[1], 280)
        XCTAssertEqual(csvWidths[2], 280, accuracy: 0.1)

        // 4. Standard (non-virtualized Stage) Markdown prose cap splits ultra-long 60-block single replies
        //    so no monolithic 15,000pt NSTextView is ever allocated, while <=24 blocks remain 1 unified run.
        let limits = OrbitMacStageMarkdownView.proseRunLimits(virtualized: false)
        let sampleBlocks: [FfiRichBlock] = (0..<60).map { idx in
            .paragraph(spans: [
                FfiInlineSpan(
                    text: "Stage reply paragraph \(idx) with concise text.",
                    bold: false, italic: false, strikethrough: false, inlineCode: false,
                    linkUrl: nil, mathMl: nil, mathUnicode: nil
                )
            ])
        }
        let stageSegments = OrbitStageMarkdownSegmenter.segmentBlocks(
            sampleBlocks,
            compact: false,
            isBubble: false,
            isStreaming: false,
            maxBlocksPerProseRun: limits.maxBlocks,
            maxCharsPerProseRun: limits.maxChars
        )
        XCTAssertGreaterThanOrEqual(stageSegments.count, 3)
        for seg in stageSegments {
            if case let .proseRun(runBlocks, _, _) = seg {
                XCTAssertLessThanOrEqual(runBlocks.count, limits.maxBlocks)
            }
        }
    }

    @MainActor
    func testComposerOptimisticImmediateClearAndLosslessRollbackWithMergeAndScopeIsolation() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbit-mac-composer-submit-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dbURL = tempDir.appendingPathComponent("test-composer.sqlite")
        let keyBytes = Data((0..<32).map { UInt8($0 + 1) })
        let core = try OrbitMobileCore.openDesktop(
            req: FfiDesktopOpenRequest(
                dbPath: dbURL.path,
                autoDiscoverLocalDaemon: false,
                masterKeyBytes: keyBytes,
                requireExclusiveLock: false,
                lockRetryTimeoutMs: 1_000,
                backupSeedFrom: nil,
                workerThreads: 2
            )
        )
        let desktop = core.desktopBridge()

        let store = OrbitMacAppStore()
        store.session = OrbitDesktopCoreSession(
            core: core,
            desktop: desktop,
            dbURL: dbURL,
            masterKeySource: .protectedFileFallback
        )
        defer { store.session = nil }

        // 1. Existing session: `beginComposerSubmission` must clear synchronously (0ms) BEFORE any `await`,
        //    bump `stageScrollToBottomNonce`, and losslessly merge concurrent typing if the RPC rejects.
        let scopeA = OrbitSessionScopeKey(hostId: "offline-host", agentId: "ag-1")
        let draftKeyA = OrbitComposerDomainStore.draftKey(hostId: scopeA.hostId, agentId: scopeA.agentId)
        store.isDraftNewSession = false
        store.fleet.selectedHostId = scopeA.hostId
        store.fleet.selectedAgentId = scopeA.agentId
        await store.composer.switchScope(to: draftKeyA, core: core)

        let mention = OrbitComposerInlineMentionRecord(
            token: "@app.swift",
            kind: "file",
            path: "Sources/app.swift",
            label: "app.swift"
        )
        store.composer.text = "Inspect @app.swift carefully"
        store.setComposerSlashDirective(.plan)
        store.composer.inlineMentionsJson = OrbitComposerInlineMentionRecord.encodeArray([mention])
        store.addLargePasteChip(content: "line1\nline2\nline3")
        XCTAssertEqual(store.activeRichAttachments.count, 1)
        let initialScrollNonce = store.stageScrollToBottomNonce

        let submitTask = store.beginComposerSubmission(directive: nil, steerOverride: nil)

        // Immediately after synchronous initiation (before ANY suspension), Composer must be cleared!
        XCTAssertEqual(store.composer.text, "", "Composer text must clear synchronously on submit (0ms lag)")
        XCTAssertFalse(store.composer.hasNonWhitespaceText)
        XCTAssertNil(store.activeComposerSlashDirective, "Active slash directive must clear synchronously")
        XCTAssertNil(store.composer.inlineMentionsJson, "Inline mentions must clear synchronously")
        XCTAssertTrue(store.activeRichAttachments.isEmpty, "Rich attachments must clear synchronously")
        XCTAssertEqual(
            store.stageScrollToBottomNonce,
            initialScrollNonce &+ 1,
            "Stage must scroll to bottom immediately on send without waiting for daemon Ack"
        )
        XCTAssertTrue(store.composerParity.inFlightSubmitKeys.contains(draftKeyA))

        // Simulate user starting to type a follow-up while the failed send RPC is still in flight.
        store.composer.text = "Also check edge cases"

        await submitTask.value

        XCTAssertFalse(store.composerParity.inFlightSubmitKeys.contains(draftKeyA))
        XCTAssertNotNil(store.lastActionError, "Disconnected host RPC should fail and trigger rollback")
        XCTAssertEqual(
            store.composer.text,
            "Inspect @app.swift carefully\n\nAlso check edge cases",
            "Failed submit must restore cleared text and merge concurrent follow-up typing"
        )
        XCTAssertEqual(store.activeComposerSlashDirective, .plan, "Failed submit must restore slash directive")
        XCTAssertEqual(
            OrbitComposerInlineMentionRecord.decodeArray(from: store.composer.inlineMentionsJson).map(\.token),
            ["@app.swift"],
            "Failed submit must restore inline mentions"
        )
        XCTAssertEqual(store.activeRichAttachments.count, 1, "Failed submit must restore large paste attachment")

        // 2. Cross-session rollback isolation: switching to session B mid-flight must NOT clobber B's draft,
        //    while restoring A's cleared draft & attachments cleanly into A's cached scope + SQLite.
        let scopeB = OrbitSessionScopeKey(hostId: "offline-host", agentId: "ag-2")
        let draftKeyB = OrbitComposerDomainStore.draftKey(hostId: scopeB.hostId, agentId: scopeB.agentId)
        store.composer.text = "Session A prompt"
        store.setComposerSlashDirective(.review)
        store.composer.inlineMentionsJson = nil
        store.clearRichAttachments(forDraftKey: draftKeyA)
        store.addRichAttachment(
            OrbitMacRichAttachment(
                id: "att-file-a",
                kind: .file,
                displayName: "README.md",
                referencePath: "/repo/README.md",
                isUploading: false
            ),
            forDraftKey: draftKeyA
        )

        let crossSessionTask = store.beginComposerSubmission(directive: nil, steerOverride: nil)
        XCTAssertEqual(store.composer.text, "")
        XCTAssertTrue(store.activeRichAttachments.isEmpty)

        // User immediately switches to session B and starts typing there while A's send fails.
        store.fleet.selectedHostId = scopeB.hostId
        store.fleet.selectedAgentId = scopeB.agentId
        await store.composer.switchScope(to: draftKeyB, core: core)
        store.composer.text = "Unrelated draft in session B"

        await crossSessionTask.value

        XCTAssertEqual(
            store.composer.text,
            "Unrelated draft in session B",
            "Rollback for session A must never overwrite newly focused session B"
        )
        XCTAssertEqual(store.composer.cachedDraftRecord(forKey: draftKeyA)?.text, "Session A prompt")
        XCTAssertEqual(
            store.composer.cachedDraftRecord(forKey: draftKeyA)?.slashDirectiveRaw,
            OrbitSlashDirectiveKind.review.rawValue
        )
        XCTAssertEqual(store.richAttachments(forDraftKey: draftKeyA).map(\.id), ["att-file-a"])

        // Switching back to session A recovers everything seamlessly.
        store.fleet.selectedHostId = scopeA.hostId
        store.fleet.selectedAgentId = scopeA.agentId
        await store.composer.switchScope(to: draftKeyA, core: core)
        store.hydrateComposerScopeStateAfterSwitch(forDraftKey: draftKeyA)
        XCTAssertEqual(store.composer.text, "Session A prompt")
        XCTAssertEqual(store.activeComposerSlashDirective, .review)
        XCTAssertEqual(store.activeRichAttachments.map(\.id), ["att-file-a"])

        // 3. New-session draft with no connected host must preserve draft text (no flicker/clear).
        store.isDraftNewSession = true
        store.fleet.selectedHostId = nil
        store.fleet.selectedAgentId = nil
        await store.composer.switchScope(to: "draft::local", core: core)
        store.composer.text = "Needs connected host"
        let noHostTask = store.beginComposerSubmission(directive: nil, steerOverride: nil)
        XCTAssertEqual(store.composer.text, "Needs connected host")
        await noHostTask.value
        XCTAssertEqual(store.composer.text, "Needs connected host")
    }

    @MainActor
    func testPersistAndRestoreLastSelectedConversationAcrossRestarts() {
        let suiteName = "orbit.macos.tests.lastSelected.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        func makeConv(hostId: String, agentId: String, title: String) -> FfiSidebarConversation {
            let card = FfiAgentCard(
                agentId: agentId,
                workspaceId: "ws-1",
                cwd: "/tmp/proj",
                title: title,
                provider: .codex,
                providerLabel: "Codex",
                model: "gpt-5",
                effort: .medium,
                fastMode: false,
                mode: .acceptEdits,
                statusLabel: "Idle",
                isRunning: false,
                hasBackgroundTasks: false,
                hasArmedTimers: false,
                hasRunningSubagents: false,
                hasPendingAsyncWork: false,
                isAwaitingPermission: false,
                parentAgentId: nil,
                parentHostId: nil,
                archivedAtRfc3339: nil,
                handle: nil,
                clusterSuggestion: nil,
                worktreeBranch: nil,
                taskSummary: nil,
                forkedFromAgentId: nil,
                forkedAtSeq: nil,
                acpAgentId: nil,
                attentionLabel: nil,
                latestSeq: 12,
                createdAtRfc3339: "2026-12-18T10:00:00Z",
                lastHumanPromptAtRfc3339: "2026-12-18T10:04:00Z",
                updatedAtRfc3339: "2026-12-18T10:05:00Z",
                isPinned: false,
                seenSeq: 12,
                isUnread: false,
                queuedPrompts: [],
                labels: [:],
                isPersonalRouter: false,
                isForegroundRunning: false
            )
            return FfiSidebarConversation(
                hostId: hostId,
                agent: card,
                isWorktree: false,
                isPinned: false,
                isUnread: false,
                seenSeq: 12
            )
        }

        let topAttention = makeConv(hostId: "h1", agentId: "ag-attention", title: "Attention")
        let topPinned = makeConv(hostId: "h1", agentId: "ag-pinned", title: "Pinned")
        let chosen = makeConv(hostId: "h1", agentId: "ag-chosen", title: "Chosen")

        let project = FfiSidebarProjectGroup(
            id: "h1::/tmp/proj",
            hostId: "h1",
            name: "proj",
            primaryCwd: "/tmp/proj",
            directories: ["/tmp/proj"],
            gitBranch: "main",
            isGitRepo: true,
            nestedGitRepos: [],
            pinnedProjectId: nil,
            isHomeWorkspace: false,
            sortWeightMs: 100,
            sortOrderKey: "a",
            conversations: [chosen],
            workspaces: [],
            unclassifiedConversations: [chosen]
        )
        let sidebar = FfiFleetSidebar(
            revision: 1,
            projects: [project],
            launchpadProjects: [],
            needsAttention: [topAttention],
            pinnedConversations: [topPinned],
            sort: .recent,
            filter: .all
        )

        // Session 1: User selects `ag-chosen` (optimistic `opt_*` must NOT overwrite it).
        let prefs1 = OrbitMacWindowPreferences(defaults: defaults)
        let store1 = OrbitMacAppStore()
        store1.windowPreferences = prefs1
        store1.fleet.applySidebar(sidebar)
        store1.selectSession(hostId: "h1", agentId: "ag-chosen")
        XCTAssertEqual(prefs1.lastSelectedSession, OrbitSessionScopeKey(hostId: "h1", agentId: "ag-chosen"))
        store1.selectSession(hostId: "h1", agentId: "opt_temp_123")
        XCTAssertEqual(prefs1.lastSelectedSession, OrbitSessionScopeKey(hostId: "h1", agentId: "ag-chosen"))

        // Session 2: Cold restart restores `ag-chosen` even when `needsAttention` and `pinnedConversations` are populated.
        let prefs2 = OrbitMacWindowPreferences(defaults: defaults)
        let store2 = OrbitMacAppStore()
        store2.windowPreferences = prefs2
        store2.fleet.applySidebar(sidebar)
        store2.autoSelectInitialSessionIfNeeded()
        XCTAssertEqual(store2.activeScope, OrbitSessionScopeKey(hostId: "h1", agentId: "ag-chosen"))

        // Session 3: If saved conversation is missing/archived, fall back cleanly to existing priority (`needsAttention`).
        prefs2.saveLastSelectedSession(hostId: "h1", agentId: "ag-deleted")
        let prefs3 = OrbitMacWindowPreferences(defaults: defaults)
        let store3 = OrbitMacAppStore()
        store3.windowPreferences = prefs3
        store3.fleet.applySidebar(sidebar)
        store3.autoSelectInitialSessionIfNeeded()
        XCTAssertEqual(store3.activeScope, OrbitSessionScopeKey(hostId: "h1", agentId: "ag-attention"))
    }

    @MainActor
    func testSettingsSidebarLocksToFinalWidthSynchronouslyOnOpen() throws {
        let store = OrbitMacAppStore()
        let prefs = OrbitMacWindowPreferences()
        let hotkey = OrbitMacGlobalHotkeyController()
        let parentWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 860),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        parentWindow.isReleasedWhenClosed = false
        parentWindow.orderBack(nil)
        defer { parentWindow.orderOut(nil) }

        let settingsController = OrbitMacSettingsWindowController(
            store: store,
            preferences: prefs,
            hotkeyController: hotkey,
            onHotkeyPresetChanged: { _ in },
            onMenuBarVisibilityChanged: { _ in }
        )

        // Check IMMEDIATELY after `presentAsSheet(in:)` without pumping RunLoop async callbacks.
        settingsController.presentAsSheet(in: parentWindow)
        defer { settingsController.dismissSheet() }

        let sheetWindow = try XCTUnwrap(settingsController.window as? OrbitMacSettingsSheetWindow)
        let rootView = try XCTUnwrap(sheetWindow.contentView)

        XCTAssertNil(
            sheetWindow.toolbar,
            "Settings in-window sheet must not attach a phantom NSToolbar that reserves traffic-light titlebar void"
        )

        func findSidebarMaterialRail(in view: NSView) -> NSVisualEffectView? {
            if let effect = view as? NSVisualEffectView, effect.material == .sidebar {
                return effect
            }
            for sub in view.subviews {
                if let found = findSidebarMaterialRail(in: sub) { return found }
            }
            return nil
        }

        if let sidebarRail = findSidebarMaterialRail(in: rootView) {
            XCTAssertGreaterThanOrEqual(
                sidebarRail.frame.width,
                OrbitMacSettingsWindowController.sidebarMinWidth - 1.0,
                "Settings sidebar rail must mount directly at >= 240pt on Frame 0 with zero jump"
            )
            XCTAssertLessThanOrEqual(
                sidebarRail.frame.width,
                OrbitMacSettingsWindowController.sidebarMaxWidth + 1.0,
                "Settings sidebar rail must not exceed sidebarMaxWidth on Frame 0"
            )
        } else {
            XCTFail("Settings two-column sheet should realize its 240pt .sidebar NSVisualEffectView synchronously before beginSheet")
        }
    }

    @MainActor
    func testVersionMismatchBannerParityAndLocalDaemonNoBundledSidecarOutcome() {
        // 1. Compatible patch bump (0.16.4 vs 0.16.5, same protocol) must NOT trigger the banner.
        XCTAssertFalse(
            OrbitMacConnectionStatusBanner.shouldShowVersionMismatch(
                daemonVersion: "0.16.4",
                clientVersion: "0.16.5",
                daemonProtocolVersion: 2,
                clientProtocolVersion: 2,
                isOnline: true,
                dismissedKey: nil
            )
        )
        // 2. Both protocol AND semver behind -> trigger banner.
        XCTAssertTrue(
            OrbitMacConnectionStatusBanner.shouldShowVersionMismatch(
                daemonVersion: "0.16.4",
                clientVersion: "0.16.5",
                daemonProtocolVersion: 1,
                clientProtocolVersion: 2,
                isOnline: true,
                dismissedKey: nil
            )
        )
        // 3. Protocol behind alone without older semver -> do NOT trigger.
        XCTAssertFalse(
            OrbitMacConnectionStatusBanner.shouldShowVersionMismatch(
                daemonVersion: "0.16.5",
                clientVersion: "0.16.5",
                daemonProtocolVersion: 1,
                clientProtocolVersion: 2,
                isOnline: true,
                dismissedKey: nil
            )
        )
        // 4. Dismissed version stays suppressed; offline stays suppressed.
        XCTAssertFalse(
            OrbitMacConnectionStatusBanner.shouldShowVersionMismatch(
                daemonVersion: "0.16.4",
                clientVersion: "0.16.5",
                daemonProtocolVersion: 1,
                clientProtocolVersion: 2,
                isOnline: true,
                dismissedKey: "0.16.4"
            )
        )
        XCTAssertFalse(
            OrbitMacConnectionStatusBanner.shouldShowVersionMismatch(
                daemonVersion: "0.16.4",
                clientVersion: "0.16.5",
                daemonProtocolVersion: 1,
                clientProtocolVersion: 2,
                isOnline: false,
                dismissedKey: nil
            )
        )

        // 5. Local daemon restart outcome distinguishes real sidecar upgrade vs no-sidecar Debug build.
        XCTAssertEqual(
            OrbitMacAppStore.resolveLocalDaemonRestartOutcome(
                result: FfiLocalDaemonSyncResult(status: "updated", daemonVersion: "0.16.5", source: "bundled"),
                expectingUpgradeTo: "0.16.5"
            ),
            .upgraded(version: "0.16.5")
        )
        XCTAssertEqual(
            OrbitMacAppStore.resolveLocalDaemonRestartOutcome(
                result: FfiLocalDaemonSyncResult(status: "restarted", daemonVersion: "0.16.4", source: "existing"),
                expectingUpgradeTo: "0.16.5"
            ),
            .noBundledSidecar(currentVersion: "0.16.4", targetVersion: "0.16.5")
        )
        XCTAssertEqual(
            OrbitMacAppStore.resolveLocalDaemonRestartOutcome(
                result: FfiLocalDaemonSyncResult(status: "restarted", daemonVersion: "0.16.4", source: "existing"),
                expectingUpgradeTo: nil
            ),
            .restarted
        )
        XCTAssertEqual(
            OrbitMacAppStore.resolveLocalDaemonRestartOutcome(
                result: FfiLocalDaemonSyncResult(status: "restarted", daemonVersion: "0.16.5", source: "existing"),
                expectingUpgradeTo: "0.16.5"
            ),
            .restarted
        )
    }

    @MainActor
    func testComposerAutocompletePanelMeasuresRealContentHeightAndAnchorsAbovePill() {
        let store = OrbitMacAppStore()
        let prefs = OrbitMacWindowPreferences()
        let stageVC = OrbitStageContainerViewController(store: store, preferences: prefs)
        let win = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 1200, height: 800),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.isReleasedWhenClosed = false
        win.contentViewController = stageVC
        win.orderBack(nil)
        win.contentView?.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))

        store.slashCommands = [
            FfiSlashCommand(id: "plan", command: "/plan", label: "Plan", description: "Plan carefully", shortcutKey: nil, iconKey: "list.bullet", keywords: ["plan"], desktopOnly: false),
            FfiSlashCommand(id: "btw", command: "/btw", label: "BTW", description: "Side question", shortcutKey: nil, iconKey: "bubble", keywords: ["btw"], desktopOnly: false),
            FfiSlashCommand(id: "review", command: "/review", label: "Review", description: "Review changes", shortcutKey: nil, iconKey: "checkmark", keywords: ["review"], desktopOnly: false),
        ]
        store.slashCommandsVersion &+= 1

        func findViews<T: NSView>(in root: NSView, as type: T.Type) -> [T] {
            var out: [T] = []
            if let v = root as? T { out.append(v) }
            for s in root.subviews { out.append(contentsOf: findViews(in: s, as: type)) }
            return out
        }

        // 1. Anchor must sit cleanly above the Composer text editor with full pill width,
        //    and typing `/` mounts the autocomplete overlay directly inside `conversationLaneView`
        //    exactly 8pt above the Composer pill (zero `NSPanel` screen-coordinate drift).
        let tv = findViews(in: win.contentView!, as: OrbitMacComposerTextView.self).first
        let anchor = findViews(in: win.contentView!, as: NSView.self)
            .first(where: { String(describing: type(of: $0)).contains("OrbitAutocompleteAnchorNSView") })
        XCTAssertNotNil(tv)
        XCTAssertNotNil(anchor)
        if let tv, let anchor {
            let lane = stageVC.conversationLaneView
            let tvInLane = tv.convert(tv.bounds, to: lane)
            let anchorInLane = anchor.convert(anchor.bounds, to: lane)
            XCTAssertGreaterThan(anchorInLane.width, 400, "Autocomplete anchor must match the Composer pill width")
            XCTAssertGreaterThan(anchorInLane.minY, tvInLane.maxY - 2.0, "Autocomplete anchor must sit at the top edge above the Composer editor")

            tv.string = "/"
            tv.setSelectedRange(NSRange(location: 1, length: 0))
            tv.didChangeText()
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))

            let overlayView = lane.subviews.first {
                String(describing: type(of: $0)).contains("OrbitMacComposerAutocompleteStrip")
            }
            XCTAssertNotNil(overlayView, "Typing `/` must mount autocomplete overlay directly inside conversationLaneView")
            if let overlayView {
                XCTAssertFalse(overlayView.isHidden)
                XCTAssertGreaterThanOrEqual(
                    overlayView.layer?.zPosition ?? 0,
                    1000,
                    "Autocomplete overlay must sit at elevated CoreAnimation zPosition above GlassEffectContainer shelves"
                )
                XCTAssertEqual(overlayView.frame.minX, round(anchorInLane.minX), accuracy: 1.5, "Overlay left edge must match Composer pill left edge")
                XCTAssertEqual(overlayView.frame.width, round(anchorInLane.width), accuracy: 1.5, "Overlay width must match Composer pill width")
                XCTAssertEqual(overlayView.frame.minY, round(anchorInLane.maxY + 8), accuracy: 1.5, "Overlay must sit exactly 8pt above Composer pill")
                XCTAssertGreaterThan(overlayView.frame.height, 100, "3-item `/` overlay must render full row height")
                XCTAssertLessThan(overlayView.frame.maxY, lane.bounds.maxY, "Overlay must stay strictly below lane top")
            }
        }

        // 2. Short 3-item `/` strip must measure to real content height (never 0/56pt collapse and never greedy 280pt bloat).
        let shortState = OrbitMacComposerAutocompleteState()
        let tok = OrbitComposerActiveToken(trigger: .slash, query: "", replaceRange: NSRange(location: 0, length: 1))
        shortState.setActiveToken(tok)
        shortState.recomputeItems(
            for: tok,
            slashCommands: store.slashCommands,
            slashCommandsVersion: store.slashCommandsVersion,
            workspaceFiles: [],
            workspaceFilesVersion: 0,
            sidebarSnapshotVersion: 0,
            agentHandlesProvider: { [] }
        )
        let hcShort = NSHostingController(
            rootView: OrbitMacComposerAutocompleteStrip(store: store, state: shortState, preferences: prefs, onSelect: { _, _ in })
        )
        hcShort.sizingOptions = []
        let shortSize = hcShort.sizeThatFits(in: CGSize(width: 692, height: 296))
        XCTAssertGreaterThan(shortSize.height, 100, "3-item autocomplete strip must measure full row height via NSHostingController.sizeThatFits")
        XCTAssertLessThan(shortSize.height, 270, "Short <=6 item autocomplete strip should hug its rows without greedy ScrollView expansion")

        // 3. Long 12-item `/` strip caps cleanly at ~280-296pt with scrolling enabled.
        store.slashCommands = (0..<12).map { i in
            FfiSlashCommand(id: "cmd\(i)", command: "/cmd\(i)", label: "Command \(i)", description: "Description \(i)", shortcutKey: nil, iconKey: "command", keywords: ["cmd"], desktopOnly: false)
        }
        store.slashCommandsVersion &+= 1
        let longState = OrbitMacComposerAutocompleteState()
        longState.setActiveToken(tok)
        longState.recomputeItems(
            for: tok,
            slashCommands: store.slashCommands,
            slashCommandsVersion: store.slashCommandsVersion,
            workspaceFiles: [],
            workspaceFilesVersion: 0,
            sidebarSnapshotVersion: 0,
            agentHandlesProvider: { [] }
        )
        let hcLong = NSHostingController(
            rootView: OrbitMacComposerAutocompleteStrip(store: store, state: longState, preferences: prefs, onSelect: { _, _ in })
        )
        hcLong.sizingOptions = []
        let longSize = hcLong.sizeThatFits(in: CGSize(width: 692, height: 296))
        XCTAssertGreaterThanOrEqual(longSize.height, 260)
        XCTAssertLessThanOrEqual(longSize.height, 296)

        win.orderOut(nil)
    }

    @MainActor
    func testThreeStateTurnLifecyclePhaseGatesChangesBarFooterAndWorkFold() {
        // 1. Lifecycle resolver matches Codex / Claude Code semantics:
        //    - historical turn (`!isLastTurn`) is always `.settled`
        XCTAssertEqual(
            OrbitMacStageLogic.resolveTurnLifecyclePhase(
                isLastTurn: false,
                isForegroundRunning: true,
                hasLiveNonTimerBackgroundTasks: true,
                hasLiveSubagents: true
            ),
            .settled
        )
        //    - active foreground stream -> `.foregroundRunning`
        XCTAssertEqual(
            OrbitMacStageLogic.resolveTurnLifecyclePhase(
                isLastTurn: true,
                isForegroundRunning: true,
                hasLiveNonTimerBackgroundTasks: false,
                hasLiveSubagents: false
            ),
            .foregroundRunning
        )
        //    - paused foreground + live non-timer background task -> `.awaitingAsyncWork`
        XCTAssertEqual(
            OrbitMacStageLogic.resolveTurnLifecyclePhase(
                isLastTurn: true,
                isForegroundRunning: false,
                hasLiveNonTimerBackgroundTasks: true,
                hasLiveSubagents: false
            ),
            .awaitingAsyncWork
        )
        //    - paused foreground + live running subagent -> `.awaitingAsyncWork`
        XCTAssertEqual(
            OrbitMacStageLogic.resolveTurnLifecyclePhase(
                isLastTurn: true,
                isForegroundRunning: false,
                hasLiveNonTimerBackgroundTasks: false,
                hasLiveSubagents: true
            ),
            .awaitingAsyncWork
        )
        //    - paused foreground + no live non-timer tasks/subagents (e.g. armed timer only) -> `.settled`
        XCTAssertEqual(
            OrbitMacStageLogic.resolveTurnLifecyclePhase(
                isLastTurn: true,
                isForegroundRunning: false,
                hasLiveNonTimerBackgroundTasks: false,
                hasLiveSubagents: false,
                isAgentBackgroundWaitingFallback: false
            ),
            .settled
        )

        // 2. Build a synthetic turn with tool step + final reply + diff + completedAtMs.
        let toolItem = FfiTimelineItem.toolCall(
            seq: 2,
            callId: "tool-1",
            status: .completed,
            summaryTitle: "Build project",
            previewBody: "cargo build",
            detail: .shell(command: "cargo build", cwd: "/repo", exitCode: 0, outputPreview: nil),
            stepDescriptor: nil,
            diffFiles: [],
            timestampMs: 1_000
        )
        let replyItem = FfiTimelineItem.assistantMessage(
            seq: 4,
            itemId: "msg-1",
            text: "Started background verification.",
            streaming: false,
            blocks: [],
            timestampMs: 2_000
        )
        let counts = FfiTurnWorkCounts(
            editedFileCount: 1,
            createdFileCount: 0,
            commandCount: 1,
            readFileCount: 0,
            searchCount: 0,
            subagentCount: 0,
            mcpServerCount: 0,
            otherToolCount: 0,
            thoughtCount: 0,
            narrationCount: 0,
            actionSteps: 1,
            totalSteps: 1,
            failedCount: 0,
            deniedCount: 0,
            unrecoveredFailureCount: 0,
            additions: 5,
            deletions: 2
        )
        let summary = FfiWorkSummaryResult(
            counts: counts,
            label: "Ran 1 command",
            liveLabel: "Running command",
            liveDetail: nil,
            labelIncludesFailure: false
        )
        let stepSeg = FfiTurnLiveSegment.stepGroup(
            key: "seg-step",
            firstSeq: 2,
            items: [toolItem],
            summary: summary,
            thoughtDurationMs: nil,
            workDurationMs: 1200,
            startedAtMs: 1_000,
            latestActivityMs: 2_000,
            hasFollowingContent: true,
            hasRunningStep: false,
            workOrdinal: 0,
            foldHint: nil
        )
        let replySeg = FfiTurnLiveSegment.assistantMessage(key: "seg-reply", item: replyItem)
        let turn = FfiStageTurn(
            key: "turn-1",
            turnIndex: 1,
            anchorSeq: 10,
            userPrompt: nil,
            agentMessage: nil,
            isCompactionCommand: false,
            foldedSteps: [toolItem],
            workCounts: counts,
            workSummaryLabel: summary.label,
            workSummaryLiveLabel: summary.liveLabel,
            workSummaryLiveDetail: nil,
            workSummaryIncludesFailure: false,
            thoughtDurationMs: nil,
            workDurationMs: 1200,
            turnDurationMs: 2000,
            terminalReply: replyItem,
            lastAssistantReply: replyItem,
            notices: [],
            compactions: [],
            liveSegments: [stepSeg, replySeg],
            turnDiffs: [
                FfiTurnFileDiffSummary(path: "src/main.rs", additions: 5, deletions: 2)
            ],
            hasError: false,
            hasUnrecoveredError: false,
            hasActiveItem: false,
            startedAtMs: 1_000,
            completedAtMs: 3_000,
            latestActivityMs: 3_000,
            latestVisibleProgressMs: 3_000,
            foldHint: nil,
            displaySegments: [stepSeg, replySeg],
            hasVisibleBody: true,
            forkUpToSeq: 10,
            footerReplyText: "Started background verification.",
            effectiveWorkDurationMs: 1200,
            trailingActivityStartedAtMs: nil
        )

        // While `.awaitingAsyncWork`:
        // - Work fold MUST stay unwrapped (never prematurely collapse to "Worked for…").
        let awaitingFold = OrbitMacStageLogic.resolveCompletedTurnWorkFold(
            turn: turn,
            segments: [stepSeg, replySeg],
            isTurnActive: false,
            lifecyclePhase: .awaitingAsyncWork
        )
        XCTAssertFalse(awaitingFold.shouldWrap)

        // - Footer is completely hidden while awaiting async work (no orphan Copy row or dead gap).
        let awaitingFooter = OrbitMacStageLogic.resolveTurnFooter(
            turn: turn,
            isTurnActive: false,
            isLastTurn: true,
            canFork: true,
            lifecyclePhase: .awaitingAsyncWork
        )
        XCTAssertNil(awaitingFooter)

        // Once `.settled`:
        // - Work fold wraps cleanly, and Footer exposes Copy + Fork + Timestamp.
        let settledFold = OrbitMacStageLogic.resolveCompletedTurnWorkFold(
            turn: turn,
            segments: [stepSeg, replySeg],
            isTurnActive: false,
            lifecyclePhase: .settled
        )
        XCTAssertTrue(settledFold.shouldWrap)

        let settledFooter = OrbitMacStageLogic.resolveTurnFooter(
            turn: turn,
            isTurnActive: false,
            isLastTurn: true,
            canFork: true,
            lifecyclePhase: .settled
        )
        XCTAssertEqual(settledFooter?.isAwaitingAsyncWork, false)
        XCTAssertEqual(settledFooter?.showFork, true)
        XCTAssertEqual(settledFooter?.completedAtMs, 3_000)

        // 3. Trailing settled delegation re-enables trailing activity while foreground is still running.
        XCTAssertTrue(
            OrbitMacStageLogic.resolveNeedsTrailingActivity(
                isTurnActive: true,
                isWaitingOnlyOnBackgroundTasks: false,
                lastSegment: stepSeg,
                isTrailingSettledDelegation: true
            )
        )
    }
    @MainActor
    func testMultiDeviceComposerDraftClearCancelsPendingOutboundAndPrunesMetadata() async {
        let store = OrbitMacAppStore()
        let hostCard = FfiHostCard(
            hostId: "h1",
            displayName: "Studio",
            hostname: "localhost",
            customName: nil,
            sshAlias: nil,
            routeMode: .auto,
            remoteDaemonPort: 6868,
            customDirectEndpoint: nil,
            viaSshTunnel: false,
            lastPingMs: 1,
            daemonVersion: "0.16.5",
            daemonProtocolVersion: 2,
            clientProtocolVersion: 2,
            osArch: "macos-arm64",
            daemonPubkeyB64: "",
            directEndpoints: [],
            relayUrl: nil,
            connectionState: .onlineDirect,
            lastError: nil,
            availableProviders: [.claudeCode, .codex],
            workspaceCount: 1,
            agentCount: 1,
            pendingApprovalCount: 0,
            supportsServerQueue: true,
            isLocal: true,
            meshParticipate: false,
            composerDraftSyncSupported: true
        )
        store.fleet.applyOverview(
            FfiFleetOverview(
                revision: 1,
                totalPendingApprovals: 0,
                hosts: [hostCard],
                projects: [],
                projectOrder: []
            )
        )
        store.selectSession(hostId: "h1", agentId: "ag_1")
        await store.composer.switchScope(to: "h1::ag_1", core: nil)

        let wireKey = "h1::ag_1"
        let localKey = "h1::ag_1"

        // 1. Authoritative remote clear cancels pre-existing outbound debounce task & clears local-only edit.
        let keepMention = OrbitComposerInlineMentionRecord(token: "@Keep.swift", kind: "file", path: "Keep.swift")
        let dropMention = OrbitComposerInlineMentionRecord(token: "@Drop.swift", kind: "file", path: "Drop.swift")
        store.composer.text = "local draft @Keep.swift @Drop.swift"
        store.composer.slashDirectiveRaw = "plan"
        store.composerParity.activeSlashDirective = .plan
        store.composer.inlineMentionsJson = OrbitComposerInlineMentionRecord.encodeArray([keepMention, dropMention])
        store.markComposerWireScopeLocallyEdited(wireKey)
        store.composerDraftSyncGenerationByWireKey[wireKey] = 4
        let pendingTask: Task<Void, Never> = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 5_000_000_000)
            } catch {}
        }
        store.composerDraftSyncTaskByWireKey[wireKey] = pendingTask
        store.composerDraftSyncPendingImmediateByWireKey[wireKey] = false

        var recordBeforePull = store.composer.cachedDraftRecord(forKey: localKey)
        // Simulate a wall-clock millisecond ticking during the async `.utility` FFI pull:
        // semantic draft content is unchanged so the authoritative clear MUST still apply.
        recordBeforePull?.updatedAtMs -= 50
        store.reconcilePulledRemoteComposerDraft(
            hostId: "h1",
            scopeKey: "ag_1",
            localKey: localKey,
            wireKey: wireKey,
            fetched: nil,
            isAuthoritativeRemoteEvent: true,
            wasLocallyEditedBeforePull: true,
            localTextBeforePull: store.composer.text,
            localRecordBeforePull: recordBeforePull,
            richAttachmentsBeforePull: nil,
            legacyAttachmentsBeforePull: nil,
            syncGenBeforePull: 4,
            hadOutboundTaskBeforePull: true
        )
        XCTAssertEqual(store.composer.text, "")
        XCTAssertNil(store.composer.slashDirectiveRaw)
        XCTAssertNil(store.composerParity.activeSlashDirective)
        XCTAssertEqual(store.composer.inlineMentionsJson, "[]")
        XCTAssertNil(store.composerDraftSyncTaskByWireKey[wireKey], "Pre-existing outbound debounce must be canceled")
        XCTAssertTrue(pendingTask.isCancelled, "Canceled debounce task must not wake up and resurrect stale text")
        XCTAssertGreaterThan(store.composerDraftSyncGenerationByWireKey[wireKey] ?? 0, 4)
        XCTAssertFalse(store.locallyEditedComposerWireScopes.contains(wireKey))
        XCTAssertFalse(store.remoteSyncedComposerScopesByHost["h1"]?.contains("ag_1") ?? false)

        // 2. Typing *during* the async pull still protects fresh local text from remote clear.
        store.composer.text = "fresh typing during pull"
        store.markComposerWireScopeLocallyEdited(wireKey)
        store.composerDraftSyncGenerationByWireKey[wireKey] = 7
        store.reconcilePulledRemoteComposerDraft(
            hostId: "h1",
            scopeKey: "ag_1",
            localKey: localKey,
            wireKey: wireKey,
            fetched: nil,
            isAuthoritativeRemoteEvent: true,
            wasLocallyEditedBeforePull: true,
            localTextBeforePull: "old text",
            localRecordBeforePull: nil,
            richAttachmentsBeforePull: nil,
            legacyAttachmentsBeforePull: nil,
            syncGenBeforePull: 6,
            hadOutboundTaskBeforePull: true
        )
        XCTAssertEqual(store.composer.text, "fresh typing during pull")

        // 3. Non-empty remote replacement clears stale directive and prunes orphaned @mentions.
        store.composer.text = "mac draft @Keep.swift @Drop.swift"
        store.composer.slashDirectiveRaw = "plan"
        store.composerParity.activeSlashDirective = .plan
        store.composer.inlineMentionsJson = OrbitComposerInlineMentionRecord.encodeArray([keepMention, dropMention])
        store.applyRemoteSyncedComposerDraft(
            hostId: "h1",
            scopeKey: "ag_1",
            draft: FfiComposerDraftState(
                scopeKey: "ag_1",
                text: "phone edit @Keep.swift",
                config: nil,
                revision: 10,
                updatedAtMs: 1_700_000_010,
                originClientId: "ios-peer"
            )
        )
        XCTAssertEqual(store.composer.text, "phone edit @Keep.swift")
        XCTAssertTrue(store.composer.isDraftFromRemote(forKey: localKey))
        XCTAssertNil(store.composer.slashDirectiveRaw)
        XCTAssertNil(store.composerParity.activeSlashDirective)
        let surviving = OrbitComposerInlineMentionRecord.decodeArray(from: store.composer.inlineMentionsJson)
        XCTAssertEqual(surviving.map(\.token), ["@Keep.swift"])

        // 4. Idempotent remote update with identical text keeps local directive/mentions intact.
        store.composer.slashDirectiveRaw = "goal"
        store.composerParity.activeSlashDirective = .goal
        store.applyRemoteSyncedComposerDraft(
            hostId: "h1",
            scopeKey: "ag_1",
            draft: FfiComposerDraftState(
                scopeKey: "ag_1",
                text: "phone edit @Keep.swift",
                config: nil,
                revision: 11,
                updatedAtMs: 1_700_000_011,
                originClientId: "ios-peer"
            )
        )
        XCTAssertEqual(store.composer.slashDirectiveRaw, "goal")
        XCTAssertEqual(store.composerParity.activeSlashDirective, .goal)

        // 5. Non-authoritative session-focus pull with nil preserves local-only draft.
        store.remoteSyncedComposerScopesByHost["h1"]?.remove("ag_1")
        store.composer.text = "local sqlite draft"
        store.unmarkComposerWireScopeLocallyEdited(wireKey)
        store.reconcilePulledRemoteComposerDraft(
            hostId: "h1",
            scopeKey: "ag_1",
            localKey: localKey,
            wireKey: wireKey,
            fetched: nil,
            isAuthoritativeRemoteEvent: false,
            wasLocallyEditedBeforePull: false,
            localTextBeforePull: "local sqlite draft",
            localRecordBeforePull: store.composer.cachedDraftRecord(forKey: localKey),
            richAttachmentsBeforePull: nil,
            legacyAttachmentsBeforePull: nil,
            syncGenBeforePull: store.composerDraftSyncGenerationByWireKey[wireKey] ?? 0,
            hadOutboundTaskBeforePull: false
        )
        XCTAssertEqual(store.composer.text, "local sqlite draft")

        // 6. Config-only `__draft__` clear clears text while keeping `__draft__` registered and config intact.
        store.startNewSessionDraft(hostId: "h1", cwd: "/repo")
        await store.composer.switchScope(to: "draft::h1", core: nil)
        let cfg = FfiComposerDraftConfig(
            provider: .codex,
            acpAgentId: nil,
            model: "gpt-5.4",
            effort: .high,
            fastMode: false,
            mode: .auto
        )
        store.composer.text = "pending new-session text"
        store.applyRemoteSyncedComposerDraft(
            hostId: "h1",
            scopeKey: "__draft__",
            draft: FfiComposerDraftState(
                scopeKey: "__draft__",
                text: "",
                config: cfg,
                revision: 12,
                updatedAtMs: 1_700_000_012,
                originClientId: nil
            )
        )
        XCTAssertEqual(store.composer.text, "")
        XCTAssertEqual(store.draftModel, "gpt-5.4")
        XCTAssertTrue(store.remoteSyncedComposerScopesByHost["h1"]?.contains("__draft__") ?? false)

        // 7. Programmatic non-empty -> empty clear discards CJK IME marked text while fresh Pinyin
        //    entry into an empty composer stays untouched.
        func makeBridge(text: String, hasMarkedText: Bool) -> OrbitMacComposerTextViewBridge {
            OrbitMacComposerTextViewBridge(
                draftKey: "h1::ag_1",
                text: .constant(text),
                hasMarkedText: .constant(hasMarkedText),
                cursorRequest: nil,
                measuredHeight: .constant(28),
                minHeight: 28,
                maxHeight: 160,
                fontSize: 14,
                sendOnEnter: true,
                focusNonce: 0,
                inlineMentionTargets: [],
                onTextEdited: {},
                onClearDismissal: {},
                onActiveTokenChanged: { _ in },
                onEnterAction: { _ in false },
                onNavigationKey: { _ in false },
                onSpaceKey: { _ in false },
                onCyclePermissionMode: { false },
                onAtomicMentionEdit: { _, _ in false },
                onBackspaceAtStart: { false },
                onEscapeKey: { false },
                onHistoryNavigate: { _ in false },
                onDropFiles: { _ in },
                onDragTargetedChanged: { _ in },
                onPasteImage: { _, _ in },
                onPasteTiffImage: { _, _ in },
                onLargeTextPasted: { _ in false },
                onFocusChanged: { _ in }
            )
        }
        let bridgeContainer = NSHostingView(rootView: makeBridge(text: "", hasMarkedText: false))
        bridgeContainer.frame = NSRect(x: 0, y: 0, width: 400, height: 60)
        bridgeContainer.layoutSubtreeIfNeeded()
        func findComposerTV(in view: NSView) -> OrbitMacComposerTextView? {
            if let tv = view as? OrbitMacComposerTextView { return tv }
            for sub in view.subviews {
                if let found = findComposerTV(in: sub) { return found }
            }
            return nil
        }
        guard let tv = findComposerTV(in: bridgeContainer) else {
            XCTFail("Expected OrbitMacComposerTextView inside bridge")
            return
        }
        // 7a. Fresh Pinyin into an empty composer MUST NOT be cleared.
        tv.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange(location: 0, length: 0))
        XCTAssertTrue(tv.hasMarkedText())
        bridgeContainer.rootView = makeBridge(text: "", hasMarkedText: true)
        bridgeContainer.layoutSubtreeIfNeeded()
        XCTAssertTrue(tv.hasMarkedText(), "Fresh Pinyin in an empty composer must not be discarded")
        // 7b. Remote clear after non-empty committed text MUST discard IME marked text and clear.
        tv.unmarkText()
        bridgeContainer.rootView = makeBridge(text: "你好", hasMarkedText: false)
        bridgeContainer.layoutSubtreeIfNeeded()
        tv.setMarkedText("shijie", selectedRange: NSRange(location: 6, length: 0), replacementRange: NSRange(location: 2, length: 0))
        XCTAssertTrue(tv.hasMarkedText())
        bridgeContainer.rootView = makeBridge(text: "", hasMarkedText: true)
        bridgeContainer.layoutSubtreeIfNeeded()
        XCTAssertFalse(tv.hasMarkedText(), "Programmatic non-empty -> empty clear must discard CJK IME marked text")
        XCTAssertEqual(tv.string, "", "Composer NSTextView must be empty after remote clear during IME input")
    }

    @MainActor
    func testAppVisibilityLifecycleGuardsAgainstUnfocusedPauseAndRapidFlapRace() {
        let store = OrbitMacAppStore()
        XCTAssertFalse(store.isAppCoreInBackground)
        XCTAssertEqual(store.appLifecycleSequence, 0)

        // 1. Staying visible (e.g., unfocused on a second monitor / side-by-side) keeps core in foreground.
        store.handleAppVisibilityChanged(isVisible: true)
        XCTAssertFalse(store.isAppCoreInBackground)
        XCTAssertEqual(store.appLifecycleSequence, 0, "Redundant visible callback while already foreground must be a no-op")

        // 2. Truly hidden / minimized / occluded transitions cleanly to background mode.
        store.handleAppVisibilityChanged(isVisible: false)
        XCTAssertTrue(store.isAppCoreInBackground)
        let bgSeq = store.appLifecycleSequence
        XCTAssertGreaterThan(bgSeq, 0)

        // 3. Returning to visible immediately flips back to foreground with monotonic sequence bump.
        store.handleAppVisibilityChanged(isVisible: true)
        XCTAssertFalse(store.isAppCoreInBackground)
        XCTAssertGreaterThan(store.appLifecycleSequence, bgSeq)

        // 4. Rapid hide -> show bumps sequence past background so stale background work cannot overwrite foreground.
        store.handleAppBackground()
        let staleBgSeq = store.appLifecycleSequence
        store.handleAppForeground()
        XCTAssertFalse(store.isAppCoreInBackground)
        XCTAssertGreaterThan(store.appLifecycleSequence, staleBgSeq)
    }

    @MainActor
    func testSidebarUpdatePillPriorityAndTopStageBannerRemoved() {
        let store = OrbitMacAppStore()
        let olderHost = FfiHostCard(
            hostId: "h-old",
            displayName: "Devbox",
            hostname: "devbox.local",
            customName: nil,
            sshAlias: nil,
            routeMode: .auto,
            remoteDaemonPort: 6868,
            customDirectEndpoint: nil,
            viaSshTunnel: false,
            lastPingMs: 12,
            daemonVersion: "0.16.4",
            daemonProtocolVersion: 1,
            clientProtocolVersion: 2,
            osArch: "linux-x86_64",
            daemonPubkeyB64: "",
            directEndpoints: [],
            relayUrl: nil,
            connectionState: .onlineDirect,
            lastError: nil,
            availableProviders: [.codex],
            workspaceCount: 1,
            agentCount: 1,
            pendingApprovalCount: 0,
            supportsServerQueue: true,
            isLocal: false,
            meshParticipate: false,
            composerDraftSyncSupported: true
        )

        // 1. Healthy state hides pill completely.
        XCTAssertNil(
            OrbitMacSidebarUpdatePillModel.resolve(
                updaterStatus: .idle,
                availableUpdateVersion: nil,
                dismissedAppUpdateVersion: nil,
                dismissedPausedUpdateSummary: nil,
                upgradingHostIds: [],
                activeHost: nil,
                allHosts: [],
                clientVersion: "0.16.5",
                dismissedVersionMismatchByHost: [:]
            )
        )

        // 2. Daemon strictly behind (both protocol & semver) shows daemon pill and respects dismiss.
        let daemonModel = OrbitMacSidebarUpdatePillModel.resolve(
            updaterStatus: .idle,
            availableUpdateVersion: nil,
            dismissedAppUpdateVersion: nil,
            dismissedPausedUpdateSummary: nil,
            upgradingHostIds: [],
            activeHost: olderHost,
            allHosts: [olderHost],
            clientVersion: "0.16.5",
            dismissedVersionMismatchByHost: [:]
        )
        XCTAssertEqual(
            daemonModel,
            .daemonBehind(host: olderHost, daemonVersion: "0.16.4", clientVersion: "0.16.5", isUpgrading: false)
        )
        XCTAssertNil(
            OrbitMacSidebarUpdatePillModel.resolve(
                updaterStatus: .idle,
                availableUpdateVersion: nil,
                dismissedAppUpdateVersion: nil,
                dismissedPausedUpdateSummary: nil,
                upgradingHostIds: [],
                activeHost: olderHost,
                allHosts: [olderHost],
                clientVersion: "0.16.5",
                dismissedVersionMismatchByHost: ["h-old": "0.16.4"]
            )
        )

        // 3. App update outranks daemon mismatch; fleet progress outranks everything.
        // Guard: `.readyToRelaunch` without a strictly newer available version must NEVER show a stale "Update Ready" pill.
        XCTAssertNil(
            OrbitMacSidebarUpdatePillModel.resolve(
                updaterStatus: .readyToRelaunch,
                availableUpdateVersion: nil,
                dismissedAppUpdateVersion: nil,
                dismissedPausedUpdateSummary: nil,
                upgradingHostIds: [],
                activeHost: nil,
                allHosts: [],
                clientVersion: "0.16.5",
                dismissedVersionMismatchByHost: [:]
            )
        )
        XCTAssertNil(
            OrbitMacSidebarUpdatePillModel.resolve(
                updaterStatus: .readyToRelaunch,
                availableUpdateVersion: "0.16.5",
                dismissedAppUpdateVersion: nil,
                dismissedPausedUpdateSummary: nil,
                upgradingHostIds: [],
                activeHost: nil,
                allHosts: [],
                clientVersion: "0.16.5",
                dismissedVersionMismatchByHost: [:]
            )
        )
        XCTAssertEqual(
            OrbitMacSidebarUpdatePillModel.resolve(
                updaterStatus: .readyToRelaunch,
                availableUpdateVersion: "0.17.0",
                dismissedAppUpdateVersion: nil,
                dismissedPausedUpdateSummary: nil,
                upgradingHostIds: [],
                activeHost: olderHost,
                allHosts: [olderHost],
                clientVersion: "0.16.5",
                dismissedVersionMismatchByHost: [:]
            ),
            .appUpdate(version: "0.17.0", isReadyToRelaunch: true)
        )
        XCTAssertEqual(
            OrbitMacSidebarUpdatePillModel.resolve(
                updaterStatus: .upgradingRemoteFleet(currentHost: "Devbox", completed: 1, total: 2),
                availableUpdateVersion: "0.17.0",
                dismissedAppUpdateVersion: nil,
                dismissedPausedUpdateSummary: nil,
                upgradingHostIds: ["h-old"],
                activeHost: olderHost,
                allHosts: [olderHost],
                clientVersion: "0.16.5",
                dismissedVersionMismatchByHost: [:]
            ),
            .upgradingFleet(completed: 1, total: 2, currentHost: "Devbox")
        )
        // Guard: `.pausedWithFailures` MUST outrank `.appUpdate` so remote failures surface "Update paused / Review"
        // immediately instead of being shadowed by the available app version.
        XCTAssertEqual(
            OrbitMacSidebarUpdatePillModel.resolve(
                updaterStatus: .pausedWithFailures(failedHostIds: ["h-old"], summary: "Old Box: timeout"),
                availableUpdateVersion: "0.17.0",
                dismissedAppUpdateVersion: nil,
                dismissedPausedUpdateSummary: nil,
                upgradingHostIds: [],
                activeHost: olderHost,
                allHosts: [olderHost],
                clientVersion: "0.16.5",
                dismissedVersionMismatchByHost: [:]
            ),
            .pausedWithFailures(failedHostId: "h-old", summary: "Old Box: timeout")
        )
        // Dismissing the paused banner falls back to `.appUpdate` so the user can retry.
        XCTAssertEqual(
            OrbitMacSidebarUpdatePillModel.resolve(
                updaterStatus: .pausedWithFailures(failedHostIds: ["h-old"], summary: "Old Box: timeout"),
                availableUpdateVersion: "0.17.0",
                dismissedAppUpdateVersion: nil,
                dismissedPausedUpdateSummary: "Old Box: timeout",
                upgradingHostIds: [],
                activeHost: olderHost,
                allHosts: [olderHost],
                clientVersion: "0.16.5",
                dismissedVersionMismatchByHost: [:]
            ),
            .appUpdate(version: "0.17.0", isReadyToRelaunch: false)
        )
        // Active DMG download/verify/install states outrank everything and map to `.installingAppUpdate`.
        XCTAssertEqual(
            OrbitMacSidebarUpdatePillModel.resolve(
                updaterStatus: .downloadingAppUpdate(version: "0.17.0", progress: 0.42, detail: "Downloading v0.17.0…"),
                availableUpdateVersion: "0.17.0",
                dismissedAppUpdateVersion: "0.17.0",
                dismissedPausedUpdateSummary: nil,
                upgradingHostIds: [],
                activeHost: olderHost,
                allHosts: [olderHost],
                clientVersion: "0.16.5",
                dismissedVersionMismatchByHost: [:]
            ),
            .installingAppUpdate(version: "0.17.0", progress: 0.42, detail: "Downloading v0.17.0…", phase: .downloading)
        )
        XCTAssertEqual(
            OrbitMacSidebarUpdatePillModel.resolve(
                updaterStatus: .verifyingAppUpdate(version: "0.17.0", detail: "Verifying SHA-256…"),
                availableUpdateVersion: "0.17.0",
                dismissedAppUpdateVersion: nil,
                dismissedPausedUpdateSummary: nil,
                upgradingHostIds: [],
                activeHost: olderHost,
                allHosts: [olderHost],
                clientVersion: "0.16.5",
                dismissedVersionMismatchByHost: [:]
            ),
            .installingAppUpdate(version: "0.17.0", progress: nil, detail: "Verifying SHA-256…", phase: .verifying)
        )
        XCTAssertEqual(
            OrbitMacSidebarUpdatePillModel.resolve(
                updaterStatus: .installingAppUpdate(version: "0.17.0", detail: "Installing…"),
                availableUpdateVersion: "0.17.0",
                dismissedAppUpdateVersion: nil,
                dismissedPausedUpdateSummary: nil,
                upgradingHostIds: [],
                activeHost: olderHost,
                allHosts: [olderHost],
                clientVersion: "0.16.5",
                dismissedVersionMismatchByHost: [:]
            ),
            .installingAppUpdate(version: "0.17.0", progress: nil, detail: "Installing…", phase: .installing)
        )

        // 4. Main workspace window must NEVER mount the top-of-stage connection/update banner, even offline.
        store.ui.isNetworkOffline = true
        let prefs = OrbitMacWindowPreferences()
        let windowController = MainWorkspaceWindowController(
            store: store,
            preferences: prefs,
            onOpenCommandPalette: {},
            onOpenSettings: {}
        )
        windowController.stageController.loadViewIfNeeded()
        func containsConnectionBannerHost(in view: NSView) -> Bool {
            if view is OrbitAutoPassThroughHostingView<OrbitMacShellConnectionBannerHost> {
                return true
            }
            return view.subviews.contains(where: containsConnectionBannerHost(in:))
        }
        XCTAssertFalse(
            containsConnectionBannerHost(in: windowController.stageController.conversationLaneView),
            "Conversation stage lane must never mount a top floating status banner in any state"
        )

        // 5. Sidebar update pill renders compactly (~32pt height) inside a 240pt sidebar width.
        let pill = OrbitMacSidebarUpdatePill(
            store: store,
            model: .appUpdate(version: "0.17.0", isReadyToRelaunch: true),
            palette: .light,
            onOpenHostsSettings: { _ in }
        )
        let host = NSHostingView(rootView: pill.frame(width: 224))
        host.sizingOptions = [.intrinsicContentSize]
        let size = host.fittingSize
        XCTAssertLessThanOrEqual(size.width, 226)
        XCTAssertLessThanOrEqual(size.height, 36)
    }

    @MainActor
    func testNewConversationLaunchpadCentersComposerAndHidesDuplicateEmptyHero() {
        let store = OrbitMacAppStore()
        let prefs = OrbitMacWindowPreferences()
        let stageVC = OrbitStageContainerViewController(store: store, preferences: prefs)
        stageVC.loadViewIfNeeded()

        // 1. Before boot finishes, composer stays docked and booting empty state is shown.
        XCTAssertFalse(stageVC.isLaunchpadCenteredForTest)
        XCTAssertTrue(stageVC.isEmptyStateVisible)

        // 2. Ready + draft new session centers the cohesive Launchpad (heading + context bar +
        //    composer + shortcut hints) and hides the separate empty-state overlay.
        store.bootState = .ready
        store.startNewSessionDraft(hostId: "h1", cwd: "/repo")
        stageVC.syncLaunchpadStateForTest()
        XCTAssertTrue(stageVC.isLaunchpadCenteredForTest)
        XCTAssertFalse(stageVC.isEmptyStateVisible)

        // 3. Switching to an existing empty session returns composer to the bottom dock and
        //    shows the existing-session empty state cleanly (synchronously via stageContextDidChangeNotification).
        store.selectSession(hostId: "h1", agentId: "ag_empty")
        XCTAssertFalse(stageVC.isLaunchpadCenteredForTest)
        XCTAssertTrue(stageVC.isEmptyStateVisible)

        // 4. GPU slide delta matches the Composer pill's exact physical Y travel (center -> bottom is positive,
        //    bottom -> center is negative) with zero mid-flight height-jump tear.
        let downDelta = OrbitStageContainerViewController.computeLaunchpadSlideDeltaY(
            oldFrameMinY: 280,
            newFrameMinY: 0,
            oldIsCentered: true,
            newIsCentered: false
        )
        XCTAssertGreaterThan(downDelta, 280)
        let upDelta = OrbitStageContainerViewController.computeLaunchpadSlideDeltaY(
            oldFrameMinY: 0,
            newFrameMinY: 280,
            oldIsCentered: false,
            newIsCentered: true
        )
        XCTAssertEqual(upDelta, -downDelta, accuracy: 0.01)
    }

    @MainActor
    func testHeroLaunchpadBranchSwitcherFilterSortTargetPathAndCacheSync() {
        // 1. Branch filtering pins current branch first and sorts remaining alphabetically.
        let branches = [
            OrbitGitBranchRecord(name: "feat/zeta", isCurrent: false, upstream: nil, worktreePath: nil),
            OrbitGitBranchRecord(name: "main", isCurrent: true, upstream: "origin/main", worktreePath: nil),
            OrbitGitBranchRecord(name: "feat/alpha", isCurrent: false, upstream: nil, worktreePath: "/tmp/wt-alpha"),
        ]
        XCTAssertEqual(
            OrbitMacComposerHeroHeaderView.filterAndSortBranches(branches, query: "").map(\.name),
            ["main", "feat/alpha", "feat/zeta"]
        )
        XCTAssertEqual(
            OrbitMacComposerHeroHeaderView.filterAndSortBranches(branches, query: "ALPHA").map(\.name),
            ["feat/alpha"]
        )

        // 2. Target repository path resolution covers direct repos, nested repos, and non-Git folders.
        let directGit = OrbitMacComposerHeroHeaderView.ResolvedGitEnvironment(
            isDirectGitRepo: true,
            rootBranch: "main",
            nestedGitRepos: [],
            selectedNestedRepo: nil,
            effectiveUsingWorktree: false
        )
        XCTAssertEqual(directGit.branchTargetRepoPath(defaultCwd: "/repo"), "/repo")

        let nestedRepo = FfiNestedGitRepo(path: "/workspace/api", relativePath: "api", name: "api", gitBranch: "dev")
        let nestedGit = OrbitMacComposerHeroHeaderView.ResolvedGitEnvironment(
            isDirectGitRepo: false,
            rootBranch: nil,
            nestedGitRepos: [nestedRepo],
            selectedNestedRepo: nestedRepo,
            effectiveUsingWorktree: true
        )
        XCTAssertEqual(nestedGit.branchTargetRepoPath(defaultCwd: "/workspace"), "/workspace/api")

        let nonGit = OrbitMacComposerHeroHeaderView.ResolvedGitEnvironment(
            isDirectGitRepo: false,
            rootBranch: nil,
            nestedGitRepos: [],
            selectedNestedRepo: nil,
            effectiveUsingWorktree: false
        )
        XCTAssertNil(nonGit.branchTargetRepoPath(defaultCwd: "/notes"))

        // 3. Checkout cache sync updates both direct repo and nested repo entries instantaneously.
        let store = OrbitMacAppStore()
        store.composerParity.gitReposCache["h1::/repo"] = FfiGitReposInspection(
            path: "/repo",
            isGitRepo: true,
            gitBranch: "main",
            nestedGitRepos: []
        )
        store.composerParity.gitReposCache["h1::/workspace"] = FfiGitReposInspection(
            path: "/workspace",
            isGitRepo: false,
            gitBranch: nil,
            nestedGitRepos: [nestedRepo]
        )
        store.updateCachedGitBranch(hostId: "h1", repoPath: "/repo", branch: "feat/new")
        store.updateCachedGitBranch(hostId: "h1", repoPath: "/workspace/api", branch: "release/1")
        XCTAssertEqual(store.composerParity.gitReposCache["h1::/repo"]?.gitBranch, "feat/new")
        XCTAssertEqual(store.composerParity.gitReposCache["h1::/workspace"]?.nestedGitRepos.first?.gitBranch, "release/1")

        // 4. Project picker excludes temp/system/Desktop/Downloads noise from fallback discovery.
        XCTAssertTrue(OrbitMacComposerHeroHeaderView.isSystemOrTempProjectPath("/tmp"))
        XCTAssertTrue(OrbitMacComposerHeroHeaderView.isSystemOrTempProjectPath("/private/tmp"))
        XCTAssertTrue(OrbitMacComposerHeroHeaderView.isSystemOrTempProjectPath("/private/tmp/demo"))
        XCTAssertTrue(OrbitMacComposerHeroHeaderView.isSystemOrTempProjectPath("/Users/jess/Desktop"))
        XCTAssertTrue(OrbitMacComposerHeroHeaderView.isSystemOrTempProjectPath("/Users/jess/Downloads"))
        XCTAssertTrue(OrbitMacComposerHeroHeaderView.isSystemOrTempProjectPath("/Users/jess/Code/orbit/worktrees/feat"))
        XCTAssertFalse(OrbitMacComposerHeroHeaderView.isSystemOrTempProjectPath("/Users/jess/Code/orbit"))
        XCTAssertFalse(OrbitMacComposerHeroHeaderView.isSystemOrTempProjectPath("/Users/jess/Projects/shop_jujugo"))

        // 5. Adaptive popover list hugs real content when <= threshold and locks explicit maxHeight
        //    when overflowing (prevents macOS 26/27 NSPopover ScrollView+LazyVStack half-row collapse).
        let smallList = OrbitPopoverAdaptiveList(itemCount: 3, maxVisibleItems: 8, maxHeight: 240) {
            ForEach(0..<3, id: \.self) { i in
                Text("branch-\(i)").frame(height: 28)
            }
        }
        let smallHost = NSHostingView(rootView: smallList.frame(width: 240))
        smallHost.sizingOptions = [.intrinsicContentSize]
        XCTAssertGreaterThanOrEqual(smallHost.fittingSize.height, 84)
        XCTAssertLessThanOrEqual(smallHost.fittingSize.height, 92)

        let largeList = OrbitPopoverAdaptiveList(itemCount: 20, maxVisibleItems: 8, maxHeight: 240) {
            ForEach(0..<20, id: \.self) { i in
                Text("branch-\(i)").frame(height: 28)
            }
        }
        let largeHost = NSHostingView(rootView: largeList.frame(width: 240))
        largeHost.sizingOptions = [.intrinsicContentSize]
        XCTAssertEqual(largeHost.fittingSize.height, 240, accuracy: 2.0)
    }

    @MainActor
    func testNestedDisclosureScrollIsolationAndVisibleOverlayScrollbar() {
        let sv = OrbitNestedDisclosureNSScrollView(frame: NSRect(x: 0, y: 0, width: 320, height: 120))
        XCTAssertEqual(sv.scrollerStyle, .overlay)
        XCTAssertFalse(sv.autohidesScrollers, "Scrollable disclosure box must keep a visible overlay scrollbar")
        XCTAssertEqual(sv.verticalScrollElasticity, .none)
        XCTAssertEqual(sv.horizontalScrollElasticity, .none)

        sv.syncScrollCapabilities(vertical: true, horizontal: false)
        XCTAssertTrue(sv.hasVerticalScroller)
        XCTAssertFalse(sv.hasHorizontalScroller)

        // Fresh gesture that can move claims ownership; continuation/momentum stays locked inside;
        // fresh gesture starting already at an edge forwards cleanly to the outer conversation.
        let claim = OrbitNestedDisclosureNSScrollView.shouldConsumeScroll(
            canMoveInDirection: true,
            isContinuationOfOwnedGesture: false,
            isNewGesture: true
        )
        XCTAssertTrue(claim.consume)
        XCTAssertTrue(claim.nextOwned)

        let momentumAtEdge = OrbitNestedDisclosureNSScrollView.shouldConsumeScroll(
            canMoveInDirection: false,
            isContinuationOfOwnedGesture: true,
            isNewGesture: false
        )
        XCTAssertTrue(momentumAtEdge.consume, "Active gesture hitting edge must never spill into outer Stage")
        XCTAssertTrue(momentumAtEdge.nextOwned)

        let freshAtEdge = OrbitNestedDisclosureNSScrollView.shouldConsumeScroll(
            canMoveInDirection: false,
            isContinuationOfOwnedGesture: false,
            isNewGesture: true
        )
        XCTAssertFalse(freshAtEdge.consume, "Fresh gesture starting already at edge must forward to outer Stage")
        XCTAssertFalse(freshAtEdge.nextOwned)
    }

    @MainActor
    func testTrackpadScrollBoostLaunchpadTuningSendButtonParityAndGlassPanelBackdrop() {
        // 1. Trackpad scroll physics matches Tauri/WKWebView 1:1 native 1.0x deltas (0 extra boost),
        //    while discrete mouse wheels remain calibrated to WebKit's 40pt step.
        XCTAssertEqual(OrbitMacScrollPhysicsDecision.trackpadBaseExtraGain, 0.0)
        XCTAssertEqual(OrbitMacScrollPhysicsDecision.trackpadVelocityExtraGain, 0.0)
        XCTAssertEqual(OrbitMacScrollPhysicsDecision.calibratedLineScroll(current: 10.0), 40.0)
        XCTAssertNil(
            OrbitMacScrollPhysicsDecision.extraTrackpadScrollOriginStepY(
                scrollingDeltaY: -1.0,
                isFlipped: true,
                currentOriginY: 200,
                minOriginY: 0,
                maxOriginY: 1200
            )
        )
        XCTAssertNil(
            OrbitMacScrollPhysicsDecision.extraTrackpadScrollOriginStepY(
                scrollingDeltaY: -20.0,
                isFlipped: true,
                currentOriginY: 200,
                minOriginY: 0,
                maxOriginY: 1200
            )
        )
        XCTAssertNil(
            OrbitMacScrollPhysicsDecision.extraTrackpadScrollOriginStepY(
                scrollingDeltaY: -10.0,
                isFlipped: true,
                currentOriginY: 1205,
                minOriginY: 0,
                maxOriginY: 1200
            )
        )
        XCTAssertNil(
            OrbitMacScrollPhysicsDecision.extraTrackpadScrollOriginStepY(
                scrollingDeltaY: 10.0,
                isFlipped: true,
                currentOriginY: -4,
                minOriginY: 0,
                maxOriginY: 1200
            )
        )

        // 2. Composer send button diameter matches adjacent 26pt Composer bar controls & Tauri proportion.
        XCTAssertEqual(OrbitMacComposerActionCircleButton.diameter, 26)

        // 3. Composer Launchpad transitions snap synchronously with zero slide animation.
        XCTAssertEqual(OrbitStageContainerViewController.launchpadSlideDuration, 0)

        // 4. Shared floating panel backdrop mounts child views cleanly on both macOS 26+ and fallback.
        let backdrop = OrbitMacGlassPanelBackdrop(frame: NSRect(x: 0, y: 0, width: 660, height: 480))
        let child = NSView(frame: .zero)
        backdrop.mount(child)
        XCTAssertNotNil(child.superview)
        if #available(macOS 26.0, *) {
            XCTAssertTrue(backdrop.usesNativeLiquidGlass)
            XCTAssertTrue(backdrop.rootView is NSGlassEffectView)
        } else {
            XCTAssertFalse(backdrop.usesNativeLiquidGlass)
        }
    }

    @MainActor
    func testStageScrollPerfTextViewTrackingAreaAndLayerRedrawPolicy() throws {
        // 1. Plain prose / code blocks without `.link` attributes must install ZERO `.mouseMoved`
        //    NSTrackingAreas and configure `.onSetNeedsDisplay` + non-contiguous TextKit layout
        //    so 120Hz scrolling never wakes AppKit tracking areas or re-rasterizes unchanged text.
        let plainAttr = NSAttributedString(
            string: "Plain paragraph text with no hyperlinks at all.",
            attributes: [.font: NSFont.systemFont(ofSize: 14)]
        )
        let plainHost = NSHostingView(
            rootView: OrbitMacInteractiveInlineTextView(
                attributed: plainAttr,
                signature: 101,
                isDark: false,
                textAlignment: .leading,
                minLineHeight: 20,
                onOpenURL: { _ in }
            )
        )
        plainHost.frame = NSRect(x: 0, y: 0, width: 420, height: 44)
        plainHost.layoutSubtreeIfNeeded()

        func findInlineTextView(in view: NSView) -> OrbitInlineLinkTextView? {
            if let tv = view as? OrbitInlineLinkTextView { return tv }
            for sub in view.subviews {
                if let found = findInlineTextView(in: sub) { return found }
            }
            return nil
        }

        let tv = try XCTUnwrap(findInlineTextView(in: plainHost))
        tv.updateTrackingAreas()
        XCTAssertFalse(tv.hasInteractiveLinks)
        XCTAssertTrue(tv.wantsLayer)
        XCTAssertEqual(tv.layerContentsRedrawPolicy, .onSetNeedsDisplay)
        XCTAssertEqual(tv.layoutManager?.allowsNonContiguousLayout, true)
        XCTAssertFalse(
            tv.hasCustomHoverTrackingArea,
            "Link-free OrbitInlineLinkTextView must not install redundant custom .mouseMoved hover tracking area"
        )
        let baselineTrackingAreaCount = tv.trackingAreas.count

        // 2. Applying content containing a `.link` attribute dynamically installs the hover tracking
        //    area, and replacing it with plain text cleanly removes it.
        let linkedAttr = NSMutableAttributedString(
            string: "Check Orbit docs",
            attributes: [.font: NSFont.systemFont(ofSize: 14)]
        )
        linkedAttr.addAttribute(
            .link,
            value: URL(string: "https://orbit.dev")!,
            range: NSRange(location: 6, length: 5)
        )
        tv.applyAttributedContent(linkedAttr, signature: 102, isDark: false)
        XCTAssertTrue(tv.hasInteractiveLinks)
        XCTAssertTrue(
            tv.hasCustomHoverTrackingArea,
            "Linked OrbitInlineLinkTextView must install custom .mouseMoved hover tracking area"
        )
        XCTAssertEqual(tv.trackingAreas.count, baselineTrackingAreaCount + 1)

        tv.applyAttributedContent(plainAttr, signature: 103, isDark: false)
        XCTAssertFalse(tv.hasInteractiveLinks)
        XCTAssertFalse(
            tv.hasCustomHoverTrackingArea,
            "Removing links must tear down custom .mouseMoved hover tracking area"
        )
        XCTAssertEqual(tv.trackingAreas.count, baselineTrackingAreaCount)
    }

    func testStepGroupPreservesExpansionAcrossMidTurnCompactionUntilReplyOrSettle() {
        let emptySummary = FfiWorkSummaryResult(
            counts: FfiTurnWorkCounts(
                editedFileCount: 0,
                createdFileCount: 0,
                commandCount: 0,
                readFileCount: 1,
                searchCount: 0,
                subagentCount: 0,
                mcpServerCount: 0,
                otherToolCount: 0,
                thoughtCount: 0,
                narrationCount: 0,
                actionSteps: 1,
                totalSteps: 1,
                failedCount: 0,
                deniedCount: 0,
                unrecoveredFailureCount: 0,
                additions: 0,
                deletions: 0
            ),
            label: "Read 1 file",
            liveLabel: "Reading…",
            liveDetail: nil,
            labelIncludesFailure: false
        )
        let step0 = FfiTurnLiveSegment.stepGroup(
            key: "s0",
            firstSeq: 1,
            items: [],
            summary: emptySummary,
            thoughtDurationMs: nil,
            workDurationMs: nil,
            startedAtMs: nil,
            latestActivityMs: nil,
            hasFollowingContent: true,
            hasRunningStep: false,
            workOrdinal: 0,
            foldHint: nil
        )
        let compaction = FfiTurnLiveSegment.compaction(key: "cmp1", label: "Context compacted automatically")
        let step1 = FfiTurnLiveSegment.stepGroup(
            key: "s1",
            firstSeq: 3,
            items: [],
            summary: emptySummary,
            thoughtDurationMs: nil,
            workDurationMs: nil,
            startedAtMs: nil,
            latestActivityMs: nil,
            hasFollowingContent: false,
            hasRunningStep: true,
            workOrdinal: 1,
            foldHint: nil
        )
        let reply = FfiTurnLiveSegment.assistantMessage(
            key: "m1",
            item: .assistantMessage(
                seq: 4,
                itemId: "m1",
                text: "Done.",
                streaming: false,
                blocks: [],
                timestampMs: 1_700_000_004
            )
        )

        // 1. Mid-turn compaction right after stepGroup(0) keeps stepGroup(0) expanded while live.
        XCTAssertTrue(
            OrbitMacStageLogic.shouldPreserveExpansionAcrossMidTurnCompaction(
                segments: [step0, compaction],
                segmentIndex: 0,
                isTurnActive: true,
                isLastTurn: true
            )
        )
        // 2. Continuing tool steps after compaction still keeps pre-compaction stepGroup(0) expanded.
        XCTAssertTrue(
            OrbitMacStageLogic.shouldPreserveExpansionAcrossMidTurnCompaction(
                segments: [step0, compaction, step1],
                segmentIndex: 0,
                isTurnActive: true,
                isLastTurn: true
            )
        )
        XCTAssertFalse(
            OrbitMacStageLogic.shouldPreserveExpansionAcrossMidTurnCompaction(
                segments: [step0, compaction, step1],
                segmentIndex: 2,
                isTurnActive: true,
                isLastTurn: true
            )
        )
        // 3. Once an assistant message arrives after compaction, stepGroup(0) collapses cleanly.
        XCTAssertFalse(
            OrbitMacStageLogic.shouldPreserveExpansionAcrossMidTurnCompaction(
                segments: [step0, compaction, step1, reply],
                segmentIndex: 0,
                isTurnActive: true,
                isLastTurn: true
            )
        )
        // 4. Once the turn settles (`isTurnActive == false`), stepGroup(0) collapses cleanly.
        XCTAssertFalse(
            OrbitMacStageLogic.shouldPreserveExpansionAcrossMidTurnCompaction(
                segments: [step0, compaction, step1],
                segmentIndex: 0,
                isTurnActive: false,
                isLastTurn: true
            )
        )
    }

    @MainActor
    func testInlineDiffPreviewShortDiffNeverCollapsesToEmptyFooterStrip() {
        let shortLines: [FfiDiffLine] = [
            FfiDiffLine(kind: .hunkHeader, oldLine: nil, newLine: nil, content: "@@ -481,3 +481,3 @@"),
            FfiDiffLine(kind: .removed, oldLine: 482, newLine: nil, content: "if now - lastActiveTurnPublishMediaTime < 0.10 {"),
            FfiDiffLine(kind: .added, oldLine: nil, newLine: 482, content: "if now - lastActiveTurnPublishMediaTime < 0.14 {"),
        ]
        let shortHost = NSHostingController(
            rootView: OrbitMacInlineDiffPreview(
                lines: shortLines,
                codeFontSize: 12,
                onOpenDiffReview: {}
            )
            .environment(\.orbitPalette, .light)
        )
        let shortSize = shortHost.sizeThatFits(in: CGSize(width: 620, height: 600))
        XCTAssertGreaterThan(
            shortSize.height,
            70,
            "Short +1 -1 inline diff preview must measure its full diff lines + footer (never collapse to ~26pt footer-only strip)"
        )
        XCTAssertLessThan(shortSize.height, 140)

        let tallLines: [FfiDiffLine] = (0..<30).map { (idx: Int) -> FfiDiffLine in
            let kind: FfiDiffLineKind = (idx % 2 == 0) ? .added : .context
            let lineNum = UInt32(idx + 1)
            return FfiDiffLine(kind: kind, oldLine: nil, newLine: lineNum, content: "let line\(idx) = \(idx)")
        }
        let tallHost = NSHostingController(
            rootView: OrbitMacInlineDiffPreview(
                lines: tallLines,
                codeFontSize: 12,
                onOpenDiffReview: {}
            )
            .environment(\.orbitPalette, .light)
        )
        let tallSize = tallHost.sizeThatFits(in: CGSize(width: 620, height: 600))
        XCTAssertGreaterThan(tallSize.height, 220)
        XCTAssertLessThan(tallSize.height, 280, "Tall inline diff preview must clamp scroll box at 220pt + footer")
    }

    @MainActor
    func testPaginationPrewarmerPopulatesProseCodeAndTextKitCachesWithExactKeyParity() async {
        XCTAssertEqual(OrbitStagePaginationPrewarmer.defaultPageSize, 10)
        XCTAssertEqual(OrbitMacStageConversationView.scrollingOverscanAbove, 10)
        XCTAssertEqual(OrbitMacStageConversationView.scrollingOverscanBelow, 10)

        OrbitInlineLinkTextView.clearSharedMeasuredSizeCache()

        let uniqueNonce = UUID().uuidString
        let proseSpan = FfiInlineSpan(
            text: "Prewarmed historical paragraph for zero-hitch pagination \(uniqueNonce).",
            bold: false,
            italic: false,
            strikethrough: false,
            inlineCode: false,
            linkUrl: nil,
            mathMl: nil,
            mathUnicode: nil
        )
        let proseBlock = FfiRichBlock.paragraph(spans: [proseSpan])
        let codeToken = FfiHighlightedToken(
            text: "let x = 42",
            fgHex: "#E5C07B",
            bold: false,
            italic: false,
            lightFgHex: "#986801"
        )
        let codeLine = FfiHighlightedLine(lineNumber: 1, tokens: [codeToken])
        let codeHash = "prewarm_hash_swift_\(uniqueNonce)"
        let codeBlock = FfiRichBlock.codeBlock(
            language: "swift",
            rawCode: "let x = 42",
            lines: [codeLine],
            diagramKind: nil,
            contentHash: codeHash
        )
        let msgItem = FfiTimelineItem.assistantMessage(
            seq: 101,
            itemId: "m_prewarm_101",
            text: "Prewarmed historical paragraph for zero-hitch pagination \(uniqueNonce).\n```swift\nlet x = 42\n```",
            streaming: false,
            blocks: [proseBlock, codeBlock],
            timestampMs: 1_700_000_101
        )
        let zeroCounts = FfiTurnWorkCounts(
            editedFileCount: 0,
            createdFileCount: 0,
            commandCount: 0,
            readFileCount: 0,
            searchCount: 0,
            subagentCount: 0,
            mcpServerCount: 0,
            otherToolCount: 0,
            thoughtCount: 0,
            narrationCount: 0,
            actionSteps: 0,
            totalSteps: 0,
            failedCount: 0,
            deniedCount: 0,
            unrecoveredFailureCount: 0,
            additions: 0,
            deletions: 0
        )
        let turn = FfiStageTurn(
            key: "turn-prewarm-101",
            turnIndex: 0,
            anchorSeq: 101,
            userPrompt: nil,
            agentMessage: nil,
            isCompactionCommand: false,
            foldedSteps: [],
            workCounts: zeroCounts,
            workSummaryLabel: "",
            workSummaryLiveLabel: "",
            workSummaryLiveDetail: nil,
            workSummaryIncludesFailure: false,
            thoughtDurationMs: nil,
            workDurationMs: nil,
            turnDurationMs: nil,
            terminalReply: msgItem,
            lastAssistantReply: msgItem,
            notices: [],
            compactions: [],
            liveSegments: [.assistantMessage(key: "seg-101", item: msgItem)],
            turnDiffs: [],
            hasError: false,
            hasUnrecoveredError: false,
            hasActiveItem: false,
            startedAtMs: 1_700_000_100,
            completedAtMs: 1_700_000_101,
            latestActivityMs: 1_700_000_101,
            latestVisibleProgressMs: 1_700_000_101,
            foldHint: nil,
            displaySegments: [.assistantMessage(key: "seg-101", item: msgItem)],
            hasVisibleBody: true,
            forkUpToSeq: 101,
            footerReplyText: nil,
            effectiveWorkDurationMs: nil,
            trailingActivityStartedAtMs: nil
        )

        let palette: OrbitPalette = .light
        let density = OrbitMacWindowPreferences().density
        let proseWidth: CGFloat = 724
        await OrbitStagePaginationPrewarmer.prewarm(
            turns: [turn],
            palette: palette,
            density: density,
            compact: false,
            proseWidth: proseWidth,
            subagentEntries: []
        )

        let baseFontSize = density.scaledReadingFontSize.rounded()
        let codeFontSize = density.scaledCodeFontSize.rounded()
        let proseInkColor = NSColor(OrbitMacStageMarkdownView.proseInk(palette, isBubble: false, isMutedTrace: false))
        var inkHasher = Hasher()
        inkHasher.combine(false)
        inkHasher.combine(false)
        inkHasher.combine(false)
        inkHasher.combine(proseInkColor.hashValue)
        let inkTag = inkHasher.finalize()

        XCTAssertTrue(
            OrbitStageMarkdownCache.hasCachedProseRun(
                blocks: [proseBlock],
                baseSize: baseFontSize,
                codeSize: codeFontSize,
                bodyLineSpacing: OrbitMacStageMarkdownView.bodyLineSpacing(compact: false),
                inkTag: inkTag,
                isDark: false,
                highlightQuery: "",
                subagentKeyTag: 0
            ),
            "Prewarmer must populate proseRunCache with exact renderer key parity"
        )
        XCTAssertTrue(
            OrbitStageMarkdownCache.hasCachedCodeNSAttributedString(
                contentHash: codeHash,
                rawCode: "let x = 42",
                lines: [codeLine],
                lineCount: 1,
                codeFontSize: codeFontSize,
                lineSpacing: 5.0,
                isDark: false,
                highlightQuery: ""
            ),
            "Prewarmer must populate codeNSAttributedCache with exact renderer key parity"
        )

        let proseAttr = OrbitStageProseDocumentBuilder.buildAttributedString(
            blocks: [proseBlock],
            baseFontSize: baseFontSize,
            codeFontSize: codeFontSize,
            bodyLineSpacing: OrbitMacStageMarkdownView.bodyLineSpacing(compact: false),
            compact: false,
            isBubble: false,
            isMutedTrace: false,
            palette: palette,
            highlightQuery: "",
            subagentMatcher: nil,
            subagentKeyTag: 0
        )
        let proseSig = OrbitMacRichProseBlockView.proseSignature(
            length: proseAttr.length,
            blocks: [proseBlock],
            baseFontSize: baseFontSize,
            codeFontSize: codeFontSize,
            bodyLineSpacing: OrbitMacStageMarkdownView.bodyLineSpacing(compact: false),
            compact: false,
            isBubble: false,
            isMutedTrace: false,
            isDark: false,
            highlightQuery: "",
            subagentKeyTag: 0
        )
        XCTAssertTrue(
            OrbitInlineLinkTextView.hasCachedMeasuredSize(
                signature: proseSig,
                length: proseAttr.length,
                forWidth: proseWidth
            ),
            "Prewarmer must populate sharedMeasuredSizeCache for prose runs before prepend commit"
        )
    }

    @MainActor
    func testProseListAndBlockQuoteShareExactLineMetricsAndInterItemSeparation() {
        func span(_ text: String) -> FfiInlineSpan {
            FfiInlineSpan(
                text: text,
                bold: false,
                italic: false,
                strikethrough: false,
                inlineCode: false,
                linkUrl: nil,
                mathMl: nil,
                mathUnicode: nil
            )
        }
        let blocks: [FfiRichBlock] = [
            .paragraph(spans: [span("PARA_TOKEN")]),
            .listItem(ordered: false, index: 1, checked: nil, depth: 0, spans: [span("BULLET_ZERO")]),
            .listItem(ordered: false, index: 2, checked: nil, depth: 0, spans: [span("BULLET_SECOND")]),
            .listItem(ordered: false, index: 1, checked: nil, depth: 1, spans: [span("BULLET_NESTED")]),
            .listItem(ordered: true, index: 1, checked: nil, depth: 0, spans: [span("ORDERED_ITEM")]),
            .listItem(ordered: false, index: 1, checked: true, depth: 0, spans: [span("CHECK_ITEM")]),
            .blockQuote(spans: [span("QUOTE_TOKEN")]),
        ]
        for compact in [false, true] {
            let lineSpacing = OrbitMacStageMarkdownView.bodyLineSpacing(compact: compact)
            for size: CGFloat in [13, 15, 18, 22] {
                let doc = OrbitStageProseDocumentBuilder.buildAttributedString(
                    blocks: blocks,
                    baseFontSize: size,
                    codeFontSize: max(12, size - 2),
                    bodyLineSpacing: lineSpacing,
                    compact: compact,
                    isBubble: false,
                    isMutedTrace: false,
                    palette: .light,
                    highlightQuery: "",
                    subagentMatcher: nil,
                    subagentKeyTag: 0
                )
                let ns = doc.string as NSString
                func metrics(for token: String) -> (NSParagraphStyle, CGFloat) {
                    let range = ns.range(of: token)
                    XCTAssertNotEqual(range.location, NSNotFound, "Missing token \(token)")
                    let style = doc.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle
                    let baseline = (doc.attribute(.baselineOffset, at: range.location, effectiveRange: nil) as? CGFloat) ?? 0
                    XCTAssertNotNil(style)
                    return (style!, baseline)
                }
                let (paraStyle, paraBaseline) = metrics(for: "PARA_TOKEN")
                for token in ["BULLET_ZERO", "BULLET_SECOND", "BULLET_NESTED", "ORDERED_ITEM", "CHECK_ITEM", "QUOTE_TOKEN"] {
                    let (style, baseline) = metrics(for: token)
                    XCTAssertEqual(
                        style.minimumLineHeight,
                        paraStyle.minimumLineHeight,
                        accuracy: 0.01,
                        "\(token) must share paragraph minimumLineHeight (compact=\(compact), size=\(size))"
                    )
                    XCTAssertEqual(
                        baseline,
                        paraBaseline,
                        accuracy: 0.01,
                        "\(token) must share paragraph baselineOffset (compact=\(compact), size=\(size))"
                    )
                    XCTAssertEqual(style.lineSpacing, 0)
                }
                let (secondStyle, _) = metrics(for: "BULLET_SECOND")
                let (nestedStyle, _) = metrics(for: "BULLET_NESTED")
                XCTAssertGreaterThan(
                    secondStyle.paragraphSpacingBefore,
                    0,
                    "Top-level list item spacing must remain strictly taller than intra-item line height (compact=\(compact), size=\(size))"
                )
                XCTAssertGreaterThan(
                    nestedStyle.paragraphSpacingBefore,
                    0,
                    "Nested list item spacing must remain strictly taller than intra-item line height (compact=\(compact), size=\(size))"
                )
            }
        }
        // Legacy/CoreText builder keeps prose, list items, blockquotes, and prompts aligned too.
        let reply = FfiTimelineItem.assistantMessage(
            seq: 1,
            itemId: "msg_spacing",
            text: "",
            streaming: false,
            blocks: [
                .paragraph(spans: [span("P")]),
                .listItem(ordered: false, index: 1, checked: nil, depth: 0, spans: [span("L")]),
                .blockQuote(spans: [span("Q")]),
            ],
            timestampMs: 1_700_000_001
        )
        let dummyTurn = FfiStageTurn(
            key: "t",
            turnIndex: 0,
            anchorSeq: 1,
            userPrompt: nil,
            agentMessage: nil,
            isCompactionCommand: false,
            foldedSteps: [],
            workCounts: FfiTurnWorkCounts(
                editedFileCount: 0,
                createdFileCount: 0,
                commandCount: 0,
                readFileCount: 0,
                searchCount: 0,
                subagentCount: 0,
                mcpServerCount: 0,
                otherToolCount: 0,
                thoughtCount: 0,
                narrationCount: 0,
                actionSteps: 0,
                totalSteps: 0,
                failedCount: 0,
                deniedCount: 0,
                unrecoveredFailureCount: 0,
                additions: 0,
                deletions: 0
            ),
            workSummaryLabel: "",
            workSummaryLiveLabel: "",
            workSummaryLiveDetail: nil,
            workSummaryIncludesFailure: false,
            thoughtDurationMs: nil,
            workDurationMs: nil,
            turnDurationMs: nil,
            terminalReply: reply,
            lastAssistantReply: nil,
            notices: [],
            compactions: [],
            liveSegments: [],
            turnDiffs: [],
            hasError: false,
            hasUnrecoveredError: false,
            hasActiveItem: false,
            startedAtMs: 1_700_000_001,
            completedAtMs: 1_700_000_002,
            latestActivityMs: 1_700_000_002,
            latestVisibleProgressMs: 1_700_000_002
        )
        let entries = OrbitStageRichTextBuilder.buildEntries(turns: [dummyTurn], isDark: false, density: .macOSPointerDefault)
        XCTAssertEqual(entries.count, 3)
        let expected = OrbitMacStageMarkdownView.bodyLineSpacing(compact: false)
        for entry in entries {
            let pStyle = entry.attributedText.attribute(.paragraphStyle, at: entry.attributedText.length - 1, effectiveRange: nil) as? NSParagraphStyle
            XCTAssertEqual(pStyle?.lineSpacing ?? -1, expected, accuracy: 0.01)
        }
    }

    @MainActor
    func testNestedDisclosureScrollGesturePreservesTrackpadInertiaAndPreventsScrollResetOnRerender() {
        // 1. Standard macOS trackpad flick where `.mayBegin` and `.began` carry delta == 0:
        //    must defer `.began`, replay it onto `super` on the first movable `.changed`,
        //    ALWAYS deliver `.ended` and `momentumPhase.ended` to `super` (preserving 120Hz inertia
        //    and `didEndLiveScrollNotification`), and lock diagonal wobble to the owned axis.
        var state = OrbitNestedScrollGestureState()
        XCTAssertEqual(
            state.handle(
                phase: .mayBegin, momentumPhase: [], deltaX: 0, deltaY: 0,
                allowsVertical: true, allowsHorizontal: true,
                canScrollVertical: false, canScrollHorizontal: false,
                hasAnyScrollableOverflow: true
            ),
            .deferPendingBegan
        )
        XCTAssertEqual(
            state.handle(
                phase: .began, momentumPhase: [], deltaX: 0, deltaY: 0,
                allowsVertical: true, allowsHorizontal: true,
                canScrollVertical: false, canScrollHorizontal: false,
                hasAnyScrollableOverflow: true
            ),
            .deferPendingBegan
        )
        XCTAssertEqual(
            state.handle(
                phase: .changed, momentumPhase: [], deltaX: 0, deltaY: -12,
                allowsVertical: true, allowsHorizontal: true,
                canScrollVertical: true, canScrollHorizontal: true,
                hasAnyScrollableOverflow: true
            ),
            .passToSuper(replayPendingBegan: true),
            "First movable delta after zero-delta .began must claim gesture and replay deferred .began"
        )
        XCTAssertEqual(state.ownedAxis, .vertical)
        XCTAssertEqual(
            state.handle(
                phase: .ended, momentumPhase: [], deltaX: 0, deltaY: 0,
                allowsVertical: true, allowsHorizontal: true,
                canScrollVertical: false, canScrollHorizontal: false,
                hasAnyScrollableOverflow: true
            ),
            .passToSuper(replayPendingBegan: false),
            "Finger-lift .ended (delta == 0) MUST reach super so AppKit hands off to native momentum"
        )
        XCTAssertEqual(state.ownedAxis, .vertical)
        XCTAssertEqual(
            state.handle(
                phase: [], momentumPhase: .began, deltaX: 0, deltaY: -14,
                allowsVertical: true, allowsHorizontal: true,
                canScrollVertical: true, canScrollHorizontal: true,
                hasAnyScrollableOverflow: true
            ),
            .passToSuper(replayPendingBegan: false)
        )
        // Diagonal horizontal wobble during vertical momentum stays locked inside inner box.
        XCTAssertEqual(
            state.handle(
                phase: [], momentumPhase: .changed, deltaX: 6, deltaY: -3,
                allowsVertical: true, allowsHorizontal: true,
                canScrollVertical: true, canScrollHorizontal: false,
                hasAnyScrollableOverflow: true
            ),
            .passToSuper(replayPendingBegan: false)
        )
        // Hitting bottom edge mid-momentum absorbs silently without spilling to outer Stage.
        XCTAssertEqual(
            state.handle(
                phase: [], momentumPhase: .changed, deltaX: 0, deltaY: -4,
                allowsVertical: true, allowsHorizontal: true,
                canScrollVertical: false, canScrollHorizontal: false,
                hasAnyScrollableOverflow: true
            ),
            .consumeSilently
        )
        // Terminal momentum.ended MUST still reach super to emit didEndLiveScrollNotification.
        XCTAssertEqual(
            state.handle(
                phase: [], momentumPhase: .ended, deltaX: 0, deltaY: 0,
                allowsVertical: true, allowsHorizontal: true,
                canScrollVertical: false, canScrollHorizontal: false,
                hasAnyScrollableOverflow: true
            ),
            .passToSuper(replayPendingBegan: false)
        )
        XCTAssertNil(state.ownedAxis)

        // 2. Fresh gesture starting already at top edge pushing upward must replay deferred .began
        //    and forward cleanly to outer conversation Stage.
        var edgeState = OrbitNestedScrollGestureState()
        XCTAssertEqual(
            edgeState.handle(
                phase: .began, momentumPhase: [], deltaX: 0, deltaY: 0,
                allowsVertical: true, allowsHorizontal: false,
                canScrollVertical: false, canScrollHorizontal: false,
                hasAnyScrollableOverflow: true
            ),
            .deferPendingBegan
        )
        XCTAssertEqual(
            edgeState.handle(
                phase: .changed, momentumPhase: [], deltaX: 0, deltaY: 10,
                allowsVertical: true, allowsHorizontal: false,
                canScrollVertical: false, canScrollHorizontal: false,
                hasAnyScrollableOverflow: true
            ),
            .forwardToOuter(replayPendingBegan: true)
        )
        XCTAssertEqual(
            edgeState.handle(
                phase: [], momentumPhase: .changed, deltaX: 0, deltaY: 6,
                allowsVertical: true, allowsHorizontal: false,
                canScrollVertical: false, canScrollHorizontal: false,
                hasAnyScrollableOverflow: true
            ),
            .forwardToOuter(replayPendingBegan: false)
        )

        // 3. OrbitMacInlineDiffPreview preserves Equatable identity & retains inner scroll offset
        //    across repeated parent re-evaluations (e.g. live streaming ticks or header hover).
        let diffLines: [FfiDiffLine] = (0..<45).map { idx in
            let kind: FfiDiffLineKind = idx % 3 == 0 ? .added : .context
            return FfiDiffLine(
                kind: kind,
                oldLine: nil,
                newLine: UInt32(idx + 1),
                content: "let diffLineNumber\(idx) = \"edited content for scroll stability verification\""
            )
        }
        let previewA = OrbitMacInlineDiffPreview(lines: diffLines, codeFontSize: 12, highlightQuery: "", onOpenDiffReview: {})
        let previewB = OrbitMacInlineDiffPreview(lines: diffLines, codeFontSize: 12, highlightQuery: "", onOpenDiffReview: {})
        XCTAssertEqual(previewA, previewB, "Identical diff previews must short-circuit via Equatable")

        let fileEditItem = FfiTimelineItem.toolCall(
            seq: 42,
            callId: "call_edit_1",
            status: .completed,
            summaryTitle: "Edited Foo.swift",
            previewBody: nil,
            detail: .fileEdit(path: "/tmp/Foo.swift", unifiedDiff: nil),
            stepDescriptor: nil,
            diffFiles: [],
            timestampMs: 1_700_000_000_000
        )
        XCTAssertFalse(
            OrbitMacStepTimelineRail.itemNeedsLiveSubagents(fileEditItem),
            "Non-subagent fileEdit steps must not subscribe to volatile liveSubagents updates"
        )
        XCTAssertFalse(
            OrbitMacStepTimelineRail.itemNeedsSubagentEntries(fileEditItem),
            "Non-subagent fileEdit steps must not subscribe to volatile subagentEntries updates"
        )

        let hostWin = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 340),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let hostView = NSHostingView(
            rootView: OrbitMacInlineDiffPreview(
                lines: diffLines,
                codeFontSize: 12,
                highlightQuery: "",
                onOpenDiffReview: {}
            )
            .frame(width: 480)
            .environment(\.orbitPalette, OrbitPalette.raycastObsidian)
        )
        hostWin.contentView = hostView
        hostWin.layoutIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.08))

        func findNestedScrollView(in view: NSView) -> OrbitNestedDisclosureNSScrollView? {
            if let sv = view as? OrbitNestedDisclosureNSScrollView { return sv }
            for sub in view.subviews {
                if let found = findNestedScrollView(in: sub) { return found }
            }
            return nil
        }

        guard let nestedSV = findNestedScrollView(in: hostView) else {
            XCTFail("Expected OrbitNestedDisclosureNSScrollView inside OrbitMacInlineDiffPreview")
            return
        }
        XCTAssertEqual(nestedSV.verticalLineScroll, OrbitMacScrollPhysicsDecision.targetLineScroll, accuracy: 0.5)
        nestedSV.contentView.scroll(to: NSPoint(x: 0, y: 240))
        nestedSV.reflectScrolledClipView(nestedSV.contentView)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertEqual(nestedSV.contentView.bounds.origin.y, 240, accuracy: 1.0)

        // Simulate repeated parent SwiftUI updates during live conversation streaming.
        for _ in 0..<5 {
            hostView.rootView = OrbitMacInlineDiffPreview(
                lines: diffLines,
                codeFontSize: 12,
                highlightQuery: "",
                onOpenDiffReview: {}
            )
            .frame(width: 480)
            .environment(\.orbitPalette, OrbitPalette.raycastObsidian)
            hostWin.layoutIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        }
        XCTAssertEqual(
            nestedSV.contentView.bounds.origin.y,
            240,
            accuracy: 1.0,
            "Repeated parent re-evaluations must NEVER reset nested disclosure scroll offset back to top"
        )
    }

    @MainActor
    func testStagePerformanceSharedSecondClockFooterPredicateAndCachedSubagentIdentities() {
        // 1. Shared 1Hz clock ref-counts subscribers cleanly down to zero.
        let baseline = OrbitStageSecondClock.shared.activeSubscriberCountForTest
        OrbitStageSecondClock.shared.retainSubscriber()
        OrbitStageSecondClock.shared.retainSubscriber()
        XCTAssertEqual(OrbitStageSecondClock.shared.activeSubscriberCountForTest, baseline + 2)
        OrbitStageSecondClock.shared.releaseSubscriber()
        OrbitStageSecondClock.shared.releaseSubscriber()
        XCTAssertEqual(OrbitStageSecondClock.shared.activeSubscriberCountForTest, baseline)

        // 2. Zero-allocation `turnHasFooter` matches `resolveTurnFooter != nil` across all turn phases.
        let zeroCounts = FfiTurnWorkCounts(
            editedFileCount: 0,
            createdFileCount: 0,
            commandCount: 0,
            readFileCount: 0,
            searchCount: 0,
            subagentCount: 0,
            mcpServerCount: 0,
            otherToolCount: 0,
            thoughtCount: 0,
            narrationCount: 0,
            actionSteps: 0,
            totalSteps: 0,
            failedCount: 0,
            deniedCount: 0,
            unrecoveredFailureCount: 0,
            additions: 0,
            deletions: 0
        )
        let replyItem = FfiTimelineItem.assistantMessage(
            seq: 12,
            itemId: "msg_perf_1",
            text: "All checks passed.",
            streaming: false,
            blocks: [],
            timestampMs: 1_700_000_005_000
        )
        let settledReplyTurn = FfiStageTurn(
            key: "turn_perf_1",
            turnIndex: 1,
            anchorSeq: 10,
            userPrompt: nil,
            agentMessage: nil,
            isCompactionCommand: false,
            foldedSteps: [],
            workCounts: zeroCounts,
            workSummaryLabel: "",
            workSummaryLiveLabel: "",
            workSummaryLiveDetail: nil,
            workSummaryIncludesFailure: false,
            thoughtDurationMs: nil,
            workDurationMs: nil,
            turnDurationMs: 5_000,
            terminalReply: replyItem,
            lastAssistantReply: replyItem,
            notices: [],
            compactions: [],
            liveSegments: [.assistantMessage(key: "seg_perf_1", item: replyItem)],
            turnDiffs: [],
            hasError: false,
            hasUnrecoveredError: false,
            hasActiveItem: false,
            startedAtMs: 1_700_000_000_000,
            completedAtMs: 1_700_000_005_000,
            latestActivityMs: 1_700_000_005_000,
            latestVisibleProgressMs: 1_700_000_005_000
        )
        let phases: [OrbitStageTurnLifecyclePhase] = [.foregroundRunning, .awaitingAsyncWork, .settled]
        for active in [false, true] {
            for phase in phases {
                for canFork in [false, true] {
                    let fast = OrbitMacStageLogic.turnHasFooter(
                        turn: settledReplyTurn,
                        isTurnActive: active,
                        isLastTurn: false,
                        canFork: canFork,
                        lifecyclePhase: phase
                    )
                    let full = OrbitMacStageLogic.resolveTurnFooter(
                        turn: settledReplyTurn,
                        isTurnActive: active,
                        isLastTurn: false,
                        canFork: canFork,
                        lifecyclePhase: phase
                    ) != nil
                    XCTAssertEqual(
                        fast,
                        full,
                        "turnHasFooter must stay 100% parity-aligned with resolveTurnFooter != nil (active=\(active), phase=\(phase), canFork=\(canFork))"
                    )
                }
            }
        }

        // 3. OrbitStageStore caches stripped subagent identities on insights assignment.
        let store = OrbitStageStore(scope: OrbitSessionScopeKey(hostId: "h1", agentId: "ag_perf"))
        XCTAssertTrue(store.cachedStableSubagentIdentities.isEmpty)
        let subEntry = FfiSessionSubagentEntry(
            id: "sub_1",
            role: "Code Researcher",
            promptPreview: "volatile prompt text",
            status: .running,
            childAgentId: "child_1",
            providerSubagentId: nil,
            lastSeq: 99,
            hostId: "h1",
            hostName: "local",
            parentAgentId: "ag_perf",
            parentHostId: "h1",
            depth: 1,
            lineage: [],
            avatarSlug: "fox",
            provider: nil,
            model: "sonnet",
            updatedAtMs: 1_700_000_123_000
        )
        store.applyFullStage(
            FfiAgentStage(
                revision: 1,
                hostId: "h1",
                agent: nil,
                turns: [settledReplyTurn],
                pendingPermissions: [],
                pendingQuestions: [],
                sessionTurnDiffs: [],
                insights: FfiSessionInsights(
                    touchedFiles: [],
                    backgroundTasks: [],
                    subagents: [subEntry],
                    detectedLocalUrls: []
                ),
                latestSeq: 12
            )
        )
        XCTAssertEqual(store.cachedStableSubagentIdentities.count, 1)
        XCTAssertEqual(store.cachedStableSubagentIdentities.first?.id, "sub_1")
        XCTAssertEqual(store.cachedStableSubagentIdentities.first?.avatarSlug, "fox")
        XCTAssertEqual(store.cachedStableSubagentIdentities.first?.status, .completed)
        XCTAssertEqual(store.cachedStableSubagentIdentities.first?.lastSeq, 0)
        XCTAssertEqual(store.cachedStableSubagentIdentities.first?.promptPreview, "")
        XCTAssertNil(store.cachedStableSubagentIdentities.first?.updatedAtMs)
    }

    @MainActor
    func testTier2PerformanceFastRichBlockEqualsInlineEmbedIndexSidePanelEvictionAndLinkChunkedFetch() async {
        // 1. FfiRichBlock.fastEquals short-circuits on matching contentHash and catches hash/length/lang mismatches.
        let lineA = FfiHighlightedLine(
            lineNumber: 1,
            tokens: [FfiHighlightedToken(text: "let a = 1", fgHex: "#ffffff", bold: false, italic: false, lightFgHex: "#111111")]
        )
        let lineB = FfiHighlightedLine(
            lineNumber: 1,
            tokens: [FfiHighlightedToken(text: "let b = 2", fgHex: "#ff0000", bold: true, italic: false, lightFgHex: "#aa0000")]
        )
        let codeA = FfiRichBlock.codeBlock(
            language: "swift",
            rawCode: "let a = 1",
            lines: [lineA],
            diagramKind: nil,
            contentHash: "hash_001"
        )
        let codeASameHash = FfiRichBlock.codeBlock(
            language: "swift",
            rawCode: "let a = 1",
            lines: [lineA],
            diagramKind: nil,
            contentHash: "hash_001"
        )
        let codeDiffHash = FfiRichBlock.codeBlock(
            language: "swift",
            rawCode: "let a = 1",
            lines: [lineA],
            diagramKind: nil,
            contentHash: "hash_002"
        )
        let codeEmptyHashDiffLines = FfiRichBlock.codeBlock(
            language: "swift",
            rawCode: "let a = 1",
            lines: [lineB],
            diagramKind: nil,
            contentHash: ""
        )
        XCTAssertTrue(FfiRichBlock.fastEquals(codeA, codeASameHash))
        XCTAssertFalse(FfiRichBlock.fastEquals(codeA, codeDiffHash))
        XCTAssertFalse(FfiRichBlock.fastEquals(codeA, codeEmptyHashDiffLines))
        XCTAssertTrue(FfiRichBlock.fastArrayEquals([codeA], [codeASameHash]))
        XCTAssertFalse(FfiRichBlock.fastArrayEquals([codeA], [codeDiffHash]))

        // 2. OrbitStageStore caches `inlineAgentEmbedTurnKeys` incrementally and prunes removed turns.
        let zeroCounts = FfiTurnWorkCounts(
            editedFileCount: 0,
            createdFileCount: 0,
            commandCount: 0,
            readFileCount: 0,
            searchCount: 0,
            subagentCount: 0,
            mcpServerCount: 0,
            otherToolCount: 0,
            thoughtCount: 0,
            narrationCount: 0,
            actionSteps: 0,
            totalSteps: 0,
            failedCount: 0,
            deniedCount: 0,
            unrecoveredFailureCount: 0,
            additions: 0,
            deletions: 0
        )
        let embedReply = FfiTimelineItem.assistantMessage(
            seq: 20,
            itemId: "msg_embed_1",
            text: "See <agent-embed id=\"child_1\" /> for details.",
            streaming: false,
            blocks: [],
            timestampMs: 1_700_000_020_000
        )
        let plainReply = FfiTimelineItem.assistantMessage(
            seq: 21,
            itemId: "msg_plain_1",
            text: "Plain reply without embed.",
            streaming: false,
            blocks: [],
            timestampMs: 1_700_000_021_000
        )
        let makeTurn = { (key: String, idx: UInt32, item: FfiTimelineItem) -> FfiStageTurn in
            FfiStageTurn(
                key: key,
                turnIndex: idx,
                anchorSeq: 20 + UInt64(idx),
                userPrompt: nil,
                agentMessage: nil,
                isCompactionCommand: false,
                foldedSteps: [],
                workCounts: zeroCounts,
                workSummaryLabel: "",
                workSummaryLiveLabel: "",
                workSummaryLiveDetail: nil,
                workSummaryIncludesFailure: false,
                thoughtDurationMs: nil,
                workDurationMs: nil,
                turnDurationMs: nil,
                terminalReply: item,
                lastAssistantReply: item,
                notices: [],
                compactions: [],
                liveSegments: [.assistantMessage(key: "seg_\(key)", item: item)],
                turnDiffs: [],
                hasError: false,
                hasUnrecoveredError: false,
                hasActiveItem: false,
                startedAtMs: nil,
                completedAtMs: nil,
                latestActivityMs: nil,
                latestVisibleProgressMs: nil
            )
        }
        let stageStore = OrbitStageStore(scope: OrbitSessionScopeKey(hostId: "h1", agentId: "ag_embed"))
        stageStore.applyFullStage(
            FfiAgentStage(
                revision: 1,
                hostId: "h1",
                agent: nil,
                turns: [makeTurn("t_embed", 0, embedReply), makeTurn("t_plain", 1, plainReply)],
                pendingPermissions: [],
                pendingQuestions: [],
                sessionTurnDiffs: [],
                insights: FfiSessionInsights(touchedFiles: [], backgroundTasks: [], subagents: [], detectedLocalUrls: []),
                latestSeq: 21
            )
        )
        XCTAssertTrue(stageStore.turnHasInlineAgentEmbed(for: "t_embed"))
        XCTAssertFalse(stageStore.turnHasInlineAgentEmbed(for: "t_plain"))
        XCTAssertEqual(stageStore.inlineAgentEmbedTurnKeys, ["t_embed"])

        // 3. OrbitSidePanelScopeStore fires `onScopesEvicted` when LRU exceeds `maxScopes`.
        var nowMs: Int64 = 1_000
        let sidePanelStore = OrbitSidePanelScopeStore(defaults: nil, clockMs: {
            nowMs += 10
            return nowMs
        })
        var evictedScopes: [OrbitSessionScopeKey] = []
        sidePanelStore.onScopesEvicted = { evicted in
            evictedScopes.append(contentsOf: evicted)
        }
        for i in 0..<(OrbitSidePanelScopeModel.maxScopes + 2) {
            let scope = OrbitSessionScopeKey(hostId: "h1", agentId: "ag_\(i)")
            sidePanelStore.openTab(
                OrbitSidePanelTab(id: "browser_\(i)", kind: .browser, title: "Preview", targetId: "browser_\(i)"),
                in: scope
            )
        }
        XCTAssertEqual(evictedScopes.count, 2)
        XCTAssertEqual(Set(evictedScopes), Set([
            OrbitSessionScopeKey(hostId: "h1", agentId: "ag_0"),
            OrbitSessionScopeKey(hostId: "h1", agentId: "ag_1"),
        ]))

        // 4. OrbitMacBrowserSurfaceRegistry.purgeInactiveWebViews reclaims unwindowed WKWebViews
        //    while preserving persisted URL state so revisiting the tab cleanly reloads.
        let browserKey = "h_test::ag_purge::browser::tab_1"
        let persisted = OrbitMacBrowserSurfaceRegistry.PersistedBrowserState(
            urlInput: "https://example.com/docs",
            loadedURLString: "https://example.com/docs",
            viewportPresetRaw: "desktop",
            modeRaw: "web"
        )
        _ = OrbitMacBrowserSurfaceRegistry.shared.webView(for: browserKey)
        OrbitMacBrowserSurfaceRegistry.shared.saveState(persisted, for: browserKey)
        XCTAssertNotNil(OrbitMacBrowserSurfaceRegistry.shared.existingWebView(for: browserKey))
        OrbitMacBrowserSurfaceRegistry.shared.purgeInactiveWebViews()
        XCTAssertNil(OrbitMacBrowserSurfaceRegistry.shared.existingWebView(for: browserKey))
        XCTAssertEqual(OrbitMacBrowserSurfaceRegistry.shared.state(for: browserKey), persisted)
        OrbitMacBrowserSurfaceRegistry.shared.evict(surfaceKey: browserKey)

        // 5. OrbitOverviewLinkMetadataService chunked URLSession client parses HTML with early </head> cutoff.
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbit-link-chunk-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pageURL = "https://chunked.example.test/page"
        let trailingBody = String(repeating: "x", count: 120_000)
        let html = "<!doctype html><html><head><title>Chunked Orbit Page</title></head><body>\(trailingBody)</body></html>"
        OrbitMockLinkURLProtocol.setResponses([
            pageURL: (200, "text/html; charset=utf-8", Data(html.utf8)),
        ])
        defer { OrbitMockLinkURLProtocol.clear() }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OrbitMockLinkURLProtocol.self]
        let linkService = OrbitOverviewLinkMetadataService(cacheDirectory: tempDir, sessionConfiguration: config)
        await linkService.resolveNow(url: pageURL, isLocal: false)
        XCTAssertEqual(linkService.metadata(for: pageURL)?.title, "Chunked Orbit Page")
    }

    @MainActor
    func testRightInspectorUsesOpaqueViewControllerSplitItemWithoutGlassOverlayAndPreservesToolbarTracking() throws {
        let suite = "dev.orbit.macos.tests.inspector.glass.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = OrbitMacAppStore()
        let prefs = OrbitMacWindowPreferences(defaults: defaults)
        let controller = MainWorkspaceWindowController(
            store: store,
            preferences: prefs,
            isPrimaryWindow: false,
            windowAutosaveName: "",
            splitViewAutosaveName: "",
            sidebarMigrationDefaultsKey: "orbit.test.sidebar.\(UUID().uuidString)",
            onOpenCommandPalette: {},
            onOpenSettings: {}
        )
        defer { controller.close() }

        // 1. Right side panel uses `.default` viewController split behavior (never `.inspector`) so
        //    macOS 26/27 Tahoe never wraps code editors, subagent views, or tab headers in NSGlassEffectView.
        XCTAssertEqual(controller.inspectorSplitItem.behavior, .default)
        XCTAssertEqual(controller.inspectorSplitItem.holdingPriority, NSLayoutConstraint.Priority(260))
        XCTAssertTrue(controller.inspectorSplitItem.canCollapse)
        XCTAssertEqual(OrbitMacInspectorView.minSplitContainerWidth, 680)
        XCTAssertEqual(OrbitMacInspectorView.minSplitPaneWidth, 320)

        // 2. Expanding the inspector mounts `NSHostingView` directly inside the split pane wrapper with
        //    zero `NSGlassEffectView` overlay subviews.
        let scope = OrbitSessionScopeKey(hostId: "h1", agentId: "ag_insp_test")
        store.sidePanel.setActiveScope(hostId: scope.hostId, agentId: scope.agentId)
        store.sidePanel.openTab(
            OrbitSidePanelTab(id: "subagent:child_1", kind: .subagent, title: "Perf Audit: Long Subagent Title", targetId: "child_1"),
            in: scope
        )
        controller.applyInspectorCollapsed(false, animated: false)
        controller.window?.layoutIfNeeded()

        let panes = controller.splitViewController.splitView.arrangedSubviews
        XCTAssertGreaterThanOrEqual(panes.count, 3)
        func containsGlassEffectView(_ view: NSView) -> Bool {
            if NSStringFromClass(type(of: view)).contains("GlassEffect") {
                return true
            }
            return view.subviews.contains(where: containsGlassEffectView)
        }
        XCTAssertFalse(
            containsGlassEffectView(panes[2]),
            "Right side panel pane must never be wrapped in Tahoe NSGlassEffectView"
        )

        // 3. Toolbar `workbenchTrackingSeparator` is a genuine custom-ID `NSTrackingSeparatorToolbarItem`
        //    tracking divider 1 between Stage and Right Side Panel, keeping Overview & Actions pinned
        //    to the trailing edge of Stage even when the right side panel is collapsed.
        let toolbar = try XCTUnwrap(controller.window?.toolbar)
        let sepItem = try XCTUnwrap(
            toolbar.items.first(where: {
                $0.itemIdentifier == MainWorkspaceWindowController.ToolbarID.workbenchTrackingSeparator
            })
        )
        XCTAssertTrue(sepItem is NSTrackingSeparatorToolbarItem)

        // Verify actual toolbar item X positions in BOTH expanded and collapsed states:
        // - When open: Overview & Actions sit at the trailing edge of Stage (left of divider 1).
        // - When collapsed: Overview & Actions jump all the way to the right edge (> 900pt in a 1200pt window),
        //   NEVER collapsing left beside the title breadcrumb!
        controller.window?.setContentSize(NSSize(width: 1200, height: 760))
        controller.window?.layoutIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.08))
        controller.window?.layoutIfNeeded()
        func collectToolbarViewerFrames() -> [NSToolbarItem.Identifier: CGRect] {
            var viewerFramesById: [NSToolbarItem.Identifier: CGRect] = [:]
            func walk(_ view: NSView) {
                if NSStringFromClass(type(of: view)).contains("ToolbarItemViewer"),
                   let item = view.value(forKey: "item") as? NSToolbarItem {
                    let rect = view.convert(view.bounds, to: nil)
                    if rect.width > 12 {
                        viewerFramesById[item.itemIdentifier] = rect
                    }
                }
                for sub in view.subviews {
                    walk(sub)
                }
            }
            if let root = controller.window?.contentView?.superview {
                walk(root)
            }
            return viewerFramesById
        }
        let openFrames = collectToolbarViewerFrames()
        if let openOverview = openFrames[MainWorkspaceWindowController.ToolbarID.toggleOverview],
           let openActions = openFrames[MainWorkspaceWindowController.ToolbarID.conversationActions] {
            let inspectorMinX = panes[2].convert(panes[2].bounds, to: nil).minX
            XCTAssertLessThanOrEqual(
                openActions.maxX,
                inspectorMinX + 4,
                "When open, Conversation Actions must stay inside Stage before the right panel divider"
            )
            XCTAssertGreaterThan(openActions.minX, openOverview.maxX - 2)
        }

        controller.applyInspectorCollapsed(true, animated: false)
        controller.window?.layoutIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.08))
        controller.window?.layoutIfNeeded()
        let collapsedFrames = collectToolbarViewerFrames()
        if let collapsedOverview = collapsedFrames[MainWorkspaceWindowController.ToolbarID.toggleOverview],
           let collapsedActions = collapsedFrames[MainWorkspaceWindowController.ToolbarID.conversationActions] {
            XCTAssertGreaterThan(
                collapsedOverview.minX,
                900,
                "Overview toolbar button must stay right-aligned when Right Side Panel is collapsed (got x=\(collapsedOverview.minX))"
            )
            XCTAssertGreaterThan(
                collapsedActions.minX,
                collapsedOverview.maxX - 2,
                "Conversation Actions button must stay right of Overview button"
            )
        }
    }

    @MainActor
    func testLiquidGlassPromptBubbleCacheWindowingAndLazyFooterHeightParity() {
        // 1. Long-transcript sliding window activates strictly above `defaultTurnLimit = 24` (at 32
        //    turns) so normal loaded conversations finish progressive backfill with zero white-screen
        //    unmount churn on fast scroll, while deeply paginated transcripts bound off-screen Liquid Glass layers.
        XCTAssertEqual(OrbitMacStageConversationView.longTranscriptWindowThreshold, 32)
        XCTAssertGreaterThan(OrbitMacStageConversationView.longTranscriptWindowThreshold, 24)

        // 2. Plain prose NSAttributedString builder caches repeated evaluations in O(1) and invalidates
        //    on highlight/font/color changes or explicit cache purge.
        OrbitStageMarkdownCache.clearAll()
        let sampleText = "Keep Liquid Glass intact while caching plain prose attributed strings."
        let ink = NSColor(OrbitPalette.light.fgPrimary)
        let first = OrbitMacStageMarkdownView.buildPlainProseNSAttributedString(
            sampleText,
            fontSize: 14,
            lineSpacing: 5.5,
            inkColor: ink,
            highlightQuery: ""
        )
        let second = OrbitMacStageMarkdownView.buildPlainProseNSAttributedString(
            sampleText,
            fontSize: 14,
            lineSpacing: 5.5,
            inkColor: ink,
            highlightQuery: ""
        )
        XCTAssertTrue(first === second, "Repeated plain prose builds must reuse cached NSAttributedString instance")

        let highlighted = OrbitMacStageMarkdownView.buildPlainProseNSAttributedString(
            sampleText,
            fontSize: 14,
            lineSpacing: 5.5,
            inkColor: ink,
            highlightQuery: "Liquid Glass"
        )
        XCTAssertFalse(first === highlighted, "Highlight query change must produce distinct highlighted NSAttributedString")

        OrbitStageMarkdownCache.clearAll()
        let afterPurge = OrbitMacStageMarkdownView.buildPlainProseNSAttributedString(
            sampleText,
            fontSize: 14,
            lineSpacing: 5.5,
            inkColor: ink,
            highlightQuery: ""
        )
        XCTAssertFalse(first === afterPurge, "clearAll() must purge plainNSAttributedCache")

        // 3. Lazy-mounted OrbitMacTurnFooterView keeps exact fixed height (`0pt` layout shift)
        //    whether hidden (historical turn at rest) or visible (last turn / hovered).
        let hoverState = OrbitTurnHoverState()
        let footerModel = OrbitStageTurnFooterModel(
            replyText: "Done",
            forkUpToSeq: 42,
            showFork: true,
            completedAtMs: 1_700_000_000_000,
            isAwaitingAsyncWork: false
        )
        let router = OrbitMacStageActionRouter(onRequestFork: { _, _ in })
        let hiddenHost = NSHostingController(
            rootView: OrbitMacTurnFooterView(
                footer: footerModel,
                isLastTurn: false,
                hoverState: hoverState,
                canForkWorktree: true,
                router: router
            )
            .environment(\.orbitPalette, .light)
        )
        let visibleHost = NSHostingController(
            rootView: OrbitMacTurnFooterView(
                footer: footerModel,
                isLastTurn: true,
                hoverState: hoverState,
                canForkWorktree: true,
                router: router
            )
            .environment(\.orbitPalette, .light)
        )
        let hiddenSize = hiddenHost.sizeThatFits(in: CGSize(width: 400, height: 100))
        let visibleSize = visibleHost.sizeThatFits(in: CGSize(width: 400, height: 100))
        XCTAssertEqual(hiddenSize.height, OrbitStageFooterStyle.buttonSize, accuracy: 0.5)
        XCTAssertEqual(visibleSize.height, OrbitStageFooterStyle.buttonSize, accuracy: 0.5)
    }

    @MainActor
    func testCodeEditorGutterRulerClipsToBoundsAndNeverOccludesTextOrHeadersOnTahoe() throws {
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: 320))
        scrollView.clipsToBounds = true
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = NSColor(OrbitPalette.light.code)

        let textView = OrbitCodeEditorTextView()
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = true
        textView.autoresizingMask = [.width, .height]
        textView.backgroundColor = NSColor(OrbitPalette.light.code)
        textView.textColor = NSColor(OrbitPalette.light.fgPrimary)
        textView.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        textView.palette = .light
        textView.string = (1...24).map { "line \($0): let value = \($0) * 42" }.joined(separator: "\n")

        let gutter = OrbitCodeEditorGutterRulerView(scrollView: scrollView, textView: textView)
        gutter.palette = .light
        gutter.codeFont = .monospacedSystemFont(ofSize: 13, weight: .regular)
        gutter.lineStartOffsets = OrbitCodeEditorLogic.computeLineStartOffsets(in: textView.string as NSString)

        XCTAssertTrue(gutter.clipsToBounds, "OrbitCodeEditorGutterRulerView must clip to bounds on macOS 14+/26+ Tahoe")

        scrollView.documentView = textView
        scrollView.verticalRulerView = gutter
        scrollView.hasVerticalRuler = true
        scrollView.rulersVisible = true

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 320),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = scrollView
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))

        let rep = try XCTUnwrap(scrollView.bitmapImageRepForCachingDisplay(in: scrollView.bounds))
        scrollView.cacheDisplay(in: scrollView.bounds, to: rep)

        let scale = max(1, Int(round(CGFloat(rep.pixelsWide) / scrollView.bounds.width)))
        let textStartX = Int(gutter.ruleThickness + 10) * scale
        var darkTextPixels = 0
        for y in stride(from: 0, to: rep.pixelsHigh, by: 2) {
            for x in stride(from: textStartX, to: rep.pixelsWide - 20 * scale, by: 2) {
                if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                   c.redComponent < 0.45 && c.greenComponent < 0.45 && c.blueComponent < 0.45 {
                    darkTextPixels += 1
                }
            }
        }
        XCTAssertGreaterThan(
            darkTextPixels,
            200,
            "Code editor text to the right of OrbitCodeEditorGutterRulerView must be visibly rendered (never blanketed by unclipped NSRulerView rect.fill())"
        )
    }

    @MainActor
    func testSidebarImmediateReadSyncDeferredFinishedPreservationAndJumpToBottomSmoothness() {
        // 1. Deferred `finished` attention (even when seenSeq >= latestSeq) MUST still show blue dot
        //    until explicitly read (cleared by `PendingAgentReadGuard` + immediate `markAgentRead`).
        let deferredFinishedAgent = FfiAgentCard(
            agentId: "ag_deferred_finished",
            workspaceId: "",
            cwd: "/repo",
            title: "Done",
            provider: .antigravity,
            providerLabel: "Antigravity",
            model: nil,
            effort: nil,
            fastMode: false,
            mode: .acceptEdits,
            statusLabel: "Idle",
            isRunning: false,
            hasBackgroundTasks: false,
            hasArmedTimers: false,
            hasRunningSubagents: false,
            hasPendingAsyncWork: false,
            isAwaitingPermission: false,
            parentAgentId: nil,
            parentHostId: nil,
            archivedAtRfc3339: nil,
            handle: nil,
            clusterSuggestion: nil,
            worktreeBranch: nil,
            taskSummary: nil,
            forkedFromAgentId: nil,
            forkedAtSeq: nil,
            acpAgentId: nil,
            attentionLabel: "finished",
            latestSeq: 42,
            createdAtRfc3339: nil,
            lastHumanPromptAtRfc3339: nil,
            updatedAtRfc3339: "2026-12-21T00:00:00Z",
            isPinned: false,
            seenSeq: 42,
            isUnread: true,
            queuedPrompts: [],
            labels: [:],
            isPersonalRouter: false,
            isForegroundRunning: false
        )
        let deferredFinishedConv = FfiSidebarConversation(
            hostId: "h1",
            agent: deferredFinishedAgent,
            isWorktree: false,
            isPinned: false,
            isUnread: true,
            seenSeq: 42
        )
        XCTAssertTrue(
            OrbitMacSidebarPresentation.isEffectiveUnread(
                conversation: deferredFinishedConv,
                selectedHostId: "h1",
                selectedAgentId: "other_ag",
                isConversationMode: true,
                isDraftNewSession: false
            ),
            "Deferred finished attention must keep blue dot until user actually reads/clears it"
        )
        XCTAssertFalse(
            OrbitMacSidebarPresentation.isEffectiveUnread(
                conversation: deferredFinishedConv,
                selectedHostId: "h1",
                selectedAgentId: "ag_deferred_finished",
                isConversationMode: true,
                isDraftNewSession: false
            )
        )

        // 2. Manual unread suppresses auto-read-on-exit until user re-selects or newer seq arrives.
        let store = OrbitMacAppStore()
        let scope = OrbitSessionScopeKey(hostId: "h1", agentId: "ag_manual_unread")
        store.manualUnreadSuppressedAutoReadScopes[scope] = 42
        store.markActiveScopeReadOnExitIfEligible(scope)
        XCTAssertEqual(store.manualUnreadSuppressedAutoReadScopes[scope], 42)
        XCTAssertNil(store.lastMarkedSeenSeqByScope[scope])

        // 3. Steady overscan stays balanced (8/8) and decoupled from `isNearBottom` so fast
        //    conversation switching stays within budget AND crossing 96pt (Jump-to-Bottom appearing)
        //    triggers zero sudden turn-mount bursts mid-flick.
        XCTAssertEqual(OrbitMacStageConversationView.restingBottomOverscanAbove, 8)
        XCTAssertEqual(OrbitMacStageConversationView.restingBottomOverscanBelow, 8)
        XCTAssertEqual(OrbitMacStageConversationView.scrollingOverscanAbove, 10)
        XCTAssertEqual(OrbitMacStageConversationView.scrollingOverscanBelow, 10)
    }

    @MainActor
    func testMultiAccountSnapshotDecodingDraftPrecedenceAndProjectPinning() throws {
        let json = """
        {
          "slots": [
            {
              "slot_id": "default",
              "provider": "antigravity",
              "label": "Antigravity (Default)",
              "account_email": "main@example.com",
              "is_system_default": true,
              "is_default": true,
              "auth_state": "ready"
            },
            {
              "slot_id": "slot_1",
              "provider": "antigravity",
              "label": "Work",
              "account_email": "work@example.com",
              "is_system_default": false,
              "is_default": false,
              "auth_state": "ready"
            },
            {
              "slot_id": "slot_2",
              "provider": "antigravity",
              "label": "Personal",
              "account_email": "personal@example.com",
              "is_system_default": false,
              "is_default": false,
              "auth_state": "ready"
            }
          ],
          "capabilities": [
            {
              "provider": "antigravity",
              "supported": true,
              "max_slots": 3,
              "isolation_kind": "env_dir"
            }
          ],
          "policy": {
            "mode": "auto_after_opt_in",
            "new_session_strategy": "least_used_weekly"
          },
          "active_failovers": []
        }
        """

        let decoded = try XCTUnwrap(OrbitStageFailoverLogic.decodeSnapshot(fromJson: json))
        XCTAssertEqual(decoded.slots.count, 3)
        XCTAssertEqual(decoded.capabilities.first?.maxSlots, 3)
        XCTAssertEqual(decoded.failoverMode, "auto_after_opt_in")
        XCTAssertEqual(decoded.newSessionStrategy, "least_used_weekly")

        let store = OrbitMacAppStore()
        store.composerParity.fallbackAccountSlotsByHost["host_1"] = decoded
        XCTAssertEqual(store.multiAccountProvidersWithMultipleSlots(hostId: "host_1"), [.antigravity])

        // 1. Project pin resolves for exact path and nested subdirectories.
        store.setProjectAccountSlot(
            hostId: "host_1",
            cwd: "/Users/dev/work",
            provider: .antigravity,
            slotId: "slot_1"
        )
        XCTAssertEqual(
            store.projectAccountSlotId(hostId: "host_1", cwd: "/Users/dev/work/apps/macos", provider: .antigravity),
            "slot_1"
        )

        let fromProject = store.resolvedDraftAccount(
            hostId: "host_1",
            cwd: "/Users/dev/work/apps/macos",
            provider: .antigravity,
            model: "gemini-4-neon"
        )
        XCTAssertEqual(fromProject.source, .projectPin)
        XCTAssertEqual(fromProject.explicitRequestSlotId, "slot_1")

        // 2. Explicit draft override takes precedence over project pin.
        store.setDraftAccountSlot(hostId: "host_1", provider: .antigravity, slotId: "slot_2")
        let fromDraft = store.resolvedDraftAccount(
            hostId: "host_1",
            cwd: "/Users/dev/work/apps/macos",
            provider: .antigravity,
            model: "gemini-4-neon"
        )
        XCTAssertEqual(fromDraft.source, .draftOverride)
        XCTAssertEqual(fromDraft.explicitRequestSlotId, "slot_2")

        // 3. Clearing draft override falls back to project pin; clearing project pin falls back to host policy.
        store.setDraftAccountSlot(hostId: "host_1", provider: .antigravity, slotId: nil)
        store.setProjectAccountSlot(hostId: "host_1", cwd: "/Users/dev/work", provider: .antigravity, slotId: nil)
        XCTAssertNil(store.projectAccountSlotId(hostId: "host_1", cwd: "/Users/dev/work", provider: .antigravity))
    }

    @MainActor
    func testSplitTransitionZeroIntermediateReflowOverviewChoreographyAndInspectorSlideLock() throws {
        // 1. Pure transition planner: wide viewport with unchanged reading width (1320 -> 840, Overview 320 -> 0)
        //    locks inner reading lane width to 808pt and glides horizontally with 0 reflows.
        let widePlan = OrbitMacStageOverviewLogic.planSplitTransition(
            currentStageWidth: 1320,
            targetStageWidth: 840,
            stageHeight: 800,
            topInset: 50,
            wasDocked: true,
            currentOverviewReserve: OrbitMacStageOverviewLogic.dockReserveWidth,
            isDesktopOpenPref: true,
            isPopoverOpen: false,
            hasActiveConversation: true,
            maxReadingWidth: 740
        )
        XCTAssertFalse(widePlan.readingColumnWidthChanges)
        XCTAssertFalse(widePlan.targetOverviewLayout.isVisible)
        XCTAssertEqual(widePlan.lockedLaneWidth, 808, accuracy: 0.5)
        XCTAssertEqual(widePlan.startMinX, 96, accuracy: 0.5)
        XCTAssertEqual(widePlan.targetMinX, 16, accuracy: 0.5)
        XCTAssertEqual(widePlan.interpolatedMinX(forStageWidth: 1320), 96, accuracy: 0.5)
        XCTAssertEqual(widePlan.interpolatedMinX(forStageWidth: 1080), 56, accuracy: 0.5)
        XCTAssertEqual(widePlan.interpolatedMinX(forStageWidth: 840), 16, accuracy: 0.5)

        // 2. Pure transition planner: 1440pt MacBook open Inspector (1160 -> 680, Overview 320 -> 0)
        //    locks inner reading lane to exact target `min(laneTo, capWidth) == 680pt` so
        //    120Hz frames perform 0 TextKit/SwiftUI/Composer reflows with 0 settle jump.
        let openPlan = OrbitMacStageOverviewLogic.planSplitTransition(
            currentStageWidth: 1160,
            targetStageWidth: 680,
            stageHeight: 800,
            topInset: 50,
            wasDocked: true,
            currentOverviewReserve: OrbitMacStageOverviewLogic.dockReserveWidth,
            isDesktopOpenPref: true,
            isPopoverOpen: false,
            hasActiveConversation: true,
            maxReadingWidth: 740
        )
        XCTAssertTrue(openPlan.readingColumnWidthChanges)
        XCTAssertFalse(openPlan.targetOverviewLayout.isVisible)
        XCTAssertEqual(openPlan.lockedLaneWidth, 680, accuracy: 0.5)
        XCTAssertEqual(openPlan.startMinX, 80, accuracy: 0.5)
        XCTAssertEqual(openPlan.targetMinX, 0, accuracy: 0.5)
        XCTAssertEqual(openPlan.interpolatedMinX(forStageWidth: 1160), 80, accuracy: 0.5)
        XCTAssertEqual(openPlan.interpolatedMinX(forStageWidth: 920), 40, accuracy: 0.5)
        XCTAssertEqual(openPlan.interpolatedMinX(forStageWidth: 680), 0, accuracy: 0.5)

        // 3. Pure transition planner: 1440pt MacBook close Inspector (680 -> 1160, Overview 0 -> 320)
        //    locks inner reading lane to exact target `min(laneTo, capWidth) == 808pt`
        //    so 120Hz frames glide `0 -> 8 -> 16` with 0 intermediate reflows and 0.0pt jump on settle!
        let closePlan = OrbitMacStageOverviewLogic.planSplitTransition(
            currentStageWidth: 680,
            targetStageWidth: 1160,
            stageHeight: 800,
            topInset: 50,
            wasDocked: false,
            currentOverviewReserve: 0,
            isDesktopOpenPref: true,
            isPopoverOpen: false,
            hasActiveConversation: true,
            maxReadingWidth: 740
        )
        XCTAssertTrue(closePlan.readingColumnWidthChanges)
        XCTAssertTrue(closePlan.targetOverviewLayout.isDocked)
        XCTAssertEqual(closePlan.lockedLaneWidth, 808, accuracy: 0.5)
        XCTAssertEqual(closePlan.startMinX, 0, accuracy: 0.5)
        XCTAssertEqual(closePlan.targetMinX, 16, accuracy: 0.5)
        XCTAssertEqual(closePlan.interpolatedMinX(forStageWidth: 680), 0, accuracy: 0.5)
        XCTAssertEqual(closePlan.interpolatedMinX(forStageWidth: 920), 8, accuracy: 0.5)
        XCTAssertEqual(closePlan.interpolatedMinX(forStageWidth: 1160), 16, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(closePlan.overviewRevealStageWidth, OrbitMacStageOverviewLogic.dockMinStageWidth)

        // 4A. Live AppKit wide transition (1320 -> 840): `conversationHostingView` (NSScrollView +
        //     scrollbar) stays permanently pinned to 100% full Stage width while ONLY the inner
        //     reading lane & Composer lock to 808pt and glide smoothly with 0 intermediate reflows.
        let store = OrbitMacAppStore()
        let prefs = OrbitMacWindowPreferences()
        prefs.isOverviewPanelOpen = true
        store.workspacePanel = .conversation
        store.selectSession(hostId: "h1", agentId: "ag_split_perf", revealInSidebar: false)

        final class UnconstrainedTestWindow: NSWindow {
            override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
                frameRect
            }
        }
        let stageVC = OrbitStageContainerViewController(store: store, preferences: prefs)
        stageVC.loadViewIfNeeded()
        let hostWin = UnconstrainedTestWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1320, height: 800),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        hostWin.contentViewController = stageVC
        hostWin.setContentSize(NSSize(width: 1320, height: 800))
        stageVC.syncOverviewLayout(deferStoreMutations: false)
        stageVC.view.layoutSubtreeIfNeeded()

        let wideGen = stageVC.beginSplitTransition(targetStageWidth: 840, duration: 0.24)
        let activeWidePlan = try XCTUnwrap(stageVC.currentSplitTransitionPlanForTest)
        var prevWideMinX = stageVC.lockedReadingLaneGeometryForTest.lockedMinX
        for intermediateWidth: CGFloat in [1200, 1080, 960, 840] {
            hostWin.setContentSize(NSSize(width: intermediateWidth, height: 800))
            stageVC.view.layoutSubtreeIfNeeded()
            XCTAssertEqual(
                stageVC.conversationHostingFrameForTest.minX,
                0,
                accuracy: 0.5,
                "Scroll host must never shift inward during split transitions"
            )
            XCTAssertEqual(
                stageVC.conversationHostingFrameForTest.width,
                intermediateWidth,
                accuracy: 0.5,
                "Scroll host must stay 100% full Stage width across every split frame"
            )
            XCTAssertEqual(
                stageVC.lockedReadingLaneGeometryForTest.lockedLaneWidth ?? -1,
                activeWidePlan.lockedLaneWidth,
                accuracy: 0.5,
                "Wide unchanged-column transition must keep inner reading lane locked at \(activeWidePlan.lockedLaneWidth)"
            )
            XCTAssertLessThanOrEqual(stageVC.lockedReadingLaneGeometryForTest.lockedMinX, prevWideMinX + 0.5)
            prevWideMinX = stageVC.lockedReadingLaneGeometryForTest.lockedMinX
            XCTAssertEqual(stageVC.outlineRailHostingView?.frame.minX ?? -1, 0, accuracy: 0.5)
        }
        stageVC.endSplitTransition(generation: wideGen)
        XCTAssertFalse(stageVC.isSplitTransitionActive)
        XCTAssertNil(stageVC.lockedReadingLaneGeometryForTest.lockedLaneWidth)
        XCTAssertEqual(stageVC.conversationHostingFrameForTest.width, 840, accuracy: 0.5)

        // 4B. Live AppKit MacBook 1440pt OPEN (1160 -> 680) & CLOSE (680 -> 1160):
        //     `conversationHostingView` stays 100% full Stage width while inner reading lane &
        //     Composer stay locked with 0 intermediate reflows across ALL 24 frames!
        hostWin.setContentSize(NSSize(width: 1160, height: 800))
        stageVC.syncOverviewLayout(deferStoreMutations: false)
        stageVC.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(
            stageVC.conversationController.overviewReserveWidth,
            OrbitMacStageOverviewLogic.dockReserveWidth,
            accuracy: 0.5
        )
        XCTAssertEqual(stageVC.conversationLaneView.frame.width, 840, accuracy: 0.5)

        var widthTransitionPrepCount = 0
        var widthTransitionEndCount = 0
        stageVC.conversationController.onPrepareForWidthTransition = {
            widthTransitionPrepCount += 1
        }
        stageVC.conversationController.onDidEndWidthTransition = {
            widthTransitionEndCount += 1
        }

        let openGen = stageVC.beginSplitTransition(targetStageWidth: 680, duration: 0.24)
        XCTAssertTrue(stageVC.isSplitTransitionActive)
        XCTAssertTrue(OrbitMacResizePerformanceState.shared.isAnimatingSplitTransition)
        XCTAssertTrue(OrbitMacResizePerformanceState.shared.isSplitOrLiveResizeActive(for: hostWin))
        XCTAssertFalse(
            OrbitMacResizePerformanceState.shared.isCoarseTextMeasurementActive(for: hostWin),
            "Programmatic split transition locks inner reading width once so text always measures at exact 1pt precision"
        )
        XCTAssertEqual(widthTransitionPrepCount, 1, "Narrowing OPEN must arm scroll anchor before Frame-0 lock")
        XCTAssertFalse(
            store.stageCanDockOverview,
            "Overview dock capability must update immediately at Frame 0 to prevent mid-flight whiplash"
        )
        _ = try XCTUnwrap(stageVC.currentSplitTransitionPlanForTest)
        XCTAssertEqual(stageVC.conversationHostingFrameForTest.minX, 0, accuracy: 0.5)
        XCTAssertEqual(stageVC.conversationHostingFrameForTest.width, 1160, accuracy: 0.5)
        XCTAssertEqual(stageVC.lockedReadingLaneGeometryForTest.lockedLaneWidth ?? -1, 680, accuracy: 0.5)
        XCTAssertEqual(stageVC.lockedReadingLaneGeometryForTest.lockedMinX, 80, accuracy: 0.5)
        XCTAssertEqual(stageVC.conversationLaneView.frame.width, 680, accuracy: 0.5)
        XCTAssertEqual(stageVC.conversationLaneView.frame.minX, 80, accuracy: 0.5)

        var prevOpenMinX = stageVC.lockedReadingLaneGeometryForTest.lockedMinX
        for step in 1...24 {
            let intermediateWidth = 1160 - CGFloat(step) * 20
            hostWin.setContentSize(NSSize(width: intermediateWidth, height: 800))
            stageVC.view.layoutSubtreeIfNeeded()
            XCTAssertEqual(
                stageVC.conversationHostingFrameForTest.minX,
                0,
                accuracy: 0.5
            )
            XCTAssertEqual(
                stageVC.conversationHostingFrameForTest.width,
                intermediateWidth,
                accuracy: 0.5,
                "OPEN split animation must keep scroll host 100% full Stage width across every 120Hz frame"
            )
            XCTAssertEqual(
                stageVC.lockedReadingLaneGeometryForTest.lockedLaneWidth ?? -1,
                680,
                accuracy: 0.5,
                "OPEN split animation must keep inner reading lane locked at 680pt across every 120Hz frame"
            )
            XCTAssertEqual(
                stageVC.conversationLaneView.frame.width,
                680,
                accuracy: 0.5,
                "OPEN split animation must keep Composer lane width locked at 680pt across every 120Hz frame"
            )
            XCTAssertLessThanOrEqual(stageVC.lockedReadingLaneGeometryForTest.lockedMinX, prevOpenMinX + 0.5)
            prevOpenMinX = stageVC.lockedReadingLaneGeometryForTest.lockedMinX
            XCTAssertEqual(stageVC.outlineRailHostingView?.frame.minX ?? -1, 0, accuracy: 0.5)
        }

        stageVC.endSplitTransition(generation: openGen)
        XCTAssertFalse(stageVC.isSplitTransitionActive)
        XCTAssertFalse(OrbitMacResizePerformanceState.shared.isAnimatingSplitTransition)
        XCTAssertNil(stageVC.lockedReadingLaneGeometryForTest.lockedLaneWidth)
        XCTAssertEqual(widthTransitionEndCount, 1)
        XCTAssertEqual(stageVC.conversationHostingFrameForTest.width, 680, accuracy: 0.5)
        XCTAssertEqual(stageVC.conversationLaneView.frame.width, 680, accuracy: 0.5)
        XCTAssertEqual(stageVC.conversationController.syncReserveBox.trailingReserve, 0, accuracy: 0.5)

        // Reverse CLOSE transition (680 -> 1160): inner reading lane locks immediately to exact
        // target `808pt` (0 intermediate reflows across 24 frames), scroll host stays 100% full
        // Stage width, glides smoothly `0 -> 16pt`, Overview reveals past `overviewRevealStageWidth`,
        // and settle changes reading width by 0.0pt!
        let closeGen = stageVC.beginSplitTransition(targetStageWidth: 1160, duration: 0.26)
        let activeClosePlan = try XCTUnwrap(stageVC.currentSplitTransitionPlanForTest)
        XCTAssertEqual(widthTransitionPrepCount, 2, "CLOSE arms scroll anchor on Tick 0 before locking to target 808pt")
        XCTAssertTrue(stageVC.overviewPanelHostingView?.isHidden ?? false)
        XCTAssertEqual(stageVC.conversationLaneView.frame.width, 808, accuracy: 0.5)
        XCTAssertEqual(stageVC.lockedReadingLaneGeometryForTest.lockedLaneWidth ?? -1, 808, accuracy: 0.5)
        var prevCloseMinX = stageVC.lockedReadingLaneGeometryForTest.lockedMinX
        for step in 1...24 {
            let intermediateWidth = 680 + CGFloat(step) * 20
            hostWin.setContentSize(NSSize(width: intermediateWidth, height: 800))
            stageVC.view.layoutSubtreeIfNeeded()
            XCTAssertEqual(
                stageVC.conversationHostingFrameForTest.minX,
                0,
                accuracy: 0.5
            )
            XCTAssertEqual(
                stageVC.conversationHostingFrameForTest.width,
                intermediateWidth,
                accuracy: 0.5,
                "CLOSE split animation must keep scroll host 100% full Stage width across every 120Hz frame"
            )
            XCTAssertEqual(
                stageVC.lockedReadingLaneGeometryForTest.lockedLaneWidth ?? -1,
                808,
                accuracy: 0.5,
                "CLOSE split animation must keep inner reading lane locked at target 808pt across every 120Hz frame"
            )
            XCTAssertGreaterThanOrEqual(stageVC.lockedReadingLaneGeometryForTest.lockedMinX, prevCloseMinX - 0.5)
            prevCloseMinX = stageVC.lockedReadingLaneGeometryForTest.lockedMinX
            if intermediateWidth >= activeClosePlan.overviewRevealStageWidth {
                XCTAssertFalse(
                    stageVC.overviewPanelHostingView?.isHidden ?? true,
                    "Overview must reveal once Stage expands past \(activeClosePlan.overviewRevealStageWidth)"
                )
            }
        }
        stageVC.endSplitTransition(generation: closeGen)
        XCTAssertEqual(widthTransitionPrepCount, 2, "CLOSE settle changes reading width by 0.0pt (no second reflow!)")
        XCTAssertEqual(widthTransitionEndCount, 2)
        XCTAssertNil(stageVC.lockedReadingLaneGeometryForTest.lockedLaneWidth)
        XCTAssertEqual(stageVC.conversationHostingFrameForTest.width, 1160, accuracy: 0.5)
        XCTAssertEqual(
            stageVC.conversationController.overviewReserveWidth,
            OrbitMacStageOverviewLogic.dockReserveWidth,
            accuracy: 0.5
        )
        XCTAssertEqual(
            stageVC.conversationController.syncReserveBox.trailingReserve,
            OrbitMacStageOverviewLogic.dockReserveWidth,
            accuracy: 0.5
        )
        XCTAssertEqual(
            stageVC.conversationLaneView.frame.width,
            1160 - OrbitMacStageOverviewLogic.dockReserveWidth,
            accuracy: 0.5
        )
        OrbitMacResizePerformanceState.shared.isDraggingSplitDivider = true
        XCTAssertTrue(OrbitMacResizePerformanceState.shared.isCoarseTextMeasurementActive(for: hostWin))
        OrbitMacResizePerformanceState.shared.isDraggingSplitDivider = false
        XCTAssertFalse(OrbitMacResizePerformanceState.shared.isCoarseTextMeasurementActive(for: hostWin))

        // 5. OrbitInspectorSlideContainerViewController locks inner hosting width across 0->480pt slide
        //    and parked-inspector idle teardown delay matches Overview's 20s warm park.
        XCTAssertEqual(MainWorkspaceWindowController.parkedInspectorIdleTeardownDelayNs, 20_000_000_000)
        let hostState = OrbitMacInspectorHostState()
        hostState.isVisible = false
        let inspHost = NSHostingController(
            rootView: OrbitMacInspectorView(
                store: store,
                preferences: prefs,
                hostState: hostState,
                onClose: {}
            )
        )
        let slideContainer = OrbitInspectorSlideContainerViewController(hostingController: inspHost)
        slideContainer.loadViewIfNeeded()
        slideContainer.view.frame = NSRect(x: 0, y: 0, width: 480, height: 700)
        slideContainer.lockWidthForSlide(480)
        XCTAssertTrue(slideContainer.isWidthLockedForSlide)
        for animatedWidth: CGFloat in [16, 120, 260, 390, 480] {
            slideContainer.view.frame = NSRect(x: 0, y: 0, width: animatedWidth, height: 700)
            slideContainer.view.layoutSubtreeIfNeeded()
            XCTAssertEqual(
                inspHost.view.frame.width,
                480,
                accuracy: 0.5,
                "Inspector inner SwiftUI host must never squish during \(animatedWidth)pt slide frame"
            )
        }
        slideContainer.unlockWidthAfterSlide()
        XCTAssertFalse(slideContainer.isWidthLockedForSlide)
        slideContainer.view.frame = NSRect(x: 0, y: 0, width: 540, height: 700)
        slideContainer.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(inspHost.view.frame.width, 540, accuracy: 0.5)
    }

    @MainActor
    func testNativeInlineMathFastPathMergesProseRunAndPreservesCopyExtraction() throws {
        // 1. Simple inline formulas (subscripts, superscripts, Greek, operators, \text/\max) render
        //    natively in AppKit NSAttributedString with zero WebKit cold-start.
        let simpleFormulas = [
            #"|n \cdot u_{\text{axis}}| \ge 0.80"#,
            #"< 1.05"#,
            #"u \in [0, 1]"#,
            #"0 ="#,
            #"1 ="#,
            #"R_{\text{target}}(u) = \max(R_{\text{raw}}(u), R_{\text{root}}(1 - u) + R_{\text{tip}} u)"#,
            #"R(u_i) \ge R(u_{i+1})"#,
            #"\alpha^2 + \beta^2 \le \mathbb{R}"#,
        ]
        let para = NSMutableParagraphStyle()
        for latex in simpleFormulas {
            XCTAssertTrue(
                OrbitMathLatexRenderer.canRenderNativelyAsAttributedString(latex),
                "Expected native STIX fast path for: \(latex)"
            )
            let rendered = try XCTUnwrap(
                OrbitMathLatexRenderer.renderNativeInlineAttributedString(
                    latex: latex,
                    baseSize: 15,
                    baseBaselineOffset: 2.0,
                    textColor: .labelColor,
                    paragraphStyle: para
                )
            )
            XCTAssertGreaterThan(rendered.length, 0)
            XCTAssertFalse(rendered.string.contains("\\"), "Rendered math must not leak raw LaTeX backslashes: \(rendered.string)")
        }

        // Verify subscript actually applies a downward baseline offset relative to baseBaselineOffset.
        let subAttr = try XCTUnwrap(
            OrbitMathLatexRenderer.renderNativeInlineAttributedString(
                latex: #"R_{\text{target}}"#,
                baseSize: 15,
                baseBaselineOffset: 2.0,
                textColor: .labelColor,
                paragraphStyle: para
            )
        )
        XCTAssertEqual(subAttr.string, "Rtarget")
        let subOffset = (subAttr.attribute(.baselineOffset, at: 1, effectiveRange: nil) as? NSNumber)?.doubleValue ?? 2.0
        XCTAssertLessThan(subOffset, 2.0, "Subscript must sit optically below baseline")

        // 2. Complex 2D layout formulas stay on the transparent WebKit MathML NSTextAttachment path.
        for complex in [#"\frac{a}{b}"#, #"\sqrt{x^2 + 1}"#, #"\sum_{i=1}^n i"#, #"\begin{pmatrix}1 & 0\\0 & 1\end{pmatrix}"#] {
            XCTAssertFalse(
                OrbitMathLatexRenderer.canRenderNativelyAsAttributedString(complex),
                "Expected WebKit MathML fallback for 2D formula: \(complex)"
            )
        }

        // 3. Prose blocks containing simple inline math stay merged into ONE unified `.proseRun`
        //    so cross-block drag selection never skips math bullets or switches to purple SwiftUI tint.
        func span(_ text: String, mathMl: String? = nil) -> FfiInlineSpan {
            FfiInlineSpan(
                text: text,
                bold: false,
                italic: false,
                strikethrough: false,
                inlineCode: false,
                linkUrl: nil,
                mathMl: mathMl,
                mathUnicode: nil
            )
        }
        let blocks: [FfiRichBlock] = [
            .listItem(ordered: true, index: 2, checked: nil, depth: 0, spans: [span("Item 2 title")]),
            .listItem(ordered: false, index: 0, checked: nil, depth: 1, spans: [
                span("Surface normal "),
                span(#"|n \cdot u_{\text{axis}}| \ge 0.80"#, mathMl: "<math><mi>n</mi></math>"),
                span(" stays locked."),
            ]),
            .listItem(ordered: true, index: 3, checked: nil, depth: 0, spans: [span("Item 3 title")]),
            .listItem(ordered: false, index: 0, checked: nil, depth: 1, spans: [
                span(#"Envelope $R(u_i) \ge R(u_{i+1})$ along $u \in [0, 1]$."#),
            ]),
            .paragraph(spans: [span("Closing paragraph.")]),
        ]
        let segments = OrbitStageMarkdownSegmenter.segmentBlocks(
            blocks,
            compact: false,
            isBubble: false,
            isStreaming: false
        )
        XCTAssertEqual(segments.count, 1, "All simple-math bullets & prose must merge into one unified proseRun")

        // 4. Complex inline math NSTextAttachment copies clean `.orbitCopyText` (zero `\u{FFFC}`).
        let attachment = NSTextAttachment()
        let attached = NSMutableAttributedString(string: "Value ")
        let obj = NSMutableAttributedString(attachment: attachment)
        obj.addAttribute(.orbitCopyText, value: "a/b", range: NSRange(location: 0, length: obj.length))
        attached.append(obj)
        attached.append(NSAttributedString(string: " done"))
        let copied = OrbitStageCrossBlockSelectionCoordinator.extractPlainText(
            from: attached,
            range: NSRange(location: 0, length: attached.length)
        )
        XCTAssertEqual(copied, "Value a/b done")

        // 5. Wrapped line-numbered code block rows coalesce with single newlines & fence beside prose.
        let assembled = OrbitStageCrossBlockSelectionCoordinator.assembleCopiedText(from: [
            ("Before:", .prose),
            ("let a = 1", .codeBlockLine(blockKey: "blk1", language: "swift")),
            ("let b = 2", .codeBlockLine(blockKey: "blk1", language: "swift")),
            ("After.", .prose),
        ])
        XCTAssertEqual(assembled, "Before:\n\n```swift\nlet a = 1\nlet b = 2\n```\n\nAfter.")

        // 6. Native CoreSVG fast path renders simple geometric SVGs without WebKit while delegating
        //    CSS/text/marker/filter SVGs (like Mermaid) to the transparent WebKit snapshotter.
        let simpleSVG = ##"<svg xmlns="http://www.w3.org/2000/svg" width="120" height="60" viewBox="0 0 120 60"><rect x="4" y="4" width="112" height="52" rx="8" fill="#3B82F6"/></svg>"##
        XCTAssertTrue(OrbitOffscreenWebKitSnapshotter.canRenderSimpleSVGNatively(simpleSVG))
        let nativeSVG = try XCTUnwrap(
            OrbitOffscreenWebKitSnapshotter.tryRenderSimpleSVGNatively(simpleSVG, maxWidth: 400, maxHeight: 300)
        )
        XCTAssertEqual(nativeSVG.logicalSize.width, 120, accuracy: 1.0)
        XCTAssertEqual(nativeSVG.logicalSize.height, 60, accuracy: 1.0)

        let mermaidSVG = ##"<svg xmlns="http://www.w3.org/2000/svg" width="200" height="100"><style>.node{fill:#fff}</style><text x="10" y="20">A</text></svg>"##
        XCTAssertFalse(OrbitOffscreenWebKitSnapshotter.canRenderSimpleSVGNatively(mermaidSVG))
    }

    @MainActor
    func testNativeAppKitUnifiedDiffTableViewCellReuseAndMultiRowCopy() throws {
        let renderCache = OrbitReviewDiffRenderCache()
        let lines: [FfiDiffLine] = [
            FfiDiffLine(kind: .hunkHeader, oldLine: nil, newLine: nil, content: "@@ -10,3 +10,4 @@"),
            FfiDiffLine(kind: .context, oldLine: 10, newLine: 10, content: "func compute() {"),
            FfiDiffLine(kind: .removed, oldLine: 11, newLine: nil, content: "    return oldValue"),
            FfiDiffLine(kind: .added, oldLine: nil, newLine: 11, content: "    let next = fastValue"),
            FfiDiffLine(kind: .added, oldLine: nil, newLine: 12, content: "    return next"),
        ]
        var rows: [OrbitNativeDiffTableRow] = []
        for (idx, line) in lines.enumerated() {
            if line.kind == .hunkHeader {
                rows.append(.hunkHeader(
                    id: "hunk-\(idx)",
                    anchorId: "u::file.swift::\(idx)",
                    hunk: nil,
                    headerText: line.content,
                    canMutate: false,
                    isStaged: false,
                    isMutating: false
                ))
            } else {
                let prefix = line.kind == .added ? "+" : (line.kind == .removed ? "-" : " ")
                let attr = renderCache.styledNSAttributedLine(
                    fileCacheKey: "test-file",
                    lineIndex: idx,
                    line: line,
                    fileExtension: "swift",
                    prefix: prefix,
                    intralineSpans: [],
                    findMatches: [],
                    activeFindMatchId: nil,
                    codeFontSize: 12,
                    palette: .light
                )
                rows.append(.codeLine(
                    id: "line-\(idx)",
                    anchorId: "u::file.swift::\(idx)",
                    lineIndex: idx,
                    line: line,
                    prefix: prefix,
                    attributed: attr,
                    isSelectedForComment: false,
                    isActiveFindMatch: false,
                    isExpandedContext: false
                ))
            }
        }

        // 1. Multi-row copy skips hunk headers and emits verbatim code lines joined by `\n`.
        let copied = OrbitNativeDiffCopyLogic.assembleSelectedLines(
            rows: rows,
            selectedIndices: IndexSet([0, 1, 3, 4])
        )
        XCTAssertEqual(copied, "func compute() {\n    let next = fastValue\n    return next")

        // 2. Real NSTableView mounts with exact row count, custom cell views, and O(1) height.
        let view = OrbitMacNativeUnifiedDiffTableView(
            filePath: "file.swift",
            rows: rows,
            reloadToken: 1,
            codeFontSize: 12,
            wrapLines: false,
            maxLineChars: 40,
            palette: .light,
            scrollTarget: nil,
            onRowAction: { _ in },
            onExpandGap: { _, _, _ in },
            onHunkAction: { _, _ in }
        )
        let host = NSHostingView(rootView: view.frame(width: 520, height: 320))
        host.frame = NSRect(x: 0, y: 0, width: 520, height: 320)
        host.layoutSubtreeIfNeeded()

        func findDiffTable(in root: NSView) -> OrbitNativeDiffNSTableView? {
            if let tv = root as? OrbitNativeDiffNSTableView { return tv }
            for sub in root.subviews {
                if let found = findDiffTable(in: sub) { return found }
            }
            return nil
        }
        let tableView = try XCTUnwrap(findDiffTable(in: host))
        XCTAssertEqual(tableView.numberOfRows, rows.count)
        XCTAssertNotNil(tableView.view(atColumn: 0, row: 0, makeIfNecessary: true))
        XCTAssertNotNil(tableView.view(atColumn: 0, row: 3, makeIfNecessary: true))
    }

    @MainActor
    func testTypedAccountSlotsSnapshotEliminatesHotPathJsonDecoding() {
        let typed = FfiAccountSlotsSnapshot(
            slots: [
                FfiProviderAccountSlot(
                    slotId: "default",
                    provider: .antigravity,
                    label: "Personal",
                    isolationKind: .envDir,
                    accountEmail: "personal@example.com",
                    isSystemDefault: true,
                    principalHash: "hash_1",
                    isDefault: true,
                    authState: .ready,
                    cooldownUntilMs: nil,
                    createdAtMs: 1_770_000_000_000,
                    lastUsedAtMs: 1_770_000_050_000
                ),
                FfiProviderAccountSlot(
                    slotId: "slot_2",
                    provider: .antigravity,
                    label: "Work",
                    isolationKind: .envDir,
                    accountEmail: "work@example.com",
                    isSystemDefault: false,
                    principalHash: "hash_2",
                    isDefault: false,
                    authState: .cooldown,
                    cooldownUntilMs: 1_770_000_600_000,
                    createdAtMs: 1_770_000_010_000,
                    lastUsedAtMs: nil
                ),
            ],
            capabilities: [
                FfiProviderMultiAccountCapability(
                    provider: .antigravity,
                    supported: true,
                    maxSlots: 3,
                    isolationKind: .envDir,
                    supportedIsolationKinds: [.envDir],
                    reason: nil,
                    alternatives: [],
                    loginMethods: [
                        FfiProviderLoginMethodOption(
                            id: "google",
                            label: "Google",
                            isolationKind: .envDir,
                            acceptsCodeInput: false,
                            requiresPlugin: nil,
                            isCustom: false
                        )
                    ]
                )
            ],
            policy: FfiAccountFailoverPolicy(
                mode: .autoAfterOptIn,
                optInConfirmed: true,
                maxBurstRetries: 4,
                spareProbeIntervalSecs: 600,
                newSessionStrategy: .leastUsedWeekly,
                slotRoles: [:]
            ),
            activeFailovers: [
                FfiConversationFailoverState(
                    agentId: "ag_typed_1",
                    provider: .antigravity,
                    currentSlotId: "default",
                    status: .offerAvailable,
                    epoch: 3,
                    generation: 7,
                    burstRetries: 2,
                    pendingMsgId: "msg_42",
                    pendingSwitchSlotId: nil,
                    candidates: [
                        FfiFailoverCandidateSummary(
                            slotId: "slot_2",
                            label: "Work",
                            remainingPercent: 87.5,
                            resetsAtRfc3339: nil
                        )
                    ],
                    earliestResetAtRfc3339: nil,
                    partialTurnSummary: nil,
                    detail: "Quota reached",
                    defaultCredentialChanged: false,
                    detectedDefaultAccount: nil,
                    updatedAtRfc3339: "2026-12-22T00:00:00Z"
                )
            ]
        )

        let domain = OrbitStageFailoverLogic.fromFfi(typed)
        XCTAssertEqual(domain.slots.count, 2)
        XCTAssertEqual(domain.slots[0].provider, "antigravity")
        XCTAssertEqual(domain.slots[0].authState, .ready)
        XCTAssertEqual(domain.slots[1].authState, .cooldown)
        XCTAssertEqual(domain.slots[1].cooldownUntilMs, 1_770_000_600_000)
        XCTAssertEqual(domain.capabilities.first?.supported, true)
        XCTAssertEqual(domain.failoverMode, "auto_after_opt_in")
        XCTAssertEqual(domain.newSessionStrategy, "least_used_weekly")
        XCTAssertEqual(domain.activeFailovers.first?.status, .offerAvailable)
        XCTAssertEqual(domain.activeFailovers.first?.candidates.first?.remainingPercent ?? 0, 87.5, accuracy: 0.01)

        // Store reads typed FfiHostDetail.accountSlotsSnapshot with accountSlotsSnapshotJson == nil!
        let store = OrbitMacAppStore()
        let hostCard = FfiHostCard(
            hostId: "host_typed",
            displayName: "Devbox",
            hostname: "devbox.local",
            customName: nil,
            sshAlias: nil,
            routeMode: .auto,
            remoteDaemonPort: 6868,
            customDirectEndpoint: nil,
            viaSshTunnel: false,
            lastPingMs: 1,
            daemonVersion: "0.16.6",
            daemonProtocolVersion: 2,
            clientProtocolVersion: 2,
            osArch: "macos-arm64",
            daemonPubkeyB64: "",
            directEndpoints: [],
            relayUrl: nil,
            connectionState: .onlineDirect,
            lastError: nil,
            availableProviders: [.antigravity],
            workspaceCount: 0,
            agentCount: 0,
            pendingApprovalCount: 0,
            supportsServerQueue: true,
            isLocal: true,
            meshParticipate: false
        )
        let detail = FfiHostDetail(
            revision: 1,
            host: hostCard,
            discoveredProjects: [],
            directoryListing: nil,
            providerCatalogs: [],
            workspaces: [],
            agents: [],
            archivedAgents: [],
            lastCreatedAgentId: nil,
            replacedOptimisticAgents: [:],
            quotas: [],
            terminals: [],
            activeTerminalId: nil,
            activeTerminalSlot: 0,
            schedules: [],
            providerSubagents: [:],
            gitReposByCwd: [:],
            workspaceBoards: [:],
            workspaceEvents: [:],
            workspaceOrganizeStatus: [:],
            acpAgents: [],
            artifacts: [],
            conditionalTimers: [],
            goalRuns: [],
            monitorWatches: [],
            workflowRuns: [],
            archivedWorkspaces: [],
            workspaceScripts: nil,
            accountSlotsSnapshotJson: nil,
            accountSlotsSnapshot: typed
        )
        store.fleet.applyHostDetail(detail, forHostId: "host_typed")
        XCTAssertNil(store.fleet.accountSlotsJsonByHostId["host_typed"])
        XCTAssertEqual(store.fleet.accountSlotsSnapshotByHostId["host_typed"], typed)
        let projected = store.accountSlotsSnapshot(forHostId: "host_typed")
        XCTAssertEqual(projected, domain)
    }

    @MainActor
    func testSubagentAvatarStatusAlignmentAndOverviewRunningAnimation() throws {
        // 1. Live `hostDetailsById.providerSubagents` reconciles real running status & matches
        //    an async `invoke_subagent` step row whose `childAgentId == nil` by callId / role!
        let providerSubId = "prov-uuid-whiteboard-1"
        let callId = "call_invoke_feishu_1"
        let hostCard = FfiHostCard(
            hostId: "host_sa",
            displayName: "Devbox",
            hostname: "devbox.local",
            customName: nil,
            sshAlias: nil,
            routeMode: .auto,
            remoteDaemonPort: 6868,
            customDirectEndpoint: nil,
            viaSshTunnel: false,
            lastPingMs: 1,
            daemonVersion: "0.16.6",
            daemonProtocolVersion: 2,
            clientProtocolVersion: 2,
            osArch: "macos-arm64",
            daemonPubkeyB64: "",
            directEndpoints: [],
            relayUrl: nil,
            connectionState: .onlineDirect,
            lastError: nil,
            availableProviders: [.antigravity],
            workspaceCount: 1,
            agentCount: 1,
            pendingApprovalCount: 0,
            supportsServerQueue: true,
            isLocal: true,
            meshParticipate: false
        )
        let parentCard = FfiAgentCard(
            agentId: "ag_parent",
            workspaceId: "",
            cwd: "/tmp/proj",
            title: "Main Session",
            provider: .antigravity,
            providerLabel: "Antigravity",
            model: "gemini-neon",
            effort: nil,
            fastMode: false,
            mode: .default,
            statusLabel: "Running",
            isRunning: true,
            hasBackgroundTasks: false,
            hasArmedTimers: false,
            hasRunningSubagents: true,
            hasPendingAsyncWork: true,
            isAwaitingPermission: false,
            parentAgentId: nil,
            parentHostId: nil,
            archivedAtRfc3339: nil,
            handle: nil,
            clusterSuggestion: nil,
            worktreeBranch: nil,
            taskSummary: nil,
            forkedFromAgentId: nil,
            forkedAtSeq: nil,
            acpAgentId: nil,
            attentionLabel: nil,
            latestSeq: 12,
            createdAtRfc3339: "2026-12-22T00:00:00Z",
            lastHumanPromptAtRfc3339: "2026-12-22T00:00:00Z",
            updatedAtRfc3339: "2026-12-22T00:05:00Z",
            isPinned: false,
            seenSeq: 12,
            isUnread: false,
            queuedPrompts: [],
            labels: [:],
            isPersonalRouter: false,
            isForegroundRunning: true
        )
        let liveProviderDesc = FfiProviderSubagentDescriptor(
            subagentId: providerSubId,
            parentAgentId: "ag_parent",
            parentSubagentId: nil,
            title: "Feishu Whiteboard Updater",
            subtitle: "Updating board",
            status: .running,
            createdAtRfc3339: "2026-12-22T00:01:00Z",
            updatedAtRfc3339: "2026-12-22T00:05:00Z"
        )
        let detail = FfiHostDetail(
            revision: 2,
            host: hostCard,
            discoveredProjects: [],
            directoryListing: nil,
            providerCatalogs: [],
            workspaces: [],
            agents: [parentCard],
            archivedAgents: [],
            lastCreatedAgentId: nil,
            replacedOptimisticAgents: [:],
            quotas: [],
            terminals: [],
            activeTerminalId: nil,
            activeTerminalSlot: 0,
            schedules: [],
            providerSubagents: ["ag_parent": [liveProviderDesc]],
            gitReposByCwd: [:],
            workspaceBoards: [:],
            workspaceEvents: [:],
            workspaceOrganizeStatus: [:],
            acpAgents: [],
            artifacts: [],
            conditionalTimers: [],
            goalRuns: [],
            monitorWatches: [],
            workflowRuns: [],
            archivedWorkspaces: [],
            workspaceScripts: nil,
            accountSlotsSnapshotJson: nil,
            accountSlotsSnapshot: nil
        )
        // Stale insights entry had `.completed`, while live host detail says `.running`.
        let staleInsight = FfiSessionSubagentEntry(
            id: callId,
            role: "Feishu Whiteboard Updater",
            promptPreview: "Sync diagram",
            status: .completed,
            childAgentId: nil,
            providerSubagentId: providerSubId,
            lastSeq: 10,
            hostId: nil,
            hostName: nil,
            parentAgentId: "ag_parent",
            parentHostId: nil,
            depth: 1,
            lineage: [],
            avatarSlug: "koala",
            provider: .antigravity,
            model: nil,
            updatedAtMs: 1_770_000_000_000
        )

        let collected = OrbitMacStageOverviewLogic.collectSubagents(
            hostId: "host_sa",
            parentAgentId: "ag_parent",
            hostDetailsById: ["host_sa": detail],
            hostsById: ["host_sa": hostCard],
            insightsSubagents: [staleInsight]
        )
        XCTAssertEqual(collected.count, 1)
        XCTAssertEqual(collected[0].status, .running, "Live providerSubagents descriptor must override stale insights status")
        let overviewAvatars = OrbitMacStageOverviewLogic.assignSubagentAvatars(collected)
        let overviewAsset = try XCTUnwrap(overviewAvatars[collected[0].id])
        XCTAssertEqual(overviewAsset.id, "koala")

        // Stage step row with `childAgentId == nil` matches by `callId` AND by `roleOrTitle`!
        let byCall = try XCTUnwrap(
            OrbitMacStageOverviewLogic.resolveSubagentMatch(
                childAgentId: nil,
                callId: callId,
                roleOrTitle: "Feishu Whiteboard Updater",
                liveSubagents: collected,
                subagentEntries: [staleInsight]
            )
        )
        XCTAssertEqual(byCall.asset.id, overviewAsset.id, "Step row must render the EXACT same animal character as Overview")
        XCTAssertEqual(byCall.status, .running, "Step row must reflect real live `.running` status instead of premature `.completed`")
        XCTAssertEqual(byCall.openTargetId, providerSubId, "Step row must resolve clickable providerSubagentId")

        let byRoleOnly = try XCTUnwrap(
            OrbitMacStageOverviewLogic.resolveSubagentMatch(
                childAgentId: nil,
                callId: "unmatched_call_id",
                roleOrTitle: "Feishu Whiteboard Updater",
                liveSubagents: collected,
                subagentEntries: [staleInsight]
            )
        )
        XCTAssertEqual(byRoleOnly.asset.id, overviewAsset.id)
        XCTAssertEqual(byRoleOnly.status, .running)

        // 2. OrbitAnimatedAvatarNSView mounted inside an NSScrollView / NSHostingView in a visible
        //    NSWindow must immediately attach its GPU CAKeyframeAnimations for `.running` status.
        let win = NSWindow(
            contentRect: NSRect(x: 40, y: 40, width: 300, height: 220),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 300, height: 220))
        let host = NSHostingView(
            rootView: OrbitSubagentAvatarView(
                seed: providerSubId,
                size: 24,
                assetOverride: overviewAsset,
                status: .running,
                showStatusBadge: false,
                reduceMotionOverride: false
            )
            .frame(width: 40, height: 40)
            .environment(\.orbitPalette, .light)
        )
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 220)
        scrollView.documentView = host
        win.contentView = scrollView
        win.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        func findAnimatedAvatar(in view: NSView) -> OrbitAnimatedAvatarNSView? {
            if let av = view as? OrbitAnimatedAvatarNSView { return av }
            for sub in view.subviews {
                if let found = findAnimatedAvatar(in: sub) { return found }
            }
            return nil
        }
        let animatedView = try XCTUnwrap(findAnimatedAvatar(in: host))
        XCTAssertTrue(
            animatedView.hasActiveRigAnimations,
            "Running subagent avatar inside Overview ScrollView must have active GPU rig animations"
        )
        win.orderOut(nil)
    }

    @MainActor
    func testInspectorUnifiedLiquidGlassToolbarTabStripLifecycleAndMenuParity() throws {
        let suite = "dev.orbit.macos.tests.inspector.toolbar.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = OrbitMacAppStore()
        let prefs = OrbitMacWindowPreferences(defaults: defaults)
        let controller = MainWorkspaceWindowController(
            store: store,
            preferences: prefs,
            isPrimaryWindow: false,
            windowAutosaveName: "",
            splitViewAutosaveName: "",
            sidebarMigrationDefaultsKey: "orbit.test.sidebar.\(UUID().uuidString)",
            onOpenCommandPalette: {},
            onOpenSettings: {}
        )
        defer { controller.close() }

        let toolbar = try XCTUnwrap(controller.window?.toolbar)

        // 1. Collapsed resting state: zero Inspector tab strip clutter in toolbar.
        XCTAssertTrue(controller.inspectorSplitItem.isCollapsed)
        let collapsedIds = toolbar.items.map(\.itemIdentifier)
        XCTAssertFalse(collapsedIds.contains(MainWorkspaceWindowController.ToolbarID.inspectorTabStrip))

        // 2. Open two tabs and expand Inspector: unified 52pt Liquid Glass tab strip inserts
        //    strictly after `workbenchTrackingSeparator`, and top-right keeps ONLY `toggleInspector`.
        store.sidePanel.setActiveScope(hostId: "host_insp", agentId: "ag_insp")
        store.sidePanel.openTab(OrbitSidePanelTab(id: "review", kind: .review, title: "Review"))
        store.sidePanel.openTab(OrbitSidePanelTab(id: "files", kind: .files, title: "Files"))
        controller.applyInspectorCollapsed(false, animated: false)

        let expandedIds = toolbar.items.map(\.itemIdentifier)
        let sepIdx = try XCTUnwrap(expandedIds.firstIndex(of: MainWorkspaceWindowController.ToolbarID.workbenchTrackingSeparator))
        let stripIdx = try XCTUnwrap(expandedIds.firstIndex(of: MainWorkspaceWindowController.ToolbarID.inspectorTabStrip))
        let toggleIdx = try XCTUnwrap(expandedIds.firstIndex(of: MainWorkspaceWindowController.ToolbarID.toggleInspector))
        XCTAssertEqual(stripIdx, sepIdx + 1, "Liquid Glass tab strip must anchor immediately after workbenchTrackingSeparator")
        XCTAssertEqual(
            Array(expandedIds[(sepIdx + 1)...]),
            [
                MainWorkspaceWindowController.ToolbarID.inspectorTabStrip,
                .flexibleSpace,
                MainWorkspaceWindowController.ToolbarID.toggleInspector,
            ],
            "Right Inspector toolbar must stay ultra-clean with ONLY [tabStrip, flexibleSpace, toggleInspector]"
        )
        XCTAssertLessThan(stripIdx, toggleIdx)

        // Dynamic max-width guard respects the 64pt chrome budget (`[◫]` only) and never drops below 160pt.
        XCTAssertEqual(controller.resolvedInspectorTabStripMaxWidth(explicitInspectorWidth: 320), 256, accuracy: 0.5)
        XCTAssertEqual(controller.resolvedInspectorTabStripMaxWidth(explicitInspectorWidth: 520), 456, accuracy: 0.5)
        XCTAssertEqual(controller.resolvedInspectorTabStripMaxWidth(explicitInspectorWidth: 200), 160, accuracy: 0.5)

        // Pane[2] remains non-glass `.default` behavior (zero NSGlassEffectView washing out code/diffs).
        XCTAssertEqual(controller.inspectorSplitItem.behavior, .default)
        func containsGlassEffectView(_ view: NSView) -> Bool {
            if String(describing: type(of: view)).contains("GlassEffect") { return true }
            return view.subviews.contains(where: containsGlassEffectView)
        }
        let panes = controller.splitViewController.splitView.arrangedSubviews
        XCTAssertGreaterThanOrEqual(panes.count, 3)
        XCTAssertFalse(containsGlassEffectView(panes[2]))

        // 3. Closing every tab with `keepOpenWhenEmpty: true` returns cleanly to Launchpad home
        //    WITHOUT collapsing the Right Side Panel.
        store.sidePanel.closeTab(id: "files", keepOpenWhenEmpty: true)
        XCTAssertEqual(store.sidePanel.tabs.map(\.id), ["review"])
        XCTAssertTrue(store.sidePanel.isOpen)
        store.sidePanel.closeTab(id: "review", keepOpenWhenEmpty: true)
        XCTAssertTrue(store.sidePanel.tabs.isEmpty)
        XCTAssertTrue(store.sidePanel.isOpen, "Closing last workbench tab must keep Inspector open on Launchpad home")
        XCTAssertFalse(controller.inspectorSplitItem.isCollapsed)

        // 4. Collapsing Inspector cleanly removes the dynamic Inspector tab strip item.
        controller.applyInspectorCollapsed(true, animated: false)
        let recollapsedIds = toolbar.items.map(\.itemIdentifier)
        XCTAssertFalse(recollapsedIds.contains(MainWorkspaceWindowController.ToolbarID.inspectorTabStrip))
    }

    @MainActor
    func testInlineDiffPreviewInsideCollapsibleRegionFillsFull220ptWithUnclippedFooterAndZeroVoid() throws {
        var lines: [FfiDiffLine] = [
            FfiDiffLine(kind: .hunkHeader, oldLine: nil, newLine: nil, content: "@@ -5,18 +5,20 @@"),
            FfiDiffLine(kind: .context, oldLine: 5, newLine: 5, content: ""),
            FfiDiffLine(kind: .context, oldLine: 6, newLine: 6, content: "// MARK: - Orbital Quiet Precision Shared Inspector Chrome Primitives (`docs/design/side-panel.md`)"),
            FfiDiffLine(kind: .context, oldLine: 7, newLine: 7, content: ""),
        ]
        for idx in 0..<40 {
            lines.append(
                FfiDiffLine(
                    kind: idx % 2 == 0 ? .removed : .added,
                    oldLine: idx % 2 == 0 ? UInt32(8 + idx) : nil,
                    newLine: idx % 2 == 1 ? UInt32(8 + idx) : nil,
                    content: "let inspectorChromeLine_\(idx) = \"value_\(idx)\""
                )
            )
        }

        let rootView = VStack(alignment: .leading, spacing: 0) {
            OrbitMacCollapsibleRegion(isExpanded: true, resetIdentity: "diff-card-regression") {
                OrbitMacInlineDiffPreview(
                    lines: lines,
                    codeFontSize: 12,
                    highlightQuery: "",
                    onOpenDiffReview: {}
                )
                .equatable()
            }
        }
        .frame(width: 560, alignment: .topLeading)
        .environment(\.orbitPalette, .light)

        let win = NSWindow(
            contentRect: NSRect(x: 40, y: 40, width: 600, height: 420),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let host = NSHostingController(rootView: rootView)
        host.view.frame = NSRect(x: 0, y: 0, width: 600, height: 420)
        win.contentView = host.view
        win.orderFrontRegardless()
        host.view.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        host.view.layoutSubtreeIfNeeded()

        func findNestedScrollView(in view: NSView) -> OrbitNestedDisclosureNSScrollView? {
            if let sv = view as? OrbitNestedDisclosureNSScrollView { return sv }
            for sub in view.subviews {
                if let found = findNestedScrollView(in: sub) { return found }
            }
            return nil
        }

        let scrollView = try XCTUnwrap(findNestedScrollView(in: host.view))
        XCTAssertEqual(
            scrollView.frame.height,
            220,
            accuracy: 1.5,
            "Tall inline diff scroll box inside OrbitMacCollapsibleRegion must fill full 220pt instead of collapsing to ~82pt (VStack 245.5/3 sub-proposal bug)"
        )
        XCTAssertTrue(scrollView.clipsToBounds, "Nested scroll view must clip to bounds so diff rows never bleed into footer")
        XCTAssertTrue(scrollView.allowsVerticalScroll)

        let totalFit = host.sizeThatFits(in: CGSize(width: 560, height: 1000))
        XCTAssertGreaterThanOrEqual(totalFit.height, 244, "220pt scroll box + hairline + 26pt footer must measure >= 244pt")
        XCTAssertLessThanOrEqual(totalFit.height, 265, "Collapsible region must have 0pt trailing empty void below diff card")
        win.orderOut(nil)
    }

    func testUnifiedConversationDockMetricsAlignMainStageAndCompactFloatingSurfaces() {
        // Main Stage preserves exact 112pt floor + 30pt clearance + 36pt streaming cushion.
        XCTAssertEqual(
            OrbitMacConversationDockMetrics.bottomSpacerHeight(
                compactMode: false,
                hasFloatingBottomDock: false,
                bottomDockInset: 118,
                isLastTurnStreamingWithoutFooter: false
            ),
            148
        )
        XCTAssertEqual(
            OrbitMacConversationDockMetrics.bottomSpacerHeight(
                compactMode: false,
                hasFloatingBottomDock: false,
                bottomDockInset: 118,
                isLastTurnStreamingWithoutFooter: true
            ),
            184
        )
        XCTAssertEqual(
            OrbitMacConversationDockMetrics.jumpToLatestBottomInset(
                compactMode: false,
                hasFloatingBottomDock: false,
                bottomDockInset: 118
            ),
            130
        )

        // Compact surfaces hosted in OrbitMacConversationSurface (Subagent, Peer, /btw) dynamically
        // track measured floating dock height for both bottom spacer and Jump-to-Latest pill.
        XCTAssertEqual(
            OrbitMacConversationDockMetrics.bottomSpacerHeight(
                compactMode: true,
                hasFloatingBottomDock: true,
                bottomDockInset: 46,
                isLastTurnStreamingWithoutFooter: false
            ),
            76
        )
        XCTAssertEqual(
            OrbitMacConversationDockMetrics.bottomSpacerHeight(
                compactMode: true,
                hasFloatingBottomDock: true,
                bottomDockInset: 140,
                isLastTurnStreamingWithoutFooter: false
            ),
            162
        )
        XCTAssertEqual(
            OrbitMacConversationDockMetrics.jumpToLatestBottomInset(
                compactMode: true,
                hasFloatingBottomDock: true,
                bottomDockInset: 140
            ),
            150
        )

        // Legacy non-floating compact fallback preserves 24pt spacer and 16pt jump inset.
        XCTAssertEqual(
            OrbitMacConversationDockMetrics.bottomSpacerHeight(
                compactMode: true,
                hasFloatingBottomDock: false,
                bottomDockInset: 140,
                isLastTurnStreamingWithoutFooter: false
            ),
            24
        )
        XCTAssertEqual(
            OrbitMacConversationDockMetrics.jumpToLatestBottomInset(
                compactMode: true,
                hasFloatingBottomDock: false,
                bottomDockInset: 140
            ),
            16
        )
    }

    func testSideQuestionTurnProjectionPreservesStableIdsAndProjectsStageStepGroups() {
        let user1 = OrbitSideQuestionMessage(id: "u1", isUser: true, text: "Where is ScrollView observer?")
        let assistant1 = OrbitSideQuestionMessage(
            id: "a1",
            isUser: false,
            text: "It lives in `OrbitStageScrollObserver.swift`.",
            entryId: "entry-1",
            steps: [
                OrbitSideQuestionTraceStep(id: "s0", kind: "thinking", label: "Locating observer", detail: "Inspecting Stage/Conversation"),
            ]
        )
        let user2 = OrbitSideQuestionMessage(id: "u2", isUser: true, text: "Can it edit files?")
        let liveTrace: [OrbitSideQuestionTraceStep] = [
            OrbitSideQuestionTraceStep(id: "t1", kind: "thinking", label: "Checking policy", detail: "Read-only sandbox"),
            OrbitSideQuestionTraceStep(id: "t2", kind: "file_read", label: "Read file", detail: "Sources/Stage/OrbitStageScrollObserver.swift:42"),
            OrbitSideQuestionTraceStep(id: "t3", kind: "search", label: "Grep", detail: "OrbitMacScrollViewObserver"),
            OrbitSideQuestionTraceStep(id: "t4", kind: "shell", label: "Run check", detail: "git status", isRunning: true),
        ]

        // 1. In-flight turn before assistant message arrives attaches trace steps & keeps user2.id as turn id.
        let inFlightTurns = OrbitSideQuestionTurnProjection.buildTurns(
            messages: [user1, assistant1, user2],
            threadTraceSteps: liveTrace,
            isStreaming: true,
            threadWriteBlockedReason: nil,
            storageKey: "h1::ag1::default"
        )
        XCTAssertEqual(inFlightTurns.count, 2)
        XCTAssertEqual(inFlightTurns[0].id, "u1")
        XCTAssertFalse(inFlightTurns[0].isStreaming)
        if case let .userPrompt(seq, messageId, text, _, _, _, _, _, _) = inFlightTurns[0].userPromptItem {
            XCTAssertEqual(seq, 1)
            XCTAssertEqual(messageId, "u1")
            XCTAssertEqual(text, "Where is ScrollView observer?")
        } else {
            XCTFail("Expected userPromptItem for first /btw turn")
        }
        XCTAssertEqual(inFlightTurns[1].id, "u2")
        XCTAssertTrue(inFlightTurns[1].isStreaming)
        XCTAssertNil(inFlightTurns[1].assistantMessage)
        XCTAssertEqual(inFlightTurns[1].traceSteps, liveTrace)

        // 2. Once assistant reply arrives, turn id stays "u2" (zero SwiftUI identity churn) and
        //    entry-scoped write-blocked reason attaches directly to that turn.
        let assistant2 = OrbitSideQuestionMessage(
            id: "a2",
            isUser: false,
            text: "No, /btw is strictly read-only.",
            entryId: "entry-2"
        )
        let settledTurns = OrbitSideQuestionTurnProjection.buildTurns(
            messages: [user1, assistant1, user2, assistant2],
            threadTraceSteps: [],
            isStreaming: false,
            threadWriteBlockedReason: nil,
            storageKey: "h1::ag1::default",
            stepsByEntryId: ["entry-2": liveTrace],
            writeBlockedByEntryId: ["entry-2": "Write tool blocked in /btw"]
        )
        XCTAssertEqual(settledTurns.count, 2)
        XCTAssertEqual(settledTurns[1].id, "u2")
        XCTAssertFalse(settledTurns[1].isStreaming)
        XCTAssertEqual(settledTurns[1].traceSteps, liveTrace)
        XCTAssertEqual(settledTurns[1].writeBlockedReason, "Write tool blocked in /btw")
        XCTAssertEqual(settledTurns[1].promoteInitialPrompt, "Can it edit files?")

        // 3. Step group projection maps thinking + file_read (with openPath/line) + search + shell.
        let projected = OrbitSideQuestionTurnProjection.projectStepGroup(
            steps: liveTrace,
            turnIndex: 1,
            isStreaming: true
        )
        XCTAssertEqual(projected.items.count, 4)
        XCTAssertEqual(projected.summary.counts.thoughtCount, 1)
        XCTAssertEqual(projected.summary.counts.readFileCount, 1)
        XCTAssertEqual(projected.summary.counts.searchCount, 1)
        XCTAssertEqual(projected.summary.counts.commandCount, 1)
        XCTAssertEqual(projected.summary.counts.actionSteps, 3)
        XCTAssertEqual(projected.summary.counts.totalSteps, 4)
        XCTAssertEqual(projected.summary.liveLabel, "Run check")
        XCTAssertFalse(projected.hasError)
        if case let .toolCall(_, _, _, _, _, .fileRead(path, startLine, _), descriptor, _, _) = projected.items[1] {
            XCTAssertEqual(path, "Sources/Stage/OrbitStageScrollObserver.swift")
            XCTAssertEqual(startLine, 42)
            XCTAssertEqual(descriptor?.openPath, "Sources/Stage/OrbitStageScrollObserver.swift")
            XCTAssertEqual(descriptor?.iconKind, .fileRead)
        } else {
            XCTFail("Expected second projected trace step to map to .fileRead toolCall")
        }

        // 4. Content revision mutates deterministically as assistant reply streams.
        let revBefore = OrbitSideQuestionTurnProjection.contentRevision(turns: inFlightTurns, isStreaming: true)
        let revAfter = OrbitSideQuestionTurnProjection.contentRevision(turns: settledTurns, isStreaming: false)
        XCTAssertNotEqual(revBefore, revAfter)
    }

    @MainActor
    func testScopedComposerDraftStoreIsolatesDraftsHistoryAndHasTextFlips() {
        let store = OrbitMacScopedComposerDraftStore(scopeKey: "h1::sub-1")
        XCTAssertFalse(store.hasNonWhitespaceText)

        store.text = "   \n  "
        XCTAssertFalse(store.hasNonWhitespaceText)

        store.text = "Check the diff"
        XCTAssertTrue(store.hasNonWhitespaceText)

        // Switching to another subagent/thread preserves the prior draft cleanly.
        store.switchScope(to: "h1::sub-2")
        XCTAssertEqual(store.text, "")
        XCTAssertFalse(store.hasNonWhitespaceText)

        store.text = "Second agent prompt"
        XCTAssertTrue(store.hasNonWhitespaceText)

        // Switching back restores sub-1 draft intact.
        store.switchScope(to: "h1::sub-1")
        XCTAssertEqual(store.text, "Check the diff")
        XCTAssertTrue(store.hasNonWhitespaceText)

        // Submitting clears text/draft and appends to per-scope prompt history.
        store.recordSubmittedPrompt("Check the diff")
        XCTAssertEqual(store.text, "")
        XCTAssertFalse(store.hasNonWhitespaceText)

        store.recordSubmittedPrompt("Run unit tests")
        XCTAssertEqual(store.navigateHistory(delta: -1), "Run unit tests")
        XCTAssertEqual(store.navigateHistory(delta: -1), "Check the diff")
        XCTAssertNil(store.navigateHistory(delta: -1))
        XCTAssertEqual(store.navigateHistory(delta: 1), "Run unit tests")
        XCTAssertEqual(store.navigateHistory(delta: 1), "")

        // Persisted restore override (used by /btw thread drafts) takes precedence on scope switch.
        store.switchScope(to: "btw::h1::ag1::default", persistedRestore: "Saved btw draft")
        XCTAssertEqual(store.text, "Saved btw draft")
        XCTAssertTrue(store.hasNonWhitespaceText)
    }

    @MainActor
    func testRemoteHomeBackgroundTaskLogOpenNeverStallsOnAutofs() async throws {
        // 1. macOS `autofs` mount roots (`/home`, `/net`, `/Network`) and Linux virtual roots
        //    must NEVER be probed via local `resolvingSymlinksInPath()` / `FileManager`.
        XCTAssertTrue(OrbitInspectorTabScopeContext.isUnsafeLocalFilesystemProbePath("/home"))
        XCTAssertTrue(OrbitInspectorTabScopeContext.isUnsafeLocalFilesystemProbePath("/home/ec2-user/.gemini/tasks/task-45.log"))
        XCTAssertTrue(OrbitInspectorTabScopeContext.isUnsafeLocalFilesystemProbePath("/System/Volumes/Data/home/ec2-user/repo"))
        XCTAssertTrue(OrbitInspectorTabScopeContext.isUnsafeLocalFilesystemProbePath("/net/server/share"))
        XCTAssertTrue(OrbitInspectorTabScopeContext.isUnsafeLocalFilesystemProbePath("/root/.orbit/log"))
        XCTAssertFalse(OrbitInspectorTabScopeContext.isUnsafeLocalFilesystemProbePath("/Users/jess/Code/orbit"))
        XCTAssertFalse(OrbitInspectorTabScopeContext.isUnsafeLocalFilesystemProbePath("/tmp/orbit-test"))
        XCTAssertFalse(OrbitInspectorTabScopeContext.isUnsafeLocalFilesystemProbePath("src/main.rs"))

        // 2. Zero-syscall lexical normalization still matches `/tmp` <-> `/private/tmp` aliases.
        XCTAssertEqual(
            OrbitInspectorTabScopeContext.normalizeWorkspaceRelativePath(
                "/private/tmp/orbit-demo/src/app.swift",
                cwd: "/tmp/orbit-demo",
                allowLocalSymlinkResolution: false
            ),
            "src/app.swift"
        )
        XCTAssertEqual(
            OrbitInspectorTabScopeContext.normalizeWorkspaceRelativePath(
                "/tmp/orbit-demo/src/app.swift",
                cwd: "/private/tmp/orbit-demo",
                allowLocalSymlinkResolution: false
            ),
            "src/app.swift"
        )

        // 3. Repeated path matching on remote Linux `/home/ec2-user/...` background task logs
        //    outside `cwd` must stay sub-millisecond (even if `allowLocalSymlinkResolution: true`).
        let remoteHostId = "host_remote_linux"
        let remoteCwd = "/home/ec2-user/Code/agent/shop_jujugo"
        let logPath = "/home/ec2-user/.gemini/antigravity-cli/brain/7ca05297-c7b2-467d-bafb-38737851c5f1/.system_generated/tasks/task-45.log"
        let microStart = CFAbsoluteTimeGetCurrent()
        for idx in 0..<200 {
            let matched = OrbitInspectorTabScopeContext.pathsMatchWorkspaceFile(
                requestedPath: logPath,
                candidatePath: "src/module_\(idx)/handler.ts",
                cwd: remoteCwd,
                allowLocalSymlinkResolution: idx.isMultiple(of: 2)
            )
            XCTAssertFalse(matched)
        }
        let microElapsedMs = (CFAbsoluteTimeGetCurrent() - microStart) * 1000
        XCTAssertLessThan(
            microElapsedMs,
            100.0,
            "200 remote /home path matches must stay off macOS autofs VFS (took \(Int(microElapsedMs))ms)"
        )

        // 4. Full MainWorkspaceWindowController end-to-end: opening a remote `/home/ec2-user/.../task-45.log`
        //    background task log from Overview while Git Review holds 30 changed files must open and
        //    hydrate smoothly without a multi-second autofs freeze.
        let suite = "dev.orbit.macos.tests.bglog.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let rawContent = String(repeating: "2026-12-22 INFO building module...\r\n", count: 400)
        let store = OrbitMacAppStore()
        let prefs = OrbitMacWindowPreferences(defaults: defaults)
        prefs.isOverviewPanelOpen = true

        let scope = OrbitSessionScopeKey(hostId: remoteHostId, agentId: "ag_remote_bg")
        store.bootState = .ready
        store.isDraftNewSession = false
        store.fleet.selectedHostId = remoteHostId
        store.fleet.selectedAgentId = "ag_remote_bg"
        store.sidePanel.setActiveScope(hostId: remoteHostId, agentId: "ag_remote_bg")

        let changedFiles: [FfiGitFileEntry] = (0..<30).map { idx in
            FfiGitFileEntry(
                path: "src/module_\(idx)/handler.ts",
                status: "M",
                staged: false,
                untracked: false
            )
        }
        let reviewKey = OrbitMacWorkbenchDomainStore.gitReviewModeCacheKey(
            hostId: remoteHostId,
            cwd: remoteCwd,
            staged: false
        )
        store.workbench.gitReviewByModeKey[reviewKey] = FfiGitReview(
            revision: 1,
            hostId: remoteHostId,
            cwd: remoteCwd,
            isGitRepo: true,
            branch: "main",
            upstream: nil,
            ahead: 0,
            behind: 0,
            selectedPath: nil,
            statusReverifyPending: false,
            rawDiff: "",
            changedFiles: changedFiles,
            diffFiles: [],
            staged: false,
            diffRevision: 1,
            diffInFlight: false,
            statusRevision: 1
        )

        let stageStore = store.stagePool.store(for: scope)
        let bgTask = FfiSessionBackgroundTask(
            id: "bg_remote_1",
            kind: .shell,
            title: "Run integration build",
            subtitle: "Background task",
            status: .running,
            startedAtMs: 1_797_919_355_195,
            command: "npm run build",
            outputPreview: "Task logs are available at: file://\(logPath)",
            logPath: logPath
        )
        stageStore.applyFullStage(
            FfiAgentStage(
                revision: 1,
                hostId: remoteHostId,
                agent: nil,
                turns: [],
                pendingPermissions: [],
                pendingQuestions: [],
                sessionTurnDiffs: [],
                insights: FfiSessionInsights(
                    touchedFiles: [],
                    backgroundTasks: [bgTask],
                    subagents: [],
                    detectedLocalUrls: []
                ),
                latestSeq: 100
            )
        )
        store.activeStageStore = stageStore

        let ffiFile = FfiWorkspaceFile(
            hostId: remoteHostId,
            cwd: remoteCwd,
            path: logPath,
            resolvedPath: logPath,
            language: "text",
            contentKind: "text",
            mimeType: "text/plain",
            content: rawContent,
            sizeBytes: UInt64(rawContent.utf8.count),
            truncated: false,
            etag: "etag_remote_45",
            mtimeUnixMs: 1_797_919_418_000,
            writable: false,
            lineEnding: "crlf",
            highlightedLines: [],
            markdownBlocks: [],
            offsetBytes: 0,
            nextOffsetBytes: UInt64(rawContent.utf8.count),
            etagMismatch: false,
            highlightTruncated: false
        )
        let cacheKey = OrbitMacAppStore.filePreviewCacheKey(
            hostId: remoteHostId,
            cwd: remoteCwd,
            path: logPath
        )

        let controller = MainWorkspaceWindowController(
            store: store,
            preferences: prefs,
            isPrimaryWindow: false,
            windowAutosaveName: "",
            splitViewAutosaveName: "",
            sidebarMigrationDefaultsKey: "orbit.test.sidebar.\(UUID().uuidString)",
            onOpenCommandPalette: {},
            onOpenSettings: {}
        )
        defer { controller.close() }
        controller.window?.setFrame(NSRect(x: 100, y: 100, width: 1440, height: 880), display: true)
        controller.showWindow(nil)
        controller.window?.layoutIfNeeded()
        try await Task.sleep(nanoseconds: 120_000_000)

        let t0 = CFAbsoluteTimeGetCurrent()
        store.openInspectorTab(
            .fileViewer,
            title: OrbitPathLogic.basename(logPath),
            targetId: logPath,
            explicitHostId: remoteHostId,
            explicitCwd: remoteCwd,
            in: scope
        )
        try await Task.sleep(nanoseconds: 120_000_000)
        store.ui.cacheFilePreview(ffiFile, forKey: cacheKey)
        try await Task.sleep(nanoseconds: 250_000_000)
        controller.window?.layoutIfNeeded()
        controller.window?.displayIfNeeded()
        let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
        print("[REPRO-FIXED] Remote /home/ec2-user task log open + hydrate + layout took \(elapsedMs)ms (micro200=\(String(format: "%.2f", microElapsedMs))ms)")
        XCTAssertLessThan(
            elapsedMs,
            2_000,
            "Opening a remote /home background task log must never stall on macOS autofs (was 12,354ms before fix; took \(elapsedMs)ms)"
        )
        XCTAssertTrue(store.sidePanel.isActiveScopeOpen)
        XCTAssertTrue(controller.inspectorHostState.isVisible)
        XCTAssertEqual(store.sidePanel.activeTab?.kind, .fileViewer)
    }

    @MainActor
    func testReviewHorizontalScrollStickyChromeMetaFilterAndHeaderPolish() throws {
        // 1. Git plumbing meta filter hides redundant header noise while preserving meaningful notices.
        XCTAssertTrue(OrbitDiffMetaFilter.shouldHidePlumbingMetaLine(
            FfiDiffLine(kind: .meta, oldLine: nil, newLine: nil, content: "diff --git a/Foo.swift b/Foo.swift")
        ))
        XCTAssertTrue(OrbitDiffMetaFilter.shouldHidePlumbingMetaLine(
            FfiDiffLine(kind: .meta, oldLine: nil, newLine: nil, content: "index 8c05c6c4..c8e9c975 100644")
        ))
        XCTAssertTrue(OrbitDiffMetaFilter.shouldHidePlumbingMetaLine(
            FfiDiffLine(kind: .meta, oldLine: nil, newLine: nil, content: "--- a/Foo.swift")
        ))
        XCTAssertTrue(OrbitDiffMetaFilter.shouldHidePlumbingMetaLine(
            FfiDiffLine(kind: .meta, oldLine: nil, newLine: nil, content: "+++ b/Foo.swift")
        ))
        XCTAssertFalse(OrbitDiffMetaFilter.shouldHidePlumbingMetaLine(
            FfiDiffLine(kind: .meta, oldLine: nil, newLine: nil, content: "Binary files a/icon.png and b/icon.png differ")
        ))
        XCTAssertFalse(OrbitDiffMetaFilter.shouldHidePlumbingMetaLine(
            FfiDiffLine(kind: .meta, oldLine: nil, newLine: nil, content: "rename from old/Foo.swift")
        ))
        XCTAssertFalse(OrbitDiffMetaFilter.shouldHidePlumbingMetaLine(
            FfiDiffLine(kind: .meta, oldLine: nil, newLine: nil, content: "\\ No newline at end of file")
        ))
        XCTAssertFalse(OrbitDiffMetaFilter.shouldHidePlumbingMetaLine(
            FfiDiffLine(kind: .added, oldLine: nil, newLine: 1, content: "--- not a meta line")
        ))

        // 2. Two-tone hunk header split formatter preserves range token and optional symbol context.
        let withCtx = OrbitDiffHunkHeaderFormatter.splitHeader("@@ -15,9 +15,11 @@ extension OrbitMacCodeEditorView {")
        XCTAssertEqual(withCtx.range, "@@ -15,9 +15,11 @@")
        XCTAssertEqual(withCtx.context, "extension OrbitMacCodeEditorView {")
        let bare = OrbitDiffHunkHeaderFormatter.splitHeader("@@ -1,3 +1,4 @@")
        XCTAssertEqual(bare.range, "@@ -1,3 +1,4 @@")
        XCTAssertNil(bare.context)

        // 3. Dynamic gutter metrics adapt to file line-number magnitude and stay compact (< 100pt for 3-digit files).
        let g2 = OrbitNativeDiffGutterMetrics.compute(maxLineNumber: 42)
        let g3 = OrbitNativeDiffGutterMetrics.compute(maxLineNumber: 420)
        let g4 = OrbitNativeDiffGutterMetrics.compute(maxLineNumber: 4_200)
        let g5 = OrbitNativeDiffGutterMetrics.compute(maxLineNumber: 12_000)
        XCTAssertLessThan(g2.codeX, g3.codeX)
        XCTAssertLessThan(g3.codeX, g4.codeX)
        XCTAssertLessThan(g4.codeX, g5.codeX)
        XCTAssertLessThan(g3.codeX, 100, "3-digit diff gutter must remain compact instead of old fixed 108pt+")

        // 4. Real AppKit NSTableView horizontal scrolling + sticky gutter + viewport-pinned hunk & hover bars.
        let renderCache = OrbitReviewDiffRenderCache()
        let longCode = "let extremelyLongExpression = OrbitInspectorTabScopeContext.normalizeWorkspaceRelativePath(documentBox.activePath, cwd: activeCwd, allowLocalSymlinkResolution: isLocal) // trailing comment for wide horizontal scroll"
        let lines: [FfiDiffLine] = [
            FfiDiffLine(kind: .hunkHeader, oldLine: nil, newLine: nil, content: "@@ -15,3 +15,4 @@ extension OrbitMacCodeEditorView {"),
            FfiDiffLine(kind: .context, oldLine: 15, newLine: 15, content: "    draftSyncTask?.cancel()"),
            FfiDiffLine(kind: .added, oldLine: nil, newLine: 16, content: longCode),
        ]
        let parsedHunks = OrbitGitPatch.extractFileHunks(lines: OrbitReviewAdapters.toGitDiffLines(lines))
        let hunk0 = try XCTUnwrap(parsedHunks[0])

        func buildRows() -> [OrbitNativeDiffTableRow] {
            lines.enumerated().map { idx, line in
                if line.kind == .hunkHeader {
                    return .hunkHeader(
                        id: "hunk-\(idx)",
                        anchorId: "u::Editor.swift::\(idx)",
                        hunk: hunk0,
                        headerText: line.content,
                        canMutate: true,
                        isStaged: false,
                        isMutating: false
                    )
                } else {
                    let attr = renderCache.styledNSAttributedLine(
                        fileCacheKey: "wide-test",
                        lineIndex: idx,
                        line: line,
                        fileExtension: "swift",
                        prefix: "",
                        intralineSpans: [],
                        findMatches: [],
                        activeFindMatchId: nil,
                        codeFontSize: 12,
                        palette: .light
                    )
                    return .codeLine(
                        id: "line-\(idx)",
                        anchorId: "u::Editor.swift::\(idx)",
                        lineIndex: idx,
                        line: line,
                        prefix: line.kind == .added ? "+" : " ",
                        attributed: attr,
                        isSelectedForComment: false,
                        isActiveFindMatch: false,
                        isExpandedContext: false
                    )
                }
            }
        }

        let rows = buildRows()
        let win = NSWindow(
            contentRect: NSRect(x: 60, y: 60, width: 480, height: 320),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let host = NSHostingView(
            rootView: OrbitMacNativeUnifiedDiffTableView(
                filePath: "Editor.swift",
                rows: rows,
                reloadToken: 1,
                codeFontSize: 12,
                wrapLines: false,
                maxLineChars: 40, // Intentionally stale/small to prove real NSAttributedString measurement wins!
                palette: .light,
                scrollTarget: nil,
                onRowAction: { _ in },
                onExpandGap: { _, _, _ in },
                onHunkAction: { _, _ in }
            )
            .frame(width: 480, height: 320)
        )
        host.frame = NSRect(x: 0, y: 0, width: 480, height: 320)
        win.contentView = host
        win.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        func findDiffTable(in root: NSView) -> OrbitNativeDiffNSTableView? {
            if let tv = root as? OrbitNativeDiffNSTableView { return tv }
            for sub in root.subviews {
                if let found = findDiffTable(in: sub) { return found }
            }
            return nil
        }

        let tableView = try XCTUnwrap(findDiffTable(in: host))
        let scrollView = try XCTUnwrap(tableView.enclosingScrollView)
        XCTAssertTrue(scrollView.hasHorizontalScroller, "Unwrapped wide diff must enable horizontal scrolling")
        XCTAssertGreaterThan(
            tableView.frame.width,
            900,
            "Table width must expand to measured NSAttributedString width of long lines, not stay stuck at viewport/stale maxChars"
        )

        // Scroll horizontally by 180pt and confirm sticky gutter + viewport-pinned hunk & hover bars
        // track `scrollX` SYNCHRONOUSLY inside `setBoundsOrigin` (ZERO RunLoop / 1-frame lag!).
        let clipView = scrollView.contentView
        XCTAssertTrue(clipView is OrbitNativeDiffSyncClipView, "Diff scroll view must use synchronous clip view")
        XCTAssertFalse(OrbitNativeDiffSyncClipView.isCompatibleWithResponsiveScrolling)
        XCTAssertFalse(OrbitNativeDiffNSTableView.isCompatibleWithResponsiveScrolling)

        let hunkCell = try XCTUnwrap(tableView.view(atColumn: 0, row: 0, makeIfNecessary: true) as? OrbitNativeDiffHunkHeaderCellView)
        let codeCell = try XCTUnwrap(tableView.view(atColumn: 0, row: 2, makeIfNecessary: true) as? OrbitNativeDiffCodeCellView)

        clipView.setBoundsOrigin(NSPoint(x: 180.5, y: 0))
        scrollView.reflectScrolledClipView(clipView)
        // AppKit pixel-aligns `setBoundsOrigin` to the window's backingScaleFactor (180.5 on 2x Retina,
        // 181.0 on 1x headless CI displays). Assert IMMEDIATELY without pumping RunLoop.main against
        // the clipView's actual bounds origin — proves 0-frame same-CATransaction pinning!
        let actualScrollX = clipView.bounds.origin.x
        XCTAssertEqual(actualScrollX, 180.5, accuracy: 0.51, "Clip view must scroll to pixel-aligned target X")
        XCTAssertEqual(codeCell.stickyGutterOriginXForTest, actualScrollX, accuracy: 0.01, "Left gutter must pin synchronously at exact clipView scrollX with zero 1-frame lag")
        XCTAssertGreaterThanOrEqual(codeCell.hoverBarFrameForTest.minX, actualScrollX)
        XCTAssertLessThanOrEqual(codeCell.hoverBarFrameForTest.maxX, actualScrollX + 480 + 1, "Row hover actions must stay inside visible viewport")

        XCTAssertEqual(hunkCell.viewportBarFrameForTest.minX, actualScrollX, accuracy: 0.01, "Hunk header bar must pin synchronously at exact clipView scrollX")
        XCTAssertEqual(hunkCell.viewportBarFrameForTest.width, 480, accuracy: 2.0, "Hunk header bar must match viewport width")
        XCTAssertGreaterThan(hunkCell.primaryActionButtonFrameInCellForTest.width, 20)
        XCTAssertLessThanOrEqual(
            hunkCell.primaryActionButtonFrameInCellForTest.maxX,
            actualScrollX + 480,
            "Hunk Stage/Discard buttons must NEVER get pushed off-screen past the viewport right edge"
        )

        // Toggle `wrapLines = true`: horizontal scroller disables, column fits viewport, and scrollX resets to 0.
        host.rootView = OrbitMacNativeUnifiedDiffTableView(
            filePath: "Editor.swift",
            rows: rows,
            reloadToken: 2,
            codeFontSize: 12,
            wrapLines: true,
            maxLineChars: longCode.count,
            palette: .light,
            scrollTarget: nil,
            onRowAction: { _ in },
            onExpandGap: { _, _, _ in },
            onHunkAction: { _, _ in }
        )
        .frame(width: 480, height: 320)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertFalse(scrollView.hasHorizontalScroller, "Wrapped mode must disable horizontal scroller")
        XCTAssertLessThanOrEqual(tableView.frame.width, 482, "Wrapped table must fit within viewport width")
        XCTAssertEqual(clipView.bounds.origin.x, 0, accuracy: 1.0, "Enabling wrap must reset horizontal scroll offset")
        win.orderOut(nil)

        // 5. Header capsule action button never wraps vertically (regression guard for crushed `暂\n存` text).
        let pillHost = NSHostingView(
            rootView: OrbitReviewHeaderCapsuleButton(
                title: "暂存",
                palette: .light,
                action: {}
            )
        )
        pillHost.layoutSubtreeIfNeeded()
        XCTAssertEqual(pillHost.fittingSize.height, 22, accuracy: 1.0, "Header capsule action button must stay strictly single-line 22pt tall")
        XCTAssertGreaterThanOrEqual(pillHost.fittingSize.width, 36, "Header capsule button must never crush horizontally below label width")
    }

    @MainActor
    func testTerminalHumanReadableTabTitleLogicAndCleanBeamCursor() {
        // 1. Generic internal labels ("Orbit PTY", "Shell 1") yield to workspace folder basename or live OSC title.
        XCTAssertTrue(OrbitTerminalTabDisplayLogic.isGenericTitle("Orbit PTY"))
        XCTAssertTrue(OrbitTerminalTabDisplayLogic.isGenericTitle("Shell 1"))
        XCTAssertTrue(OrbitTerminalTabDisplayLogic.isGenericTitle(""))
        XCTAssertFalse(OrbitTerminalTabDisplayLogic.isGenericTitle("Backend Dev"))

        XCTAssertEqual(
            OrbitTerminalTabDisplayLogic.displayTitle(
                tabTitle: "Orbit PTY",
                liveWindowTitle: nil,
                cwd: "/Users/jess/Code/orbit",
                slot: 1,
                isCustomRenamed: false
            ),
            "orbit"
        )
        XCTAssertEqual(
            OrbitTerminalTabDisplayLogic.displayTitle(
                tabTitle: "Orbit PTY",
                liveWindowTitle: "jess@MacBook: ~/Code/orbit",
                cwd: "/Users/jess/Code/orbit",
                slot: 1,
                isCustomRenamed: false
            ),
            "orbit"
        )
        XCTAssertEqual(
            OrbitTerminalTabDisplayLogic.displayTitle(
                tabTitle: "Orbit PTY",
                liveWindowTitle: "cargo test",
                cwd: "/Users/jess/Code/orbit",
                slot: 1,
                isCustomRenamed: false
            ),
            "cargo test"
        )
        XCTAssertEqual(
            OrbitTerminalTabDisplayLogic.displayTitle(
                tabTitle: "My Server",
                liveWindowTitle: "cargo test",
                cwd: "/Users/jess/Code/orbit",
                slot: 1,
                isCustomRenamed: true
            ),
            "My Server"
        )

        // 2. Duplicate tabs disambiguate cleanly ONLY when 2+ tabs share the same label.
        let t1 = OrbitMacTerminalTabItem(hostId: "h1", terminalId: "term_1", slot: 1, title: "Orbit PTY", cwd: "/Users/jess/Code/orbit")
        let t2 = OrbitMacTerminalTabItem(hostId: "h1", terminalId: "term_2", slot: 2, title: "Orbit PTY", cwd: "/Users/jess/Code/orbit")
        let t3 = OrbitMacTerminalTabItem(hostId: "h1", terminalId: "term_3", slot: 3, title: "Orbit PTY", cwd: "/Users/jess/Code/docs")
        let singleDup = OrbitTerminalTabDisplayLogic.duplicateIndicesByTabId(tabs: [t1], liveTitlesByTabId: [:], customRenamedIds: [])
        XCTAssertTrue(singleDup.isEmpty, "Single tab must never get a noisy numeric suffix")
        let multiDup = OrbitTerminalTabDisplayLogic.duplicateIndicesByTabId(tabs: [t1, t2, t3], liveTitlesByTabId: [:], customRenamedIds: [])
        XCTAssertNil(multiDup[t1.id])
        XCTAssertEqual(multiDup[t2.id], 2)
        XCTAssertNil(multiDup[t3.id])

        // 3. Terminal cursor renders as a crisp 2pt vertical beam (1.5pt unfocused), never a muddy double block+bar.
        let cell = NSRect(x: 42, y: 12, width: 8.0, height: 18.0)
        let focusedBeam = OrbitPtyFallbackTextView.cursorBeamRect(for: cell, isFocused: true)
        XCTAssertEqual(focusedBeam.minX, 42, accuracy: 0.01)
        XCTAssertEqual(focusedBeam.width, 2.0, accuracy: 0.01)
        XCTAssertEqual(focusedBeam.minY, 13, accuracy: 0.01)
        XCTAssertEqual(focusedBeam.height, 16, accuracy: 0.01)

        let unfocusedBeam = OrbitPtyFallbackTextView.cursorBeamRect(for: cell, isFocused: false)
        XCTAssertEqual(unfocusedBeam.width, 1.5, accuracy: 0.01)

        // 4. Native macOS Picture-in-Picture pop-out icons resolve cleanly.
        XCTAssertNotNil(NSImage(systemSymbolName: "pip.enter", accessibilityDescription: nil))
        XCTAssertNotNil(NSImage(systemSymbolName: "pip.exit", accessibilityDescription: nil))
    }

    @MainActor
    func testComposerPermissionModeMenuAlwaysShowsFullLabelAndChevron() {
        for mode in OrbitMacComposerLogic.standardPermissionModes {
            let menuView = OrbitMacComposerPermissionModeMenu(
                activeMode: mode,
                effectiveProvider: .claudeCode,
                onSelectMode: { _ in }
            )
            .environment(\.orbitPalette, .light)

            let host = NSHostingView(rootView: menuView)
            host.layoutSubtreeIfNeeded()
            let size = host.fittingSize
            XCTAssertGreaterThan(
                size.width,
                56,
                "Permission mode menu for '\(OrbitMacComposerLogic.permissionModeLabel(mode))' must render icon + visible text label (got width=\(size.width), collapsed icon-only would be <= 32pt)"
            )
            XCTAssertGreaterThanOrEqual(size.height, 14)
            XCTAssertLessThanOrEqual(size.height, 30)
        }
    }

    @MainActor
    func testTurnChangesDeliverableCardDiffStatAndLayout() {
        // 1. Proportional 5-block diffstat math across small, balanced, skewed, and empty edits.
        XCTAssertEqual(
            OrbitTurnDiffCardLogic.diffStatBlocks(additions: 35, deletions: 24),
            OrbitTurnDiffStatBlocks(added: 3, removed: 2, neutral: 0)
        )
        XCTAssertEqual(
            OrbitTurnDiffCardLogic.diffStatBlocks(additions: 100, deletions: 2),
            OrbitTurnDiffStatBlocks(added: 4, removed: 1, neutral: 0)
        )
        XCTAssertEqual(
            OrbitTurnDiffCardLogic.diffStatBlocks(additions: 50, deletions: 0),
            OrbitTurnDiffStatBlocks(added: 5, removed: 0, neutral: 0)
        )
        XCTAssertEqual(
            OrbitTurnDiffCardLogic.diffStatBlocks(additions: 2, deletions: 1),
            OrbitTurnDiffStatBlocks(added: 2, removed: 1, neutral: 2)
        )
        XCTAssertEqual(
            OrbitTurnDiffCardLogic.diffStatBlocks(additions: 0, deletions: 0),
            OrbitTurnDiffStatBlocks(added: 0, removed: 0, neutral: 5)
        )

        // 2. Display path splits workspace-relative path into crisp basename + optional parent dir.
        let nested = OrbitTurnDiffCardLogic.splitDisplayPath(
            "/Users/jess/Code/orbit/apps/macos/Sources/Composer/OrbitMacUnifiedComposerShell.swift",
            cwd: "/Users/jess/Code/orbit"
        )
        XCTAssertEqual(nested.basename, "OrbitMacUnifiedComposerShell.swift")
        XCTAssertEqual(nested.parentDir, "apps/macos/Sources/Composer")

        let rootFile = OrbitTurnDiffCardLogic.splitDisplayPath(
            "/Users/jess/Code/orbit/README.md",
            cwd: "/Users/jess/Code/orbit"
        )
        XCTAssertEqual(rootFile.basename, "README.md")
        XCTAssertNil(rootFile.parentDir)

        // 3. Collapsed inline file summary helper & strictly local-host Finder path resolution.
        let singleDiff = [
            FfiTurnFileDiffSummary(path: "apps/macos/Sources/Stage/OrbitMacStageTurnView.swift", additions: 12, deletions: 3),
        ]
        let twoDiffs = [
            FfiTurnFileDiffSummary(path: "apps/macos/Sources/Composer/OrbitMacUnifiedComposerShell.swift", additions: 10, deletions: 22),
            FfiTurnFileDiffSummary(path: "apps/macos/Tests/OrbitMacTests.swift", additions: 25, deletions: 2),
        ]
        let fiveDiffs = (0..<5).map { idx in
            FfiTurnFileDiffSummary(path: "apps/macos/Sources/File\(idx).swift", additions: UInt32(idx + 3), deletions: 1)
        }
        XCTAssertNil(OrbitTurnDiffCardLogic.collapsedFilesSummary(diffs: singleDiff, cwd: "/Users/jess/Code/orbit"))
        XCTAssertEqual(
            OrbitTurnDiffCardLogic.collapsedFilesSummary(diffs: twoDiffs, cwd: "/Users/jess/Code/orbit"),
            "OrbitMacUnifiedComposerShell.swift, OrbitMacTests.swift"
        )
        XCTAssertEqual(
            OrbitTurnDiffCardLogic.collapsedFilesSummary(diffs: fiveDiffs, cwd: "/Users/jess/Code/orbit"),
            "File0.swift, +4"
        )
        XCTAssertEqual(
            OrbitTurnDiffCardLogic.resolveLocalFilesystemPath(
                rawPath: "apps/macos/Sources/File0.swift",
                cwd: "/Users/jess/Code/orbit",
                isLocalHost: true
            ),
            "/Users/jess/Code/orbit/apps/macos/Sources/File0.swift"
        )
        XCTAssertNil(
            OrbitTurnDiffCardLogic.resolveLocalFilesystemPath(
                rawPath: "apps/macos/Sources/File0.swift",
                cwd: "/Users/jess/Code/orbit",
                isLocalHost: false
            ),
            "Remote host paths must never resolve as local Finder targets"
        )

        // 4. Real NSHostingView native macOS Plan A sizing:
        //    - Single-file row collapses header + file into ONE 32pt native strip (zero duplication).
        //    - Multi-file rows default to ONE 32pt native disclosure strip (never ~160pt web cards).
        //    - Expanding reveals compact 27pt inset file rows with bounded scroll cap for large turns.
        let router = OrbitMacStageActionRouter()
        let singleHost = NSHostingView(
            rootView: OrbitMacTurnChangesBar(diffs: singleDiff, cwd: "/Users/jess/Code/orbit", router: router)
                .frame(width: 640)
                .environment(\.orbitPalette, .light)
        )
        singleHost.layoutSubtreeIfNeeded()
        XCTAssertEqual(singleHost.fittingSize.height, OrbitMacTurnChangesBar.compactRowHeight, accuracy: 2.0)

        let twoCollapsedHost = NSHostingView(
            rootView: OrbitMacTurnChangesBar(diffs: twoDiffs, cwd: "/Users/jess/Code/orbit", router: router)
                .frame(width: 640)
                .environment(\.orbitPalette, .light)
        )
        twoCollapsedHost.layoutSubtreeIfNeeded()
        XCTAssertEqual(twoCollapsedHost.fittingSize.height, OrbitMacTurnChangesBar.compactRowHeight, accuracy: 2.0)

        let fiveCollapsedHost = NSHostingView(
            rootView: OrbitMacTurnChangesBar(diffs: fiveDiffs, cwd: "/Users/jess/Code/orbit", router: router)
                .frame(width: 640)
                .environment(\.orbitPalette, .light)
        )
        fiveCollapsedHost.layoutSubtreeIfNeeded()
        XCTAssertEqual(fiveCollapsedHost.fittingSize.height, OrbitMacTurnChangesBar.compactRowHeight, accuracy: 2.0)

        let fiveExpandedHost = NSHostingView(
            rootView: OrbitMacTurnChangesBar(
                diffs: fiveDiffs,
                cwd: "/Users/jess/Code/orbit",
                router: router,
                initialExpanded: true
            )
            .frame(width: 640)
            .environment(\.orbitPalette, .light)
        )
        fiveExpandedHost.layoutSubtreeIfNeeded()
        // 32pt header + 0.5pt hairline + 8pt vertical inset + 5 * 27pt rows + 4pt spacing (~180pt).
        XCTAssertGreaterThanOrEqual(fiveExpandedHost.fittingSize.height, 170)
        XCTAssertLessThanOrEqual(fiveExpandedHost.fittingSize.height, 190)
    }

    @MainActor
    func testRelativeTimeNeverEmitsZeroMinutesAgoBetween45And59Seconds() {
        let baseMs: Int64 = 1_797_942_000_000
        let justNow = OrbitL10n.tr("just now")
        let oneMinAgo = OrbitL10n.fmt("%dm ago", 1)

        // Stage / user bubble relative time: 0..59s must stay "just now" / "刚刚", 60s -> "1m ago" / "1 分钟前".
        for sec in [0, 15, 44, 45, 52, 59] {
            let formatted = OrbitMacStageLogic.formatRelativeTime(
                timestampMs: baseMs,
                nowMs: baseMs + Int64(sec) * 1_000
            )
            XCTAssertEqual(formatted, justNow, "Delta \(sec)s must never render '0m ago' / '0 分钟前' (got '\(formatted)')")
        }
        XCTAssertEqual(
            OrbitMacStageLogic.formatRelativeTime(timestampMs: baseMs, nowMs: baseMs + 60_000),
            oneMinAgo
        )
        XCTAssertEqual(
            OrbitMacStageLogic.formatRelativeTime(timestampMs: baseMs, nowMs: baseMs + 119_000),
            oneMinAgo
        )

        // Sidebar compact relative time parity: 0..59s -> "now", 60s -> "1m" (never "0m").
        let epoch: TimeInterval = 1_797_942_000
        for sec in [0.0, 44.0, 45.0, 59.0] {
            XCTAssertEqual(
                OrbitMacSidebarPresentation.formatCompactRelativeTime(epochSec: epoch, nowEpochSec: epoch + sec),
                "now",
                "Sidebar delta \(sec)s must never render '0m'"
            )
        }
        XCTAssertEqual(
            OrbitMacSidebarPresentation.formatCompactRelativeTime(epochSec: epoch, nowEpochSec: epoch + 60.0),
            "1m"
        )
    }

    @MainActor
    func testToolbarToggleDotBadgePreservesNativeSymbolScaleAndGeometry() throws {
        let suite = "dev.orbit.macos.tests.toolbar.dot.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = OrbitMacAppStore()
        let prefs = OrbitMacWindowPreferences(defaults: defaults)
        prefs.isOverviewPanelOpen = false
        let controller = MainWorkspaceWindowController(
            store: store,
            preferences: prefs,
            isPrimaryWindow: false,
            windowAutosaveName: "",
            splitViewAutosaveName: "",
            sidebarMigrationDefaultsKey: "orbit.test.sidebar.\(UUID().uuidString)",
            onOpenCommandPalette: {},
            onOpenSettings: {}
        )
        defer { controller.close() }

        let window = try XCTUnwrap(controller.window)
        window.layoutIfNeeded()

        let overviewItem = try XCTUnwrap(controller.overviewToolbarItem)
        let inspectorItem = try XCTUnwrap(controller.inspectorToolbarItem)

        func findButton(in root: NSView, target: AnyObject, action: Selector) -> NSButton? {
            if let button = root as? NSButton, button.target === target, button.action == action {
                return button
            }
            for subview in root.subviews {
                if let match = findButton(in: subview, target: target, action: action) {
                    return match
                }
            }
            return nil
        }

        let rootView = try XCTUnwrap(window.contentView?.superview)
        let overviewButton = try XCTUnwrap(
            findButton(in: rootView, target: controller, action: #selector(MainWorkspaceWindowController.handleToggleOverviewToolbar(_:)))
        )
        let inspectorButton = try XCTUnwrap(
            findButton(in: rootView, target: controller, action: #selector(MainWorkspaceWindowController.handleToggleInspectorToolbar(_:)))
        )

        // Baseline without dots.
        store.cachedHiddenOverviewIndicatorTone = .none
        controller.refreshNativeToolbarToggleAppearance()
        window.layoutIfNeeded()

        let baselineOverviewImage = try XCTUnwrap(overviewItem.image)
        let baselineOverviewSize = baselineOverviewImage.size
        let baselineOverviewAlign = baselineOverviewImage.alignmentRect
        let baselineOverviewBtnFrame = overviewButton.frame
        let baselineOverviewImgRect = try XCTUnwrap(overviewButton.cell?.imageRect(forBounds: overviewButton.bounds))
        XCTAssertTrue(baselineOverviewImage.isTemplate)
        XCTAssertTrue(controller.overviewDotBadgeView == nil || controller.overviewDotBadgeView?.isHidden == true)

        let baselineInspectorImage = try XCTUnwrap(inspectorItem.image)
        let baselineInspectorSize = baselineInspectorImage.size
        let baselineInspectorBtnFrame = inspectorButton.frame
        let baselineInspectorImgRect = try XCTUnwrap(inspectorButton.cell?.imageRect(forBounds: inspectorButton.bounds))
        XCTAssertTrue(baselineInspectorImage.isTemplate)
        XCTAssertTrue(controller.inspectorDotBadgeView == nil || controller.inspectorDotBadgeView?.isHidden == true)

        // Show green running dot on Overview and unseen blue dot on Inspector.
        store.cachedHiddenOverviewIndicatorTone = .running
        store.sidePanel.setActiveScope(hostId: "host_dot", agentId: "ag_dot")
        store.sidePanel.openTab(OrbitSidePanelTab(id: "review", kind: .review, title: "Review"))
        store.sidePanel.setOpen(false)
        store.sidePanel.openTab(
            OrbitSidePanelTab(id: "files", kind: .files, title: "Files"),
            source: .auto,
            activate: false
        )
        XCTAssertFalse(store.sidePanel.unseenTabIDs.isEmpty)
        controller.refreshNativeToolbarToggleAppearance()
        window.layoutIfNeeded()

        let badgedOverviewImage = try XCTUnwrap(overviewItem.image)
        XCTAssertTrue(badgedOverviewImage.isTemplate)
        XCTAssertTrue(badgedOverviewImage === baselineOverviewImage)
        XCTAssertEqual(badgedOverviewImage.size, baselineOverviewSize)
        XCTAssertEqual(badgedOverviewImage.alignmentRect, baselineOverviewAlign)
        XCTAssertEqual(overviewButton.frame, baselineOverviewBtnFrame)
        XCTAssertEqual(overviewButton.cell?.imageRect(forBounds: overviewButton.bounds), baselineOverviewImgRect)

        let overviewDot = try XCTUnwrap(controller.overviewDotBadgeView)
        XCTAssertFalse(overviewDot.isHidden)
        XCTAssertTrue(overviewDot.superview === overviewButton)
        XCTAssertEqual(overviewDot.bounds.size, NSSize(width: 6, height: 6))
        XCTAssertNil(overviewDot.hitTest(NSPoint(x: 3, y: 3)))

        let badgedInspectorImage = try XCTUnwrap(inspectorItem.image)
        XCTAssertTrue(badgedInspectorImage.isTemplate)
        XCTAssertTrue(badgedInspectorImage === baselineInspectorImage)
        XCTAssertEqual(badgedInspectorImage.size, baselineInspectorSize)
        XCTAssertEqual(inspectorButton.frame, baselineInspectorBtnFrame)
        XCTAssertEqual(inspectorButton.cell?.imageRect(forBounds: inspectorButton.bounds), baselineInspectorImgRect)

        let inspectorDot = try XCTUnwrap(controller.inspectorDotBadgeView)
        XCTAssertFalse(inspectorDot.isHidden)
        XCTAssertTrue(inspectorDot.superview === inspectorButton)

        // Clearing dots hides overlays without touching the template SF Symbol.
        store.cachedHiddenOverviewIndicatorTone = .none
        store.sidePanel.markAllTabsSeen()
        controller.refreshNativeToolbarToggleAppearance()
        XCTAssertTrue(overviewDot.isHidden)
        XCTAssertTrue(inspectorDot.isHidden)
        XCTAssertTrue(overviewItem.image === baselineOverviewImage)
        XCTAssertTrue(inspectorItem.image === baselineInspectorImage)
    }

    @MainActor
    func testUnifiedLiveSwapDragMathSidebarBlocksAndInlineBridge() throws {
        // 1. Variable-size Plan-A live-swap math (e.g. expanded projects & variable-width tabs).
        let varSlots = OrbitLiveSwapMath.variableSlots(
            [("pA", 100), ("pB", 300), ("pC", 50)],
            spacing: 4
        )
        XCTAssertEqual(varSlots[0].origin, 0)
        XCTAssertEqual(varSlots[1].origin, 104)
        XCTAssertEqual(varSlots[2].origin, 408)
        XCTAssertEqual(OrbitLiveSwapMath.targetIndex(fromIndex: 0, delta: 154, slots: varSlots), 1)
        XCTAssertEqual(OrbitLiveSwapMath.neighborOffset(index: 1, fromIndex: 0, overIndex: 1, slots: varSlots), -104)
        XCTAssertEqual(OrbitLiveSwapMath.settleDelta(fromIndex: 0, targetIndex: 1, slots: varSlots), 304)
        XCTAssertEqual(OrbitLiveSwapMath.targetIndex(fromIndex: 1, delta: -52, slots: varSlots), 0)
        XCTAssertEqual(OrbitLiveSwapMath.neighborOffset(index: 0, fromIndex: 1, overIndex: 0, slots: varSlots), 304)
        XCTAssertEqual(OrbitLiveSwapMath.settleDelta(fromIndex: 1, targetIndex: 0, slots: varSlots), -104)
        XCTAssertEqual(OrbitLiveSwapMath.neighborOffset(index: 1, fromIndex: 2, overIndex: 1, slots: varSlots), 54)
        XCTAssertEqual(OrbitLiveSwapMath.settleDelta(fromIndex: 2, targetIndex: 1, slots: varSlots), -304)
        XCTAssertEqual(OrbitLiveSwapMath.clampDelta(-500, fromIndex: 0, slots: varSlots), 0)
        XCTAssertEqual(OrbitLiveSwapMath.clampDelta(999, fromIndex: 2, slots: varSlots), 0)

        // 2. Sidebar project block grouping, cross-scope hit test & optimistic reorder.
        let sizing = OrbitMacNativeSidebarSizing.resolve(
            rowSizeStyle: .medium,
            systemRowHeight: 32,
            isLiquidGlassMacOS: true
        )
        func makeProj(_ id: String, key: String) -> OrbitSidebarProjectHeaderModel {
            OrbitSidebarProjectHeaderModel(
                projectId: id,
                hostId: "h1",
                name: id,
                primaryCwd: "/\(id)",
                pinnedProjectId: nil,
                hostDisplayName: nil,
                hostConnectionState: nil,
                showHostName: false,
                isHostDisconnected: false,
                isCollapsed: false,
                collapsedHasSelectedChild: false,
                collapsedBadge: .none,
                isLocalHost: true,
                sshAlias: nil,
                isGitRepo: false,
                isOrganizing: false,
                organizeStatusMessage: nil,
                unclassifiedAgentIds: [],
                activeConversationCount: 1,
                runningConversationCount: 0,
                sortOrderKey: key,
                canReorder: true
            )
        }
        func makeWs(_ pid: String, _ wid: String) -> OrbitSidebarWorkspaceHeaderModel {
            OrbitSidebarWorkspaceHeaderModel(
                projectId: pid,
                workspaceId: wid,
                title: wid,
                peerCount: 1,
                leadingIndent: 0,
                isCollapsed: false,
                collapsedHasSelectedMember: false,
                hostId: "h1",
                cwd: "/\(pid)/\(wid)",
                gitBranch: nil,
                isWorktree: false,
                isCurated: false,
                isLocalHost: true,
                sshAlias: nil,
                hasConflict: false,
                signal: .idle,
                soleMemberSubtitle: nil,
                activeMemberCount: 1,
                runningMemberCount: 0,
                primaryAgentId: "aw1",
                isProjectGitRepo: false,
                scopeKey: "ws:\(wid)"
            )
        }
        func makeConv(_ tid: String, _ aid: String, section: OrbitSidebarConversationRowModel.SectionKind, pid: String, wid: String?, scope: String) -> OrbitSidebarConversationRowModel {
            OrbitSidebarConversationRowModel(
                threadKey: tid,
                hostId: "h1",
                agentId: aid,
                title: aid,
                contextLabel: nil,
                isPinned: section == .pinned,
                isSelected: false,
                isUnread: false,
                isRunning: false,
                isAlertOrActive: false,
                canQuickArchive: false,
                leftGlyph: .none,
                worktreeBranch: nil,
                updatedEpochSec: nil,
                leadingIndent: 0,
                projectId: pid,
                workspaceId: wid,
                scopeKey: scope,
                sectionKind: section,
                cwd: "/\(pid)",
                isWorktree: false,
                isProjectGitRepo: false,
                isSubagent: false,
                isRoutedConversation: false,
                isForegroundRunning: false,
                hasUnsentDraft: false,
                isKeyboardFocused: false,
                isGroupedChild: wid != nil,
                matchedTitleIndices: nil,
                tooltip: ""
            )
        }

        let rows: [OrbitSidebarFlatRow] = [
            .pinnedHeader(count: 2),
            .conversation(makeConv("pin_1", "a1", section: .pinned, pid: "p1", wid: nil, scope: "pin")),
            .conversation(makeConv("pin_2", "a2", section: .pinned, pid: "p1", wid: nil, scope: "pin")),
            .projectsHeader(projectCount: 2, hasFilterActive: false, anyProjectExpanded: true),
            .projectHeader(makeProj("p1", key: "k1")),
            .workspaceHeader(makeWs("p1", "w1")),
            .conversation(makeConv("t_ws", "aw1", section: .workspace, pid: "p1", wid: "w1", scope: "ws:w1")),
            .conversation(makeConv("t_u1", "au1", section: .unclassified, pid: "p1", wid: nil, scope: "proj:p1")),
            .projectHeader(makeProj("p2", key: "k2")),
            .conversation(makeConv("t_p2", "ap2", section: .unclassified, pid: "p2", wid: nil, scope: "proj:p2")),
        ]
        let blocks = OrbitMacSidebarDragGeometry.projectBlockSlots(rows: rows, sizing: sizing)
        XCTAssertEqual(blocks.slots.map(\.id), ["p1", "p2"])
        XCTAssertEqual(blocks.rowIdsByProjectId["p1"]?.count, 4)
        XCTAssertEqual(blocks.rowIdsByProjectId["p2"]?.count, 2)
        XCTAssertGreaterThan(blocks.slots[0].size, blocks.slots[1].size)

        // Cross-scope target: unclassified conversation hovered over workspace header highlights workspace.
        let allSlots = OrbitMacSidebarDragGeometry.rowSlots(rows: rows, sizing: sizing)
        let wsSlot = allSlots[5]
        let unclassifiedSource = makeConv("t_u1", "au1", section: .unclassified, pid: "p1", wid: nil, scope: "proj:p1")
        let crossToWs = try XCTUnwrap(OrbitMacSidebarDragGeometry.resolveCrossScopeTarget(
            source: unclassifiedSource,
            pointerY: wsSlot.mid,
            rows: rows,
            allSlots: allSlots
        ))
        XCTAssertEqual(crossToWs.kind, OrbitSidebarCrossScopeTarget.Kind.workspace(workspaceId: "w1"))
        XCTAssertEqual(crossToWs.highlightRowId, rows[5].id)

        // Optimistic pinned & project reorder preserves contiguous blocks without dropping rows.
        let optimistic = OrbitMacSidebarDragGeometry.applyOptimisticOrder(
            rows: rows,
            pinnedThreadKeys: ["pin_2", "pin_1"],
            projectIds: ["p2", "p1"]
        )
        XCTAssertEqual(optimistic[1].id, "pin_2")
        XCTAssertEqual(optimistic[2].id, "pin_1")
        XCTAssertEqual(optimistic[4].id, "__orbit_proj__::p2")
        XCTAssertEqual(optimistic[6].id, "__orbit_proj__::p1")
        XCTAssertEqual(optimistic.count, rows.count)

        // 3. Inline drag bridge tracks window-Y delta cleanly, skips onSelect after drag, and respects cancel.
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 240), styleMask: [.titled], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        defer { win.close() }
        let bridgeView = OrbitMacSidebarClickDragNSView(frame: NSRect(x: 0, y: 0, width: 240, height: 32))
        bridgeView.isEnabled = true
        bridgeView.canDrag = true
        bridgeView.usesInlineDrag = true
        win.contentView?.addSubview(bridgeView)

        var selected = 0
        var changedDeltas: [CGFloat] = []
        var endedDeltas: [CGFloat] = []
        var legacyPayloadCount = 0
        bridgeView.onSelect = { selected += 1 }
        bridgeView.onBeginDragPayload = { legacyPayloadCount += 1; return "legacy" }
        bridgeView.onInlineDragChanged = { delta, _ in changedDeltas.append(delta) }
        bridgeView.onInlineDragEnded = { delta in endedDeltas.append(delta) }

        let down = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: 100, y: 20), modifierFlags: [], timestamp: 1, windowNumber: win.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        let moveDown = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDragged, location: NSPoint(x: 100, y: 2), modifierFlags: [], timestamp: 1.02, windowNumber: win.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 1))
        let up = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseUp, location: NSPoint(x: 100, y: -12), modifierFlags: [], timestamp: 1.04, windowNumber: win.windowNumber, context: nil, eventNumber: 3, clickCount: 1, pressure: 0))

        bridgeView.mouseDown(with: down)
        bridgeView.mouseDragged(with: moveDown)
        bridgeView.mouseUp(with: up)
        XCTAssertEqual(legacyPayloadCount, 0, "Inline live-swap drag must not launch AppKit ghost-pill NSDraggingSession")
        XCTAssertEqual(selected, 0, "Dragging past 4pt threshold must not fire onSelect on mouseUp")
        XCTAssertEqual(changedDeltas, [18])
        XCTAssertEqual(endedDeltas, [32])

        // Cancelling mid-drag suppresses subsequent mouseUp commit.
        bridgeView.mouseDown(with: down)
        bridgeView.mouseDragged(with: moveDown)
        bridgeView.cancelActiveInlineDragFromExternal()
        bridgeView.mouseUp(with: up)
        XCTAssertEqual(endedDeltas.count, 1)
    }

    @MainActor
    func testConversationSwitchPerfHeavySegmentWindowingMarkdownVersionAndSubagentMemoization() async throws {
        // 1. Segment-aware windowing catches multi-segment conversations with `<= 8` turns.
        let emptyWorkCounts = FfiTurnWorkCounts(
            editedFileCount: 0,
            createdFileCount: 0,
            commandCount: 0,
            readFileCount: 0,
            searchCount: 0,
            subagentCount: 0,
            mcpServerCount: 0,
            otherToolCount: 0,
            thoughtCount: 0,
            narrationCount: 0,
            actionSteps: 0,
            totalSteps: 0,
            failedCount: 0,
            deniedCount: 0,
            unrecoveredFailureCount: 0,
            additions: 0,
            deletions: 0
        )
        let heavyTurns: [FfiStageTurn] = (0..<7).map { turnIdx in
            let segs: [FfiTurnLiveSegment] = (0..<12).map { segIdx in
                let seq = UInt64(turnIdx * 20 + segIdx + 1)
                let msg = FfiTimelineItem.assistantMessage(
                    seq: seq,
                    itemId: "m_\(seq)",
                    text: "Segment \(segIdx) of turn \(turnIdx)",
                    streaming: false,
                    blocks: [],
                    timestampMs: 1_700_000_000 + Int64(seq)
                )
                return .assistantMessage(key: "seg_\(seq)", item: msg)
            }
            return FfiStageTurn(
                key: "heavy_turn_\(turnIdx)",
                turnIndex: UInt32(turnIdx),
                anchorSeq: UInt64(turnIdx * 20 + 1),
                userPrompt: nil,
                agentMessage: nil,
                isCompactionCommand: false,
                foldedSteps: [],
                workCounts: emptyWorkCounts,
                workSummaryLabel: "",
                workSummaryLiveLabel: "",
                workSummaryLiveDetail: nil,
                workSummaryIncludesFailure: false,
                thoughtDurationMs: nil,
                workDurationMs: nil,
                turnDurationMs: nil,
                terminalReply: nil,
                lastAssistantReply: nil,
                notices: [],
                compactions: [],
                liveSegments: segs,
                turnDiffs: [],
                hasError: false,
                hasUnrecoveredError: false,
                hasActiveItem: false,
                startedAtMs: 1_700_000_000,
                completedAtMs: 1_700_000_010,
                latestActivityMs: 1_700_000_010,
                latestVisibleProgressMs: 1_700_000_010
            )
        }
        let totalSegments = OrbitMacStageConversationView.totalTopLevelSegmentCount(for: heavyTurns)
        XCTAssertEqual(totalSegments, 84)
        XCTAssertGreaterThan(totalSegments, OrbitMacStageConversationView.heavyTranscriptSegmentThreshold)

        // Heavy turns (each ~2200pt) with `heavyTranscriptInitialTailMinTurns == 1` mount ONLY the bottom turn on Frame 0.
        let tailStart = OrbitMacStageConversationView.resolveInitialTailStartIndex(
            turnHeights: Array(repeating: 2_200, count: 7),
            minTurns: OrbitMacStageConversationView.heavyTranscriptInitialTailMinTurns
        )
        XCTAssertEqual(tailStart, 6, "Heavy multi-segment conversation must mount only the bottom turn covering ~1600pt on Frame 0")

        // Real AppKit NSScrollView bottom-reachability check for a heavy multi-segment turn (> 6 segments)
        // inside OrbitMacStageConversationView (prevents nested-LazyVStack height truncation bugs).
        do {
            let scrollStore = OrbitMacAppStore()
            let scrollPrefs = OrbitMacWindowPreferences()
            let scrollController = OrbitMacStageConversationController()
            let heavyScope = OrbitSessionScopeKey(hostId: "h_scroll", agentId: "ag_scroll")
            let scrollStage = scrollStore.stagePool.store(for: heavyScope)
            scrollStage.applyFullStage(
                FfiAgentStage(
                    revision: 1,
                    hostId: "h_scroll",
                    agent: nil,
                    turns: heavyTurns,
                    pendingPermissions: [],
                    pendingQuestions: [],
                    sessionTurnDiffs: [],
                    insights: FfiSessionInsights(
                        touchedFiles: [],
                        backgroundTasks: [],
                        subagents: [],
                        detectedLocalUrls: []
                    ),
                    latestSeq: 200
                )
            )
            let scrollHost = NSHostingView(
                rootView: OrbitMacStageConversationView(
                    store: scrollStore,
                    preferences: scrollPrefs,
                    controller: scrollController,
                    explicitScope: heavyScope
                )
            )
            let win = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 820, height: 640),
                styleMask: [.titled, .resizable],
                backing: .buffered,
                defer: false
            )
            win.contentView = scrollHost
            scrollHost.frame = NSRect(x: 0, y: 0, width: 820, height: 640)
            scrollHost.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.12))
            scrollHost.layoutSubtreeIfNeeded()

            func findScrollView(in view: NSView) -> NSScrollView? {
                if let sv = view as? NSScrollView { return sv }
                for sub in view.subviews {
                    if let found = findScrollView(in: sub) { return found }
                }
                return nil
            }
            let sv = try XCTUnwrap(findScrollView(in: scrollHost))
            let docView = try XCTUnwrap(sv.documentView)
            let clipView = sv.contentView
            let insets = clipView.contentInsets
            let geoBefore = OrbitMacStageScrollGeometry(
                documentHeight: docView.frame.height,
                visibleHeight: clipView.bounds.height,
                contentOriginY: clipView.bounds.origin.y,
                topInset: insets.top,
                bottomInset: insets.bottom,
                isFlipped: docView.isFlipped
            )
            XCTAssertGreaterThan(docView.frame.height, 1_000, "Heavy multi-segment transcript must compute full non-truncated document height")
            clipView.setBoundsOrigin(NSPoint(x: 0, y: geoBefore.bottomOriginY))
            sv.reflectScrolledClipView(clipView)
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            let geoAfter = OrbitMacStageScrollGeometry(
                documentHeight: docView.frame.height,
                visibleHeight: clipView.bounds.height,
                contentOriginY: clipView.bounds.origin.y,
                topInset: insets.top,
                bottomInset: insets.bottom,
                isFlipped: docView.isFlipped
            )
            XCTAssertLessThanOrEqual(
                geoAfter.distanceFromBottom,
                2.0,
                "Stage scroll view must cleanly reach true bottom (distanceFromBottom=\(geoAfter.distanceFromBottom))"
            )
        }

        // 2. Settled Markdown contentVersion is deterministic and collision-resistant across turns/seqs/texts.
        let v1 = OrbitMacStageTurnCardView.settledMarkdownContentVersion(
            turnKey: "turn_a",
            seq: 10,
            text: "Hello world",
            blockCount: 2
        )
        let v1Repeat = OrbitMacStageTurnCardView.settledMarkdownContentVersion(
            turnKey: "turn_a",
            seq: 10,
            text: "Hello world",
            blockCount: 2
        )
        let vDifferentTurn = OrbitMacStageTurnCardView.settledMarkdownContentVersion(
            turnKey: "turn_b",
            seq: 10,
            text: "Hello world",
            blockCount: 2
        )
        let vDifferentText = OrbitMacStageTurnCardView.settledMarkdownContentVersion(
            turnKey: "turn_a",
            seq: 10,
            text: "Hello orbit",
            blockCount: 2
        )
        XCTAssertEqual(v1, v1Repeat)
        XCTAssertNotEqual(v1, vDifferentTurn)
        XCTAssertNotEqual(v1, vDifferentText)
        XCTAssertNotEqual(v1, 0)

        // 3. Memoized `collectSubagents` caches per `OrbitFleetSnapshotToken` and invalidates on `hostDetailsVersion` bump.
        OrbitMacStageOverviewLogic.clearSubagentCollectCache()
        let fleet = OrbitFleetStore()
        let hostCard = FfiHostCard(
            hostId: "h_memo",
            displayName: "Local",
            hostname: "local",
            customName: nil,
            sshAlias: nil,
            routeMode: .auto,
            remoteDaemonPort: 6868,
            customDirectEndpoint: nil,
            viaSshTunnel: false,
            lastPingMs: 1,
            daemonVersion: "0.16.10",
            daemonProtocolVersion: 2,
            clientProtocolVersion: 2,
            osArch: "macos-arm64",
            daemonPubkeyB64: "",
            directEndpoints: [],
            relayUrl: nil,
            connectionState: .onlineDirect,
            lastError: nil,
            availableProviders: [.antigravity],
            workspaceCount: 1,
            agentCount: 2,
            pendingApprovalCount: 0,
            supportsServerQueue: true,
            isLocal: true,
            meshParticipate: false
        )
        func makeCard(id: String, parent: String?) -> FfiAgentCard {
            FfiAgentCard(
                agentId: id,
                workspaceId: "",
                cwd: "/tmp/proj",
                title: id,
                provider: .antigravity,
                providerLabel: "Antigravity",
                model: nil,
                effort: nil,
                fastMode: false,
                mode: .default,
                statusLabel: "Idle",
                isRunning: false,
                hasBackgroundTasks: false,
                hasArmedTimers: false,
                hasRunningSubagents: false,
                hasPendingAsyncWork: false,
                isAwaitingPermission: false,
                parentAgentId: parent,
                parentHostId: parent != nil ? "h_memo" : nil,
                archivedAtRfc3339: nil,
                handle: nil,
                clusterSuggestion: nil,
                worktreeBranch: nil,
                taskSummary: nil,
                forkedFromAgentId: nil,
                forkedAtSeq: nil,
                acpAgentId: nil,
                attentionLabel: nil,
                latestSeq: 5,
                createdAtRfc3339: "2026-12-24T00:00:00Z",
                lastHumanPromptAtRfc3339: "2026-12-24T00:00:00Z",
                updatedAtRfc3339: "2026-12-24T00:01:00Z",
                isPinned: false,
                seenSeq: 5,
                isUnread: false,
                queuedPrompts: [],
                labels: [:],
                isPersonalRouter: false,
                isForegroundRunning: false
            )
        }
        func makeDetail(revision: UInt64, agents: [FfiAgentCard]) -> FfiHostDetail {
            FfiHostDetail(
                revision: revision,
                host: hostCard,
                discoveredProjects: [],
                directoryListing: nil,
                providerCatalogs: [],
                workspaces: [],
                agents: agents,
                archivedAgents: [],
                lastCreatedAgentId: nil,
                replacedOptimisticAgents: [:],
                quotas: [],
                terminals: [],
                activeTerminalId: nil,
                activeTerminalSlot: 0,
                schedules: [],
                providerSubagents: [:],
                gitReposByCwd: [:],
                workspaceBoards: [:],
                workspaceEvents: [:],
                workspaceOrganizeStatus: [:],
                acpAgents: [],
                artifacts: [],
                conditionalTimers: [],
                goalRuns: [],
                monitorWatches: [],
                workflowRuns: [],
                archivedWorkspaces: [],
                workspaceScripts: nil,
                accountSlotsSnapshotJson: nil,
                accountSlotsSnapshot: nil
            )
        }
        let parent = makeCard(id: "ag_root", parent: nil)
        let child1 = makeCard(id: "ag_child_1", parent: "ag_root")
        let child2 = makeCard(id: "ag_child_2", parent: "ag_root")
        let initialVersion = fleet.hostDetailsVersion
        fleet.applyHostDetail(makeDetail(revision: 1, agents: [parent, child1]), forHostId: "h_memo")
        XCTAssertEqual(fleet.hostDetailsVersion, initialVersion + 1)

        let firstCollect = OrbitMacStageOverviewLogic.collectSubagents(
            hostId: "h_memo",
            parentAgentId: "ag_root",
            hostDetailsById: fleet.hostDetailsById,
            hostsById: fleet.hostsById,
            insightsSubagents: [],
            fleetSnapshotToken: fleet.snapshotToken
        )
        let cachedCollect = OrbitMacStageOverviewLogic.collectSubagents(
            hostId: "h_memo",
            parentAgentId: "ag_root",
            hostDetailsById: fleet.hostDetailsById,
            hostsById: fleet.hostsById,
            insightsSubagents: [],
            fleetSnapshotToken: fleet.snapshotToken
        )
        XCTAssertEqual(firstCollect.map(\.childAgentId), ["ag_child_1"])
        XCTAssertEqual(cachedCollect, firstCollect)

        // Adding a second child bumps `hostDetailsVersion` and immediately invalidates the memo cache.
        fleet.applyHostDetail(makeDetail(revision: 2, agents: [parent, child1, child2]), forHostId: "h_memo")
        XCTAssertEqual(fleet.hostDetailsVersion, initialVersion + 2)
        let updatedCollect = OrbitMacStageOverviewLogic.collectSubagents(
            hostId: "h_memo",
            parentAgentId: "ag_root",
            hostDetailsById: fleet.hostDetailsById,
            hostsById: fleet.hostsById,
            insightsSubagents: [],
            fleetSnapshotToken: fleet.snapshotToken
        )
        XCTAssertEqual(Set(updatedCollect.compactMap(\.childAgentId)), Set(["ag_child_1", "ag_child_2"]))

        // 4. Overlapping `.userInitiated` prewarm + `.userInteractive` openAndRefreshDelta coalesces cleanly.
        let core = try OrbitMobileCore.openInMemory()
        let stageStore = OrbitStageStore(
            scope: OrbitSessionScopeKey(hostId: "h_coal", agentId: "ag_coal"),
            defaultTurnLimit: 24
        )
        async let prewarm: Void = stageStore.refreshDelta(core: core, lane: .userInitiated)
        async let openSwitch: Void = stageStore.openAndRefreshDelta(core: core, shouldConnectHost: false, lane: .userInteractive)
        _ = await (prewarm, openSwitch)
        XCTAssertTrue(stageStore.hasLoadedStage, "Coalesced prewarm + openAndRefreshDelta must hydrate cleanly")
        XCTAssertFalse(stageStore.isHydrating)
    }

    @MainActor
    func testComposerLiveWorkBarLogicAnsiOutputExtractionAndNativeSizing() throws {
        // 1. ANSI stripping and trailing blank-line skipping for background task live output preview.
        let rawOutput = "\u{1B}[32mCompiling\u{1B}[0m orbit-store v0.16.10\n\u{1B}[1;34m   Running\u{1B}[0m unittests src/lib.rs\n   \n"
        XCTAssertEqual(
            OrbitComposerLiveWorkLogic.latestOutputPreviewLine(rawOutput),
            "Running unittests src/lib.rs"
        )
        XCTAssertNil(OrbitComposerLiveWorkLogic.latestOutputPreviewLine("   \n\t\n"))

        // 2. Quiet armed timer tasks and completed subagents collapse to nil (0pt above Composer).
        let quietTimerTask = FfiSessionBackgroundTask(
            id: "timer_1",
            kind: .wakeup,
            title: "Check CI",
            subtitle: "Every 5m",
            status: .running,
            startedAtMs: 1_770_000_000_000,
            command: nil,
            outputPreview: nil,
            logPath: nil
        )
        let settledSubagent = OrbitOverviewSubagentItem(
            id: "h1::ag_done",
            hostId: "h1",
            hostName: nil,
            childAgentId: "ag_done",
            title: "Done Worker",
            role: "Finished",
            provider: .antigravity,
            model: "gemini-4-neon",
            status: .completed,
            isManaged: true,
            updatedAtMs: 1_770_000_000_000,
            parentAgentId: "ag_root",
            parentHostId: "h1",
            depth: 1,
            lineage: [],
            avatarSlug: nil,
            providerSubagentId: nil,
            rawEntryId: "ag_done",
            logPath: nil
        )
        XCTAssertNil(
            OrbitComposerLiveWorkLogic.resolve(
                hostId: "h1",
                allSubagents: [settledSubagent],
                hostDetailsById: [:],
                backgroundTasks: [quietTimerTask]
            )
        )

        // 3. Single running subagent resolves live taskSummary / role and direct `.openSubagent` action.
        let runningSub = OrbitOverviewSubagentItem(
            id: "h1::ag_worker_1",
            hostId: "h1",
            hostName: nil,
            childAgentId: "ag_worker_1",
            title: "Codebase Researcher",
            role: "Inspecting auth middleware",
            provider: .antigravity,
            model: "gemini-4-neon",
            status: .running,
            isManaged: true,
            updatedAtMs: 1_770_000_010_000,
            parentAgentId: "ag_root",
            parentHostId: "h1",
            depth: 1,
            lineage: [],
            avatarSlug: "fox",
            providerSubagentId: nil,
            rawEntryId: "ag_worker_1",
            logPath: "/tmp/worker.log"
        )
        let singleSubModel = try XCTUnwrap(
            OrbitComposerLiveWorkLogic.resolve(
                hostId: "h1",
                allSubagents: [settledSubagent, runningSub],
                hostDetailsById: [:],
                backgroundTasks: []
            )
        )
        XCTAssertTrue(singleSubModel.isSingleSubagent)
        XCTAssertFalse(singleSubModel.hasApprovalAlert)
        XCTAssertEqual(singleSubModel.headline, "Codebase Researcher")
        XCTAssertEqual(singleSubModel.detailHint, "Inspecting auth middleware")
        XCTAssertEqual(singleSubModel.primaryAction, .openSubagent(runningSub))

        // 4. Single running background task surfaces latest output line & routes right pill to `.openTaskLog`.
        let runningTask = FfiSessionBackgroundTask(
            id: "bg_cargo",
            kind: .shell,
            title: "cargo test --workspace",
            subtitle: "Running test suite",
            status: .running,
            startedAtMs: 1_770_000_005_000,
            command: "cargo test --workspace",
            outputPreview: rawOutput,
            logPath: "/tmp/cargo.log"
        )
        let singleTaskModel = try XCTUnwrap(
            OrbitComposerLiveWorkLogic.resolve(
                hostId: "h1",
                allSubagents: [],
                hostDetailsById: [:],
                backgroundTasks: [runningTask]
            )
        )
        XCTAssertTrue(singleTaskModel.isSingleTask)
        XCTAssertTrue(singleTaskModel.detailIsMonospaced)
        XCTAssertEqual(singleTaskModel.detailHint, "Running unittests src/lib.rs")
        XCTAssertEqual(singleTaskModel.primaryAction, .openTaskLog(path: "/tmp/cargo.log", hostId: "h1"))

        // 5. Awaiting approval subagent always takes priority over running subagents & background tasks.
        let awaitingSub = OrbitOverviewSubagentItem(
            id: "h1::ag_wait",
            hostId: "h1",
            hostName: nil,
            childAgentId: "ag_wait",
            title: "Database Debugger",
            role: "Needs migration approval",
            provider: .codex,
            model: "gpt-6.3-astra",
            status: .awaitingPermission,
            isManaged: true,
            updatedAtMs: 1_770_000_020_000,
            parentAgentId: "ag_root",
            parentHostId: "h1",
            depth: 1,
            lineage: [],
            avatarSlug: "koala",
            providerSubagentId: nil,
            rawEntryId: "ag_wait",
            logPath: nil
        )
        let alertModel = try XCTUnwrap(
            OrbitComposerLiveWorkLogic.resolve(
                hostId: "h1",
                allSubagents: [runningSub, awaitingSub],
                hostDetailsById: [:],
                backgroundTasks: [runningTask]
            )
        )
        XCTAssertTrue(alertModel.hasApprovalAlert)
        XCTAssertEqual(alertModel.subagents.first?.item.id, awaitingSub.id)
        XCTAssertEqual(alertModel.primaryAction, .openSubagent(awaitingSub))

        // 6. Real NSHostingView sizing: collapsed bar stays compact (32pt) and expanded grows cleanly.
        let store = OrbitMacAppStore()
        let prefs = OrbitMacWindowPreferences()
        let stage = OrbitStageStore(scope: OrbitSessionScopeKey(hostId: "h1", agentId: "ag_root"))
        stage.applyFullStage(
            FfiAgentStage(
                revision: 1,
                hostId: "h1",
                agent: nil,
                turns: [],
                pendingPermissions: [],
                pendingQuestions: [],
                sessionTurnDiffs: [],
                insights: FfiSessionInsights(
                    touchedFiles: [],
                    backgroundTasks: [runningTask],
                    subagents: [
                        FfiSessionSubagentEntry(
                            id: "sa_1",
                            role: "Codebase Researcher",
                            promptPreview: "Auditing switch latency",
                            status: .running,
                            childAgentId: nil,
                            providerSubagentId: "ps_1",
                            lastSeq: 12,
                            hostId: "h1",
                            hostName: nil,
                            parentAgentId: "ag_root",
                            parentHostId: "h1",
                            depth: 1,
                            lineage: [],
                            avatarSlug: "fox",
                            provider: .antigravity,
                            model: "gemini-4-neon",
                            updatedAtMs: 1_770_000_010_000
                        ),
                    ],
                    detectedLocalUrls: []
                ),
                latestSeq: 12
            )
        )

        let collapsedHost = NSHostingView(
            rootView: OrbitMacComposerLiveWorkBarView(
                store: store,
                preferences: prefs,
                stageStore: stage,
                hostId: "h1",
                agentId: "ag_root",
                bottomSpacing: 0,
                initialExpanded: false
            )
            .frame(width: 640)
            .environment(\.orbitPalette, .light)
        )
        collapsedHost.layoutSubtreeIfNeeded()
        XCTAssertEqual(collapsedHost.fittingSize.height, OrbitMacComposerLiveWorkBarView.compactHeaderHeight, accuracy: 2.0)

        let expandedHost = NSHostingView(
            rootView: OrbitMacComposerLiveWorkBarView(
                store: store,
                preferences: prefs,
                stageStore: stage,
                hostId: "h1",
                agentId: "ag_root",
                bottomSpacing: 0,
                initialExpanded: true
            )
            .frame(width: 640)
            .environment(\.orbitPalette, .light)
        )
        expandedHost.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(expandedHost.fittingSize.height, 90)
        XCTAssertLessThan(expandedHost.fittingSize.height, 160)
    }

    @MainActor
    func testSystemicAuditFixesAdaptiveGridScopedLiveWorkProviderHostScopeAndMarkdownVersion() async throws {
        // 1. `OrbitMacAdaptiveGridLayout` computes deterministic column counts and reaches the
        //    exact bottom inside `ScrollView -> LazyVStack -> VStack` (Board / Briefing / Settings).
        XCTAssertEqual(
            OrbitMacAdaptiveGridLayout.columnCount(
                availableWidth: 400,
                minItemWidth: 120,
                horizontalSpacing: 6,
                maxColumns: nil
            ),
            3
        )
        XCTAssertEqual(
            OrbitMacAdaptiveGridLayout.columnCount(
                availableWidth: 600,
                minItemWidth: 110,
                horizontalSpacing: 10,
                maxColumns: 4
            ),
            4
        )
        XCTAssertEqual(
            OrbitMacAdaptiveGridLayout.columnCount(
                availableWidth: 90,
                minItemWidth: 120,
                horizontalSpacing: 6,
                maxColumns: nil
            ),
            1
        )

        let gridWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 320),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        let gridHost = NSHostingView(
            rootView: ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 6) {
                        OrbitMacAdaptiveGridLayout(minItemWidth: 120, horizontalSpacing: 6, verticalSpacing: 6) {
                            ForEach(0..<36, id: \.self) { idx in
                                Text("File-\(idx).swift")
                                    .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                            }
                        }
                    }
                    .padding(12)
                }
            }
            .frame(width: 420, height: 320)
        )
        gridWindow.contentView = gridHost
        gridWindow.layoutIfNeeded()
        gridHost.layoutSubtreeIfNeeded()

        func findFirstScrollView(in view: NSView) -> NSScrollView? {
            if let sv = view as? NSScrollView { return sv }
            for sub in view.subviews {
                if let found = findFirstScrollView(in: sub) { return found }
            }
            return nil
        }

        let gridScrollView = try XCTUnwrap(findFirstScrollView(in: gridHost))
        let gridDoc = try XCTUnwrap(gridScrollView.documentView)
        // 36 items across 3 columns = 12 rows * 28pt + 11 * 6pt spacing + 24pt padding = 426pt > 320pt
        XCTAssertGreaterThanOrEqual(gridDoc.frame.height, 410)
        let gridClip = gridScrollView.contentView
        let targetBottomY = gridDoc.isFlipped
            ? max(-gridClip.contentInsets.top, gridDoc.frame.height + gridClip.contentInsets.bottom - gridClip.bounds.height)
            : max(-gridClip.contentInsets.bottom, gridDoc.frame.height + gridClip.contentInsets.top - gridClip.bounds.height)
        gridClip.setBoundsOrigin(NSPoint(x: 0, y: targetBottomY))
        gridScrollView.reflectScrolledClipView(gridClip)
        gridHost.layoutSubtreeIfNeeded()
        XCTAssertEqual(gridClip.bounds.origin.y, targetBottomY, accuracy: 2.0)

        // 2. Scoped Live Work Bar (`supportsStageOverview: false`, used in Subagent/Peer docks)
        //    must expand in-place (`.toggleExpand`) instead of jumping to Main Stage's Overview,
        //    while keeping direct `.openSubagent` and `.openTaskLog` actions intact.
        let subA = OrbitOverviewSubagentItem(
            id: "sub_a",
            hostId: "h1",
            hostName: nil,
            childAgentId: "ag_a",
            title: "Worker A",
            role: "worker",
            provider: .antigravity,
            model: nil,
            status: .running,
            isManaged: true,
            updatedAtMs: 1_000,
            parentAgentId: "ag_peer",
            parentHostId: "h1",
            depth: 1,
            lineage: [],
            avatarSlug: nil,
            providerSubagentId: nil,
            rawEntryId: "ag_a",
            logPath: nil
        )
        let subB = OrbitOverviewSubagentItem(
            id: "sub_b",
            hostId: "h1",
            hostName: nil,
            childAgentId: "ag_b",
            title: "Worker B",
            role: "worker",
            provider: .antigravity,
            model: nil,
            status: .running,
            isManaged: true,
            updatedAtMs: 2_000,
            parentAgentId: "ag_peer",
            parentHostId: "h1",
            depth: 1,
            lineage: [],
            avatarSlug: nil,
            providerSubagentId: nil,
            rawEntryId: "ag_b",
            logPath: nil
        )
        let loglessTask = FfiSessionBackgroundTask(
            id: "bg_no_log",
            kind: .shell,
            title: "cargo check",
            subtitle: "",
            status: .running,
            startedAtMs: 3_000,
            command: "cargo check",
            outputPreview: nil,
            logPath: nil
        )
        let mainMulti = try XCTUnwrap(
            OrbitComposerLiveWorkLogic.resolve(
                hostId: "h1",
                allSubagents: [subA, subB],
                hostDetailsById: [:],
                backgroundTasks: [],
                supportsStageOverview: true
            )
        )
        XCTAssertEqual(mainMulti.primaryAction, .openOverview(.subagents))

        let scopedMulti = try XCTUnwrap(
            OrbitComposerLiveWorkLogic.resolve(
                hostId: "h1",
                allSubagents: [subA, subB],
                hostDetailsById: [:],
                backgroundTasks: [],
                supportsStageOverview: false
            )
        )
        XCTAssertEqual(scopedMulti.primaryAction, .toggleExpand)

        let scopedSingleSub = try XCTUnwrap(
            OrbitComposerLiveWorkLogic.resolve(
                hostId: "h1",
                allSubagents: [subA],
                hostDetailsById: [:],
                backgroundTasks: [],
                supportsStageOverview: false
            )
        )
        XCTAssertEqual(scopedSingleSub.primaryAction, .openSubagent(subA))

        let scopedLoglessTask = try XCTUnwrap(
            OrbitComposerLiveWorkLogic.resolve(
                hostId: "h1",
                allSubagents: [],
                hostDetailsById: [:],
                backgroundTasks: [loglessTask],
                supportsStageOverview: false
            )
        )
        XCTAssertEqual(scopedLoglessTask.primaryAction, .toggleExpand)

        // 3. Provider subagent router pins `explicitScope` to its remote host so `OrbitMacTurnChangesBar`
        //    never misclassifies remote paths as local when Main Stage is on a local host.
        let store = OrbitMacAppStore()
        let localHost = FfiHostCard(
            hostId: "h_local",
            displayName: "My Mac",
            hostname: "localhost",
            customName: nil,
            sshAlias: nil,
            routeMode: .auto,
            remoteDaemonPort: 6868,
            customDirectEndpoint: nil,
            viaSshTunnel: false,
            lastPingMs: 1,
            daemonVersion: "0.16.10",
            daemonProtocolVersion: 4,
            clientProtocolVersion: 4,
            osArch: "macos-arm64",
            daemonPubkeyB64: "",
            directEndpoints: [],
            relayUrl: nil,
            connectionState: .onlineDirect,
            lastError: nil,
            availableProviders: [.claudeCode],
            workspaceCount: 1,
            agentCount: 1,
            pendingApprovalCount: 0,
            supportsServerQueue: true,
            isLocal: true,
            meshParticipate: false,
            composerDraftSyncSupported: true
        )
        let remoteHost = FfiHostCard(
            hostId: "h_remote",
            displayName: "Linux Box",
            hostname: "linux.internal",
            customName: nil,
            sshAlias: "linux",
            routeMode: .auto,
            remoteDaemonPort: 6868,
            customDirectEndpoint: nil,
            viaSshTunnel: false,
            lastPingMs: 12,
            daemonVersion: "0.16.10",
            daemonProtocolVersion: 4,
            clientProtocolVersion: 4,
            osArch: "linux-x86_64",
            daemonPubkeyB64: "",
            directEndpoints: [],
            relayUrl: nil,
            connectionState: .onlineDirect,
            lastError: nil,
            availableProviders: [.claudeCode],
            workspaceCount: 1,
            agentCount: 1,
            pendingApprovalCount: 0,
            supportsServerQueue: true,
            isLocal: false,
            meshParticipate: false,
            composerDraftSyncSupported: true
        )
        store.fleet.applyOverview(
            FfiFleetOverview(
                revision: 1,
                totalPendingApprovals: 0,
                hosts: [localHost, remoteHost],
                projects: [],
                projectOrder: []
            )
        )
        store.fleet.selectSession(hostId: "h_local", agentId: "ag_local", cwd: "/Users/dev/project")

        let providerRouter = OrbitMacSubagentWorkbenchView.makeProviderRouter(
            store: store,
            hostId: "h_remote",
            parentAgentId: "ag_remote_parent",
            cwd: "/home/dev/repo"
        )
        XCTAssertEqual(providerRouter.explicitScope?.hostId, "h_remote")
        XCTAssertEqual(providerRouter.explicitScope?.agentId, "ag_remote_parent")
        XCTAssertFalse(store.isHostLocal(providerRouter.explicitScope?.hostId ?? ""))
        XCTAssertNil(
            OrbitTurnDiffCardLogic.resolveLocalFilesystemPath(
                rawPath: "src/app.rs",
                cwd: "/home/dev/repo",
                isLocalHost: store.isHostLocal(providerRouter.explicitScope?.hostId ?? "")
            )
        )

        // 4. Shared `OrbitMacStageMarkdownView.stableContentVersion` is deterministic and distinguishes
        //    scopes, sequences, block counts, and text edits.
        let v1 = OrbitMacStageMarkdownView.stableContentVersion(
            scopeKey: "agent-msg::h1::ag1",
            seq: 1,
            text: "Hello world",
            blockCount: 2
        )
        let v1Again = OrbitMacStageMarkdownView.stableContentVersion(
            scopeKey: "agent-msg::h1::ag1",
            seq: 1,
            text: "Hello world",
            blockCount: 2
        )
        let v2 = OrbitMacStageMarkdownView.stableContentVersion(
            scopeKey: "agent-msg::h1::ag2",
            seq: 1,
            text: "Hello world",
            blockCount: 2
        )
        let v3 = OrbitMacStageMarkdownView.stableContentVersion(
            scopeKey: "agent-msg::h1::ag1",
            seq: 2,
            text: "Hello world",
            blockCount: 2
        )
        XCTAssertEqual(v1, v1Again)
        XCTAssertNotEqual(v1, v2)
        XCTAssertNotEqual(v1, v3)
    }

    @MainActor
    func testStreamingRenderingPendingLinksIncrementalTextKitPatchAnd120HzPacer() throws {
        // 1. Pending streaming link (`orbit-pending://link`) tokenizes as `.pendingLink`, mounts
        //    AppKit text eagerly (zero SwiftUI->AppKit swap), renders non-clickable styled text
        //    with identical length/font, and activates cleanly in-place when the real URL arrives.
        let pendingSpans = [
            FfiInlineSpan(
                text: "See ",
                bold: false,
                italic: false,
                strikethrough: false,
                inlineCode: false,
                linkUrl: nil,
                mathMl: nil
            ),
            FfiInlineSpan(
                text: "OrbitMacStageTurnView.swift",
                bold: false,
                italic: false,
                strikethrough: false,
                inlineCode: false,
                linkUrl: OrbitMacStageMarkdownView.pendingStreamingLinkURL,
                mathMl: nil
            ),
        ]
        let settledSpans = [
            pendingSpans[0],
            FfiInlineSpan(
                text: "OrbitMacStageTurnView.swift",
                bold: false,
                italic: false,
                strikethrough: false,
                inlineCode: false,
                linkUrl: "file:///Users/jess/Code/orbit/apps/macos/Sources/Stage/OrbitMacStageTurnView.swift",
                mathMl: nil
            ),
        ]
        XCTAssertTrue(
            OrbitInlineSpanTokenizer.shouldUseInteractiveAppKitText(
                spans: pendingSpans,
                isStreamingTail: true,
                subagentMatcher: nil
            )
        )
        let pendingAttr = OrbitMacStageMarkdownView.buildInteractiveNSAttributedString(
            from: pendingSpans,
            baseSize: 14,
            baseWeight: .regular,
            codeSize: 12.5,
            lineSpacing: 5,
            textAlignment: .leading,
            baseInkNSColor: .labelColor,
            inkTag: 1,
            isDark: false,
            highlightQuery: "",
            skipCacheWrite: true
        )
        let settledAttr = OrbitMacStageMarkdownView.buildInteractiveNSAttributedString(
            from: settledSpans,
            baseSize: 14,
            baseWeight: .regular,
            codeSize: 12.5,
            lineSpacing: 5,
            textAlignment: .leading,
            baseInkNSColor: .labelColor,
            inkTag: 1,
            isDark: false,
            highlightQuery: "",
            skipCacheWrite: true
        )
        XCTAssertEqual(pendingAttr.string, settledAttr.string)
        XCTAssertNil(pendingAttr.attribute(.link, at: 6, effectiveRange: nil))
        XCTAssertNotNil(settledAttr.attribute(.link, at: 6, effectiveRange: nil))
        // Diff offset starts cleanly at index 4 (`"See ".utf16.count`) when pending -> settled link activates.
        XCTAssertEqual(
            OrbitInlineLinkTextView.firstDiffUTF16Offset(between: pendingAttr, and: settledAttr),
            4
        )

        // 2. TextKit incremental prefix patching preserves active drag-selection in unchanged prefix!
        let textView = OrbitInlineLinkTextView(frame: NSRect(x: 0, y: 0, width: 420, height: 120))
        let baseFont = NSFont.systemFont(ofSize: 14)
        let initialAttr = NSAttributedString(
            string: "Streaming paragraph prefix ",
            attributes: [.font: baseFont, .foregroundColor: NSColor.labelColor]
        )
        let extendedAttr = NSAttributedString(
            string: "Streaming paragraph prefix plus newly arrived tokens.",
            attributes: [.font: baseFont, .foregroundColor: NSColor.labelColor]
        )
        textView.applyAttributedContent(initialAttr, signature: 101, isDark: false)
        textView.setSelectedRange(NSRange(location: 0, length: 9)) // "Streaming"
        textView.applyAttributedContent(extendedAttr, signature: 102, isDark: false)
        XCTAssertEqual(textView.string, extendedAttr.string)
        XCTAssertEqual(textView.selectedRange(), NSRange(location: 0, length: 9))

        // 3. Phase 3 120Hz Token Pacer: grapheme-safe CJK/emoji slicing, highlighted code slicing,
        //    table column-stable slicing, and smooth 120Hz monotonic catch-up.
        let cjkBlock = FfiRichBlock.paragraph(spans: [
            FfiInlineSpan(
                text: "你好🚀世界",
                bold: true,
                italic: false,
                strikethrough: false,
                inlineCode: false,
                linkUrl: nil,
                mathMl: nil
            ),
        ])
        XCTAssertEqual(OrbitStreamingPacerLogic.countChars(in: cjkBlock), 5)
        if case let .paragraph(sliced) = OrbitStreamingPacerLogic.sliceBlock(cjkBlock, charBudget: 3) {
            XCTAssertEqual(sliced.first?.text, "你好🚀")
            XCTAssertEqual(sliced.first?.bold, true)
        } else {
            XCTFail("expected sliced paragraph")
        }

        let codeBlock = FfiRichBlock.codeBlock(
            language: "rust",
            rawCode: "fn main() {\n    let x = 1;\n}",
            lines: [
                FfiHighlightedLine(
                    lineNumber: 1,
                    tokens: [
                        FfiHighlightedToken(text: "fn", fgHex: "#C678DD", bold: true, italic: false, lightFgHex: "#A626A4"),
                        FfiHighlightedToken(text: " main() {", fgHex: "#E2E8F0", bold: false, italic: false, lightFgHex: "#24292F"),
                    ]
                ),
                FfiHighlightedLine(
                    lineNumber: 2,
                    tokens: [
                        FfiHighlightedToken(text: "    let x = 1;", fgHex: "#E2E8F0", bold: false, italic: false, lightFgHex: "#24292F"),
                    ]
                ),
            ],
            diagramKind: nil,
            contentHash: "abc"
        )
        if case let .codeBlock(_, raw, lines, _, _) = OrbitStreamingPacerLogic.sliceBlock(codeBlock, charBudget: 16) {
            XCTAssertEqual(raw, "fn main() {\n    ")
            XCTAssertEqual(lines.count, 2)
            XCTAssertEqual(lines[0].tokens[0].fgHex, "#C678DD")
        } else {
            XCTFail("expected sliced codeBlock")
        }

        var revealed: Double = 0
        for _ in 0..<24 {
            revealed = OrbitStreamingPacerLogic.advanceRevealedChars(
                current: revealed,
                target: 60,
                dtSeconds: 1.0 / 120.0
            )
        }
        XCTAssertGreaterThan(revealed, 45)
        XCTAssertLessThanOrEqual(revealed, 60)
        // Shrink (e.g. holdback) snaps immediately instead of lagging above target.
        XCTAssertEqual(
            OrbitStreamingPacerLogic.advanceRevealedChars(current: 50, target: 30, dtSeconds: 1.0 / 120.0),
            30
        )
    }

    @MainActor
    func testMemoryOptimizationPoolsFontQuantizationCacheFingerprintsAndTrimming() async throws {
        // 1. OrbitStageStorePool.trimToRecent preserves active + pinned + N most recent unpinned.
        var clock: Int64 = 1_000
        let pool = OrbitStageStorePool(maxActiveStores: 8, defaultTurnLimit: 24, clockMs: {
            clock += 100
            return clock
        })
        let activeScope = OrbitSessionScopeKey(hostId: "h1", agentId: "ag_active")
        let pinnedScope = OrbitSessionScopeKey(hostId: "h1", agentId: "ag_pinned")
        let oldScope1 = OrbitSessionScopeKey(hostId: "h1", agentId: "ag_old_1")
        let oldScope2 = OrbitSessionScopeKey(hostId: "h1", agentId: "ag_old_2")
        let recentScope = OrbitSessionScopeKey(hostId: "h1", agentId: "ag_recent")
        _ = pool.store(for: oldScope1)
        _ = pool.store(for: oldScope2)
        _ = pool.store(for: pinnedScope)
        _ = pool.store(for: recentScope)
        _ = pool.store(for: activeScope)
        pool.pin(pinnedScope, owner: "subagent")
        XCTAssertEqual(pool.storesByScope.count, 5)

        pool.trimToRecent(maxUnpinned: 1, keeping: [activeScope])
        XCTAssertEqual(pool.storesByScope.count, 3, "trimToRecent(1) keeps active + pinned + 1 MRU unpinned")
        XCTAssertNotNil(pool.existingStore(for: activeScope))
        XCTAssertNotNil(pool.existingStore(for: pinnedScope))
        XCTAssertNotNil(pool.existingStore(for: recentScope))
        XCTAssertNil(pool.existingStore(for: oldScope1))
        XCTAssertNil(pool.existingStore(for: oldScope2))

        // 2. OrbitPlatformDensity.resolveNSFont quantizes sizes to 0.5pt and buckets weights into
        //    canonical shared NSFont instances (preventing CoreText font-descriptor proliferation).
        let fontA = OrbitPlatformDensity.resolveNSFont(family: nil, size: 13.1, weight: .ultraLight, italic: false, monospaced: false)
        let fontB = OrbitPlatformDensity.resolveNSFont(family: nil, size: 13.2, weight: .light, italic: false, monospaced: false)
        XCTAssertTrue(fontA === fontB, "Quantized 13.1/13.2pt light weights must share identical cached NSFont instance")
        XCTAssertEqual(fontA.pointSize, 13.0, accuracy: 0.01)

        let monoA = OrbitPlatformDensity.resolveNSFont(family: nil, size: 12.1, weight: .regular, italic: false, monospaced: true)
        let monoB = OrbitPlatformDensity.resolveNSFont(family: nil, size: 12.2, weight: .regular, italic: false, monospaced: true)
        XCTAssertTrue(monoA === monoB, "Quantized monospaced fonts must share identical cached NSFont instance")

        // 3. OrbitStageMarkdownCache uses Fingerprint128 (zero raw AST retention) with accurate hit/miss & purge.
        OrbitStageMarkdownCache.purgeMemoryPressure()
        var buildCount = 0
        let firstBuild = OrbitStageMarkdownCache.plainProseNSAttributedString(
            text: "Hello memory optimization",
            fontSize: 13,
            lineSpacing: 4,
            inkColor: .labelColor,
            highlightQuery: ""
        ) {
            buildCount += 1
            return NSAttributedString(string: "Hello memory optimization")
        }
        let secondBuild = OrbitStageMarkdownCache.plainProseNSAttributedString(
            text: "Hello memory optimization",
            fontSize: 13,
            lineSpacing: 4,
            inkColor: .labelColor,
            highlightQuery: ""
        ) {
            buildCount += 1
            return NSAttributedString(string: "Hello memory optimization")
        }
        XCTAssertEqual(buildCount, 1, "Identical fingerprint must hit cache without rebuilding")
        XCTAssertEqual(firstBuild.string, secondBuild.string)

        OrbitStageMarkdownCache.purgeMemoryPressure()
        _ = OrbitStageMarkdownCache.plainProseNSAttributedString(
            text: "Hello memory optimization",
            fontSize: 13,
            lineSpacing: 4,
            inkColor: .labelColor,
            highlightQuery: ""
        ) {
            buildCount += 1
            return NSAttributedString(string: "Hello memory optimization")
        }
        XCTAssertEqual(buildCount, 2, "purgeMemoryPressure must evict cached NSAttributedString")

        // 4. OrbitMacWorkbenchDomainStore enforces LRU bounds on multi-workspace dicts & trims cleanly.
        let wb = OrbitMacWorkbenchDomainStore()
        for i in 0..<10 {
            wb.setWorkspaceFiles(["file_\(i).swift"], forKey: "h1::/repo_\(i)")
            wb.setGitReview(
                FfiGitReview(
                    revision: UInt64(i + 1),
                    hostId: "h1",
                    cwd: "/repo_\(i)",
                    isGitRepo: true,
                    branch: "main",
                    upstream: nil,
                    ahead: 0,
                    behind: 0,
                    selectedPath: nil,
                    statusReverifyPending: false,
                    rawDiff: "",
                    changedFiles: [],
                    diffFiles: []
                ),
                forModeKey: "h1::/repo_\(i)::unstaged"
            )
            wb.setWorkspaceBoard(
                FfiWorkspaceBoardSnapshot(
                    workspaceId: "ws_\(i)",
                    content: "# Board \(i)",
                    revision: UInt64(i + 1),
                    updatedBy: "test",
                    updatedAtRfc3339: "2026-12-24T00:00:00Z",
                    boardPath: nil
                ),
                forKey: "h1::ws_\(i)"
            )
        }
        for i in 0..<24 {
            wb.setUntrackedFileDiff(
                FfiDiffFile(
                    path: "u_\(i).swift",
                    additions: 1,
                    deletions: 0,
                    lines: []
                ),
                forKey: "h1::/repo_0::u_\(i).swift"
            )
        }
        XCTAssertLessThanOrEqual(wb.workspaceFilesByKey.count, OrbitMacWorkbenchDomainStore.maxCachedWorkspaceFilesEntries)
        XCTAssertLessThanOrEqual(wb.gitReviewByModeKey.count, OrbitMacWorkbenchDomainStore.maxCachedGitReviewEntries)
        XCTAssertLessThanOrEqual(wb.workspaceBoardByKey.count, OrbitMacWorkbenchDomainStore.maxCachedWorkspaceBoardEntries)
        XCTAssertLessThanOrEqual(wb.untrackedFileDiffsByKey.count, OrbitMacWorkbenchDomainStore.maxCachedUntrackedDiffEntries)

        wb.trimToBudget(keepingHostId: "h1", keepingCwd: "/repo_9", keepingWorkspaceId: "ws_9")
        XCTAssertEqual(Array(wb.workspaceFilesByKey.keys), ["h1::/repo_9"])
        XCTAssertEqual(Array(wb.gitReviewByModeKey.keys), ["h1::/repo_9::unstaged"])
        XCTAssertEqual(Array(wb.workspaceBoardByKey.keys), ["h1::ws_9"])
        XCTAssertTrue(wb.untrackedFileDiffsByKey.isEmpty)

        // Critical memory pressure (`trimForMemoryPressure`) must also reclaim non-active entries even
        // when dict counts sit below the M-09 LRU caps (6/6/6/16), and clear untracked diffs.
        wb.setWorkspaceFiles(["other.swift"], forKey: "h1::/repo_other")
        wb.setWorkspaceBoard(
            FfiWorkspaceBoardSnapshot(
                workspaceId: "ws_other",
                content: "# Other",
                revision: 1,
                updatedBy: "test",
                updatedAtRfc3339: "2026-12-24T00:00:00Z",
                boardPath: nil
            ),
            forKey: "h1::ws_other"
        )
        wb.setUntrackedFileDiff(
            FfiDiffFile(path: "u_extra.swift", additions: 1, deletions: 0, lines: []),
            forKey: "h1::/repo_9::u_extra.swift"
        )
        wb.trimForMemoryPressure(keepingHostId: "h1", keepingCwd: "/repo_9", keepingWorkspaceId: "ws_9")
        XCTAssertEqual(Array(wb.workspaceFilesByKey.keys), ["h1::/repo_9"])
        XCTAssertEqual(Array(wb.workspaceBoardByKey.keys), ["h1::ws_9"])
        XCTAssertTrue(wb.untrackedFileDiffsByKey.isEmpty)

        // 5. OrbitMacUIState caps file previews at 8 and trimFilePreviews enforces tighter soft budget.
        let uiState = OrbitMacUIState()
        XCTAssertEqual(OrbitMacUIState.maxCachedFilePreviews, 8)
        for i in 0..<12 {
            uiState.cacheFilePreview(
                FfiWorkspaceFile(
                    hostId: "h1",
                    cwd: "/repo",
                    path: "f\(i).swift",
                    resolvedPath: "/repo/f\(i).swift",
                    language: "swift",
                    contentKind: "text",
                    mimeType: "text/plain",
                    content: "let x = \(i)",
                    sizeBytes: 12,
                    truncated: false,
                    etag: "e\(i)",
                    mtimeUnixMs: 1_000,
                    writable: true,
                    lineEnding: "\n",
                    highlightedLines: [],
                    markdownBlocks: []
                ),
                forKey: "h1::/repo::f\(i).swift"
            )
        }
        XCTAssertEqual(uiState.filePreviewsByKey.count, 8)
        uiState.trimFilePreviews(maxKeep: 3)
        XCTAssertEqual(uiState.filePreviewsByKey.count, 3)

        // 6. OrbitMacAppStore soft & hard memory trims run cleanly against live Rust core.
        let store = OrbitMacAppStore()
        store.selectSession(hostId: "h1", agentId: "ag_keep", revealInSidebar: false)
        _ = store.stagePool.store(for: OrbitSessionScopeKey(hostId: "h1", agentId: "ag_drop_1"))
        _ = store.stagePool.store(for: OrbitSessionScopeKey(hostId: "h1", agentId: "ag_drop_2"))
        store.performSoftMemoryTrim(keepRecentUnpinned: 1)
        XCTAssertEqual(store.activeScope, OrbitSessionScopeKey(hostId: "h1", agentId: "ag_keep"))
        XCTAssertLessThanOrEqual(store.stagePool.storesByScope.count, 2)
        store.handleMemoryPressure()
        XCTAssertEqual(store.stagePool.storesByScope.count, 1)
    }

    @MainActor
    func testSelfReviewRegressionsContentVersionFullHashEmojiBoundaryAndAdaptiveGridClamping() {
        // 1. Full UTF-8 hashing in stableContentVersion distinguishes edits in the middle of >512B text.
        let prefix = String(repeating: "a", count: 200)
        let suffix = String(repeating: "z", count: 400)
        let textA = prefix + "ITEM_001" + suffix
        let textB = prefix + "ITEM_002" + suffix
        XCTAssertEqual(textA.utf8.count, textB.utf8.count)
        let vA = OrbitMacStageMarkdownView.stableContentVersion(scopeKey: "btw::turn1", seq: 1, text: textA, blockCount: 1)
        let vB = OrbitMacStageMarkdownView.stableContentVersion(scopeKey: "btw::turn1", seq: 1, text: textB, blockCount: 1)
        XCTAssertNotEqual(vA, vB, "Full-body FNV-1a must detect mid-buffer edits in >512B text")

        // 2. OrbitInlineLinkTextView.firstDiffUTF16Offset snaps to composed character boundary on shared high-surrogate Emoji.
        let lhsEmoji = NSAttributedString(string: "A😀B", attributes: [.font: NSFont.systemFont(ofSize: 13)])
        let rhsEmoji = NSAttributedString(string: "A🚀B", attributes: [.font: NSFont.systemFont(ofSize: 13)])
        let diffOffset = OrbitInlineLinkTextView.firstDiffUTF16Offset(between: lhsEmoji, and: rhsEmoji)
        XCTAssertEqual(diffOffset, 1, "Diff between 😀 (0xD83D 0xDE00) and 🚀 (0xD83D 0xDE80) must snap to offset 1, not 2 inside surrogate pair")

        // 3. Attribute comparison detects `.kern` / `.orbitCopyText` / `.orbitBlockQuoteAccent` changes.
        let lhsKern = NSAttributedString(string: "Title", attributes: [.font: NSFont.systemFont(ofSize: 13), .kern: -0.2])
        let rhsKern = NSAttributedString(string: "Title", attributes: [.font: NSFont.systemFont(ofSize: 13), .kern: 0.4])
        XCTAssertEqual(OrbitInlineLinkTextView.firstDiffUTF16Offset(between: lhsKern, and: rhsKern), 0)

        // 4. OrbitMacAdaptiveGridLayout.columnCount safely clamps extreme/infinite/negative inputs.
        XCTAssertEqual(
            OrbitMacAdaptiveGridLayout.columnCount(
                availableWidth: .greatestFiniteMagnitude,
                minItemWidth: 100,
                horizontalSpacing: 8,
                maxColumns: 6
            ),
            6
        )
        XCTAssertEqual(
            OrbitMacAdaptiveGridLayout.columnCount(
                availableWidth: .greatestFiniteMagnitude,
                minItemWidth: 100,
                horizontalSpacing: -200,
                maxColumns: nil
            ),
            64
        )
        XCTAssertEqual(
            OrbitMacAdaptiveGridLayout.columnCount(
                availableWidth: .infinity,
                minItemWidth: 100,
                horizontalSpacing: 8,
                maxColumns: 4
            ),
            1
        )
    }

    @MainActor
    func testStageSuppressesInlineAgentMessageStatusCardsWhilePreservingDirectPromptBubblesAndHeartbeats() {
        func makeAgentMsg(
            seq: UInt64,
            kind: FfiAgentMessageKind,
            visibility: FfiAgentMessageVisibility,
            text: String,
            permissionContext: FfiPermissionCheckpointRef? = nil
        ) -> FfiTimelineItem {
            .agentMessage(
                seq: seq,
                messageId: "am_\(seq)",
                kind: kind,
                sourceAgentId: "ag_child",
                sourceHostId: "h1",
                sourceTitle: "Audit Round 1 — Opus 5.5 High",
                event: kind == .finishNotification ? "failed" : nil,
                displaySourceAgentId: "ag_child",
                displaySourceHostId: "h1",
                displaySourceTitle: "Audit Round 1 — Opus 5.5 High",
                displayEvent: kind == .finishNotification ? "failed" : nil,
                text: text,
                permissionContext: permissionContext,
                deliveryStatus: .settled,
                deliveryTurnId: nil,
                blockingTurnId: nil,
                queuedAtMs: nil,
                dispatchedAtMs: nil,
                settledAtMs: nil,
                visibility: visibility,
                cleanText: text,
                blocks: [],
                timestampMs: 1_700_000_000
            )
        }

        let failedFinishCard = makeAgentMsg(
            seq: 10,
            kind: .finishNotification,
            visibility: .inlineCard,
            text: "Error: API Error: 422 Budget has been exceeded!"
        )
        let peerInlineCard = makeAgentMsg(
            seq: 11,
            kind: .directMessage,
            visibility: .inlineCard,
            text: "Peer status update card"
        )
        let hiddenCard = makeAgentMsg(
            seq: 12,
            kind: .finishNotification,
            visibility: .hidden,
            text: "Hidden report"
        )
        let directBubble = makeAgentMsg(
            seq: 13,
            kind: .directMessage,
            visibility: .directPromptBubble,
            text: "Delegated task prompt for worker"
        )
        let heartbeatRow = makeAgentMsg(
            seq: 14,
            kind: .heartbeat,
            visibility: .inlineCard,
            text: "Scheduled wakeup"
        )
        let permCard = makeAgentMsg(
            seq: 15,
            kind: .finishNotification,
            visibility: .inlineCard,
            text: "Needs permission",
            permissionContext: FfiPermissionCheckpointRef(
                childAgentId: "ag_child",
                childHostId: "h1",
                permissionRequestId: "req_1",
                title: "Run shell",
                allowedDecisions: ["allow", "deny"]
            )
        )

        XCTAssertTrue(OrbitMacStageLogic.isSuppressedStageAgentMessage(failedFinishCard))
        XCTAssertTrue(OrbitMacStageLogic.isSuppressedStageAgentMessage(peerInlineCard))
        XCTAssertTrue(OrbitMacStageLogic.isSuppressedStageAgentMessage(hiddenCard))
        XCTAssertTrue(OrbitMacStageLogic.isSuppressedStageAgentMessage(permCard))
        XCTAssertFalse(OrbitMacStageLogic.isSuppressedStageAgentMessage(directBubble))
        XCTAssertFalse(OrbitMacStageLogic.isSuppressedStageAgentMessage(heartbeatRow))

        XCTAssertTrue(OrbitMacStageLogic.extractPromptPresentation(from: failedFinishCard).isEmpty)
        XCTAssertTrue(OrbitMacStageLogic.extractPromptPresentation(from: peerInlineCard).isEmpty)
        XCTAssertFalse(OrbitMacStageLogic.extractPromptPresentation(from: directBubble).isEmpty)

        let emptyCounts = FfiTurnWorkCounts(
            editedFileCount: 0, createdFileCount: 0, commandCount: 0, readFileCount: 0,
            searchCount: 0, subagentCount: 0, mcpServerCount: 0, otherToolCount: 0,
            thoughtCount: 0, narrationCount: 0, actionSteps: 0, totalSteps: 0,
            failedCount: 0, deniedCount: 0, unrecoveredFailureCount: 0, additions: 0, deletions: 0
        )
        let cardOnlyTurn = FfiStageTurn(
            key: "turn_card_only",
            turnIndex: 0,
            anchorSeq: 10,
            userPrompt: nil,
            agentMessage: failedFinishCard,
            isCompactionCommand: false,
            foldedSteps: [],
            workCounts: emptyCounts,
            workSummaryLabel: "",
            workSummaryLiveLabel: "",
            workSummaryLiveDetail: nil,
            workSummaryIncludesFailure: false,
            thoughtDurationMs: nil,
            workDurationMs: nil,
            turnDurationMs: nil,
            terminalReply: nil,
            lastAssistantReply: nil,
            notices: [],
            compactions: [],
            liveSegments: [.agentMessage(key: "seg_card", item: failedFinishCard)],
            turnDiffs: [],
            hasError: false,
            hasUnrecoveredError: false,
            hasActiveItem: false,
            startedAtMs: 1_700_000_000,
            completedAtMs: 1_700_000_010,
            latestActivityMs: 1_700_000_010,
            latestVisibleProgressMs: 1_700_000_010,
            hasVisibleBody: true
        )
        let replyItem = FfiTimelineItem.assistantMessage(
            seq: 21, itemId: "a_21", text: "Visible final answer", streaming: false,
            blocks: [], timestampMs: 1_700_000_020
        )
        let mixedTurn = FfiStageTurn(
            key: "turn_mixed",
            turnIndex: 1,
            anchorSeq: 20,
            userPrompt: nil,
            agentMessage: directBubble,
            isCompactionCommand: false,
            foldedSteps: [],
            workCounts: emptyCounts,
            workSummaryLabel: "",
            workSummaryLiveLabel: "",
            workSummaryLiveDetail: nil,
            workSummaryIncludesFailure: false,
            thoughtDurationMs: nil,
            workDurationMs: nil,
            turnDurationMs: nil,
            terminalReply: replyItem,
            lastAssistantReply: replyItem,
            notices: [],
            compactions: [],
            liveSegments: [
                .agentMessage(key: "seg_suppressed", item: failedFinishCard),
                .assistantMessage(key: "seg_reply", item: replyItem),
            ],
            turnDiffs: [],
            hasError: false,
            hasUnrecoveredError: false,
            hasActiveItem: false,
            startedAtMs: 1_700_000_015,
            completedAtMs: 1_700_000_025,
            latestActivityMs: 1_700_000_025,
            latestVisibleProgressMs: 1_700_000_025,
            hasVisibleBody: true
        )

        XCTAssertTrue(OrbitMacStageLogic.isSuppressedEmptyStageTurn(cardOnlyTurn))
        XCTAssertFalse(OrbitMacStageLogic.turnHasVisibleBody(cardOnlyTurn))
        XCTAssertFalse(OrbitMacStageLogic.isSuppressedEmptyStageTurn(mixedTurn))
        XCTAssertTrue(OrbitMacStageLogic.turnHasVisibleBody(mixedTurn))
        XCTAssertEqual(OrbitMacStageLogic.visibleStageSegments(for: mixedTurn).count, 1)
        XCTAssertEqual(OrbitMacStageLogic.countRenderedEntries(turns: [cardOnlyTurn, mixedTurn]), 2)
        XCTAssertEqual(OrbitStageOutlineBuilder.build(turns: [cardOnlyTurn, mixedTurn]).map(\.turnKey), ["turn_mixed"])
        XCTAssertTrue(
            OrbitMacStageLogic.findMatches(query: "Budget has been exceeded", in: [cardOnlyTurn, mixedTurn]).isEmpty,
            "Cmd+F must not match suppressed inline agent-message status cards"
        )
        XCTAssertEqual(
            OrbitMacStageLogic.findMatches(query: "Delegated task prompt", in: [cardOnlyTurn, mixedTurn]).map(\.turnKey),
            ["turn_mixed"]
        )
    }

    @MainActor
    func testSoftMemoryTrimPreservesMarkdownCacheAndSixWarmStageStores() {
        let store = OrbitMacAppStore()
        var seededScopes: [OrbitSessionScopeKey] = []
        for idx in 0..<10 {
            let scope = OrbitSessionScopeKey(hostId: "h_mem", agentId: "ag_\(idx)")
            _ = store.stagePool.store(for: scope)
            seededScopes.append(scope)
        }
        let active = seededScopes[9]
        store.stagePool.pin(active)
        store.fleet.selectSession(hostId: active.hostId, agentId: active.agentId, cwd: "/tmp/proj")
        store.activeStageStore = store.stagePool.existingStore(for: active)

        // Seed OrbitStageMarkdownCache to confirm soft trim does NOT purge hot formatted text,
        // while OS memory pressure (`handleMemoryPressure`) still purges it completely.
        var computeCount = 0
        let key = "soft-trim-preserve-\(UUID().uuidString)"
        _ = OrbitStageMarkdownCache.cachedSegments(cacheKey: key) {
            computeCount += 1
            return []
        }
        XCTAssertEqual(computeCount, 1)

        store.performSoftMemoryTrim()

        _ = OrbitStageMarkdownCache.cachedSegments(cacheKey: key) {
            computeCount += 1
            return []
        }
        XCTAssertEqual(computeCount, 1, "Soft background/idle trim must keep OrbitStageMarkdownCache warm for instant switching")
        // 1 pinned active + 6 recent unpinned = 7 retained warm stores.
        let retainedCount = seededScopes.filter { store.stagePool.existingStoreUntracked(for: $0) != nil }.count
        XCTAssertEqual(retainedCount, 7, "Soft trim must keep active + 6 recent warm stores")

        store.handleMemoryPressure()
        _ = OrbitStageMarkdownCache.cachedSegments(cacheKey: key) {
            computeCount += 1
            return []
        }
        XCTAssertEqual(computeCount, 2, "OS memory pressure must still purge OrbitStageMarkdownCache")
    }

    @MainActor
    func testInspectorSwitchesSynchronouslyWithoutFlickerOrStaleOverviewReserve() throws {
        let suite = "dev.orbit.macos.tests.inspector.switch.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = OrbitMacAppStore()
        let prefs = OrbitMacWindowPreferences(defaults: defaults)
        prefs.isOverviewPanelOpen = true

        // Scope A: Inspector OPEN with Review tab.
        store.sidePanel.setActiveScope(hostId: "h_sw", agentId: "ag_open")
        store.sidePanel.openTab(OrbitSidePanelTab(id: "review", kind: .review, title: "Review"))
        // Scope B: Inspector CLOSED.
        store.sidePanel.setActiveScope(hostId: "h_sw", agentId: "ag_closed")
        store.sidePanel.setOpen(false, in: OrbitSessionScopeKey(hostId: "h_sw", agentId: "ag_closed"))

        let controller = MainWorkspaceWindowController(
            store: store,
            preferences: prefs,
            isPrimaryWindow: false,
            windowAutosaveName: "",
            splitViewAutosaveName: "",
            sidebarMigrationDefaultsKey: "orbit.test.sidebar.\(UUID().uuidString)",
            onOpenCommandPalette: {},
            onOpenSettings: {}
        )
        defer { controller.close() }
        let win = try XCTUnwrap(controller.window)
        win.setContentSize(NSSize(width: 1440, height: 860))
        controller.stageController.viewDidAppear()
        win.layoutIfNeeded()
        let toolbar = try XCTUnwrap(win.toolbar)

        // 1. Switch to Conversation B (Inspector CLOSED) -> synchronously collapsed + Overview docked.
        store.selectSession(hostId: "h_sw", agentId: "ag_closed")
        XCTAssertTrue(controller.inspectorSplitItem.isCollapsed)
        XCTAssertFalse(controller.inspectorHostState.isVisible)
        XCTAssertTrue(controller.inspectorContainerController.view.isHidden)
        XCTAssertFalse(toolbar.items.contains { $0.itemIdentifier == MainWorkspaceWindowController.ToolbarID.inspectorTabStrip })
        XCTAssertEqual(controller.stageController.conversationController.overviewReserveWidth, 320, accuracy: 0.5)

        // 2. Switch to Conversation A (Inspector OPEN) -> synchronously expanded BEFORE next tick,
        //    toolbar tab strip mounted immediately, and Overview undocked synchronously (`0pt` reserve,
        //    zero stale `320pt` crush!).
        store.workbench.focusedInspectorSlot = 1
        store.selectSession(hostId: "h_sw", agentId: "ag_open")
        XCTAssertFalse(controller.inspectorSplitItem.isCollapsed, "Inspector must expand synchronously on Frame 0")
        XCTAssertTrue(controller.inspectorHostState.isVisible)
        XCTAssertFalse(controller.inspectorContainerController.view.isHidden)
        XCTAssertTrue(toolbar.items.contains { $0.itemIdentifier == MainWorkspaceWindowController.ToolbarID.inspectorTabStrip })
        XCTAssertEqual(controller.stageController.conversationController.overviewReserveWidth, 0, accuracy: 0.5)
        XCTAssertEqual(store.workbench.focusedInspectorSlot, 0, "Scope switch must reset transient split focus slot")
        XCTAssertFalse(controller.isInspectorFocused)

        // 3. Switch back to Conversation B (Inspector CLOSED) -> synchronously collapsed on Frame 0
        //    with zero 1-frame linger and Overview immediately re-docked.
        store.selectSession(hostId: "h_sw", agentId: "ag_closed")
        XCTAssertTrue(controller.inspectorSplitItem.isCollapsed, "Inspector must collapse synchronously on Frame 0")
        XCTAssertFalse(controller.inspectorHostState.isVisible)
        XCTAssertTrue(controller.inspectorContainerController.view.isHidden)
        XCTAssertFalse(toolbar.items.contains { $0.itemIdentifier == MainWorkspaceWindowController.ToolbarID.inspectorTabStrip })
        XCTAssertEqual(controller.stageController.conversationController.overviewReserveWidth, 320, accuracy: 0.5)

        // 4. Switch to Conversation A -> Automations -> back to Conversation A:
        //    Automations collapses Inspector non-destructively and returning to A restores it synchronously.
        store.selectSession(hostId: "h_sw", agentId: "ag_open")
        XCTAssertFalse(controller.inspectorSplitItem.isCollapsed)
        store.openAutomations()
        XCTAssertTrue(controller.inspectorSplitItem.isCollapsed)
        XCTAssertTrue(store.sidePanel.isActiveScopeOpen, "Leaving to Automations must not overwrite persisted scope open flag")
        store.selectSession(hostId: "h_sw", agentId: "ag_open")
        XCTAssertFalse(controller.inspectorSplitItem.isCollapsed, "Returning from Automations must restore Inspector synchronously")

        // 5. Narrow window (< 800pt): switching to an open scope keeps Inspector auto-collapsed
        //    until the window widens back >= 824pt.
        win.setContentSize(NSSize(width: 740, height: 760))
        controller.updateResponsiveSidebarCollapseIfNeeded(animated: false)
        store.selectSession(hostId: "h_sw", agentId: "ag_closed")
        store.selectSession(hostId: "h_sw", agentId: "ag_open")
        XCTAssertTrue(controller.inspectorSplitItem.isCollapsed)
        XCTAssertTrue(controller.inspectorAutoCollapsedForNarrowWidth)
        win.setContentSize(NSSize(width: 1440, height: 860))
        controller.updateResponsiveSidebarCollapseIfNeeded(animated: false)
        XCTAssertFalse(controller.inspectorSplitItem.isCollapsed)
        XCTAssertFalse(controller.inspectorAutoCollapsedForNarrowWidth)
    }

    @MainActor
    func testStageTableResizePreservesExactScrollDocumentHeightAndBottomClearance() async throws {
        let store = OrbitMacAppStore()
        let prefs = OrbitMacWindowPreferences()
        prefs.isOverviewPanelOpen = true
        let scope = OrbitSessionScopeKey(hostId: "h_tbl", agentId: "ag_tbl")
        let stageStore = store.stagePool.store(for: scope)
        store.stagePool.pin(scope)
        store.activeStageStore = stageStore
        store.fleet.selectSession(hostId: "h_tbl", agentId: "ag_tbl", cwd: "/tmp/proj")
        store.workspacePanel = .conversation
        store.isDraftNewSession = false

        func span(_ text: String, bold: Bool = false) -> FfiInlineSpan {
            FfiInlineSpan(
                text: text, bold: bold, italic: false, strikethrough: false,
                inlineCode: false, linkUrl: nil, mathMl: nil, mathUnicode: nil, mathComplex: false
            )
        }
        let emptyCounts = FfiTurnWorkCounts(
            editedFileCount: 0, createdFileCount: 0, commandCount: 0, readFileCount: 0,
            searchCount: 0, subagentCount: 0, mcpServerCount: 0, otherToolCount: 0,
            thoughtCount: 0, narrationCount: 0, actionSteps: 0, totalSteps: 0,
            failedCount: 0, deniedCount: 0, unrecoveredFailureCount: 0, additions: 0, deletions: 0
        )
        func makeAgent(running: Bool, latestSeq: UInt64) -> FfiAgentCard {
            FfiAgentCard(
                agentId: "ag_tbl", workspaceId: "ws_tbl", cwd: "/tmp/proj", title: "Table Scroll",
                provider: .antigravity, providerLabel: "Antigravity", model: "gemini-4-neon",
                effort: .xhigh, fastMode: false, mode: .fullAccess,
                statusLabel: running ? "running" : "idle",
                isRunning: running, hasBackgroundTasks: false, hasArmedTimers: false,
                hasRunningSubagents: false, hasPendingAsyncWork: false, isAwaitingPermission: false,
                parentAgentId: nil, parentHostId: nil, archivedAtRfc3339: nil, handle: nil,
                clusterSuggestion: nil, worktreeBranch: nil, taskSummary: nil,
                forkedFromAgentId: nil, forkedAtSeq: nil, acpAgentId: nil, attentionLabel: nil,
                latestSeq: latestSeq, createdAtRfc3339: "2026-12-24T00:00:00Z",
                lastHumanPromptAtRfc3339: "2026-12-24T05:24:30Z",
                updatedAtRfc3339: "2026-12-24T05:24:30Z", isPinned: false, seenSeq: latestSeq,
                isUnread: false, queuedPrompts: [], labels: [:], isPersonalRouter: false,
                isForegroundRunning: running
            )
        }
        let richTableBlock = FfiRichBlock.table(
            alignments: [.left, .left, .left, .left],
            headers: (0..<4).map { FfiTableCell(spans: [span("Col \($0)", bold: true)]) },
            rows: (0..<12).map { r in
                FfiTableRow(cells: (0..<4).map { c in
                    FfiTableCell(spans: [span("Row \(r) Col \(c) with long descriptive Chinese text 测试较长单元格内容换行效果")])
                })
            }
        )
        var turns: [FfiStageTurn] = (0..<26).map { idx in
            let seq = UInt64(idx * 10 + 1)
            let pText = "User prompt \(idx): 测试消息内容"
            let prompt = FfiTimelineItem.userPrompt(
                seq: seq, messageId: "p_\(idx)", text: pText, displayText: pText,
                slashDirective: nil, badges: [], inferredBadges: [],
                blocks: [.paragraph(spans: [span(pText)])],
                timestampMs: 1_700_000_000 + Int64(seq)
            )
            let replyBlocks: [FfiRichBlock] = (idx == 25)
                ? [
                    .heading(level: 3, spans: [span("Summary Table")]),
                    richTableBlock,
                    .paragraph(spans: [span("Final paragraph after table.")]),
                ]
                : (0..<2).map { p in .paragraph(spans: [span("Turn \(idx) paragraph \(p): " + String(repeating: "详细说明文字 ", count: 10))]) }
            let reply = FfiTimelineItem.assistantMessage(
                seq: seq + 1, itemId: "a_\(idx)", text: "Reply \(idx)", streaming: false,
                blocks: replyBlocks, timestampMs: 1_700_000_005 + Int64(seq)
            )
            let diffs: [FfiTurnFileDiffSummary] = (idx == 25)
                ? (0..<12).map { d in FfiTurnFileDiffSummary(path: "apps/macos/Sources/File\(d).swift", additions: 20, deletions: 5) }
                : []
            return FfiStageTurn(
                key: "turn_\(idx)", turnIndex: UInt32(idx), anchorSeq: seq,
                userPrompt: prompt, agentMessage: nil, isCompactionCommand: false,
                foldedSteps: [], workCounts: emptyCounts, workSummaryLabel: "", workSummaryLiveLabel: "",
                workSummaryLiveDetail: nil, workSummaryIncludesFailure: false,
                thoughtDurationMs: nil, workDurationMs: nil, turnDurationMs: nil,
                terminalReply: reply, lastAssistantReply: reply, notices: [], compactions: [],
                liveSegments: [.assistantMessage(key: "seg_\(idx)", item: reply)],
                turnDiffs: diffs, hasError: false, hasUnrecoveredError: false, hasActiveItem: false,
                startedAtMs: 1_700_000_000, completedAtMs: 1_700_000_010,
                latestActivityMs: 1_700_000_010, latestVisibleProgressMs: 1_700_000_010
            )
        }
        stageStore.applyFullStage(
            FfiAgentStage(
                revision: 1, hostId: "h_tbl", agent: makeAgent(running: false, latestSeq: 300), turns: turns,
                pendingPermissions: [], pendingQuestions: [], sessionTurnDiffs: [],
                insights: FfiSessionInsights(touchedFiles: [], backgroundTasks: [], subagents: [], detectedLocalUrls: []),
                latestSeq: 300
            )
        )

        let winController = MainWorkspaceWindowController(
            store: store,
            preferences: prefs,
            isPrimaryWindow: false,
            onOpenCommandPalette: {},
            onOpenSettings: {}
        )
        defer { winController.close() }
        let win = try XCTUnwrap(winController.window)
        win.setContentSize(NSSize(width: 1440, height: 860))
        let stageVC = winController.stageController
        stageVC.viewDidAppear()
        win.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        win.layoutIfNeeded()

        func findScrollView(in view: NSView) -> NSScrollView? {
            if let sv = view as? NSScrollView { return sv }
            for sub in view.subviews { if let f = findScrollView(in: sub) { return f } }
            return nil
        }
        func measureDescendants(in root: NSView, relativeTo doc: NSView) -> (maxY: CGFloat, textMaxY: CGFloat) {
            var maxY: CGFloat = 0
            var textMaxY: CGFloat = 0
            func walk(_ v: NSView) {
                let rect = v.convert(v.bounds, to: doc)
                if rect.maxY.isFinite {
                    maxY = max(maxY, rect.maxY)
                    if v is NSTextView {
                        textMaxY = max(textMaxY, rect.maxY)
                    }
                }
                for sub in v.subviews { walk(sub) }
            }
            walk(root)
            return (maxY, textMaxY)
        }

        let sv = try XCTUnwrap(findScrollView(in: stageVC.view))
        let doc = try XCTUnwrap(sv.documentView)
        let clip = sv.contentView

        func assertBottomReachable(_ step: String) {
            win.layoutIfNeeded()
            let maxY = max(-clip.contentInsets.top, doc.frame.height + clip.contentInsets.bottom - clip.bounds.height)
            clip.setBoundsOrigin(NSPoint(x: 0, y: maxY))
            sv.reflectScrolledClipView(clip)
            RunLoop.current.run(until: Date().addingTimeInterval(0.08))
            win.layoutIfNeeded()
            let desc = measureDescendants(in: doc, relativeTo: doc)
            XCTAssertLessThanOrEqual(
                desc.maxY,
                doc.frame.height + 2.0,
                "[\(step)] descendant maxY (\(desc.maxY)) must never overflow NSScrollView document height (\(doc.frame.height))"
            )
            let clearanceAboveDock = (clip.bounds.maxY - stageVC.visibleBottomDockHeightForTest) - desc.textMaxY
            XCTAssertGreaterThan(
                clearanceAboveDock,
                20.0,
                "[\(step)] bottom text must remain cleanly visible above Composer dock (clearance=\(clearanceAboveDock))"
            )
        }

        // Append running prompt-only turn below the table turn.
        let newPromptText = "请帮我解决下面几件事情：\n1. 去掉卡片展示\n2. 优化切换对话速度\n3. 修复右侧边栏切换闪烁与底部滚动截断"
        let newPrompt = FfiTimelineItem.userPrompt(
            seq: 301, messageId: "p_26", text: newPromptText, displayText: newPromptText,
            slashDirective: nil, badges: [], inferredBadges: [],
            blocks: [
                .paragraph(spans: [span("请帮我解决下面几件事情：")]),
                .listItem(ordered: true, index: 1, checked: nil, depth: 0, spans: [span("去掉卡片展示")]),
                .listItem(ordered: true, index: 2, checked: nil, depth: 0, spans: [span("优化切换对话速度")]),
                .listItem(ordered: true, index: 3, checked: nil, depth: 0, spans: [span("修复右侧边栏切换闪烁与底部滚动截断")]),
            ],
            timestampMs: 1_700_000_500
        )
        let promptTurn = FfiStageTurn(
            key: "turn_26", turnIndex: 26, anchorSeq: 301,
            userPrompt: newPrompt, agentMessage: nil, isCompactionCommand: false,
            foldedSteps: [], workCounts: emptyCounts, workSummaryLabel: "", workSummaryLiveLabel: "",
            workSummaryLiveDetail: nil, workSummaryIncludesFailure: false,
            thoughtDurationMs: nil, workDurationMs: nil, turnDurationMs: nil,
            terminalReply: nil, lastAssistantReply: nil, notices: [], compactions: [],
            liveSegments: [], turnDiffs: [], hasError: false, hasUnrecoveredError: false, hasActiveItem: true,
            startedAtMs: 1_700_000_500, completedAtMs: nil, latestActivityMs: 1_700_000_500, latestVisibleProgressMs: 1_700_000_500
        )
        turns.append(promptTurn)
        stageStore.applyDelta(
            FfiAgentStageDelta(
                revision: 2, hostId: "h_tbl", agent: makeAgent(running: true, latestSeq: 301),
                replaceFromTurnIndex: 26, changedTurns: [promptTurn], totalTurnCount: 27,
                pendingPermissions: [], pendingQuestions: [], sessionTurnDiffs: [],
                insights: FfiSessionInsights(touchedFiles: [], backgroundTasks: [], subagents: [], detectedLocalUrls: []),
                latestSeq: 301, reset: false, auxRevision: 1, auxUnchanged: false,
                windowStartTurnIndex: 0, hasOlderTurns: false, oldestLoadedSeq: 1,
                hasOlderHistory: false, activeTurnKey: "turn_26", pendingPlanApproval: nil
            )
        )
        win.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.20))
        assertBottomReachable("INITIAL_AFTER_PROMPT_APPEND")

        // Narrow -> wide window resize across horizontal-table breakpoint (previously clipped by -504pt!).
        win.setContentSize(NSSize(width: 1100, height: 760))
        win.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.20))
        assertBottomReachable("AFTER_NARROW_RESIZE")

        win.setContentSize(NSSize(width: 1440, height: 860))
        win.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.20))
        assertBottomReachable("AFTER_WIDE_RESIZE")

        // Inspector open -> close transition across table width change.
        winController.applyInspectorCollapsed(false, animated: false)
        win.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        assertBottomReachable("AFTER_INSPECTOR_OPEN")

        winController.applyInspectorCollapsed(true, animated: false)
        win.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        assertBottomReachable("AFTER_INSPECTOR_CLOSE")
    }

    @MainActor
    func testFastScrollViewportWindowPlannerLookaheadHysteresisAndAntiChurn() {
        // Build 100 turns with mixed realistic heights (alternating short 140pt & medium 360pt).
        var orderedKeys: [String] = []
        var framesByKey: [String: CGRect] = [:]
        var cursorY: CGFloat = 0
        for idx in 0..<100 {
            let key = "turn_\(idx)"
            let height: CGFloat = (idx % 2 == 0) ? 140 : 360
            orderedKeys.append(key)
            framesByKey[key] = CGRect(x: 0, y: cursorY, width: 760, height: height)
            cursorY += height
        }
        let totalHeight = cursorY
        let viewportHeight: CGFloat = 800

        // 1. Resting at bottom: pre-expands a generous multi-viewport runway above the viewport.
        let bottomTopY = totalHeight - viewportHeight
        guard case let .update(initialPlan)? = OrbitStageViewportWindowPlanner.plan(
            framesByKey: framesByKey,
            orderedTurnKeys: orderedKeys,
            topY: bottomTopY,
            visibleHeight: viewportHeight,
            velocityPtPerSec: 0,
            isActivelyScrolling: false,
            currentMountedRange: nil
        ) else {
            return XCTFail("Expected initial bottom plan update")
        }
        XCTAssertEqual(initialPlan.mountedRange.upperBound, 99)
        let mountedTopEdgeY = framesByKey[orderedKeys[initialPlan.mountedRange.lowerBound]]!.minY
        XCTAssertGreaterThanOrEqual(
            bottomTopY - mountedTopEdgeY,
            2_100,
            "Initial bottom resting runway must mount at least ~2,200pt above viewport"
        )

        // 2. High-speed upward trackpad flick (-4,000 pt/s): immediately extends directional
        //    lookahead far ahead of the viewport WITHOUT tearing down passed bottom turns!
        let flickTopY = bottomTopY - 600
        guard case let .update(flickPlan)? = OrbitStageViewportWindowPlanner.plan(
            framesByKey: framesByKey,
            orderedTurnKeys: orderedKeys,
            topY: flickTopY,
            visibleHeight: viewportHeight,
            velocityPtPerSec: -4_000,
            isActivelyScrolling: true,
            currentMountedRange: initialPlan.mountedRange
        ) else {
            return XCTFail("Expected fast upward flick to expand directional lookahead runway")
        }
        XCTAssertEqual(
            flickPlan.mountedRange.upperBound,
            99,
            "Active momentum flick must NOT tear down passed turns while under maxLiveMountedTurns"
        )
        let flickMountedTopY = framesByKey[orderedKeys[flickPlan.mountedRange.lowerBound]]!.minY
        XCTAssertGreaterThanOrEqual(
            flickTopY - flickMountedTopY,
            3_800,
            "Fast upward flick (-4000 pt/s) must pre-mount >= 3,800pt runway ahead to eliminate white screens"
        )

        // 3. Hysteresis inside mounted runway: continuing upward inside the pre-mounted runway
        //    returns `.keepCurrent` (0 SwiftUI body evaluations!).
        let midRunwayDecision = OrbitStageViewportWindowPlanner.plan(
            framesByKey: framesByKey,
            orderedTurnKeys: orderedKeys,
            topY: flickTopY - 700,
            visibleHeight: viewportHeight,
            velocityPtPerSec: -2_000,
            isActivelyScrolling: true,
            currentMountedRange: flickPlan.mountedRange
        )
        XCTAssertEqual(
            midRunwayDecision,
            .keepCurrent,
            "Scrolling within already-mounted runway must suppress redundant window updates"
        )

        // 4. Direction reversal (flicking back down toward bottom) hits already-mounted turns
        //    with `.keepCurrent` (zero white flash, zero remount!).
        let reverseDecision = OrbitStageViewportWindowPlanner.plan(
            framesByKey: framesByKey,
            orderedTurnKeys: orderedKeys,
            topY: bottomTopY - 200,
            visibleHeight: viewportHeight,
            velocityPtPerSec: 3_000,
            isActivelyScrolling: true,
            currentMountedRange: flickPlan.mountedRange
        )
        XCTAssertEqual(
            reverseDecision,
            .keepCurrent,
            "Reversing direction during/after flick must reuse kept turns with zero remount churn"
        )

        // 5. Post-scroll settle trim: once live scrolling ends with > restingTrimThresholdTurns
        //    mounted (e.g. after a long marathon flick across 46 turns), far-offscreen turns trim cleanly.
        let oversizedMounted = 40...85 // 46 turns (> 36 resting threshold)
        let settleTopY = framesByKey["turn_50"]!.minY
        guard case let .update(trimmedPlan)? = OrbitStageViewportWindowPlanner.plan(
            framesByKey: framesByKey,
            orderedTurnKeys: orderedKeys,
            topY: settleTopY,
            visibleHeight: viewportHeight,
            velocityPtPerSec: 0,
            isActivelyScrolling: false,
            currentMountedRange: oversizedMounted
        ) else {
            return XCTFail("Expected settled oversized mounted window to trim far-offscreen turns")
        }
        XCTAssertLessThan(trimmedPlan.mountedRange.count, oversizedMounted.count)
        XCTAssertTrue(trimmedPlan.mountedRange.contains(50))
    }

    @MainActor
    func testPreExpandedVisibleTurnWindowSurvivesTopPrependAndScrollbarThumbDrag() {
        // 1. Pre-expanded `OrbitVisibleTurnWindow` unions `mountedFirstKey...mountedLastKey` with
        //    minimum overscan above `firstKey...lastKey` so prepending 10 older turns at index 0
        //    immediately mounts newly prepended turns right above the viewport while keeping
        //    existing mounted turns warm.
        let windowBeforePrepend = OrbitVisibleTurnWindow(
            firstKey: "turn_100",
            lastKey: "turn_102",
            mountedFirstKey: "turn_100",
            mountedLastKey: "turn_120"
        )
        let postPrependKeys = (90..<140).map { "turn_\($0)" }
        let indexByKey = Dictionary(uniqueKeysWithValues: postPrependKeys.enumerated().map { ($0.element, $0.offset) })
        let resolved = OrbitMacStageConversationView.resolveMountedWindowRange(
            visibleTurnWindow: windowBeforePrepend,
            turnCount: postPrependKeys.count,
            overscanAbove: 8,
            overscanBelow: 8,
            indexOfKey: { indexByKey[$0] }
        )
        // turn_100 moved to index 10 -> 10 - 8 = 2 covers newly prepended turns 2..9; mountedLastKey turn_120 = 30 stays warm.
        XCTAssertEqual(resolved, 2...30)

        // 2. Dragging the macOS scrollbar thumb in `.eventTracking` runloop mode (0 height delta,
        //    0 visibleHeight delta, mouse drag event) must NOT be misclassified as a live resize
        //    (otherwise `followBottomForwardIfPinned` fights upward thumb dragging and blanks Stage).
        XCTAssertFalse(
            OrbitMacScrollViewObserver.isEffectiveLiveResize(
                isSplitOrWindowLiveResize: false,
                isLiveScrolling: false,
                isEventTrackingRunLoop: true,
                visibleHeightDelta: 0,
                heightDelta: 0,
                isMouseDragEvent: true
            )
        )
        // Real split-divider drag or window resize MUST still classify as live resize.
        XCTAssertTrue(
            OrbitMacScrollViewObserver.isEffectiveLiveResize(
                isSplitOrWindowLiveResize: true,
                isLiveScrolling: false,
                isEventTrackingRunLoop: true,
                visibleHeightDelta: 0,
                heightDelta: 0,
                isMouseDragEvent: true
            )
        )
        XCTAssertTrue(
            OrbitMacScrollViewObserver.isEffectiveLiveResize(
                isSplitOrWindowLiveResize: false,
                isLiveScrolling: false,
                isEventTrackingRunLoop: true,
                visibleHeightDelta: -24,
                heightDelta: 0,
                isMouseDragEvent: true
            )
        )
    }

    @MainActor
    func testInspectorWarmParkMemoryPurgeAndZeroReflow24TurnSplitSlideSpeed() throws {
        let suite = "orbit.test.inspectorWarmPark.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = OrbitMacAppStore()
        let prefs = OrbitMacWindowPreferences(defaults: defaults)
        prefs.isOverviewPanelOpen = true

        let scope = OrbitSessionScopeKey(hostId: "h_perf", agentId: "ag_perf_split")
        store.sidePanel.setActiveScope(hostId: scope.hostId, agentId: scope.agentId)
        store.sidePanel.openTab(OrbitSidePanelTab(id: "review", kind: .review, title: "Review"))
        store.selectSession(hostId: scope.hostId, agentId: scope.agentId, revealInSidebar: false)

        // Populate 24 rich prose turns into the active Stage store.
        let emptyCounts = FfiTurnWorkCounts(
            editedFileCount: 0, createdFileCount: 0, commandCount: 0, readFileCount: 0,
            searchCount: 0, subagentCount: 0, mcpServerCount: 0, otherToolCount: 0,
            thoughtCount: 0, narrationCount: 0, actionSteps: 0, totalSteps: 0,
            failedCount: 0, deniedCount: 0, unrecoveredFailureCount: 0, additions: 0, deletions: 0
        )
        let sampleSpan = FfiInlineSpan(
            text: "Smooth 120fps right side panel expand and collapse transition without intermediate TextKit reflows across all 24 mounted turns.",
            bold: false, italic: false, strikethrough: false,
            inlineCode: false, linkUrl: nil, mathMl: nil, mathUnicode: nil, mathComplex: false
        )
        let turns: [FfiStageTurn] = (0..<24).map { idx in
            let seq = UInt64(idx * 4 + 1)
            let reply = FfiTimelineItem.assistantMessage(
                seq: seq + 1,
                itemId: "m_\(idx)",
                text: sampleSpan.text,
                streaming: false,
                blocks: [.paragraph(spans: [sampleSpan]), .paragraph(spans: [sampleSpan])],
                timestampMs: 1_700_000_000 + Int64(idx)
            )
            return FfiStageTurn(
                key: "turn_\(idx)",
                turnIndex: UInt32(idx),
                anchorSeq: seq,
                userPrompt: .userPrompt(
                    seq: seq, messageId: "u_\(idx)", text: "Turn \(idx)", displayText: "Turn \(idx)",
                    slashDirective: nil, badges: [], inferredBadges: [], blocks: [], timestampMs: nil
                ),
                agentMessage: nil,
                isCompactionCommand: false,
                foldedSteps: [],
                workCounts: emptyCounts,
                workSummaryLabel: "",
                workSummaryLiveLabel: "",
                workSummaryLiveDetail: nil,
                workSummaryIncludesFailure: false,
                thoughtDurationMs: nil,
                workDurationMs: nil,
                turnDurationMs: nil,
                terminalReply: reply,
                lastAssistantReply: reply,
                notices: [],
                compactions: [],
                liveSegments: [.assistantMessage(key: "seg_\(idx)", item: reply)],
                turnDiffs: [],
                hasError: false,
                hasUnrecoveredError: false,
                hasActiveItem: false,
                startedAtMs: 1_700_000_000,
                completedAtMs: 1_700_000_001,
                latestActivityMs: 1_700_000_001,
                latestVisibleProgressMs: 1_700_000_001
            )
        }
        store.stagePool.store(for: scope).applyFullStage(
            FfiAgentStage(
                revision: 1,
                hostId: scope.hostId,
                agent: nil,
                turns: turns,
                pendingPermissions: [],
                pendingQuestions: [],
                sessionTurnDiffs: [],
                insights: FfiSessionInsights(touchedFiles: [], backgroundTasks: [], subagents: [], detectedLocalUrls: []),
                latestSeq: 200
            )
        )

        let controller = MainWorkspaceWindowController(
            store: store,
            preferences: prefs,
            isPrimaryWindow: false,
            windowAutosaveName: "",
            splitViewAutosaveName: "",
            sidebarMigrationDefaultsKey: "orbit.test.sidebar.\(UUID().uuidString)",
            onOpenCommandPalette: {},
            onOpenSettings: {}
        )
        defer { controller.close() }
        let win = try XCTUnwrap(controller.window)
        win.setContentSize(NSSize(width: 1440, height: 860))
        controller.stageController.viewDidAppear()
        win.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))

        // 1. Simulate 24 animation frames of Stage narrowing (1160 -> 680) on 24 live turns:
        //    zero intermediate width reflows keeps total 24-frame layout cost ultra-low (< 200ms even in Debug).
        let stageVC = controller.stageController
        let gen = stageVC.beginSplitTransition(targetStageWidth: 680, duration: 0.24)
        let t0 = CFAbsoluteTimeGetCurrent()
        for step in 1...24 {
            let w = 1160 - CGFloat(step) * 20
            stageVC.updateSplitTransitionProgress(forStageWidth: w, fromWillLayout: false)
            XCTAssertEqual(stageVC.lockedReadingLaneGeometryForTest.lockedLaneWidth ?? -1, 680, accuracy: 0.5)
            XCTAssertEqual(stageVC.conversationHostingFrameForTest.minX, 0, accuracy: 0.5)
        }
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        stageVC.endSplitTransition(generation: gen)
        XCTAssertLessThan(
            elapsedMs,
            250.0,
            "24 split glide frames across 24 turns must run with zero TextKit reflows (took \(String(format: "%.1f", elapsedMs))ms)"
        )

        // 2. Warm-parked hidden Inspector tears down immediately on `teardownParkedInspectorIfHidden()`.
        controller.applyInspectorCollapsed(true, animated: false)
        controller.inspectorHostState.isVisible = true // simulate 20s warm park while hidden
        XCTAssertTrue(controller.inspectorSplitItem.isCollapsed)
        XCTAssertTrue(controller.inspectorContainerController.view.isHidden)
        controller.teardownParkedInspectorIfHidden()
        XCTAssertFalse(
            controller.inspectorHostState.isVisible,
            "Memory pressure purge hook must tear down warm-parked hidden Inspector immediately"
        )

        // 3. Live visible-window 120Hz CADisplayLink OPEN + CLOSE verification matching
        //    1512x949 + panelWidth=615 + Overview open:
        //    - Must animate smoothly all the way past 320pt -> 615pt (never stopping at 320pt and
        //      teleporting after completion!).
        //    - Must keep `convHost.width` locked at 616pt across all OPEN frames with 0.0pt secondary
        //      shift after completion.
        //    - Animated CLOSE must glide cleanly to collapsed + warm-parked and restore split item bounds.
        XCTAssertEqual(OrbitSplitSlideDisplayLinkDriver.easeOutApple(0), 0, accuracy: 0.0001)
        XCTAssertEqual(OrbitSplitSlideDisplayLinkDriver.easeOutApple(1), 1, accuracy: 0.0001)
        XCTAssertGreaterThan(OrbitSplitSlideDisplayLinkDriver.easeOutApple(0.5), 0.7)
        XCTAssertLessThan(OrbitSplitSlideDisplayLinkDriver.easeOutApple(0.5), 0.95)

        store.sidePanel.setWidth(615, viewportWidth: 1230, persistImmediately: false)
        win.setContentSize(NSSize(width: 1512, height: 949))
        controller.showWindow(nil)
        controller.applyInspectorCollapsed(true, animated: false)
        win.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        let panes = controller.splitViewController.splitView.arrangedSubviews
        XCTAssertEqual(panes[1].frame.width, 1232, accuracy: 1.0)

        controller.applyInspectorCollapsed(false, animated: true)
        var maxMidAnimationInspectorWidth: CGFloat = 0
        var settledFrameAtFinish: CGRect?
        var settledP1WidthAtFinish: CGFloat?
        var settledP2WidthAtFinish: CGFloat?
        for _ in 1...14 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.04))
            if controller.isInspectorTransitionAnimating {
                maxMidAnimationInspectorWidth = max(maxMidAnimationInspectorWidth, panes[2].frame.width)
                XCTAssertEqual(
                    stageVC.conversationHostingFrameForTest.minX,
                    0,
                    accuracy: 0.5,
                    "Scroll host must stay pinned to leading=0 throughout OPEN slide"
                )
                XCTAssertEqual(
                    stageVC.conversationHostingFrameForTest.width,
                    panes[1].frame.width,
                    accuracy: 1.0,
                    "Scroll host must stay 100% full Stage width throughout OPEN slide"
                )
                XCTAssertEqual(
                    stageVC.lockedReadingLaneGeometryForTest.lockedLaneWidth ?? -1,
                    616,
                    accuracy: 1.0,
                    "Inner reading lane width must remain locked at final 616pt throughout OPEN slide"
                )
            } else if settledFrameAtFinish == nil {
                settledFrameAtFinish = stageVC.conversationHostingFrameForTest
                settledP1WidthAtFinish = panes[1].frame.width
                settledP2WidthAtFinish = panes[2].frame.width
            } else {
                // Verify 0.0pt secondary change after expansion completes!
                XCTAssertEqual(stageVC.conversationHostingFrameForTest.minX, settledFrameAtFinish!.minX, accuracy: 0.5)
                XCTAssertEqual(stageVC.conversationHostingFrameForTest.width, settledFrameAtFinish!.width, accuracy: 0.5)
                XCTAssertEqual(panes[1].frame.width, settledP1WidthAtFinish!, accuracy: 0.5)
                XCTAssertEqual(panes[2].frame.width, settledP2WidthAtFinish!, accuracy: 0.5)
            }
        }
        XCTAssertFalse(controller.isInspectorTransitionAnimating)
        XCTAssertFalse(stageVC.isSplitTransitionActive)
        XCTAssertGreaterThan(
            maxMidAnimationInspectorWidth,
            400,
            "120Hz CADisplayLink must animate Inspector smoothly past 320pt toward 615pt (never stall at 320pt)"
        )
        XCTAssertEqual(panes[2].frame.width, 615, accuracy: 1.0)
        XCTAssertEqual(panes[1].frame.width, 616, accuracy: 1.0)
        XCTAssertEqual(stageVC.conversationHostingFrameForTest.minX, 0, accuracy: 0.5)
        XCTAssertEqual(stageVC.conversationHostingFrameForTest.width, 616, accuracy: 1.0)
        XCTAssertEqual(controller.inspectorSplitItem.minimumThickness, CGFloat(OrbitSidePanelScopeModel.minWidth), accuracy: 0.5)
        XCTAssertTrue(controller.inspectorSplitItem.canCollapse)

        // Animated CLOSE: glides cleanly back to collapsed + warm-parked + re-docks Overview.
        controller.applyInspectorCollapsed(true, animated: true)
        for _ in 1...12 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.04))
            if !controller.isInspectorTransitionAnimating { break }
        }
        XCTAssertFalse(controller.isInspectorTransitionAnimating)
        XCTAssertTrue(controller.inspectorSplitItem.isCollapsed)
        XCTAssertTrue(controller.inspectorContainerController.view.isHidden)
        XCTAssertTrue(controller.inspectorHostState.isVisible, "Recently collapsed Inspector stays warm-parked for 20s")
        XCTAssertEqual(controller.inspectorSplitItem.minimumThickness, CGFloat(OrbitSidePanelScopeModel.minWidth), accuracy: 0.5)
        XCTAssertTrue(controller.inspectorSplitItem.canCollapse)
        XCTAssertEqual(panes[1].frame.width, 1232, accuracy: 1.0)
        XCTAssertEqual(stageVC.conversationController.overviewReserveWidth, 320, accuracy: 1.0)
    }

    @MainActor
    func testSidebarAndInspectorSplitTransitionsPreserveScrollAreaAndScrollPosition() throws {
        let suite = "orbit.test.scrollregion.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = OrbitMacAppStore()
        let prefs = OrbitMacWindowPreferences(defaults: defaults)
        prefs.isOverviewPanelOpen = true
        store.workspacePanel = .conversation
        let scope = OrbitSessionScopeKey(hostId: "h1", agentId: "ag_scroll_region_diag")
        store.sidePanel.setActiveScope(hostId: scope.hostId, agentId: scope.agentId)
        store.sidePanel.openTab(OrbitSidePanelTab(id: "review", kind: .review, title: "Review"))
        store.selectSession(hostId: scope.hostId, agentId: scope.agentId, revealInSidebar: false)
        let emptyCounts = FfiTurnWorkCounts(
            editedFileCount: 0, createdFileCount: 0, commandCount: 0, readFileCount: 0,
            searchCount: 0, subagentCount: 0, mcpServerCount: 0, otherToolCount: 0,
            thoughtCount: 0, narrationCount: 0, actionSteps: 0, totalSteps: 0,
            failedCount: 0, deniedCount: 0, unrecoveredFailureCount: 0, additions: 0, deletions: 0
        )
        let longBody = String(
            repeating: "This is a realistic multi-sentence paragraph of assistant prose designed to wrap across multiple lines when the stage column narrows or widens during sidebar and inspector split animations. ",
            count: 6
        )
        let turns: [FfiStageTurn] = (0..<24).map { idx in
            let seq = UInt64(idx * 2 + 1)
            let reply = FfiTimelineItem.assistantMessage(
                seq: seq + 1,
                itemId: "m_\(idx)",
                text: "Turn \(idx) summary: \(longBody)",
                streaming: false,
                blocks: [
                    .paragraph(spans: [
                        FfiInlineSpan(
                            text: "Turn \(idx) summary: \(longBody)",
                            bold: false, italic: false, strikethrough: false,
                            inlineCode: false, linkUrl: nil, mathMl: nil, mathUnicode: nil, mathComplex: false
                        )
                    ])
                ],
                timestampMs: 1_700_000_001
            )
            return FfiStageTurn(
                key: "turn_\(idx)",
                turnIndex: UInt32(idx),
                anchorSeq: seq,
                userPrompt: .userPrompt(
                    seq: seq, messageId: "u_\(idx)", text: "Question \(idx)", displayText: "Question \(idx)",
                    slashDirective: nil, badges: [], inferredBadges: [], blocks: [], timestampMs: nil
                ),
                agentMessage: nil,
                isCompactionCommand: false,
                foldedSteps: [],
                workCounts: emptyCounts,
                workSummaryLabel: "",
                workSummaryLiveLabel: "",
                workSummaryLiveDetail: nil,
                workSummaryIncludesFailure: false,
                thoughtDurationMs: nil,
                workDurationMs: nil,
                turnDurationMs: nil,
                terminalReply: reply,
                lastAssistantReply: reply,
                notices: [],
                compactions: [],
                liveSegments: [.assistantMessage(key: "seg_\(idx)", item: reply)],
                turnDiffs: [],
                hasError: false,
                hasUnrecoveredError: false,
                hasActiveItem: false,
                startedAtMs: 1_700_000_000,
                completedAtMs: 1_700_000_001,
                latestActivityMs: 1_700_000_001,
                latestVisibleProgressMs: 1_700_000_001
            )
        }
        store.stagePool.store(for: scope).applyFullStage(
            FfiAgentStage(
                revision: 1,
                hostId: scope.hostId,
                agent: nil,
                turns: turns,
                pendingPermissions: [],
                pendingQuestions: [],
                sessionTurnDiffs: [],
                insights: FfiSessionInsights(touchedFiles: [], backgroundTasks: [], subagents: [], detectedLocalUrls: []),
                latestSeq: 200
            )
        )

        let controller = MainWorkspaceWindowController(
            store: store,
            preferences: prefs,
            isPrimaryWindow: false,
            windowAutosaveName: "",
            splitViewAutosaveName: "",
            sidebarMigrationDefaultsKey: "orbit.test.sidebar.\(UUID().uuidString)",
            onOpenCommandPalette: {},
            onOpenSettings: {}
        )
        defer { controller.close() }
        let win = try XCTUnwrap(controller.window)
        win.setContentSize(NSSize(width: 1512, height: 949))
        controller.showWindow(nil)
        controller.stageController.viewDidAppear()
        controller.applyInspectorCollapsed(true, animated: false)
        store.sidePanel.setWidth(615, viewportWidth: 1230, persistImmediately: false)
        win.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))

        let stageVC = controller.stageController
        let panes = controller.splitViewController.splitView.arrangedSubviews
        let scrollView = try XCTUnwrap(stageVC.conversationScrollViewForTest)
        let docView = try XCTUnwrap(scrollView.documentView)

        func currentGeometry() -> OrbitMacStageScrollGeometry {
            let clip = scrollView.contentView
            let insets = clip.contentInsets
            return OrbitMacStageScrollGeometry(
                documentHeight: docView.frame.height,
                visibleHeight: clip.bounds.height,
                contentOriginY: clip.bounds.origin.y,
                topInset: insets.top,
                bottomInset: insets.bottom,
                isFlipped: docView.isFlipped
            )
        }

        func assertFullStageScrollArea(_ context: String) {
            let stageW = panes[1].frame.width
            let svInStage = stageVC.view.convert(scrollView.bounds, from: scrollView)
            XCTAssertEqual(stageVC.conversationHostingFrameForTest.minX, 0, accuracy: 0.5, "\(context): convHost minX")
            XCTAssertEqual(stageVC.conversationHostingFrameForTest.width, stageW, accuracy: 1.0, "\(context): convHost width")
            XCTAssertEqual(svInStage.minX, 0, accuracy: 0.5, "\(context): NSScrollView minX must stay pinned at 0")
            XCTAssertEqual(svInStage.width, stageW, accuracy: 1.0, "\(context): NSScrollView width must equal full Stage width")
            XCTAssertEqual(
                docView.frame.width,
                scrollView.contentView.bounds.width,
                accuracy: 1.0,
                "\(context): documentView width must match clipView width (zero horizontal overflow)"
            )
        }

        assertFullStageScrollArea("REST_BOTTOM")
        XCTAssertEqual(currentGeometry().distanceFromBottom, 0, accuracy: 1.0)
        XCTAssertTrue(stageVC.conversationController.isNearBottom)

        // A. Right Inspector OPEN while pinned at bottom (1232 -> 616, doc wraps taller)
        controller.applyInspectorCollapsed(false, animated: true)
        for step in 1...12 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.035))
            assertFullStageScrollArea("RIGHT_OPEN_BOT_\(step)")
            XCTAssertEqual(currentGeometry().distanceFromBottom, 0, accuracy: 1.5, "RIGHT_OPEN_BOT_\(step): stays pinned at bottom")
        }
        XCTAssertFalse(controller.isInspectorTransitionAnimating)
        XCTAssertGreaterThan(docView.frame.height, 11_500, "Narrowing reading column must wrap prose taller")

        // B. Right Inspector CLOSE while pinned at bottom (616 -> 1232, doc wraps shorter)
        controller.applyInspectorCollapsed(true, animated: true)
        for step in 1...12 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.035))
            assertFullStageScrollArea("RIGHT_CLOSE_BOT_\(step)")
            XCTAssertEqual(currentGeometry().distanceFromBottom, 0, accuracy: 1.5, "RIGHT_CLOSE_BOT_\(step): stays pinned at bottom")
        }
        XCTAssertFalse(controller.isInspectorTransitionAnimating)

        // C. Left Sidebar CLOSE & OPEN while pinned at bottom (1232 <-> 1512):
        //    verifies full scroll area, active split protection, and zero `NSTextView.viewDidEndLiveResize` hijack!
        controller.toggleSidebar()
        var sawActiveLeftCloseTransition = false
        for step in 1...10 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.035))
            if stageVC.isSplitTransitionActive { sawActiveLeftCloseTransition = true }
            assertFullStageScrollArea("LEFT_CLOSE_BOT_\(step)")
            XCTAssertEqual(currentGeometry().distanceFromBottom, 0, accuracy: 1.5, "LEFT_CLOSE_BOT_\(step): stays pinned at bottom")
        }
        XCTAssertTrue(sawActiveLeftCloseTransition, "Left sidebar collapse must retain active split transition instead of cancelling on Frame 1")

        controller.toggleSidebar()
        var sawActiveLeftOpenTransition = false
        for step in 1...10 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.035))
            if stageVC.isSplitTransitionActive { sawActiveLeftOpenTransition = true }
            assertFullStageScrollArea("LEFT_OPEN_BOT_\(step)")
            XCTAssertEqual(currentGeometry().distanceFromBottom, 0, accuracy: 1.5, "LEFT_OPEN_BOT_\(step): zero -58pt viewDidEndLiveResize drift")
        }
        XCTAssertTrue(sawActiveLeftOpenTransition, "Left sidebar expand must retain active split transition")
        XCTAssertEqual(currentGeometry().distanceFromBottom, 0, accuracy: 1.0)

        // D. Scrolled UP to middle of conversation:
        //    verifies 0.0pt round-trip drift across Right OPEN -> CLOSE (no -96pt `NSLayoutManager.scrollPoint:` hijack!)
        //    and across Left CLOSE -> OPEN!
        let midTarget = floor((docView.frame.height - scrollView.contentView.bounds.height) * 0.45)
        scrollView.contentView.setBoundsOrigin(NSPoint(x: 0, y: midTarget))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        let restMidOriginY = currentGeometry().contentOriginY
        let restMidActiveTurn = stageVC.conversationController.activeVisibleTurnKey
        XCTAssertEqual(restMidActiveTurn, "turn_10")

        controller.applyInspectorCollapsed(false, animated: true)
        for step in 1...14 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.035))
            assertFullStageScrollArea("RIGHT_OPEN_MID_\(step)")
        }
        XCTAssertEqual(stageVC.conversationController.activeVisibleTurnKey, restMidActiveTurn)

        controller.applyInspectorCollapsed(true, animated: true)
        for step in 1...14 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.035))
            assertFullStageScrollArea("RIGHT_CLOSE_MID_\(step)")
        }
        XCTAssertEqual(stageVC.conversationController.activeVisibleTurnKey, restMidActiveTurn)
        XCTAssertEqual(
            currentGeometry().contentOriginY,
            restMidOriginY,
            accuracy: 1.5,
            "Round-trip Right Inspector OPEN -> CLOSE must return to exact scrolled-up viewport origin (0pt drift)"
        )

        // Left sidebar CLOSE -> OPEN while scrolled up in middle:
        controller.toggleSidebar()
        for step in 1...10 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.035))
            assertFullStageScrollArea("LEFT_CLOSE_MID_\(step)")
        }
        XCTAssertEqual(currentGeometry().contentOriginY, restMidOriginY, accuracy: 1.5)
        controller.toggleSidebar()
        for step in 1...10 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.035))
            assertFullStageScrollArea("LEFT_OPEN_MID_\(step)")
        }
        XCTAssertEqual(currentGeometry().contentOriginY, restMidOriginY, accuracy: 1.5)

        // E. Scrolled deep inside Turn 0 (where `turn_0.minY` is constant and only its height changes):
        //    proportional intra-turn anchoring must scale down on narrow and return cleanly on widen!
        let turn0TargetY: CGFloat = 180
        scrollView.contentView.setBoundsOrigin(NSPoint(x: 0, y: turn0TargetY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        let restTurn0OriginY = currentGeometry().contentOriginY

        controller.applyInspectorCollapsed(false, animated: true)
        for _ in 1...14 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.035))
        }
        XCTAssertGreaterThan(
            currentGeometry().contentOriginY,
            restTurn0OriginY + 20,
            "Proportional anchoring inside Turn 0 must advance origin when Turn 0 wraps taller"
        )

        controller.applyInspectorCollapsed(true, animated: true)
        for _ in 1...14 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.035))
        }
        XCTAssertEqual(
            currentGeometry().contentOriginY,
            restTurn0OriginY,
            accuracy: 2.0,
            "Round-trip OPEN -> CLOSE inside Turn 0 must return to exact reading line"
        )
    }

    @MainActor
    func testNarrowStageToolbarAlignmentResponsiveLaneMetricsAndDragSettle() throws {
        // 1. Pure unit invariants for `OrbitStageLaneMetrics` & ultra-narrow toolbar title/branch allocation.
        XCTAssertEqual(OrbitStageLaneMetrics.horizontalInset(forLaneWidth: 360), 14, accuracy: 0.1)
        XCTAssertEqual(OrbitStageLaneMetrics.horizontalInset(forLaneWidth: 400), 14, accuracy: 0.1)
        XCTAssertEqual(OrbitStageLaneMetrics.horizontalInset(forLaneWidth: 460), 24, accuracy: 0.1)
        XCTAssertEqual(OrbitStageLaneMetrics.horizontalInset(forLaneWidth: 520), 34, accuracy: 0.1)
        XCTAssertEqual(OrbitStageLaneMetrics.horizontalInset(forLaneWidth: 1200), 34, accuracy: 0.1)
        XCTAssertEqual(OrbitStageLaneMetrics.horizontalInset(forLaneWidth: 900, compactMode: true), 14, accuracy: 0.1)
        XCTAssertFalse(OrbitStageLaneMetrics.showsOutlineRail(forLaneWidth: 360))
        XCTAssertFalse(OrbitStageLaneMetrics.showsOutlineRail(forLaneWidth: 459))
        XCTAssertTrue(OrbitStageLaneMetrics.showsOutlineRail(forLaneWidth: 460))
        XCTAssertEqual(
            OrbitStageLaneMetrics.readingColumnWidth(forLaneWidth: 360, maxReadingWidth: 740),
            332,
            accuracy: 0.1
        )

        let ultraNarrowTitle = OrbitToolbarTitleAndBranchLayout.allocateWidths(
            availableWidth: 100,
            titleNaturalWidth: 260,
            branchNaturalWidth: 180,
            spacing: 7,
            maxBranchWidth: 380,
            minTitleFloor: 110
        )
        XCTAssertEqual(ultraNarrowTitle.branchWidth, 0, accuracy: 0.1, "Ultra-narrow toolbar should yield branch stub to title")
        XCTAssertEqual(ultraNarrowTitle.titleWidth, 100, accuracy: 0.1)

        // 2. End-to-end AppKit split window + toolbar + narrow Stage drag settle verification.
        let suite = "orbit.test.narrowstage.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = OrbitMacAppStore()
        let prefs = OrbitMacWindowPreferences(defaults: defaults)
        prefs.isOverviewPanelOpen = true
        store.workspacePanel = .conversation
        let scope = OrbitSessionScopeKey(hostId: "h1", agentId: "ag_narrow_stage")
        store.sidePanel.setActiveScope(hostId: scope.hostId, agentId: scope.agentId)
        store.sidePanel.openTab(OrbitSidePanelTab(id: "side_question", kind: .sideQuestion, title: "侧栏速问"))
        store.selectSession(hostId: scope.hostId, agentId: scope.agentId, revealInSidebar: false)
        let agentCard = FfiAgentCard(
            agentId: scope.agentId,
            workspaceId: "ws1",
            cwd: "/Users/jess/Code/orbit",
            title: "Add fleet upgrades to OrbitMacUpdaterController",
            provider: .antigravity,
            providerLabel: "Antigravity",
            model: "gemini-4-neon",
            effort: .xhigh,
            fastMode: false,
            mode: .fullAccess,
            statusLabel: "Running",
            isRunning: true,
            hasBackgroundTasks: false,
            hasArmedTimers: false,
            hasRunningSubagents: false,
            hasPendingAsyncWork: false,
            isAwaitingPermission: false,
            parentAgentId: nil,
            parentHostId: nil,
            archivedAtRfc3339: nil,
            handle: nil,
            clusterSuggestion: nil,
            worktreeBranch: "feat/macos-perf-streaming-memory",
            taskSummary: nil,
            forkedFromAgentId: nil,
            forkedAtSeq: nil,
            acpAgentId: nil,
            attentionLabel: nil,
            latestSeq: 500,
            createdAtRfc3339: "2026-12-24T00:00:00Z",
            lastHumanPromptAtRfc3339: "2026-12-24T07:00:00Z",
            updatedAtRfc3339: "2026-12-24T07:00:00Z",
            isPinned: false,
            seenSeq: 500,
            isUnread: false,
            queuedPrompts: [],
            labels: [:],
            isPersonalRouter: false,
            isForegroundRunning: true,
            foregroundPhase: .thinking
        )
        let emptyCounts = FfiTurnWorkCounts(
            editedFileCount: 0, createdFileCount: 0, commandCount: 0, readFileCount: 0,
            searchCount: 0, subagentCount: 0, mcpServerCount: 0, otherToolCount: 0,
            thoughtCount: 0, narrationCount: 0, actionSteps: 0, totalSteps: 0,
            failedCount: 0, deniedCount: 0, unrecoveredFailureCount: 0, additions: 0, deletions: 0
        )
        let longBody = String(
            repeating: "This is a multi-line paragraph verifying narrow Stage wrapping and scroll bottom alignment when the right side panel takes most of the window width. ",
            count: 5
        )
        let makeSpan: (String, Bool) -> FfiInlineSpan = { text, bold in
            FfiInlineSpan(
                text: text, bold: bold, italic: false, strikethrough: false,
                inlineCode: false, linkUrl: nil, mathMl: nil, mathUnicode: nil, mathComplex: false
            )
        }
        let heavyTableRows: [FfiTableRow] = (0..<5).map { r in
            FfiTableRow(cells: [
                FfiTableCell(spans: [makeSpan("M-0\(r + 1)", true)]),
                FfiTableCell(spans: [makeSpan("Narrow Stage layout & toolbar constraint parity", false)]),
                FfiTableCell(spans: [makeSpan("Reclaim 40pt horizontal inset and keep titleBreadcrumb strictly inside Stage segment.", false)]),
            ])
        }
        var turns: [FfiStageTurn] = (0..<36).map { idx in
            let seq = UInt64(idx * 4 + 1)
            var blocks: [FfiRichBlock] = [
                .heading(level: 3, spans: [makeSpan("Heading \(idx): Narrow Stage Verification", true)]),
                .paragraph(spans: [makeSpan("Turn \(idx): \(longBody)", false)]),
            ]
            if idx == 35 {
                blocks.append(
                    .table(
                        alignments: [.left, .left, .left],
                        headers: [
                            FfiTableCell(spans: [makeSpan("ID", true)]),
                            FfiTableCell(spans: [makeSpan("Area", true)]),
                            FfiTableCell(spans: [makeSpan("Verification", true)]),
                        ],
                        rows: heavyTableRows
                    )
                )
            }
            let reply = FfiTimelineItem.assistantMessage(
                seq: seq + 1, itemId: "m_\(idx)", text: "Turn \(idx): \(longBody)",
                streaming: false,
                blocks: blocks,
                timestampMs: 1_700_000_001
            )
            return FfiStageTurn(
                key: "turn_\(idx)", turnIndex: UInt32(idx), anchorSeq: seq,
                userPrompt: .userPrompt(
                    seq: seq, messageId: "u_\(idx)", text: "Prompt \(idx)", displayText: "Prompt \(idx)",
                    slashDirective: nil, badges: [], inferredBadges: [], blocks: [], timestampMs: nil
                ),
                agentMessage: nil, isCompactionCommand: false, foldedSteps: [],
                workCounts: emptyCounts, workSummaryLabel: "", workSummaryLiveLabel: "",
                workSummaryLiveDetail: nil, workSummaryIncludesFailure: false,
                thoughtDurationMs: nil, workDurationMs: nil, turnDurationMs: nil,
                terminalReply: reply, lastAssistantReply: reply, notices: [], compactions: [],
                liveSegments: [.assistantMessage(key: "seg_\(idx)", item: reply)],
                turnDiffs: [], hasError: false, hasUnrecoveredError: false, hasActiveItem: false,
                startedAtMs: 1_700_000_000, completedAtMs: 1_700_000_001,
                latestActivityMs: 1_700_000_001, latestVisibleProgressMs: 1_700_000_001
            )
        }
        let activeItems: [FfiTimelineItem] = [
            .assistantThinking(seq: 491, itemId: "th_1", text: "Checking toolbar and narrow stage", headline: "Checking", timestampMs: 1_700_000_010),
            .toolCall(seq: 492, callId: "c1", status: .completed, summaryTitle: "Read OrbitStageContainerViewController.swift", previewBody: nil, detail: .fileRead(path: "apps/macos/Sources/Stage/OrbitStageContainerViewController.swift", startLine: nil, endLine: nil), stepDescriptor: nil, diffFiles: [], timestampMs: 1_700_000_011),
            .assistantThinking(seq: 493, itemId: "th_2", text: "Still thinking...", headline: "Thinking", timestampMs: 1_700_000_012),
        ]
        let activeSummary = FfiWorkSummaryResult(counts: emptyCounts, label: "Worked", liveLabel: "Thinking…", liveDetail: nil, labelIncludesFailure: false)
        turns.append(FfiStageTurn(
            key: "turn_36", turnIndex: 36, anchorSeq: 490,
            userPrompt: .userPrompt(
                seq: 490, messageId: "u_36", text: "Narrow Stage active turn", displayText: "Narrow Stage active turn",
                slashDirective: nil, badges: [], inferredBadges: [], blocks: [], timestampMs: nil
            ),
            agentMessage: nil, isCompactionCommand: false, foldedSteps: [],
            workCounts: emptyCounts, workSummaryLabel: "Worked", workSummaryLiveLabel: "Thinking…",
            workSummaryLiveDetail: nil, workSummaryIncludesFailure: false,
            thoughtDurationMs: 4000, workDurationMs: nil, turnDurationMs: nil,
            terminalReply: nil, lastAssistantReply: nil, notices: [], compactions: [],
            liveSegments: [.stepGroup(key: "sg_36", firstSeq: 491, items: activeItems, summary: activeSummary, thoughtDurationMs: 4000, workDurationMs: nil, startedAtMs: 1_700_000_010, latestActivityMs: 1_700_000_012, hasFollowingContent: false, hasRunningStep: true, workOrdinal: 0, foldHint: nil)],
            turnDiffs: [], hasError: false, hasUnrecoveredError: false, hasActiveItem: true,
            startedAtMs: 1_700_000_010, completedAtMs: nil,
            latestActivityMs: 1_700_000_012, latestVisibleProgressMs: 1_700_000_012
        ))
        store.stagePool.store(for: scope).applyFullStage(
            FfiAgentStage(
                revision: 1, hostId: scope.hostId, agent: agentCard, turns: turns,
                pendingPermissions: [], pendingQuestions: [], sessionTurnDiffs: [],
                insights: FfiSessionInsights(touchedFiles: [], backgroundTasks: [], subagents: [], detectedLocalUrls: []),
                latestSeq: 500
            )
        )

        let controller = MainWorkspaceWindowController(
            store: store, preferences: prefs, isPrimaryWindow: false,
            windowAutosaveName: "",
            splitViewAutosaveName: "",
            sidebarMigrationDefaultsKey: "orbit.test.sidebar.\(UUID().uuidString)",
            onOpenCommandPalette: {}, onOpenSettings: {}
        )
        defer { controller.close() }
        let win = try XCTUnwrap(controller.window)
        win.setContentSize(NSSize(width: 1512, height: 949))
        controller.showWindow(nil)
        controller.stageController.viewDidAppear()
        controller.applyInspectorCollapsed(false, animated: false)
        win.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.30))

        let splitView = controller.splitViewController.splitView
        let panes = splitView.arrangedSubviews
        let stageVC = controller.stageController
        let scrollView = try XCTUnwrap(stageVC.conversationScrollViewForTest)
        let docView = try XCTUnwrap(scrollView.documentView)

        XCTAssertEqual(stageVC.outlineRailHostingView?.isHidden, false, "Outline rail should show on wide Stage")

        func widestTextView(in root: NSView) -> NSTextView? {
            var best: NSTextView?
            func visit(_ view: NSView) {
                if let tv = view as? NSTextView, !tv.isHidden, tv.frame.width > 40 {
                    if best == nil || tv.frame.width > (best?.frame.width ?? 0) {
                        best = tv
                    }
                }
                for child in view.subviews {
                    visit(child)
                }
            }
            visit(root)
            return best
        }

        // Verify wide Stage (Inspector closed, Overview docked -> laneWidth ~912pt > 808pt)
        // centers BOTH the conversation column AND the bottom Composer symmetrically to 0pt delta.
        controller.applyInspectorCollapsed(true, animated: false)
        win.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))

        let wideDockedLaneFrame = stageVC.conversationLaneView.frame
        XCTAssertGreaterThan(wideDockedLaneFrame.width, 820, "Wide docked lane must exceed 740+68pt to exercise horizontal centering")
        let bottomHost = try XCTUnwrap(stageVC.bottomDockHostingViewForTest)
        let composerTV = try XCTUnwrap(widestTextView(in: bottomHost), "Expected rendered Composer NSTextView")
        let wideDockedComposerRect = composerTV.convert(composerTV.bounds, to: stageVC.view)
        let wideDockedLeftGutter = wideDockedComposerRect.minX - wideDockedLaneFrame.minX
        let wideDockedRightGutter = wideDockedLaneFrame.maxX - wideDockedComposerRect.maxX
        XCTAssertEqual(
            wideDockedComposerRect.midX,
            wideDockedLaneFrame.midX,
            accuracy: 2.0,
            "Wide docked Stage Composer must be centered inside conversationLaneView (not flush left)"
        )
        XCTAssertEqual(
            wideDockedLeftGutter,
            wideDockedRightGutter,
            accuracy: 2.0,
            "Wide docked Stage Composer left/right gutters must be symmetric"
        )
        let stageProseTV = try XCTUnwrap(
            widestTextView(in: docView),
            "Expected rendered full-width Stage prose NSTextView"
        )
        XCTAssertGreaterThan(stageProseTV.frame.width, 500, "Expected full-width assistant paragraph, not narrow user bubble")
        let stageProseRect = stageProseTV.convert(stageProseTV.bounds, to: stageVC.view)
        XCTAssertEqual(
            wideDockedComposerRect.midX,
            stageProseRect.midX,
            accuracy: 2.0,
            "Wide Stage Composer and conversation prose column must share the exact same center axis"
        )

        // Verify wide Stage with Overview CLOSED (laneWidth ~1232pt) also centers symmetrically.
        prefs.isOverviewPanelOpen = false
        stageVC.syncOverviewLayout(deferStoreMutations: false)
        win.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        let wideFullLaneFrame = stageVC.conversationLaneView.frame
        XCTAssertGreaterThan(wideFullLaneFrame.width, 1100, "Undocked wide Stage lane should span full Stage width")
        let wideFullComposerRect = composerTV.convert(composerTV.bounds, to: stageVC.view)
        XCTAssertEqual(
            wideFullComposerRect.midX,
            wideFullLaneFrame.midX,
            accuracy: 2.0,
            "Undocked wide Stage Composer must stay centered inside full Stage lane"
        )
        prefs.isOverviewPanelOpen = true
        stageVC.syncOverviewLayout(deferStoreMutations: false)

        // Re-open Inspector for the narrow-Stage drag test below.
        controller.applyInspectorCollapsed(false, animated: false)
        win.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))

        // Live-drag Divider 1 down to minimum Stage width (360pt) and settle.
        OrbitMacResizePerformanceState.shared.isDraggingSplitDivider = true
        for targetStageW: CGFloat in [750, 560, 440, 360] {
            let sidebarEdge = panes[0].frame.maxX
            splitView.setPosition(sidebarEdge + targetStageW, ofDividerAt: 1)
            splitView.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        OrbitMacResizePerformanceState.shared.isDraggingSplitDivider = false
        controller.updateTitleBreadcrumbMaxWidth()
        stageVC.finishLiveSplitDividerDrag()
        win.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))

        let narrowLaneFrame = stageVC.conversationLaneView.frame
        let narrowComposerRect = composerTV.convert(composerTV.bounds, to: stageVC.view)
        XCTAssertEqual(
            narrowComposerRect.midX,
            narrowLaneFrame.midX,
            accuracy: 2.0,
            "Narrow Stage Composer must remain symmetrically centered inside the 360pt lane"
        )
        XCTAssertGreaterThan(
            narrowComposerRect.width,
            285,
            "Narrow Stage Composer must benefit from the reclaimed 14pt horizontal inset"
        )

        let div1X = panes[1].frame.maxX
        let stageW = panes[1].frame.width
        XCTAssertLessThanOrEqual(stageW, 365, "Stage should be squeezed to minimum thickness ~360pt")
        XCTAssertEqual(stageVC.outlineRailHostingView?.isHidden, true, "Outline rail should tuck cleanly when Stage < 460pt")
        XCTAssertLessThanOrEqual(
            stageVC.conversationController.effectiveReadingColumnWidth ?? 740,
            340,
            "Resting reading column width must update for narrow Stage turn-height caching"
        )

        // Verify toolbar `titleBreadcrumb` stays strictly left of Divider 1 with room for `[☰ ···]`
        // and `inspectorTabStrip` starts cleanly to the right of Divider 1!
        let toolbar = try XCTUnwrap(win.toolbar)
        let titleItem = try XCTUnwrap(toolbar.items.first(where: { $0.itemIdentifier == MainWorkspaceWindowController.ToolbarID.titleBreadcrumb }))
        let titleView = try XCTUnwrap(titleItem.view)
        let titleRect = titleView.convert(titleView.bounds, to: nil)
        XCTAssertLessThanOrEqual(
            titleRect.maxX,
            div1X - 80,
            "titleBreadcrumb (\(Int(titleRect.maxX))) must stay well left of Divider 1 (\(Int(div1X))) so [☰ ···] never collides with the divider"
        )
        let tabItem = try XCTUnwrap(toolbar.items.first(where: { $0.itemIdentifier == MainWorkspaceWindowController.ToolbarID.inspectorTabStrip }))
        let tabView = try XCTUnwrap(tabItem.view)
        let tabRect = tabView.convert(tabView.bounds, to: nil)
        XCTAssertGreaterThanOrEqual(
            tabRect.minX,
            div1X - 1.0,
            "inspectorTabStrip (\(Int(tabRect.minX))) must stay right of Divider 1 (\(Int(div1X)))"
        )

        // Verify exact scroll bottom pinning & zero phantom trailing white gap after narrow drag settle.
        let clip = scrollView.contentView
        let geo = OrbitMacStageScrollGeometry(
            documentHeight: docView.frame.height,
            visibleHeight: clip.bounds.height,
            contentOriginY: clip.bounds.origin.y,
            topInset: clip.contentInsets.top,
            bottomInset: clip.contentInsets.bottom,
            isFlipped: docView.isFlipped
        )
        XCTAssertLessThanOrEqual(geo.distanceFromBottom, 2.0, "Narrow Stage drag must preserve exact bottom pin")
        XCTAssertTrue(stageVC.conversationController.isNearBottom)

        // Widen back to wide Stage and verify Outline Rail restores + reading column width bucket updates.
        let sidebarEdge = panes[0].frame.maxX
        splitView.setPosition(sidebarEdge + 760, ofDividerAt: 1)
        splitView.layoutSubtreeIfNeeded()
        controller.updateTitleBreadcrumbMaxWidth()
        stageVC.finishLiveSplitDividerDrag()
        win.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.20))

        XCTAssertEqual(stageVC.outlineRailHostingView?.isHidden, false, "Outline rail must restore when Stage widens >= 460pt")
        XCTAssertGreaterThanOrEqual(
            stageVC.conversationController.effectiveReadingColumnWidth ?? 0,
            680,
            "Resting reading column width must restore when Stage widens"
        )
    }
}

private final class OrbitMockLinkURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var responses: [String: (status: Int, contentType: String, body: Data)] = [:]

    static func setResponses(_ map: [String: (Int, String, Data)]) {
        lock.lock()
        responses = map
        lock.unlock()
    }

    static func clear() {
        lock.lock()
        responses = [:]
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let entry: (status: Int, contentType: String, body: Data)? = {
            guard let url = request.url else { return nil }
            Self.lock.lock()
            defer { Self.lock.unlock() }
            return Self.responses[url.absoluteString]
        }()
        guard let url = request.url, let entry else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        guard let response = HTTPURLResponse(
            url: url,
            statusCode: entry.status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": entry.contentType]
        ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: entry.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
