import os
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Platform Density & Orthogonal Typography (`apple-native-client-rfc.md` §4.4)

/// Optional custom font-family overrides across UI chrome, conversation reading content,
/// and monospaced code/diff surfaces (`nil` or `"system"` falls back to native Apple system fonts).
public struct OrbitFontFamilySettings: Equatable, Hashable, Sendable, Codable {
    public static let systemDefault = OrbitFontFamilySettings()

    public var uiFontFamily: String?
    public var contentFontFamily: String?
    public var codeFontFamily: String?

    public init(
        uiFontFamily: String? = nil,
        contentFontFamily: String? = nil,
        codeFontFamily: String? = nil
    ) {
        self.uiFontFamily = Self.normalizeFamilyName(uiFontFamily)
        self.contentFontFamily = Self.normalizeFamilyName(contentFontFamily)
        self.codeFontFamily = Self.normalizeFamilyName(codeFontFamily)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let ui = try container.decodeIfPresent(String.self, forKey: .uiFontFamily)
        let content = try container.decodeIfPresent(String.self, forKey: .contentFontFamily)
        let code = try container.decodeIfPresent(String.self, forKey: .codeFontFamily)
        self.init(uiFontFamily: ui, contentFontFamily: content, codeFontFamily: code)
    }

    public static func normalizeFamilyName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.lowercased() == "system" {
            return nil
        }
        return trimmed
    }
}

/// Separates mobile touch ergonomics (44pt hit targets + Dynamic Type) from macOS pointer
/// ergonomics (26–30pt row heights, integer 15/13/11pt 3-tier scale, independent reading/code
/// font sizes, and 80%–150% global UI scale).
public struct OrbitPlatformDensity: Equatable, Hashable, Sendable {
    public enum Mode: String, Equatable, Hashable, Sendable {
        case touch
        case pointer
    }

    public static let minReadingFontSize: CGFloat = 13
    public static let maxReadingFontSize: CGFloat = 22
    public static let minCodeFontSize: CGFloat = 11
    public static let maxCodeFontSize: CGFloat = 18
    public static let minUIScale: CGFloat = 0.80
    public static let maxUIScale: CGFloat = 1.50

    public let mode: Mode
    public let hitTargetHeight: CGFloat
    public let sidebarRowHeight: CGFloat
    public let toolbarHeight: CGFloat
    public let stageMaxReadingWidth: CGFloat
    public let primaryFontSize: CGFloat
    public let secondaryFontSize: CGFloat
    public let metaFontSize: CGFloat
    public let readingFontSize: CGFloat
    public let codeFontSize: CGFloat
    public let uiScale: CGFloat
    public let fontFamilies: OrbitFontFamilySettings

    public init(
        mode: Mode,
        hitTargetHeight: CGFloat,
        sidebarRowHeight: CGFloat,
        toolbarHeight: CGFloat,
        stageMaxReadingWidth: CGFloat,
        primaryFontSize: CGFloat,
        secondaryFontSize: CGFloat,
        metaFontSize: CGFloat,
        readingFontSize: CGFloat,
        codeFontSize: CGFloat,
        uiScale: CGFloat = 1.0,
        fontFamilies: OrbitFontFamilySettings = .systemDefault
    ) {
        self.mode = mode
        self.hitTargetHeight = hitTargetHeight
        self.sidebarRowHeight = sidebarRowHeight
        self.toolbarHeight = toolbarHeight
        self.stageMaxReadingWidth = stageMaxReadingWidth
        self.primaryFontSize = primaryFontSize
        self.secondaryFontSize = secondaryFontSize
        self.metaFontSize = metaFontSize
        self.readingFontSize = Self.clamp(readingFontSize, min: Self.minReadingFontSize, max: Self.maxReadingFontSize)
        self.codeFontSize = Self.clamp(codeFontSize, min: Self.minCodeFontSize, max: Self.maxCodeFontSize)
        self.uiScale = Self.clamp(uiScale, min: Self.minUIScale, max: Self.maxUIScale)
        self.fontFamilies = fontFamilies
    }

    /// iOS / iPadOS / iPhone Duo touch ergonomics.
    public static let touchDefault = OrbitPlatformDensity(
        mode: .touch,
        hitTargetHeight: 44,
        sidebarRowHeight: 44,
        toolbarHeight: 44,
        stageMaxReadingWidth: 780,
        primaryFontSize: 15,
        secondaryFontSize: 13,
        metaFontSize: 12,
        readingFontSize: 15,
        codeFontSize: 12,
        uiScale: 1.0
    )

    /// Native macOS pointer ergonomics: follows Apple's AppKit `NSOutlineView(.sourceList)` Medium
    /// row height (`32pt` on macOS 26+ Liquid Glass, `28pt` on macOS 14–15), `13pt` system UI font,
    /// and `740pt` stage reading column.
    private static var defaultMacOSSidebarRowHeight: CGFloat {
        #if os(macOS)
        if #available(macOS 26.0, *) {
            return 32
        }
        #endif
        return 28
    }

    public static let macOSPointerDefault = OrbitPlatformDensity(
        mode: .pointer,
        hitTargetHeight: defaultMacOSSidebarRowHeight,
        sidebarRowHeight: defaultMacOSSidebarRowHeight,
        toolbarHeight: 40,
        stageMaxReadingWidth: 740,
        primaryFontSize: 15,
        secondaryFontSize: 13,
        metaFontSize: 11,
        readingFontSize: 15,
        codeFontSize: 13,
        uiScale: 1.0
    )

    public static var platformDefault: OrbitPlatformDensity {
        #if os(macOS)
        return .macOSPointerDefault
        #else
        return .touchDefault
        #endif
    }

    public func withOverrides(
        readingFontSize: CGFloat? = nil,
        codeFontSize: CGFloat? = nil,
        uiScale: CGFloat? = nil,
        fontFamilies: OrbitFontFamilySettings? = nil
    ) -> OrbitPlatformDensity {
        OrbitPlatformDensity(
            mode: mode,
            hitTargetHeight: hitTargetHeight,
            sidebarRowHeight: sidebarRowHeight,
            toolbarHeight: toolbarHeight,
            stageMaxReadingWidth: stageMaxReadingWidth,
            primaryFontSize: primaryFontSize,
            secondaryFontSize: secondaryFontSize,
            metaFontSize: metaFontSize,
            readingFontSize: readingFontSize ?? self.readingFontSize,
            codeFontSize: codeFontSize ?? self.codeFontSize,
            uiScale: uiScale ?? self.uiScale,
            fontFamilies: fontFamilies ?? self.fontFamilies
        )
    }

    public var scaledPrimaryFontSize: CGFloat {
        (primaryFontSize * uiScale).rounded()
    }

    public var scaledSecondaryFontSize: CGFloat {
        (secondaryFontSize * uiScale).rounded()
    }

    public var scaledMetaFontSize: CGFloat {
        (metaFontSize * uiScale).rounded()
    }

    public var scaledReadingFontSize: CGFloat {
        (readingFontSize * uiScale).rounded()
    }

    public var scaledCodeFontSize: CGFloat {
        (codeFontSize * uiScale).rounded()
    }

    /// Resolves a SwiftUI `Font` for interface chrome controls, honoring optional `uiFontFamily`.
    public func uiFont(
        size: CGFloat? = nil,
        weight: Font.Weight = .regular,
        italic: Bool = false,
        scaled: Bool = true,
        families: OrbitFontFamilySettings? = nil
    ) -> Font {
        let baseSize = size ?? secondaryFontSize
        let resolvedSize = Self.resolvedPointSize(baseSize, scale: scaled ? uiScale : 1.0)
        let family = OrbitFontFamilySettings.normalizeFamilyName((families ?? fontFamilies).uiFontFamily)
        return Self.resolveSwiftUIFont(family: family, size: resolvedSize, weight: weight, italic: italic, design: .default)
    }

    /// Resolves a SwiftUI `Font` for conversation reading prose, honoring optional `contentFontFamily`.
    public func contentFont(
        size: CGFloat? = nil,
        weight: Font.Weight = .regular,
        italic: Bool = false,
        scaled: Bool = true,
        families: OrbitFontFamilySettings? = nil
    ) -> Font {
        let baseSize = size ?? readingFontSize
        let resolvedSize = Self.resolvedPointSize(baseSize, scale: scaled ? uiScale : 1.0)
        let family = OrbitFontFamilySettings.normalizeFamilyName((families ?? fontFamilies).contentFontFamily)
        return Self.resolveSwiftUIFont(family: family, size: resolvedSize, weight: weight, italic: italic, design: .default)
    }

    /// Resolves a SwiftUI `Font` for monospaced code, diffs, and paths, honoring optional `codeFontFamily`.
    public func codeFont(
        size: CGFloat? = nil,
        weight: Font.Weight = .regular,
        italic: Bool = false,
        scaled: Bool = true,
        families: OrbitFontFamilySettings? = nil
    ) -> Font {
        let baseSize = size ?? codeFontSize
        let resolvedSize = Self.resolvedPointSize(baseSize, scale: scaled ? uiScale : 1.0)
        let family = OrbitFontFamilySettings.normalizeFamilyName((families ?? fontFamilies).codeFontFamily)
        return Self.resolveSwiftUIFont(family: family, size: resolvedSize, weight: weight, italic: italic, design: .monospaced)
    }

    public var scaledReadingFont: Font {
        contentFont()
    }

    public var scaledCodeFont: Font {
        codeFont()
    }

    #if canImport(AppKit) && !canImport(UIKit)
    /// Resolves a native AppKit `NSFont` for interface chrome, honoring optional `uiFontFamily`.
    public func nsUIFont(
        size: CGFloat? = nil,
        weight: NSFont.Weight = .regular,
        italic: Bool = false,
        scaled: Bool = true,
        families: OrbitFontFamilySettings? = nil
    ) -> NSFont {
        let baseSize = size ?? secondaryFontSize
        let resolvedSize = Self.resolvedPointSize(baseSize, scale: scaled ? uiScale : 1.0)
        let family = OrbitFontFamilySettings.normalizeFamilyName((families ?? fontFamilies).uiFontFamily)
        return Self.resolveNSFont(family: family, size: resolvedSize, weight: weight, italic: italic, monospaced: false)
    }

    /// Resolves a native AppKit `NSFont` for conversation reading prose, honoring optional `contentFontFamily`.
    public func nsContentFont(
        size: CGFloat? = nil,
        weight: NSFont.Weight = .regular,
        italic: Bool = false,
        scaled: Bool = true,
        families: OrbitFontFamilySettings? = nil
    ) -> NSFont {
        let baseSize = size ?? readingFontSize
        let resolvedSize = Self.resolvedPointSize(baseSize, scale: scaled ? uiScale : 1.0)
        let family = OrbitFontFamilySettings.normalizeFamilyName((families ?? fontFamilies).contentFontFamily)
        return Self.resolveNSFont(family: family, size: resolvedSize, weight: weight, italic: italic, monospaced: false)
    }

    /// Resolves a native AppKit `NSFont` for code/diff surfaces, honoring optional `codeFontFamily`.
    public func nsCodeFont(
        size: CGFloat? = nil,
        weight: NSFont.Weight = .regular,
        italic: Bool = false,
        scaled: Bool = true,
        families: OrbitFontFamilySettings? = nil
    ) -> NSFont {
        let baseSize = size ?? codeFontSize
        let resolvedSize = Self.resolvedPointSize(baseSize, scale: scaled ? uiScale : 1.0)
        let family = OrbitFontFamilySettings.normalizeFamilyName((families ?? fontFamilies).codeFontFamily)
        return Self.resolveNSFont(family: family, size: resolvedSize, weight: weight, italic: italic, monospaced: true)
    }

    private struct NSFontCacheKey: Hashable, Sendable {
        let family: String
        let halfPoints: Int
        let weightBucket: Int
        let italic: Bool
        let monospaced: Bool
        let serif: Bool
    }

    private struct SendableNSFontBox: @unchecked Sendable {
        let font: NSFont
    }

    private static let nsFontCache = OSAllocatedUnfairLock<[NSFontCacheKey: SendableNSFontBox]>(initialState: [:])

    /// Quantizes arbitrary floating-point font sizes to 0.5pt steps and weights to 4 canonical
    /// buckets so UIFoundation shares `_glyphAdvancementCache` (~240 KB per CJK-backed `NSFont`)
    /// across Stage, Review, Composer, and Editor instead of minting 70+ near-duplicate fonts.
    private static func canonicalWeightBucket(for weight: NSFont.Weight) -> (bucket: Int, resolved: NSFont.Weight) {
        let raw = weight.rawValue
        if raw >= NSFont.Weight.bold.rawValue - 0.05 {
            return (3, .bold)
        }
        if raw >= NSFont.Weight.semibold.rawValue - 0.05 {
            return (2, .semibold)
        }
        if raw >= NSFont.Weight.medium.rawValue - 0.05 {
            return (1, .medium)
        }
        return (0, .regular)
    }

    public static func resolveSerifItalicNSFont(
        size: CGFloat,
        weight: NSFont.Weight = .regular
    ) -> NSFont {
        let halfPoints = max(12, Int((size * 2.0).rounded()))
        let quantizedSize = CGFloat(halfPoints) / 2.0
        let (weightBucket, canonicalWeight) = canonicalWeightBucket(for: weight)
        let key = NSFontCacheKey(
            family: "",
            halfPoints: halfPoints,
            weightBucket: weightBucket,
            italic: true,
            monospaced: false,
            serif: true
        )
        if let hit = nsFontCache.withLock({ $0[key] })?.font {
            return hit
        }
        let base = NSFont.systemFont(ofSize: quantizedSize, weight: canonicalWeight)
        let descriptor = base.fontDescriptor
            .withDesign(.serif)?
            .withSymbolicTraits(.italic)
        let resolved = descriptor.flatMap { NSFont(descriptor: $0, size: quantizedSize) } ?? base
        let box = SendableNSFontBox(font: resolved)
        nsFontCache.withLock { cache in
            if cache.count >= 64 {
                cache.removeAll(keepingCapacity: true)
            }
            cache[key] = box
        }
        return resolved
    }

    public static func resolveNSFont(
        family: String?,
        size: CGFloat,
        weight: NSFont.Weight = .regular,
        italic: Bool = false,
        monospaced: Bool = false
    ) -> NSFont {
        let cleanFamily = OrbitFontFamilySettings.normalizeFamilyName(family)
        let halfPoints = max(12, Int((size * 2.0).rounded()))
        let quantizedSize = CGFloat(halfPoints) / 2.0
        let (weightBucket, canonicalWeight) = canonicalWeightBucket(for: weight)
        let key = NSFontCacheKey(
            family: cleanFamily ?? "",
            halfPoints: halfPoints,
            weightBucket: weightBucket,
            italic: italic,
            monospaced: monospaced,
            serif: false
        )
        if let hit = nsFontCache.withLock({ $0[key] })?.font {
            return hit
        }

        let fallback: NSFont = monospaced
            ? .monospacedSystemFont(ofSize: quantizedSize, weight: canonicalWeight)
            : .systemFont(ofSize: quantizedSize, weight: canonicalWeight)

        func applySymbolicTraits(_ traits: NSFontDescriptor.SymbolicTraits, to base: NSFont) -> NSFont {
            let merged = base.fontDescriptor.symbolicTraits.union(traits)
            guard let styled = NSFont(descriptor: base.fontDescriptor.withSymbolicTraits(merged), size: quantizedSize) else {
                return base
            }
            if let baseFamily = base.familyName,
               let styledFamily = styled.familyName,
               styledFamily.caseInsensitiveCompare(baseFamily) != .orderedSame {
                return base
            }
            return styled
        }

        let resolved: NSFont = {
            if let cleanFamily {
                let familyDescriptor = NSFontDescriptor(fontAttributes: [.family: cleanFamily])
                if italic {
                    let italicDesc = familyDescriptor.addingAttributes([
                        .traits: [
                            NSFontDescriptor.TraitKey.weight: canonicalWeight,
                            NSFontDescriptor.TraitKey.symbolic: NSFontDescriptor.SymbolicTraits.italic.rawValue,
                        ]
                    ])
                    if let matched = NSFont(descriptor: italicDesc, size: quantizedSize),
                       matched.familyName?.caseInsensitiveCompare(cleanFamily) == .orderedSame {
                        return matched
                    }
                }

                let weightedDesc = familyDescriptor.addingAttributes([
                    .traits: [NSFontDescriptor.TraitKey.weight: canonicalWeight]
                ])
                if let weighted = NSFont(descriptor: weightedDesc, size: quantizedSize),
                   weighted.familyName?.caseInsensitiveCompare(cleanFamily) == .orderedSame {
                    if italic {
                        return applySymbolicTraits(.italic, to: weighted)
                    }
                    return weighted
                }

                if let postScriptNamed = NSFont(name: cleanFamily, size: quantizedSize) {
                    let wantsBold = canonicalWeight.rawValue >= NSFont.Weight.semibold.rawValue
                    guard italic || wantsBold else {
                        return postScriptNamed
                    }
                    var traits: NSFontDescriptor.SymbolicTraits = []
                    if italic { traits.insert(.italic) }
                    if wantsBold { traits.insert(.bold) }
                    return applySymbolicTraits(traits, to: postScriptNamed)
                }
            }

            if italic {
                return applySymbolicTraits(.italic, to: fallback)
            }
            return fallback
        }()

        let box = SendableNSFontBox(font: resolved)
        nsFontCache.withLock { cache in
            if cache.count >= 64 {
                cache.removeAll(keepingCapacity: true)
            }
            cache[key] = box
        }
        return resolved
    }
    #endif

    #if canImport(UIKit)
    /// Resolves a native UIKit `UIFont` for code/diff surfaces, honoring optional `codeFontFamily`.
    public func uiPlatformCodeFont(
        size: CGFloat? = nil,
        weight: UIFont.Weight = .regular,
        italic: Bool = false,
        scaled: Bool = true,
        families: OrbitFontFamilySettings? = nil
    ) -> UIFont {
        let baseSize = size ?? codeFontSize
        let resolvedSize = Self.resolvedPointSize(baseSize, scale: scaled ? uiScale : 1.0)
        let family = OrbitFontFamilySettings.normalizeFamilyName((families ?? fontFamilies).codeFontFamily)
        let fallback = UIFont.monospacedSystemFont(ofSize: resolvedSize, weight: weight)
        let base: UIFont
        if let family {
            let familyDescriptor = UIFontDescriptor(fontAttributes: [.family: family])
            let weightedDesc = familyDescriptor.addingAttributes([
                .traits: [UIFontDescriptor.TraitKey.weight: weight]
            ])
            let matched = UIFont(descriptor: weightedDesc, size: resolvedSize)
            if matched.familyName.caseInsensitiveCompare(family) == .orderedSame {
                base = matched
            } else if let custom = UIFont(name: family, size: resolvedSize) {
                base = custom
            } else {
                base = fallback
            }
        } else {
            base = fallback
        }
        let wantsBold = weight.rawValue >= UIFont.Weight.semibold.rawValue
        guard italic || (family != nil && wantsBold && !base.fontDescriptor.symbolicTraits.contains(.traitBold)) else {
            return base
        }
        var traits = base.fontDescriptor.symbolicTraits
        if italic { traits.insert(.traitItalic) }
        if family != nil && wantsBold { traits.insert(.traitBold) }
        if let descriptor = base.fontDescriptor.withSymbolicTraits(traits) {
            return UIFont(descriptor: descriptor, size: resolvedSize)
        }
        return base
    }
    #endif

    private static func resolvedPointSize(_ base: CGFloat, scale: CGFloat) -> CGFloat {
        let safeBase = base.isFinite && base > 0 ? base : 13
        let safeScale = scale.isFinite && scale > 0 ? scale : 1.0
        return max(8, (safeBase * safeScale).rounded())
    }

    private static func resolveSwiftUIFont(
        family: String?,
        size: CGFloat,
        weight: Font.Weight,
        italic: Bool,
        design: Font.Design
    ) -> Font {
        var font: Font
        if let family {
            font = Font.custom(family, fixedSize: size).weight(weight)
        } else {
            font = Font.system(size: size, weight: weight, design: design)
        }
        if italic {
            font = font.italic()
        }
        return font
    }

    private static func clamp(_ value: CGFloat, min lower: CGFloat, max upper: CGFloat) -> CGFloat {
        guard value.isFinite else { return lower }
        return Swift.min(Swift.max(value, lower), upper)
    }
}

private struct OrbitDensityKey: EnvironmentKey {
    static let defaultValue: OrbitPlatformDensity = .platformDefault
}

public extension EnvironmentValues {
    var orbitDensity: OrbitPlatformDensity {
        get { self[OrbitDensityKey.self] }
        set { self[OrbitDensityKey.self] = newValue }
    }
}
