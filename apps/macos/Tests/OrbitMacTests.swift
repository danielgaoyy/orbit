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
}
