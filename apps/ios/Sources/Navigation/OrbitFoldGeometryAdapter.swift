import Foundation
import Observation
import SwiftUI
import UIKit

// MARK: - Software Keyboard Observer for iPhone Duo Tabletop Lift

/// Tracks active docked software keyboard height in window-local coordinates without Combine
/// subscriptions or `@State` initializer churn.
///
/// Call `start()` on `.onAppear` and `stop()` on `.onDisappear`. Feeds `OrbitViewportGeometry`
/// so `.duoTabletop` lifts `OmniComposer` above the horizontal crease while a full-width docked
/// software keyboard is visible, ignoring floating iPad keyboards and hardware-keyboard shortcut bars.
@MainActor
@Observable
final class OrbitKeyboardMetricsObserver {
    private(set) var keyboardHeight: CGFloat = 0
    private(set) var isSoftwareKeyboardVisible: Bool = false

    @ObservationIgnored
    private var observers: [NSObjectProtocol] = []

    init() {}

    func start() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        let willChange = center.addObserver(
            forName: UIResponder.keyboardWillChangeFrameNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let endFrame = (notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
            MainActor.assumeIsolated {
                self?.handleKeyboardFrame(endFrame)
            }
        }
        let willHide = center.addObserver(
            forName: UIResponder.keyboardWillHideNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.update(height: 0)
            }
        }
        observers = [willChange, willHide]
    }

    func stop() {
        guard !observers.isEmpty else { return }
        for token in observers {
            NotificationCenter.default.removeObserver(token)
        }
        observers.removeAll()
        update(height: 0)
    }

    deinit {
        for token in observers {
            NotificationCenter.default.removeObserver(token)
        }
    }

    private func handleKeyboardFrame(_ screenEndFrame: CGRect?) {
        guard let screenEndFrame, !screenEndFrame.isEmpty, let window = activeKeyWindow() else {
            update(height: 0)
            return
        }
        let localEndFrame = window.convert(screenEndFrame, from: nil)
        let windowBounds = window.bounds
        let overlap = windowBounds.intersection(localEndFrame)
        guard !overlap.isNull, overlap.height > 120 else {
            update(height: 0)
            return
        }
        // Require a bottom-docked, substantially full-width keyboard so floating iPad keyboards
        // and compact hardware-keyboard accessory bars never trigger `.liftedAboveCrease`.
        let isBottomDocked = overlap.maxY >= (windowBounds.maxY - 24)
        let isSubstantiallyFullWidth = windowBounds.width > 0 && overlap.width >= (windowBounds.width * 0.7)
        update(height: (isBottomDocked && isSubstantiallyFullWidth) ? overlap.height : 0)
    }

    private func activeKeyWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let active = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else {
            return nil
        }
        return active.windows.first(where: { $0.isKeyWindow }) ?? active.windows.first
    }

    private func update(height: CGFloat) {
        let clamped = max(0, height)
        if abs(keyboardHeight - clamped) > 0.5 || (clamped == 0 && keyboardHeight != 0) {
            keyboardHeight = clamped
        }
        let visible = clamped > 0.5
        if isSoftwareKeyboardVisible != visible {
            isSoftwareKeyboardVisible = visible
        }
    }
}

// MARK: - SDK-Safe iPhone Duo / Foldable Geometry Adapter (`apple-native-client-rfc.md` §6.3)

private struct OrbitInjectedReservedRegionsKey: EnvironmentKey {
    static let defaultValue: [OrbitReservedRegion] = []
}

public extension EnvironmentValues {
    /// Optional injected reserved regions for deterministic Xcode previews and UI tests
    /// simulating iPhone Duo vertical book hinge, horizontal tabletop crease, and corner camera cutouts.
    var orbitInjectedReservedRegions: [OrbitReservedRegion] {
        get { self[OrbitInjectedReservedRegionsKey.self] }
        set { self[OrbitInjectedReservedRegionsKey.self] = newValue }
    }
}

public enum OrbitFoldGeometryAdapter {
    public static func sizeClass(_ value: UserInterfaceSizeClass?) -> OrbitSizeClass {
        switch value {
        case .compact: return .compact
        case .regular: return .regular
        case nil: return .unspecified
        @unknown default: return .unspecified
        }
    }

    /// Extracts foldable `.division` and `.occlusion` reserved regions in local point coordinates.
    ///
    /// Never gates iOS 27.1 APIs on `#if compiler(>=...)` (Xcode 27.0 and 27.1 can share compiler
    /// versions); instead gates strictly behind the explicit `ORBIT_IOS27_FOLD_APIS` build flag
    /// plus runtime `#available(iOS 27.1, *)`.
    public static func extractReservedRegions(
        from proxy: GeometryProxy,
        injected: [OrbitReservedRegion] = []
    ) -> [OrbitReservedRegion] {
        if !injected.isEmpty {
            return injected
        }
        #if DEBUG
        let debugRegions = debugLaunchArgumentReservedRegions(size: proxy.size)
        if !debugRegions.isEmpty {
            return debugRegions
        }
        #endif
        #if ORBIT_IOS27_FOLD_APIS
        if #available(iOS 27.1, *) {
            var regions: [OrbitReservedRegion] = []
            for division in proxy.reservedRegions(kind: .division, options: .includeInactive) {
                let rect = division.frame(in: .local)
                regions.append(
                    OrbitReservedRegion(
                        kind: .division,
                        x: Double(rect.origin.x),
                        y: Double(rect.origin.y),
                        width: Double(rect.size.width),
                        height: Double(rect.size.height)
                    )
                )
            }
            for occlusion in proxy.reservedRegions(kind: .occlusion) {
                let rect = occlusion.frame(in: .local)
                regions.append(
                    OrbitReservedRegion(
                        kind: .occlusion,
                        x: Double(rect.origin.x),
                        y: Double(rect.origin.y),
                        width: Double(rect.size.width),
                        height: Double(rect.size.height)
                    )
                )
            }
            return regions
        }
        #endif
        return []
    }

    public static func makeViewportGeometry(
        size: CGSize,
        reservedRegions: [OrbitReservedRegion],
        horizontalSizeClass: UserInterfaceSizeClass?,
        verticalSizeClass: UserInterfaceSizeClass?,
        keyboardHeight: CGFloat,
        isSoftwareKeyboardVisible: Bool
    ) -> OrbitViewportGeometry {
        OrbitViewportGeometry(
            width: Double(size.width),
            height: Double(size.height),
            horizontalSizeClass: sizeClass(horizontalSizeClass),
            verticalSizeClass: sizeClass(verticalSizeClass),
            reservedRegions: reservedRegions,
            isSoftwareKeyboardVisible: isSoftwareKeyboardVisible,
            keyboardHeight: Double(keyboardHeight)
        )
    }

    #if DEBUG
    private static func debugLaunchArgumentReservedRegions(size: CGSize) -> [OrbitReservedRegion] {
        let args = ProcessInfo.processInfo.arguments
        var regions: [OrbitReservedRegion] = []
        if let idx = args.firstIndex(of: "-orbitMockHorizontalCreaseY"),
           idx + 1 < args.count,
           let y = Double(args[idx + 1]),
           size.width > 0 {
            regions.append(
                OrbitReservedRegion(kind: .division, x: 0, y: y, width: Double(size.width), height: 8)
            )
        }
        if let idx = args.firstIndex(of: "-orbitMockVerticalCreaseX"),
           idx + 1 < args.count,
           let x = Double(args[idx + 1]),
           size.height > 0 {
            regions.append(
                OrbitReservedRegion(kind: .division, x: x, y: 0, width: 8, height: Double(size.height))
            )
        }
        if args.contains("-orbitMockTrailingCameraOcclusion"), size.width > 120 {
            regions.append(
                OrbitReservedRegion(kind: .occlusion, x: Double(size.width) - 50, y: 12, width: 28, height: 28)
            )
        }
        return regions
    }
    #endif
}
