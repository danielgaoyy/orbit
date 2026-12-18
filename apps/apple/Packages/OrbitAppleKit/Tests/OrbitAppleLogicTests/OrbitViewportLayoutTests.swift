import OrbitAppleLogic
import XCTest

final class OrbitViewportLayoutTests: XCTestCase {
    func testStandardIPhonePortraitAndLandscapeNeverMisclassifyAsSplit() {
        let portrait = OrbitViewportLayoutClassifier.classify(
            OrbitViewportGeometry(
                width: 393,
                height: 852,
                horizontalSizeClass: .compact,
                verticalSizeClass: .regular
            )
        )
        XCTAssertEqual(portrait.layoutClass, .compactPortrait)
        XCTAssertFalse(portrait.supportsPersistentSidebar)
        XCTAssertFalse(portrait.supportsInlineInspector)
        XCTAssertEqual(portrait.inspectorPresentation, .sheet)

        // Wide but short iPhone landscape (844x390) MUST stay `.compactLandscape`, never split/book.
        let landscape = OrbitViewportLayoutClassifier.classify(
            OrbitViewportGeometry(
                width: 844,
                height: 390,
                horizontalSizeClass: .regular,
                verticalSizeClass: .compact
            )
        )
        XCTAssertEqual(landscape.layoutClass, .compactLandscape)
        XCTAssertFalse(landscape.supportsPersistentSidebar)
        XCTAssertFalse(landscape.supportsInlineInspector)
        XCTAssertEqual(landscape.inspectorPresentation, .sheet)
    }

    func testIPhoneDuoOuterScreenRemainsCompactInBothOrientations() {
        let outerPortrait = OrbitViewportLayoutClassifier.classify(
            OrbitViewportGeometry(
                width: 466,
                height: 678,
                horizontalSizeClass: .compact,
                verticalSizeClass: .regular
            )
        )
        XCTAssertEqual(outerPortrait.layoutClass, .compactPortrait)
        XCTAssertEqual(outerPortrait.inspectorPresentation, .sheet)

        let outerLandscape = OrbitViewportLayoutClassifier.classify(
            OrbitViewportGeometry(
                width: 678,
                height: 466,
                horizontalSizeClass: .regular,
                verticalSizeClass: .compact
            )
        )
        XCTAssertEqual(outerLandscape.layoutClass, .compactLandscape)
        XCTAssertFalse(outerLandscape.supportsInlineInspector)
    }

    func testIPhoneDuoUnfoldedBookGeometryAndVerticalHingeClearance() {
        let hinge = OrbitReservedRegion(kind: .division, x: 309, y: 0, width: 8, height: 890)
        let innerPortrait = OrbitViewportLayoutClassifier.classify(
            OrbitViewportGeometry(
                width: 626,
                height: 890,
                horizontalSizeClass: .regular,
                verticalSizeClass: .regular,
                reservedRegions: [hinge]
            )
        )
        XCTAssertEqual(innerPortrait.layoutClass, .duoBook)
        XCTAssertFalse(innerPortrait.supportsPersistentSidebar)
        XCTAssertTrue(innerPortrait.supportsInlineInspector)
        XCTAssertEqual(innerPortrait.inspectorPresentation, .inlineBookPane)
        XCTAssertEqual(innerPortrait.verticalHingeClearance, 24, accuracy: 0.01)
        XCTAssertGreaterThanOrEqual(innerPortrait.preferredInlineInspectorWidth, 260)

        // Even when UIKit reports `.compact` verticalSizeClass on phone-idiom landscape,
        // unfolded Duo inner 890x626 (height >= 540) MUST still classify as `.duoBook`!
        let innerLandscapeCompactTrait = OrbitViewportLayoutClassifier.classify(
            OrbitViewportGeometry(
                width: 890,
                height: 626,
                horizontalSizeClass: .regular,
                verticalSizeClass: .compact
            )
        )
        XCTAssertEqual(innerLandscapeCompactTrait.layoutClass, .duoBook)
        XCTAssertTrue(innerLandscapeCompactTrait.supportsInlineInspector)
        XCTAssertEqual(innerLandscapeCompactTrait.inspectorPresentation, .inlineBookPane)
    }

    func testIPhoneDuoTabletopPostureAndSoftwareKeyboardLiftRule() {
        let crease = OrbitReservedRegion(kind: .division, x: 0, y: 309, width: 890, height: 8)

        let idleTabletop = OrbitViewportLayoutClassifier.classify(
            OrbitViewportGeometry(
                width: 890,
                height: 626,
                horizontalSizeClass: .regular,
                verticalSizeClass: .regular,
                reservedRegions: [crease],
                isSoftwareKeyboardVisible: false
            )
        )
        XCTAssertEqual(idleTabletop.layoutClass, .duoTabletop)
        XCTAssertEqual(idleTabletop.tabletopComposerPlacement, .lowerHalfDocked)
        XCTAssertEqual(idleTabletop.tabletopUpperPaneHeight ?? 0, 309, accuracy: 0.01)
        XCTAssertEqual(idleTabletop.tabletopLowerPaneHeight ?? 0, 309, accuracy: 0.01)
        XCTAssertEqual(idleTabletop.horizontalHingeHeight, 24, accuracy: 0.01)

        // When software keyboard appears in tabletop (even under phone-idiom `.compact` vertical
        // trait), composer lifts above the crease and `tabletopEffectiveUpperPaneHeight` reflects
        // the exact remaining height above the taller of crease vs keyboard!
        let typingTabletop = OrbitViewportLayoutClassifier.classify(
            OrbitViewportGeometry(
                width: 890,
                height: 626,
                horizontalSizeClass: .regular,
                verticalSizeClass: .compact,
                reservedRegions: [crease],
                isSoftwareKeyboardVisible: true,
                keyboardHeight: 360
            )
        )
        XCTAssertEqual(typingTabletop.layoutClass, .duoTabletop)
        XCTAssertEqual(typingTabletop.tabletopComposerPlacement, .liftedAboveCrease)
        XCTAssertEqual(typingTabletop.tabletopUpperPaneHeight ?? 0, 309, accuracy: 0.01)
        XCTAssertEqual(typingTabletop.tabletopEffectiveUpperPaneHeight ?? 0, 266, accuracy: 0.01)
    }

    func testHeaderOcclusionAvoidsCornerCameraAndIgnoresCenteredDynamicIsland() {
        let trailingCamera = OrbitReservedRegion(kind: .occlusion, x: 576, y: 12, width: 28, height: 28)
        let withCamera = OrbitViewportLayoutClassifier.classify(
            OrbitViewportGeometry(
                width: 626,
                height: 890,
                reservedRegions: [trailingCamera]
            )
        )
        XCTAssertEqual(withCamera.headerLeadingOcclusionInset, 0, accuracy: 0.01)
        XCTAssertEqual(withCamera.headerTrailingOcclusionInset, 58, accuracy: 0.01)

        let dynamicIsland = OrbitReservedRegion(kind: .occlusion, x: 136, y: 11, width: 121, height: 37)
        let withIsland = OrbitViewportLayoutClassifier.classify(
            OrbitViewportGeometry(
                width: 393,
                height: 852,
                reservedRegions: [dynamicIsland]
            )
        )
        XCTAssertEqual(withIsland.headerLeadingOcclusionInset, 0, accuracy: 0.01)
        XCTAssertEqual(withIsland.headerTrailingOcclusionInset, 0, accuracy: 0.01)
    }

    func testExpandedIPadMacOSLayoutDrawerPanAndInspectorPromotion() {
        let compact = OrbitViewportLayoutClassifier.classify(
            OrbitViewportGeometry(width: 466, height: 678)
        )
        let book = OrbitViewportLayoutClassifier.classify(
            OrbitViewportGeometry(width: 626, height: 890)
        )
        let expanded = OrbitViewportLayoutClassifier.classify(
            OrbitViewportGeometry(width: 1194, height: 834)
        )
        XCTAssertEqual(expanded.layoutClass, .expanded)
        XCTAssertTrue(expanded.supportsPersistentSidebar)
        XCTAssertTrue(expanded.supportsInlineInspector)
        XCTAssertEqual(expanded.inspectorPresentation, .inlineSplitInspector)

        // Drawer pan gates strictly on `!isSidebarVisible`, never `!isSplitLayout`.
        XCTAssertTrue(OrbitViewportLayoutClassifier.shouldAllowDrawerOpenPan(isSidebarVisible: false))
        XCTAssertFalse(OrbitViewportLayoutClassifier.shouldAllowDrawerOpenPan(isSidebarVisible: true))

        // Seamless Sheet <-> Inline Book <-> Inline Split inspector promotion on fold resize.
        XCTAssertEqual(
            OrbitViewportLayoutClassifier.resolveInspectorTransition(
                from: compact,
                to: book,
                hasOpenInspector: true
            ),
            OrbitInspectorTransition(presentation: .inlineBookPane, didChangePresentation: true)
        )
        XCTAssertEqual(
            OrbitViewportLayoutClassifier.resolveInspectorTransition(
                from: book,
                to: book,
                hasOpenInspector: true
            ),
            OrbitInspectorTransition(presentation: .inlineBookPane, didChangePresentation: false)
        )
        XCTAssertEqual(
            OrbitViewportLayoutClassifier.resolveInspectorTransition(
                from: book,
                to: compact,
                hasOpenInspector: true
            ),
            OrbitInspectorTransition(presentation: .sheet, didChangePresentation: true)
        )
        XCTAssertNil(
            OrbitViewportLayoutClassifier.resolveInspectorTransition(
                from: compact,
                to: book,
                hasOpenInspector: false
            )
        )

        // Even column count guard: odd column counts upgrade to even (2 or 4) on Duo Book / vertical hinge.
        XCTAssertEqual(OrbitViewportLayoutClassifier.recommendedGridColumnCount(for: compact, preferredColumns: 3), 3)
        XCTAssertEqual(OrbitViewportLayoutClassifier.recommendedGridColumnCount(for: book, preferredColumns: 3), 4)
        XCTAssertEqual(OrbitViewportLayoutClassifier.recommendedGridColumnCount(for: book, preferredColumns: 2), 2)
        XCTAssertEqual(OrbitViewportLayoutClassifier.recommendedGridColumnCount(for: book, preferredColumns: 1), 2)
    }
}
