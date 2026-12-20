import Foundation
import os
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Canonical Motion Tokens (Cross-Platform iOS & macOS)

private final class OrbitReduceMotionState: @unchecked Sendable {
    static let shared = OrbitReduceMotionState()

    private struct Protected {
        var cachedValue: Bool?
        var observerInstalled: Bool = false
    }

    private let state = OSAllocatedUnfairLock(initialState: Protected())
    nonisolated(unsafe) private var observerToken: NSObjectProtocol?

    private init() {}

    deinit {
        if let token = observerToken {
            #if canImport(AppKit) && !canImport(UIKit)
            NSWorkspace.shared.notificationCenter.removeObserver(token)
            #else
            NotificationCenter.default.removeObserver(token)
            #endif
        }
    }

    var isEnabled: Bool {
        if Thread.isMainThread {
            ensureObserverOnMain()
            return refreshOnMain()
        }
        if let cached = state.withLock({ $0.cachedValue }) {
            return cached
        }
        DispatchQueue.main.async { [weak self] in
            self?.ensureObserverOnMain()
            _ = self?.refreshOnMain()
        }
        return false
    }

    private func ensureObserverOnMain() {
        let shouldInstall = state.withLock { st -> Bool in
            guard !st.observerInstalled else { return false }
            st.observerInstalled = true
            return true
        }
        guard shouldInstall else { return }
        #if canImport(UIKit)
        observerToken = NotificationCenter.default.addObserver(
            forName: UIAccessibility.reduceMotionStatusDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            _ = self?.refreshOnMain()
        }
        #elseif canImport(AppKit)
        observerToken = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            _ = self?.refreshOnMain()
        }
        #endif
    }

    @discardableResult
    private func refreshOnMain() -> Bool {
        let current: Bool
        #if canImport(UIKit)
        current = UIAccessibility.isReduceMotionEnabled
        #elseif canImport(AppKit)
        current = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        #else
        current = false
        #endif
        state.withLock { $0.cachedValue = current }
        return current
    }
}

public enum OrbitMotion {
    /// 110ms — tactile press, micro highlights (`--dur-fast`)
    public static let fast: Animation = .easeOut(duration: 0.11)
    /// 130ms — crisp dismissals & exits (`--dur-exit`)
    public static let exit: Animation = .timingCurve(0.4, 0, 1, 1, duration: 0.13)
    /// 150ms — controls, toggles, cross-dissolve (`--dur-ui`)
    public static let ui: Animation = .easeOut(duration: 0.15)
    /// 190ms — popovers, docks, overlays (`--dur-overlay`)
    public static let overlay: Animation = .easeOut(duration: 0.19)
    /// 240ms — structural panes & sheets (`--dur-panel`)
    public static let panel: Animation = .spring(response: 0.26, dampingFraction: 0.90)
    /// Critically-damped physical spring for interactive drawer glide (zero bounce, H-05)
    public static let drawerSpring: Animation = .spring(response: 0.28, dampingFraction: 1.0)

    /// Thread-safe accessor for OS Reduce Motion preference (reads live on main thread and serves
    /// lock-protected notification-updated cache on background threads without off-main AppKit/UIKit access).
    public static var systemReduceMotionEnabled: Bool {
        OrbitReduceMotionState.shared.isEnabled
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
