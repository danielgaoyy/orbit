import AppKit
import OrbitAppleLogic
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Accurate Left/Right Half Tab Reorder `DropDelegate` (`P1-INSP-02`, `P3-MAC-INSP-01`)

struct OrbitInspectorTabDropDelegate: DropDelegate {
    let targetTabId: String
    let tabWidth: CGFloat
    var tabWidthProvider: (() -> CGFloat)? = nil
    let payloadPrefix: String
    @Binding var draggedTabId: String?
    @Binding var dropTargetTabId: String?
    @Binding var dropInsertAfter: Bool
    let onReorder: (_ sourceId: String, _ targetId: String, _ insertAfter: Bool) -> Void

    func validateDrop(info: DropInfo) -> Bool {
        if let draggedTabId, !draggedTabId.isEmpty {
            return draggedTabId != targetTabId && info.hasItemsConforming(to: [.plainText, .utf8PlainText, .text])
        }
        return info.hasItemsConforming(to: [.plainText, .utf8PlainText, .text])
    }

    func dropEntered(info: DropInfo) {
        updateIndicator(for: info)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        updateIndicator(for: info)
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        if dropTargetTabId == targetTabId {
            dropTargetTabId = nil
        }
    }

    func performDrop(info: DropInfo) -> Bool {
        let resolvedWidth = max(24, tabWidthProvider?() ?? tabWidth)
        let insertAfter = info.location.x >= (resolvedWidth * 0.5)
        let knownSource = draggedTabId
        draggedTabId = nil
        dropTargetTabId = nil

        let providers = info.itemProviders(for: [.plainText, .utf8PlainText, .text])
        guard let provider = providers.first else {
            return false
        }

        let destId = targetTabId
        let prefix = payloadPrefix
        let callback = onReorder
        provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let raw = object as? NSString else { return }
            let text = (raw as String).trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.hasPrefix(prefix) else { return }
            let sourceId = String(text.dropFirst(prefix.count))
            guard !sourceId.isEmpty, sourceId != destId else { return }
            if let knownSource, !knownSource.isEmpty, knownSource != sourceId {
                return
            }
            Task { @MainActor in
                callback(sourceId, destId, insertAfter)
            }
        }
        return true
    }

    private func updateIndicator(for info: DropInfo) {
        if let draggedTabId, draggedTabId == targetTabId {
            if dropTargetTabId == targetTabId {
                dropTargetTabId = nil
            }
            return
        }
        let resolvedWidth = max(24, tabWidthProvider?() ?? tabWidth)
        let nextInsertAfter = info.location.x >= (resolvedWidth * 0.5)
        if dropTargetTabId != targetTabId {
            dropTargetTabId = targetTabId
        }
        if dropInsertAfter != nextInsertAfter {
            dropInsertAfter = nextInsertAfter
        }
    }
}

// MARK: - Subscription-Isolated Tab Strip Leaf Views (`P2-PERF-05`, `P3-MAC-INSP-01`)

struct OrbitInspectorCatalogMenuView: View {
    @Bindable var store: OrbitMacAppStore
    let scopeKey: String
    let hasSecondaryTab: Bool
    let palette: OrbitPalette

    private var hasWorkspaceScripts: Bool {
        let scope = OrbitInspectorTabScopeContext.resolve(tab: store.sidePanel.activeTab, store: store)
        if let wsId = scope.workspaceId, !wsId.isEmpty {
            if !store.workspaceScripts(hostId: scope.hostId, workspaceId: wsId).isEmpty {
                return true
            }
        }
        if scope.matchesActiveStoreHostAndCwd(store),
           scope.workspaceId == nil || scope.workspaceId == store.activeWorkspaceId {
            return !store.activeWorkspaceScripts.isEmpty
        }
        return false
    }

    private var catalogTabs: [(kind: OrbitSidePanelTabKind, title: String, icon: String)] {
        var list: [(kind: OrbitSidePanelTabKind, title: String, icon: String)] = [
            (.review, "Review", OrbitMacInspectorView.iconName(for: .review)),
            (.files, "Files", OrbitMacInspectorView.iconName(for: .files)),
            (.terminal, "Terminal", OrbitMacInspectorView.iconName(for: .terminal)),
            (.sideQuestion, "Side Question", OrbitMacInspectorView.iconName(for: .sideQuestion)),
            (.board, "Board", OrbitMacInspectorView.iconName(for: .board)),
            (.artifacts, "Artifacts", OrbitMacInspectorView.iconName(for: .artifacts)),
            (.browser, "Browser", OrbitMacInspectorView.iconName(for: .browser)),
            (.overview, "Overview", OrbitMacInspectorView.iconName(for: .overview)),
        ]
        if hasWorkspaceScripts {
            list.insert((.scripts, "Services", OrbitMacInspectorView.iconName(for: .scripts)), at: 5)
        }
        return list
    }

    var body: some View {
        Menu {
            let scope = OrbitInspectorTabScopeContext.resolve(tab: store.sidePanel.activeTab, store: store)
            ForEach(catalogTabs, id: \.kind) { entry in
                Button {
                    store.workbench.isLaunchpadActiveByScopeKey[scopeKey] = false
                    if entry.kind == .sideQuestion {
                        scope.openInspectorTab(
                            .sideQuestion,
                            title: "/btw",
                            threadKey: OrbitMacSidePanelLaunchpadView.allocateFreshBtwThreadKey(),
                            store: store
                        )
                    } else {
                        scope.openInspectorTab(entry.kind, title: OrbitL10n.tr(entry.title), store: store)
                    }
                } label: {
                    Label(OrbitL10n.tr(entry.title), systemImage: entry.icon)
                }
            }
            Divider()
            Button {
                _ = store.reopenLastClosedSideTab()
            } label: {
                Label(OrbitL10n.tr("Reopen Closed Tab (⌘⇧T)"), systemImage: "arrow.uturn.backward")
            }
            if hasSecondaryTab {
                Button {
                    store.sidePanel.setSplitSecondaryTab(id: nil)
                } label: {
                    Label(OrbitL10n.tr("Close Split Pane"), systemImage: "rectangle")
                }
            }
        } label: {
            Image(systemName: "chevron.down")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(palette.fgFaint)
                .frame(width: 14, height: 22)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(OrbitL10n.tr("Open Specific Workbench Tab"))
    }
}

struct OrbitInspectorTabAvatarView: View {
    @Bindable var store: OrbitMacAppStore
    let tab: OrbitSidePanelTab

    private struct ResolvedTabAvatarInfo {
        let seed: String
        let asset: OrbitSubagentAvatarAsset?
        let status: OrbitSubagentAvatarStatus
    }

    var body: some View {
        let info = resolveAvatarInfo()
        OrbitSubagentAvatarView(
            seed: info.seed,
            size: 16,
            assetOverride: info.asset,
            status: info.status,
            showStatusBadge: tab.kind == .subagent && !info.status.isActive
        )
    }

    private func resolveAvatarInfo() -> ResolvedTabAvatarInfo {
        let parsedTarget: (hostId: String?, agentId: String?) = {
            guard let raw = tab.targetId?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
                return (nil, nil)
            }
            if let range = raw.range(of: "::") {
                return (String(raw[..<range.lowerBound]), String(raw[range.upperBound...]))
            }
            return (nil, raw)
        }()

        let resolvedHostId = parsedTarget.hostId
            ?? tab.hostId
            ?? store.activeInspectorScope?.hostId
            ?? store.activeScope?.hostId
            ?? store.fleet.selectedHostId
            ?? store.fleet.hosts.first?.hostId
            ?? ""
        let targetAgentId = parsedTarget.agentId
        let providerSubId = tab.providerSubagentId?.trimmingCharacters(in: .whitespacesAndNewlines)

        if tab.kind == .subagent {
            let parentHostId = tab.parentHostId ?? tab.hostId ?? resolvedHostId
            let sameHostAsActive = !parentHostId.isEmpty && parentHostId == store.activeScope?.hostId
            let parentId = tab.parentAgentId
                ?? (sameHostAsActive ? store.activeScope?.agentId : nil)
                ?? ""
            if !parentId.isEmpty, !parentHostId.isEmpty {
                let hostsById = Dictionary(uniqueKeysWithValues: store.fleet.hosts.map { ($0.hostId, $0) })
                let insights = store.stagePool.existingStore(
                    for: OrbitSessionScopeKey(hostId: parentHostId, agentId: parentId)
                )?.insights?.subagents ?? []
                let collected = OrbitMacStageOverviewLogic.collectSubagents(
                    hostId: parentHostId,
                    parentAgentId: parentId,
                    hostDetailsById: store.fleet.hostDetailsById,
                    hostsById: hostsById,
                    insightsSubagents: insights
                )
                let assigned = OrbitMacStageOverviewLogic.assignSubagentAvatars(collected)
                if let match = collected.first(where: { item in
                    if let targetAgentId, !targetAgentId.isEmpty,
                       item.childAgentId == targetAgentId || item.rawEntryId == targetAgentId {
                        return true
                    }
                    if let providerSubId, !providerSubId.isEmpty,
                       item.providerSubagentId == providerSubId || item.rawEntryId == providerSubId {
                        return true
                    }
                    return false
                }) {
                    return ResolvedTabAvatarInfo(
                        seed: match.avatarSeed,
                        asset: assigned[match.id],
                        status: match.avatarStatus
                    )
                }
            }
        }

        if let detail = store.fleet.hostDetailsById[resolvedHostId],
           let targetAgentId, !targetAgentId.isEmpty,
           let card = detail.agents.first(where: { $0.agentId == targetAgentId }) {
            let status: OrbitSubagentAvatarStatus = {
                if card.isAwaitingPermission { return .awaitingPermission }
                if card.isForegroundRunning || card.isRunning { return .running }
                let lower = card.statusLabel.lowercased()
                if lower.contains("err") || lower.contains("fail") { return .failed }
                if lower.contains("cancel") || lower.contains("stop") { return .canceled }
                return tab.kind == .peerSplit ? .idle : .completed
            }()
            var assignedAsset: OrbitSubagentAvatarAsset? = nil
            if tab.kind == .peerSplit, !card.workspaceId.isEmpty {
                let peers = detail.agents.filter { $0.workspaceId == card.workspaceId && $0.archivedAtRfc3339 == nil }
                let computed = OrbitSubagentAvatarRoster.assign(seeds: peers.map(\.agentId))
                assignedAsset = computed[card.agentId]
            }
            return ResolvedTabAvatarInfo(seed: card.agentId, asset: assignedAsset, status: status)
        }

        let fallbackSeed = targetAgentId ?? providerSubId ?? tab.title
        return ResolvedTabAvatarInfo(
            seed: fallbackSeed,
            asset: nil,
            status: tab.kind == .peerSplit ? .idle : .completed
        )
    }
}

struct OrbitInspectorTabDirtyDotView: View {
    @Bindable var store: OrbitMacAppStore
    let tab: OrbitSidePanelTab
    let isUnseen: Bool
    let palette: OrbitPalette

    private var isDirty: Bool {
        guard tab.kind == .fileViewer,
              let keys = OrbitMacInspectorView.dirtyFileCacheKeys(for: tab, store: store) else {
            return false
        }
        if store.ui.hasDirtyFileDraft(forKey: keys.rawKey) {
            return true
        }
        if let normKey = keys.normKey, store.ui.hasDirtyFileDraft(forKey: normKey) {
            return true
        }
        return false
    }

    var body: some View {
        if isDirty {
            Circle()
                .fill(palette.warning)
                .frame(width: 6, height: 6)
                .help(OrbitL10n.tr("Unsaved changes"))
        } else {
            OrbitInspectorTabLiveDot(
                store: store,
                tab: tab,
                isUnseen: isUnseen,
                palette: palette
            )
        }
    }
}

struct OrbitMiddleClickCatcher: NSViewRepresentable {
    let onMiddleClick: () -> Void

    func makeNSView(context: Context) -> MiddleClickNSView {
        let view = MiddleClickNSView()
        view.onMiddleClick = onMiddleClick
        return view
    }

    func updateNSView(_ nsView: MiddleClickNSView, context: Context) {
        nsView.onMiddleClick = onMiddleClick
    }

    final class MiddleClickNSView: NSView {
        var onMiddleClick: (() -> Void)?

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent,
                  event.type == .otherMouseDown || event.type == .otherMouseUp else {
                return nil
            }
            return super.hitTest(point)
        }

        override func otherMouseDown(with event: NSEvent) {
            if event.buttonNumber != 2 {
                super.otherMouseDown(with: event)
            }
        }

        override func otherMouseUp(with event: NSEvent) {
            if event.buttonNumber == 2 {
                onMiddleClick?()
            } else {
                super.otherMouseUp(with: event)
            }
        }
    }
}

struct OrbitInspectorArtifactCountPill: View {
    @Bindable var store: OrbitMacAppStore
    let tab: OrbitSidePanelTab
    let palette: OrbitPalette

    var body: some View {
        let scope = OrbitInspectorTabScopeContext.resolve(tab: tab, store: store)
        let count = store.artifacts(hostId: scope.hostId, workspaceId: scope.workspaceId).count
        if count > 0 {
            Text("\(count)")
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(palette.fgMuted)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(palette.subtleFill, in: Capsule())
        }
    }
}

struct OrbitInspectorTabLiveDot: View {
    @Bindable var store: OrbitMacAppStore
    let tab: OrbitSidePanelTab
    let isUnseen: Bool
    let palette: OrbitPalette

    var body: some View {
        let scope = OrbitInspectorTabScopeContext.resolve(tab: tab, store: store)
        let isStreaming: Bool = {
            switch tab.kind {
            case .sideQuestion:
                let tk = tab.threadKey ?? "default"
                let key = store.sideQuestionStorageKey(hostId: scope.hostId, agentId: scope.agentId, threadKey: tk)
                return store.ui.sideQuestionStreamingByThreadKey[key] == true
            case .scripts:
                if let wsId = scope.workspaceId, !wsId.isEmpty {
                    let scripts = store.workspaceScripts(hostId: scope.hostId, workspaceId: wsId)
                    if !scripts.isEmpty {
                        return scripts.contains(where: { $0.status == .running })
                    }
                }
                if scope.matchesActiveStoreHostAndCwd(store),
                   scope.workspaceId == nil || scope.workspaceId == store.activeWorkspaceId {
                    return store.activeWorkspaceScripts.contains(where: { $0.status == .running })
                }
                return false
            default:
                return false
            }
        }()

        if isStreaming {
            Circle()
                .fill(palette.direct)
                .frame(width: 6, height: 6)
        } else if isUnseen {
            Circle()
                .fill(palette.accentSky)
                .frame(width: 6, height: 6)
        }
    }
}

struct OrbitOverviewHoverButton<Label: View>: View {
    let cornerRadius: CGFloat
    let palette: OrbitPalette
    let action: () -> Void
    @ViewBuilder let label: () -> Label

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            label()
                .background(
                    isHovered ? palette.subtleFill : palette.elevated,
                    in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(isHovered ? palette.borderStrong : palette.hairline, lineWidth: 0.5)
                )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

struct OrbitInspectorCompactTabPill<Content: View>: View {
    let isSelected: Bool
    let isSplit: Bool
    let isPinned: Bool
    let palette: OrbitPalette
    @ViewBuilder let content: (_ isHovered: Bool) -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered: Bool = false

    var body: some View {
        content(isHovered)
            .padding(.leading, 8)
            .padding(.trailing, isPinned ? 8 : 6)
            .frame(height: 24)
            .background(
                isSelected ? palette.elevated : (isHovered ? palette.subtleFill : Color.clear),
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(
                        isSelected
                            ? palette.hairline
                            : (isSplit ? palette.borderStrong : Color.clear),
                        lineWidth: 0.5
                    )
            )
            .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isHovered)
            .onHover { hovering in
                isHovered = hovering
            }
    }
}
