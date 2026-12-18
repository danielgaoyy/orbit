import CoreGraphics
import OrbitAppleDesign
import OrbitCoreFFI
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - FFI Bridges for OrbitAppleDesign (Keeps OrbitAppleDesign Free of Rust FFI Dependencies)

public extension OrbitProviderBrand {
    init(ffi provider: FfiProviderKind) {
        switch provider {
        case .antigravity: self = .antigravity
        case .codex: self = .codex
        case .claudeCode: self = .claudeCode
        case .openCode: self = .openCode
        case .geminiCli: self = .geminiCli
        case .cursorAgent: self = .cursorAgent
        case .copilot: self = .copilot
        case .goose: self = .goose
        case .pi: self = .pi
        case .kimi: self = .kimi
        case .cline: self = .cline
        case .mistralVibe: self = .mistralVibe
        case .augment: self = .augment
        case .acp: self = .acp
        }
    }
}

public extension OrbitPalette {
    func connectionColor(_ state: FfiConnectionState) -> Color {
        switch state {
        case .onlineDirect:
            return direct
        case .onlineRelay:
            return relay
        case .connectingDirect, .connectingRelay:
            return warning
        case .disconnected:
            return fgMuted
        }
    }

    func providerAccent(_ provider: FfiProviderKind) -> Color {
        providerBrandAccent(OrbitProviderBrand(ffi: provider))
    }
}

/// Cross-platform native vector provider icon view backed by pure `CoreGraphics` `CGImage` cache.
public struct OrbitProviderIcon: View {
    public let provider: FfiProviderKind
    public var size: CGFloat

    @Environment(\.orbitPalette) private var palette
    @Environment(\.displayScale) private var displayScale

    public init(provider: FfiProviderKind, size: CGFloat = 16) {
        self.provider = provider
        self.size = size
    }

    public var body: some View {
        let brand = OrbitProviderBrand(ffi: provider)
        let safeScale = max(displayScale, 1.0)
        Group {
            if let cg = OrbitProviderIconRenderer.cgImage(
                for: brand,
                size: size,
                displayScale: safeScale,
                isDark: palette.isDark
            ) {
                Image(decorative: cg, scale: safeScale)
                    .resizable()
            } else {
                Image(systemName: "sparkles")
                    .resizable()
                    .scaledToFit()
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    #if canImport(UIKit)
    /// Cached high-DPI `UIImage` for UIKit-backed controls (`Picker`, `Menu`, etc.).
    @MainActor
    public static func uiImage(
        for provider: FfiProviderKind,
        size: CGFloat = 18,
        displayScale: CGFloat? = nil,
        isDark: Bool? = nil
    ) -> UIImage {
        let brand = OrbitProviderBrand(ffi: provider)
        let effectiveScale = max(displayScale ?? UIGraphicsImageRendererFormat.preferred().scale, 1.0)
        let isMultiColor = OrbitProviderIconRenderer.isMultiColorBrandMark(brand)
        let renderingMode: UIImage.RenderingMode = (isMultiColor || isDark != nil) ? .alwaysOriginal : .alwaysTemplate
        guard let cg = OrbitProviderIconRenderer.cgImage(
            for: brand,
            size: size,
            displayScale: effectiveScale,
            isDark: isDark
        ) else {
            return UIImage()
        }
        return UIImage(cgImage: cg, scale: effectiveScale, orientation: .up)
            .withRenderingMode(renderingMode)
    }
    #endif

    #if canImport(AppKit)
    /// Cached high-DPI `NSImage` for AppKit menus, toolbars, and popovers.
    public static func nsImage(
        for provider: FfiProviderKind,
        size: CGFloat = 18,
        displayScale: CGFloat = 2.0,
        isDark: Bool? = nil
    ) -> NSImage {
        let brand = OrbitProviderBrand(ffi: provider)
        let isMultiColor = OrbitProviderIconRenderer.isMultiColorBrandMark(brand)
        guard let cg = OrbitProviderIconRenderer.cgImage(
            for: brand,
            size: size,
            displayScale: displayScale,
            isDark: isDark
        ) else {
            return NSImage()
        }
        let img = NSImage(cgImage: cg, size: NSSize(width: size, height: size))
        img.isTemplate = !isMultiColor && isDark == nil
        return img
    }
    #endif
}
