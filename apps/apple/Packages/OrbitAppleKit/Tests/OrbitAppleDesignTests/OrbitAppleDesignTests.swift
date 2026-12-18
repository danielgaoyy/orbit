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

    @MainActor
    func testObservableLocalizationStateUpdatesLiveAndBumpsRevision() {
        let key = OrbitL10n.languageDefaultsKey
        let previous = UserDefaults.standard.object(forKey: key)
        defer {
            if let previous {
                UserDefaults.standard.set(previous, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
            OrbitL10n.invalidateCache()
            OrbitLocalizationState.shared.refreshFromDefaults()
        }

        let state = OrbitLocalizationState(defaults: .standard)
        state.setLanguage("en")
        let revEn = state.revision
        XCTAssertEqual(state.preferredLanguage, "en")
        XCTAssertEqual(state.tr("System"), "System")

        // Repeated identical setLanguage must be idempotent without extra revision churn.
        state.setLanguage("en")
        XCTAssertEqual(state.revision, revEn)

        state.setLanguage("zh-Hans")
        XCTAssertEqual(state.preferredLanguage, "zh-Hans")
        XCTAssertEqual(state.revision, revEn + 1)
        XCTAssertNotEqual(state.tr("System"), "System")

        state.setLanguage("ja")
        XCTAssertEqual(state.preferredLanguage, "ja")
        XCTAssertEqual(state.revision, revEn + 2)
        XCTAssertFalse(state.tr("System").isEmpty)

        state.setLanguage("system")
        XCTAssertEqual(state.preferredLanguage, "system")
        XCTAssertEqual(state.revision, revEn + 3)
        XCTAssertEqual(UserDefaults.standard.string(forKey: key), "")
    }

    func testFontFamilySettingsCodableAndDensityFontResolution() throws {
        // Normalization trims whitespace and maps blank/"system" to nil.
        let normalized = OrbitFontFamilySettings(
            uiFontFamily: "  ",
            contentFontFamily: "system",
            codeFontFamily: " Menlo "
        )
        XCTAssertNil(normalized.uiFontFamily)
        XCTAssertNil(normalized.contentFontFamily)
        XCTAssertEqual(normalized.codeFontFamily, "Menlo")

        // Partial legacy JSON decodes backward-compatibly.
        let partial = try JSONDecoder().decode(OrbitFontFamilySettings.self, from: Data("{}".utf8))
        XCTAssertEqual(partial, .systemDefault)

        let full = OrbitFontFamilySettings(
            uiFontFamily: "Helvetica Neue",
            contentFontFamily: "Georgia",
            codeFontFamily: "Menlo"
        )
        let encoded = try JSONEncoder().encode(full)
        let decoded = try JSONDecoder().decode(OrbitFontFamilySettings.self, from: encoded)
        XCTAssertEqual(decoded, full)

        let density = OrbitPlatformDensity.macOSPointerDefault.withOverrides(
            readingFontSize: 16,
            codeFontSize: 14,
            uiScale: 1.25,
            fontFamilies: full
        )
        XCTAssertEqual(density.fontFamilies, full)
        XCTAssertEqual(density.scaledReadingFontSize, 20)
        XCTAssertEqual(density.scaledCodeFontSize, 18)
        _ = density.uiFont(weight: .medium)
        _ = density.contentFont(weight: .regular, italic: true)
        _ = density.codeFont(weight: .semibold)
        #if canImport(AppKit) && !canImport(UIKit)
        let nsCode = density.nsCodeFont(weight: .semibold, italic: true)
        XCTAssertEqual(nsCode.pointSize, 18, accuracy: 0.01)
        #endif
    }

    func testQRCodeGeneratorAndSyntaxHighlightRenderer() {
        // QR Code generation produces crisp square CGImage for valid URI and nil for empty payload.
        XCTAssertNil(OrbitQRCodeView.cgImage(for: ""))
        let qr = OrbitQRCodeView.cgImage(for: "orbit://pair?host=studio&pk=abc123")
        XCTAssertNotNil(qr)
        if let qr {
            XCTAssertGreaterThan(qr.width, 0)
            XCTAssertEqual(qr.width, qr.height)
        }
        XCTAssertEqual(
            OrbitQRCodeView(payload: "orbit://pair", size: 160),
            OrbitQRCodeView(payload: "orbit://pair", size: 160)
        )

        // Syntax highlight renderer selects dark vs light hex and joins multi-line blocks accurately.
        let token = OrbitSyntaxToken(
            text: "func",
            fgHex: "#C792EA",
            bold: true,
            italic: false,
            lightFgHex: "#7C3AED"
        )
        XCTAssertEqual(
            OrbitSyntaxHighlightRenderer.resolveTokenHex(token, palette: .raycastObsidian),
            "#C792EA"
        )
        XCTAssertEqual(
            OrbitSyntaxHighlightRenderer.resolveTokenHex(token, palette: .light),
            "#7C3AED"
        )

        let code = OrbitHighlightedCodeBlock(
            language: "swift",
            lines: [
                OrbitSyntaxLine(lineNumber: 1, tokens: [
                    token,
                    OrbitSyntaxToken(text: " greet()", fgHex: "#82AAFF", lightFgHex: "#2563EB"),
                ]),
                OrbitSyntaxLine(lineNumber: 2, tokens: [
                    OrbitSyntaxToken(text: "    // hello", fgHex: "", italic: true),
                ]),
            ]
        )
        let attr = OrbitSyntaxHighlightRenderer.attributedString(
            code: code,
            palette: .raycastObsidian,
            density: .macOSPointerDefault
        )
        XCTAssertEqual(String(attr.characters), "func greet()\n    // hello")

        let fallbackAttr = OrbitSyntaxHighlightRenderer.attributedLine(
            tokens: [],
            fallbackText: "plain line",
            palette: .light
        )
        XCTAssertEqual(String(fallbackAttr.characters), "plain line")

        #if canImport(AppKit) && !canImport(UIKit)
        let nsAttr = OrbitSyntaxHighlightRenderer.nsAttributedString(
            code: code,
            palette: .light,
            density: .macOSPointerDefault,
            lineHeight: 20
        )
        XCTAssertEqual(nsAttr.string, "func greet()\n    // hello")
        XCTAssertGreaterThan(nsAttr.length, 0)
        #endif
    }
}
