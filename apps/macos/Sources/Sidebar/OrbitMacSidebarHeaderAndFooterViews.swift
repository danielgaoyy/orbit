import AppKit
import SwiftUI

// MARK: - Isolated Sidebar Child Sections (Top Nav, Projects Header, Footer & Nav Row)

struct OrbitMacSidebarTopNavSection: View {
    @Bindable var store: OrbitMacAppStore
    let sizing: OrbitMacNativeSidebarSizing
    let palette: OrbitPalette
    let onNewSession: () -> Void

    var body: some View {
        VStack(spacing: sizing.rowSpacing) {
            OrbitMacSidebarNavRow(
                title: OrbitL10n.tr("New Conversation"),
                systemImage: OrbitMacSidebarNavIcon.newConversation,
                shortcutHint: store.shortcuts.effectiveChord(for: .newConversation).macDisplayString,
                isSelected: store.workspacePanel == .conversation && store.isDraftNewSession,
                sizing: sizing,
                action: onNewSession
            )

            OrbitMacSidebarNavRow(
                title: OrbitL10n.tr("Automations"),
                systemImage: OrbitMacSidebarNavIcon.automations,
                shortcutHint: nil,
                isSelected: store.workspacePanel == .automations,
                sizing: sizing,
                action: { store.openAutomations() }
            )

            OrbitMacSidebarNavRow(
                title: OrbitL10n.tr("Personal Agent"),
                systemImage: OrbitMacSidebarNavIcon.personalAgent,
                shortcutHint: store.shortcuts.effectiveChord(for: .openGlobalOverview).macDisplayString,
                badgeCount: store.personalAgentNeedsYouCount,
                badgeTint: palette.warning,
                isSelected: store.workspacePanel == .personalAgentOverview || store.isActiveSessionPersonalRouter,
                sizing: sizing,
                action: { store.openPersonalAgent() }
            )
        }
        .padding(.horizontal, sizing.horizontalOuterPadding)
        .padding(.top, 4)
        .padding(.bottom, 8)
    }
}

struct OrbitMacSidebarProjectsHeaderView: View {
    @Bindable var store: OrbitMacAppStore
    let projectIds: [String]
    let projectCount: Int
    let hasFilterActive: Bool
    let anyProjectExpanded: Bool
    let sizing: OrbitMacNativeSidebarSizing
    let palette: OrbitPalette
    let onOpenSettings: () -> Void

    var body: some View {
        let archivedCount = store.cachedTotalArchivedCount
        HStack(spacing: 3) {
            Text(OrbitL10n.tr("Projects"))
                .font(.system(size: sizing.metaFontSize, weight: .semibold))
                .foregroundStyle(palette.fgMuted)
                .lineLimit(1)

            Spacer(minLength: 4)

            Menu {
                Section(OrbitL10n.tr("Sort by")) {
                    Toggle(
                        OrbitL10n.tr("sidebar.sortRecent", defaultValue: "Recent"),
                        isOn: Binding(
                            get: { store.fleet.sort == .recent },
                            set: { if $0 { store.setSidebarSort(.recent) } }
                        )
                    )
                    Toggle(
                        OrbitL10n.tr("Name"),
                        isOn: Binding(
                            get: { store.fleet.sort == .alphabetical },
                            set: { if $0 { store.setSidebarSort(.alphabetical) } }
                        )
                    )
                    Toggle(
                        OrbitL10n.tr("Custom"),
                        isOn: Binding(
                            get: { store.fleet.sort == .manual },
                            set: { if $0 { store.setSidebarSort(.manual) } }
                        )
                    )
                }

                Section(OrbitL10n.tr("Show")) {
                    Toggle(
                        OrbitL10n.tr("All"),
                        isOn: Binding(
                            get: { store.fleet.filter == .all },
                            set: { if $0 { store.setSidebarFilter(.all) } }
                        )
                    )
                    Toggle(
                        OrbitL10n.tr("Active & unread"),
                        isOn: Binding(
                            get: { store.fleet.filter == .activeUnread },
                            set: { if $0 { store.setSidebarFilter(.activeUnread) } }
                        )
                    )
                }

                Section {
                    if projectCount > 1 {
                        Button(anyProjectExpanded ? OrbitL10n.tr("Collapse All") : OrbitL10n.tr("Expand All")) {
                            store.setAllProjectsCollapsed(projectIds, collapsed: anyProjectExpanded)
                        }
                    }

                    Button(
                        archivedCount > 0
                            ? OrbitL10n.fmt("Archived Conversations (%d)", archivedCount)
                            : OrbitL10n.tr("Archived Conversations")
                    ) {
                        store.ui.isArchivedSheetPresented = true
                    }
                }
            } label: {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "line.3.horizontal.decrease")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(hasFilterActive ? palette.fgPrimary : palette.fgMuted)
                        .frame(width: 22, height: 22)
                    if hasFilterActive {
                        Circle()
                            .fill(palette.accentSky)
                            .frame(width: 5, height: 5)
                            .offset(x: -1, y: 2)
                    }
                }
                .orbitNativeSidebarMenuIconSurface(isActive: hasFilterActive, cornerRadius: 6)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(OrbitL10n.tr("Sort and filter projects"))

            addProjectControl
        }
        .padding(.horizontal, sizing.horizontalInnerPadding)
        .frame(height: sizing.actionHeaderHeight)
    }

    @ViewBuilder
    private var addProjectControl: some View {
        let hosts = store.fleet.hosts
        if hosts.isEmpty {
            Button(action: onOpenSettings) {
                Image(systemName: "folder.badge.plus")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(OrbitMacSidebarIconButtonStyle(cornerRadius: 6))
            .help(OrbitL10n.tr("Add Project"))
        } else if hosts.count == 1, let onlyHost = hosts.first {
            Button {
                triggerAddProject(for: onlyHost)
            } label: {
                Image(systemName: "folder.badge.plus")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(OrbitMacSidebarIconButtonStyle(cornerRadius: 6))
            .help(OrbitL10n.tr("Add Project"))
        } else {
            Menu {
                Section(OrbitL10n.tr("Add Project")) {
                    ForEach(hosts, id: \.hostId) { host in
                        Button {
                            triggerAddProject(for: host)
                        } label: {
                            let isOnline = host.connectionState == .onlineDirect || host.connectionState == .onlineRelay
                            let tag = host.isLocal
                                ? OrbitL10n.tr("Local")
                                : (host.sshAlias?.isEmpty == false ? "SSH" : (isOnline ? OrbitL10n.tr("Online") : OrbitL10n.tr("Offline")))
                            Label("\(host.displayName) · \(tag)", systemImage: host.isLocal ? "laptopcomputer" : "server.rack")
                        }
                    }
                }
            } label: {
                Image(systemName: "folder.badge.plus")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 22, height: 22)
                    .orbitNativeSidebarMenuIconSurface(isActive: false, cornerRadius: 6)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(OrbitL10n.tr("Add Project"))
        }
    }

    private func triggerAddProject(for host: FfiHostCard) {
        OrbitProjectFolderPicker.presentForHost(
            store: store,
            hostId: host.hostId,
            candidateCwd: store.activeCwdScalar
        )
    }
}

struct OrbitMacSidebarFooterView: View {
    @Bindable var store: OrbitMacAppStore
    let palette: OrbitPalette
    let sizing: OrbitMacNativeSidebarSizing
    let onOpenSettings: () -> Void

    var body: some View {
        let hosts = store.fleet.hosts
        let phases: [OrbitHostConnectionPhase] = hosts.map { host in
            switch host.connectionState {
            case .onlineDirect: return .onlineDirect
            case .onlineRelay: return .onlineRelay
            case .connectingDirect: return .connectingDirect
            case .connectingRelay: return .connectingRelay
            case .disconnected: return .disconnected
            }
        }
        let health = OrbitFleetHealthLogic.summarize(phases: phases)
        let isUpdaterBusy: Bool = {
            switch store.updater.status {
            case .checking, .upgradingRemoteFleet: return true
            default: return false
            }
        }()
        let hasUpdateReady = store.updater.status == .readyToRelaunch
        let pillHeight: CGFloat = max(32, sizing.rowHeight + 2)

        OrbitLiquidGlassGroup(spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    store.requestedSettingsSection = nil
                    onOpenSettings()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "gearshape")
                            .font(.system(size: max(12, sizing.iconFontSize), weight: .medium))
                            .foregroundStyle(Color(nsColor: .secondaryLabelColor))

                        Text(OrbitL10n.tr("Settings"))
                            .font(.system(size: sizing.titleFontSize, weight: .medium))
                            .foregroundStyle(Color(nsColor: .labelColor))
                            .lineLimit(1)

                        if isUpdaterBusy {
                            OrbitMacSidebarSpinner(size: 11)
                        } else if hasUpdateReady {
                            Circle()
                                .fill(palette.direct)
                                .frame(width: 6, height: 6)
                        }
                    }
                    .padding(.horizontal, 12)
                    .frame(height: pillHeight)
                    .orbitLiquidGlassCapsule(interactive: true)
                }
                .buttonStyle(OrbitMacTactilePlainButtonStyle())
                .fixedSize()
                .orbitPointingHandCursor()
                .orbitKbdTooltip(
                    OrbitL10n.tr("Settings"),
                    shortcut: store.shortcuts.effectiveChord(for: .openSettings).macDisplayString
                )
                .accessibilityLabel(OrbitL10n.tr("Settings"))

                Spacer(minLength: 6)

                Button {
                    store.requestedSettingsSection = .hosts
                    onOpenSettings()
                } label: {
                    HStack(spacing: 6) {
                        if hosts.isEmpty && store.bootState != .ready {
                            OrbitMacSidebarSpinner(size: 11)
                        } else if health.connecting > 0 {
                            OrbitMacSidebarSpinner(size: 11)
                        } else {
                            Circle()
                                .fill(
                                    hosts.isEmpty
                                        ? Color(nsColor: .tertiaryLabelColor)
                                        : health.online == health.total
                                            ? palette.direct
                                            : health.online > 0
                                                ? palette.warning
                                                : Color(nsColor: .tertiaryLabelColor)
                                )
                                .frame(width: 6, height: 6)
                        }

                        Image(systemName: "desktopcomputer")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Color(nsColor: .secondaryLabelColor))

                        Text(footerHostsPillText(hostsEmpty: hosts.isEmpty, health: health))
                            .font(.system(size: sizing.secondaryFontSize, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(Color(nsColor: .labelColor))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 12)
                    .frame(height: pillHeight)
                    .orbitLiquidGlassCapsule(interactive: true)
                }
                .buttonStyle(OrbitMacTactilePlainButtonStyle())
                .fixedSize()
                .orbitPointingHandCursor()
                .help(footerHostsTooltip(hostsEmpty: hosts.isEmpty, health: health))
                .accessibilityLabel(OrbitL10n.tr("Manage Hosts"))
            }
        }
        .padding(.horizontal, sizing.horizontalOuterPadding + 2)
        .padding(.top, 6)
        .padding(.bottom, 10)
    }

    private func footerHostsPillText(hostsEmpty: Bool, health: OrbitFleetHealthSummary) -> String {
        if hostsEmpty {
            return store.bootState == .ready ? OrbitL10n.tr("Offline") : OrbitL10n.tr("Connecting")
        }
        if health.total > 1 {
            return "\(health.online)/\(health.total)"
        }
        if health.connecting > 0 {
            return OrbitL10n.tr("Connecting")
        }
        if health.offline > 0 {
            return OrbitL10n.tr("Offline")
        }
        return "\(health.online)/\(health.total)"
    }

    private func footerHostsTooltip(hostsEmpty: Bool, health: OrbitFleetHealthSummary) -> String {
        if hostsEmpty {
            return store.bootState == .ready ? OrbitL10n.tr("No host connected") : OrbitL10n.tr("Connecting…")
        }
        return OrbitL10n.fmt("%d of %d hosts online", health.online, health.total)
    }
}

struct OrbitMacSidebarNavRow: View {
    let title: String
    let systemImage: String
    let shortcutHint: String?
    var badgeCount: Int = 0
    var badgeTint: Color? = nil
    let isSelected: Bool
    var showTrailingSpinner: Bool = false
    var showUpdateDot: Bool = false
    let sizing: OrbitMacNativeSidebarSizing
    let action: () -> Void

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: systemImage)
                    .font(.system(size: sizing.iconFontSize, weight: .medium))
                    .symbolRenderingMode(.monochrome)
                    .foregroundStyle(
                        isSelected || isHovered
                            ? palette.fgPrimary
                            : palette.fgMuted.opacity(palette.isDark ? 0.84 : 0.90)
                    )
                    .frame(width: 16, height: 16)

                Text(title)
                    .font(.system(size: sizing.titleFontSize, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(
                        isSelected || isHovered
                            ? palette.fgPrimary
                            : palette.fgSecondary.opacity(palette.isDark ? 0.86 : 0.90)
                    )
                    .lineLimit(1)

                Spacer(minLength: 4)

                if showTrailingSpinner {
                    OrbitMacSidebarSpinner(size: 11)
                } else if showUpdateDot {
                    Circle()
                        .fill(palette.accentSky)
                        .frame(width: 6, height: 6)
                } else if badgeCount > 0 {
                    Text("\(badgeCount)")
                        .font(.system(size: sizing.metaFontSize, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(badgeTint ?? palette.fgMuted)
                } else if let shortcutHint, isHovered {
                    OrbitMacKbdBadge(shortcutHint, compact: true)
                        .transition(.opacity)
                }
            }
            .padding(.horizontal, sizing.horizontalInnerPadding)
            .frame(height: sizing.rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(
            OrbitMacSidebarRowButtonStyle(
                isSelected: isSelected,
                externalHovered: isHovered,
                cornerRadius: sizing.rowCornerRadius
            )
        )
        .onHover { hovering in
            if reduceMotion {
                isHovered = hovering
            } else {
                withAnimation(OrbitMotion.fast) {
                    isHovered = hovering
                }
            }
        }
        .help(shortcutHint.map { "\(title) (\($0))" } ?? title)
        .accessibilityLabel(title)
        .accessibilityValue(badgeCount > 0 ? OrbitL10n.fmt("%d pending", badgeCount) : "")
    }
}
