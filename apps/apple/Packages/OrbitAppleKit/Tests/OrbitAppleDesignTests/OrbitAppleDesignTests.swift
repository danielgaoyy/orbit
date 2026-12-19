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

    func testSubagentAvatarLayerGroupsSpritesAndEyesAnchorCoverAll24Animals() {
        XCTAssertEqual(OrbitSubagentAvatarRoster.all.count, 24)
        for asset in OrbitSubagentAvatarRoster.all {
            let groups = Set(asset.layers.map(\.group))
            XCTAssertTrue(groups.contains(.head), "Expected .head group for \(asset.id)")
            XCTAssertTrue(groups.contains(.face), "Expected .face group for \(asset.id)")
            XCTAssertTrue(groups.contains(.eyes), "Expected .eyes group for \(asset.id)")

            let sprites = OrbitAvatarRasterizer.shared.layerSprites(for: asset, size: 24, displayScale: 2.0)
            XCTAssertEqual(sprites.pixelSize, 48)
            XCTAssertNotNil(sprites.head, "Expected cached head sprite for \(asset.id)")
            XCTAssertNotNil(sprites.face, "Expected cached face sprite for \(asset.id)")
            XCTAssertNotNil(sprites.eyes, "Expected cached eyes sprite for \(asset.id)")
            if groups.contains(.back) {
                XCTAssertNotNil(sprites.back, "Expected cached back sprite for \(asset.id)")
            }
            XCTAssertGreaterThan(sprites.eyesCenterTopDown.x, 0.2)
            XCTAssertLessThan(sprites.eyesCenterTopDown.x, 0.8)
            XCTAssertGreaterThan(sprites.eyesCenterTopDown.y, 0.25)
            XCTAssertLessThan(sprites.eyesCenterTopDown.y, 0.8)

            // Second lookup hits NSCache and returns the exact cached CGImage instance.
            let cached = OrbitAvatarRasterizer.shared.layerSprites(for: asset, size: 24, displayScale: 2.0)
            XCTAssertTrue(sprites.head === cached.head)
            XCTAssertTrue(sprites.eyes === cached.eyes)
        }
    }

    func testSubagentAvatarRosterCollisionFreeOrderIndependentAssignment() {
        // Known cross-client FNV-1a parity anchors (matching Rust `orbit-client-core` & Tauri Desktop).
        XCTAssertEqual(OrbitSubagentAvatarRoster.asset(forSeed: "hello").id, "giant-panda")
        XCTAssertEqual(OrbitSubagentAvatarRoster.asset(forSeed: "   ").id, "emperor-penguin")

        let seeds = (1...24).map { "subagent-worker-\($0)" }
        let forward = OrbitSubagentAvatarRoster.assign(seeds: seeds)
        let reversed = OrbitSubagentAvatarRoster.assign(seeds: seeds.reversed())

        XCTAssertEqual(forward.count, 24)
        XCTAssertEqual(Set(forward.values.map(\.id)).count, 24, "First 24 concurrent siblings must receive 24 unique animals")
        XCTAssertEqual(forward, reversed, "Avatar assignment must remain invariant across sibling reorder")

        // Priority chain: authoritative slug > sibling assigned > seed hash.
        let redFox = OrbitSubagentAvatarRoster.asset(forSlug: "red-fox")
        let husky = OrbitSubagentAvatarRoster.asset(forSlug: "husky")
        XCTAssertNotNil(redFox)
        XCTAssertNotNil(husky)
        XCTAssertEqual(
            OrbitSubagentAvatarRoster.resolve(slug: "red-fox", assigned: husky, seed: "hello").id,
            "red-fox"
        )
        XCTAssertEqual(
            OrbitSubagentAvatarRoster.resolve(slug: nil, assigned: husky, seed: "hello").id,
            "husky"
        )
        XCTAssertEqual(
            OrbitSubagentAvatarRoster.resolve(slug: "nonexistent-animal", assigned: nil, seed: "hello").id,
            "giant-panda"
        )
    }

    func testSubagentAvatarMotionSpecMatchesTauriKeyframesAndGating() {
        XCTAssertEqual(OrbitSubagentAvatarMotionSpec.workingDuration, 1.16, accuracy: 0.0001)
        XCTAssertEqual(OrbitSubagentAvatarMotionSpec.awaitingDuration, 1.56, accuracy: 0.0001)
        XCTAssertEqual(OrbitSubagentAvatarMotionSpec.blinkDuration, 3.40, accuracy: 0.0001)

        // Active vs calm status gating + OS Reduce Motion gating.
        XCTAssertEqual(OrbitSubagentAvatarMotionSpec.motionMode(for: .running, reduceMotion: false), .working)
        XCTAssertEqual(OrbitSubagentAvatarMotionSpec.motionMode(for: .awaitingPermission, reduceMotion: false), .awaiting)
        XCTAssertNil(OrbitSubagentAvatarMotionSpec.motionMode(for: .completed, reduceMotion: false))
        XCTAssertNil(OrbitSubagentAvatarMotionSpec.motionMode(for: .failed, reduceMotion: false))
        XCTAssertNil(OrbitSubagentAvatarMotionSpec.motionMode(for: .canceled, reduceMotion: false))
        XCTAssertNil(OrbitSubagentAvatarMotionSpec.motionMode(for: .idle, reduceMotion: false))
        XCTAssertNil(OrbitSubagentAvatarMotionSpec.motionMode(for: .running, reduceMotion: true))
        XCTAssertNil(OrbitSubagentAvatarMotionSpec.motionMode(for: .awaitingPermission, reduceMotion: true))

        // Verify AppKit bottom-up (isTopDown: false) vs UIKit top-down (isTopDown: true) sign conversions.
        let macHopRight = OrbitSubagentAvatarMotionSpec.transform(
            tx: 0.8,
            ty: -3.8,
            degrees: 5.0,
            size: 64,
            isTopDown: false
        )
        XCTAssertEqual(macHopRight.m41, 0.8, accuracy: 0.001)
        XCTAssertEqual(macHopRight.m42, 3.8, accuracy: 0.001, "CSS upward -3.8px must map to +3.8 in AppKit bottom-up CALayer")
        XCTAssertLessThan(macHopRight.m12, 0, "CSS clockwise +5deg must rotate clockwise (negative Z angle) in AppKit")

        let iosHopRight = OrbitSubagentAvatarMotionSpec.transform(
            tx: 0.8,
            ty: -3.8,
            degrees: 5.0,
            size: 64,
            isTopDown: true
        )
        XCTAssertEqual(iosHopRight.m41, 0.8, accuracy: 0.001)
        XCTAssertEqual(iosHopRight.m42, -3.8, accuracy: 0.001)
        XCTAssertGreaterThan(iosHopRight.m12, 0)

        let rigWorking = OrbitSubagentAvatarMotionSpec.rigAnimation(mode: .working, size: 24, isTopDown: false)
        XCTAssertEqual(rigWorking.duration, 1.16, accuracy: 0.0001)
        XCTAssertEqual(rigWorking.keyTimes, [0.0, 0.24, 0.50, 0.76, 1.0])
        XCTAssertEqual(rigWorking.values?.count, 5)
        XCTAssertEqual(rigWorking.repeatCount, .infinity)

        let rigAwaiting = OrbitSubagentAvatarMotionSpec.rigAnimation(mode: .awaiting, size: 24, isTopDown: false)
        XCTAssertEqual(rigAwaiting.duration, 1.56, accuracy: 0.0001)
        XCTAssertEqual(rigAwaiting.keyTimes, [0.0, 0.42, 0.58, 1.0])
        XCTAssertEqual(rigAwaiting.values?.count, 4)

        let blink = OrbitSubagentAvatarMotionSpec.blinkAnimation()
        XCTAssertEqual(blink.duration, 3.40, accuracy: 0.0001)
        XCTAssertEqual(blink.keyTimes, [0.0, 0.90, 0.925, 0.95, 1.0])
        XCTAssertEqual(blink.values?.count, 5)
        XCTAssertEqual(blink.repeatCount, .infinity)
    }

    func testLucideIconRendererCoversAllStageGlyphsWithCompactArcPathsAndCaching() {
        XCTAssertGreaterThanOrEqual(OrbitLucideGlyph.allCases.count, 40)

        for glyph in OrbitLucideGlyph.allCases {
            let path = OrbitLucideIconRenderer.shared.cgPath(for: glyph)
            let box = path.boundingBoxOfPath
            XCTAssertFalse(box.isNull || box.isEmpty, "Expected non-empty geometry for Lucide glyph \(glyph.rawValue)")
            // All Lucide icons live within the 24×24 viewBox (allowing minor stroke overhang tolerance).
            XCTAssertGreaterThanOrEqual(box.minX, -0.5, "Glyph \(glyph.rawValue) minX out of viewBox")
            XCTAssertGreaterThanOrEqual(box.minY, -0.5, "Glyph \(glyph.rawValue) minY out of viewBox")
            XCTAssertLessThanOrEqual(box.maxX, 24.5, "Glyph \(glyph.rawValue) maxX out of viewBox")
            XCTAssertLessThanOrEqual(box.maxY, 24.5, "Glyph \(glyph.rawValue) maxY out of viewBox")

            let img = OrbitLucideIconRenderer.shared.cgImage(for: glyph, size: 13, displayScale: 2.0)
            XCTAssertNotNil(img, "Expected Retina template CGImage for Lucide glyph \(glyph.rawValue)")
            XCTAssertEqual(img?.width, 26)
            XCTAssertEqual(img?.height, 26)

            // Repeat lookup hits NSCache and returns the exact CGImage instance.
            let cached = OrbitLucideIconRenderer.shared.cgImage(for: glyph, size: 13, displayScale: 2.0)
            XCTAssertTrue(img === cached, "Expected NSCache hit for Lucide glyph \(glyph.rawValue)")
        }

        // Verify symmetric two-lobe Brain geometry (compact SVG arc flags like `A3 3 0 1012 5` parsed symmetrically).
        let brainBox = OrbitLucideIconRenderer.shared.cgPath(for: .brain).boundingBoxOfPath
        XCTAssertEqual(brainBox.midX, 12.0, accuracy: 0.2, "Lucide Brain must be horizontally symmetric around x=12")
        XCTAssertGreaterThan(brainBox.width, 14.0)
        XCTAssertGreaterThan(brainBox.height, 14.0)

        // Verify elliptical arc (`rx != ry`) in `messageCircleQuestion` compiles cleanly inside 24×24.
        let questionBox = OrbitLucideIconRenderer.shared.cgPath(for: .messageCircleQuestion).boundingBoxOfPath
        XCTAssertGreaterThan(questionBox.width, 18.0)
        XCTAssertGreaterThan(questionBox.height, 18.0)
    }
}
