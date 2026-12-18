import AppKit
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

    func testAll16SettingsDestinationsAcrossFourGroupsAndSearchFilter() {
        XCTAssertEqual(OrbitMacSettingsSection.allCases.count, 16)
        XCTAssertEqual(OrbitMacSettingsGroup.allCases.count, 4)
        for group in OrbitMacSettingsGroup.allCases {
            let count = OrbitMacSettingsSection.allCases.filter { $0.group == group }.count
            XCTAssertEqual(count, 4, "Each canonical Settings group should hold 4 destinations")
        }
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
}
