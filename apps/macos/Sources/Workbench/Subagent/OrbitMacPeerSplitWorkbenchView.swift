import AppKit
import Foundation
import SwiftUI

// MARK: - Dedicated Peer Split Workbench View (Unified with Full Subagent Conversation/Approval/Attachment Capabilities)

struct OrbitMacPeerSplitWorkbenchView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let targetAgentId: String?
    var tab: OrbitSidePanelTab? = nil
    var paneSlot: Int = 0

    @State private var peerStageController = OrbitMacStageConversationController()
    @State private var pinOwnerId: String = "peer-split-\(UUID().uuidString)"
    @State private var currentlyPinnedScope: OrbitSessionScopeKey? = nil
    @State private var activeOverrideTarget: String? = nil
    @State private var isPeersPopoverOpen: Bool = false
    @Environment(\.colorScheme) private var colorScheme

    init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        targetAgentId: String? = nil,
        tab: OrbitSidePanelTab? = nil,
        paneSlot: Int = 0
    ) {
        self.store = store
        self.preferences = preferences
        self.targetAgentId = targetAgentId ?? tab?.targetId
        self.tab = tab
        self.paneSlot = paneSlot
    }

    private func resolvePeerScope() -> OrbitSessionScopeKey? {
        let tabHost = tab?.hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackHost = (tabHost?.isEmpty == false ? tabHost : nil)
            ?? store.activeInspectorScope?.hostId
            ?? store.activeScope?.hostId
            ?? store.fleet.selectedHostId
            ?? store.fleet.hosts.first?.hostId
            ?? ""
        guard let raw = (activeOverrideTarget ?? targetAgentId), !raw.isEmpty else { return nil }
        if let sep = raw.range(of: "::") {
            let h = String(raw[..<sep.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let a = String(raw[sep.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            let host = h.isEmpty ? fallbackHost : h
            return (!host.isEmpty && !a.isEmpty) ? OrbitSessionScopeKey(hostId: host, agentId: a) : nil
        }
        return !fallbackHost.isEmpty ? OrbitSessionScopeKey(hostId: fallbackHost, agentId: raw) : nil
    }

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let scopeCtx = OrbitInspectorTabScopeContext.resolve(tab: tab, paneSlot: paneSlot, store: store)
        let scope = resolvePeerScope()
        let hostDetail = scope.flatMap { store.fleet.hostDetailsById[$0.hostId] }
        let hostCard = scope.flatMap { s in store.fleet.hosts.first(where: { $0.hostId == s.hostId }) }
        let peerCard = scope.flatMap { s in
            hostDetail?.agents.first(where: { $0.agentId == s.agentId })
                ?? store.stagePool.existingStore(for: s)?.agentCard
        }
        let workspacePeers: [FfiAgentCard] = {
            let activeStoreHost = store.activeScope?.hostId ?? store.activeComposerHostId
            let activeWsFallback: String? = (scope?.hostId == activeStoreHost) ? store.activeWorkspaceId : nil
            guard let wsId = peerCard?.workspaceId ?? scopeCtx.workspaceId ?? activeWsFallback,
                  !wsId.isEmpty,
                  let agents = hostDetail?.agents else
            {
                return []
            }
            return agents
                .filter { $0.archivedAtRfc3339 == nil && $0.workspaceId == wsId && $0.parentAgentId == nil }
                .sorted { ($0.createdAtRfc3339 ?? "") < ($1.createdAtRfc3339 ?? "") }
        }()
        let currentPeerIdx = scope.flatMap { s in workspacePeers.firstIndex(where: { $0.agentId == s.agentId }) }
        let peerTitle: String = {
            if let handle = peerCard?.handle, !handle.isEmpty {
                let custom = peerCard?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return custom.isEmpty ? "@\(handle)" : "@\(handle) · \(custom)"
            }
            if let title = peerCard?.title, !title.isEmpty { return title }
            return scope?.agentId ?? OrbitL10n.tr("Mission Peer")
        }()
        let isBusy = peerCard?.isForegroundRunning ?? peerCard?.isRunning ?? false
        let isAwaiting: Bool = {
            if let scope, let st = store.stagePool.existingStore(for: scope) {
                return !st.pendingPermissions.isEmpty || !st.pendingQuestions.isEmpty || st.pendingPlanApproval != nil
            }
            return peerCard?.isAwaitingPermission ?? false
        }()
        let peerAvatarsById = OrbitSubagentAvatarRoster.assign(seeds: workspacePeers.map(\.agentId))
        let currentPeerSeed = scope?.agentId ?? peerTitle
        let currentPeerAvatarStatus = orbitPeerAvatarStatus(for: peerCard)
        let statusDotColor: Color = isAwaiting
            ? palette.warning
            : (isBusy ? palette.direct : palette.fgFaint)

        VStack(spacing: 0) {
            OrbitInspectorPaneHeader(palette: palette) {
                OrbitSubagentAvatarView(
                    seed: currentPeerSeed,
                    size: 20,
                    assetOverride: peerAvatarsById[currentPeerSeed],
                    status: currentPeerAvatarStatus,
                    showStatusBadge: currentPeerAvatarStatus.isTerminal
                )

                Button {
                    isPeersPopoverOpen.toggle()
                } label: {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(statusDotColor)
                            .frame(width: 6, height: 6)

                        if let provider = peerCard?.provider {
                            OrbitProviderIcon(provider: provider, size: 12)
                        }

                        Text(peerTitle)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)

                        if isAwaiting {
                            Text(OrbitL10n.tr("Approval"))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.warning)
                        }

                        Image(systemName: "chevron.down")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.fgFaint)
                    }
                }
                .buttonStyle(.plain)
                .popover(isPresented: $isPeersPopoverOpen, arrowEdge: .bottom) {
                    peerRosterPopover(
                        palette: palette,
                        hostId: scope?.hostId ?? "",
                        activeAgentId: scope?.agentId,
                        summary: peerCard?.taskSummary,
                        branch: peerCard?.worktreeBranch,
                        hostCard: hostCard,
                        peers: workspacePeers
                    )
                }
            } trailing: {
                if workspacePeers.count > 1, let idx = currentPeerIdx, let hostId = scope?.hostId {
                    HStack(spacing: 1) {
                        Button {
                            let prev = workspacePeers[(idx - 1 + workspacePeers.count) % workspacePeers.count]
                            activeOverrideTarget = "\(hostId)::\(prev.agentId)"
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                                .frame(width: 20, height: 22)
                        }
                        .buttonStyle(.plain)

                        Text("\(idx + 1)/\(workspacePeers.count)")
                            .font(.system(size: 11, design: .monospaced).monospacedDigit())
                            .foregroundStyle(palette.fgSecondary)

                        Button {
                            let next = workspacePeers[(idx + 1) % workspacePeers.count]
                            activeOverrideTarget = "\(hostId)::\(next.agentId)"
                        } label: {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                                .frame(width: 20, height: 22)
                        }
                        .buttonStyle(.plain)
                    }
                    .help(OrbitL10n.tr("Switch Between Mission Peers"))
                }

                if let scope, isBusy {
                    OrbitInspectorIconButton(
                        systemName: "stop.fill",
                        help: OrbitL10n.tr("Interrupt Peer"),
                        tint: palette.danger,
                        palette: palette
                    ) {
                        guard let core = store.session?.core else { return }
                        Task {
                            await OrbitCoreExecutor.shared.run(lane: .userInteractive) {
                                core.interruptAgent(hostId: scope.hostId, agentId: scope.agentId)
                            }
                        }
                    }
                }

                OrbitInspectorIconButton(
                    systemName: "rectangle.3.group",
                    help: OrbitL10n.tr("Open Mission Board"),
                    palette: palette
                ) {
                    scopeCtx.openInspectorTab(.board, title: OrbitL10n.tr("Board"), store: store)
                }

                if let scope {
                    OrbitInspectorIconButton(
                        systemName: "arrow.left.arrow.right.square",
                        help: OrbitL10n.tr("Swap with Main Stage"),
                        palette: palette
                    ) {
                        swapWithMainStage(peerScope: scope)
                    }
                }
            }

            if let scope {
                let peerStage = store.stagePool.existingStore(for: scope)
                if peerStage == nil || (peerStage?.hasLoadedStage == false && peerStage?.turns.isEmpty == true) {
                    OrbitInspectorStateView(
                        kind: .loading,
                        title: OrbitL10n.tr("Loading peer transcript…"),
                        palette: palette
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if peerStage?.turns.isEmpty == true {
                    OrbitInspectorStateView(
                        kind: .empty,
                        systemImage: "person.2",
                        title: peerTitle,
                        message: isBusy
                            ? OrbitL10n.tr("Waiting for peer output…")
                            : OrbitL10n.tr("No turns recorded yet."),
                        palette: palette
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    OrbitMacStageConversationView(
                        store: store,
                        preferences: preferences,
                        controller: peerStageController,
                        explicitScope: scope,
                        compactMode: true
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }

                OrbitMacHairline()

                OrbitScopedAgentComposerDock(
                    store: store,
                    preferences: preferences,
                    scope: scope,
                    placeholder: OrbitL10n.fmt("Message %@…", peerCard?.handle.map { "@\($0)" } ?? OrbitL10n.tr("peer")),
                    isBusy: isBusy,
                    palette: palette
                )
                .id(scope.storageKey)
            } else {
                OrbitInspectorStateView(
                    kind: .empty,
                    systemImage: "person.2",
                    title: OrbitL10n.tr("Select a mission peer to inspect live output"),
                    palette: palette
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.canvas)
        .onAppear {
            syncPinnedStageScope(scope)
        }
        .onDisappear {
            releasePinnedStageScope()
        }
        .onChange(of: scope) { _, nextScope in
            syncPinnedStageScope(nextScope)
        }
        .onChange(of: targetAgentId) { _, _ in
            activeOverrideTarget = nil
        }
        .onChange(of: tab?.id) { _, _ in
            activeOverrideTarget = nil
        }
    }

    private func syncPinnedStageScope(_ nextScope: OrbitSessionScopeKey?) {
        guard currentlyPinnedScope != nextScope else { return }
        if let old = currentlyPinnedScope {
            store.stagePool.unpin(old, owner: pinOwnerId)
        }
        currentlyPinnedScope = nextScope
        if let next = nextScope {
            let owner = pinOwnerId
            Task { @MainActor in
                await store.hydrateAuxStageStore(scope: next, pinOwner: owner)
            }
        }
    }

    private func releasePinnedStageScope() {
        if let old = currentlyPinnedScope {
            store.stagePool.unpin(old, owner: pinOwnerId)
            currentlyPinnedScope = nil
        }
    }

    @ViewBuilder
    private func peerRosterPopover(
        palette: OrbitPalette,
        hostId: String,
        activeAgentId: String?,
        summary: String?,
        branch: String?,
        hostCard: FfiHostCard?,
        peers: [FfiAgentCard]
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let hostCard, !hostCard.isLocal {
                HStack(spacing: 5) {
                    Image(systemName: "server.rack")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgMuted)
                    Text(hostCard.displayName)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                }
            }

            if let branch, !branch.isEmpty {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgMuted)
                    Text(branch)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(1)
                }
            }

            if let summary, !summary.isEmpty {
                Text(OrbitL10n.tr("Task Summary"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                Text(summary)
                    .font(.system(size: 13))
                    .foregroundStyle(palette.fgSecondary)
                    .lineLimit(4)
            }

            if !peers.isEmpty {
                let peerAvatars = OrbitSubagentAvatarRoster.assign(seeds: peers.map(\.agentId))
                if summary?.isEmpty == false || branch?.isEmpty == false {
                    OrbitMacHairline()
                }
                Text(OrbitL10n.fmt("Mission Peers (%d)", peers.count))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(peers, id: \.agentId) { peer in
                            let isCurrent = peer.agentId == activeAgentId
                            let label = peer.handle.map { "@\($0)" } ?? (peer.title.isEmpty ? peer.agentId : peer.title)
                            let peerStatus = orbitPeerAvatarStatus(for: peer)
                            Button {
                                if !hostId.isEmpty {
                                    activeOverrideTarget = "\(hostId)::\(peer.agentId)"
                                }
                                isPeersPopoverOpen = false
                            } label: {
                                HStack(spacing: 7) {
                                    OrbitSubagentAvatarView(
                                        seed: peer.agentId,
                                        size: 20,
                                        assetOverride: peerAvatars[peer.agentId],
                                        status: peerStatus,
                                        showStatusBadge: peerStatus.isTerminal
                                    )
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(label)
                                            .font(.system(size: 13, weight: isCurrent ? .semibold : .medium))
                                            .foregroundStyle(palette.fgPrimary)
                                            .lineLimit(1)
                                        HStack(spacing: 4) {
                                            OrbitProviderIcon(provider: peer.provider, size: 11)
                                            if let peerBranch = peer.worktreeBranch, !peerBranch.isEmpty {
                                                Text(peerBranch)
                                                    .font(.system(size: 11, design: .monospaced))
                                                    .foregroundStyle(palette.fgMuted)
                                                    .lineLimit(1)
                                            }
                                        }
                                    }
                                    Spacer()
                                    if isCurrent {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 11, weight: .semibold))
                                            .foregroundStyle(palette.fgPrimary)
                                    }
                                }
                                .padding(.horizontal, 6)
                                .padding(.vertical, 4)
                                .background(
                                    isCurrent ? palette.activeRowFill : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 200)
            }
        }
        .padding(10)
        .frame(width: 280)
        .background(palette.drawer)
    }

    private func swapWithMainStage(peerScope: OrbitSessionScopeKey) {
        let previousMain = store.activeScope
        let previousCard: FfiAgentCard? = previousMain.flatMap { prev in
            store.fleet.hostDetailsById[prev.hostId]?.agents.first(where: { $0.agentId == prev.agentId })
                ?? store.stagePool.existingStore(for: prev)?.agentCard
                ?? (store.activeScope == prev ? store.activeAgent : nil)
        }
        let previousCwd: String? = {
            if let cardCwd = OrbitMacAppStore.validNonHomeCwd(previousCard?.cwd) {
                return cardCwd
            }
            if previousMain != nil, previousMain == store.activeScope {
                return OrbitMacAppStore.validNonHomeCwd(store.activeCwd)
            }
            return nil
        }()
        let previousTitle: String = {
            if let handle = previousCard?.handle, !handle.isEmpty { return "@\(handle)" }
            if let title = previousCard?.title, !title.isEmpty { return title }
            return OrbitL10n.tr("Peer")
        }()

        store.selectSession(hostId: peerScope.hostId, agentId: peerScope.agentId)
        if let previousMain, previousMain != peerScope {
            store.openInspectorTab(
                .peerSplit,
                title: previousTitle,
                targetId: "\(previousMain.hostId)::\(previousMain.agentId)",
                explicitHostId: previousMain.hostId,
                explicitCwd: previousCwd
            )
        }
    }
}
