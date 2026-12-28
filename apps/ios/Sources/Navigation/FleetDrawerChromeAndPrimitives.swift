import Combine
import SwiftUI
import UIKit

enum DrawerLayout {
    static let chromeHorizontalPadding: CGFloat = OrbitSpacing.lg
    static let rowOuterInset: CGFloat = 10
    static let rowInnerLeading: CGFloat = 10
    static let rowInnerTrailing: CGFloat = 18
    static let iconColumnWidth: CGFloat = 20
    static let iconTitleSpacing: CGFloat = 10
    static let rowCornerRadius: CGFloat = 11
    static let singleLineMinHeight: CGFloat = 40
    static let projectHeaderMinHeight: CGFloat = 36
    static let sectionHeaderMinHeight: CGFloat = 32
    static let trailingActionButtonWidth: CGFloat = OrbitSpacing.hitTarget
    static let trailingActionOuterOffset: CGFloat = 4
    static let headerTrailingActionPadding: CGFloat = 14
    static let workspaceIndent: CGFloat = 14
    static let workspaceChildIndent: CGFloat = 14

    static func selectedRowFill(for palette: OrbitPalette) -> Color {
        palette.isDark
            ? Color.white.opacity(0.105)
            : Color(hex: "#14161D").opacity(0.068)
    }

    static func softSurfaceFill(for palette: OrbitPalette) -> Color {
        palette.isDark
            ? Color.white.opacity(0.08)
            : Color.black.opacity(0.055)
    }
}

enum DrawerTypography {
    static func navTitle(_ weight: Font.Weight = .regular) -> Font {
        .system(.subheadline, design: .default, weight: weight)
    }

    static func sectionHeader() -> Font {
        .system(.footnote, design: .default, weight: .semibold)
    }

    static func projectTitle(_ weight: Font.Weight = .medium) -> Font {
        .system(.subheadline, design: .default, weight: weight)
    }

    static func rowTitle(_ weight: Font.Weight = .regular) -> Font {
        .system(.subheadline, design: .default, weight: weight)
    }

    static func meta(_ weight: Font.Weight = .regular) -> Font {
        .system(.caption, design: .default, weight: weight).monospacedDigit()
    }

    static func badge(_ weight: Font.Weight = .medium) -> Font {
        .system(.caption2, design: .default, weight: weight)
    }
}

// MARK: - Sidebar Chrome Snapshot, Button Styles & Inline Title/Host Layout

// Wave 1's row projection deliberately excludes drawer navigation and badge state.
@MainActor
final class FleetDrawerChrome: ObservableObject {
    struct Snapshot: Equatable {
        struct Host: Equatable {
            let compactLabel: String
            let connectionState: FfiConnectionState
        }

        struct HostEntry: Identifiable, Equatable {
            let hostId: String
            let compactLabel: String
            let statusDetail: String
            let statusSymbolName: String
            let connectionState: FfiConnectionState
            let pendingApprovalCount: UInt32

            var id: String { hostId }
        }

        let hostCount: Int
        let firstHostId: String?
        let hostsById: [String: Host]
        let hostEntries: [HostEntry]
        let fleetHealth: OrbitFleetHealthSummary
        let selectedHostId: String?
        let normalizedDraftPathKey: String?
        let hasLocalDaemon: Bool
        let hasOutdatedHosts: Bool
        let isPersonalAgentSelected: Bool
        let isShowingGlobalOverview: Bool
        let isShowingPersonalAgentSetup: Bool
        let isAutomationsSelected: Bool
        let hasRouterAgent: Bool
        let pendingApprovals: Int
        let personalAgentNeedsYouCount: Int
        let activeScheduleCount: Int
        let archivedCount: Int
        let sort: OrbitSidebarProjectSort
        let filter: OrbitSidebarThreadFilter
        let activeGoalStatusByAgentKey: [String: FfiGoalStatus]

        private static func hostStatusSymbol(for host: FfiHostCard) -> String {
            switch host.connectionState {
            case .onlineDirect:
                return (host.viaSshTunnel || host.routeMode == .sshTunnel)
                    ? "lock.shield"
                    : "bolt.horizontal.circle"
            case .onlineRelay:
                return "cloud"
            case .connectingDirect, .connectingRelay:
                return "arrow.triangle.2.circlepath"
            case .disconnected:
                return "wifi.slash"
            }
        }

        @MainActor init(store: OrbitIosStore) {
            let hosts = store.hosts
            hostCount = hosts.count
            firstHostId = hosts.first?.hostId
            var map: [String: Host] = [:]
            var entries: [HostEntry] = []
            entries.reserveCapacity(hosts.count)
            for host in hosts {
                guard map[host.hostId] == nil else { continue }
                let compact = OrbitFormatters.compactHostLabel(for: host, in: hosts)
                map[host.hostId] = Host(compactLabel: compact, connectionState: host.connectionState)
                let route = OrbitFormatters.compactTopBarConnectionLabel(for: host)
                let detail = host.lastPingMs.map { "\(route) · \($0)ms" } ?? route
                entries.append(
                    HostEntry(
                        hostId: host.hostId,
                        compactLabel: compact,
                        statusDetail: detail,
                        statusSymbolName: Self.hostStatusSymbol(for: host),
                        connectionState: host.connectionState,
                        pendingApprovalCount: host.pendingApprovalCount
                    )
                )
            }
            hostsById = map
            hostEntries = entries
            fleetHealth = OrbitFleetHealthLogic.summarize(phases: hosts.map { host in
                switch host.connectionState {
                case .onlineDirect: return .onlineDirect
                case .onlineRelay: return .onlineRelay
                case .connectingDirect: return .connectingDirect
                case .connectingRelay: return .connectingRelay
                case .disconnected: return .disconnected
                }
            })
            selectedHostId = store.selectedHostId
            if store.isDraftNewSession, let hid = store.selectedHostId {
                normalizedDraftPathKey = OrbitSidebarProjectionBuilder.pathKey(hid, store.activeCwd)
            } else {
                normalizedDraftPathKey = nil
            }
            hasLocalDaemon = store.localDaemonUri != nil
            hasOutdatedHosts = !store.outdatedOnlineHosts.isEmpty
            isPersonalAgentSelected = store.isActiveAgentPersonalAgent || store.isShowingPersonalAgentSetup
            isShowingGlobalOverview = store.isShowingGlobalOverview
            isShowingPersonalAgentSetup = store.isShowingPersonalAgentSetup
            isAutomationsSelected = store.activeSheet == .automations
            hasRouterAgent = store.resolvedPersonalAgentRef != nil
            pendingApprovals = Int(store.totalPendingApprovals)
            personalAgentNeedsYouCount = Int(
                store.personalAgentBriefing?.counts.needsYou ?? store.totalPendingApprovals
            )
            activeScheduleCount = store.cachedActiveScheduleCount
            archivedCount = store.archivedAgentsCount
            sort = store.sidebarProjectSort
            filter = store.sidebarThreadFilter

            var goalStatuses: [String: FfiGoalStatus] = [:]
            for (hid, detail) in store.hostDetailsByHostId {
                for goal in detail.goalRuns where OrbitIosGoalShelfModel.isActiveOrPaused(goal.status) {
                    goalStatuses["\(hid)::\(goal.agentId)"] = goal.status
                }
            }
            if let hid = store.selectedHostId, !hid.isEmpty {
                for goal in store.goalRuns where OrbitIosGoalShelfModel.isActiveOrPaused(goal.status) {
                    goalStatuses["\(hid)::\(goal.agentId)"] = goal.status
                }
            }
            activeGoalStatusByAgentKey = goalStatuses
        }
    }

    @Published private(set) var state: Snapshot
    private var subscription: AnyCancellable?
    private let isCompactOverlay: Bool
    private var isVisible: Bool
    private var isDirtyWhileHidden = false

    @MainActor
    func setVisible(_ visible: Bool, store: OrbitIosStore) {
        guard isVisible != visible else { return }
        isVisible = visible
        if visible && isDirtyWhileHidden {
            isDirtyWhileHidden = false
            let next = Snapshot(store: store)
            if state != next { state = next }
        }
    }

    init(store: OrbitIosStore, isCompactOverlay: Bool) {
        self.isCompactOverlay = isCompactOverlay
        self.isVisible = !isCompactOverlay || store.isDrawerOpen
        state = Snapshot(store: store)
        func changes<P: Publisher>(_ publisher: P) -> AnyPublisher<Void, Never> where P.Failure == Never {
            publisher.dropFirst().map { _ in () }.eraseToAnyPublisher()
        }

        subscription = Publishers.MergeMany([
            changes(store.$hosts),
            changes(store.$selectedHostId.removeDuplicates()),
            changes(store.$selectedAgentId.removeDuplicates()),
            changes(store.$activeCwd.removeDuplicates()),
            changes(store.$localDaemonUri.removeDuplicates()),
            changes(store.$isShowingGlobalOverview.removeDuplicates()),
            changes(store.$isShowingPersonalAgentSetup.removeDuplicates()),
            changes(store.$personalAgentBriefing),
            changes(store.$goalRuns),
            changes(store.$activeSheet),
            changes(store.$routerHostCandidates),
            changes(store.$totalPendingApprovals.removeDuplicates()),
            changes(store.$cachedActiveScheduleCount.removeDuplicates()),
            changes(
                store.$hostDetailsByHostId
                    .compactMap { [weak self] details -> [String: String]? in
                        guard let self else { return nil }
                        guard self.isVisible else {
                            self.isDirtyWhileHidden = true
                            return nil
                        }
                        return details.mapValues { detail in
                            let activeGoalSig = detail.goalRuns
                                .filter { OrbitIosGoalShelfModel.isActiveOrPaused($0.status) }
                                .map { "\($0.agentId):\($0.status)" }
                                .sorted()
                            return "\(detail.archivedAgents.count)|\(activeGoalSig.joined(separator: ","))"
                        }
                    }
                    .removeDuplicates()
            ),
            changes(
                store.$currentHostDetail
                    .map { detail -> (String, Int, String?)? in
                        guard let detail else { return nil }
                        let routerId = detail.agents.first(where: \.isPersonalRouter)?.agentId
                        return (detail.host.hostId, detail.archivedAgents.count, routerId)
                    }
                    .removeDuplicates { lhs, rhs in
                        lhs?.0 == rhs?.0 && lhs?.1 == rhs?.1 && lhs?.2 == rhs?.2
                    }
            ),
            changes(store.$sidebarProjectSort.removeDuplicates()),
            changes(store.$sidebarThreadFilter.removeDuplicates()),
            changes(
                store.stageState.$agentStage
                    .filter { [weak self] _ in
                        guard let self else { return false }
                        if !self.isVisible {
                            self.isDirtyWhileHidden = true
                            return false
                        }
                        return true
                    }
                    .map { $0?.agent?.isPersonalRouter }
                    .removeDuplicates()
            )
        ])
        // Published values arrive before the store's setters finish. Read once after the update.
        .debounce(for: .zero, scheduler: RunLoop.main)
        .sink { [weak self, weak store] in
            guard let self, let store else { return }
            guard self.isVisible else {
                self.isDirtyWhileHidden = true
                return
            }
            let next = Snapshot(store: store)
            if state != next { state = next }
        }
    }
}

extension View {
    @ViewBuilder
    func orbitZeroListSectionSpacing() -> some View {
        if #available(iOS 17.0, *) {
            self.listSectionSpacing(0)
        } else {
            self
        }
    }
}

struct OrbitSidebarRowButtonStyle: ButtonStyle {
    let isSelected: Bool
    var selectedFill: Color? = nil
    var restingFill: Color = .clear
    var strokeColor: Color? = nil
    var cornerRadius: CGFloat = DrawerLayout.rowCornerRadius

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale

    func makeBody(configuration: Configuration) -> some View {
        let baseFill = isSelected ? (selectedFill ?? palette.activeRowFill) : restingFill
        let strokeWidth = max(1.0 / max(displayScale, 1.0), 0.75)
        configuration.label
            .background {
                ZStack {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(baseFill)
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(palette.activeRowFill)
                        .opacity(configuration.isPressed ? (isSelected ? 0.55 : 0.88) : 0)
                }
            }
            .overlay {
                if let strokeColor {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(strokeColor, lineWidth: strokeWidth)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .animation(
                OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion),
                value: configuration.isPressed
            )
    }
}

struct OrbitChromePressButtonStyle: ButtonStyle {
    var usesNativeGlass: Bool = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewBuilder
    func makeBody(configuration: Configuration) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            if usesNativeGlass {
                configuration.label
            } else {
                fallbackBody(configuration)
            }
        } else {
            fallbackBody(configuration)
        }
        #else
        fallbackBody(configuration)
        #endif
    }

    private func fallbackBody(_ configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.96 : 1.0)
            .opacity(configuration.isPressed ? 0.76 : 1.0)
            .animation(
                OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion),
                value: configuration.isPressed
            )
    }
}

/// Flush-left inline layout placing a primary title followed by a tight `spacing` gap (`6pt`) and 0–2 compact badges
/// without hard-capping badge widths when spare room exists or starving short titles on narrow `260pt` sidebars.
struct OrbitProjectTitleHostLayout: Layout {
    var spacing: CGFloat = 6

    private static func safeExtent(_ value: CGFloat) -> CGFloat {
        value.isFinite && value > 0 ? value : 0
    }

    private func computeWidths(maxWidth: CGFloat?, subviews: Subviews) -> [CGFloat] {
        guard !subviews.isEmpty else { return [] }
        if subviews.count == 1 {
            if let maxWidth, maxWidth.isFinite {
                guard maxWidth > 0 else { return [0] }
                let measured = subviews[0].sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
                return [min(maxWidth, Self.safeExtent(measured.width))]
            }
            return [Self.safeExtent(subviews[0].sizeThatFits(.unspecified).width)]
        }

        let ideals = subviews.map { Self.safeExtent($0.sizeThatFits(.unspecified).width) }
        let totalSpacing = spacing * CGFloat(subviews.count - 1)
        let totalIdeal = ideals.reduce(0, +) + totalSpacing
        guard let maxWidth, maxWidth.isFinite else {
            return ideals
        }
        if maxWidth <= 0 {
            return Array(repeating: 0, count: subviews.count)
        }
        if totalIdeal <= maxWidth {
            return ideals
        }

        let badgeCount = subviews.count - 1
        let budget = max(0, maxWidth - totalSpacing)
        let primaryIdeal = ideals[0]
        let badgeIdeals = Array(ideals.dropFirst())
        let badgeIdealSum = badgeIdeals.reduce(0, +)

        let primaryWidth: CGFloat
        if primaryIdeal <= floor(budget * 0.45) {
            primaryWidth = primaryIdeal
        } else {
            let shareRatio: CGFloat = badgeCount == 1 ? 0.36 : 0.44
            let minRatio: CGFloat = badgeCount == 1 ? 0.54 : 0.48
            let badgeShareCap = min(badgeIdealSum, max(44 * CGFloat(badgeCount), floor(budget * shareRatio)))
            let primaryMin = min(primaryIdeal, floor(budget * minRatio))
            primaryWidth = min(budget, max(min(primaryIdeal, budget - badgeShareCap), primaryMin))
        }

        var remaining = max(0, budget - primaryWidth)
        var widths: [CGFloat] = [Self.safeExtent(primaryWidth)]
        if badgeIdealSum <= 0 {
            widths.append(contentsOf: Array(repeating: 0, count: badgeCount))
        } else {
            for idx in 0..<badgeCount {
                let ideal = badgeIdeals[idx]
                let share: CGFloat
                if idx == badgeCount - 1 {
                    share = min(ideal, remaining)
                } else {
                    let ratio = ideal / max(badgeIdealSum, 1)
                    share = min(ideal, floor(remaining * (ratio.isFinite ? ratio : 0)))
                }
                let allocated = Self.safeExtent(share)
                widths.append(allocated)
                remaining = max(0, remaining - allocated)
            }
        }
        return widths
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        let widths = computeWidths(maxWidth: proposal.width, subviews: subviews)
        var totalWidth: CGFloat = 0
        var maxHeight: CGFloat = 0
        for (idx, subview) in subviews.enumerated() {
            let size = subview.sizeThatFits(ProposedViewSize(width: widths[idx], height: proposal.height))
            if idx > 0 { totalWidth += spacing }
            totalWidth += min(widths[idx], Self.safeExtent(size.width))
            maxHeight = max(maxHeight, Self.safeExtent(size.height))
        }
        let clampedWidth: CGFloat
        if let maxWidth = proposal.width, maxWidth.isFinite {
            clampedWidth = min(Self.safeExtent(maxWidth), totalWidth)
        } else {
            clampedWidth = totalWidth
        }
        return CGSize(width: Self.safeExtent(clampedWidth), height: Self.safeExtent(maxHeight))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty, bounds.width.isFinite, bounds.height.isFinite else { return }
        let widths = computeWidths(maxWidth: bounds.width, subviews: subviews)
        var x = bounds.minX
        for (idx, subview) in subviews.enumerated() {
            let targetWidth = Self.safeExtent(min(widths[idx], bounds.maxX - x))
            let measured = subview.sizeThatFits(ProposedViewSize(width: targetWidth, height: bounds.height))
            let placedWidth = min(targetWidth, Self.safeExtent(measured.width))
            let placedHeight = Self.safeExtent(measured.height)
            subview.place(
                at: CGPoint(x: x, y: bounds.midY),
                anchor: .leading,
                proposal: ProposedViewSize(width: placedWidth, height: placedHeight)
            )
            x += placedWidth + spacing
        }
    }
}

struct OrbitHostPickerPopover: View {
    @ObservedObject var store: OrbitIosStore
    let showPairingActions: Bool
    let onSelectHost: (String) -> Void
    var onPairNewHost: (() -> Void)? = nil
    var onConnectLocalHost: (() -> Void)? = nil
    var title: String = OrbitL10n.tr("Hosts")

    @Environment(\.orbitPalette) private var palette

    private struct HostRowEntry: Identifiable, Equatable {
        let hostId: String
        let compactLabel: String
        let detail: String
        let connectionState: FfiConnectionState
        let pendingApprovalCount: UInt32
        let isSelected: Bool

        var id: String { hostId }
    }

    private func makeHostEntries() -> [HostRowEntry] {
        let hosts = store.hosts
        let selectedId = store.selectedHostId
        var seen = Set<String>()
        var entries: [HostRowEntry] = []
        entries.reserveCapacity(hosts.count)
        for h in hosts {
            guard seen.insert(h.hostId).inserted else { continue }
            let compactLabel = OrbitFormatters.compactHostLabel(for: h, in: hosts)
            let route = OrbitFormatters.compactTopBarConnectionLabel(for: h)
            let detail = h.lastPingMs.map { "\(route) · \($0)ms" } ?? route
            entries.append(
                HostRowEntry(
                    hostId: h.hostId,
                    compactLabel: compactLabel,
                    detail: detail,
                    connectionState: h.connectionState,
                    pendingApprovalCount: h.pendingApprovalCount,
                    isSelected: h.hostId == selectedId
                )
            )
        }
        return entries
    }

    var body: some View {
        let entries = makeHostEntries()
        return VStack(alignment: .leading, spacing: 6) {
            OrbitPopoverSectionHeader(title: title)
                .padding(.horizontal, 10)

            ViewThatFits(in: .vertical) {
                hostRowsStack(entries: entries)

                ScrollView(.vertical, showsIndicators: true) {
                    hostRowsStack(entries: entries)
                }
                .frame(height: 260)
            }
            .frame(maxHeight: 260)

            if showPairingActions {
                OrbitHairline()
                    .padding(.horizontal, 20)
                    .padding(.vertical, 2)

                VStack(alignment: .leading, spacing: 2) {
                    OrbitPopoverActionRow(
                        title: OrbitL10n.tr("Pair New Host"),
                        systemImage: "qrcode.viewfinder"
                    ) {
                        onPairNewHost?()
                    }

                    if store.localDaemonUri != nil {
                        OrbitPopoverActionRow(
                            title: OrbitL10n.tr("Connect Local Host"),
                            systemImage: "bolt.horizontal.circle"
                        ) {
                            onConnectLocalHost?()
                        }
                    }
                }
                .padding(.horizontal, 10)
            }
        }
        .padding(.vertical, 10)
        .frame(width: 268)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func hostRowsStack(entries: [HostRowEntry]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(entries) { entry in
                OrbitPopoverOptionRow(
                    title: entry.compactLabel,
                    subtitle: entry.detail,
                    isSelected: entry.isSelected,
                    action: {
                        onSelectHost(entry.hostId)
                    },
                    leading: {
                        Circle()
                            .fill(palette.connectionColor(entry.connectionState))
                            .frame(width: 7, height: 7)
                            .frame(width: 16, alignment: .center)
                            .accessibilityHidden(true)
                    },
                    trailingBadge: {
                        if entry.pendingApprovalCount > 0 {
                            Text("\(entry.pendingApprovalCount)")
                                .font(OrbitTypography.meta(.semibold))
                                .foregroundStyle(palette.warning)
                                .monospacedDigit()
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(palette.warning.opacity(0.16), in: Capsule())
                        }
                    }
                )
            }
        }
        .padding(.horizontal, 10)
    }
}

// MARK: - Drawer Header/Footer Chrome Bars

extension FleetDrawerView {
    var topHeaderVeil: some View {
        LinearGradient(
            stops: [
                .init(color: palette.drawer.opacity(0.96), location: 0.0),
                .init(color: palette.drawer.opacity(0.82), location: 0.48),
                .init(color: palette.drawer.opacity(0.36), location: 0.80),
                .init(color: palette.drawer.opacity(0.0), location: 1.0)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    var unpairedTopHeader: some View {
        HStack {
            Text(OrbitL10n.tr("Orbit"))
                .font(OrbitTypography.title)
                .foregroundStyle(palette.fgPrimary)
                .accessibilityAddTraits(.isHeader)
            Spacer()
        }
        .frame(height: OrbitSpacing.topBarHeight)
        .padding(.horizontal, DrawerLayout.chromeHorizontalPadding)
        .padding(.vertical, OrbitSpacing.topBarVerticalPadding)
        .background {
            topHeaderVeil
                .ignoresSafeArea(edges: .top)
        }
    }

    var bottomFooterVeil: some View {
        LinearGradient(
            stops: [
                .init(color: palette.drawer.opacity(0.0), location: 0.0),
                .init(color: palette.drawer.opacity(0.72), location: 0.35),
                .init(color: palette.drawer.opacity(0.94), location: 0.70),
                .init(color: palette.drawer, location: 1.0)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    var drawerFooterBar: some View {
        let health = chrome.state.fleetHealth
        let healthA11yValue: String = {
            if health.total > 1 {
                return OrbitL10n.fmt("%d of %d hosts online", health.online, health.total)
            }
            if health.offline > 0 {
                return OrbitL10n.tr("Offline")
            }
            return OrbitL10n.tr("Connecting")
        }()

        return OrbitGlassContainer(spacing: OrbitSpacing.sm) {
            HStack(spacing: OrbitSpacing.sm) {
                if chrome.state.hostCount == 0 {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        closeDrawerIfCompact()
                        store.presentSheetSafely(.qrPair)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "qrcode.viewfinder")
                                .font(OrbitTypography.iconSmall)
                                .accessibilityHidden(true)
                            Text(OrbitL10n.tr("Pair Host"))
                                .font(OrbitTypography.subhead(.medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(palette.fgPrimary)
                        .padding(.horizontal, OrbitSpacing.md)
                        .frame(maxWidth: .infinity, minHeight: OrbitSpacing.chromeCircleSize, maxHeight: OrbitSpacing.chromeCircleSize)
                        .orbitGlassSurface(
                            in: Capsule(),
                            interactive: true,
                            fallbackFill: softSurfaceFill,
                            fallbackBorder: palette.hairline
                        )
                        .contentShape(.hoverEffect, Capsule())
                        .hoverEffect(.highlight)
                        .frame(minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(OrbitChromePressButtonStyle(usesNativeGlass: true))
                    .accessibilityIdentifier("orbit.drawer.pairHostButton")

                    Button {
                        openDrawerSettings(initialSection: nil)
                    } label: {
                        Image(systemName: "gearshape")
                            .font(.system(size: 15.5, weight: .medium))
                            .foregroundStyle(palette.fgPrimary)
                            .frame(width: OrbitSpacing.chromeCircleSize, height: OrbitSpacing.chromeCircleSize)
                            .orbitGlassSurface(
                                in: Circle(),
                                interactive: true,
                                fallbackFill: softSurfaceFill,
                                fallbackBorder: palette.hairline
                            )
                            .contentShape(.hoverEffect, Circle())
                            .hoverEffect(.highlight)
                            .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(OrbitChromePressButtonStyle(usesNativeGlass: true))
                    .padding(.leading, -2)
                    .padding(.trailing, -2)
                    .accessibilityIdentifier("orbit.drawer.settingsButton")
                    .accessibilityLabel(OrbitL10n.tr("Settings"))
                } else {
                    Button {
                        openDrawerSettings(initialSection: nil)
                    } label: {
                        HStack(spacing: 7) {
                            ZStack(alignment: .topTrailing) {
                                Image(systemName: "gearshape")
                                    .font(.system(size: 14.5, weight: .medium))
                                    .foregroundStyle(palette.fgPrimary)
                                    .accessibilityHidden(true)

                                if chrome.state.hasOutdatedHosts {
                                    Circle()
                                        .fill(palette.warning)
                                        .frame(width: 6, height: 6)
                                        .offset(x: 3, y: -2)
                                        .accessibilityHidden(true)
                                }
                            }

                            Text(OrbitL10n.tr("Settings"))
                                .font(DrawerTypography.navTitle(.medium))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 14)
                        .frame(minHeight: OrbitSpacing.chromeCircleSize, maxHeight: OrbitSpacing.chromeCircleSize)
                        .orbitGlassSurface(
                            in: Capsule(),
                            interactive: true,
                            fallbackFill: softSurfaceFill,
                            fallbackBorder: palette.hairline
                        )
                        .contentShape(.hoverEffect, Capsule())
                        .hoverEffect(.highlight)
                        .frame(minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(OrbitChromePressButtonStyle(usesNativeGlass: true))
                    .layoutPriority(health.total > 1 ? 0 : 1)
                    .accessibilityIdentifier("orbit.drawer.settingsButton")
                    .accessibilityLabel(OrbitL10n.tr("Settings"))
                    .accessibilityValue(chrome.state.hasOutdatedHosts ? OrbitL10n.tr("Update available") : "")

                    Spacer(minLength: OrbitSpacing.xs)

                    if health.shouldShowPill {
                        let isPureConnecting = health.connecting > 0 && health.offline == 0
                        let dotColor: Color = {
                            if health.offline == health.total { return palette.danger }
                            if health.offline > 0 || health.connecting > 0 { return palette.warning }
                            return palette.direct
                        }()
                        let pillLabel: String = {
                            if health.total > 1 { return "\(health.online)/\(health.total)" }
                            if health.offline > 0 { return OrbitL10n.tr("Offline") }
                            return OrbitL10n.tr("Connecting")
                        }()
                        Button {
                            openDrawerSettings(initialSection: "hosts")
                        } label: {
                            HStack(spacing: 6) {
                                if isPureConnecting {
                                    OrbitSpinnerRingView(color: palette.warning, size: 10, lineWidth: 1.3)
                                } else {
                                    Circle()
                                        .fill(dotColor)
                                        .frame(width: 6, height: 6)
                                        .accessibilityHidden(true)
                                }
                                Text(pillLabel)
                                    .font(DrawerTypography.meta(.semibold))
                                    .foregroundStyle(palette.fgSecondary)
                                    .lineLimit(1)
                                    .minimumScaleFactor(health.total > 1 ? 1.0 : 0.85)
                            }
                            .padding(.horizontal, OrbitSpacing.md)
                            .frame(minHeight: OrbitSpacing.chromeCircleSize, maxHeight: OrbitSpacing.chromeCircleSize)
                            .orbitGlassSurface(
                                in: Capsule(),
                                interactive: true,
                                fallbackFill: softSurfaceFill,
                                fallbackBorder: palette.hairline
                            )
                            .contentShape(.hoverEffect, Capsule())
                            .hoverEffect(.highlight)
                            .frame(minHeight: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(OrbitChromePressButtonStyle(usesNativeGlass: true))
                        .fixedSize(horizontal: health.total > 1, vertical: false)
                        .accessibilityIdentifier("orbit.drawer.fleetHealthPill")
                        .accessibilityLabel(OrbitL10n.tr("Manage Hosts"))
                        .accessibilityValue(healthA11yValue)
                    }
                }
            }
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.vertical, OrbitSpacing.sm)
        .background {
            bottomFooterVeil
                .ignoresSafeArea(edges: .bottom)
        }
    }

    func openDrawerSettings(initialSection: String?) {
        OrbitHaptics.trigger(.selection)
        closeDrawerIfCompact()
        store.openSettings(initialSection: initialSection)
    }
}
