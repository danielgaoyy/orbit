import AppKit
import SwiftUI

// MARK: - Liquid Glass MenuBar HUD View

struct OrbitMacMenuBarHUDView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let onDismiss: () -> Void
    let onOpenWorkspace: () -> Void
    let onNewConversation: () -> Void
    let onRestartLocalDaemon: () async -> Void
    let onSelectSession: (String, String) -> Void
    let onOpenQuickPrompt: () -> Void
    let onOpenCommandPalette: () -> Void
    let onOpenSettings: () -> Void
    let onCheckForUpdates: () -> Void
    let onQuit: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var inspectedApprovalsByKey: [String: OrbitMacMenuBarPendingApproval] = [:]
    @State private var resolvingRequestIds: Set<String> = []
    @State private var isHydratingApprovals = false
    @State private var isRestartingDaemon = false

    var body: some View {
        let _ = OrbitLocalizationState.shared.revision
        let palette = preferences.resolvedPalette(for: colorScheme)
        let attention = Array((store.fleet.sidebar?.needsAttention ?? []).prefix(4))
        let attentionKeys = Set(attention.map { "\($0.hostId)::\($0.agent.agentId)" })
        let allRunning = OrbitMacMenuBarController.collectRunningSessions(from: store)
        let runningNotInAttention = allRunning.filter { !attentionKeys.contains($0.id) }
        let onlineHosts = store.fleet.hosts.filter { $0.connectionState == .onlineDirect || $0.connectionState == .onlineRelay }
        let attentionFetchSignature = attention
            .map { "\($0.hostId)::\($0.agent.agentId)::\($0.agent.latestSeq)" }
            .joined(separator: "|")

        VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack(spacing: 8) {
                Circle()
                    .fill(onlineHosts.isEmpty ? palette.fgFaint : palette.direct)
                    .frame(width: 7, height: 7)
                Text("Orbit")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Text("\(onlineHosts.count)/\(store.fleet.hosts.count) \(OrbitL10n.tr("online"))")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(palette.fgMuted)
                if !allRunning.isEmpty {
                    Text("\(allRunning.count) \(OrbitL10n.tr("running"))")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(palette.fgSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(palette.subtleFill, in: Capsule())
                }
                Spacer()
                Button(action: onNewConversation) {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgSecondary)
                }
                .buttonStyle(OrbitMacTactilePlainButtonStyle())
                .orbitPointingHandCursor()
                .help(OrbitL10n.tr("New Conversation"))

                Button(action: onOpenQuickPrompt) {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.accentSky)
                }
                .buttonStyle(OrbitMacTactilePlainButtonStyle())
                .orbitPointingHandCursor()
                .help(OrbitL10n.tr("Quick Dispatch"))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            OrbitMacHairline()
                .opacity(0.65)

            ScrollView {
                OrbitLiquidGlassGroup(spacing: 8) {
                    VStack(alignment: .leading, spacing: 10) {
                        // 1. Needs Attention (P0 safety-gated)
                        if !attention.isEmpty {
                            Text(OrbitL10n.tr("Needs Attention"))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.warning)

                            ForEach(attention, id: \.id) { item in
                                let key = "\(item.hostId)::\(item.agent.agentId)"
                                let approval = OrbitMacMenuBarController.inspectCachedPendingApproval(
                                    store: store,
                                    hostId: item.hostId,
                                    agentId: item.agent.agentId
                                ) ?? inspectedApprovalsByKey[key]

                                attentionRow(item: item, key: key, approval: approval, palette: palette)
                            }
                        } else {
                            HStack(spacing: 8) {
                                Image(systemName: "checkmark.circle")
                                    .foregroundStyle(palette.direct)
                                Text(OrbitL10n.tr("All clear — no pending approvals"))
                                    .font(.system(size: 12))
                                    .foregroundStyle(palette.fgMuted)
                            }
                            .padding(.vertical, 4)
                        }

                        // 2. Active Running Sessions
                        if !runningNotInAttention.isEmpty {
                            Text(OrbitL10n.tr("Running Sessions"))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)
                            VStack(spacing: 4) {
                                ForEach(runningNotInAttention.prefix(4)) { running in
                                    OrbitMacMenuBarRunningRow(
                                        running: running,
                                        palette: palette,
                                        action: { onSelectSession(running.hostId, running.agentId) }
                                    )
                                }
                            }
                        }

                        // 3. Fleet Hosts
                        if !store.fleet.hosts.isEmpty {
                            Text(OrbitL10n.tr("Fleet Hosts"))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)
                            ForEach(store.fleet.hosts.prefix(6), id: \.hostId) { host in
                                let online = host.connectionState == .onlineDirect || host.connectionState == .onlineRelay
                                HStack(spacing: 8) {
                                    Circle()
                                        .fill(online ? palette.direct : palette.fgFaint)
                                        .frame(width: 6, height: 6)
                                    Text(host.displayName)
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(palette.fgPrimary)
                                        .lineLimit(1)
                                    Spacer()
                                    Text("\(host.agentCount) \(OrbitL10n.tr("agents"))")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(palette.fgMuted)
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    }
                    .padding(12)
                }
            }
            .orbitGlassScrollEdgeEffect(.vertical)

            OrbitMacHairline()
                .opacity(0.65)

            // Quick Actions Footer (dynamic customizable shortcuts via `store.shortcuts`)
            VStack(spacing: 2) {
                OrbitMacMenuBarFooterRow(
                    title: OrbitL10n.tr("New Conversation"),
                    symbol: "plus.message",
                    shortcut: store.shortcuts.effectiveChord(for: .newConversation).macDisplayString,
                    palette: palette,
                    action: onNewConversation
                )
                OrbitMacMenuBarFooterRow(
                    title: OrbitL10n.tr("Open Orbit"),
                    symbol: "macwindow",
                    shortcut: "",
                    palette: palette,
                    action: onOpenWorkspace
                )
                OrbitMacMenuBarFooterRow(
                    title: OrbitL10n.tr("Command Palette…"),
                    symbol: "magnifyingglass",
                    shortcut: store.shortcuts.effectiveChord(for: .commandPalette).macDisplayString,
                    palette: palette,
                    action: onOpenCommandPalette
                )
                OrbitMacMenuBarFooterRow(
                    title: isRestartingDaemon ? OrbitL10n.tr("Restarting Local Daemon…") : OrbitL10n.tr("Restart Local Daemon"),
                    symbol: "arrow.clockwise",
                    shortcut: "",
                    disabled: isRestartingDaemon,
                    palette: palette,
                    action: {
                        guard !isRestartingDaemon else { return }
                        isRestartingDaemon = true
                        Task { @MainActor in
                            await onRestartLocalDaemon()
                            isRestartingDaemon = false
                        }
                    }
                )
                OrbitMacMenuBarFooterRow(
                    title: OrbitL10n.tr("Settings…"),
                    symbol: "gearshape",
                    shortcut: store.shortcuts.effectiveChord(for: .openSettings).macDisplayString,
                    palette: palette,
                    action: onOpenSettings
                )
                OrbitMacMenuBarFooterRow(
                    title: OrbitL10n.tr("Check for Updates…"),
                    symbol: "arrow.down.circle",
                    shortcut: "",
                    palette: palette,
                    action: onCheckForUpdates
                )
                OrbitMacHairline().padding(.vertical, 4)
                OrbitMacMenuBarFooterRow(
                    title: OrbitL10n.tr("Quit Orbit"),
                    symbol: "power",
                    shortcut: "⌘Q",
                    palette: palette,
                    action: onQuit
                )
            }
            .padding(8)
        }
        .background(palette.isDark ? Color.clear : palette.drawer.opacity(0.35))
        .environment(\.orbitPalette, palette)
        .task(id: attentionFetchSignature) {
            await hydratePendingApprovals(for: attention)
        }
    }

    @ViewBuilder
    private func attentionRow(
        item: FfiSidebarConversation,
        key: String,
        approval: OrbitMacMenuBarPendingApproval?,
        palette: OrbitPalette
    ) -> some View {
        let isResolving = approval.map { resolvingRequestIds.contains($0.requestId) } ?? false
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                OrbitProviderIcon(provider: item.agent.provider, size: 13)
                Text(item.agent.title.isEmpty ? item.agent.agentId : item.agent.title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                Spacer()
                if let reason = approval?.reviewReasonLabel {
                    Text(reason)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.warning)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(palette.warning.opacity(0.14), in: Capsule())
                }
            }

            let detailText: String? = {
                guard let approval else { return nil }
                if !approval.commandOrPath.isEmpty { return approval.commandOrPath }
                return approval.title.isEmpty ? nil : approval.title
            }()
            if let detailText {
                Text(detailText)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(palette.fgSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            // P0 SAFETY GATE (TRY-04): Expose Approve/Deny ONLY when OrbitNotificationSafetyPolicy
            // explicitly permits `.inlineApproveDeny` (low/medium non-plan, non-human-only) and pass
            // exact wire decision tokens. Keep "Open to Review" permanently pinned at the leading
            // edge (`x = 0`) so async hydration NEVER mutates "Open to Review" into "Approve" mid-hover!
            HStack(spacing: 6) {
                Button(OrbitL10n.tr("Open to Review")) {
                    onSelectSession(item.hostId, item.agent.agentId)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)

                Spacer()

                if let approval,
                   case let .inlineApproveDeny(allowToken, denyToken) = approval.actionPolicy {
                    Button(OrbitL10n.tr("Deny")) {
                        resolvingRequestIds.insert(approval.requestId)
                        inspectedApprovalsByKey.removeValue(forKey: key)
                        (NSApp?.delegate as? OrbitMacAppDelegate)?.notificationController
                            .removeDeliveredApprovalNotification(requestId: approval.requestId)
                        store.resolveApproval(
                            hostId: item.hostId,
                            agentId: item.agent.agentId,
                            requestId: approval.requestId,
                            decision: denyToken
                        )
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(isResolving)

                    Button(OrbitL10n.tr("Approve")) {
                        resolvingRequestIds.insert(approval.requestId)
                        inspectedApprovalsByKey.removeValue(forKey: key)
                        (NSApp?.delegate as? OrbitMacAppDelegate)?.notificationController
                            .removeDeliveredApprovalNotification(requestId: approval.requestId)
                        store.resolveApproval(
                            hostId: item.hostId,
                            agentId: item.agent.agentId,
                            requestId: approval.requestId,
                            decision: allowToken
                        )
                    }
                    .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                    .orbitPointingHandCursor(!isResolving)
                    .disabled(isResolving)
                } else if approval == nil && isHydratingApprovals {
                    OrbitMacActivitySpinner(.inline)
                }
            }
            .frame(minHeight: 22)
        }
        .padding(9)
        .orbitLiquidGlassSurface(cornerRadius: 10, interactive: true)
    }

    private func hydratePendingApprovals(for attention: [FfiSidebarConversation]) async {
        guard let core = store.session?.core else { return }
        isHydratingApprovals = true
        defer { isHydratingApprovals = false }
        let activeKeys = Set(attention.filter(\.agent.isAwaitingPermission).map { "\($0.hostId)::\($0.agent.agentId)" })
        inspectedApprovalsByKey = inspectedApprovalsByKey.filter { activeKeys.contains($0.key) }

        for item in attention where item.agent.isAwaitingPermission {
            guard !Task.isCancelled else { return }
            let key = "\(item.hostId)::\(item.agent.agentId)"
            if OrbitMacMenuBarController.inspectCachedPendingApproval(
                store: store,
                hostId: item.hostId,
                agentId: item.agent.agentId
            ) != nil {
                continue
            }
            let hostId = item.hostId
            let agentId = item.agent.agentId
            let delta: FfiAgentStageDelta = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.agentStageDeltaRequest(
                    req: FfiAgentStageDeltaRequest(
                        hostId: hostId,
                        agentId: agentId,
                        sinceRevision: 0,
                        sinceAuxRevision: nil,
                        turnLimit: 1,
                        sinceWindowStartTurnIndex: nil
                    )
                )
            }
            guard !Task.isCancelled else { return }
            if let evaluated = delta.pendingPermissions.compactMap(OrbitMacMenuBarController.evaluatePendingApproval(from:)).first {
                inspectedApprovalsByKey[key] = evaluated
                resolvingRequestIds.remove(evaluated.requestId)
            } else {
                inspectedApprovalsByKey.removeValue(forKey: key)
            }
        }
    }
}

private struct OrbitMacMenuBarRunningRow: View {
    let running: OrbitMacMenuBarRunningSession
    let palette: OrbitPalette
    let action: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                OrbitProviderIcon(provider: running.provider, size: 12)
                Text(running.title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                Spacer()
                Circle()
                    .fill(palette.accentSky)
                    .frame(width: 5, height: 5)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isHovered ? palette.activeRowFill : palette.subtleFill)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(OrbitMacTactilePlainButtonStyle())
        .orbitPointingHandCursor()
        .onHover { isHovered = $0 }
    }
}

private struct OrbitMacMenuBarFooterRow: View {
    let title: String
    let symbol: String
    let shortcut: String
    var disabled: Bool = false
    let palette: OrbitPalette
    let action: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: symbol)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(isHovered && !disabled ? palette.fgPrimary : palette.fgMuted)
                    .frame(width: 14)
                Text(title)
                    .font(.system(size: 12))
                    .foregroundStyle(disabled ? palette.fgMuted : palette.fgPrimary)
                Spacer()
                if !shortcut.isEmpty {
                    Text(shortcut)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgFaint)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isHovered && !disabled ? palette.subtleFill : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(OrbitMacTactilePlainButtonStyle())
        .orbitPointingHandCursor(!disabled)
        .disabled(disabled)
        .onHover { isHovered = $0 }
    }
}
