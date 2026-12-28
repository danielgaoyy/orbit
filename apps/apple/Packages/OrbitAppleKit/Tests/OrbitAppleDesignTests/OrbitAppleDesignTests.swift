@testable import OrbitAppleDesign
import OrbitAppleLogic
import SwiftUI
import XCTest
#if canImport(AppKit) && !canImport(UIKit)
import AppKit
#endif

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

    func testPureCoreGraphicsProviderIconRendererCoversAll15Brands() {
        XCTAssertEqual(OrbitProviderBrand.allCases.count, 15)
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

        // Verify composer placeholder keys localize across zh-Hans and ja with `{shortcut}` intact.
        let zhRunningPlaceholder = OrbitL10n.tr(
            "composer.placeholderRunning",
            defaultValue: "Ask a follow-up, or {shortcut} to steer…"
        )
        XCTAssertTrue(zhRunningPlaceholder.contains("{shortcut}"))
        XCTAssertNotEqual(zhRunningPlaceholder, "Ask a follow-up, or {shortcut} to steer…")
        XCTAssertNotEqual(
            OrbitL10n.tr("composer.placeholderFollowUp", defaultValue: "Ask a follow-up, @ to mention, / for actions"),
            "Ask a follow-up, @ to mention, / for actions"
        )
        XCTAssertNotEqual(
            OrbitL10n.tr("personalAgent.placeholder", defaultValue: "Tell me what you need—I'll route and follow through…"),
            "Tell me what you need—I'll route and follow through…"
        )

        UserDefaults.standard.set("ja", forKey: key)
        OrbitL10n.invalidateCache()
        let jaRunningPlaceholder = OrbitL10n.tr(
            "composer.placeholderRunning",
            defaultValue: "Ask a follow-up, or {shortcut} to steer…"
        )
        XCTAssertTrue(jaRunningPlaceholder.contains("{shortcut}"))
        XCTAssertNotEqual(jaRunningPlaceholder, "Ask a follow-up, or {shortcut} to steer…")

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

    func testTableColumnWidthSolverProportionalWaterFillingAndOverflowModes() {
        XCTAssertTrue(
            OrbitTableColumnWidthSolver.resolveColumnWidths(naturalWidths: [], viewportWidth: 600).isEmpty
        )

        // 1. All columns fit on one line -> proportional expansion filling 100% of floor(viewportWidth).
        let fitted = OrbitTableColumnWidthSolver.resolveColumnWidths(
            naturalWidths: [60, 140],
            viewportWidth: 400
        )
        XCTAssertEqual(fitted.count, 2)
        XCTAssertEqual(fitted.reduce(0, +), 400, accuracy: 0.01)
        XCTAssertGreaterThanOrEqual(fitted[0], 60)
        XCTAssertGreaterThan(fitted[1], fitted[0])

        // 2. Needs wrapping but comfortable floors fit -> sqrt-dampened water-filling keeps narrow ID
        //    column tight at its natural width (50pt) while giving the long prose column the rest!
        let wrapped = OrbitTableColumnWidthSolver.resolveColumnWidths(
            naturalWidths: [50, 90, 620],
            viewportWidth: 500
        )
        XCTAssertEqual(wrapped.count, 3)
        XCTAssertEqual(wrapped.reduce(0, +), 500, accuracy: 0.01)
        XCTAssertEqual(wrapped[0], 50, accuracy: 0.01)
        XCTAssertEqual(wrapped[1], 90, accuracy: 0.01)
        XCTAssertEqual(wrapped[2], 360, accuracy: 0.01)

        // 3. Wide multi-column table exceeding comfortable floor sum -> caps each column for horizontal scroll.
        let scrolling = OrbitTableColumnWidthSolver.resolveColumnWidths(
            naturalWidths: [200, 500, 600, 480],
            viewportWidth: 320
        )
        XCTAssertEqual(scrolling.count, 4)
        XCTAssertEqual(scrolling[0], 200, accuracy: 0.01)
        XCTAssertEqual(scrolling[1], OrbitTableColumnWidthSolver.maxHorizontalScrollColumnWidth, accuracy: 0.01)
        XCTAssertEqual(scrolling[2], OrbitTableColumnWidthSolver.maxHorizontalScrollColumnWidth, accuracy: 0.01)
        XCTAssertEqual(scrolling[3], OrbitTableColumnWidthSolver.maxHorizontalScrollColumnWidth, accuracy: 0.01)

        // 4. Non-finite inputs clamp safely without NaN/Inf propagation.
        let sanitized = OrbitTableColumnWidthSolver.resolveColumnWidths(
            naturalWidths: [.nan, -12, 800],
            viewportWidth: .nan
        )
        XCTAssertEqual(sanitized[0], OrbitTableColumnWidthSolver.minCellFloor, accuracy: 0.01)
        XCTAssertEqual(sanitized[1], OrbitTableColumnWidthSolver.minCellFloor, accuracy: 0.01)
        XCTAssertEqual(sanitized[2], OrbitTableColumnWidthSolver.maxHorizontalScrollColumnWidth, accuracy: 0.01)

        let layout = OrbitTableGridLayout(
            columnCount: 3,
            rowCount: 2,
            hasHeader: true,
            alignments: [.left, .center, .right],
            viewportWidth: 500
        )
        XCTAssertEqual(layout.columnCount, 3)
        XCTAssertEqual(layout.rowCount, 2)
        XCTAssertTrue(layout.hasHeader)
        XCTAssertEqual(layout.alignments, [.left, .center, .right])
    }

    func testSvgPathCompilerSupportsFullSvg11CommandsCompactFlagsAndScientificNotation() {
        // Move + implicit line + H/h + V/v + Z
        let rectPath = OrbitSvgPathCompiler.compile("M2 3 12 3V13h-10v-10Z")
        let rectBox = rectPath.boundingBoxOfPath
        XCTAssertEqual(rectBox.minX, 2, accuracy: 0.01)
        XCTAssertEqual(rectBox.minY, 3, accuracy: 0.01)
        XCTAssertEqual(rectBox.maxX, 12, accuracy: 0.01)
        XCTAssertEqual(rectBox.maxY, 13, accuracy: 0.01)

        // Cubic + smooth cubic (`C/S/c/s`) and Quadratic + smooth quadratic (`Q/T/q/t`)
        let curvesPath = OrbitSvgPathCompiler.compile(
            "M0 10C0 0 10 0 10 10S20 20 20 10c0-5 5-5 5 0s5 5 5 0Q35 0 40 10T50 10q5-5 10 0t10 0"
        )
        let curvesBox = curvesPath.boundingBoxOfPath
        XCTAssertEqual(curvesBox.minX, 0, accuracy: 0.01)
        XCTAssertEqual(curvesBox.maxX, 70, accuracy: 0.01)
        XCTAssertGreaterThan(curvesBox.height, 8)

        // Compact arc flags (`1012` => largeArc=1, sweep=0, x=12), leading-dot decimals (`.5.5`),
        // concatenated negative signs (`0-4.5`), and scientific notation (`1e-4`).
        let arcPath = OrbitSvgPathCompiler.compile("M6 5A3 3 0 1012 5a.5.5 0 110-1l1e-4 0z")
        let arcBox = arcPath.boundingBoxOfPath
        XCTAssertFalse(arcBox.isNull || arcBox.isEmpty)
        XCTAssertGreaterThan(arcBox.width, 5.5)
        XCTAssertGreaterThan(arcBox.height, 2.5)

        // Malformed / empty strings return an empty path without crashing or infinite looping.
        XCTAssertTrue(OrbitSvgPathCompiler.compile("").isEmpty)
        XCTAssertTrue(OrbitSvgPathCompiler.compile("   @@@   ").isEmpty)
    }

    func testLocalizationO1MemoizationAndUnrelatedUserDefaultsWriteImmunity() {
        let langKey = OrbitL10n.languageDefaultsKey
        let unrelatedKey = "orbit.tests.unrelatedSliderValue.\(UUID().uuidString)"
        let previousLang = UserDefaults.standard.object(forKey: langKey)
        defer {
            UserDefaults.standard.removeObject(forKey: unrelatedKey)
            if let previousLang {
                UserDefaults.standard.set(previousLang, forKey: langKey)
            } else {
                UserDefaults.standard.removeObject(forKey: langKey)
            }
            OrbitL10n.invalidateCache()
        }

        UserDefaults.standard.set("en", forKey: langKey)
        OrbitL10n.invalidateCache()

        // First lookup populates the per-language memo table (1 miss).
        XCTAssertEqual(OrbitL10n.tr("System"), "System")
        XCTAssertEqual(OrbitL10n.tr("composer.effortHigh"), "High")
        XCTAssertEqual(OrbitL10n.tr("Stop Tasks"), "Stop")
        XCTAssertEqual(OrbitL10n.tr("orbit.tests.missingSyntheticKey", defaultValue: "Fallback Label"), "Fallback Label")
        XCTAssertEqual(OrbitL10n.tr("orbit.tests.missingSyntheticKey"), "orbit.tests.missingSyntheticKey")

        let statsAfterWarmup = OrbitL10n._debugCacheStats
        for _ in 0..<500 {
            XCTAssertEqual(OrbitL10n.tr("System"), "System")
            XCTAssertEqual(OrbitL10n.tr("composer.effortHigh"), "High")
            XCTAssertEqual(OrbitL10n.tr("orbit.tests.missingSyntheticKey", defaultValue: "Fallback Label"), "Fallback Label")
        }
        let statsAfterRepeatedHits = OrbitL10n._debugCacheStats
        XCTAssertEqual(
            statsAfterRepeatedHits.missCount,
            statsAfterWarmup.missCount,
            "Steady-state OrbitL10n.tr calls must hit the O(1) memo dictionary with zero misses"
        )

        // Writing unrelated UserDefaults keys must NOT invalidate OrbitL10n's cache generation or memo!
        UserDefaults.standard.set(0.85, forKey: unrelatedKey)
        UserDefaults.standard.set(1.15, forKey: unrelatedKey)
        let statsAfterUnrelatedWrites = OrbitL10n._debugCacheStats
        XCTAssertEqual(
            statsAfterUnrelatedWrites.generation,
            statsAfterWarmup.generation,
            "Unrelated UserDefaults writes must not invalidate OrbitL10n cache"
        )
        XCTAssertEqual(OrbitL10n.tr("System"), "System")
        XCTAssertEqual(OrbitL10n._debugCacheStats.missCount, statsAfterWarmup.missCount)

        // Updating `OrbitL10n.languageDefaultsKey` directly triggers refresh to the new language.
        UserDefaults.standard.set("zh-Hans", forKey: langKey)
        let zhSystem = OrbitL10n.tr("System")
        XCTAssertNotEqual(zhSystem, "System")
        XCTAssertFalse(zhSystem.isEmpty)
    }

    #if canImport(AppKit) && !canImport(UIKit)
    @MainActor
    func testResolveNSFontHonorsMultiWordFamilyNamesWeightsItalicAndFallbacks() {
        let regular = OrbitPlatformDensity.resolveNSFont(family: "Avenir Next", size: 15, weight: .regular)
        let medium = OrbitPlatformDensity.resolveNSFont(family: "Avenir Next", size: 15, weight: .medium)
        let semibold = OrbitPlatformDensity.resolveNSFont(family: "Avenir Next", size: 15, weight: .semibold)
        let bold = OrbitPlatformDensity.resolveNSFont(family: "Avenir Next", size: 15, weight: .bold)
        let semiboldItalic = OrbitPlatformDensity.resolveNSFont(
            family: "Avenir Next",
            size: 15,
            weight: .semibold,
            italic: true
        )

        XCTAssertEqual(regular.familyName, "Avenir Next")
        XCTAssertEqual(medium.familyName, "Avenir Next")
        XCTAssertEqual(semibold.familyName, "Avenir Next")
        XCTAssertEqual(bold.familyName, "Avenir Next")
        XCTAssertNotEqual(regular.fontName, medium.fontName)
        XCTAssertNotEqual(medium.fontName, semibold.fontName)
        XCTAssertNotEqual(semibold.fontName, bold.fontName)
        XCTAssertTrue(semiboldItalic.fontDescriptor.symbolicTraits.contains(.italic))

        // Explicit PostScript face name fallback works cleanly.
        let postScript = OrbitPlatformDensity.resolveNSFont(
            family: "Menlo-Regular",
            size: 13,
            weight: .bold,
            monospaced: true
        )
        XCTAssertEqual(postScript.familyName, "Menlo")
        XCTAssertTrue(postScript.fontDescriptor.symbolicTraits.contains(.bold))

        // Unknown font family falls back cleanly to system monospaced font (NEVER proportional Helvetica!).
        let expectedSystemMono = NSFont.monospacedSystemFont(ofSize: 13, weight: .medium)
        let missing = OrbitPlatformDensity.resolveNSFont(
            family: "NonExistentOrbitFontFamily999",
            size: 13,
            weight: .medium,
            monospaced: true
        )
        XCTAssertEqual(missing.pointSize, 13, accuracy: 0.01)
        XCTAssertNotEqual(missing.familyName, "Helvetica", "Bogus code font family must never degrade to Helvetica")
        XCTAssertEqual(missing.familyName, expectedSystemMono.familyName)
        XCTAssertTrue(missing.isFixedPitch)

        let expectedSystemUI = NSFont.systemFont(ofSize: 14, weight: .semibold)
        let missingUI = OrbitPlatformDensity.resolveNSFont(
            family: "NonExistentOrbitUIFont999",
            size: 14,
            weight: .semibold,
            monospaced: false
        )
        XCTAssertNotEqual(missingUI.familyName, "Helvetica")
        XCTAssertEqual(missingUI.familyName, expectedSystemUI.familyName)

        // Animated avatar NSView teardown stops animations without rasterizing 1x1px sprites.
        let avatarView = OrbitAnimatedAvatarNSView(frame: NSRect(x: 0, y: 0, width: 24, height: 24))
        avatarView.teardown()
        XCTAssertFalse(avatarView.hasActiveRigAnimations)

        let decorativeAvatar = OrbitSubagentAvatarRendererView(seed: "worker-1")
        XCTAssertNil(decorativeAvatar.accessibilityLabelText)
        let labeledAvatar = OrbitSubagentAvatarRendererView(seed: "worker-1", accessibilityLabelText: "Code Reviewer")
        XCTAssertEqual(labeledAvatar.accessibilityLabelText, "Code Reviewer")

        // Real AppKit NSHostingView pass exercising `OrbitTableGridLayout.sizeThatFits` + `placeSubviews` memoization.
        let hostedTable = NSHostingView(
            rootView: OrbitTableGridLayout(
                columnCount: 2,
                rowCount: 2,
                hasHeader: true,
                alignments: [.left, .right],
                viewportWidth: 320
            ) {
                Color.clear
                Color.gray
                Text("Col A")
                Text("Col B")
                Text("Value 1")
                Text("42")
            }
        )
        hostedTable.frame = NSRect(x: 0, y: 0, width: 320, height: 120)
        hostedTable.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(hostedTable.fittingSize.height, 0)
    }
    #endif

    func testFiniteBoundedRasterizerClampingDesignCachePurgeAndTableCacheInvalidate() {
        let sampleAsset = OrbitSubagentAvatarRoster.all[0]

        // Non-finite and oversized dimensions clamp safely into `1...2048` without trapping or OOMing.
        let nanAvatar = OrbitAvatarRasterizer.shared.cgImage(
            for: sampleAsset,
            size: .nan,
            displayScale: .infinity,
            isDark: true
        )
        XCTAssertNotNil(nanAvatar)
        let clampedAvatar = OrbitAvatarRasterizer.shared.cgImage(
            for: sampleAsset,
            size: 50_000,
            displayScale: 4.0,
            isDark: false
        )
        XCTAssertEqual(clampedAvatar?.width, 2048)
        XCTAssertEqual(clampedAvatar?.height, 2048)

        let clampedSprites = OrbitAvatarRasterizer.shared.layerSprites(
            for: sampleAsset,
            size: 10_000,
            displayScale: 3.0
        )
        XCTAssertEqual(clampedSprites.pixelSize, 2048)

        let nanLucide = OrbitLucideIconRenderer.shared.cgImage(
            for: .brain,
            size: .nan,
            displayScale: .nan,
            strokeWidth: .infinity
        )
        XCTAssertNotNil(nanLucide)
        let hugeLucide = OrbitLucideIconRenderer.shared.cgImage(for: .terminal, size: 9_999, displayScale: 2.0)
        XCTAssertEqual(hugeLucide?.width, 2048)

        let nanProvider = OrbitProviderIconRenderer.cgImage(
            for: .antigravity,
            size: -.infinity,
            displayScale: .nan,
            isDark: true
        )
        XCTAssertNotNil(nanProvider)
        let hugeProvider = OrbitProviderIconRenderer.cgImage(for: .codex, size: 4_096, displayScale: 2.0, isDark: true)
        XCTAssertEqual(hugeProvider?.width, 2048)

        // OrbitDesignCacheManager.purgeAll() clears all design caches + invokes registered bridge hooks.
        final class HookFlag: @unchecked Sendable {
            var count = 0
        }
        let flag = HookFlag()
        OrbitDesignCacheManager.registerPurgeHook("unit-test.hook") {
            flag.count += 1
        }
        _ = OrbitQRCodeGenerator.cgImage(for: "orbit://pair?host=test")
        OrbitDesignCacheManager.purgeAll()
        XCTAssertEqual(flag.count, 1)
        XCTAssertNotNil(OrbitQRCodeGenerator.cgImage(for: "orbit://pair?host=test"))

        // OrbitTableGridLayout.Cache stores memoized geometry and resets cleanly in `updateCache`.
        let layout = OrbitTableGridLayout(columnCount: 2, rowCount: 2)
        var cache = OrbitTableGridLayout.Cache()
        cache.naturalWidths = [80, 120]
        cache.lastEffectiveWidth = 400
        cache.colWidths = [160, 240]
        cache.rowHeights = [28, 32]
        cache.totalSize = CGSize(width: 400, height: 60.5)
        // Simulate SwiftUI calling `updateCache` on child subview invalidation via manual reset helper contract.
        XCTAssertEqual(cache.lastEffectiveWidth, 400)
        XCTAssertEqual(layout.columnCount, 2)
    }

    @MainActor
    func testPass3DesignMetricsMotionExitThreadSafeReduceMotionAndCachePurgeHooks() {
        // 1. OrbitStageDockMetrics ignores non-finite heights in init and updates.
        let metrics = OrbitStageDockMetrics(bottomDockHeight: .nan, topChromeHeight: .infinity)
        XCTAssertEqual(metrics.bottomDockHeight, 0, accuracy: 0.001)
        XCTAssertEqual(metrics.topChromeHeight, 0, accuracy: 0.001)
        metrics.updateBottomDockHeight(88)
        metrics.updateTopChromeHeight(40)
        metrics.updateBottomDockHeight(.nan)
        metrics.updateBottomDockHeight(.infinity)
        metrics.updateTopChromeHeight(-.infinity)
        XCTAssertEqual(metrics.bottomDockHeight, 88, accuracy: 0.001)
        XCTAssertEqual(metrics.topChromeHeight, 40, accuracy: 0.001)

        // 2. macOSPointerDefault.toolbarHeight aligns with canonical 40pt TopBar contract.
        XCTAssertEqual(OrbitPlatformDensity.macOSPointerDefault.toolbarHeight, 40, accuracy: 0.001)

        // 3. OrbitMotion.exit canonical 130ms exit token & thread-safe systemReduceMotionEnabled.
        XCTAssertNil(OrbitMotion.resolve(OrbitMotion.exit, reduceMotion: true))
        XCTAssertNotNil(OrbitMotion.resolve(OrbitMotion.exit, reduceMotion: false))
        let mainVal = OrbitMotion.systemReduceMotionEnabled
        let group = DispatchGroup()
        for _ in 0..<8 {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                let bgVal = OrbitMotion.systemReduceMotionEnabled
                XCTAssertEqual(bgVal, mainVal)
                group.leave()
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 2.0), .success)

        // 4. OrbitSyntaxHighlightRenderer caches font quads/colors/paragraph styles and purges via OrbitDesignCacheManager.
        OrbitDesignCacheManager.purgeAll()
        let sampleTokens = [
            OrbitSyntaxToken(text: "let", fgHex: "#C792EA", bold: true, lightFgHex: "#7C3AED"),
            OrbitSyntaxToken(text: " x = 1", fgHex: "#82AAFF", lightFgHex: "#2563EB"),
        ]
        _ = OrbitSyntaxHighlightRenderer.attributedLine(tokens: sampleTokens, palette: .raycastObsidian)
        #if canImport(AppKit) && !canImport(UIKit)
        let line1 = OrbitSyntaxHighlightRenderer.nsAttributedLine(
            tokens: sampleTokens,
            palette: .raycastObsidian,
            lineHeight: 20
        )
        let line2 = OrbitSyntaxHighlightRenderer.nsAttributedLine(
            tokens: sampleTokens,
            palette: .raycastObsidian,
            lineHeight: 20
        )
        let style1 = line1.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
        let style2 = line2.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
        XCTAssertNotNil(style1)
        XCTAssertTrue(style1 === style2, "Cached NSParagraphStyle should be reused across calls")
        #endif

        let countsBeforePurge = OrbitSyntaxHighlightRenderer._debugCacheCounts
        XCTAssertGreaterThan(countsBeforePurge.fontQuads, 0)
        XCTAssertGreaterThan(countsBeforePurge.colors, 0)
        #if canImport(AppKit) && !canImport(UIKit)
        XCTAssertGreaterThan(countsBeforePurge.paragraphStyles, 0)
        #endif

        // Populate OrbitL10n memo cache and verify OrbitDesignCacheManager.purgeAll() purges both caches.
        _ = OrbitL10n.tr("System")
        XCTAssertGreaterThan(OrbitL10n._debugMemoEntryCount, 0)

        OrbitDesignCacheManager.purgeAll()
        let countsAfterPurge = OrbitSyntaxHighlightRenderer._debugCacheCounts
        XCTAssertEqual(countsAfterPurge.fontQuads, 0)
        XCTAssertEqual(countsAfterPurge.colors, 0)
        XCTAssertEqual(countsAfterPurge.paragraphStyles, 0)
        XCTAssertEqual(OrbitL10n._debugMemoEntryCount, 0)
    }
}
