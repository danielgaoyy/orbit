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
    @State private var isDirectoryPopoverPresented = false
    @FocusState private var isRenameFieldFocused: Bool

    private static let workspaceDirectorySlot = "workspaceDirectory"

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let title = resolvedTitle
        let directoryPopoverBinding = Binding<Bool>(
            get: { isDirectoryPopoverPresented },
            set: { next in
                isDirectoryPopoverPresented = next
                if !next {
                    let owned = sheetHostState?.ownsSlot(Self.workspaceDirectorySlot) ?? true
                    sheetHostState?.releaseSlot(Self.workspaceDirectorySlot)
                    if owned {
                        store.ui.isWorkspaceDirectoryOpen = false
                    }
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
                isDirectoryPopoverPresented = false
                sheetHostState?.releaseSlot(Self.workspaceDirectorySlot)
                store.ui.isWorkspaceDirectoryOpen = false
            }
            .environment(\.orbitPalette, palette)
            .environment(\.orbitDensity, preferences.density)
        }
        .onChange(of: store.ui.isWorkspaceDirectoryOpen, initial: true) { _, _ in
            syncWorkspaceDirectoryPopover()
        }
        .onChange(of: sheetHostState?.isActiveHost ?? true, initial: true) { _, _ in
            syncWorkspaceDirectoryPopover()
        }
        .onDisappear {
            if isDirectoryPopoverPresented {
                isDirectoryPopoverPresented = false
                sheetHostState?.releaseSlot(Self.workspaceDirectorySlot)
            }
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

    private func syncWorkspaceDirectoryPopover() {
        guard store.ui.isWorkspaceDirectoryOpen else {
            if isDirectoryPopoverPresented {
                isDirectoryPopoverPresented = false
                sheetHostState?.releaseSlot(Self.workspaceDirectorySlot)
            }
            return
        }
        if let sheetHostState {
            guard sheetHostState.claimSlotIfAvailable(Self.workspaceDirectorySlot) else { return }
        }
        if !isDirectoryPopoverPresented {
            isDirectoryPopoverPresented = true
        }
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
    private static let onboardingSlot = "onboarding"
    private static let archivedSlot = "archived"
    private static let worktreeHandoffSlot = "worktreeHandoff"
    private static let exportTranscriptSlot = "exportTranscript"
    private static let copyCodeBlocksSlot = "copyCodeBlocks"
    private static let pairingQrSlot = "pairingQr"

    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    @Bindable var hostState: OrbitMacWindowSheetHostState
    @Environment(\.colorScheme) private var colorScheme

    @State private var presentedOnboarding = false
    @State private var presentedArchived = false
    @State private var presentedWorktreeHandoff: OrbitMacWorktreeHandoffRequest?
    @State private var presentedExportTranscript: OrbitMacScopedSessionSheetRequest?
    @State private var presentedCopyCodeBlocks: OrbitMacScopedSessionSheetRequest?
    @State private var presentedPairingQr: OrbitPairingQrSheetItem?

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)

        let onboardingBinding = Binding<Bool>(
            get: { presentedOnboarding },
            set: { next in
                presentedOnboarding = next
                if !next {
                    let owned = hostState.ownsSlot(Self.onboardingSlot)
                    hostState.releaseSlot(Self.onboardingSlot)
                    if owned { store.ui.isOnboardingPresented = false }
                }
            }
        )
        let archivedBinding = Binding<Bool>(
            get: { presentedArchived },
            set: { next in
                presentedArchived = next
                if !next {
                    let owned = hostState.ownsSlot(Self.archivedSlot)
                    hostState.releaseSlot(Self.archivedSlot)
                    if owned { store.ui.isArchivedSheetPresented = false }
                }
            }
        )
        let worktreeHandoffBinding = Binding<OrbitMacWorktreeHandoffRequest?>(
            get: { presentedWorktreeHandoff },
            set: { next in
                presentedWorktreeHandoff = next
                if next == nil {
                    let owned = hostState.ownsSlot(Self.worktreeHandoffSlot)
                    hostState.releaseSlot(Self.worktreeHandoffSlot)
                    if owned { store.ui.worktreeHandoffRequest = nil }
                }
            }
        )
        let exportTranscriptBinding = Binding<OrbitMacScopedSessionSheetRequest?>(
            get: { presentedExportTranscript },
            set: { next in
                presentedExportTranscript = next
                if next == nil {
                    let owned = hostState.ownsSlot(Self.exportTranscriptSlot)
                    hostState.releaseSlot(Self.exportTranscriptSlot)
                    if owned { store.ui.exportTranscriptRequest = nil }
                }
            }
        )
        let copyCodeBlocksBinding = Binding<OrbitMacScopedSessionSheetRequest?>(
            get: { presentedCopyCodeBlocks },
            set: { next in
                presentedCopyCodeBlocks = next
                if next == nil {
                    let owned = hostState.ownsSlot(Self.copyCodeBlocksSlot)
                    hostState.releaseSlot(Self.copyCodeBlocksSlot)
                    if owned { store.ui.copyCodeBlocksRequest = nil }
                }
            }
        )
        let pairingQrBinding = Binding<OrbitPairingQrSheetItem?>(
            get: { presentedPairingQr },
            set: { next in
                presentedPairingQr = next
                if next == nil {
                    let owned = hostState.ownsSlot(Self.pairingQrSlot)
                    hostState.releaseSlot(Self.pairingQrSlot)
                    if owned { store.ui.pairingQrHostId = nil }
                }
            }
        )

        Color.clear
            .frame(width: 1, height: 1)
            .onChange(of: hostState.isActiveHost, initial: true) { _, _ in
                syncAllSheets()
            }
            .onChange(of: store.ui.isOnboardingPresented, initial: true) { _, _ in
                syncOnboardingSheet()
            }
            .onChange(of: store.ui.isArchivedSheetPresented, initial: true) { _, _ in
                syncArchivedSheet()
            }
            .onChange(of: store.ui.worktreeHandoffRequest, initial: true) { _, _ in
                syncWorktreeHandoffSheet()
            }
            .onChange(of: store.ui.exportTranscriptRequest, initial: true) { _, _ in
                syncExportTranscriptSheet()
            }
            .onChange(of: store.ui.copyCodeBlocksRequest, initial: true) { _, _ in
                syncCopyCodeBlocksSheet()
            }
            .onChange(of: store.ui.pairingQrHostId, initial: true) { _, _ in
                syncPairingQrSheet()
            }
            .onDisappear {
                presentedOnboarding = false
                presentedArchived = false
                presentedWorktreeHandoff = nil
                presentedExportTranscript = nil
                presentedCopyCodeBlocks = nil
                presentedPairingQr = nil
                hostState.releaseAllSlots()
            }
            .sheet(isPresented: onboardingBinding) {
                OrbitMacOnboardingSheet(
                    store: store,
                    preferences: preferences,
                    onDismiss: {
                        presentedOnboarding = false
                        hostState.releaseSlot(Self.onboardingSlot)
                        store.ui.isOnboardingPresented = false
                    }
                )
                .environment(\.orbitPalette, palette)
                .environment(\.orbitDensity, preferences.density)
            }
            .sheet(item: worktreeHandoffBinding) { request in
                OrbitMacWorktreeHandoffSheet(
                    store: store,
                    request: request,
                    onDismiss: {
                        presentedWorktreeHandoff = nil
                        hostState.releaseSlot(Self.worktreeHandoffSlot)
                        store.ui.worktreeHandoffRequest = nil
                    }
                )
                .environment(\.orbitPalette, palette)
                .environment(\.orbitDensity, preferences.density)
            }
            .sheet(item: exportTranscriptBinding) { request in
                OrbitMacExportTranscriptSheet(
                    store: store,
                    request: request,
                    onDismiss: {
                        presentedExportTranscript = nil
                        hostState.releaseSlot(Self.exportTranscriptSlot)
                        store.ui.exportTranscriptRequest = nil
                    }
                )
                .environment(\.orbitPalette, palette)
                .environment(\.orbitDensity, preferences.density)
            }
            .sheet(item: copyCodeBlocksBinding) { request in
                OrbitMacCopyCodeBlocksSheet(
                    store: store,
                    request: request,
                    onDismiss: {
                        presentedCopyCodeBlocks = nil
                        hostState.releaseSlot(Self.copyCodeBlocksSlot)
                        store.ui.copyCodeBlocksRequest = nil
                    }
                )
                .environment(\.orbitPalette, palette)
                .environment(\.orbitDensity, preferences.density)
            }
            .sheet(item: pairingQrBinding) { item in
                OrbitMacPairingQrSheet(
                    store: store,
                    hostId: item.id,
                    onDismiss: {
                        presentedPairingQr = nil
                        hostState.releaseSlot(Self.pairingQrSlot)
                        store.ui.pairingQrHostId = nil
                    }
                )
                .environment(\.orbitPalette, palette)
                .environment(\.orbitDensity, preferences.density)
            }
            .sheet(isPresented: archivedBinding) {
                OrbitMacArchivedConversationsSheet(
                    store: store,
                    onDismiss: {
                        presentedArchived = false
                        hostState.releaseSlot(Self.archivedSlot)
                        store.ui.isArchivedSheetPresented = false
                    }
                )
                .environment(\.orbitPalette, palette)
                .environment(\.orbitDensity, preferences.density)
            }
    }

    private func syncAllSheets() {
        syncOnboardingSheet()
        syncArchivedSheet()
        syncWorktreeHandoffSheet()
        syncExportTranscriptSheet()
        syncCopyCodeBlocksSheet()
        syncPairingQrSheet()
    }

    private func syncOnboardingSheet() {
        guard store.ui.isOnboardingPresented else {
            if presentedOnboarding {
                presentedOnboarding = false
                hostState.releaseSlot(Self.onboardingSlot)
            }
            return
        }
        guard hostState.claimSlotIfAvailable(Self.onboardingSlot) else { return }
        if !presentedOnboarding { presentedOnboarding = true }
    }

    private func syncArchivedSheet() {
        guard store.ui.isArchivedSheetPresented else {
            if presentedArchived {
                presentedArchived = false
                hostState.releaseSlot(Self.archivedSlot)
            }
            return
        }
        guard hostState.claimSlotIfAvailable(Self.archivedSlot) else { return }
        if !presentedArchived { presentedArchived = true }
    }

    private func syncWorktreeHandoffSheet() {
        guard let request = store.ui.worktreeHandoffRequest else {
            if presentedWorktreeHandoff != nil {
                presentedWorktreeHandoff = nil
                hostState.releaseSlot(Self.worktreeHandoffSlot)
            }
            return
        }
        guard hostState.claimSlotIfAvailable(Self.worktreeHandoffSlot) else { return }
        if presentedWorktreeHandoff != request { presentedWorktreeHandoff = request }
    }

    private func syncExportTranscriptSheet() {
        guard let request = store.ui.exportTranscriptRequest else {
            if presentedExportTranscript != nil {
                presentedExportTranscript = nil
                hostState.releaseSlot(Self.exportTranscriptSlot)
            }
            return
        }
        guard hostState.claimSlotIfAvailable(Self.exportTranscriptSlot) else { return }
        if presentedExportTranscript != request { presentedExportTranscript = request }
    }

    private func syncCopyCodeBlocksSheet() {
        guard let request = store.ui.copyCodeBlocksRequest else {
            if presentedCopyCodeBlocks != nil {
                presentedCopyCodeBlocks = nil
                hostState.releaseSlot(Self.copyCodeBlocksSlot)
            }
            return
        }
        guard hostState.claimSlotIfAvailable(Self.copyCodeBlocksSlot) else { return }
        if presentedCopyCodeBlocks != request { presentedCopyCodeBlocks = request }
    }

    private func syncPairingQrSheet() {
        guard let hostId = store.ui.pairingQrHostId else {
            if presentedPairingQr != nil {
                presentedPairingQr = nil
                hostState.releaseSlot(Self.pairingQrSlot)
            }
            return
        }
        guard hostState.claimSlotIfAvailable(Self.pairingQrSlot) else { return }
        let item = OrbitPairingQrSheetItem(id: hostId)
        if presentedPairingQr != item { presentedPairingQr = item }
    }
}
