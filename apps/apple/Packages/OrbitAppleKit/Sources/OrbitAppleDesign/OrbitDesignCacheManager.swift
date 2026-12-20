import CoreGraphics
import Dispatch
import Foundation
import os
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Finite & Bounded Pixel Clamping (`1...2048`)

enum OrbitRasterPixelClamp {
    static let minPixels: Int = 1
    static let maxPixels: Int = 2048

    static func clampedPixels(
        size: CGFloat,
        displayScale: CGFloat,
        defaultSize: CGFloat
    ) -> Int {
        let safeSize = (size.isFinite && size > 0) ? size : defaultSize
        let safeScale = (displayScale.isFinite && displayScale > 0) ? min(max(displayScale, 1.0), 8.0) : 2.0
        let product = (safeSize * safeScale).rounded()
        guard product.isFinite else { return minPixels }
        if product <= CGFloat(minPixels) { return minPixels }
        if product >= CGFloat(maxPixels) { return maxPixels }
        return Int(product)
    }

    static func clampedPointSize(_ size: CGFloat, defaultSize: CGFloat) -> CGFloat {
        guard size.isFinite, size > 0 else { return defaultSize }
        return min(max(size, 1.0), CGFloat(maxPixels))
    }

    static func clampedDisplayScale(_ scale: CGFloat, defaultScale: CGFloat = 2.0) -> CGFloat {
        guard scale.isFinite, scale > 0 else { return defaultScale }
        return min(max(scale, 1.0), 8.0)
    }

    static func clampedStrokeWidth(_ width: CGFloat, defaultWidth: CGFloat = 1.75) -> CGFloat {
        guard width.isFinite, width > 0 else { return defaultWidth }
        return min(max(width, 0.5), 24.0)
    }
}

// MARK: - Unified Design Cache & OS Memory-Pressure Manager

/// Coordinates bounded CoreGraphics / CoreImage / AppKit icon & portrait caches across
/// `OrbitAppleDesign` and `OrbitAppleCore`, automatically installing a single OS memory-pressure
/// listener on first cache population.
public enum OrbitDesignCacheManager {
    private static let hooksLock = OSAllocatedUnfairLock(initialState: [String: @Sendable () -> Void]())

    #if os(macOS)
    nonisolated(unsafe) private static var memoryPressureSource: DispatchSourceMemoryPressure?
    #elseif canImport(UIKit)
    nonisolated(unsafe) private static var memoryWarningToken: NSObjectProtocol?
    #endif

    private static let listenerRegistration: Void = {
        #if os(macOS)
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: DispatchQueue.global(qos: .utility)
        )
        source.setEventHandler {
            OrbitDesignCacheManager.purgeAll()
        }
        memoryPressureSource = source
        source.resume()
        #elseif canImport(UIKit)
        memoryWarningToken = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { _ in
            OrbitDesignCacheManager.purgeAll()
        }
        #endif
    }()

    /// Ensures the process-wide memory-pressure listener is active (idempotent and lock-free after first call).
    public static func ensureRegistered() {
        _ = listenerRegistration
    }

    /// Registers an additional cache-purge callback (e.g. `OrbitDesignFFIBridge`'s AppKit `NSImage` cache)
    /// keyed by `id` so repeated registrations stay idempotent.
    public static func registerPurgeHook(_ id: String, _ hook: @escaping @Sendable () -> Void) {
        ensureRegistered()
        hooksLock.withLock { hooks in
            hooks[id] = hook
        }
    }

    /// Purges all rasterized avatar, Lucide glyph, provider mark, QR code, and bridged image caches.
    public static func purgeAll() {
        ensureRegistered()
        OrbitAvatarRasterizer.shared.purgeCache()
        OrbitLucideIconRenderer.shared.purgeCache()
        OrbitProviderIconRenderer.purgeCache()
        OrbitQRCodeGenerator.purgeCache()
        let externalHooks = hooksLock.withLock { Array($0.values) }
        for hook in externalHooks {
            hook()
        }
    }
}
