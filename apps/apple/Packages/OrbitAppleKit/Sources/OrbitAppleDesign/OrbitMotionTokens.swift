import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Canonical Motion Tokens (Cross-Platform iOS & macOS)

public enum OrbitMotion {
    /// 110ms — tactile press, micro highlights
    public static let fast: Animation = .easeOut(duration: 0.11)
    /// 150ms — controls, toggles, cross-dissolve
    public static let ui: Animation = .easeOut(duration: 0.15)
    /// 190ms — popovers, docks, overlays
    public static let overlay: Animation = .easeOut(duration: 0.19)
    /// 240ms — structural panes & sheets
    public static let panel: Animation = .spring(response: 0.26, dampingFraction: 0.90)
    /// Critically-damped physical spring for interactive drawer glide (zero bounce, H-05)
    public static let drawerSpring: Animation = .spring(response: 0.28, dampingFraction: 1.0)

    public static var systemReduceMotionEnabled: Bool {
        #if canImport(UIKit)
        return UIAccessibility.isReduceMotionEnabled
        #elseif canImport(AppKit)
        return NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        #else
        return false
        #endif
    }

    /// Returns `nil` when Reduce Motion is enabled, otherwise returns `animation` (H-36).
    public static func resolve(
        _ animation: Animation,
        reduceMotion: Bool? = nil
    ) -> Animation? {
        let isReduced = reduceMotion ?? systemReduceMotionEnabled
        return isReduced ? nil : animation
    }

    /// Executes `body` with `OrbitMotion.resolve(...)` so reduced-motion users never get motion sickness.
    @discardableResult
    public static func withResolvedAnimation<Result>(
        _ animation: Animation = ui,
        reduceMotion: Bool? = nil,
        _ body: () throws -> Result
    ) rethrows -> Result {
        try withAnimation(resolve(animation, reduceMotion: reduceMotion), body)
    }
}
