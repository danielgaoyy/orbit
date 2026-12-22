import AppKit
import Foundation
import SwiftUI

// MARK: - Dedicated Peer Split Workbench View (Unified Conversation Surface + Floating Composer, Zero Redundant Header)

struct OrbitMacPeerSplitWorkbenchView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let targetAgentId: String?
    var tab: OrbitSidePanelTab? = nil
    var paneSlot: Int = 0

    @State private var peerStageController = OrbitMacStageConversationController()
    @State private var pinOwnerId: String = "peer-split-\(UUID().uuidString)"
    @State private var currentlyPinnedScope: OrbitSessionScopeKey? = nil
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
        guard let raw = targetAgentId, !raw.isEmpty else { return nil }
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
        let scope = resolvePeerScope()
        let hostDetail = scope.flatMap { store.fleet.hostDetailsById[$0.hostId] }
        let peerCard = scope.flatMap { s in
            hostDetail?.agents.first(where: { $0.agentId == s.agentId })
                ?? store.stagePool.existingStore(for: s)?.agentCard
        }
        let peerTitle: String = {
            if let handle = peerCard?.handle, !handle.isEmpty {
                let custom = peerCard?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return custom.isEmpty ? "@\(handle)" : "@\(handle) · \(custom)"
            }
            if let title = peerCard?.title, !title.isEmpty { return title }
            return scope?.agentId ?? OrbitL10n.tr("Mission Peer")
        }()
        let isBusy = peerCard?.isForegroundRunning ?? peerCard?.isRunning ?? false

        Group {
            if let scope {
                let peerStage = store.stagePool.existingStore(for: scope)
                let isLoadingStage = peerStage == nil
                    || (peerStage?.hasLoadedStage == false && peerStage?.turns.isEmpty == true)
                let showsEmptyOverlay = isLoadingStage || (peerStage?.turns.isEmpty == true)

                OrbitMacManagedConversationSurface(
                    store: store,
                    preferences: preferences,
                    controller: peerStageController,
                    scope: scope,
                    showsEmptyOverlay: showsEmptyOverlay
                ) {
                    if isLoadingStage {
                        OrbitInspectorStateView(
                            kind: .loading,
                            title: OrbitL10n.tr("Loading peer transcript…"),
                            palette: palette
                        )
                    } else {
                        OrbitInspectorStateView(
                            kind: .empty,
                            systemImage: "person.2",
                            title: peerTitle,
                            message: isBusy
                                ? OrbitL10n.tr("Waiting for peer output…")
                                : OrbitL10n.tr("No turns recorded yet."),
                            palette: palette
                        )
                    }
                } bottomDock: {
                    OrbitScopedAgentComposerDock(
                        store: store,
                        preferences: preferences,
                        scope: scope,
                        placeholder: OrbitL10n.fmt("Message %@…", peerCard?.handle.map { "@\($0)" } ?? OrbitL10n.tr("peer")),
                        isBusy: isBusy,
                        palette: palette
                    )
                    .id(scope.storageKey)
                }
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
}
