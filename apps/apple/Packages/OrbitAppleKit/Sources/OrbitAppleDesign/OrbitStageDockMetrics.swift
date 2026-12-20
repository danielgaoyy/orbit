import Observation
import SwiftUI

// MARK: - Per-Pane Stage Dock Metrics (Replaces Global `OrbitStageDockMetrics.shared` Singleton)

/// Per-pane observable measurements for a conversation stage's top pinned chrome and bottom
/// floating composer/decision dock.
///
/// Inject a dedicated instance into each Stage or Subagent/Peer pane via
/// `.environment(\.orbitStageDockMetrics, paneMetrics)` so concurrent panes on iPhone Duo,
/// iPad Split View, and macOS never overwrite each other's layout metrics.
@MainActor
@Observable
public final class OrbitStageDockMetrics {
    public var bottomDockHeight: CGFloat
    public var topChromeHeight: CGFloat

    public init(bottomDockHeight: CGFloat = 0, topChromeHeight: CGFloat = 0) {
        self.bottomDockHeight = bottomDockHeight.isFinite ? max(0, bottomDockHeight) : 0
        self.topChromeHeight = topChromeHeight.isFinite ? max(0, topChromeHeight) : 0
    }

    public func updateBottomDockHeight(_ height: CGFloat) {
        guard height.isFinite else { return }
        let clamped = max(0, height)
        if abs(bottomDockHeight - clamped) > 0.5 || (clamped == 0 && bottomDockHeight != 0) {
            bottomDockHeight = clamped
        }
    }

    public func updateTopChromeHeight(_ height: CGFloat) {
        guard height.isFinite else { return }
        let clamped = max(0, height)
        if abs(topChromeHeight - clamped) > 0.5 || (clamped == 0 && topChromeHeight != 0) {
            topChromeHeight = clamped
        }
    }

    public func reset() {
        if bottomDockHeight != 0 {
            bottomDockHeight = 0
        }
        if topChromeHeight != 0 {
            topChromeHeight = 0
        }
    }
}

private struct OrbitStageDockMetricsKey: EnvironmentKey {
    static let defaultValue: OrbitStageDockMetrics? = nil
}

public extension EnvironmentValues {
    var orbitStageDockMetrics: OrbitStageDockMetrics? {
        get { self[OrbitStageDockMetricsKey.self] }
        set { self[OrbitStageDockMetricsKey.self] = newValue }
    }
}
