import AppKit
import SwiftUI

// MARK: - Unified Toolbar Breadcrumb, Inline Rename, Workspace Session Switcher & Sheet Hosts

struct OrbitMacToolbarBreadcrumbView: View {
    static let horizontalPadding: CGFloat = 12
    static let maxPreferredWidth: CGFloat = 640

    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    var sheetHostState: OrbitMacWindowSheetHostState? = nil
    var onRequestTitlebarZoom: () -> Void = {}

    @Environment(\.colorScheme) private var colorScheme
    @State private var isEditingTitle = false
    @State private var draftTitle = ""
    @FocusState private var isRenameFieldFocused: Bool

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let title = resolvedTitle
        let directoryPopoverBinding = Binding<Bool>(
            get: { (sheetHostState?.isActiveHost ?? true) && store.ui.isWorkspaceDirectoryOpen },
            set: { next in
                if sheetHostState?.isActiveHost ?? true {
                    store.ui.isWorkspaceDirectoryOpen = next
                }
            }
        )

        HStack(spacing: 7) {
            leadingIcon(palette: palette)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    if !isEditingTitle {
                        onRequestTitlebarZoom()
                    }
                }

            if isEditingTitle {
                TextField(OrbitL10n.tr("Conversation title"), text: $draftTitle)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .focused($isRenameFieldFocused)
                    .frame(minWidth: 110, maxWidth: 240)
                    .padding(.horizontal, 6)
                    .frame(height: 22)
                    .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(palette.borderStrong, lineWidth: 0.75)
                    )
                    .onSubmit { commitInlineRename() }
                    .onExitCommand { cancelInlineRename() }
            } else {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(2)
                    .onTapGesture(count: 2) {
                        if canInlineRename {
                            beginInlineRename(initialTitle: title)
                        } else {
                            onRequestTitlebarZoom()
                        }
                    }
                    .help(canInlineRename ? OrbitL10n.tr("Double-click to rename") : "")
            }

            if store.workspacePanel == .conversation,
               let branch = store.activeBranch,
               !branch.isEmpty {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 10, weight: .medium))
                    Text(branch)
                        .font(.system(size: 11, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 140)
                }
                .foregroundStyle(palette.fgMuted)
                .padding(.horizontal, 7)
                .frame(height: 20)
                .background(Color(nsColor: .quaternarySystemFill), in: Capsule())
                .layoutPriority(0.5)
                .onTapGesture(count: 2) {
                    if !isEditingTitle {
                        onRequestTitlebarZoom()
                    }
                }
            }

            if store.workspacePanel == .conversation && store.activeAgentBusy {
                Circle()
                    .fill(palette.direct)
                    .frame(width: 6, height: 6)
                    .onTapGesture(count: 2) {
                        if !isEditingTitle {
                            onRequestTitlebarZoom()
                        }
                    }
            }

            if store.workspacePanel == .conversation && !store.isDraftNewSession {
                OrbitMacToolbarWorkspaceSwitcherContainer(
                    store: store,
                    palette: palette
                )
            }
        }
        .padding(.horizontal, Self.horizontalPadding)
        .frame(height: 28)
        .fixedSize(horizontal: false, vertical: true)
        .background {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    if !isEditingTitle {
                        onRequestTitlebarZoom()
                    }
                }
        }
        .popover(isPresented: directoryPopoverBinding, arrowEdge: .bottom) {
            OrbitMacWorkspaceDirectoryPopover(store: store) {
                store.ui.isWorkspaceDirectoryOpen = false
            }
            .environment(\.orbitPalette, palette)
            .environment(\.orbitDensity, preferences.density)
        }
        .onChange(of: store.ui.isBreadcrumbRenameRequested) { _, requested in
            guard requested, (sheetHostState?.isActiveHost ?? true) else { return }
            store.ui.isBreadcrumbRenameRequested = false
            beginInlineRename(initialTitle: resolvedTitle)
        }
        .onChange(of: store.activeScope) { _, _ in
            if isEditingTitle {
                cancelInlineRename()
            }
        }
        .onChange(of: isRenameFieldFocused) { _, focused in
            if !focused && isEditingTitle {
                commitInlineRename()
            }
        }
        .environment(\.orbitPalette, palette)
    }

    private var canInlineRename: Bool {
        store.workspacePanel == .conversation
            && !store.isDraftNewSession
            && store.activeScope != nil
            && !store.isPersonalAgentSelected
    }

    private var resolvedTitle: String {
        switch store.workspacePanel {
        case .automations:
            return OrbitL10n.tr("Automations")
        case .personalAgentOverview:
            return OrbitL10n.tr("Personal Agent")
        case .conversation:
            return store.isDraftNewSession
                ? OrbitL10n.tr("New Conversation")
                : (store.activeAgent?.title.isEmpty == false ? store.activeAgent?.title ?? "Orbit" : "Orbit")
        }
    }

    private func beginInlineRename(initialTitle: String) {
        guard canInlineRename else { return }
        draftTitle = initialTitle
        isEditingTitle = true
        DispatchQueue.main.async {
            isRenameFieldFocused = true
        }
    }

    private func commitInlineRename() {
        guard isEditingTitle else { return }
        isEditingTitle = false
        isRenameFieldFocused = false
        let trimmed = draftTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed != resolvedTitle,
              let scope = store.activeScope else {
            return
        }
        store.renameConversation(hostId: scope.hostId, agentId: scope.agentId, newTitle: trimmed)
    }

    private func cancelInlineRename() {
        isEditingTitle = false
        isRenameFieldFocused = false
        draftTitle = ""
    }

    @ViewBuilder
    private func leadingIcon(palette: OrbitPalette) -> some View {
        switch store.workspacePanel {
        case .automations:
            Image(systemName: OrbitMacSidebarNavIcon.automations)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(palette.fgMuted)
                .frame(width: 16, height: 16)
        case .personalAgentOverview:
            Image(systemName: OrbitMacSidebarNavIcon.personalAgent)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(palette.fgMuted)
                .frame(width: 16, height: 16)
        case .conversation:
            if let agent = store.activeAgent {
                OrbitProviderIcon(provider: agent.provider, size: 15)
            } else if store.isDraftNewSession {
                Image(systemName: OrbitMacSidebarNavIcon.newConversation)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 16, height: 16)
            }
        }
    }
}

private struct OrbitMacToolbarWorkspaceSwitcherContainer: View {
    @Bindable var store: OrbitMacAppStore
    let palette: OrbitPalette

    var body: some View {
        let peers = store.activeWorkspacePeerConversations()
        if peers.count >= 2 {
            OrbitMacToolbarWorkspaceSwitcherStrip(
                store: store,
                peers: peers,
                palette: palette
            )
        }
    }
}

private struct OrbitMacToolbarWorkspaceSwitcherStrip: View {
    @Bindable var store: OrbitMacAppStore
    let peers: [FfiSidebarConversation]
    let palette: OrbitPalette

    var body: some View {
        let directoryChord = store.shortcuts.effectiveChord(for: .openWorkspaceDirectory).macDisplayString

        HStack(spacing: 4) {
            Rectangle()
                .fill(palette.hairline)
                .frame(width: 0.5, height: 14)
                .padding(.horizontal, 2)

            Button {
                store.ui.workspaceDirectoryFocusNonce &+= 1
                store.ui.isWorkspaceDirectoryOpen.toggle()
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "line.3.horizontal")
                        .font(.system(size: 10, weight: .semibold))
                    Text("\(peers.count)")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                }
                .foregroundStyle(hasAttentionPeer ? palette.warning : palette.fgSecondary)
                .padding(.horizontal, 7)
                .frame(height: 20)
                .background(Color(nsColor: .quaternarySystemFill), in: Capsule())
            }
            .buttonStyle(OrbitMacTactilePlainButtonStyle())
            .orbitPointingHandCursor()
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(1.5)
            .help("\(OrbitL10n.tr("Workspace Directory")) (\(directoryChord))")

            ViewThatFits(in: .horizontal) {
                inlinePeerRow(maxPeers: 3, maxPillWidth: 84)
                inlinePeerRow(maxPeers: 1, maxPillWidth: 72)
                EmptyView()
            }
            .layoutPriority(0)
        }
    }

    @ViewBuilder
    private func inlinePeerRow(maxPeers: Int, maxPillWidth: CGFloat) -> some View {
        HStack(spacing: 4) {
            ForEach(Array(peers.prefix(maxPeers)), id: \.id) { peer in
                let isSelected = store.activeScope?.hostId == peer.hostId
                    && store.activeScope?.agentId == peer.agent.agentId
                let label = OrbitMacSidebarPresentation.effectiveTitle(for: peer.agent)
                Button {
                    if NSEvent.modifierFlags.contains(.command), !isSelected {
                        store.openInspectorTab(
                            .peerSplit,
                            title: label,
                            targetId: "\(peer.hostId)::\(peer.agent.agentId)"
                        )
                    } else {
                        store.selectSession(hostId: peer.hostId, agentId: peer.agent.agentId)
                    }
                } label: {
                    HStack(spacing: 4) {
                        if let dotColor = peerSignalDotColor(for: peer, isSelected: isSelected) {
                            Circle()
                                .fill(dotColor)
                                .frame(width: 5, height: 5)
                        }
                        Text(label)
                            .font(.system(size: 11, weight: isSelected ? .semibold : .regular))
                            .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgMuted)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: maxPillWidth)
                    }
                    .padding(.horizontal, 7)
                    .frame(height: 20)
                    .background(
                        Capsule().fill(isSelected ? palette.activeRowFill : Color.clear)
                    )
                    .overlay(
                        Capsule().strokeBorder(isSelected ? palette.borderDefault : Color.clear, lineWidth: 0.5)
                    )
                }
                .buttonStyle(OrbitMacTactilePlainButtonStyle())
                .orbitPointingHandCursor()
                .help("\(label) · ⌘-Click to split")
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var hasAttentionPeer: Bool {
        peers.contains { $0.agent.isAwaitingPermission }
    }

    private func peerSignalDotColor(for peer: FfiSidebarConversation, isSelected: Bool) -> Color? {
        if peer.agent.isAwaitingPermission { return palette.warning }
        if peer.agent.statusLabel.localizedCaseInsensitiveContains("error") { return palette.danger }
        if peer.agent.isRunningOrAsync { return palette.direct }
        if !isSelected && (peer.isUnread || peer.agent.isUnread) { return palette.accentSky }
        return nil
    }
}

// MARK: - Ambient Update Available Toolbar Pill

struct OrbitMacAmbientUpdateToolbarPill: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let onInstall: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let version = store.updater.availableUpdateVersion ?? ""
        let isUpgrading: Bool = {
            if case .upgradingRemoteFleet = store.updater.status { return true }
            return false
        }()

        if !version.isEmpty {
            Button(action: onInstall) {
                HStack(spacing: 5) {
                    if isUpgrading {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.direct)
                    }
                    Text(
                        isUpgrading
                            ? OrbitL10n.tr("Updating…")
                            : OrbitL10n.fmt("Update %@", version)
                    )
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                }
                .padding(.horizontal, 9)
                .frame(height: 24)
                .background(
                    Capsule().fill(isHovered ? palette.activeRowFill : palette.subtleFill)
                )
                .overlay(
                    Capsule().strokeBorder(palette.borderDefault, lineWidth: 0.5)
                )
            }
            .buttonStyle(OrbitMacTactilePlainButtonStyle())
            .orbitPointingHandCursor(!isUpgrading)
            .disabled(isUpgrading)
            .onHover { isHovered = $0 }
            .help(OrbitL10n.tr("Upgrade remote fleet hosts and install Orbit update"))
            .environment(\.orbitPalette, palette)
        }
    }
}

// MARK: - Shell Overlay & Native SwiftUI Sheet Hosts

struct OrbitMacShellConnectionBannerHost: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        OrbitMacConnectionStatusBanner(store: store)
            .environment(\.orbitPalette, palette)
            .environment(\.orbitDensity, preferences.density)
    }
}

struct OrbitMacShellToastBannerHost: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        OrbitMacToastBannerView(store: store)
            .environment(\.orbitPalette, palette)
            .environment(\.orbitDensity, preferences.density)
    }
}

struct OrbitMacShellZoomHUDHost: View {
    @Bindable var preferences: OrbitMacWindowPreferences
    let onVisibilityChanged: (Bool) -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        OrbitMacZoomHUD(preferences: preferences, onVisibilityChanged: onVisibilityChanged)
            .environment(\.orbitPalette, palette)
            .environment(\.orbitDensity, preferences.density)
    }
}

private struct OrbitPairingQrSheetItem: Identifiable, Equatable {
    let id: String
}

struct OrbitMacWindowSheetsBridgeView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    @Bindable var hostState: OrbitMacWindowSheetHostState
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let isActive = hostState.isActiveHost

        let onboardingBinding = Binding<Bool>(
            get: { isActive && store.ui.isOnboardingPresented },
            set: { next in
                if isActive { store.ui.isOnboardingPresented = next }
            }
        )
        let archivedBinding = Binding<Bool>(
            get: { isActive && store.ui.isArchivedSheetPresented },
            set: { next in
                if isActive { store.ui.isArchivedSheetPresented = next }
            }
        )
        let worktreeHandoffBinding = Binding<OrbitMacWorktreeHandoffRequest?>(
            get: { isActive ? store.ui.worktreeHandoffRequest : nil },
            set: { next in
                if isActive { store.ui.worktreeHandoffRequest = next }
            }
        )
        let exportTranscriptBinding = Binding<OrbitMacScopedSessionSheetRequest?>(
            get: { isActive ? store.ui.exportTranscriptRequest : nil },
            set: { next in
                if isActive { store.ui.exportTranscriptRequest = next }
            }
        )
        let copyCodeBlocksBinding = Binding<OrbitMacScopedSessionSheetRequest?>(
            get: { isActive ? store.ui.copyCodeBlocksRequest : nil },
            set: { next in
                if isActive { store.ui.copyCodeBlocksRequest = next }
            }
        )
        let pairingQrBinding = Binding<OrbitPairingQrSheetItem?>(
            get: {
                guard isActive, let hostId = store.ui.pairingQrHostId else { return nil }
                return OrbitPairingQrSheetItem(id: hostId)
            },
            set: { next in
                if isActive { store.ui.pairingQrHostId = next?.id }
            }
        )

        Color.clear
            .frame(width: 1, height: 1)
            .sheet(isPresented: onboardingBinding) {
                OrbitMacOnboardingSheet(
                    store: store,
                    preferences: preferences,
                    onDismiss: { store.ui.isOnboardingPresented = false }
                )
                .environment(\.orbitPalette, palette)
                .environment(\.orbitDensity, preferences.density)
            }
            .sheet(item: worktreeHandoffBinding) { request in
                OrbitMacWorktreeHandoffSheet(
                    store: store,
                    request: request,
                    onDismiss: { store.ui.worktreeHandoffRequest = nil }
                )
                .environment(\.orbitPalette, palette)
                .environment(\.orbitDensity, preferences.density)
            }
            .sheet(item: exportTranscriptBinding) { request in
                OrbitMacExportTranscriptSheet(
                    store: store,
                    request: request,
                    onDismiss: { store.ui.exportTranscriptRequest = nil }
                )
                .environment(\.orbitPalette, palette)
                .environment(\.orbitDensity, preferences.density)
            }
            .sheet(item: copyCodeBlocksBinding) { request in
                OrbitMacCopyCodeBlocksSheet(
                    store: store,
                    request: request,
                    onDismiss: { store.ui.copyCodeBlocksRequest = nil }
                )
                .environment(\.orbitPalette, palette)
                .environment(\.orbitDensity, preferences.density)
            }
            .sheet(item: pairingQrBinding) { item in
                OrbitMacPairingQrSheet(
                    store: store,
                    hostId: item.id,
                    onDismiss: { store.ui.pairingQrHostId = nil }
                )
                .environment(\.orbitPalette, palette)
                .environment(\.orbitDensity, preferences.density)
            }
            .sheet(isPresented: archivedBinding) {
                OrbitMacArchivedConversationsSheet(
                    store: store,
                    onDismiss: { store.ui.isArchivedSheetPresented = false }
                )
                .environment(\.orbitPalette, palette)
                .environment(\.orbitDensity, preferences.density)
            }
    }
}
