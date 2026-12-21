import AppKit
import Foundation
import Observation
import SwiftUI

// MARK: - 1. Reusable Context Banner & Strict 2-Line Agent List Item

private struct OrbitMacBannerDismissButton: View {
    let action: () -> Void
    @Environment(\.orbitPalette) private var palette
    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(isHovered ? palette.fgPrimary : palette.fgMuted)
                .frame(width: 20, height: 20)
                .background(
                    Circle().fill(isHovered ? palette.subtleFill : Color.clear)
                )
        }
        .buttonStyle(OrbitMacTactilePlainButtonStyle())
        .orbitPointingHandCursor()
        .onHover { isHovered = $0 }
        .accessibilityLabel(OrbitL10n.tr("Dismiss"))
    }
}

public struct OrbitMacContextBanner: View {
    public enum Style: Equatable, Sendable {
        /// Docked inline strip inside popovers or above webviews.
        case inline
        /// Native macOS 26+ floating Liquid Glass capsule pinned below the transparent unified toolbar.
        case floatingGlass
    }

    public static let floatingMaxWidth: CGFloat = 620

    public let icon: String
    public let tint: Color
    public let title: String
    public let subtitle: String?
    public let actionTitle: String?
    public let onAction: (() -> Void)?
    public let onDismiss: (() -> Void)?
    public let style: Style
    public let isBusy: Bool

    @Environment(\.orbitPalette) private var palette
    @State private var isActionHovered: Bool = false

    public init(
        icon: String,
        tint: Color,
        title: String,
        subtitle: String? = nil,
        actionTitle: String? = nil,
        onAction: (() -> Void)? = nil,
        onDismiss: (() -> Void)? = nil,
        style: Style = .inline,
        isBusy: Bool = false
    ) {
        self.icon = icon
        self.tint = tint
        self.title = title
        self.subtitle = subtitle
        self.actionTitle = actionTitle
        self.onAction = onAction
        self.onDismiss = onDismiss
        self.style = style
        self.isBusy = isBusy
    }

    private var tooltipText: String {
        if let subtitle, !subtitle.isEmpty {
            return "\(title) · \(subtitle)"
        }
        return title
    }

    private var hasTrailingControl: Bool {
        (actionTitle != nil && onAction != nil) || onDismiss != nil
    }

    public var body: some View {
        switch style {
        case .floatingGlass:
            floatingGlassBody
        case .inline:
            inlineBody
        }
    }

    private var leadingIndicator: some View {
        Group {
            if isBusy {
                OrbitMacActivitySpinner(.inline)
                    .frame(width: 15, height: 15)
            } else {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(tint)
                    .frame(width: 16, height: 16)
            }
        }
    }

    private var textBlock: some View {
        HStack(spacing: 5) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)

            if let subtitle, !subtitle.isEmpty {
                Text("·")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.fgFaint)
                    .fixedSize()
                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(0)
            }
        }
    }

    private var floatingGlassBody: some View {
        HStack(spacing: 8) {
            leadingIndicator

            textBlock

            if let actionTitle, let onAction {
                Button(action: onAction) {
                    Text(actionTitle)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(isBusy ? palette.fgMuted : palette.onPrimary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 3.5)
                        .background(
                            Capsule().fill(
                                isBusy
                                    ? palette.subtleFill
                                    : palette.primary.opacity(isActionHovered ? 0.88 : 1.0)
                            )
                        )
                }
                .buttonStyle(OrbitMacTactilePlainButtonStyle())
                .orbitPointingHandCursor(!isBusy)
                .disabled(isBusy)
                .onHover { isActionHovered = $0 }
                .fixedSize()
            }

            if let onDismiss {
                OrbitMacBannerDismissButton(action: onDismiss)
                    .fixedSize()
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, hasTrailingControl ? 7 : 12)
        .padding(.vertical, 6)
        .orbitLiquidGlassCapsule(interactive: true)
        .help(tooltipText)
    }

    private var inlineBody: some View {
        HStack(spacing: 8) {
            leadingIndicator

            textBlock

            Spacer(minLength: 8)

            if let actionTitle, let onAction {
                Button(action: onAction) {
                    Text(actionTitle)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(isBusy ? palette.fgMuted : palette.fgPrimary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3)
                        .background(
                            Capsule().fill(
                                isActionHovered ? palette.activeRowFill : palette.subtleFill
                            )
                        )
                        .overlay(Capsule().strokeBorder(palette.borderDefault, lineWidth: 0.5))
                }
                .buttonStyle(OrbitMacTactilePlainButtonStyle())
                .orbitPointingHandCursor(!isBusy)
                .disabled(isBusy)
                .onHover { isActionHovered = $0 }
                .fixedSize()
            }

            if let onDismiss {
                OrbitMacBannerDismissButton(action: onDismiss)
                    .fixedSize()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(tint.opacity(palette.isDark ? 0.11 : 0.06))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(palette.hairline)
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
            isAsyncWorkRunning: agent.isAsyncWorkRunning,
            isTimerWaiting: agent.isTimerWaiting,
            isUnread: agent.isUnread,
            isWorktree: agent.worktreeBranch?.isEmpty == false
        )

        Button(action: onSelect) {
            HStack(spacing: 9) {
                signalGlyph(signal)
                    .frame(width: 12, height: 12)

                VStack(alignment: .leading, spacing: 2) {
                    // Line 1: 13pt title + optional relative timestamp
                    HStack(spacing: 6) {
                        Text(title)
                            .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Spacer(minLength: 4)

                        if let rel = OrbitMacPaletteHelpers.relativeTimestamp(from: agent.updatedAtRfc3339) {
                            Text(rel)
                                .font(.system(size: 11, design: .monospaced))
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
                                    .font(.system(size: 10))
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
        .buttonStyle(OrbitMacTactilePlainButtonStyle())
        .orbitPointingHandCursor()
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
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(preferences.canZoomOut ? palette.fgPrimary : palette.fgFaint)
                            .frame(width: 22, height: 22)
                            .background(palette.subtleFill, in: Circle())
                    }
                    .buttonStyle(OrbitMacTactilePlainButtonStyle())
                    .orbitPointingHandCursor(preferences.canZoomOut)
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
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(preferences.canZoomIn ? palette.fgPrimary : palette.fgFaint)
                            .frame(width: 22, height: 22)
                            .background(palette.subtleFill, in: Circle())
                    }
                    .buttonStyle(OrbitMacTactilePlainButtonStyle())
                    .orbitPointingHandCursor(preferences.canZoomIn)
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
                        .buttonStyle(OrbitMacTactilePlainButtonStyle())
                        .orbitPointingHandCursor()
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

// MARK: - 3. 6-Priority Native Liquid Glass Floating Connection Status Pill

public struct OrbitMacConnectionStatusBanner: View {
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

    private var clientBundleVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private var activeBannerId: String {
        if store.ui.isNetworkOffline { return "offline" }
        if case .failed = store.bootState { return "boot-failed" }
        if let host = store.fleet.activeHost {
            switch host.connectionState {
            case .disconnected:
                return "host-disconnected:\(host.hostId)"
            case .connectingDirect, .connectingRelay:
                return "host-connecting:\(host.hostId):\(host.connectionState)"
            case .onlineRelay where !shouldShowVersionMismatch(for: host):
                return "host-relay:\(host.hostId)"
            default:
                if shouldShowVersionMismatch(for: host) {
                    return "daemon-behind:\(host.hostId):\(host.daemonVersion ?? "")"
                }
            }
        }
        if let sync = store.cloudSyncStatus, sync.state == .locked || sync.state == .error {
            return "cloud-sync:\(sync.state)"
        }
        return "none"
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
                    subtitle: OrbitL10n.tr("Remote hosts will reconnect automatically when back online"),
                    style: .floatingGlass
                )
                .transition(.move(edge: .top).combined(with: .opacity))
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
                    },
                    style: .floatingGlass
                )
                .transition(.move(edge: .top).combined(with: .opacity))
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
                        },
                        style: .floatingGlass
                    )
                    .transition(.move(edge: .top).combined(with: .opacity))
                } else {
                    let via = host.connectionState == .connectingRelay
                        ? OrbitL10n.tr("via Relay")
                        : OrbitL10n.tr("Direct")
                    OrbitMacContextBanner(
                        icon: "arrow.triangle.2.circlepath",
                        tint: pal.warning,
                        title: OrbitL10n.fmt("Connecting to %@ (%@)…", host.displayName, via),
                        subtitle: host.lastError,
                        style: .floatingGlass,
                        isBusy: true
                    )
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            // Priority 4: Active Host Relay Mode Indicator (whisper-quiet floating Liquid Glass pill)
            else if let host = store.fleet.activeHost,
                    host.connectionState == .onlineRelay,
                    !shouldShowVersionMismatch(for: host) {
                HStack(spacing: 6) {
                    Image(systemName: "network")
                        .font(.system(size: 11.5, weight: .semibold))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(pal.relay)
                    Text(OrbitL10n.fmt("Connected to %@ via E2EE Relay", host.displayName))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(pal.fgSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if let ping = host.lastPingMs {
                        Text("\(ping)ms")
                            .font(.system(size: 11, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(pal.fgMuted)
                            .fixedSize()
                    }
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .orbitLiquidGlassCapsule(interactive: false)
                .transition(.move(edge: .top).combined(with: .opacity))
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
                                await store.restartLocalDaemon(
                                    expectingUpgradeTo: clientBundleVersion.isEmpty ? nil : clientBundleVersion
                                )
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
                    },
                    style: .floatingGlass,
                    isBusy: isUpgradingThisHost
                )
                .transition(.move(edge: .top).combined(with: .opacity))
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
                        },
                        style: .floatingGlass
                    )
                    .transition(.move(edge: .top).combined(with: .opacity))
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
                        },
                        style: .floatingGlass
                    )
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
        }
        .animation(OrbitMotion.resolve(OrbitMotion.overlay, reduceMotion: reduceMotion), value: activeBannerId)
        .environment(\.orbitPalette, pal)
    }

    /// Aligned with Tauri desktop (`connection-status-banner.tsx`): only surface the version-mismatch
    /// banner when BOTH protocol version AND semver are behind, avoiding noisy alerts for compatible
    /// patch bumps.
    static func shouldShowVersionMismatch(
        daemonVersion: String?,
        clientVersion: String,
        daemonProtocolVersion: UInt32?,
        clientProtocolVersion: UInt32,
        isOnline: Bool,
        dismissedKey: String?
    ) -> Bool {
        guard isOnline else { return false }

        let daemonVer = daemonVersion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let clientVer = clientVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        let dismissKey = daemonVer.isEmpty ? "proto-\(daemonProtocolVersion ?? 0)" : daemonVer
        if let dismissedKey, dismissedKey == dismissKey {
            return false
        }

        let isProtocolBehind: Bool = {
            guard let daemonProto = daemonProtocolVersion, clientProtocolVersion > 0 else { return false }
            return daemonProto < clientProtocolVersion
        }()
        let isDaemonOlder: Bool = {
            guard !daemonVer.isEmpty, !clientVer.isEmpty else { return false }
            return OrbitMacFleetUpgradePlanner.compareSemver(daemonVer, clientVer) < 0
        }()
        return isProtocolBehind && isDaemonOlder
    }

    private func shouldShowVersionMismatch(for host: FfiHostCard) -> Bool {
        let isOnline = host.connectionState == .onlineDirect || host.connectionState == .onlineRelay
        return Self.shouldShowVersionMismatch(
            daemonVersion: host.daemonVersion,
            clientVersion: clientBundleVersion,
            daemonProtocolVersion: host.daemonProtocolVersion,
            clientProtocolVersion: host.clientProtocolVersion,
            isOnline: isOnline,
            dismissedKey: store.ui.dismissedVersionMismatchByHost[host.hostId]
        )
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
                                .font(.system(size: 12, weight: .semibold))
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
                            .font(.system(size: 10, weight: .semibold))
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
                .transition(.move(edge: .bottom).combined(with: .opacity))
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
