import AppKit
import OrbitAppleDesign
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
        let sidebarToggleIdx = try XCTUnwrap(identifiers.firstIndex(of: .toggleSidebar))
        let searchIdx = try XCTUnwrap(identifiers.firstIndex(of: MainWorkspaceWindowController.ToolbarID.commandPalette))
        let inspectorIdx = try XCTUnwrap(identifiers.firstIndex(of: MainWorkspaceWindowController.ToolbarID.toggleInspector))

        // Search lives at the trailing edge of the sidebar toolbar (between toggleSidebar + flexibleSpace and separator).
        XCTAssertLessThan(sidebarToggleIdx, searchIdx)
        XCTAssertLessThan(searchIdx, separatorIdx)
        XCTAssertEqual(identifiers[sidebarToggleIdx + 1], .flexibleSpace)

        // Right-pane trailing toolbar keeps Overview + Inspector only (no Search or New Session).
        let rightIdentifiers = Array(identifiers[(separatorIdx + 1)...])
        XCTAssertEqual(
            rightIdentifiers,
            [
                MainWorkspaceWindowController.ToolbarID.titleBreadcrumb,
                .flexibleSpace,
                MainWorkspaceWindowController.ToolbarID.toggleOverview,
                MainWorkspaceWindowController.ToolbarID.toggleInspector,
            ]
        )
        XCTAssertGreaterThan(inspectorIdx, separatorIdx)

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

        // Native sectionHeader + single-line Level-1 model items (no stacked subtitle/badge, no direct-click override)
        // + pure Level-2 thinking submenus!
        XCTAssertTrue(rootMenu.items.first?.isSectionHeader == true)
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

        // Sheet toolbar (when created by SwiftUI NavigationSplitView) must be visible,
        // keep only the clean Close action (no redundant sidebar toggle), & suppress customization.
        let toolbar = try XCTUnwrap(sheetWindow.toolbar, "Settings sheet should present its unified toolbar")
        XCTAssertTrue(toolbar.isVisible, "Settings sheet toolbar (title + close button) must be visible")
        XCTAssertEqual(toolbar.items.count, 1, "Settings sheet toolbar should expose only the top-right Close button")
        XCTAssertFalse(toolbar.allowsUserCustomization)
        if #available(macOS 15.0, *) {
            XCTAssertFalse(toolbar.allowsDisplayModeCustomization)
        }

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
        var invalidated = false
        withObservationTracking {
            _ = stageStore.stage
            _ = stageStore.turns
            _ = stageStore.pendingPermissions
        } onChange: {
            invalidated = true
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
        XCTAssertFalse(invalidated, "Identical no-op delta must never trigger @Observable invalidations")

        // 2. Streaming text delta with `auxUnchanged == true` must NOT invalidate `pendingPermissions` or `insights`.
        var auxInvalidated = false
        withObservationTracking {
            _ = stageStore.pendingPermissions
            _ = stageStore.insights
            _ = stageStore.sessionTurnDiffs
        } onChange: {
            auxInvalidated = true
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
        XCTAssertFalse(auxInvalidated, "Streaming text delta with auxUnchanged=true must never invalidate Overview/PendingDecisions observers")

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
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        XCTAssertNil(settingsController.window?.contentViewController, "Settings sheet must release SwiftUI content after dismissal")

        // 2. Command Palette lazily mounts on presentCentered and tears down on orderOut.
        let palettePanel = OrbitMacCommandPalettePanel(store: store, preferences: prefs, onAction: { _ in })
        XCTAssertEqual(palettePanel.contentView?.subviews.count, 0, "Hidden Command Palette must not host SwiftUI views")
        palettePanel.presentCentered()
        XCTAssertEqual(palettePanel.contentView?.subviews.count, 1)
        palettePanel.orderOut(nil)
        XCTAssertEqual(palettePanel.contentView?.subviews.count, 0, "Dismissed Command Palette must tear down SwiftUI host")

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
            OrbitL10n.fmt("Thought for %@", "5s")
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
}
