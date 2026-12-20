import AppKit
import Foundation
import Observation

// MARK: - Native macOS Source-List Sidebar Metrics (System Settings → Appearance → Sidebar Icon Size)

/// Pure value-typed macOS native sidebar metrics resolved directly from AppKit's
/// `NSOutlineView(.sourceList, rowSizeStyle: .default)` (Small 24pt / Medium 32pt / Large 40pt on
/// macOS 26+ Liquid Glass; Small 20pt / Medium 28pt / Large 32pt on macOS 14–15).
public struct OrbitMacNativeSidebarSizing: Equatable, Sendable {
    public let rowSizeStyleRaw: Int
    /// Primary interactive row height (top nav menus, project folders, workspaces, conversations, footer).
    public let rowHeight: CGFloat
    /// Secondary utility row height (`Show more`, `Show less`, empty filter hint).
    public let secondaryRowHeight: CGFloat
    /// Section group header height (`Needs Attention`, `Pinned`).
    public let sectionHeaderHeight: CGFloat
    /// Actionable section header height (`Projects` header with sort/filter & add buttons).
    public let actionHeaderHeight: CGFloat
    /// Vertical gap between sibling rows inside the sidebar list.
    public let rowSpacing: CGFloat
    /// Selection / hover pill corner radius (10pt on macOS 26+ Liquid Glass Medium/Large).
    public let rowCornerRadius: CGFloat
    /// Secondary row pill corner radius.
    public let secondaryCornerRadius: CGFloat
    /// Primary row title font size (`13pt` = `NSFont.systemFontSize` at Medium).
    public let titleFontSize: CGFloat
    /// Leading SF Symbol size for nav & folder icons.
    public let iconFontSize: CGFloat
    /// Secondary row font size (`Show more`, empty hints).
    public let secondaryFontSize: CGFloat
    /// Trailing metadata / badge / relative-time font size.
    public let metaFontSize: CGFloat
    /// Inline hover action button size (`Archive`, `⋯`, `+`, `Reconnect`).
    public let actionButtonSize: CGFloat
    /// Outer horizontal margin inside the sidebar container.
    public let horizontalOuterPadding: CGFloat
    /// Inner horizontal padding inside each selectable row pill.
    public let horizontalInnerPadding: CGFloat

    public static func resolve(
        rowSizeStyle: NSTableView.RowSizeStyle,
        systemRowHeight: CGFloat,
        isLiquidGlassMacOS: Bool
    ) -> OrbitMacNativeSidebarSizing {
        let effectiveStyle: NSTableView.RowSizeStyle = {
            switch rowSizeStyle {
            case .small, .medium, .large:
                return rowSizeStyle
            default:
                return .medium
            }
        }()

        let fallbackHeight: CGFloat = {
            switch effectiveStyle {
            case .small:
                return isLiquidGlassMacOS ? 24 : 20
            case .large:
                return isLiquidGlassMacOS ? 40 : 32
            default:
                return isLiquidGlassMacOS ? 32 : 28
            }
        }()

        let resolvedRowHeight: CGFloat = {
            guard systemRowHeight.isFinite, systemRowHeight >= 20, systemRowHeight <= 48 else {
                return fallbackHeight
            }
            return systemRowHeight.rounded()
        }()

        switch effectiveStyle {
        case .small:
            let radius: CGFloat = isLiquidGlassMacOS ? 8 : 6
            return OrbitMacNativeSidebarSizing(
                rowSizeStyleRaw: effectiveStyle.rawValue,
                rowHeight: resolvedRowHeight,
                secondaryRowHeight: max(22, resolvedRowHeight - 2),
                sectionHeaderHeight: 20,
                actionHeaderHeight: 22,
                rowSpacing: 1,
                rowCornerRadius: radius,
                secondaryCornerRadius: max(6, radius - 1),
                titleFontSize: 12,
                iconFontSize: 12,
                secondaryFontSize: 11,
                metaFontSize: 10,
                actionButtonSize: 18,
                horizontalOuterPadding: 8,
                horizontalInnerPadding: 8
            )
        case .large:
            let radius: CGFloat = isLiquidGlassMacOS ? 10 : 8
            return OrbitMacNativeSidebarSizing(
                rowSizeStyleRaw: effectiveStyle.rawValue,
                rowHeight: resolvedRowHeight,
                secondaryRowHeight: max(28, resolvedRowHeight - 6),
                sectionHeaderHeight: 24,
                actionHeaderHeight: 26,
                rowSpacing: 1,
                rowCornerRadius: radius,
                secondaryCornerRadius: max(7, radius - 2),
                titleFontSize: 14,
                iconFontSize: 15,
                secondaryFontSize: 13,
                metaFontSize: 12,
                actionButtonSize: 24,
                horizontalOuterPadding: 8,
                horizontalInnerPadding: 10
            )
        default: // .medium (macOS System Default)
            let radius: CGFloat = isLiquidGlassMacOS ? 10 : 8
            return OrbitMacNativeSidebarSizing(
                rowSizeStyleRaw: effectiveStyle.rawValue,
                rowHeight: resolvedRowHeight,
                secondaryRowHeight: max(24, resolvedRowHeight - 4),
                sectionHeaderHeight: 22,
                actionHeaderHeight: 24,
                rowSpacing: 1,
                rowCornerRadius: radius,
                secondaryCornerRadius: max(7, radius - 2),
                titleFontSize: 13,
                iconFontSize: 14,
                secondaryFontSize: 12,
                metaFontSize: 11,
                actionButtonSize: 22,
                horizontalOuterPadding: 8,
                horizontalInnerPadding: 10
            )
        }
    }
}

/// Live `@MainActor @Observable` provider that probes AppKit's real `NSOutlineView(.sourceList)`
/// and automatically tracks System Settings → Appearance → Sidebar icon size changes.
@MainActor
@Observable
public final class OrbitMacNativeSidebarMetrics {
    public static let shared = OrbitMacNativeSidebarMetrics()

    public private(set) var sizing: OrbitMacNativeSidebarSizing

    @ObservationIgnored private let probeOutlineView: NSOutlineView
    @ObservationIgnored private var rowHeightObservation: NSKeyValueObservation?
    @ObservationIgnored private var sizeStyleObservation: NSKeyValueObservation?
    @ObservationIgnored private let distributedObserver = OrbitNotificationObserverHolder()
    @ObservationIgnored private let appActiveObserver = OrbitNotificationObserverHolder()

    private static var isLiquidGlassMacOS: Bool {
        if #available(macOS 26.0, *) {
            return true
        }
        return false
    }

    private init() {
        let probe = NSOutlineView(frame: NSRect(x: 0, y: 0, width: 260, height: 400))
        probe.style = .sourceList
        probe.rowSizeStyle = .default
        self.probeOutlineView = probe
        self.sizing = OrbitMacNativeSidebarSizing.resolve(
            rowSizeStyle: probe.effectiveRowSizeStyle,
            systemRowHeight: probe.rowHeight,
            isLiquidGlassMacOS: Self.isLiquidGlassMacOS
        )

        rowHeightObservation = probe.observe(\.rowHeight, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.refreshFromSystem()
            }
        }
        sizeStyleObservation = probe.observe(\.effectiveRowSizeStyle, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.refreshFromSystem()
            }
        }
        distributedObserver.observe(
            center: DistributedNotificationCenter.default(),
            name: NSNotification.Name("AppleSidebarIconSizeChanged"),
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshFromSystem()
            }
        }
        appActiveObserver.observe(
            name: NSApplication.didBecomeActiveNotification,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshFromSystem()
            }
        }
    }

    public func refreshFromSystem() {
        // Re-apply `.default` so AppKit re-queries `NSGlobalDomain.NSTableViewDefaultSizeMode`.
        probeOutlineView.rowSizeStyle = .default
        let next = OrbitMacNativeSidebarSizing.resolve(
            rowSizeStyle: probeOutlineView.effectiveRowSizeStyle,
            systemRowHeight: probeOutlineView.rowHeight,
            isLiquidGlassMacOS: Self.isLiquidGlassMacOS
        )
        if sizing != next {
            sizing = next
        }
    }
}

// MARK: - Sidebar Display & Status Signal Logic (Tauri & OrbitAppleLogic Parity)

public extension FfiAgentCard {
    /// True when the agent has an armed timer/schedule while not actively running in the foreground.
    var isTimerWaiting: Bool {
        !isForegroundRunning && hasArmedTimers
    }

    /// True when the agent has active non-timer async work (running subagents, background tasks, or goals).
    var isAsyncWorkRunning: Bool {
        if let waiting = waitingOn {
            if waiting.subagents > 0 || waiting.backgroundTasks > 0 || waiting.goals > 0 {
                return true
            }
            if waiting.timers > 0 {
                return false
            }
        }
        if hasRunningSubagents || hasBackgroundTasks {
            return true
        }
        return hasPendingAsyncWork && !hasArmedTimers
    }

    /// True while foreground turn or non-timer async work is actively executing (shows trailing spinner).
    var isRunningOrAsync: Bool {
        isForegroundRunning || isAsyncWorkRunning
    }

    /// Mirrors Tauri `canQuickArchiveThread`: quick-archive is offered only on settled, non-blocked sessions.
    var canQuickArchive: Bool {
        !isForegroundRunning && !isAsyncWorkRunning && !isAwaitingPermission
    }

    /// True when the session represents a user-visible error state.
    var isErrorState: Bool {
        if activityState == .error {
            return true
        }
        let lower = statusLabel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower == "error" || lower.contains("error") || lower.contains("failed")
    }

    /// True when this session was dispatched by the Personal Agent router (sovereign conversation).
    var isRoutedConversation: Bool {
        if let routed = labels["orbit.routed_by_agent"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !routed.isEmpty {
            return true
        }
        return false
    }
}

public enum OrbitMacSidebarLeftGlyph: Equatable, Sendable {
    case awaitingPermissionDot
    case errorDot
    case unreadDot
    case timerIcon
    case worktreeIcon
    case none
}

public enum OrbitMacCollapsedProjectBadge: Equatable, Sendable {
    case approval
    case running
    case unread
    case timer
    case count(Int)
    case none
}

/// Priority signal for curated mission workspaces (`hasConflict > awaitingPermission > error > running > unread > timer > idle`).
public enum OrbitMacCuratedWorkspaceSignal: Equatable, Sendable {
    case conflict
    case awaitingPermission(count: Int)
    case error(count: Int)
    case running(count: Int)
    case unread(count: Int)
    case timer(count: Int)
    case idle
}

/// Keyboard navigation entry extracted in display order from flattened sidebar rows.
public struct OrbitSidebarNavItem: Equatable, Hashable, Sendable {
    public let rowId: String
    public let threadKey: String
    public let hostId: String
    public let agentId: String
    public let title: String

    public init(rowId: String, threadKey: String, hostId: String, agentId: String, title: String) {
        self.rowId = rowId
        self.threadKey = threadKey
        self.hostId = hostId
        self.agentId = agentId
        self.title = title
    }
}

/// Wire-safe drag-and-drop payload encoded as a prefixed JSON string for SwiftUI `.draggable`/`.dropDestination`.
public enum OrbitSidebarDragPayload: Codable, Equatable, Sendable {
    public static let wirePrefix = "orbit-sidebar-dnd-v1:"

    case pinnedConversation(threadKey: String, hostId: String, agentId: String)
    case project(projectId: String, hostId: String, sortOrderKey: String)
    case conversation(
        threadKey: String,
        hostId: String,
        agentId: String,
        projectId: String,
        sourceWorkspaceId: String?,
        scopeKey: String
    )

    public func encodeWireString() -> String {
        guard let data = try? JSONEncoder().encode(self),
              let json = String(data: data, encoding: .utf8) else {
            return ""
        }
        return Self.wirePrefix + json
    }

    public static func decode(from wire: String) -> OrbitSidebarDragPayload? {
        guard wire.hasPrefix(wirePrefix) else { return nil }
        let json = String(wire.dropFirst(wirePrefix.count))
        guard let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(OrbitSidebarDragPayload.self, from: data)
    }
}
