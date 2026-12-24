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

// MARK: - Raycast-Style Sidebar Bottom Upgrade Pill (Replaces Top-of-Stage Banner)

enum OrbitMacSidebarUpdatePillModel: Equatable {
    enum AppInstallPhase: Equatable {
        case downloading
        case verifying
        case installing
    }

    case upgradingFleet(completed: Int, total: Int, currentHost: String)
    case installingAppUpdate(version: String?, progress: Double?, detail: String, phase: AppInstallPhase)
    case pausedWithFailures(failedHostId: String?, summary: String)
    case appUpdate(version: String?, isReadyToRelaunch: Bool)
    case daemonBehind(host: FfiHostCard, daemonVersion: String, clientVersion: String, isUpgrading: Bool)

    var id: String {
        switch self {
        case let .upgradingFleet(completed, total, _):
            return "upgrading-fleet:\(completed)/\(total)"
        case let .installingAppUpdate(version, _, _, phase):
            return "installing-app:\(version ?? "latest"):\(phase)"
        case let .pausedWithFailures(_, summary):
            return "paused:\(summary)"
        case let .appUpdate(version, isReady):
            return "app-update:\(version ?? "ready"):\(isReady)"
        case let .daemonBehind(host, daemonVersion, _, isUpgrading):
            return "daemon:\(host.hostId):\(daemonVersion):\(isUpgrading)"
        }
    }

    static func resolve(
        updaterStatus: OrbitMacUpdaterController.Status,
        availableUpdateVersion: String?,
        dismissedAppUpdateVersion: String?,
        dismissedPausedUpdateSummary: String?,
        upgradingHostIds: Set<String>,
        activeHost: FfiHostCard?,
        allHosts: [FfiHostCard],
        clientVersion: String,
        dismissedVersionMismatchByHost: [String: String]
    ) -> OrbitMacSidebarUpdatePillModel? {
        // 1. Active fleet or desktop self-update progress (highest priority, non-dismissible).
        switch updaterStatus {
        case let .upgradingRemoteFleet(currentHost, completed, total):
            return .upgradingFleet(completed: completed, total: total, currentHost: currentHost)
        case let .downloadingAppUpdate(version, progress, detail):
            return .installingAppUpdate(version: version, progress: progress, detail: detail, phase: .downloading)
        case let .verifyingAppUpdate(version, detail):
            return .installingAppUpdate(version: version, progress: nil, detail: detail, phase: .verifying)
        case let .installingAppUpdate(version, detail):
            return .installingAppUpdate(version: version, progress: nil, detail: detail, phase: .installing)
        default:
            break
        }

        // 2. Fleet upgrade paused with remote host failures (must outrank `.appUpdate` so failures
        //    always surface "Update paused / Review" instead of getting shadowed by the available version).
        if case let .pausedWithFailures(failedHostIds, summary) = updaterStatus,
           dismissedPausedUpdateSummary != summary {
            return .pausedWithFailures(failedHostId: failedHostIds.first, summary: summary)
        }

        // 3. App update strictly newer than this build (available or ready to relaunch).
        let cleanAvailable = availableUpdateVersion?.trimmingCharacters(in: .whitespacesAndNewlines)
        if OrbitMacUpdaterController.isNewerAvailableVersion(cleanAvailable, than: clientVersion),
           let version = cleanAvailable {
            let isReady = updaterStatus == .readyToRelaunch
            if dismissedAppUpdateVersion != version {
                return .appUpdate(version: version, isReadyToRelaunch: isReady)
            }
        }

        // 4. Active host (or first online host) daemon strictly behind protocol + semver.
        var candidates: [FfiHostCard] = []
        if let activeHost {
            candidates.append(activeHost)
        }
        for host in allHosts where host.hostId != activeHost?.hostId {
            candidates.append(host)
        }
        for host in candidates {
            let isOnline = host.connectionState == .onlineDirect || host.connectionState == .onlineRelay
            let shouldShow = OrbitMacConnectionStatusBanner.shouldShowVersionMismatch(
                daemonVersion: host.daemonVersion,
                clientVersion: clientVersion,
                daemonProtocolVersion: host.daemonProtocolVersion,
                clientProtocolVersion: host.clientProtocolVersion,
                isOnline: isOnline,
                dismissedKey: dismissedVersionMismatchByHost[host.hostId]
            )
            if shouldShow {
                return .daemonBehind(
                    host: host,
                    daemonVersion: host.daemonVersion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
                    clientVersion: clientVersion,
                    isUpgrading: upgradingHostIds.contains(host.hostId)
                )
            }
        }
        return nil
    }
}

struct OrbitMacSidebarUpdatePill: View {
    @Bindable var store: OrbitMacAppStore
    let model: OrbitMacSidebarUpdatePillModel
    let palette: OrbitPalette
    let onOpenHostsSettings: (String?) -> Void

    @State private var isActionHovered: Bool = false
    @State private var isDismissHovered: Bool = false

    private var iconName: String {
        switch model {
        case .upgradingFleet, .installingAppUpdate:
            return "arrow.down.circle.fill"
        case let .appUpdate(_, isReady):
            return isReady ? "checkmark.circle.fill" : "arrow.down.circle.fill"
        case .pausedWithFailures:
            return "exclamationmark.triangle.fill"
        case .daemonBehind:
            return "arrow.up.circle.fill"
        }
    }

    private var iconTint: Color {
        switch model {
        case .upgradingFleet, .installingAppUpdate, .appUpdate:
            return palette.direct
        case .pausedWithFailures, .daemonBehind:
            return palette.warning
        }
    }

    private var isBusy: Bool {
        switch model {
        case .upgradingFleet, .installingAppUpdate:
            return true
        case let .daemonBehind(_, _, _, isUpgrading):
            return isUpgrading
        case .appUpdate, .pausedWithFailures:
            return false
        }
    }

    private var titleText: String {
        switch model {
        case let .upgradingFleet(completed, total, _):
            return OrbitL10n.fmt("Updating %d/%d…", completed, total)
        case let .installingAppUpdate(_, progress, _, phase):
            switch phase {
            case .downloading:
                if let progress {
                    let pct = min(max(Int((progress * 100.0).rounded()), 0), 100)
                    return OrbitL10n.fmt("Downloading %d%%…", pct)
                }
                return OrbitL10n.tr("Downloading…")
            case .verifying:
                return OrbitL10n.tr("Verifying…")
            case .installing:
                return OrbitL10n.tr("Installing…")
            }
        case let .appUpdate(version, isReady):
            if let version, !version.isEmpty {
                return OrbitL10n.fmt("Update %@", version)
            }
            return isReady ? OrbitL10n.tr("Update Ready") : OrbitL10n.tr("Update")
        case .pausedWithFailures:
            return OrbitL10n.tr("Update paused")
        case let .daemonBehind(_, daemonVersion, _, isUpgrading):
            if isUpgrading {
                return OrbitL10n.tr("Upgrading…")
            }
            if !daemonVersion.isEmpty {
                return OrbitL10n.fmt("Daemon %@", daemonVersion)
            }
            return OrbitL10n.tr("Update")
        }
    }

    private var actionTitle: String? {
        switch model {
        case .upgradingFleet, .installingAppUpdate:
            return nil
        case .appUpdate:
            return OrbitL10n.tr("Update")
        case .pausedWithFailures:
            return OrbitL10n.tr("Review")
        case let .daemonBehind(_, _, _, isUpgrading):
            return isUpgrading ? nil : OrbitL10n.tr("Upgrade")
        }
    }

    private var tooltipText: String {
        switch model {
        case let .upgradingFleet(completed, total, currentHost):
            return "\(OrbitL10n.fmt("Updating %d/%d…", completed, total)) \(currentHost)"
        case let .installingAppUpdate(_, _, detail, _):
            return detail.isEmpty ? OrbitL10n.tr("Installing…") : detail
        case let .appUpdate(version, _):
            if let version, !version.isEmpty {
                return "\(OrbitL10n.fmt("Update %@", version)) · \(OrbitL10n.tr("Upgrade remote fleet hosts and install Orbit update"))"
            }
            return OrbitL10n.tr("Upgrade remote fleet hosts and install Orbit update")
        case let .pausedWithFailures(_, summary):
            return summary
        case let .daemonBehind(host, daemonVersion, clientVersion, _):
            let header = OrbitL10n.fmt("%@ daemon is behind this Orbit build", host.displayName)
            if !daemonVersion.isEmpty && !clientVersion.isEmpty {
                return "\(header) (\(OrbitL10n.fmt("Daemon v%@ · App v%@", daemonVersion, clientVersion)))"
            }
            return header
        }
    }

    private var canDismiss: Bool {
        !isBusy
    }

    var body: some View {
        HStack(spacing: 6) {
            if isBusy {
                OrbitMacSidebarSpinner(size: 13)
                    .frame(width: 15, height: 15)
            } else {
                Image(systemName: iconName)
                    .font(.system(size: 14, weight: .semibold))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(iconTint)
                    .frame(width: 15, height: 15)
            }

            Text(titleText)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(iconTint == palette.direct ? palette.direct : palette.fgPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(0)

            Spacer(minLength: 2)

            if let actionTitle {
                Button(action: performAction) {
                    Text(actionTitle)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                        .frame(height: 21)
                        .background(
                            Capsule().fill(isActionHovered ? palette.activeRowFill : palette.subtleFill)
                        )
                }
                .buttonStyle(OrbitMacTactilePlainButtonStyle())
                .fixedSize()
                .onHover { isActionHovered = $0 }
            }

            if canDismiss {
                Button(action: performDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(isDismissHovered ? palette.fgPrimary : palette.fgMuted)
                        .frame(width: 18, height: 18)
                        .background(
                            Circle().fill(isDismissHovered ? palette.subtleFill : Color.clear)
                        )
                }
                .buttonStyle(OrbitMacTactilePlainButtonStyle())
                .onHover { isDismissHovered = $0 }
                .accessibilityLabel(OrbitL10n.tr("Dismiss"))
            }
        }
        .padding(.leading, 9)
        .padding(.trailing, canDismiss ? 6 : 10)
        .frame(maxWidth: .infinity)
        .frame(height: 32)
        .orbitLiquidGlassCapsule(interactive: false)
        .help(tooltipText)
    }

    private func performAction() {
        switch model {
        case .upgradingFleet, .installingAppUpdate:
            return
        case .appUpdate:
            Task { @MainActor in
                await store.runUnifiedFleetAndAppUpgrade()
            }
        case let .pausedWithFailures(failedHostId, _):
            onOpenHostsSettings(failedHostId)
        case let .daemonBehind(host, _, clientVersion, isUpgrading):
            guard !isUpgrading else { return }
            let targetVer = clientVersion.isEmpty ? nil : clientVersion
            Task { @MainActor in
                if host.isLocal {
                    await store.restartLocalDaemon(expectingUpgradeTo: targetVer)
                } else if let core = store.session?.core {
                    let errors = await store.updater.runRemoteFirstFleetUpgradePreflight(
                        core: core,
                        desktop: store.desktopBridge,
                        hosts: [host],
                        targetVersion: targetVer
                    )
                    await store.fleet.refreshOverview(core: core)
                    await store.fleet.refreshHostDetail(hostId: host.hostId, core: core)
                    if errors.isEmpty {
                        store.showToast(
                            OrbitL10n.fmt("Upgraded %@ daemon", host.displayName),
                            style: .success
                        )
                    } else {
                        store.showToast(errors.joined(separator: " · "), style: .error)
                    }
                } else {
                    onOpenHostsSettings(host.hostId)
                }
            }
        }
    }

    private func performDismiss() {
        switch model {
        case .upgradingFleet, .installingAppUpdate:
            return
        case let .appUpdate(version, _):
            store.ui.dismissedAppUpdateVersion = version?.isEmpty == false ? version : "ready"
        case let .pausedWithFailures(_, summary):
            store.ui.dismissedPausedUpdateSummary = summary
        case let .daemonBehind(host, daemonVersion, _, _):
            let key = daemonVersion.isEmpty ? "proto-\(host.daemonProtocolVersion ?? 0)" : daemonVersion
            store.ui.dismissedVersionMismatchByHost[host.hostId] = key
        }
    }
}

struct OrbitMacSidebarFooterView: View {
    @Bindable var store: OrbitMacAppStore
    let palette: OrbitPalette
    let sizing: OrbitMacNativeSidebarSizing
    let onOpenSettings: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var clientBundleVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    var body: some View {
        let isUpdaterBusy: Bool = {
            switch store.updater.status {
            case .checking, .upgradingRemoteFleet, .downloadingAppUpdate, .verifyingAppUpdate, .installingAppUpdate:
                return true
            default:
                return false
            }
        }()
        let hasUpdateReady = store.updater.status == .readyToRelaunch
            && OrbitMacUpdaterController.isNewerAvailableVersion(
                store.updater.availableUpdateVersion,
                than: clientBundleVersion
            )
        let pillHeight: CGFloat = max(32, sizing.rowHeight + 2)
        let updatePillModel = OrbitMacSidebarUpdatePillModel.resolve(
            updaterStatus: store.updater.status,
            availableUpdateVersion: store.updater.availableUpdateVersion,
            dismissedAppUpdateVersion: store.ui.dismissedAppUpdateVersion,
            dismissedPausedUpdateSummary: store.ui.dismissedPausedUpdateSummary,
            upgradingHostIds: store.updater.upgradingHostIds,
            activeHost: store.fleet.activeHost,
            allHosts: store.fleet.hosts,
            clientVersion: clientBundleVersion,
            dismissedVersionMismatchByHost: store.ui.dismissedVersionMismatchByHost
        )

        OrbitLiquidGlassGroup(spacing: 8) {
            VStack(spacing: 8) {
                if let updatePillModel {
                    OrbitMacSidebarUpdatePill(
                        store: store,
                        model: updatePillModel,
                        palette: palette,
                        onOpenHostsSettings: { hostId in
                            if let hostId {
                                store.ui.settingsHostId = hostId
                            }
                            store.requestedSettingsSection = .hosts
                            onOpenSettings()
                        }
                    )
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }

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

                            if isUpdaterBusy && updatePillModel == nil {
                                OrbitMacSidebarSpinner(size: 11)
                            } else if hasUpdateReady && updatePillModel == nil {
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
                    .orbitKbdTooltip(
                        OrbitL10n.tr("Settings"),
                        shortcut: store.shortcuts.effectiveChord(for: .openSettings).macDisplayString
                    )
                    .accessibilityLabel(OrbitL10n.tr("Settings"))

                    Spacer(minLength: 6)

                    OrbitMacSidebarQuotaPill(
                        store: store,
                        pillHeight: pillHeight,
                        onOpenQuotasSettings: {
                            store.requestedSettingsSection = .quotas
                            onOpenSettings()
                        }
                    )
                }
            }
        }
        .animation(OrbitMotion.resolve(OrbitMotion.overlay, reduceMotion: reduceMotion), value: updatePillModel?.id)
        .padding(.horizontal, sizing.horizontalOuterPadding + 2)
        .padding(.top, 6)
        .padding(.bottom, 10)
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
