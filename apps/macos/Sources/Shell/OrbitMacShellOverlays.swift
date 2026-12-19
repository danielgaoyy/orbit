import AppKit
import Foundation
import Observation
import SwiftUI
import WebKit

// MARK: - 1. Reusable Context Banner & Strict 2-Line Agent List Item

public struct OrbitMacContextBanner: View {
    public let icon: String
    public let tint: Color
    public let title: String
    public let subtitle: String?
    public let actionTitle: String?
    public let onAction: (() -> Void)?
    public let onDismiss: (() -> Void)?

    @Environment(\.orbitPalette) private var palette

    public init(
        icon: String,
        tint: Color,
        title: String,
        subtitle: String? = nil,
        actionTitle: String? = nil,
        onAction: (() -> Void)? = nil,
        onDismiss: (() -> Void)? = nil
    ) {
        self.icon = icon
        self.tint = tint
        self.title = title
        self.subtitle = subtitle
        self.actionTitle = actionTitle
        self.onAction = onAction
        self.onDismiss = onDismiss
    }

    public var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 16, height: 16)

            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if let subtitle, !subtitle.isEmpty {
                    Text("·")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgFaint)
                    Text(subtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }

            Spacer(minLength: 8)

            if let actionTitle, let onAction {
                Button(action: onAction) {
                    Text(actionTitle)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3)
                        .background(tint.opacity(palette.isDark ? 0.24 : 0.14), in: Capsule())
                        .overlay(Capsule().strokeBorder(tint.opacity(0.35), lineWidth: 0.5))
                }
                .buttonStyle(.plain)
            }

            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 18, height: 18)
                        .background(palette.subtleFill, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(OrbitL10n.tr("Dismiss"))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(tint.opacity(palette.isDark ? 0.13 : 0.08))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(tint.opacity(palette.isDark ? 0.26 : 0.18))
                .frame(height: 0.5)
        }
    }
}

public struct OrbitMacAgentListItem: View, Equatable {
    public let agent: FfiAgentCard
    public let hostName: String?
    public let isSelected: Bool
    public let onSelect: () -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var isHovered: Bool = false

    public init(
        agent: FfiAgentCard,
        hostName: String? = nil,
        isSelected: Bool,
        onSelect: @escaping () -> Void
    ) {
        self.agent = agent
        self.hostName = hostName
        self.isSelected = isSelected
        self.onSelect = onSelect
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.agent == rhs.agent
            && lhs.hostName == rhs.hostName
            && lhs.isSelected == rhs.isSelected
    }

    public var body: some View {
        let title = OrbitWorkspaceNavigationLogic.resolveEffectiveSessionTitle(
            title: agent.title,
            handle: agent.handle,
            fallback: agent.agentId
        )
        let signal = OrbitWorkspaceNavigationLogic.resolveSessionSignal(
            isAwaitingPermission: agent.isAwaitingPermission,
            statusLabel: agent.statusLabel,
            attentionLabel: agent.attentionLabel,
            isForegroundRunning: agent.isForegroundRunning,
            isAsyncWorkRunning: agent.isRunning || agent.hasBackgroundTasks || agent.hasRunningSubagents,
            isTimerWaiting: agent.hasArmedTimers,
            isUnread: agent.isUnread,
            isWorktree: agent.worktreeBranch?.isEmpty == false
        )

        Button(action: onSelect) {
            HStack(spacing: 9) {
                signalGlyph(signal)
                    .frame(width: 12, height: 12)

                VStack(alignment: .leading, spacing: 2) {
                    // Line 1: 13pt title + optional branch pill
                    HStack(spacing: 6) {
                        Text(title)
                            .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Spacer(minLength: 4)

                        if let rel = OrbitMacPaletteHelpers.relativeTimestamp(from: agent.updatedAtRfc3339) {
                            Text(rel)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(palette.fgFaint)
                        }
                    }

                    // Line 2: 11pt [ProviderIcon] Model · Effort · Status / Host / Branch
                    HStack(spacing: 5) {
                        OrbitProviderIcon(provider: agent.provider, size: 12)

                        Text(secondaryMetadata(signal: signal))
                            .font(.system(size: 11))
                            .foregroundStyle(secondaryColor(signal: signal))
                            .lineLimit(1)
                            .truncationMode(.tail)

                        if let branch = agent.worktreeBranch, !branch.isEmpty {
                            HStack(spacing: 2) {
                                Image(systemName: "arrow.triangle.branch")
                                    .font(.system(size: 9))
                                Text(branch)
                                    .font(.system(size: 10, design: .monospaced))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(palette.fgFaint)
                        }
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? palette.activeRowFill : (isHovered ? palette.subtleFill : Color.clear))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
    }

    @ViewBuilder
    private func signalGlyph(_ signal: OrbitWorkspaceNavigationLogic.SessionSignalKind) -> some View {
        switch signal {
        case .awaitingPermission:
            Circle().fill(palette.warning).frame(width: 7, height: 7)
        case .error:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10))
                .foregroundStyle(palette.danger)
        case .running:
            Circle().fill(palette.direct).frame(width: 7, height: 7)
        case .manualUnread, .unread:
            Circle().fill(palette.accentSky).frame(width: 6, height: 6)
        case .timer:
            Image(systemName: "clock")
                .font(.system(size: 10))
                .foregroundStyle(palette.fgMuted)
        case .worktree:
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 10))
                .foregroundStyle(palette.fgMuted)
        case .idle:
            Circle().fill(palette.fgFaint.opacity(0.45)).frame(width: 5, height: 5)
        }
    }

    private func secondaryMetadata(signal: OrbitWorkspaceNavigationLogic.SessionSignalKind) -> String {
        var parts: [String] = []
        if let model = agent.model, !model.isEmpty {
            parts.append(model)
        } else if !agent.providerLabel.isEmpty {
            parts.append(agent.providerLabel)
        }
        if let effort = agent.effort, effort != .off {
            parts.append(effortLabel(effort))
        }
        if signal == .awaitingPermission {
            parts.append(agent.attentionLabel ?? OrbitL10n.tr("Needs approval"))
        } else if !agent.statusLabel.isEmpty {
            parts.append(agent.statusLabel)
        }
        if let hostName, !hostName.isEmpty {
            parts.append(hostName)
        }
        return parts.joined(separator: " · ")
    }

    private func secondaryColor(signal: OrbitWorkspaceNavigationLogic.SessionSignalKind) -> Color {
        switch signal {
        case .awaitingPermission: return palette.warning
        case .error: return palette.danger
        case .running: return palette.direct
        default: return palette.fgMuted
        }
    }

    private func effortLabel(_ effort: FfiReasoningEffort) -> String {
        switch effort {
        case .off: return ""
        case .low: return "Low"
        case .medium: return "Med"
        case .high: return "High"
        case .xhigh: return "XHigh"
        case .max: return "Max"
        case .ultra: return "Ultra"
        }
    }
}

// MARK: - 2. Ephemeral Liquid Glass Zoom HUD (Auto-fading after 1.1s + Boundary Feedback)

public struct OrbitMacZoomHUD: View {
    @Bindable var preferences: OrbitMacWindowPreferences
    private let onVisibilityChanged: ((Bool) -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isVisible: Bool = false
    @State private var isHovered: Bool = false
    @State private var boundaryOffsetX: CGFloat = 0
    @State private var hideTask: Task<Void, Never>?

    public init(
        preferences: OrbitMacWindowPreferences,
        onVisibilityChanged: ((Bool) -> Void)? = nil
    ) {
        self.preferences = preferences
        self.onVisibilityChanged = onVisibilityChanged
    }

    private var zoomText: String {
        let pct = Int((preferences.uiScale * 100).rounded())
        if preferences.zoomHudBoundaryHit < 0 {
            let minPct = Int((OrbitPlatformDensity.minUIScale * 100).rounded())
            return OrbitL10n.fmt("Min %d%%", minPct)
        }
        if preferences.zoomHudBoundaryHit > 0 {
            let maxPct = Int((OrbitPlatformDensity.maxUIScale * 100).rounded())
            return OrbitL10n.fmt("Max %d%%", maxPct)
        }
        return "\(pct)%"
    }

    public var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)

        Group {
            if isVisible {
                HStack(spacing: 6) {
                    Button {
                        preferences.adjustZoom(by: -0.1)
                    } label: {
                        Image(systemName: "minus")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(preferences.canZoomOut ? palette.fgPrimary : palette.fgFaint)
                            .frame(width: 22, height: 22)
                            .background(palette.subtleFill, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!preferences.canZoomOut)

                    Text(zoomText)
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundStyle(
                            preferences.zoomHudBoundaryHit != 0 ? palette.warning : palette.fgPrimary
                        )
                        .monospacedDigit()
                        .frame(minWidth: 46)

                    Button {
                        preferences.adjustZoom(by: 0.1)
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(preferences.canZoomIn ? palette.fgPrimary : palette.fgFaint)
                            .frame(width: 22, height: 22)
                            .background(palette.subtleFill, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!preferences.canZoomIn)

                    if !preferences.isDefaultZoom {
                        OrbitMacHairline(axis: .vertical)
                            .frame(height: 14)
                        Button {
                            preferences.resetZoom()
                        } label: {
                            Text(OrbitL10n.tr("Reset"))
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(palette.fgSecondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(palette.subtleFill, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .orbitLiquidGlassSurface(cornerRadius: 16, interactive: true)
                .offset(x: boundaryOffsetX)
                .transition(.opacity.combined(with: .scale(scale: 0.94)))
                .onHover { hovering in
                    isHovered = hovering
                    if hovering {
                        hideTask?.cancel()
                    } else {
                        scheduleAutoFade()
                    }
                }
            }
        }
        .allowsHitTesting(isVisible)
        .environment(\.orbitPalette, palette)
        .onChange(of: preferences.zoomHudNonce) { _, nextNonce in
            guard nextNonce > 0 else { return }
            onVisibilityChanged?(true)
            withAnimation(OrbitMotion.resolve(OrbitMotion.overlay, reduceMotion: reduceMotion)) {
                isVisible = true
            }
            if preferences.zoomHudBoundaryHit != 0 && !reduceMotion {
                let kick: CGFloat = preferences.zoomHudBoundaryHit > 0 ? 5 : -5
                withAnimation(.easeOut(duration: 0.08)) {
                    boundaryOffsetX = kick
                }
                Task { @MainActor in
                    do {
                        try await Task.sleep(nanoseconds: 90_000_000)
                    } catch {
                        return
                    }
                    withAnimation(.spring(response: 0.20, dampingFraction: 0.55)) {
                        boundaryOffsetX = 0
                    }
                }
            }
            if !isHovered {
                scheduleAutoFade()
            }
        }
        .onChange(of: isVisible) { _, visible in
            onVisibilityChanged?(visible)
        }
        .onDisappear {
            hideTask?.cancel()
            hideTask = nil
            onVisibilityChanged?(false)
        }
    }

    private func scheduleAutoFade() {
        hideTask?.cancel()
        hideTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 1_100_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled, !isHovered else { return }
            onVisibilityChanged?(false)
            withAnimation(OrbitMotion.resolve(OrbitMotion.overlay, reduceMotion: reduceMotion)) {
                isVisible = false
            }
        }
    }
}

// MARK: - 3. 6-Priority Native Connection Status Banner

public struct OrbitMacConnectionStatusBanner: View {
    @Bindable var store: OrbitMacAppStore

    @Environment(\.colorScheme) private var colorScheme

    public init(store: OrbitMacAppStore) {
        self.store = store
    }

    private var palette: OrbitPalette {
        if let prefs = store.windowPreferences {
            return prefs.resolvedPalette(for: colorScheme)
        }
        return colorScheme == .dark ? .raycastObsidian : .light
    }

    private var clientBundleVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    public var body: some View {
        let pal = palette
        Group {
            // Priority 1: Network Offline
            if store.ui.isNetworkOffline {
                OrbitMacContextBanner(
                    icon: "wifi.slash",
                    tint: pal.warning,
                    title: OrbitL10n.tr("Network offline"),
                    subtitle: OrbitL10n.tr("Remote hosts will reconnect automatically when back online")
                )
            }
            // Priority 2: Boot Failed
            else if case let .failed(message) = store.bootState {
                OrbitMacContextBanner(
                    icon: "exclamationmark.triangle.fill",
                    tint: pal.danger,
                    title: OrbitL10n.tr("Orbit Core failed to start"),
                    subtitle: message,
                    actionTitle: OrbitL10n.tr("Retry"),
                    onAction: {
                        Task { @MainActor in await store.bootstrap() }
                    }
                )
            }
            // Priority 3: Active Host Offline / Reconnecting
            else if let host = store.fleet.activeHost,
                    host.connectionState == .disconnected
                        || host.connectionState == .connectingDirect
                        || host.connectionState == .connectingRelay {
                if host.connectionState == .disconnected {
                    OrbitMacContextBanner(
                        icon: "bolt.slash.fill",
                        tint: pal.danger,
                        title: OrbitL10n.fmt("Disconnected from %@", host.displayName),
                        subtitle: host.lastError,
                        actionTitle: OrbitL10n.tr("Reconnect"),
                        onAction: {
                            store.reconnectHost(hostId: host.hostId)
                        }
                    )
                } else {
                    let via = host.connectionState == .connectingRelay
                        ? OrbitL10n.tr("via Relay")
                        : OrbitL10n.tr("Direct")
                    OrbitMacContextBanner(
                        icon: "arrow.triangle.2.circlepath",
                        tint: pal.warning,
                        title: OrbitL10n.fmt("Connecting to %@ (%@)…", host.displayName, via),
                        subtitle: host.lastError
                    )
                }
            }
            // Priority 4: Active Host Relay Mode Indicator (subtle pill strip)
            else if let host = store.fleet.activeHost,
                    host.connectionState == .onlineRelay,
                    !shouldShowVersionMismatch(for: host) {
                HStack(spacing: 6) {
                    Image(systemName: "network")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(pal.relay)
                    Text(OrbitL10n.fmt("Connected to %@ via E2EE Relay", host.displayName))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(pal.fgSecondary)
                    if let ping = host.lastPingMs {
                        Text("\(ping)ms")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(pal.fgFaint)
                    }
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(pal.relay.opacity(pal.isDark ? 0.10 : 0.06))
                .overlay(alignment: .bottom) {
                    Rectangle().fill(pal.hairline).frame(height: 0.5)
                }
            }
            // Priority 5: Daemon Version Mismatch (dismissible per host version)
            else if let host = store.fleet.activeHost,
                    shouldShowVersionMismatch(for: host) {
                let daemonVer = host.daemonVersion ?? ""
                let versionDetail: String = {
                    if !daemonVer.isEmpty && !clientBundleVersion.isEmpty {
                        return OrbitL10n.fmt("Daemon v%@ · App v%@", daemonVer, clientBundleVersion)
                    }
                    if let dp = host.daemonProtocolVersion {
                        return OrbitL10n.fmt("Protocol v%d (client expects v%d)", Int(dp), Int(host.clientProtocolVersion))
                    }
                    return OrbitL10n.tr("Upgrade daemon for full feature parity")
                }()
                let isUpgradingThisHost = store.updater.upgradingHostIds.contains(host.hostId)
                OrbitMacContextBanner(
                    icon: "arrow.up.circle.fill",
                    tint: pal.warning,
                    title: OrbitL10n.fmt("%@ daemon is behind this Orbit build", host.displayName),
                    subtitle: versionDetail,
                    actionTitle: isUpgradingThisHost ? OrbitL10n.tr("Upgrading…") : OrbitL10n.tr("Upgrade"),
                    onAction: {
                        guard !isUpgradingThisHost else { return }
                        Task { @MainActor in
                            if host.isLocal {
                                await store.restartLocalDaemon()
                            } else if let core = store.session?.core {
                                let targetVer = clientBundleVersion.isEmpty ? nil : clientBundleVersion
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
                                store.ui.settingsHostId = host.hostId
                                store.requestedSettingsSection = .hosts
                                store.onOpenSettingsRequested?(.hosts)
                            }
                        }
                    },
                    onDismiss: {
                        let key = daemonVer.isEmpty ? "proto-\(host.daemonProtocolVersion ?? 0)" : daemonVer
                        store.ui.dismissedVersionMismatchByHost[host.hostId] = key
                    }
                )
            }
            // Priority 6: Cloud Sync Auth / Error Alert
            else if let sync = store.cloudSyncStatus,
                    sync.state == .locked || sync.state == .error {
                if sync.state == .locked {
                    OrbitMacContextBanner(
                        icon: "lock.icloud.fill",
                        tint: pal.warning,
                        title: OrbitL10n.tr("Cloud Sync vault is locked"),
                        subtitle: OrbitL10n.tr("Enter your sync passphrase to resume multi-device sync"),
                        actionTitle: OrbitL10n.tr("Unlock"),
                        onAction: {
                            store.requestedSettingsSection = .cloudSync
                            store.onOpenSettingsRequested?(.cloudSync)
                        }
                    )
                } else {
                    OrbitMacContextBanner(
                        icon: "exclamationmark.icloud.fill",
                        tint: pal.danger,
                        title: OrbitL10n.tr("Cloud Sync error"),
                        subtitle: sync.lastError,
                        actionTitle: OrbitL10n.tr("Settings"),
                        onAction: {
                            store.requestedSettingsSection = .cloudSync
                            store.onOpenSettingsRequested?(.cloudSync)
                        }
                    )
                }
            }
        }
        .environment(\.orbitPalette, pal)
    }

    private func shouldShowVersionMismatch(for host: FfiHostCard) -> Bool {
        let isOnline = host.connectionState == .onlineDirect || host.connectionState == .onlineRelay
        guard isOnline else { return false }

        let daemonVer = host.daemonVersion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let dismissKey = daemonVer.isEmpty ? "proto-\(host.daemonProtocolVersion ?? 0)" : daemonVer
        if store.ui.dismissedVersionMismatchByHost[host.hostId] == dismissKey {
            return false
        }

        if let daemonProto = host.daemonProtocolVersion, daemonProto < host.clientProtocolVersion {
            return true
        }
        if !daemonVer.isEmpty && !clientBundleVersion.isEmpty {
            return OrbitMacFleetUpgradePlanner.compareSemver(daemonVer, clientBundleVersion) < 0
        }
        return false
    }
}

// MARK: - 4. Interactive Floating Liquid Glass Toast Banner

public struct OrbitMacToastBannerView: View {
    @Bindable var store: OrbitMacAppStore

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(store: OrbitMacAppStore) {
        self.store = store
    }

    private var palette: OrbitPalette {
        if let prefs = store.windowPreferences {
            return prefs.resolvedPalette(for: colorScheme)
        }
        return colorScheme == .dark ? .raycastObsidian : .light
    }

    private var resolvedToast: OrbitMacToast? {
        if let active = store.ui.activeToast {
            return active
        }
        if let legacy = store.toastBanner, !legacy.isEmpty {
            return OrbitMacToast(id: "legacy:\(legacy)", message: legacy, style: .info)
        }
        return nil
    }

    public var body: some View {
        let pal = palette
        Group {
            if let toast = resolvedToast {
                HStack(spacing: 9) {
                    Image(systemName: iconName(for: toast.style))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(iconTint(for: toast.style, palette: pal))

                    Text(toast.message)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(pal.fgPrimary)
                        .lineLimit(2)

                    if let actionLabel = toast.actionLabel, let actionKind = toast.actionKind {
                        Button {
                            store.performToastAction(actionKind)
                        } label: {
                            Text(actionLabel)
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(pal.onPrimary)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 3.5)
                                .background(pal.primary, in: Capsule())
                        }
                        .buttonStyle(OrbitMacTactilePlainButtonStyle())
                        .orbitPointingHandCursor()
                    }

                    Button {
                        store.dismissToast()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(pal.fgMuted)
                            .frame(width: 18, height: 18)
                            .background(pal.subtleFill, in: Circle())
                    }
                    .buttonStyle(OrbitMacTactilePlainButtonStyle())
                    .orbitPointingHandCursor()
                    .accessibilityLabel(OrbitL10n.tr("Dismiss notification"))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .orbitLiquidGlassSurface(cornerRadius: 14, interactive: true)
                .onHover { hovering in
                    store.setToastHoverPaused(hovering)
                }
                .onDisappear {
                    store.setToastHoverPaused(false)
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(OrbitMotion.resolve(OrbitMotion.overlay, reduceMotion: reduceMotion), value: resolvedToast?.id)
        .environment(\.orbitPalette, pal)
    }

    private func iconName(for style: OrbitMacToast.Style) -> String {
        switch style {
        case .info: return "info.circle.fill"
        case .success: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.octagon.fill"
        }
    }

    private func iconTint(for style: OrbitMacToast.Style, palette: OrbitPalette) -> Color {
        switch style {
        case .info: return palette.accentSky
        case .success: return palette.direct
        case .warning: return palette.warning
        case .error: return palette.danger
        }
    }
}

// MARK: - 5. Workspace Session Directory Popover (`⌘E`)

public struct OrbitMacWorkspaceDirectoryPopover: View {
    @Bindable var store: OrbitMacAppStore
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var filterText: String = ""
    @State private var isShowingCollaboratorForm: Bool = false
    @State private var collaboratorPrompt: String = ""
    @State private var selectedPreset: CollaboratorPreset = .codeReviewer

    private enum CollaboratorPreset: String, CaseIterable, Identifiable {
        case codeReviewer
        case parallelWorker
        case custom

        var id: String { rawValue }

        var title: String {
            switch self {
            case .codeReviewer: return OrbitL10n.tr("Code Reviewer")
            case .parallelWorker: return OrbitL10n.tr("Parallel Worker")
            case .custom: return OrbitL10n.tr("Custom Task")
            }
        }

        var defaultPrompt: String {
            switch self {
            case .codeReviewer:
                return "Review recent changes in this workspace for regressions, edge cases, and test gaps."
            case .parallelWorker:
                return "Coordinate via BOARD.md and tackle the next independent work item in parallel."
            case .custom:
                return ""
            }
        }
    }

    public init(store: OrbitMacAppStore, onDismiss: @escaping () -> Void) {
        self.store = store
        self.onDismiss = onDismiss
    }

    private var palette: OrbitPalette {
        if let prefs = store.windowPreferences {
            return prefs.resolvedPalette(for: colorScheme)
        }
        return colorScheme == .dark ? .raycastObsidian : .light
    }

    private var activeWorkspaceGroup: FfiSidebarWorkspaceGroup? {
        guard let scope = store.activeScope,
              let wsId = store.activeWorkspaceId,
              !wsId.isEmpty,
              let sidebar = store.fleet.sidebar else {
            return nil
        }
        for project in sidebar.projects where project.hostId == scope.hostId {
            if let found = project.workspaces.first(where: { $0.workspaceId == wsId }) {
                return found
            }
        }
        return nil
    }

    private var otherCuratedWorkspaces: [(hostId: String, workspace: FfiSidebarWorkspaceGroup)] {
        guard let sidebar = store.fleet.sidebar else { return [] }
        let currentWsId = store.activeWorkspaceId
        var out: [(String, FfiSidebarWorkspaceGroup)] = []
        for project in sidebar.projects {
            for ws in project.workspaces where ws.isCurated && ws.workspaceId != currentWsId {
                out.append((project.hostId, ws))
            }
        }
        return Array(out.prefix(5))
    }

    private var filteredPeers: [FfiSidebarConversation] {
        let peers = store.activeWorkspacePeerConversations()
        let trimmed = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return peers }
        return peers.compactMap { conv -> (FfiSidebarConversation, Int)? in
            let title = OrbitWorkspaceNavigationLogic.resolveEffectiveSessionTitle(
                title: conv.agent.title,
                handle: conv.agent.handle,
                fallback: conv.agent.agentId
            )
            let haystack = "\(title) \(conv.agent.handle ?? "") \(conv.agent.statusLabel) \(conv.agent.worktreeBranch ?? "")"
            guard let match = OrbitFuzzyMatcher.fuzzyMatch(query: trimmed, target: haystack) else { return nil }
            return (conv, match.score)
        }
        .sorted { $0.1 > $1.1 }
        .map(\.0)
    }

    private var unresolvedConflictFile: String? {
        guard let hostId = store.activeScope?.hostId,
              let wsId = store.activeWorkspaceId,
              let events = store.fleet.hostDetailsById[hostId]?.workspaceEvents[wsId] else {
            return nil
        }
        let sorted = events.sorted { $0.seq < $1.seq }
        var unresolved: [String] = []
        for ev in sorted {
            let file = ev.filePath ?? ""
            if ev.kind == .conflictWarning {
                if !file.isEmpty && !unresolved.contains(file) {
                    unresolved.append(file)
                }
            } else if ev.kind == .conflictResolved {
                if file.isEmpty {
                    unresolved.removeAll()
                } else {
                    unresolved.removeAll { $0 == file }
                }
            }
        }
        return unresolved.last
    }

    public var body: some View {
        let pal = palette
        let ws = activeWorkspaceGroup
        let peers = filteredPeers

        VStack(spacing: 0) {
            // Header
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(ws?.title.isEmpty == false ? (ws?.title ?? "") : OrbitL10n.tr("Workspace Directory"))
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(pal.fgPrimary)
                        .lineLimit(1)

                    HStack(spacing: 6) {
                        if let branch = ws?.gitBranch ?? store.activeBranch, !branch.isEmpty {
                            HStack(spacing: 3) {
                                Image(systemName: "arrow.triangle.branch")
                                    .font(.system(size: 9.5))
                                Text(branch)
                                    .font(.system(size: 10.5, design: .monospaced))
                            }
                            .foregroundStyle(pal.fgMuted)
                        }
                        Text(OrbitL10n.fmt("%d peer(s)", max(peers.count, Int(ws?.peerCount ?? 0))))
                            .font(.system(size: 10.5))
                            .foregroundStyle(pal.fgFaint)
                    }
                }

                Spacer(minLength: 6)

                OrbitMacPillButton(title: OrbitL10n.tr("Board"), systemImage: "list.clipboard") {
                    store.openInspectorTab(.board, title: OrbitL10n.tr("Board"))
                    onDismiss()
                }

                OrbitMacPillButton(title: OrbitL10n.tr("Review"), systemImage: "arrow.left.arrow.right.square") {
                    store.openInspectorTab(.review, title: OrbitL10n.tr("Review"))
                    onDismiss()
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            OrbitMacHairline()

            // File conflict warning strip (if any)
            if ws?.hasConflict == true || unresolvedConflictFile != nil,
               let hostId = store.activeScope?.hostId,
               let wsId = store.activeWorkspaceId {
                OrbitMacContextBanner(
                    icon: "exclamationmark.triangle.fill",
                    tint: pal.warning,
                    title: OrbitL10n.tr("Workspace file conflict"),
                    subtitle: unresolvedConflictFile.map { OrbitPathLogic.basename($0) },
                    actionTitle: OrbitL10n.tr("Resolve"),
                    onAction: {
                        store.resolveWorkspaceConflict(
                            hostId: hostId,
                            workspaceId: wsId,
                            filePath: unresolvedConflictFile,
                            resolution: "resolved_by_user"
                        )
                    }
                )
            }

            if isShowingCollaboratorForm {
                collaboratorSpawnForm(palette: pal)
            } else {
                // Filter input
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11.5))
                        .foregroundStyle(pal.fgMuted)
                    TextField(OrbitL10n.tr("Filter workspace peers…"), text: $filterText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5))
                    if !filterText.isEmpty {
                        Button {
                            filterText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(pal.fgFaint)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(pal.recessed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(pal.hairline, lineWidth: 0.5))
                .padding(.horizontal, 12)
                .padding(.vertical, 8)

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        if peers.isEmpty {
                            Text(OrbitL10n.tr("No peers in this workspace yet"))
                                .font(.system(size: 12))
                                .foregroundStyle(pal.fgMuted)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding(.vertical, 24)
                        } else {
                            ForEach(peers) { conv in
                                let isSelected = store.activeScope?.hostId == conv.hostId
                                    && store.activeScope?.agentId == conv.agent.agentId
                                OrbitMacAgentListItem(
                                    agent: conv.agent,
                                    hostName: nil,
                                    isSelected: isSelected,
                                    onSelect: {
                                        store.selectSession(hostId: conv.hostId, agentId: conv.agent.agentId)
                                        onDismiss()
                                    }
                                )
                            }
                        }

                        if !otherCuratedWorkspaces.isEmpty {
                            OrbitMacHairline()
                                .padding(.vertical, 6)
                            Text(OrbitL10n.tr("OTHER WORKSPACES"))
                                .font(.system(size: 10, weight: .semibold))
                                .tracking(0.5)
                                .foregroundStyle(pal.fgFaint)
                                .padding(.horizontal, 8)

                            ForEach(otherCuratedWorkspaces, id: \.workspace.workspaceId) { entry in
                                Button {
                                    store.selectCuratedWorkspacePrimarySession(hostId: entry.hostId, workspace: entry.workspace)
                                    onDismiss()
                                } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: entry.workspace.isWorktree ? "arrow.triangle.branch" : "rectangle.stack")
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(pal.fgMuted)
                                        Text(entry.workspace.title)
                                            .font(.system(size: 12.5, weight: .medium))
                                            .foregroundStyle(pal.fgPrimary)
                                            .lineLimit(1)
                                        Spacer()
                                        if entry.workspace.runningCount > 0 {
                                            Circle().fill(pal.direct).frame(width: 6, height: 6)
                                        }
                                        Text("\(entry.workspace.peerCount)")
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundStyle(pal.fgFaint)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 10)
                }
            }

            OrbitMacHairline()

            // Footer
            HStack {
                if isShowingCollaboratorForm {
                    OrbitMacPillButton(title: OrbitL10n.tr("Back")) {
                        isShowingCollaboratorForm = false
                    }
                    Spacer()
                    OrbitMacPillButton(
                        title: OrbitL10n.tr("Spawn Peer"),
                        systemImage: "person.badge.plus",
                        isProminent: true
                    ) {
                        spawnCollaborator()
                    }
                } else {
                    OrbitMacPillButton(
                        title: OrbitL10n.tr("Add Collaborator"),
                        systemImage: "person.badge.plus",
                        isProminent: true
                    ) {
                        collaboratorPrompt = selectedPreset.defaultPrompt
                        isShowingCollaboratorForm = true
                    }
                    .disabled(store.activeWorkspaceId == nil || store.activeScope == nil)

                    Spacer()

                    Text("⌘E")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(pal.fgFaint)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
        .frame(width: 390, height: 430)
        .background(pal.canvas)
        .environment(\.orbitPalette, pal)
    }

    private func collaboratorSpawnForm(palette: OrbitPalette) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(OrbitL10n.tr("Spawn Workspace Peer"))
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(palette.fgPrimary)

            Picker("", selection: $selectedPreset) {
                ForEach(CollaboratorPreset.allCases) { preset in
                    Text(preset.title).tag(preset)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .onChange(of: selectedPreset) { _, next in
                if !next.defaultPrompt.isEmpty {
                    collaboratorPrompt = next.defaultPrompt
                }
            }

            Text(OrbitL10n.tr("Initial Mission Prompt (optional)"))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.fgMuted)

            TextEditor(text: $collaboratorPrompt)
                .font(.system(size: 12.5))
                .scrollContentBackground(.hidden)
                .padding(8)
                .frame(minHeight: 110, maxHeight: 160)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(palette.hairline, lineWidth: 0.5))

            Spacer()
        }
        .padding(14)
    }

    private func spawnCollaborator() {
        guard let hostId = store.activeScope?.hostId,
              let wsId = store.activeWorkspaceId,
              !wsId.isEmpty else {
            store.showToast(OrbitL10n.tr("Open a workspace conversation first"), style: .info)
            return
        }
        let prompt = collaboratorPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        store.spawnWorkspacePeer(
            hostId: hostId,
            workspaceId: wsId,
            cwd: store.activeCwd,
            provider: nil,
            initialPrompt: prompt
        )
        onDismiss()
    }
}

// MARK: - 6. Subagent Crew Mini-Dock (Floating Liquid Glass Active Crew Strip)

public struct OrbitMacSubagentCrewMiniDock: View {
    @Bindable var store: OrbitMacAppStore
    let onSelectSubagent: (String, String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulseActive: Bool = false

    public init(
        store: OrbitMacAppStore,
        onSelectSubagent: @escaping (String, String) -> Void
    ) {
        self.store = store
        self.onSelectSubagent = onSelectSubagent
    }

    private var palette: OrbitPalette {
        if let prefs = store.windowPreferences {
            return prefs.resolvedPalette(for: colorScheme)
        }
        return colorScheme == .dark ? .raycastObsidian : .light
    }

    private var isOverviewVisible: Bool {
        if store.stageCanDockOverview {
            return store.windowPreferences?.isOverviewPanelOpen ?? false
        }
        return store.isOverviewPopoverOpen
    }

    private var allSubagents: [OrbitOverviewSubagentItem] {
        guard !isOverviewVisible,
              store.workspacePanel == .conversation,
              !store.isDraftNewSession,
              let scope = store.activeScope else {
            return []
        }
        let hostsById = Dictionary(uniqueKeysWithValues: store.fleet.hosts.map { ($0.hostId, $0) })
        let insightsSubagents = store.activeStageStore?.insights?.subagents ?? []
        return OrbitMacStageOverviewLogic.collectSubagents(
            hostId: scope.hostId,
            parentAgentId: scope.agentId,
            hostDetailsById: store.fleet.hostDetailsById,
            hostsById: hostsById,
            insightsSubagents: insightsSubagents
        )
    }

    public var body: some View {
        let pal = palette
        let isAppVisible = OrbitMacAppVisibilityState.shared.isVisible
        let shouldPulse = !reduceMotion && isAppVisible
        let all = allSubagents
        let active = all.filter(\.isActive)
        let avatarsById = OrbitMacStageOverviewLogic.assignSubagentAvatars(all)

        Group {
            if !active.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(active) { item in
                            let dotColor: Color = item.status == .awaitingPermission ? pal.warning : pal.direct
                            Button {
                                onSelectSubagent(item.hostId, item.childAgentId ?? item.id)
                            } label: {
                                HStack(spacing: 6) {
                                    OrbitSubagentAvatarView(
                                        seed: item.avatarSeed,
                                        size: 20,
                                        assetOverride: avatarsById[item.id],
                                        status: item.avatarStatus
                                    )
                                    Text(item.title)
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundStyle(pal.fgPrimary)
                                        .lineLimit(1)
                                        .frame(maxWidth: 130, alignment: .leading)

                                    Circle()
                                        .fill(dotColor)
                                        .frame(width: 6, height: 6)
                                        .opacity(!shouldPulse ? 1.0 : (pulseActive ? 1.0 : 0.35))
                                }
                                .padding(.leading, 5)
                                .padding(.trailing, 9)
                                .padding(.vertical, 4)
                                .background(pal.subtleFill, in: Capsule())
                                .overlay(
                                    Capsule().strokeBorder(
                                        item.status == .awaitingPermission
                                            ? pal.warning.opacity(0.45)
                                            : pal.hairline,
                                        lineWidth: 0.5
                                    )
                                )
                            }
                            .buttonStyle(.plain)
                            .help(item.role.isEmpty ? item.title : "\(item.title) — \(item.role)")
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                }
                .orbitLiquidGlassSurface(cornerRadius: 18, interactive: true)
                .frame(maxWidth: 520)
                .task(id: shouldPulse) {
                    var resetTx = Transaction()
                    resetTx.disablesAnimations = true
                    withTransaction(resetTx) {
                        pulseActive = false
                    }
                    guard shouldPulse else { return }
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    withAnimation(.easeInOut(duration: 1.0).repeatForever(autoreverses: true)) {
                        pulseActive = true
                    }
                }
                .onDisappear {
                    var resetTx = Transaction()
                    resetTx.disablesAnimations = true
                    withTransaction(resetTx) {
                        pulseActive = false
                    }
                }
            }
        }
        .environment(\.orbitPalette, pal)
    }
}

// MARK: - 7. Detached Browser Popout Window Controller (Sandboxed WKWebView + Dock Back)

@MainActor
public final class OrbitBrowserPopoutWindowController: NSObject {
    public static let shared = OrbitBrowserPopoutWindowController()

    /// Optional hook invoked when the user clicks "Dock Back" in a detached browser popout window.
    public var onDockBack: ((_ urlString: String, _ title: String, _ hostId: String?) -> Void)?

    private var popoutWindows: [UUID: OrbitBrowserPopoutWindowInstance] = [:]
    private var cascadeOffsetIndex: Int = 0

    public override init() {
        super.init()
    }

    public func openPopout(urlString: String, title: String, hostId: String?) {
        guard let validatedURL = Self.validatedHTTPURL(urlString) else {
            NSSound.beep()
            return
        }

        let popoutId = UUID()
        let instance = OrbitBrowserPopoutWindowInstance(
            id: popoutId,
            initialURL: validatedURL,
            initialTitle: title.isEmpty ? (validatedURL.host ?? "Browser") : title,
            hostId: hostId,
            cascadeStep: cascadeOffsetIndex,
            onDockBack: { [weak self] currentURL, currentTitle, hostId in
                self?.popoutWindows.removeValue(forKey: popoutId)
                self?.onDockBack?(currentURL, currentTitle, hostId)
            },
            onClose: { [weak self] in
                self?.popoutWindows.removeValue(forKey: popoutId)
            }
        )
        cascadeOffsetIndex = (cascadeOffsetIndex + 1) % 8
        popoutWindows[popoutId] = instance
        instance.present()
    }

    static func validatedHTTPURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let candidate: String = {
            if trimmed.contains("://") || hasExplicitNonPortScheme(trimmed) {
                return trimmed
            }
            let defaultScheme = isLoopbackOrLocalHostname(trimmed) ? "http" : "https"
            return "\(defaultScheme)://\(trimmed)"
        }()
        guard let url = URL(string: candidate),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = url.host,
              !host.isEmpty,
              OrbitSandboxedWebPolicy.isAllowedNavigationURL(url, isInlineHtmlMode: false) else {
            return nil
        }
        return url
    }

    private static func hasExplicitNonPortScheme(_ raw: String) -> Bool {
        guard !raw.hasPrefix("["),
              let colonIdx = raw.firstIndex(of: ":") else {
            return false
        }
        let prefix = raw[..<colonIdx]
        guard let first = prefix.first, first.isASCII && first.isLetter,
              prefix.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "+" || $0 == "-" || $0 == ".") }) else {
            return false
        }
        let afterColon = raw[raw.index(after: colonIdx)...]
        let portToken = afterColon.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
        if !portToken.isEmpty && portToken.allSatisfy({ $0.isASCII && $0.isNumber }) {
            return false
        }
        return true
    }

    private static func isLoopbackOrLocalHostname(_ raw: String) -> Bool {
        let lower = raw.lowercased()
        let host: String
        if lower.hasPrefix("["), let closeBracket = lower.firstIndex(of: "]") {
            host = String(lower[lower.index(after: lower.startIndex)..<closeBracket])
        } else {
            let authority = lower.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
            if let colonIdx = authority.firstIndex(of: ":") {
                host = String(authority[..<colonIdx])
            } else {
                host = String(authority)
            }
        }
        return host == "127.0.0.1" || host == "localhost" || host == "::1" || host.hasSuffix(".local")
    }
}

@MainActor
@Observable
private final class OrbitBrowserPopoutModel {
    var addressText: String
    var pageTitle: String
    var canGoBack: Bool = false
    var canGoForward: Bool = false
    var isLoading: Bool = false
    var loadError: String?

    @ObservationIgnored
    weak var webView: WKWebView?

    init(initialURL: URL, initialTitle: String) {
        self.addressText = initialURL.absoluteString
        self.pageTitle = initialTitle
    }

    func navigate(to raw: String) {
        guard let url = OrbitBrowserPopoutWindowController.validatedHTTPURL(raw) else {
            loadError = OrbitL10n.tr("Only http:// and https:// URLs are allowed")
            return
        }
        loadError = nil
        addressText = url.absoluteString
        webView?.load(URLRequest(url: url))
    }

    func goBack() {
        webView?.goBack()
    }

    func goForward() {
        webView?.goForward()
    }

    func reloadOrStop() {
        if isLoading {
            webView?.stopLoading()
        } else {
            webView?.reload()
        }
    }
}

@MainActor
private final class OrbitBrowserPopoutWindowInstance: NSObject, NSWindowDelegate {
    let id: UUID
    let hostId: String?
    private let model: OrbitBrowserPopoutModel
    private let window: NSWindow
    private let onDockBack: (_ urlString: String, _ title: String, _ hostId: String?) -> Void
    private let onClose: () -> Void
    private var didFinish = false

    init(
        id: UUID,
        initialURL: URL,
        initialTitle: String,
        hostId: String?,
        cascadeStep: Int,
        onDockBack: @escaping (_ urlString: String, _ title: String, _ hostId: String?) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.id = id
        self.hostId = hostId
        self.model = OrbitBrowserPopoutModel(initialURL: initialURL, initialTitle: initialTitle)
        self.onDockBack = onDockBack
        self.onClose = onClose

        let rect = NSRect(x: 0, y: 0, width: 1120, height: 760)
        let win = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = initialTitle
        win.minSize = NSSize(width: 540, height: 400)
        win.isReleasedWhenClosed = false
        self.window = win

        super.init()
        win.delegate = self

        let hosting = NSHostingController(
            rootView: OrbitBrowserPopoutContentView(
                model: model,
                initialURL: initialURL,
                onTitleChanged: { [weak win] nextTitle in
                    win?.title = nextTitle
                },
                onDockBack: { [weak self] in
                    self?.performDockBack()
                }
            )
        )
        win.contentViewController = hosting

        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let visible = screen.visibleFrame
            let offset = CGFloat(cascadeStep) * 28
            let x = min(max(visible.midX - rect.width * 0.5 + offset, visible.minX + 20), visible.maxX - rect.width - 20)
            let y = min(max(visible.midY - rect.height * 0.5 - offset, visible.minY + 20), visible.maxY - rect.height - 20)
            win.setFrameOrigin(NSPoint(x: x, y: y))
        } else {
            win.center()
        }
    }

    func present() {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func performDockBack() {
        guard !didFinish else { return }
        didFinish = true
        let currentURL = model.webView?.url?.absoluteString ?? model.addressText
        let currentTitle = model.pageTitle
        window.delegate = nil
        window.contentViewController = nil
        window.close()
        onDockBack(currentURL, currentTitle, hostId)
    }

    func windowWillClose(_ notification: Notification) {
        guard !didFinish else { return }
        didFinish = true
        window.delegate = nil
        window.contentViewController = nil
        onClose()
    }
}

private struct OrbitBrowserPopoutContentView: View {
    @Bindable var model: OrbitBrowserPopoutModel
    let initialURL: URL
    let onTitleChanged: (String) -> Void
    let onDockBack: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette: OrbitPalette = colorScheme == .dark ? .raycastObsidian : .light

        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button(action: model.goBack) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(model.canGoBack ? palette.fgPrimary : palette.fgFaint)
                        .frame(width: 26, height: 26)
                        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(!model.canGoBack)

                Button(action: model.goForward) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(model.canGoForward ? palette.fgPrimary : palette.fgFaint)
                        .frame(width: 26, height: 26)
                        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(!model.canGoForward)

                Button(action: model.reloadOrStop) {
                    Image(systemName: model.isLoading ? "xmark" : "arrow.clockwise")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .frame(width: 26, height: 26)
                        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)

                HStack(spacing: 6) {
                    if model.isLoading {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "globe")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgFaint)
                    }
                    TextField("https://…", text: $model.addressText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12, design: .monospaced))
                        .onSubmit {
                            model.navigate(to: model.addressText)
                        }
                }
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(palette.hairline, lineWidth: 0.5))

                Button {
                    if let url = OrbitBrowserPopoutWindowController.validatedHTTPURL(model.addressText) {
                        NSWorkspace.shared.open(url)
                    }
                } label: {
                    Image(systemName: "safari")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                        .frame(width: 26, height: 26)
                        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Open in Default Browser"))

                OrbitMacPillButton(
                    title: OrbitL10n.tr("Dock Back"),
                    systemImage: "rectangle.inset.bottomright.filled",
                    action: onDockBack
                )
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(palette.canvas)

            OrbitMacHairline()

            if let loadError = model.loadError {
                OrbitMacContextBanner(
                    icon: "exclamationmark.triangle.fill",
                    tint: palette.danger,
                    title: loadError,
                    onDismiss: { model.loadError = nil }
                )
            }

            OrbitSandboxedPopoutWebView(
                model: model,
                initialURL: initialURL,
                onTitleChanged: onTitleChanged
            )
        }
        .environment(\.orbitPalette, palette)
    }
}

private struct OrbitSandboxedPopoutWebView: NSViewRepresentable {
    let model: OrbitBrowserPopoutModel
    let initialURL: URL
    let onTitleChanged: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model, onTitleChanged: onTitleChanged)
    }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        model.webView = webView
        webView.load(URLRequest(url: initialURL))
        return webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {
        context.coordinator.onTitleChanged = onTitleChanged
    }

    static func dismantleNSView(_ webView: WKWebView, coordinator: Coordinator) {
        webView.stopLoading()
        webView.navigationDelegate = nil
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        let model: OrbitBrowserPopoutModel
        var onTitleChanged: (String) -> Void

        init(model: OrbitBrowserPopoutModel, onTitleChanged: @escaping (String) -> Void) {
            self.model = model
            self.onTitleChanged = onTitleChanged
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
        ) {
            guard let url = navigationAction.request.url,
                  OrbitSandboxedWebPolicy.isAllowedNavigationURL(url, isInlineHtmlMode: false) else {
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            model.isLoading = true
            model.loadError = nil
            syncNavState(webView)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            model.isLoading = false
            syncNavState(webView)
            if let title = webView.title, !title.isEmpty {
                model.pageTitle = title
                onTitleChanged(title)
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            model.isLoading = false
            if (error as NSError).code != NSURLErrorCancelled {
                model.loadError = error.localizedDescription
            }
            syncNavState(webView)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            model.isLoading = false
            if (error as NSError).code != NSURLErrorCancelled {
                model.loadError = error.localizedDescription
            }
            syncNavState(webView)
        }

        private func syncNavState(_ webView: WKWebView) {
            model.canGoBack = webView.canGoBack
            model.canGoForward = webView.canGoForward
            if let current = webView.url?.absoluteString, !current.isEmpty {
                model.addressText = current
            }
        }
    }
}
