import OrbitAppleDesign
import OrbitAppleLogic
import XCTest

final class OrbitAppleDesignTests: XCTestCase {
    func testPureCoreGraphicsAvatarRasterizerCoversAll24Animals() {
        XCTAssertEqual(OrbitSubagentAvatarRoster.all.count, 24)
        for asset in OrbitSubagentAvatarRoster.all {
            let light = OrbitAvatarRasterizer.shared.cgImage(for: asset, size: 28, displayScale: 2.0, isDark: false)
            let dark = OrbitAvatarRasterizer.shared.cgImage(for: asset, size: 28, displayScale: 2.0, isDark: true)
            XCTAssertNotNil(light, "Expected light CGImage for avatar \(asset.id)")
            XCTAssertNotNil(dark, "Expected dark CGImage for avatar \(asset.id)")
            XCTAssertEqual(light?.width, 56)
            XCTAssertEqual(dark?.height, 56)
        }
    }

    func testPureCoreGraphicsProviderIconRendererCoversAll14Brands() {
        XCTAssertEqual(OrbitProviderBrand.allCases.count, 14)
        for brand in OrbitProviderBrand.allCases {
            let light = OrbitProviderIconRenderer.cgImage(for: brand, size: 18, displayScale: 2.0, isDark: false)
            let dark = OrbitProviderIconRenderer.cgImage(for: brand, size: 18, displayScale: 2.0, isDark: true)
            let template = OrbitProviderIconRenderer.cgImage(for: brand, size: 18, displayScale: 2.0, isDark: nil)
            XCTAssertNotNil(light, "Expected light CGImage for provider \(brand.rawValue)")
            XCTAssertNotNil(dark, "Expected dark CGImage for provider \(brand.rawValue)")
            XCTAssertNotNil(template, "Expected template CGImage for provider \(brand.rawValue)")
            XCTAssertEqual(light?.width, 36)
        }
    }

    func testPlatformDensityClampsTypographyAndScaleSafely() {
        let clampedLow = OrbitPlatformDensity.macOSPointerDefault.withOverrides(
            readingFontSize: 2,
            codeFontSize: 1,
            uiScale: 0.1
        )
        XCTAssertEqual(clampedLow.readingFontSize, OrbitPlatformDensity.minReadingFontSize)
        XCTAssertEqual(clampedLow.codeFontSize, OrbitPlatformDensity.minCodeFontSize)
        XCTAssertEqual(clampedLow.uiScale, OrbitPlatformDensity.minUIScale)

        let clampedHigh = OrbitPlatformDensity.macOSPointerDefault.withOverrides(
            readingFontSize: 99,
            codeFontSize: 99,
            uiScale: 9.0
        )
        XCTAssertEqual(clampedHigh.readingFontSize, OrbitPlatformDensity.maxReadingFontSize)
        XCTAssertEqual(clampedHigh.codeFontSize, OrbitPlatformDensity.maxCodeFontSize)
        XCTAssertEqual(clampedHigh.uiScale, OrbitPlatformDensity.maxUIScale)

        let nanSafe = OrbitPlatformDensity.macOSPointerDefault.withOverrides(
            readingFontSize: .nan,
            codeFontSize: .infinity,
            uiScale: .nan
        )
        XCTAssertEqual(nanSafe.readingFontSize, OrbitPlatformDensity.minReadingFontSize)
        XCTAssertEqual(nanSafe.uiScale, OrbitPlatformDensity.minUIScale)
    }

    func testBundleModuleLocalizationAndMotionReduceGuard() {
        let key = "orbit.ios.preferredLanguage"
        let previous = UserDefaults.standard.object(forKey: key)
        defer {
            if let previous {
                UserDefaults.standard.set(previous, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
            OrbitL10n.invalidateCache()
        }

        XCTAssertNotNil(OrbitL10n.resourceBundle.bundleURL)

        // Verify real Localizable.xcstrings translations load from Bundle.module across locales
        // (not silently falling through to the raw key!).
        UserDefaults.standard.set("en", forKey: key)
        OrbitL10n.invalidateCache()
        XCTAssertEqual(OrbitL10n.tr("System"), "System")

        UserDefaults.standard.set("zh-Hans", forKey: key)
        OrbitL10n.invalidateCache()
        XCTAssertNotEqual(
            OrbitL10n.tr("System"),
            "System",
            "Expected zh-Hans catalog entry from Bundle.module to localize 'System'"
        )
        XCTAssertFalse(OrbitL10n.tr("System").isEmpty)

        XCTAssertNil(OrbitMotion.resolve(OrbitMotion.panel, reduceMotion: true))
        XCTAssertNotNil(OrbitMotion.resolve(OrbitMotion.panel, reduceMotion: false))
        XCTAssertTrue(OrbitPalette.raycastObsidian.isDark)
        XCTAssertFalse(OrbitPalette.light.isDark)
    }

    @MainActor
    func testPerPaneStageDockMetricsStayIsolatedAcrossConcurrentPanes() {
        let primaryPane = OrbitStageDockMetrics()
        let subagentPane = OrbitStageDockMetrics()

        primaryPane.updateBottomDockHeight(112)
        primaryPane.updateTopChromeHeight(44)
        subagentPane.updateBottomDockHeight(64)
        subagentPane.updateTopChromeHeight(28)

        XCTAssertEqual(primaryPane.bottomDockHeight, 112, accuracy: 0.01)
        XCTAssertEqual(primaryPane.topChromeHeight, 44, accuracy: 0.01)
        XCTAssertEqual(subagentPane.bottomDockHeight, 64, accuracy: 0.01)
        XCTAssertEqual(subagentPane.topChromeHeight, 28, accuracy: 0.01)

        // Resetting subagent pane on disappear must never clobber the primary Stage pane.
        subagentPane.reset()
        XCTAssertEqual(subagentPane.bottomDockHeight, 0, accuracy: 0.01)
        XCTAssertEqual(subagentPane.topChromeHeight, 0, accuracy: 0.01)
        XCTAssertEqual(primaryPane.bottomDockHeight, 112, accuracy: 0.01)
        XCTAssertEqual(primaryPane.topChromeHeight, 44, accuracy: 0.01)
    }

    @MainActor
    func testCreaseSafeGridMetricsAndHoverHighlightDefaults() {
        let duoBookWithHinge = OrbitViewportLayoutClassifier.classify(
            OrbitViewportGeometry(
                width: 626,
                height: 890,
                horizontalSizeClass: .regular,
                verticalSizeClass: .regular,
                reservedRegions: [
                    OrbitReservedRegion(kind: .division, x: 309, y: 0, width: 8, height: 890)
                ]
            )
        )
        let duoMetrics = OrbitCreaseSafeGridMetrics.resolve(for: duoBookWithHinge, preferredColumns: 3, baseSpacing: 10)
        XCTAssertEqual(duoMetrics.columnCount, 4, "Odd preferred columns must snap to even count across Duo hinge")
        XCTAssertGreaterThanOrEqual(duoMetrics.horizontalSpacing, CGFloat(duoBookWithHinge.verticalHingeClearance))

        let duoTwoCol = OrbitCreaseSafeGridMetrics.resolve(for: duoBookWithHinge, preferredColumns: 1, baseSpacing: 10)
        XCTAssertEqual(duoTwoCol.columnCount, 2, "Duo Book snaps 1-column grids up to 2 balanced columns")

        let compactPortrait = OrbitViewportLayoutClassifier.classify(
            OrbitViewportGeometry(width: 466, height: 678, horizontalSizeClass: .compact, verticalSizeClass: .regular)
        )
        let compactMetrics = OrbitCreaseSafeGridMetrics.resolve(for: compactPortrait, preferredColumns: 3, baseSpacing: 10)
        XCTAssertEqual(compactMetrics.columnCount, 3)
        XCTAssertEqual(compactMetrics.horizontalSpacing, 10, accuracy: 0.01)

        let hoverMod = OrbitHoverHighlightModifier(cornerRadius: 7, isSelected: true, showsHairline: false)
        XCTAssertEqual(hoverMod.cornerRadius, 7)
        XCTAssertTrue(hoverMod.isSelected)
        XCTAssertFalse(hoverMod.showsHairline)
    }
}
