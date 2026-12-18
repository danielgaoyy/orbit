import SwiftUI

// MARK: - Platform Density & Orthogonal Typography (`apple-native-client-rfc.md` §4.4)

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
        uiScale: CGFloat = 1.0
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

    /// macOS Raycast Agents-inspired pointer ergonomics (calm 28pt sidebar rows, 15/13/11pt scale).
    public static let macOSPointerDefault = OrbitPlatformDensity(
        mode: .pointer,
        hitTargetHeight: 28,
        sidebarRowHeight: 28,
        toolbarHeight: 38,
        stageMaxReadingWidth: 820,
        primaryFontSize: 15,
        secondaryFontSize: 13,
        metaFontSize: 11,
        readingFontSize: 14,
        codeFontSize: 12.5,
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
        uiScale: CGFloat? = nil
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
            uiScale: uiScale ?? self.uiScale
        )
    }

    public var scaledReadingFont: Font {
        .system(size: (readingFontSize * uiScale).rounded(), weight: .regular, design: .default)
    }

    public var scaledCodeFont: Font {
        .system(size: (codeFontSize * uiScale).rounded(), weight: .regular, design: .monospaced)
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
