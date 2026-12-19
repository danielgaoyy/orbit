import AppKit
import Foundation
import ImageIO
import Observation
import OrbitAppleLogic
import SwiftUI
import UniformTypeIdentifiers
import WebKit

// MARK: - Shared Off-Main Async Markdown Preview Helper (Zero Main-Thread FFI)

private struct OrbitAsyncMarkdownPreviewView: View {
    let markdown: String
    let density: OrbitPlatformDensity
    let compact: Bool
    let store: OrbitMacAppStore
    var cacheKey: String = ""

    @State private var parsedBlocks: [FfiRichBlock] = []
    @State private var lastParsedKey: String = ""
    @State private var router: OrbitMacStageActionRouter

    init(
        markdown: String,
        density: OrbitPlatformDensity,
        compact: Bool = true,
        store: OrbitMacAppStore,
        cacheKey: String = ""
    ) {
        self.markdown = markdown
        self.density = density
        self.compact = compact
        self.store = store
        self.cacheKey = cacheKey
        self._router = State(initialValue: Self.makeRouter(store: store))
    }

    var body: some View {
        let taskKey = cacheKey.isEmpty ? "\(markdown.utf8.count)::\(markdown.hashValue)" : cacheKey
        OrbitMacStageMarkdownView(
            blocks: parsedBlocks,
            fallbackText: markdown,
            density: density,
            compact: compact,
            highlightQuery: "",
            router: router
        )
        .task(id: taskKey) {
            guard taskKey != lastParsedKey else { return }
            let raw = markdown
            guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                parsedBlocks = []
                lastParsedKey = taskKey
                return
            }
            let blocks: [FfiRichBlock] = await OrbitCoreExecutor.shared.run(lane: .utility) {
                parseMarkdownPreview(markdown: raw, streaming: false)
            }
            guard !Task.isCancelled else { return }
            parsedBlocks = blocks
            lastParsedKey = taskKey
        }
    }

    private static func makeRouter(store: OrbitMacAppStore) -> OrbitMacStageActionRouter {
        OrbitMacStageActionRouter(
            onOpenFile: { path in
                store.openInspectorTab(.fileViewer, title: OrbitPathLogic.basename(path), targetId: path)
            },
            onOpenDiff: { path in
                store.openInspectorTab(.review, title: OrbitL10n.tr("Review"), targetId: path)
            },
            onOpenSubagent: { hostId, agentId in
                store.openInspectorTab(.subagent, title: OrbitL10n.tr("Subagent"), targetId: "\(hostId)::\(agentId)")
            },
            onOpenLink: { raw in
                if let url = URL(string: raw), OrbitSandboxedWebPolicy.isAllowedNavigationURL(url, isInlineHtmlMode: false) {
                    NSWorkspace.shared.open(url)
                }
            },
            store: store,
            onOpenBrowser: { raw in
                store.openInspectorTab(.browser, title: OrbitL10n.tr("Browser"), targetId: raw)
            }
        )
    }
}

@MainActor
private func orbitAppendTextToComposer(_ text: String, store: OrbitMacAppStore, toastMessage: String? = nil) {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    if store.composer.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        store.composer.text = trimmed
    } else {
        store.composer.text = "\(store.composer.text)\n\n\(trimmed)"
    }
    store.scheduleComposerDraftPersist()
    if let toastMessage {
        store.showToast(toastMessage, style: .success)
    }
}

private func orbitFormatByteSize(_ bytes: UInt64) -> String {
    if bytes < 1024 { return "\(bytes) B" }
    if bytes < 1024 * 1024 {
        return String(format: "%.1f KB", Double(bytes) / 1024.0)
    }
    return String(format: "%.1f MB", Double(bytes) / (1024.0 * 1024.0))
}

// MARK: - 1. Upgraded Subagent Workbench View (Lineage, Sibling < 1/N >, Provider-Native, Decisions Deck, Stop, MiniComposer)

private struct OrbitSubagentCrewEntry: Identifiable, Equatable {
    let id: String
    let hostId: String
    let managedAgentId: String?
    let providerSubagentId: String?
    let parentAgentId: String?
    let title: String
    let subtitle: String?
    let provider: FfiProviderKind?
    let isRunning: Bool
    let isAwaitingPermission: Bool
    let isFailed: Bool
    let isCanceled: Bool
    let avatarSlug: String?
    let worktreeBranch: String?

    var avatarSeed: String {
        if let managed = managedAgentId, !managed.isEmpty { return managed }
        if let providerSub = providerSubagentId, !providerSub.isEmpty { return providerSub }
        return id
    }

    var avatarStatus: OrbitSubagentAvatarStatus {
        if isAwaitingPermission { return .awaitingPermission }
        if isRunning { return .running }
        if isFailed { return .failed }
        if isCanceled { return .canceled }
        return .completed
    }
}

private func orbitPeerAvatarStatus(for card: FfiAgentCard?) -> OrbitSubagentAvatarStatus {
    guard let card else { return .idle }
    if card.isAwaitingPermission { return .awaitingPermission }
    if card.isForegroundRunning || card.isRunning { return .running }
    let lower = card.statusLabel.lowercased()
    if lower.contains("err") || lower.contains("fail") { return .failed }
    if lower.contains("cancel") || lower.contains("stop") { return .canceled }
    return .idle
}

struct OrbitMacSubagentWorkbenchView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let targetAgentId: String?
    var providerSubagentId: String? = nil
    var parentAgentId: String? = nil

    @State private var subagentStageController = OrbitMacStageConversationController()
    @State private var pinOwnerId: String = "subagent-\(UUID().uuidString)"
    @State private var activeOverrideTarget: String? = nil
    @State private var activeOverrideProviderSubagentId: String? = nil
    @State private var activeOverrideParentAgentId: String? = nil
    @State private var isLineagePopoverOpen: Bool = false
    @State private var providerTurns: [FfiStageTurn] = []
    @State private var isLoadingProviderTurns: Bool = false
    @State private var providerRouter: OrbitMacStageActionRouter

    @Environment(\.colorScheme) private var colorScheme

    init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        targetAgentId: String?,
        providerSubagentId: String? = nil,
        parentAgentId: String? = nil
    ) {
        self.store = store
        self.preferences = preferences
        self.targetAgentId = targetAgentId
        self.providerSubagentId = providerSubagentId
        self.parentAgentId = parentAgentId
        self._providerRouter = State(initialValue: OrbitMacStageActionRouter(
            onOpenFile: { path in
                store.openInspectorTab(.fileViewer, title: OrbitPathLogic.basename(path), targetId: path)
            },
            onOpenDiff: { path in
                store.openInspectorTab(.review, title: OrbitL10n.tr("Review"), targetId: path)
            },
            onOpenLink: { raw in
                if let url = URL(string: raw), OrbitSandboxedWebPolicy.isAllowedNavigationURL(url, isInlineHtmlMode: false) {
                    NSWorkspace.shared.open(url)
                }
            },
            store: store
        ))
    }

    /// Preserves canonical `"hostId::agentId"` target parsing contract.
    private func resolveTargetScope(rawTarget: String?) -> (hostId: String, agentId: String) {
        let fallbackHost = store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId ?? ""
        guard let raw = rawTarget, !raw.isEmpty else {
            return (fallbackHost, "")
        }
        if let separatorRange = raw.range(of: "::") {
            let parsedHost = String(raw[..<separatorRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let parsedAgent = String(raw[separatorRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            return (parsedHost.isEmpty ? fallbackHost : parsedHost, parsedAgent)
        }
        return (fallbackHost, raw)
    }

    private func resolveEffectiveSelection() -> (
        hostId: String,
        managedAgentId: String?,
        providerSubagentId: String?,
        parentAgentId: String?,
        managedCard: FfiAgentCard?,
        providerDescriptor: FfiProviderSubagentDescriptor?
    ) {
        let rawTarget = activeOverrideTarget ?? targetAgentId
        let parsed = resolveTargetScope(rawTarget: rawTarget)
        let hostId = parsed.hostId
        let hostDetail = store.fleet.hostDetailsById[hostId]

        let explicitProvId = activeOverrideProviderSubagentId ?? providerSubagentId
        let explicitParentId = activeOverrideParentAgentId ?? parentAgentId

        // 1. Explicit provider-native subagent descriptor
        if let provId = explicitProvId, !provId.isEmpty {
            let resolvedParent = explicitParentId ?? store.activeScope?.agentId ?? parsed.agentId
            let descriptor = hostDetail?.providerSubagents[resolvedParent]?.first(where: { $0.subagentId == provId })
                ?? hostDetail?.providerSubagents.values.flatMap({ $0 }).first(where: { $0.subagentId == provId })
            return (
                hostId,
                nil,
                provId,
                descriptor?.parentAgentId ?? resolvedParent,
                nil,
                descriptor
            )
        }

        // 2. Managed Orbit agent card
        let candidateId = parsed.agentId
        if !candidateId.isEmpty,
           let card = hostDetail?.agents.first(where: { $0.agentId == candidateId })
                ?? hostDetail?.archivedAgents.first(where: { $0.agentId == candidateId }) {
            return (hostId, card.agentId, nil, card.parentAgentId, card, nil)
        }

        // 3. Fallback: check if `candidateId` matches a provider-native subagent descriptor on this host
        if !candidateId.isEmpty, let detail = hostDetail {
            for (pId, list) in detail.providerSubagents {
                if let desc = list.first(where: { $0.subagentId == candidateId }) {
                    return (hostId, nil, desc.subagentId, pId, nil, desc)
                }
            }
        }

        // 4. Managed scope fallback (may still be hydrating)
        return (hostId, candidateId.isEmpty ? nil : candidateId, nil, explicitParentId, nil, nil)
    }

    private func siblingCrew(hostId: String, parentId: String?) -> [OrbitSubagentCrewEntry] {
        guard let parentId, !parentId.isEmpty, let detail = store.fleet.hostDetailsById[hostId] else {
            return []
        }
        let parentInsights = store.stagePool.existingStore(
            for: OrbitSessionScopeKey(hostId: hostId, agentId: parentId)
        )?.insights?.subagents ?? []
        var slugById: [String: String] = [:]
        for entry in parentInsights {
            guard let slug = entry.avatarSlug, !slug.isEmpty else { continue }
            if let cid = entry.childAgentId, !cid.isEmpty { slugById[cid] = slug }
            if let pid = entry.providerSubagentId, !pid.isEmpty { slugById[pid] = slug }
            slugById[entry.id] = slug
        }

        var items: [OrbitSubagentCrewEntry] = []
        let managedSiblings = detail.agents
            .filter { $0.archivedAtRfc3339 == nil && $0.parentAgentId == parentId }
            .sorted { ($0.createdAtRfc3339 ?? "") < ($1.createdAtRfc3339 ?? "") }
        for card in managedSiblings {
            let title = !card.title.isEmpty ? card.title : (card.handle.map { "@\($0)" } ?? card.agentId)
            let statusLower = card.statusLabel.lowercased()
            items.append(
                OrbitSubagentCrewEntry(
                    id: "managed::\(card.agentId)",
                    hostId: hostId,
                    managedAgentId: card.agentId,
                    providerSubagentId: nil,
                    parentAgentId: parentId,
                    title: title,
                    subtitle: card.taskSummary ?? card.model,
                    provider: card.provider,
                    isRunning: card.isForegroundRunning || card.isRunning,
                    isAwaitingPermission: card.isAwaitingPermission,
                    isFailed: statusLower.contains("err") || statusLower.contains("fail"),
                    isCanceled: statusLower.contains("cancel") || statusLower.contains("stop"),
                    avatarSlug: slugById[card.agentId],
                    worktreeBranch: card.worktreeBranch
                )
            )
        }

        if let providerList = detail.providerSubagents[parentId] {
            for desc in providerList.sorted(by: { $0.createdAtRfc3339 < $1.createdAtRfc3339 }) {
                items.append(
                    OrbitSubagentCrewEntry(
                        id: "provider::\(desc.subagentId)",
                        hostId: hostId,
                        managedAgentId: nil,
                        providerSubagentId: desc.subagentId,
                        parentAgentId: desc.parentAgentId,
                        title: desc.title.isEmpty ? desc.subagentId : desc.title,
                        subtitle: desc.subtitle,
                        provider: detail.agents.first(where: { $0.agentId == parentId })?.provider,
                        isRunning: desc.status == .running,
                        isAwaitingPermission: false,
                        isFailed: desc.status == .failed,
                        isCanceled: desc.status == .canceled,
                        avatarSlug: slugById[desc.subagentId],
                        worktreeBranch: nil
                    )
                )
            }
        }
        return items
    }

    private func ancestorLineage(hostId: String, startingParentId: String?) -> [FfiAgentCard] {
        guard let detail = store.fleet.hostDetailsById[hostId] else { return [] }
        var chain: [FfiAgentCard] = []
        var visited = Set<String>()
        var cursor = startingParentId
        while let current = cursor, !current.isEmpty, visited.insert(current).inserted, chain.count < 8 {
            if let card = detail.agents.first(where: { $0.agentId == current }) {
                chain.append(card)
                cursor = card.parentAgentId
            } else {
                break
            }
        }
        return chain.reversed()
    }

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let selection = resolveEffectiveSelection()
        let hostId = selection.hostId
        let managedScope: OrbitSessionScopeKey? = {
            guard let agentId = selection.managedAgentId, !hostId.isEmpty, !agentId.isEmpty else { return nil }
            return OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
        }()
        let crew = siblingCrew(hostId: hostId, parentId: selection.parentAgentId)
        let currentCrewIndex: Int? = {
            if let provId = selection.providerSubagentId {
                return crew.firstIndex(where: { $0.providerSubagentId == provId })
            }
            if let aid = selection.managedAgentId {
                return crew.firstIndex(where: { $0.managedAgentId == aid })
            }
            return nil
        }()
        let lineage = ancestorLineage(hostId: hostId, startingParentId: selection.parentAgentId)
        let displayTitle: String = {
            if let card = selection.managedCard {
                if !card.title.isEmpty { return card.title }
                if let handle = card.handle, !handle.isEmpty { return "@\(handle)" }
                return card.agentId
            }
            if let desc = selection.providerDescriptor {
                return desc.title.isEmpty ? desc.subagentId : desc.title
            }
            if let aid = selection.managedAgentId, !aid.isEmpty { return aid }
            if let pid = selection.providerSubagentId, !pid.isEmpty { return pid }
            return OrbitL10n.tr("Subagent")
        }()
        let isRunning: Bool = selection.managedCard?.isForegroundRunning
            ?? selection.managedCard?.isRunning
            ?? (selection.providerDescriptor?.status == .running)
        let isAwaiting: Bool = {
            if let scope = managedScope, let st = store.stagePool.existingStore(for: scope) {
                return !st.pendingPermissions.isEmpty || !st.pendingQuestions.isEmpty || st.pendingPlanApproval != nil
            }
            return selection.managedCard?.isAwaitingPermission ?? false
        }()
        let isFailed: Bool = {
            if let desc = selection.providerDescriptor { return desc.status == .failed }
            let lower = (selection.managedCard?.statusLabel ?? "").lowercased()
            return lower.contains("err") || lower.contains("fail")
        }()
        let hostCard = store.fleet.hosts.first(where: { $0.hostId == hostId })
        let isCanceled: Bool = {
            if let desc = selection.providerDescriptor { return desc.status == .canceled }
            let lower = (selection.managedCard?.statusLabel ?? "").lowercased()
            return lower.contains("cancel") || lower.contains("stop")
        }()
        let currentAvatarStatus: OrbitSubagentAvatarStatus = isAwaiting
            ? .awaitingPermission
            : (isRunning ? .running : (isFailed ? .failed : (isCanceled ? .canceled : .completed)))
        let statusDotColor: Color = isAwaiting
            ? palette.warning
            : (isFailed ? palette.danger : (isRunning ? palette.direct : palette.fgFaint))
        let avatarSeed = selection.managedAgentId ?? selection.providerSubagentId ?? "subagent"
        let crewAvatarsBySeed = OrbitSubagentAvatarRoster.assign(seeds: crew.map(\.avatarSeed))
        let currentCrewMember = currentCrewIndex.flatMap { crew.indices.contains($0) ? crew[$0] : nil }
        let currentAvatarAsset = OrbitSubagentAvatarRoster.resolve(
            slug: currentCrewMember?.avatarSlug,
            assigned: crewAvatarsBySeed[avatarSeed],
            seed: avatarSeed
        )

        VStack(spacing: 0) {
            // Standard 32pt Semantic Sub-Header: Parent Back, Status Dot, Lineage Popover, Worktree/Host Pills, < 1/N > Sibling Stepper
            HStack(spacing: 6) {
                if let directParent = lineage.last {
                    Button {
                        if directParent.parentAgentId != nil {
                            activeOverrideTarget = "\(hostId)::\(directParent.agentId)"
                            activeOverrideProviderSubagentId = nil
                            activeOverrideParentAgentId = directParent.parentAgentId
                        } else {
                            store.selectSession(hostId: hostId, agentId: directParent.agentId)
                        }
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: 20, height: 20)
                            .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.fmt("Back to %@", directParent.title.isEmpty ? directParent.agentId : directParent.title))
                }

                OrbitSubagentAvatarView(
                    seed: avatarSeed,
                    size: 20,
                    assetOverride: currentAvatarAsset,
                    status: currentAvatarStatus,
                    showStatusBadge: !currentAvatarStatus.isActive
                )

                Button {
                    isLineagePopoverOpen.toggle()
                } label: {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(statusDotColor)
                            .frame(width: 6, height: 6)
                        if let provider = selection.managedCard?.provider {
                            OrbitProviderIcon(provider: provider, size: 11.5)
                        }
                        Text(displayTitle)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                        if selection.providerSubagentId != nil {
                            Text(OrbitL10n.tr("Native"))
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(palette.fgMuted)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(palette.subtleFill, in: Capsule())
                        }
                        if isAwaiting {
                            Text(OrbitL10n.tr("Approval"))
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(palette.warning)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(palette.warning.opacity(0.14), in: Capsule())
                        } else if isRunning {
                            ProgressView()
                                .controlSize(.mini)
                                .scaleEffect(0.6)
                        }
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(palette.fgFaint)
                    }
                }
                .buttonStyle(.plain)
                .popover(isPresented: $isLineagePopoverOpen, arrowEdge: .bottom) {
                    lineageAndCrewPopover(
                        palette: palette,
                        hostId: hostId,
                        lineage: lineage,
                        crew: crew,
                        activeManagedId: selection.managedAgentId,
                        activeProviderId: selection.providerSubagentId,
                        branch: selection.managedCard?.worktreeBranch
                    )
                }

                if let branch = selection.managedCard?.worktreeBranch, !branch.isEmpty {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 8.5))
                        Text(branch)
                            .font(.system(size: 9.5, design: .monospaced))
                            .lineLimit(1)
                    }
                    .foregroundStyle(palette.fgMuted)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(palette.subtleFill, in: Capsule())
                }

                if let hostCard, !hostCard.isLocal {
                    HStack(spacing: 3) {
                        Image(systemName: "server.rack")
                            .font(.system(size: 8.5))
                        Text(hostCard.displayName)
                            .font(.system(size: 9.5, weight: .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(palette.fgMuted)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(palette.subtleFill, in: Capsule())
                }

                Spacer(minLength: 4)

                // Sibling `< 1/N >` Stepper
                if crew.count > 1, let idx = currentCrewIndex {
                    HStack(spacing: 2) {
                        Button {
                            let prevIdx = (idx - 1 + crew.count) % crew.count
                            switchToCrewMember(crew[prevIdx])
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)
                                .frame(width: 17, height: 18)
                        }
                        .buttonStyle(.plain)

                        Text("\(idx + 1)/\(crew.count)")
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(palette.fgSecondary)

                        Button {
                            let nextIdx = (idx + 1) % crew.count
                            switchToCrewMember(crew[nextIdx])
                        } label: {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)
                                .frame(width: 17, height: 18)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 3)
                    .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .help(OrbitL10n.tr("Switch Between Sibling Subagents"))
                }

                if let scope = managedScope, isRunning {
                    Button {
                        interruptAgent(scope: scope)
                    } label: {
                        Label(OrbitL10n.tr("Stop"), systemImage: "stop.fill")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .buttonStyle(.bordered)
                    .tint(palette.danger)
                    .controlSize(.mini)
                }

                if let scope = managedScope {
                    Button {
                        store.selectSession(hostId: scope.hostId, agentId: scope.agentId)
                    } label: {
                        Image(systemName: "arrow.up.left.square")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Focus in Main Stage"))
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(palette.drawer)

            OrbitMacHairline()

            // Main Subagent Body: Managed Orbit Timeline vs Provider-Native Subagent Turns
            if let scope = managedScope {
                OrbitMacStageConversationView(
                    store: store,
                    preferences: preferences,
                    controller: subagentStageController,
                    explicitScope: scope,
                    compactMode: true
                )

                OrbitMacHairline()

                OrbitMacMiniComposerView(
                    placeholder: OrbitL10n.tr("Send follow-up or steer subagent…"),
                    isBusy: isRunning,
                    onSubmit: { text in
                        Task { @MainActor in
                            await store.sendDirectMessage(to: scope, prompt: text)
                        }
                    },
                    onStop: {
                        interruptAgent(scope: scope)
                    },
                    sendOnEnter: preferences.sendOnEnter,
                    fontSize: max(12, preferences.density.readingFontSize - 1)
                )
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(palette.drawer)
            } else if let provId = selection.providerSubagentId,
                      let pId = selection.parentAgentId,
                      !hostId.isEmpty {
                providerNativeSubagentBody(
                    palette: palette,
                    hostId: hostId,
                    parentAgentId: pId,
                    subagentId: provId,
                    descriptor: selection.providerDescriptor
                )
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "person.2.wave.2")
                        .font(.system(size: 22))
                        .foregroundStyle(palette.fgMuted)
                    Text(OrbitL10n.tr("Select a subagent or mission peer to inspect live output"))
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgMuted)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChange(of: targetAgentId) { _, _ in
            activeOverrideTarget = nil
            activeOverrideProviderSubagentId = nil
            activeOverrideParentAgentId = nil
        }
        .task(id: "\(hostId)::\(managedScope?.agentId ?? "")::\(store.sidePanel.isActiveScopeOpen)") {
            guard store.sidePanel.isActiveScopeOpen, let scope = managedScope else { return }
            let owner = pinOwnerId
            await store.hydrateAuxStageStore(scope: scope, pinOwner: owner)
            defer {
                store.stagePool.unpin(scope, owner: owner)
            }
            do {
                try await Task.sleep(nanoseconds: UInt64.max / 2)
            } catch {
                // Cancelled on collapse, tab switch, or view teardown -> defer unpins cleanly.
            }
        }
        .task(id: "prov::\(hostId)::\(selection.parentAgentId ?? "")::\(selection.providerSubagentId ?? "")::\(store.fleet.hostDetailsById[hostId]?.revision ?? 0)") {
            guard let provId = selection.providerSubagentId,
                  let pId = selection.parentAgentId,
                  !hostId.isEmpty,
                  let core = store.session?.core else {
                return
            }
            isLoadingProviderTurns = providerTurns.isEmpty
            let turns: [FfiStageTurn] = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.openProviderSubagentTimeline(hostId: hostId, parentAgentId: pId, subagentId: provId)
                return core.providerSubagentTurns(
                    hostId: hostId,
                    parentAgentId: pId,
                    subagentId: provId,
                    fallbackPrompt: selection.providerDescriptor?.subtitle
                )
            }
            guard !Task.isCancelled else { return }
            providerTurns = turns
            isLoadingProviderTurns = false
        }
    }

    @ViewBuilder
    private func providerNativeSubagentBody(
        palette: OrbitPalette,
        hostId: String,
        parentAgentId: String,
        subagentId: String,
        descriptor: FfiProviderSubagentDescriptor?
    ) -> some View {
        let router = providerRouter
        VStack(spacing: 0) {
            if isLoadingProviderTurns && providerTurns.isEmpty {
                VStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(OrbitL10n.tr("Loading provider subagent transcript…"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.fgMuted)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if providerTurns.isEmpty {
                VStack(spacing: 8) {
                    Text(descriptor?.title ?? subagentId)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                    if let subtitle = descriptor?.subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 11.5))
                            .foregroundStyle(palette.fgSecondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 16)
                    }
                    Text(OrbitL10n.tr("Waiting for delegated subagent turns…"))
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgMuted)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(Array(providerTurns.enumerated()), id: \.element.key) { idx, turn in
                            OrbitMacStageTurnCardView(
                                turn: turn,
                                cwd: store.activeCwd,
                                density: preferences.density,
                                isTurnActive: (descriptor?.status == .running) && (idx == providerTurns.count - 1),
                                isLastTurn: idx == providerTurns.count - 1,
                                isHighlighted: false,
                                canForkWorktree: false,
                                highlightQuery: "",
                                router: router,
                                agentId: parentAgentId,
                                stepDisplayMode: preferences.stepDisplayMode,
                                hasParentAgent: true
                            )
                        }
                    }
                    .padding(12)
                }
            }

            OrbitMacHairline()
            HStack(spacing: 6) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(palette.fgMuted)
                Text(OrbitL10n.tr("Provider-managed subagent transcript (read-only)"))
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgMuted)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(palette.drawer)
        }
    }

    @ViewBuilder
    private func lineageAndCrewPopover(
        palette: OrbitPalette,
        hostId: String,
        lineage: [FfiAgentCard],
        crew: [OrbitSubagentCrewEntry],
        activeManagedId: String?,
        activeProviderId: String?,
        branch: String?
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if !lineage.isEmpty {
                Text(OrbitL10n.tr("Lineage"))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(lineage.enumerated()), id: \.element.agentId) { depth, ancestor in
                        Button {
                            isLineagePopoverOpen = false
                            if ancestor.parentAgentId != nil {
                                activeOverrideTarget = "\(hostId)::\(ancestor.agentId)"
                                activeOverrideProviderSubagentId = nil
                                activeOverrideParentAgentId = ancestor.parentAgentId
                            } else {
                                store.selectSession(hostId: hostId, agentId: ancestor.agentId)
                            }
                        } label: {
                            HStack(spacing: 6) {
                                OrbitProviderIcon(provider: ancestor.provider, size: 12)
                                Text(ancestor.title.isEmpty ? ancestor.agentId : ancestor.title)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(palette.fgPrimary)
                                    .lineLimit(1)
                                Spacer()
                            }
                            .padding(.leading, CGFloat(depth * 10))
                            .padding(.vertical, 3)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if let branch, !branch.isEmpty {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 10))
                        .foregroundStyle(palette.accentSky)
                    Text(branch)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgSecondary)
                }
            }

            if !crew.isEmpty {
                let crewAvatarsBySeed = OrbitSubagentAvatarRoster.assign(seeds: crew.map(\.avatarSeed))
                OrbitMacHairline()
                Text(OrbitL10n.fmt("Sibling Crew (%d)", crew.count))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(crew) { member in
                            let isCurrent = (member.managedAgentId != nil && member.managedAgentId == activeManagedId)
                                || (member.providerSubagentId != nil && member.providerSubagentId == activeProviderId)
                            let memberAsset = OrbitSubagentAvatarRoster.resolve(
                                slug: member.avatarSlug,
                                assigned: crewAvatarsBySeed[member.avatarSeed],
                                seed: member.avatarSeed
                            )
                            Button {
                                switchToCrewMember(member)
                                isLineagePopoverOpen = false
                            } label: {
                                HStack(spacing: 7) {
                                    OrbitSubagentAvatarView(
                                        seed: member.avatarSeed,
                                        size: 20,
                                        assetOverride: memberAsset,
                                        status: member.avatarStatus,
                                        showStatusBadge: !member.avatarStatus.isActive
                                    )
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(member.title)
                                            .font(.system(size: 11.5, weight: isCurrent ? .semibold : .medium))
                                            .foregroundStyle(palette.fgPrimary)
                                            .lineLimit(1)
                                        if let subtitle = member.subtitle, !subtitle.isEmpty {
                                            Text(subtitle)
                                                .font(.system(size: 10))
                                                .foregroundStyle(palette.fgMuted)
                                                .lineLimit(1)
                                        }
                                    }
                                    Spacer()
                                    if isCurrent {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 10, weight: .bold))
                                            .foregroundStyle(palette.accentSky)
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
                .frame(maxHeight: 220)
            }
        }
        .padding(12)
        .frame(width: 280)
        .background(palette.drawer)
    }

    private func switchToCrewMember(_ member: OrbitSubagentCrewEntry) {
        if let managedId = member.managedAgentId {
            activeOverrideTarget = "\(member.hostId)::\(managedId)"
            activeOverrideProviderSubagentId = nil
            activeOverrideParentAgentId = member.parentAgentId
        } else if let provId = member.providerSubagentId {
            activeOverrideTarget = "\(member.hostId)::\(provId)"
            activeOverrideProviderSubagentId = provId
            activeOverrideParentAgentId = member.parentAgentId
        }
    }

    private func interruptAgent(scope: OrbitSessionScopeKey) {
        guard let core = store.session?.core else { return }
        Task {
            await OrbitCoreExecutor.shared.run(lane: .userInteractive) {
                core.interruptAgent(hostId: scope.hostId, agentId: scope.agentId)
            }
        }
    }
}

// MARK: - 1B. Dedicated Peer Split Workbench View (`.peerSplit` Tabs)

struct OrbitMacPeerSplitWorkbenchView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let targetAgentId: String?

    @State private var peerStageController = OrbitMacStageConversationController()
    @State private var pinOwnerId: String = "peer-split-\(UUID().uuidString)"
    @State private var activeOverrideTarget: String? = nil
    @State private var isPeersPopoverOpen: Bool = false
    @Environment(\.colorScheme) private var colorScheme

    init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        targetAgentId: String? = nil
    ) {
        self.store = store
        self.preferences = preferences
        self.targetAgentId = targetAgentId
    }

    private func resolvePeerScope() -> OrbitSessionScopeKey? {
        let fallbackHost = store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId ?? ""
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
        let scope = resolvePeerScope()
        let hostDetail = scope.flatMap { store.fleet.hostDetailsById[$0.hostId] }
        let hostCard = scope.flatMap { s in store.fleet.hosts.first(where: { $0.hostId == s.hostId }) }
        let peerCard = scope.flatMap { s in
            hostDetail?.agents.first(where: { $0.agentId == s.agentId })
                ?? store.stagePool.existingStore(for: s)?.agentCard
        }
        let workspacePeers: [FfiAgentCard] = {
            guard let wsId = peerCard?.workspaceId ?? store.activeWorkspaceId,
                  !wsId.isEmpty,
                  let agents = hostDetail?.agents else {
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
        let peerAvatarsById = OrbitSubagentAvatarRoster.assign(seeds: workspacePeers.map(\.agentId))
        let currentPeerSeed = scope?.agentId ?? peerTitle
        let currentPeerAvatarStatus = orbitPeerAvatarStatus(for: peerCard)

        VStack(spacing: 0) {
            // Standard 32pt Semantic Sub-Header: Avatar, Peer Switcher Popover, Worktree/Host Pills, < 1/N > Sibling Stepper, Board & Focus Swap
            HStack(spacing: 6) {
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
                        if let provider = peerCard?.provider {
                            OrbitProviderIcon(provider: provider, size: 12)
                        } else {
                            Image(systemName: "person.2.fill")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(palette.accentSky)
                        }

                        Text(peerTitle)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)

                        if workspacePeers.count > 1 || (peerCard?.taskSummary?.isEmpty == false) {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8, weight: .semibold))
                                .foregroundStyle(palette.fgFaint)
                        }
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
                        peers: workspacePeers
                    )
                }

                if let branch = peerCard?.worktreeBranch, !branch.isEmpty {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 8.5))
                        Text(branch)
                            .font(.system(size: 9.5, design: .monospaced))
                            .lineLimit(1)
                    }
                    .foregroundStyle(palette.fgMuted)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(palette.subtleFill, in: Capsule())
                }

                if let host = hostCard, !host.isLocal {
                    HStack(spacing: 3) {
                        Image(systemName: "server.rack")
                            .font(.system(size: 8.5))
                        Text(host.displayName)
                            .font(.system(size: 9.5, weight: .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(palette.fgMuted)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(palette.subtleFill, in: Capsule())
                }

                Spacer(minLength: 4)

                // Sibling Peer `< 1/N >` Stepper
                if workspacePeers.count > 1, let idx = currentPeerIdx, let hostId = scope?.hostId {
                    HStack(spacing: 2) {
                        Button {
                            let prev = workspacePeers[(idx - 1 + workspacePeers.count) % workspacePeers.count]
                            activeOverrideTarget = "\(hostId)::\(prev.agentId)"
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)
                                .frame(width: 17, height: 18)
                        }
                        .buttonStyle(.plain)

                        Text("\(idx + 1)/\(workspacePeers.count)")
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(palette.fgSecondary)

                        Button {
                            let next = workspacePeers[(idx + 1) % workspacePeers.count]
                            activeOverrideTarget = "\(hostId)::\(next.agentId)"
                        } label: {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)
                                .frame(width: 17, height: 18)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 3)
                    .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .help(OrbitL10n.tr("Switch Between Mission Peers"))
                }

                Button {
                    store.openInspectorTab(.board, title: OrbitL10n.tr("Board"))
                } label: {
                    Image(systemName: "rectangle.3.group")
                        .font(.system(size: 10.5))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Open Mission Board"))

                if let scope {
                    Button {
                        swapWithMainStage(peerScope: scope)
                    } label: {
                        Image(systemName: "arrow.left.arrow.right.square")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Focus in Main Stage"))
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(palette.drawer)

            OrbitMacHairline()

            if let scope {
                OrbitMacStageConversationView(
                    store: store,
                    preferences: preferences,
                    controller: peerStageController,
                    explicitScope: scope,
                    compactMode: true
                )

                OrbitMacHairline()

                OrbitMacMiniComposerView(
                    placeholder: OrbitL10n.fmt("Message %@…", peerCard?.handle.map { "@\($0)" } ?? OrbitL10n.tr("peer")),
                    isBusy: isBusy,
                    onSubmit: { text in
                        Task { @MainActor in
                            await store.sendDirectMessage(to: scope, prompt: text)
                        }
                    },
                    onStop: {
                        guard let core = store.session?.core else { return }
                        Task {
                            await OrbitCoreExecutor.shared.run(lane: .userInteractive) {
                                core.interruptAgent(hostId: scope.hostId, agentId: scope.agentId)
                            }
                        }
                    },
                    sendOnEnter: preferences.sendOnEnter,
                    fontSize: max(12, preferences.density.readingFontSize - 1)
                )
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(palette.drawer)
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "person.2")
                        .font(.system(size: 22))
                        .foregroundStyle(palette.fgMuted)
                    Text(OrbitL10n.tr("Select a mission peer from the Board to split side-by-side"))
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgMuted)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChange(of: targetAgentId) { _, _ in
            activeOverrideTarget = nil
        }
        .task(id: "\(scope?.storageKey ?? "")::\(store.sidePanel.isActiveScopeOpen)") {
            guard store.sidePanel.isActiveScopeOpen, let scope else { return }
            let owner = pinOwnerId
            await store.hydrateAuxStageStore(scope: scope, pinOwner: owner)
            defer {
                store.stagePool.unpin(scope, owner: owner)
            }
            do {
                try await Task.sleep(nanoseconds: UInt64.max / 2)
            } catch {
                // Clean unpin on collapse/switch.
            }
        }
    }

    @ViewBuilder
    private func peerRosterPopover(
        palette: OrbitPalette,
        hostId: String,
        activeAgentId: String?,
        summary: String?,
        branch: String?,
        peers: [FfiAgentCard]
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let summary, !summary.isEmpty {
                Text(OrbitL10n.tr("Task Summary"))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                Text(summary)
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.fgSecondary)
                    .lineLimit(4)
            }

            if let branch, !branch.isEmpty {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 10))
                        .foregroundStyle(palette.accentSky)
                    Text(branch)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgSecondary)
                }
            }

            if !peers.isEmpty {
                let peerAvatars = OrbitSubagentAvatarRoster.assign(seeds: peers.map(\.agentId))
                if summary?.isEmpty == false || branch?.isEmpty == false {
                    OrbitMacHairline()
                }
                Text(OrbitL10n.fmt("Mission Peers (%d)", peers.count))
                    .font(.system(size: 10.5, weight: .semibold))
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
                                            .font(.system(size: 11.5, weight: isCurrent ? .semibold : .medium))
                                            .foregroundStyle(palette.fgPrimary)
                                            .lineLimit(1)
                                        HStack(spacing: 4) {
                                            OrbitProviderIcon(provider: peer.provider, size: 10.5)
                                            if let peerBranch = peer.worktreeBranch, !peerBranch.isEmpty {
                                                Text(peerBranch)
                                                    .font(.system(size: 10, design: .monospaced))
                                                    .foregroundStyle(palette.fgMuted)
                                                    .lineLimit(1)
                                            }
                                        }
                                    }
                                    Spacer()
                                    if isCurrent {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 10, weight: .bold))
                                            .foregroundStyle(palette.accentSky)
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
        .padding(12)
        .frame(width: 270)
        .background(palette.drawer)
    }

    private func swapWithMainStage(peerScope: OrbitSessionScopeKey) {
        let previousMain = store.activeScope
        store.selectSession(hostId: peerScope.hostId, agentId: peerScope.agentId)
        if let previousMain, previousMain != peerScope {
            store.openInspectorTab(
                .peerSplit,
                title: OrbitL10n.tr("Peer"),
                targetId: "\(previousMain.hostId)::\(previousMain.agentId)"
            )
        }
    }
}

// MARK: - 2. Scope-Isolated Multi-Thread `/btw` Side Question Workbench Pane (M8.1–M8.4)

public enum OrbitSideQuestionSuggestionsLogic {
    public enum SessionContextState: Equatable, Hashable, Sendable {
        case running
        case error
        case dirtyGit
        case idle
    }

    public static func resolveState(
        isRunning: Bool,
        hasError: Bool,
        hasDirtyGit: Bool
    ) -> SessionContextState {
        if hasError && !isRunning {
            return .error
        }
        if isRunning {
            return .running
        }
        if hasDirtyGit {
            return .dirtyGit
        }
        return .idle
    }

    public static func prompts(
        isRunning: Bool,
        hasError: Bool,
        hasDirtyGit: Bool,
        activeFile: String? = nil
    ) -> [String] {
        let state = resolveState(isRunning: isRunning, hasError: hasError, hasDirtyGit: hasDirtyGit)
        let basename = activeFile
            .map { OrbitPathLogic.basename($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : $0 }

        switch state {
        case .running:
            return [
                OrbitL10n.tr("Explain what the agent is currently changing and why"),
                basename.map { OrbitL10n.fmt("What risks or edge cases should we watch for in %@?", $0) }
                    ?? OrbitL10n.tr("What trade-offs or edge cases exist in this in-flight approach?"),
                OrbitL10n.tr("Which files and tests will be affected by this turn?"),
            ]
        case .error:
            return [
                OrbitL10n.tr("Diagnose the root cause of the latest error"),
                OrbitL10n.tr("What is the minimal safe fix without touching unrelated code?"),
                basename.map { OrbitL10n.fmt("Walk through the failing path in %@", $0) }
                    ?? OrbitL10n.tr("Which assumptions or preconditions failed here?"),
            ]
        case .dirtyGit:
            return [
                OrbitL10n.tr("Review the uncommitted diff for regressions or edge cases"),
                basename.map { OrbitL10n.fmt("Check %@ for missing error handling or tests", $0) }
                    ?? OrbitL10n.tr("Suggest missing test cases for the current changes"),
                OrbitL10n.tr("Draft a concise summary of these uncommitted changes"),
            ]
        case .idle:
            return [
                basename.map { OrbitL10n.fmt("Explain how %@ fits into the surrounding module", $0) }
                    ?? OrbitL10n.tr("Summarize the architecture of this module"),
                OrbitL10n.tr("Identify the key invariants and contracts to preserve here"),
                OrbitL10n.tr("What are the cleanest next steps for this workspace?"),
            ]
        }
    }
}

public enum OrbitSideQuestionTracePathLogic {
    public struct ParsedFileLocation: Equatable, Hashable, Sendable {
        public let path: String
        public let line: Int?
        public let displayText: String

        public init(path: String, line: Int?, displayText: String) {
            self.path = path
            self.line = line
            self.displayText = displayText
        }
    }

    private static let knownExtensions: Set<String> = [
        "swift", "rs", "ts", "tsx", "js", "jsx", "mjs", "cjs", "py", "go",
        "json", "jsonc", "toml", "yaml", "yml", "md", "mdx", "sh", "zsh",
        "bash", "css", "scss", "html", "htm", "sql", "c", "h", "cc", "cpp",
        "hpp", "mm", "m", "java", "kt", "kts", "rb", "xml", "plist", "pbxproj",
        "txt", "lock", "env", "dockerfile",
    ]

    public static func extractLocations(from text: String) -> [ParsedFileLocation] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let rawTokens = trimmed.split(whereSeparator: { ch in
            ch.isWhitespace || ch == "`" || ch == "\"" || ch == "'" || ch == "(" || ch == ")"
                || ch == "[" || ch == "]" || ch == "<" || ch == ">" || ch == "," || ch == ";"
        })

        var results: [ParsedFileLocation] = []
        var seen = Set<String>()

        for rawToken in rawTokens {
            var token = String(rawToken)
            while let last = token.last, last == "." || last == ":" || last == "!" || last == "?" {
                token.removeLast()
            }
            guard !token.isEmpty else { continue }
            if token.contains("://") || token.hasPrefix("http:") || token.hasPrefix("https:") {
                continue
            }
            if token.hasPrefix("-"), !token.contains("/") {
                continue
            }

            // Parse optional `:line` / `:line-end` / `:line:col` suffix.
            var candidatePath = token
            var parsedLine: Int? = nil

            let colonParts = token.split(separator: ":", omittingEmptySubsequences: false)
            if colonParts.count >= 2 {
                let firstPart = String(colonParts[0])
                let secondPart = String(colonParts[1])
                let lineDigits = secondPart.prefix(while: { $0.isNumber })
                if !firstPart.isEmpty,
                   !lineDigits.isEmpty,
                   let lineNum = Int(lineDigits),
                   lineNum > 0 {
                    candidatePath = firstPart
                    parsedLine = lineNum
                }
            }

            let normalizedPath = candidatePath.hasPrefix("./")
                ? String(candidatePath.dropFirst(2))
                : candidatePath
            guard !normalizedPath.isEmpty,
                  !normalizedPath.hasSuffix("/"),
                  normalizedPath != "." && normalizedPath != ".." else {
                continue
            }

            let hasSlash = normalizedPath.contains("/")
            let ext = (normalizedPath as NSString).pathExtension.lowercased()
            let base = (normalizedPath as NSString).lastPathComponent
            let isKnownExt = !ext.isEmpty && knownExtensions.contains(ext)
            let isWellKnownName = base == "Makefile" || base == "Dockerfile" || base == "Podfile" || base == "Gemfile"

            guard (hasSlash && !base.isEmpty && base.contains(".")) || isKnownExt || isWellKnownName else {
                continue
            }
            // Reject pure version strings like `1.2.3` or `v1.0.0`.
            if !hasSlash,
               normalizedPath.allSatisfy({ $0.isNumber || $0 == "." || $0 == "v" || $0 == "V" }) {
                continue
            }

            let display = parsedLine.map { "\(normalizedPath):\($0)" } ?? normalizedPath
            let dedupKey = "\(normalizedPath)::\(parsedLine ?? 0)"
            if seen.insert(dedupKey).inserted {
                results.append(ParsedFileLocation(path: normalizedPath, line: parsedLine, displayText: display))
                if results.count >= 8 { break }
            }
        }
        return results
    }
}

public final class OrbitSideQuestionStreamAdapter: SideQuestionListener, @unchecked Sendable {
    private let onEvent: @Sendable (FfiSideQuestionEvent) -> Void

    public init(onEvent: @escaping @Sendable (FfiSideQuestionEvent) -> Void) {
        self.onEvent = onEvent
    }

    public func onSideQuestionEvent(event: FfiSideQuestionEvent) {
        onEvent(event)
    }
}

struct OrbitMacSideQuestionWorkbenchView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    var threadKey: String? = nil

    @Environment(\.colorScheme) private var colorScheme
    @State private var activeThreadKey: String = "default"
    @State private var localThreadKeysByScope: [String: [String]] = [:]
    @State private var expandedTraceByKey: [String: Bool] = [:]
    @State private var composerFocusNonce: Int = 0
    @State private var isRefreshingSnapshot: Bool = false
    @State private var pendingForceFreshForkByThreadKey: [String: Bool] = [:]

    init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        threadKey: String? = nil
    ) {
        self.store = store
        self.preferences = preferences
        self.threadKey = threadKey
    }

    private var effectiveHostId: String {
        store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId ?? ""
    }

    private var effectiveAgentId: String {
        guard !store.isDraftNewSession,
              let agentId = store.activeScope?.agentId,
              agentId != OrbitSessionScopeKey.draftAgentId else {
            return ""
        }
        return agentId
    }

    private var sessionPrefix: String {
        "\(effectiveHostId)::\(effectiveAgentId)::"
    }

    private var fullThreadKey: String {
        store.sideQuestionStorageKey(hostId: effectiveHostId, agentId: effectiveAgentId, threadKey: activeThreadKey)
    }

    private var availableThreads: [String] {
        var keys = localThreadKeysByScope[sessionPrefix] ?? ["default"]
        for existing in store.ui.sideQuestionsByThreadKey.keys where existing.hasPrefix(sessionPrefix) {
            let suffix = String(existing.dropFirst(sessionPrefix.count))
            if !suffix.isEmpty && !keys.contains(suffix) {
                keys.append(suffix)
            }
        }
        if !keys.contains(activeThreadKey) {
            keys.append(activeThreadKey)
        }
        return keys
    }

    private func resolvedProviderAndModel(
        storageKey: String,
        meta: OrbitSideQuestionThreadMeta?
    ) -> (providerKind: FfiProviderKind?, providerLabel: String, modelLabel: String) {
        let override = store.workbench.sideQuestionModelOverrideByThreadKey[storageKey]
        let activeAgent = store.activeAgent

        if let override, !override.isInherit {
            let provSlug = override.provider?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let parsedKind = OrbitStageFailoverLogic.parseProviderKind(from: provSlug) ?? activeAgent?.provider ?? store.effectiveComposerProvider
            let provLabel = provSlug.isEmpty
                ? OrbitMacComposerLogic.providerDisplayName(parsedKind)
                : OrbitStageFailoverLogic.displayProviderLabel(for: provSlug)
            let modelLabel: String = {
                if let explicit = override.model?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
                    return explicit
                }
                return OrbitL10n.tr("Default")
            }()
            return (parsedKind, provLabel, modelLabel)
        }

        let providerKind: FfiProviderKind? = {
            if let raw = meta?.effectiveProvider, let parsed = OrbitStageFailoverLogic.parseProviderKind(from: raw) {
                return parsed
            }
            return activeAgent?.provider ?? store.effectiveComposerProvider
        }()
        let providerLabel: String = {
            if let raw = meta?.effectiveProvider?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                return OrbitStageFailoverLogic.displayProviderLabel(for: raw)
            }
            if let kind = providerKind {
                return OrbitMacComposerLogic.providerDisplayName(kind)
            }
            return OrbitL10n.tr("Session")
        }()
        let modelLabel: String = {
            if let raw = meta?.effectiveModel?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                return raw
            }
            if let agentModel = activeAgent?.model?.trimmingCharacters(in: .whitespacesAndNewlines), !agentModel.isEmpty {
                return agentModel
            }
            if let composerModel = store.effectiveComposerModelId?.trimmingCharacters(in: .whitespacesAndNewlines), !composerModel.isEmpty {
                return composerModel
            }
            return OrbitL10n.tr("Default")
        }()
        return (providerKind, providerLabel, modelLabel)
    }

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let hostId = effectiveHostId
        let agentId = effectiveAgentId
        let key = fullThreadKey
        let messages = store.ui.sideQuestionsByThreadKey[key] ?? []
        let traceSteps = store.ui.sideQuestionStepsByThreadKey[key] ?? []
        let isStreaming = store.ui.sideQuestionStreamingByThreadKey[key] ?? false
        let writeBlockedReason = store.ui.sideQuestionWriteBlockedByThreadKey[key]
        let meta = store.workbench.sideQuestionMetaByThreadKey[key]
        let isPendingFreshFork = pendingForceFreshForkByThreadKey[key] ?? false
        let promotePromptText = messages.last(where: { $0.isUser })?.text
            ?? messages.last(where: { !$0.isUser && !$0.text.isEmpty })?.text

        VStack(spacing: 0) {
            // Header with Multi-Thread Switcher, `+ New /btw`, Split Promote Menu & Reset
            HStack(spacing: 6) {
                Image(systemName: "bubble.left.and.text.bubble.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.accentSky)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(Array(availableThreads.enumerated()), id: \.element) { idx, tKey in
                            let isSelected = tKey == activeThreadKey
                            let threadStreaming = store.ui.sideQuestionStreamingByThreadKey["\(sessionPrefix)\(tKey)"] ?? false
                            Button {
                                activeThreadKey = tKey
                            } label: {
                                HStack(spacing: 4) {
                                    Text(tKey == "default" ? "/btw" : "/btw #\(idx + 1)")
                                        .font(.system(size: 11, weight: isSelected ? .semibold : .medium, design: .monospaced))
                                    if threadStreaming {
                                        ProgressView()
                                            .controlSize(.mini)
                                            .scaleEffect(0.55)
                                    }
                                }
                                .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgMuted)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(
                                    isSelected ? palette.activeRowFill : palette.subtleFill.opacity(0.45),
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                )
                            }
                            .buttonStyle(.plain)
                        }

                        Button {
                            createNewThread()
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)
                                .frame(width: 20, height: 20)
                        }
                        .buttonStyle(.plain)
                        .help(OrbitL10n.tr("New /btw Thread"))
                    }
                }

                Spacer(minLength: 4)

                if isStreaming {
                    OrbitMacPillButton(title: OrbitL10n.tr("Stop"), systemImage: "stop.fill", tint: palette.danger) {
                        store.cancelSideQuestionScoped(
                            hostId: hostId,
                            agentId: effectiveAgentId,
                            threadKey: activeThreadKey
                        )
                    }
                } else {
                    if !messages.isEmpty {
                        splitPromoteMenu(
                            palette: palette,
                            hostId: hostId,
                            agentId: agentId,
                            initialPrompt: promotePromptText,
                            prominent: false
                        )
                    }

                    Button {
                        Task { @MainActor in
                            pendingForceFreshForkByThreadKey.removeValue(forKey: key)
                            await store.resetSideQuestionThread(
                                hostId: hostId,
                                agentId: agentId,
                                threadKey: activeThreadKey
                            )
                        }
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(.plain)
                    .disabled(messages.isEmpty && traceSteps.isEmpty)
                    .help(OrbitL10n.tr("Reset /btw Thread"))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(palette.drawer)

            OrbitMacHairline()

            // M8.1 Standard 32pt Semantic Context Sub-Header
            sideQuestionContextSubHeader(
                palette: palette,
                hostId: hostId,
                agentId: agentId,
                storageKey: key,
                meta: meta,
                isStreaming: isStreaming,
                isPendingFreshFork: isPendingFreshFork
            )

            OrbitMacHairline()

            // M8.2 Write-Blocked Recovery Banner with Split Promote Menu (`BTW-02`)
            if let blocked = writeBlockedReason, !blocked.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.shield.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(palette.warning)
                        .padding(.top, 1)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(OrbitL10n.tr("Read-Only Side Session"))
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(palette.fgPrimary)
                        Text(blocked)
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgSecondary)
                    }
                    Spacer(minLength: 6)
                    splitPromoteMenu(
                        palette: palette,
                        hostId: hostId,
                        agentId: agentId,
                        initialPrompt: promotePromptText ?? blocked,
                        prominent: true
                    )
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(palette.warning.opacity(0.11))
                OrbitMacHairline()
            }

            // Scoped Conversation Transcript + Rich Thinking / Tool Steps
            ScrollViewReader { scrollProxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if messages.isEmpty && traceSteps.isEmpty {
                            emptySideQuestionPrompts(palette: palette, hostId: hostId, agentId: agentId, storageKey: key)
                        } else {
                            ForEach(messages) { msg in
                                sideQuestionMessageBubble(
                                    msg: msg,
                                    palette: palette
                                )
                                .id(msg.id)
                            }

                            if !traceSteps.isEmpty {
                                sideQuestionTraceCard(
                                    steps: traceSteps,
                                    isStreaming: isStreaming,
                                    palette: palette,
                                    threadKey: key
                                )
                                .id("trace-\(key)")
                            }
                        }
                    }
                    .padding(12)
                }
                .onChange(of: messages.last?.id) { _, lastId in
                    if let lastId { scrollProxy.scrollTo(lastId, anchor: .bottom) }
                }
                .onChange(of: messages.last?.text.utf8.count ?? 0) { _, _ in
                    if let lastId = messages.last?.id { scrollProxy.scrollTo(lastId, anchor: .bottom) }
                }
            }

            OrbitMacHairline()

            // M8.3 Rich Liquid Glass Side Question Composer
            OrbitSideQuestionRichComposerView(
                store: store,
                palette: palette,
                hostId: hostId,
                storageKey: key,
                isBusy: isStreaming,
                sendOnEnter: preferences.sendOnEnter,
                fontSize: max(12, preferences.density.readingFontSize - 1),
                focusNonce: composerFocusNonce,
                onSubmit: { question in
                    submitSideQuestion(
                        question: question,
                        hostId: hostId,
                        agentId: agentId,
                        storageKey: key
                    )
                },
                onStop: {
                    store.cancelSideQuestionScoped(
                        hostId: hostId,
                        agentId: effectiveAgentId,
                        threadKey: activeThreadKey
                    )
                }
            )
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(palette.drawer)
        }
        .onAppear {
            if let initial = threadKey, !initial.isEmpty {
                activeThreadKey = initial
            }
        }
        .onChange(of: threadKey) { _, next in
            if let next, !next.isEmpty {
                activeThreadKey = next
            }
        }
        .task(id: "\(hostId)::\(agentId)") {
            guard !hostId.isEmpty else { return }
            if let requested = threadKey, !requested.isEmpty {
                activeThreadKey = requested
            } else {
                activeThreadKey = "default"
            }
            await store.warmSideQuestionSession(hostId: hostId, agentId: agentId)
        }
        .task(id: "\(hostId)::\(agentId)::\(activeThreadKey)") {
            guard !hostId.isEmpty else { return }
            await store.loadSideQuestionThread(
                hostId: hostId,
                agentId: agentId,
                threadKey: activeThreadKey
            )
        }
    }

    // MARK: - M8.1 Standard 32pt Semantic Context Sub-Header

    @ViewBuilder
    private func sideQuestionContextSubHeader(
        palette: OrbitPalette,
        hostId: String,
        agentId: String,
        storageKey: String,
        meta: OrbitSideQuestionThreadMeta?,
        isStreaming: Bool,
        isPendingFreshFork: Bool
    ) -> some View {
        let resolved = resolvedProviderAndModel(storageKey: storageKey, meta: meta)
        let isWarm = meta?.warm == true
        let behind = meta?.behindEvents ?? 0

        HStack(spacing: 6) {
            if let providerKind = resolved.providerKind {
                OrbitProviderIcon(provider: providerKind, size: 11)
            }

            Text("\(resolved.providerLabel) · \(resolved.modelLabel) · \(OrbitL10n.tr("Read-only"))")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(palette.fgSecondary)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer(minLength: 4)

            if behind > 0 && !isPendingFreshFork {
                Button {
                    refreshSideQuestionContext(hostId: hostId, agentId: agentId, storageKey: storageKey)
                } label: {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(palette.warning)
                            .frame(width: 5.5, height: 5.5)
                        Text(
                            behind == 1
                                ? OrbitL10n.tr("1 new event · Sync")
                                : OrbitL10n.fmt("%llu new events · Sync", behind)
                        )
                        .font(.system(size: 10, weight: .semibold))
                        .monospacedDigit()
                        .lineLimit(1)
                    }
                    .foregroundStyle(palette.warning)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(palette.warning.opacity(0.13), in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isRefreshingSnapshot || isStreaming)
                .help(OrbitL10n.tr("Sync side session with latest main conversation events"))
            } else {
                HStack(spacing: 4) {
                    Circle()
                        .fill(isWarm ? palette.direct : palette.fgFaint)
                        .frame(width: 5.5, height: 5.5)
                    Text(
                        isPendingFreshFork
                            ? OrbitL10n.tr("Fresh fork queued")
                            : (isWarm ? OrbitL10n.tr("Native fork · Cached") : OrbitL10n.tr("Snapshot"))
                    )
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(isWarm ? palette.fgSecondary : palette.fgMuted)
                    .lineLimit(1)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(palette.subtleFill, in: Capsule())
            }

            Button {
                refreshSideQuestionContext(hostId: hostId, agentId: agentId, storageKey: storageKey)
            } label: {
                if isRefreshingSnapshot {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.6)
                        .frame(width: 20, height: 20)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 20, height: 20)
                }
            }
            .buttonStyle(.plain)
            .disabled(isRefreshingSnapshot || isStreaming || hostId.isEmpty)
            .help(OrbitL10n.tr("Refresh Snapshot"))
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background(palette.elevated.opacity(0.55))
    }

    // MARK: - M8.2 Split Promote Menu

    @ViewBuilder
    private func splitPromoteMenu(
        palette: OrbitPalette,
        hostId: String,
        agentId: String,
        initialPrompt: String?,
        prominent: Bool
    ) -> some View {
        Menu {
            Button {
                Task { @MainActor in
                    await store.promoteSideQuestionToSession(
                        hostId: hostId,
                        agentId: agentId,
                        threadKey: activeThreadKey,
                        newWorktree: false,
                        initialPrompt: initialPrompt
                    )
                }
            } label: {
                Label(OrbitL10n.tr("Promote in Same Directory"), systemImage: "folder")
            }

            Button {
                Task { @MainActor in
                    await store.promoteSideQuestionToSession(
                        hostId: hostId,
                        agentId: agentId,
                        threadKey: activeThreadKey,
                        newWorktree: true,
                        initialPrompt: initialPrompt
                    )
                }
            } label: {
                Label(OrbitL10n.tr("Promote to New Git Worktree"), systemImage: "arrow.triangle.branch")
            }
        } label: {
            if prominent {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.up.right.square")
                        .font(.system(size: 10, weight: .semibold))
                    Text(OrbitL10n.tr("Promote"))
                        .font(.system(size: 11, weight: .semibold))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                }
                .foregroundStyle(palette.onPrimary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(palette.primary, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            } else {
                Image(systemName: "arrow.up.right.square")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 22, height: 22)
            }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(OrbitL10n.tr("Promote Side Question to Full Session"))
    }

    // MARK: - M8.4 Context-Aware Empty Prompts

    @ViewBuilder
    private func emptySideQuestionPrompts(
        palette: OrbitPalette,
        hostId: String,
        agentId: String,
        storageKey: String
    ) -> some View {
        let activeAgent = store.activeAgent
        let isRunning = (activeAgent?.isForegroundRunning == true) || (activeAgent?.isRunning == true)
        let statusLower = (activeAgent?.statusLabel ?? "").lowercased()
        let hasError = (store.activeStageStore?.loadError?.isEmpty == false)
            || statusLower.contains("err")
            || statusLower.contains("fail")
        let hasDirtyGit = !(store.activeGitReview?.changedFiles.isEmpty ?? true)
        let activeFile = store.activeStageStore?.insights?.touchedFiles.first?.path
        let suggestions = OrbitSideQuestionSuggestionsLogic.prompts(
            isRunning: isRunning,
            hasError: hasError,
            hasDirtyGit: hasDirtyGit,
            activeFile: activeFile
        )

        VStack(alignment: .leading, spacing: 10) {
            Text(OrbitL10n.tr("Ask a read-only side question without interrupting the active turn."))
                .font(.system(size: 12))
                .foregroundStyle(palette.fgMuted)

            VStack(alignment: .leading, spacing: 6) {
                ForEach(suggestions, id: \.self) { prompt in
                    Button {
                        submitSideQuestion(
                            question: prompt,
                            hostId: hostId,
                            agentId: agentId,
                            storageKey: storageKey
                        )
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "sparkle")
                                .font(.system(size: 10))
                                .foregroundStyle(palette.accentSky)
                            Text(prompt)
                                .font(.system(size: 11.5))
                                .foregroundStyle(palette.fgSecondary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            Spacer()
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(palette.hairline, lineWidth: 0.5)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.top, 8)
    }

    @ViewBuilder
    private func sideQuestionMessageBubble(
        msg: OrbitSideQuestionMessage,
        palette: OrbitPalette
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(msg.isUser ? OrbitL10n.tr("You") : "/btw")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(msg.isUser ? palette.accentSky : palette.fgMuted)
                Spacer()
                if !msg.isUser && !msg.text.isEmpty {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(msg.text, forType: .string)
                        store.showToast(OrbitL10n.tr("Copied answer"), style: .info)
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 10))
                            .foregroundStyle(palette.fgMuted)
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Copy"))

                    Button {
                        let sendNow = NSEvent.modifierFlags.contains(.shift)
                        if sendNow {
                            Task { @MainActor in
                                await store.sendImmediateMainPrompt(msg.text)
                            }
                        } else {
                            store.sendPromptTextToComposer(msg.text, autoSubmit: false)
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "arrow.up.right.square")
                                .font(.system(size: 9.5))
                            Text(OrbitL10n.tr("Send to Main"))
                                .font(.system(size: 10, weight: .medium))
                        }
                        .foregroundStyle(palette.fgMuted)
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Send to main (⇧-Click to send now)"))
                }
            }

            if msg.isUser {
                Text(msg.text)
                    .font(.system(size: 12.5))
                    .foregroundStyle(palette.fgPrimary)
                    .textSelection(.enabled)
            } else if msg.text.isEmpty {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                    Text(OrbitL10n.tr("Thinking…"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.fgMuted)
                }
            } else {
                OrbitAsyncMarkdownPreviewView(
                    markdown: msg.text,
                    density: preferences.density,
                    compact: true,
                    store: store,
                    cacheKey: "btw::\(msg.id)::\(msg.text.utf8.count)"
                )
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            msg.isUser ? palette.elevated : palette.code,
            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
    }

    @ViewBuilder
    private func sideQuestionTraceCard(
        steps: [OrbitSideQuestionTraceStep],
        isStreaming: Bool,
        palette: OrbitPalette,
        threadKey: String
    ) -> some View {
        let isExpanded = expandedTraceByKey[threadKey] ?? isStreaming
        VStack(alignment: .leading, spacing: 6) {
            Button {
                expandedTraceByKey[threadKey] = !isExpanded
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                    OrbitLucideIcon(.brain, size: 12)
                        .foregroundStyle(palette.accentSky)
                    Text(OrbitL10n.fmt("Thinking & Tool Trace (%d)", steps.count))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgSecondary)
                    Spacer()
                    if isStreaming {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.65)
                    }
                }
            }
            .buttonStyle(.plain)

            if isExpanded {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(steps) { step in
                        let locations = step.detail.map { OrbitSideQuestionTracePathLogic.extractLocations(from: $0) } ?? []
                        HStack(alignment: .top, spacing: 6) {
                            stepIcon(for: step, palette: palette)
                                .padding(.top, 2)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(step.label)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(step.isError ? palette.danger : palette.fgPrimary)
                                if let detail = step.detail, !detail.isEmpty {
                                    let trimmedDetail = detail.trimmingCharacters(in: .whitespacesAndNewlines)
                                    if locations.count == 1, locations[0].displayText == trimmedDetail || locations[0].path == trimmedDetail {
                                        let loc = locations[0]
                                        Button {
                                            store.openFileAtLocation(path: loc.path, line: loc.line)
                                        } label: {
                                            HStack(spacing: 4) {
                                                Image(systemName: "doc.text")
                                                    .font(.system(size: 9))
                                                Text(loc.displayText)
                                                    .font(.system(size: 10.5, design: .monospaced))
                                                    .underline()
                                                    .lineLimit(1)
                                            }
                                            .foregroundStyle(palette.accentSky)
                                        }
                                        .buttonStyle(.plain)
                                        .help(OrbitL10n.fmt("Open %@", loc.displayText))
                                    } else {
                                        Text(detail)
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundStyle(palette.fgMuted)
                                            .lineLimit(4)
                                        if !locations.isEmpty {
                                            ScrollView(.horizontal, showsIndicators: false) {
                                                HStack(spacing: 5) {
                                                    ForEach(locations, id: \.self) { loc in
                                                        Button {
                                                            store.openFileAtLocation(path: loc.path, line: loc.line)
                                                        } label: {
                                                            HStack(spacing: 3) {
                                                                Image(systemName: "arrow.up.right.doc")
                                                                    .font(.system(size: 8.5))
                                                                Text(loc.displayText)
                                                                    .font(.system(size: 10, design: .monospaced))
                                                                    .lineLimit(1)
                                                            }
                                                            .foregroundStyle(palette.accentSky)
                                                            .padding(.horizontal, 6)
                                                            .padding(.vertical, 2)
                                                            .background(palette.accentSky.opacity(0.11), in: Capsule())
                                                        }
                                                        .buttonStyle(.plain)
                                                        .help(OrbitL10n.fmt("Open %@", loc.displayText))
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                            Spacer(minLength: 4)
                        }
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(9)
        .background(palette.subtleFill.opacity(0.6), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
    }

    @ViewBuilder
    private func stepIcon(for step: OrbitSideQuestionTraceStep, palette: OrbitPalette) -> some View {
        if step.isRunning {
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.6)
                .frame(width: 12, height: 12)
        } else if step.isError {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 10.5))
                .foregroundStyle(palette.danger)
        } else if step.kind.lowercased().contains("think") || step.kind.lowercased().contains("reason") {
            Image(systemName: "sparkles")
                .font(.system(size: 10))
                .foregroundStyle(palette.accentViolet)
        } else {
            Image(systemName: "wrench.and.screwdriver")
                .font(.system(size: 10))
                .foregroundStyle(palette.direct)
        }
    }

    private func refreshSideQuestionContext(hostId: String, agentId: String, storageKey: String) {
        guard !hostId.isEmpty else { return }
        pendingForceFreshForkByThreadKey[storageKey] = true
        isRefreshingSnapshot = true
        Task { @MainActor in
            defer { isRefreshingSnapshot = false }
            await store.warmSideQuestionSession(hostId: hostId, agentId: agentId)
            await store.loadSideQuestionThread(hostId: hostId, agentId: agentId, threadKey: activeThreadKey)
            store.showToast(OrbitL10n.tr("Synced /btw context snapshot"), style: .info)
        }
    }

    private func submitSideQuestion(
        question: String,
        hostId: String,
        agentId: String,
        storageKey: String
    ) {
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        // Drain quotes & attachments cleanly once before calling `askSideQuestionScoped` so nothing duplicates.
        var drainedQuotes: [String] = []
        if let legacy = store.workbench.pendingSideQuestionContextByThreadKey.removeValue(forKey: storageKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !legacy.isEmpty {
            drainedQuotes.append(legacy)
        }
        if let multi = store.workbench.sideQuestionPendingQuotesByThreadKey.removeValue(forKey: storageKey) {
            for q in multi {
                let clean = q.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty && !drainedQuotes.contains(clean) {
                    drainedQuotes.append(clean)
                }
            }
        }
        let drainedAttachments = store.workbench.sideQuestionPendingAttachmentsByThreadKey.removeValue(forKey: storageKey) ?? []
        let modelOverride = store.workbench.sideQuestionModelOverrideByThreadKey[storageKey]
        let forceFresh = pendingForceFreshForkByThreadKey.removeValue(forKey: storageKey) ?? false

        Task { @MainActor in
            await store.askSideQuestionScoped(
                hostId: hostId,
                agentId: agentId,
                threadKey: activeThreadKey,
                question: trimmed,
                contextSnippet: nil,
                providerOverride: modelOverride?.provider,
                modelOverride: modelOverride?.model,
                attachments: drainedAttachments,
                quotes: drainedQuotes,
                forceFreshFork: forceFresh
            )
        }
    }

    private func createNewThread() {
        var list = availableThreads
        let nextNum = list.count + 1
        let nextKey = "thread-\(nextNum)-\(UUID().uuidString.prefix(4))"
        list.append(nextKey)
        localThreadKeysByScope[sessionPrefix] = list
        activeThreadKey = nextKey
        composerFocusNonce &+= 1
    }
}

// MARK: - M8.3 Rich Liquid Glass Side Question Composer

private struct OrbitSideQuestionRichComposerView: View {
    @Bindable var store: OrbitMacAppStore
    let palette: OrbitPalette
    let hostId: String
    let storageKey: String
    let isBusy: Bool
    let sendOnEnter: Bool
    let fontSize: CGFloat
    let focusNonce: Int
    let onSubmit: (String) -> Void
    let onStop: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var draftText: String = ""
    @State private var hasMarkedText: Bool = false
    @State private var measuredHeight: CGFloat = 28
    @State private var isDropTargeted: Bool = false
    @State private var isWorkspacePickerOpen: Bool = false
    @State private var workspaceSearchQuery: String = ""
    @State private var promptHistory: [String] = []
    @State private var historyCursor: Int? = nil
    @State private var savedDraftBeforeHistory: String? = nil

    private let minHeight: CGFloat = 28
    private let maxHeight: CGFloat = 132

    private var combinedQuotes: [String] {
        var out: [String] = []
        if let legacy = store.workbench.pendingSideQuestionContextByThreadKey[storageKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !legacy.isEmpty {
            out.append(legacy)
        }
        for q in store.workbench.sideQuestionPendingQuotesByThreadKey[storageKey] ?? [] {
            let clean = q.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty && !out.contains(clean) {
                out.append(clean)
            }
        }
        return out
    }

    private var pendingAttachments: [OrbitSideQuestionAttachmentDraft] {
        store.workbench.sideQuestionPendingAttachmentsByThreadKey[storageKey] ?? []
    }

    private var activeOverride: OrbitSideQuestionModelOverride? {
        store.workbench.sideQuestionModelOverrideByThreadKey[storageKey]
    }

    private var availableCatalogs: [FfiProviderModelCatalog] {
        if let hostCatalogs = store.fleet.hostDetailsById[hostId]?.providerCatalogs, !hostCatalogs.isEmpty {
            return hostCatalogs
        }
        if let activeHostCatalogs = store.fleet.activeHostDetail?.providerCatalogs, !activeHostCatalogs.isEmpty {
            return activeHostCatalogs
        }
        if !store.activeProviderCatalogs.isEmpty {
            return store.activeProviderCatalogs
        }
        let standard: [FfiProviderKind] = [.claudeCode, .codex, .geminiCli, .antigravity]
        return standard.map { fallbackProviderCatalog(provider: $0) }
    }

    private var overridePillLabel: String {
        guard let override = activeOverride, !override.isInherit else {
            return OrbitL10n.tr("Inherit session")
        }
        let prov = override.provider.map { OrbitStageFailoverLogic.displayProviderLabel(for: $0) } ?? ""
        if let model = override.model, !model.isEmpty {
            return prov.isEmpty ? model : "\(prov) · \(model)"
        }
        return prov.isEmpty ? OrbitL10n.tr("Inherit session") : prov
    }

    var body: some View {
        let quotes = combinedQuotes
        let attachments = pendingAttachments
        let canSend = !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let showStop = isBusy && !canSend
        let clampedHeight = clampHeight(draftText.isEmpty && !hasMarkedText ? minHeight : measuredHeight)
        let sendHint = sendOnEnter
            ? "↵ \(OrbitL10n.tr("Send")) · ⇧↵ \(OrbitL10n.tr("Newline")) · Esc \(OrbitL10n.tr("Main"))"
            : "⌘↵ \(OrbitL10n.tr("Send")) · Esc \(OrbitL10n.tr("Main"))"

        VStack(alignment: .leading, spacing: 6) {
            // Removable Multi-Quote & Attachment Chips Strip
            if !quotes.isEmpty || !attachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(Array(quotes.enumerated()), id: \.offset) { _, snippet in
                            HStack(spacing: 4) {
                                Image(systemName: "text.quote")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(palette.accentSky)
                                Text(snippet.replacingOccurrences(of: "\n", with: " "))
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(palette.fgSecondary)
                                    .lineLimit(1)
                                    .frame(maxWidth: 160, alignment: .leading)
                                Button {
                                    removeQuote(snippet)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(palette.fgMuted)
                                }
                                .buttonStyle(.plain)
                                .help(OrbitL10n.tr("Remove Quote"))
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3.5)
                            .background(palette.elevated, in: Capsule())
                            .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.5))
                        }

                        ForEach(attachments) { item in
                            let isImg = (item.mimeType ?? "").lowercased().hasPrefix("image/")
                            HStack(spacing: 4) {
                                Image(systemName: item.isWorkspaceFile ? "doc.text" : (isImg ? "photo" : "paperclip"))
                                    .font(.system(size: 9.5, weight: .medium))
                                    .foregroundStyle(palette.accentSky)
                                Text(item.displayName)
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(palette.fgPrimary)
                                    .lineLimit(1)
                                    .frame(maxWidth: 140, alignment: .leading)
                                Button {
                                    removeAttachment(id: item.id)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(palette.fgMuted)
                                }
                                .buttonStyle(.plain)
                                .help(OrbitL10n.tr("Remove Attachment"))
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3.5)
                            .background(palette.subtleFill, in: Capsule())
                            .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.5))
                        }
                    }
                    .padding(.horizontal, 9)
                }
                .padding(.top, 7)
            }

            // Text Input Area
            ZStack(alignment: .topLeading) {
                if draftText.isEmpty && !hasMarkedText {
                    Text(OrbitL10n.tr("Ask /btw without interrupting the active turn…"))
                        .font(.system(size: fontSize, weight: .regular))
                        .foregroundStyle(Color(nsColor: .placeholderTextColor))
                        .padding(.leading, OrbitMacComposerLogic.editorCaretClearancePadding)
                        .padding(.top, 4)
                        .lineLimit(1)
                        .allowsHitTesting(false)
                }

                OrbitSideQuestionComposerTextViewBridge(
                    text: $draftText,
                    hasMarkedText: $hasMarkedText,
                    measuredHeight: $measuredHeight,
                    fontSize: fontSize,
                    minHeight: minHeight,
                    maxHeight: maxHeight,
                    sendOnEnter: sendOnEnter,
                    focusNonce: focusNonce,
                    onTextEdited: {
                        historyCursor = nil
                        savedDraftBeforeHistory = nil
                    },
                    onSubmit: submitNow,
                    onEscapeKey: returnFocusToMainStageComposer,
                    onHistoryNavigate: handleHistoryNavigate,
                    onDropFiles: attachLocalURLs,
                    onDragTargetedChanged: { targeted in
                        if isDropTargeted != targeted {
                            isDropTargeted = targeted
                        }
                    }
                )
                .frame(height: clampedHeight)
            }
            .padding(.horizontal, 8)
            .padding(.top, (quotes.isEmpty && attachments.isEmpty) ? 6 : 0)

            // Compact Control Bar: `+` Attach Menu, Model/Provider Override Picker, Send/Stop Button
            HStack(spacing: 6) {
                Menu {
                    Button {
                        presentLocalAttachmentPicker()
                    } label: {
                        Label(OrbitL10n.tr("Attach Local File or Image…"), systemImage: "paperclip")
                    }

                    Button {
                        store.ensureWorkspaceFilesLoaded()
                        workspaceSearchQuery = ""
                        isWorkspacePickerOpen = true
                    } label: {
                        Label(OrbitL10n.tr("Attach Workspace File…"), systemImage: "folder.badge.plus")
                    }

                    let recentFiles = Array((store.activeStageStore?.insights?.touchedFiles ?? []).prefix(5))
                    if !recentFiles.isEmpty {
                        Divider()
                        Section(OrbitL10n.tr("Recent Session Files")) {
                            ForEach(recentFiles, id: \.path) { touched in
                                Button {
                                    attachWorkspaceFile(path: touched.path)
                                } label: {
                                    Label(OrbitPathLogic.basename(touched.path), systemImage: "doc.text")
                                }
                            }
                        }
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgSecondary)
                        .frame(width: 22, height: 22)
                        .background(palette.subtleFill, in: Circle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(OrbitL10n.tr("Attach file, image, or workspace context"))
                .popover(isPresented: $isWorkspacePickerOpen, arrowEdge: .top) {
                    workspaceFilePickerPopover
                }

                // Model / Provider Override Picker
                Menu {
                    Button {
                        store.workbench.sideQuestionModelOverrideByThreadKey.removeValue(forKey: storageKey)
                    } label: {
                        HStack {
                            Text(OrbitL10n.tr("Inherit session"))
                            if activeOverride == nil || activeOverride?.isInherit == true {
                                Image(systemName: "checkmark")
                            }
                        }
                    }

                    Divider()

                    ForEach(availableCatalogs, id: \.provider) { catalog in
                        let provSlug = OrbitStageFailoverLogic.wireProviderSlug(for: catalog.provider)
                        let provTitle = OrbitMacComposerLogic.providerDisplayName(catalog.provider)
                        Menu(provTitle) {
                            Button {
                                store.workbench.sideQuestionModelOverrideByThreadKey[storageKey] =
                                    OrbitSideQuestionModelOverride(provider: provSlug, model: nil)
                            } label: {
                                Text(OrbitL10n.tr("Provider Default"))
                            }
                            if !catalog.models.isEmpty {
                                Divider()
                                ForEach(catalog.models, id: \.id) { spec in
                                    Button {
                                        store.workbench.sideQuestionModelOverrideByThreadKey[storageKey] =
                                            OrbitSideQuestionModelOverride(provider: provSlug, model: spec.id)
                                    } label: {
                                        Text(spec.label.isEmpty ? spec.id : spec.label)
                                    }
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "cpu")
                            .font(.system(size: 9.5, weight: .medium))
                        Text(overridePillLabel)
                            .font(.system(size: 10.5, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 7.5, weight: .semibold))
                    }
                    .foregroundStyle(
                        (activeOverride == nil || activeOverride?.isInherit == true)
                            ? palette.fgMuted
                            : palette.accentSky
                    )
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3.5)
                    .background(palette.subtleFill.opacity(0.75), in: Capsule())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(maxWidth: 180, alignment: .leading)
                .help(OrbitL10n.tr("Override provider or model for this /btw thread"))

                Spacer(minLength: 4)

                Group {
                    if showStop {
                        Button(action: onStop) {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 9.5, weight: .bold))
                                .frame(width: 13, height: 13)
                        }
                        .buttonStyle(.borderedProminent)
                        .buttonBorderShape(.circle)
                        .controlSize(.small)
                        .tint(palette.danger)
                        .help(OrbitL10n.tr("Stop /btw"))
                    } else {
                        Button(action: submitNow) {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 11, weight: .semibold))
                                .frame(width: 13, height: 13)
                        }
                        .buttonStyle(.borderedProminent)
                        .buttonBorderShape(.circle)
                        .controlSize(.small)
                        .disabled(!canSend)
                        .help("\(OrbitL10n.tr("Send")) (\(sendHint))")
                    }
                }
                .contentTransition(.symbolEffect(.replace))
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 7)
        }
        .orbitLiquidGlassSurface(cornerRadius: 16)
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(palette.accentSky.opacity(0.8), lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            loadDroppedFileURLs(from: providers, onLoaded: attachLocalURLs)
        }
        .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: showStop)
        .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isDropTargeted)
    }

    @ViewBuilder
    private var workspaceFilePickerPopover: some View {
        let query = workspaceSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered: [String] = {
            let all = store.activeWorkspaceFiles
            if query.isEmpty {
                return Array(all.prefix(40))
            }
            return Array(all.filter { $0.lowercased().contains(query) }.prefix(40))
        }()

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgMuted)
                TextField(OrbitL10n.tr("Filter workspace files…"), text: $workspaceSearchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11.5))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(palette.code, in: RoundedRectangle(cornerRadius: 7, style: .continuous))

            if filtered.isEmpty {
                Text(
                    store.activeWorkspaceFiles.isEmpty
                        ? OrbitL10n.tr("Loading workspace files…")
                        : OrbitL10n.tr("No matching workspace files")
                )
                .font(.system(size: 11))
                .foregroundStyle(palette.fgMuted)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(filtered, id: \.self) { path in
                            Button {
                                attachWorkspaceFile(path: path)
                                isWorkspacePickerOpen = false
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: OrbitFileTreeModel.sfSymbolName(forFilename: OrbitPathLogic.basename(path)))
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(palette.fgMuted)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(OrbitPathLogic.basename(path))
                                            .font(.system(size: 11.5, weight: .medium))
                                            .foregroundStyle(palette.fgPrimary)
                                            .lineLimit(1)
                                        Text(path)
                                            .font(.system(size: 9.5, design: .monospaced))
                                            .foregroundStyle(palette.fgFaint)
                                            .lineLimit(1)
                                            .truncationMode(.head)
                                    }
                                    Spacer()
                                }
                                .padding(.horizontal, 6)
                                .padding(.vertical, 4)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 220)
            }
        }
        .padding(10)
        .frame(width: 280)
        .background(palette.drawer)
    }

    private func clampHeight(_ raw: CGFloat) -> CGFloat {
        guard raw.isFinite, raw > 0 else { return minHeight }
        return min(maxHeight, max(minHeight, ceil(raw)))
    }

    private func submitNow() {
        let trimmed = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if promptHistory.last != trimmed {
            promptHistory.append(trimmed)
            if promptHistory.count > 32 {
                promptHistory.removeFirst(promptHistory.count - 32)
            }
        }
        historyCursor = nil
        savedDraftBeforeHistory = nil
        draftText = ""
        measuredHeight = minHeight
        onSubmit(trimmed)
    }

    private func returnFocusToMainStageComposer() -> Bool {
        if let controller = (NSApp.keyWindow?.windowController as? MainWorkspaceWindowController)
            ?? (NSApp.mainWindow?.windowController as? MainWorkspaceWindowController) {
            controller.focusComposer()
            return true
        }
        return false
    }

    private func handleHistoryNavigate(_ delta: Int) -> Bool {
        guard delta != 0, !promptHistory.isEmpty else { return false }
        if delta < 0 {
            guard draftText.isEmpty || historyCursor != nil else { return false }
            if let current = historyCursor {
                guard current > 0 else { return false }
                let next = max(0, current + delta)
                historyCursor = next
                draftText = promptHistory[next]
                return true
            } else {
                savedDraftBeforeHistory = draftText
                let next = max(0, promptHistory.count + delta)
                historyCursor = next
                draftText = promptHistory[next]
                return true
            }
        } else {
            guard let current = historyCursor else { return false }
            let next = current + delta
            if next >= promptHistory.count {
                historyCursor = nil
                draftText = savedDraftBeforeHistory ?? ""
                savedDraftBeforeHistory = nil
                return true
            }
            historyCursor = next
            draftText = promptHistory[next]
            return true
        }
    }

    private func removeQuote(_ snippet: String) {
        if let legacy = store.workbench.pendingSideQuestionContextByThreadKey[storageKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           legacy == snippet {
            store.workbench.pendingSideQuestionContextByThreadKey.removeValue(forKey: storageKey)
        }
        if var list = store.workbench.sideQuestionPendingQuotesByThreadKey[storageKey] {
            list.removeAll { $0.trimmingCharacters(in: .whitespacesAndNewlines) == snippet }
            if list.isEmpty {
                store.workbench.sideQuestionPendingQuotesByThreadKey.removeValue(forKey: storageKey)
            } else {
                store.workbench.sideQuestionPendingQuotesByThreadKey[storageKey] = list
            }
        }
    }

    private func removeAttachment(id: String) {
        guard var list = store.workbench.sideQuestionPendingAttachmentsByThreadKey[storageKey] else { return }
        list.removeAll { $0.id == id }
        if list.isEmpty {
            store.workbench.sideQuestionPendingAttachmentsByThreadKey.removeValue(forKey: storageKey)
        } else {
            store.workbench.sideQuestionPendingAttachmentsByThreadKey[storageKey] = list
        }
    }

    private func attachWorkspaceFile(path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var list = store.workbench.sideQuestionPendingAttachmentsByThreadKey[storageKey] ?? []
        guard !list.contains(where: { $0.path == trimmed && $0.isWorkspaceFile }) else { return }
        let ext = (trimmed as NSString).pathExtension
        let mime = ext.isEmpty ? nil : UTType(filenameExtension: ext)?.preferredMIMEType
        list.append(
            OrbitSideQuestionAttachmentDraft(
                displayName: OrbitPathLogic.basename(trimmed),
                path: trimmed,
                mimeType: mime,
                isWorkspaceFile: true
            )
        )
        store.workbench.sideQuestionPendingAttachmentsByThreadKey[storageKey] = list
    }

    private func attachLocalURLs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        var list = store.workbench.sideQuestionPendingAttachmentsByThreadKey[storageKey] ?? []
        for url in urls {
            let path = url.path
            guard !path.isEmpty, !list.contains(where: { $0.path == path && !$0.isWorkspaceFile }) else { continue }
            let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType
            list.append(
                OrbitSideQuestionAttachmentDraft(
                    displayName: url.lastPathComponent,
                    path: path,
                    mimeType: mime,
                    isWorkspaceFile: false
                )
            )
        }
        store.workbench.sideQuestionPendingAttachmentsByThreadKey[storageKey] = list
    }

    private func presentLocalAttachmentPicker() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.prompt = OrbitL10n.tr("Attach")
        let handleSelection: @MainActor (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, !panel.urls.isEmpty else { return }
            attachLocalURLs(panel.urls)
        }
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            panel.beginSheetModal(for: window) { response in
                Task { @MainActor in handleSelection(response) }
            }
        } else {
            panel.begin { response in
                Task { @MainActor in handleSelection(response) }
            }
        }
    }

    private func loadDroppedFileURLs(
        from providers: [NSItemProvider],
        onLoaded: @escaping ([URL]) -> Void
    ) -> Bool {
        let fileProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !fileProviders.isEmpty else { return false }
        Task { @MainActor in
            var urls: [URL] = []
            for provider in fileProviders {
                let resolved: URL? = await withCheckedContinuation { continuation in
                    provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                        if let data = item as? Data,
                           let url = URL(dataRepresentation: data, relativeTo: nil) {
                            continuation.resume(returning: url)
                        } else if let url = item as? URL {
                            continuation.resume(returning: url)
                        } else if let nsurl = item as? NSURL {
                            continuation.resume(returning: nsurl as URL)
                        } else {
                            continuation.resume(returning: nil)
                        }
                    }
                }
                if let resolved { urls.append(resolved) }
            }
            if !urls.isEmpty { onLoaded(urls) }
        }
        return true
    }
}

private struct OrbitSideQuestionComposerTextViewBridge: NSViewRepresentable {
    @Binding var text: String
    @Binding var hasMarkedText: Bool
    @Binding var measuredHeight: CGFloat
    let fontSize: CGFloat
    let minHeight: CGFloat
    let maxHeight: CGFloat
    let sendOnEnter: Bool
    let focusNonce: Int
    let onTextEdited: () -> Void
    let onSubmit: () -> Void
    let onEscapeKey: () -> Bool
    let onHistoryNavigate: (Int) -> Bool
    let onDropFiles: ([URL]) -> Void
    let onDragTargetedChanged: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = OrbitMacComposerScrollView()

        let textView = OrbitMacComposerTextView()
        let coordinator = context.coordinator
        textView.delegate = coordinator
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        _ = textView.updateHeightBounds(minHeight: minHeight, maxHeight: maxHeight)
        textView.sendOnEnter = sendOnEnter
        _ = textView.applyFontIfNeeded(fontSize)

        textView.onSubmitRequested = { [weak coordinator] in
            coordinator?.parent.onSubmit()
        }
        textView.onEscapeKey = { [weak coordinator] in
            coordinator?.parent.onEscapeKey() ?? false
        }
        textView.onHistoryNavigate = { [weak coordinator] delta in
            coordinator?.parent.onHistoryNavigate(delta) ?? false
        }
        textView.onFilesDropped = { [weak coordinator] urls in
            coordinator?.parent.onDropFiles(urls)
        }
        textView.onDragTargetedChanged = { [weak coordinator] targeted in
            coordinator?.parent.onDragTargetedChanged(targeted)
        }
        textView.onMarkedTextStateChanged = { [weak coordinator] marked in
            coordinator?.handleMarkedTextChanged(marked)
        }
        textView.onMeasuredHeightChanged = { [weak coordinator] nextHeight in
            guard let coordinator else { return }
            if abs(coordinator.parent.measuredHeight - nextHeight) > 0.5 {
                coordinator.parent.measuredHeight = nextHeight
            }
        }

        coordinator.lastSyncedText = textView.string
        scrollView.documentView = textView
        coordinator.textView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        guard let textView = scrollView.documentView as? OrbitMacComposerTextView else { return }

        textView.sendOnEnter = sendOnEnter
        let boundsChanged = textView.updateHeightBounds(minHeight: minHeight, maxHeight: maxHeight)
        let fontChanged = textView.applyFontIfNeeded(fontSize)

        let storageLength = textView.textStorage?.length ?? 0
        let matchesLastSynced = (text == coordinator.lastSyncedText && storageLength == text.utf16.count)
        let needsTextReplace = !matchesLastSynced && !textView.hasMarkedText() && (textView.string != text)

        if needsTextReplace {
            textView.resetForProgrammaticReplacement()
            let newLength = (text as NSString).length
            coordinator.isApplyingUpdate = true
            textView.string = text
            coordinator.lastSyncedText = text
            textView.setSelectedRange(NSRange(location: newLength, length: 0))
            coordinator.isApplyingUpdate = false
            let measurement = textView.reportMeasuredHeightIfNeeded(
                forAvailableWidth: scrollView.contentSize.width,
                allowMaxHeightFastPath: false
            )
            if let composerScroll = scrollView as? OrbitMacComposerScrollView {
                composerScroll.syncAfterTextChange(
                    targetHeight: measurement.clampedHeight,
                    rawContentHeight: measurement.rawHeight,
                    isEmpty: text.isEmpty
                )
            } else if text.isEmpty {
                scrollView.contentView.setBoundsOrigin(.zero)
                scrollView.reflectScrolledClipView(scrollView.contentView)
            } else {
                textView.scrollRangeToVisible(textView.selectedRange())
            }
        } else if fontChanged || boundsChanged {
            textView.reportMeasuredHeightIfNeeded(
                forAvailableWidth: scrollView.contentSize.width,
                allowMaxHeightFastPath: false
            )
        }

        if coordinator.lastFocusNonce != focusNonce {
            coordinator.lastFocusNonce = focusNonce
            DispatchQueue.main.async {
                textView.window?.makeFirstResponder(textView)
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: OrbitSideQuestionComposerTextViewBridge
        weak var textView: OrbitMacComposerTextView?
        var lastFocusNonce: Int = 0
        var lastSyncedText: String = ""
        var wasMarkedTextActive: Bool = false
        var isApplyingUpdate: Bool = false

        init(parent: OrbitSideQuestionComposerTextViewBridge) {
            self.parent = parent
        }

        func handleMarkedTextChanged(_ marked: Bool) {
            guard marked != wasMarkedTextActive else { return }
            wasMarkedTextActive = marked
            if parent.hasMarkedText != marked {
                parent.hasMarkedText = marked
            }
            if !marked, let tv = textView {
                let current = tv.string
                lastSyncedText = current
                if parent.text != current {
                    parent.text = current
                    parent.onTextEdited()
                }
            }
        }

        func textDidChange(_ notification: Notification) {
            guard !isApplyingUpdate, let tv = textView else { return }
            let marked = tv.hasMarkedText()
            wasMarkedTextActive = marked
            if parent.hasMarkedText != marked {
                parent.hasMarkedText = marked
            }
            guard !marked else { return }
            let currentText = tv.string
            lastSyncedText = currentText
            if parent.text != currentText {
                parent.text = currentText
                parent.onTextEdited()
            }
        }
    }
}

// MARK: - 3. Full Mission Board (`BOARD.md` Structured Cards, Cached Parsing, Inline Title/Goal, CAS Conflict, Reset, Conflicts, Peers, Activity)

public enum OrbitBoardDerivedStateLogic {
    public struct Snapshot: Equatable, Sendable {
        public let peers: [FfiAgentCard]
        public let activeConflicts: [FfiWorkspaceEvent]
        public let touchedFiles: [String]
        public let sortedRecentEvents: [FfiWorkspaceEvent]

        public init(
            peers: [FfiAgentCard] = [],
            activeConflicts: [FfiWorkspaceEvent] = [],
            touchedFiles: [String] = [],
            sortedRecentEvents: [FfiWorkspaceEvent] = []
        ) {
            self.peers = peers
            self.activeConflicts = activeConflicts
            self.touchedFiles = touchedFiles
            self.sortedRecentEvents = sortedRecentEvents
        }
    }

    public static func derive(
        workspaceId: String,
        agents: [FfiAgentCard],
        events: [FfiWorkspaceEvent]
    ) -> Snapshot {
        guard !workspaceId.isEmpty else { return Snapshot() }

        let peers = agents
            .filter { $0.archivedAtRfc3339 == nil && $0.workspaceId == workspaceId }
            .sorted { $0.updatedAtRfc3339 > $1.updatedAtRfc3339 }

        var resolvedSeqByPath: [String: UInt64] = [:]
        var latestWarningByPath: [String: FfiWorkspaceEvent] = [:]
        for ev in events {
            let key = OrbitPathLogic.normalizePath(ev.filePath ?? ev.summary)
            switch ev.kind {
            case .conflictResolved:
                resolvedSeqByPath[key] = max(resolvedSeqByPath[key] ?? 0, ev.seq)
            case .conflictWarning:
                if let prev = latestWarningByPath[key], prev.seq > ev.seq {
                    continue
                }
                latestWarningByPath[key] = ev
            default:
                break
            }
        }
        let activeConflicts = latestWarningByPath.compactMap { key, ev in
            let resolvedSeq = resolvedSeqByPath[key] ?? 0
            return ev.seq > resolvedSeq ? ev : nil
        }.sorted { $0.seq > $1.seq }

        let sortedAll = events.sorted { $0.seq > $1.seq }
        var seen = Set<String>()
        var touchedFiles: [String] = []
        for ev in sortedAll {
            guard let path = ev.filePath, !path.isEmpty else { continue }
            if seen.insert(path).inserted {
                touchedFiles.append(path)
                if touchedFiles.count >= 24 { break }
            }
        }

        return Snapshot(
            peers: peers,
            activeConflicts: activeConflicts,
            touchedFiles: touchedFiles,
            sortedRecentEvents: Array(sortedAll.prefix(40))
        )
    }
}

private enum OrbitBoardViewMode: String, CaseIterable {
    case structured
    case markdown
}

struct OrbitMacWorkspaceBoardWorkbenchView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences

    @Environment(\.colorScheme) private var colorScheme
    @State private var viewMode: OrbitBoardViewMode = .structured
    @State private var boardDraft: String = ""
    @State private var loadedRevision: UInt64? = nil
    @State private var hasCasConflict: Bool = false
    @State private var serverConflictRevision: UInt64? = nil
    @State private var isSavingBoard: Bool = false

    // M9.4 Cached parsed BOARD.md + sorted peer/conflict/activity arrays (never re-parsed in `body`)
    @State private var cachedParsedBoard = OrbitParsedBoardDocument(extractedGoal: nil, sections: [])
    @State private var cachedDerived = OrbitBoardDerivedStateLogic.Snapshot()

    // Inline workspace title & goal editing
    @State private var isEditingTitle: Bool = false
    @State private var titleDraft: String = ""
    @State private var isEditingGoal: Bool = false
    @State private var goalDraft: String = ""

    // Reset board confirmation sheet
    @State private var isResetSheetOpen: Bool = false
    @State private var resetNewGoalDraft: String = ""
    @State private var resetKeepNotesDraft: String = ""

    // Collapsible Activity feed
    @State private var isActivityExpanded: Bool = true

    private var hostId: String {
        store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId ?? ""
    }

    private var workspaceId: String {
        store.activeWorkspaceId ?? ""
    }

    private var activeWorkspace: FfiWorkspaceSummary? {
        guard !workspaceId.isEmpty else { return nil }
        return store.fleet.hostDetailsById[hostId]?.workspaces.first(where: { $0.workspaceId == workspaceId })
    }

    private var workspaceEvents: [FfiWorkspaceEvent] {
        guard !workspaceId.isEmpty else { return [] }
        return store.fleet.hostDetailsById[hostId]?.workspaceEvents[workspaceId] ?? []
    }

    private var isBoardDirty: Bool {
        let serverContent = store.activeWorkspaceBoard?.content ?? ""
        return viewMode == .markdown && boardDraft != serverContent
    }

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let board = store.activeWorkspaceBoard
        let hostDetail = store.fleet.hostDetailsById[hostId]
        let boardParseKey = "\(workspaceId)::\(board?.revision ?? 0)::\(board?.content.utf8.count ?? 0)::\(board?.content.hashValue ?? 0)"
        let derivedStateKey = "\(hostId)::\(workspaceId)::\(hostDetail?.revision ?? 0)::\(workspaceEvents.count)"

        VStack(spacing: 0) {
            boardHeader(palette: palette, board: board)
            OrbitMacHairline()

            if hasCasConflict {
                casConflictBanner(palette: palette)
                OrbitMacHairline()
            }

            if workspaceId.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "rectangle.3.group")
                        .font(.system(size: 22))
                        .foregroundStyle(palette.fgMuted)
                    Text(OrbitL10n.tr("Select a session inside a Mission Workspace to open its Board"))
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgMuted)
                        .multilineTextAlignment(.center)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if viewMode == .markdown {
                VStack(spacing: 0) {
                    HStack(spacing: 8) {
                        Text(isBoardDirty ? OrbitL10n.tr("Unsaved changes") : OrbitL10n.tr("Editing BOARD.md"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(isBoardDirty ? palette.warning : palette.fgMuted)
                        Spacer()
                        OrbitMacPillButton(
                            title: isSavingBoard ? OrbitL10n.tr("Saving…") : OrbitL10n.tr("Save CAS"),
                            systemImage: "checkmark",
                            isProminent: true
                        ) {
                            Task { @MainActor in
                                await saveBoardWithCas(forceOverwrite: false)
                            }
                        }
                        .disabled(isSavingBoard)
                        OrbitMacPillButton(title: OrbitL10n.tr("Cancel"), systemImage: "xmark") {
                            boardDraft = board?.content ?? ""
                            hasCasConflict = false
                            viewMode = .structured
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(palette.elevated)
                    OrbitMacHairline()

                    TextEditor(text: $boardDraft)
                        .font(.system(size: preferences.density.codeFontSize, design: .monospaced))
                        .scrollContentBackground(.hidden)
                        .background(palette.code)
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        // 1. Editable Mission Goal Card
                        missionGoalCard(
                            palette: palette,
                            goal: activeWorkspace?.missionGoal ?? cachedParsedBoard.extractedGoal ?? ""
                        )

                        // 2. Active File Conflict Alerts
                        if !cachedDerived.activeConflicts.isEmpty {
                            conflictAlertsSection(palette: palette, conflicts: cachedDerived.activeConflicts)
                        }

                        // 3. Structured Board Sections (Decisions / Tasks / Findings / Notes)
                        if cachedParsedBoard.sections.isEmpty {
                            OrbitMacSurfaceCard(cornerRadius: 10, fill: palette.elevated) {
                                HStack(spacing: 8) {
                                    Text(OrbitL10n.tr("No structured BOARD.md entries yet."))
                                        .font(.system(size: 12))
                                        .foregroundStyle(palette.fgMuted)
                                    Spacer()
                                    Button(OrbitL10n.tr("Edit Markdown")) {
                                        boardDraft = board?.content ?? ""
                                        loadedRevision = board?.revision
                                        viewMode = .markdown
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                }
                                .padding(12)
                            }
                        } else {
                            ForEach(cachedParsedBoard.sections) { section in
                                OrbitMacSurfaceCard(cornerRadius: 10, fill: palette.elevated) {
                                    VStack(alignment: .leading, spacing: 6) {
                                        HStack(spacing: 6) {
                                            Image(systemName: iconForBoardSection(section.kind))
                                                .font(.system(size: 11, weight: .semibold))
                                                .foregroundStyle(colorForBoardSection(section.kind, palette: palette))
                                            Text(section.displayTitle)
                                                .font(.system(size: 12, weight: .semibold))
                                                .foregroundStyle(palette.fgPrimary)
                                            Spacer()
                                        }
                                        OrbitAsyncMarkdownPreviewView(
                                            markdown: section.markdown,
                                            density: preferences.density,
                                            compact: true,
                                            store: store,
                                            cacheKey: "board::\(workspaceId)::r\(board?.revision ?? 0)::\(section.id)"
                                        )
                                    }
                                    .padding(12)
                                }
                            }
                        }

                        // 4. Active Peers Roster (+ Spawn Peer + Click to Peer Split)
                        activePeersSection(palette: palette, peers: cachedDerived.peers)

                        // 5. Touched Files Summary
                        if !cachedDerived.touchedFiles.isEmpty {
                            touchedFilesSection(palette: palette, files: cachedDerived.touchedFiles)
                        }

                        // 6. Collapsible Workspace Activity Feed
                        activityFeedSection(
                            palette: palette,
                            totalCount: workspaceEvents.count,
                            sortedEvents: cachedDerived.sortedRecentEvents
                        )
                    }
                    .padding(12)
                }
                .background(palette.drawer)
            }
        }
        .sheet(isPresented: $isResetSheetOpen) {
            resetBoardSheet(palette: palette)
        }
        .onChange(of: boardParseKey, initial: true) { _, _ in
            cachedParsedBoard = OrbitBoardParser.parse(store.activeWorkspaceBoard?.content ?? "")
        }
        .onChange(of: derivedStateKey, initial: true) { _, _ in
            cachedDerived = OrbitBoardDerivedStateLogic.derive(
                workspaceId: workspaceId,
                agents: store.fleet.hostDetailsById[hostId]?.agents ?? [],
                events: workspaceEvents
            )
        }
        .task(id: "\(hostId)::\(workspaceId)") {
            hasCasConflict = false
            isEditingTitle = false
            isEditingGoal = false
            await refreshBoardAndEvents()
            boardDraft = store.activeWorkspaceBoard?.content ?? ""
            loadedRevision = store.activeWorkspaceBoard?.revision
            cachedParsedBoard = OrbitBoardParser.parse(store.activeWorkspaceBoard?.content ?? "")
            cachedDerived = OrbitBoardDerivedStateLogic.derive(
                workspaceId: workspaceId,
                agents: store.fleet.hostDetailsById[hostId]?.agents ?? [],
                events: workspaceEvents
            )
        }
    }

    @ViewBuilder
    private func boardHeader(palette: OrbitPalette, board: FfiWorkspaceBoardSnapshot?) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "rectangle.3.group")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(palette.accentSky)

            if isEditingTitle {
                TextField(OrbitL10n.tr("Workspace title"), text: $titleDraft)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11.5, weight: .semibold))
                    .onSubmit { commitTitleRename() }
                Button(OrbitL10n.tr("Save")) { commitTitleRename() }
                    .controlSize(.mini)
                Button(OrbitL10n.tr("Cancel")) { isEditingTitle = false }
                    .controlSize(.mini)
            } else {
                Button {
                    titleDraft = activeWorkspace?.title ?? ""
                    isEditingTitle = true
                } label: {
                    HStack(spacing: 4) {
                        Text(activeWorkspace?.title ?? "BOARD.md")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                        Image(systemName: "pencil")
                            .font(.system(size: 9))
                            .foregroundStyle(palette.fgFaint)
                    }
                }
                .buttonStyle(.plain)
                .disabled(activeWorkspace == nil)
                .help(OrbitL10n.tr("Rename Workspace"))
            }

            if let rev = board?.revision {
                Text("r\(rev)")
                    .font(.system(size: 10, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(palette.fgMuted)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(palette.subtleFill, in: Capsule())
            }

            if isBoardDirty {
                Circle()
                    .fill(palette.warning)
                    .frame(width: 6, height: 6)
            }

            Spacer(minLength: 4)

            Picker("", selection: Binding(
                get: { viewMode },
                set: { next in
                    if next == .markdown && viewMode != .markdown {
                        boardDraft = store.activeWorkspaceBoard?.content ?? ""
                        loadedRevision = store.activeWorkspaceBoard?.revision
                    }
                    viewMode = next
                }
            )) {
                Text(OrbitL10n.tr("Cards")).tag(OrbitBoardViewMode.structured)
                Text(OrbitL10n.tr("Markdown")).tag(OrbitBoardViewMode.markdown)
            }
            .pickerStyle(.segmented)
            .controlSize(.small)
            .frame(width: 132)

            Button {
                resetNewGoalDraft = activeWorkspace?.missionGoal ?? ""
                resetKeepNotesDraft = ""
                isResetSheetOpen = true
            } label: {
                Image(systemName: "arrow.counterclockwise")
                    .font(.system(size: 10.5))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .disabled(workspaceId.isEmpty)
            .help(OrbitL10n.tr("Reset Board…"))

            Button {
                Task { @MainActor in await refreshBoardAndEvents() }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 10.5))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .help(OrbitL10n.tr("Refresh Board"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(palette.drawer)
    }

    @ViewBuilder
    private func casConflictBanner(palette: OrbitPalette) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundStyle(palette.warning)
            VStack(alignment: .leading, spacing: 1) {
                Text(OrbitL10n.tr("BOARD.md CAS Revision Conflict"))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Text(
                    OrbitL10n.fmt(
                        "Server advanced to r%llu while editing r%llu.",
                        serverConflictRevision ?? (store.activeWorkspaceBoard?.revision ?? 0),
                        loadedRevision ?? 0
                    )
                )
                .font(.system(size: 10.5))
                .foregroundStyle(palette.fgSecondary)
            }
            Spacer(minLength: 4)
            Button(OrbitL10n.tr("Copy Mine")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(boardDraft, forType: .string)
                store.showToast(OrbitL10n.tr("Copied your draft to clipboard"), style: .info)
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)

            Button(OrbitL10n.tr("Reload Latest")) {
                boardDraft = store.activeWorkspaceBoard?.content ?? ""
                loadedRevision = store.activeWorkspaceBoard?.revision
                hasCasConflict = false
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)

            Button(OrbitL10n.tr("Force Overwrite")) {
                Task { @MainActor in
                    await saveBoardWithCas(forceOverwrite: true)
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(palette.warning)
            .controlSize(.mini)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(palette.warning.opacity(0.12))
    }

    @ViewBuilder
    private func missionGoalCard(palette: OrbitPalette, goal: String) -> some View {
        OrbitMacSurfaceCard(cornerRadius: 10, fill: palette.elevated) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "target")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.accentSky)
                    Text(OrbitL10n.tr("Mission Goal"))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                    Spacer()
                    if !isEditingGoal {
                        Button(OrbitL10n.tr("Edit")) {
                            goalDraft = goal
                            isEditingGoal = true
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.accentSky)
                    }
                }

                if isEditingGoal {
                    TextField(OrbitL10n.tr("Describe the shared mission goal…"), text: $goalDraft, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                        .lineLimit(2...5)
                    HStack(spacing: 6) {
                        Spacer()
                        Button(OrbitL10n.tr("Cancel")) { isEditingGoal = false }
                            .controlSize(.small)
                        Button(OrbitL10n.tr("Save Goal")) {
                            commitGoalUpdate()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                } else {
                    Text(goal.isEmpty ? OrbitL10n.tr("No mission goal set yet. Click Edit to define the shared objective.") : goal)
                        .font(.system(size: 12))
                        .foregroundStyle(goal.isEmpty ? palette.fgMuted : palette.fgSecondary)
                        .textSelection(.enabled)
                }
            }
            .padding(12)
        }
    }

    @ViewBuilder
    private func conflictAlertsSection(palette: OrbitPalette, conflicts: [FfiWorkspaceEvent]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(
                    OrbitL10n.fmt("File Conflicts (%d)", conflicts.count),
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(palette.danger)
                Spacer()
                if conflicts.count > 1 {
                    Button(OrbitL10n.tr("Mark All Resolved")) {
                        store.resolveWorkspaceConflict(hostId: hostId, workspaceId: workspaceId, filePath: nil)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }

            ForEach(conflicts, id: \.seq) { conflict in
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        if let path = conflict.filePath, !path.isEmpty {
                            Text(path)
                                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)
                        }
                        Text(conflict.summary)
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgSecondary)
                    }
                    Spacer(minLength: 6)
                    Button(OrbitL10n.tr("Mark Resolved")) {
                        store.resolveWorkspaceConflict(
                            hostId: hostId,
                            workspaceId: workspaceId,
                            filePath: conflict.filePath
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                }
                .padding(10)
                .background(palette.danger.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(palette.danger.opacity(0.28), lineWidth: 0.5)
                )
            }
        }
    }

    @ViewBuilder
    private func activePeersSection(palette: OrbitPalette, peers: [FfiAgentCard]) -> some View {
        OrbitMacSurfaceCard(cornerRadius: 10, fill: palette.elevated) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label(
                        OrbitL10n.fmt("Active Peers (%d)", peers.count),
                        systemImage: "person.2.fill"
                    )
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                    Spacer()
                    Button {
                        let cwd = activeWorkspace?.cwd ?? store.activeCwd
                        store.spawnWorkspacePeer(hostId: hostId, workspaceId: workspaceId, cwd: cwd)
                    } label: {
                        Label(OrbitL10n.tr("Spawn Peer"), systemImage: "plus")
                            .font(.system(size: 10.5, weight: .semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }

                if peers.isEmpty {
                    Text(OrbitL10n.tr("No active peers in this mission workspace."))
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.fgMuted)
                } else {
                    let peerAvatars = OrbitSubagentAvatarRoster.assign(seeds: peers.map(\.agentId))
                    VStack(spacing: 4) {
                        ForEach(peers, id: \.agentId) { peer in
                            let label = peer.handle.map { "@\($0)" } ?? (peer.title.isEmpty ? peer.agentId : peer.title)
                            let isCurrentMain = store.activeScope?.agentId == peer.agentId && store.activeScope?.hostId == hostId
                            let peerStatus = orbitPeerAvatarStatus(for: peer)
                            HStack(spacing: 8) {
                                OrbitSubagentAvatarView(
                                    seed: peer.agentId,
                                    size: 22,
                                    assetOverride: peerAvatars[peer.agentId],
                                    status: peerStatus,
                                    showStatusBadge: peerStatus.isTerminal
                                )
                                VStack(alignment: .leading, spacing: 1.5) {
                                    Text(label)
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundStyle(palette.fgPrimary)
                                        .lineLimit(1)
                                    HStack(spacing: 4) {
                                        OrbitProviderIcon(provider: peer.provider, size: 11)
                                        if let branch = peer.worktreeBranch, !branch.isEmpty {
                                            Text(branch)
                                                .font(.system(size: 10, design: .monospaced))
                                                .foregroundStyle(palette.fgMuted)
                                                .lineLimit(1)
                                        }
                                    }
                                }
                                Spacer(minLength: 4)
                                if isCurrentMain {
                                    Text(OrbitL10n.tr("Main"))
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .foregroundStyle(palette.fgMuted)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 2)
                                        .background(palette.subtleFill, in: Capsule())
                                } else {
                                    Button(OrbitL10n.tr("Split")) {
                                        store.openInspectorTab(
                                            .peerSplit,
                                            title: label,
                                            targetId: "\(hostId)::\(peer.agentId)"
                                        )
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(palette.drawer, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if !isCurrentMain {
                                    store.openInspectorTab(
                                        .peerSplit,
                                        title: label,
                                        targetId: "\(hostId)::\(peer.agentId)"
                                    )
                                }
                            }
                        }
                    }
                }
            }
            .padding(12)
        }
    }

    @ViewBuilder
    private func touchedFilesSection(palette: OrbitPalette, files: [String]) -> some View {
        OrbitMacSurfaceCard(cornerRadius: 10, fill: palette.elevated) {
            VStack(alignment: .leading, spacing: 6) {
                Label(
                    OrbitL10n.fmt("Touched Files (%d)", files.count),
                    systemImage: "doc.badge.gearshape"
                )
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(palette.fgPrimary)

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 6)], alignment: .leading, spacing: 6) {
                    ForEach(files, id: \.self) { path in
                        Button {
                            store.openInspectorTab(.fileViewer, title: OrbitPathLogic.basename(path), targetId: path)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: OrbitFileTreeModel.sfSymbolName(forFilename: OrbitPathLogic.basename(path)))
                                    .font(.system(size: 10))
                                    .foregroundStyle(palette.fgMuted)
                                Text(OrbitPathLogic.basename(path))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(palette.fgPrimary)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(palette.drawer, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .help(path)
                    }
                }
            }
            .padding(12)
        }
    }

    @ViewBuilder
    private func activityFeedSection(
        palette: OrbitPalette,
        totalCount: Int,
        sortedEvents: [FfiWorkspaceEvent]
    ) -> some View {
        OrbitMacSurfaceCard(cornerRadius: 10, fill: palette.elevated) {
            VStack(alignment: .leading, spacing: 6) {
                Button {
                    isActivityExpanded.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isActivityExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                        Text(OrbitL10n.fmt("Workspace Activity (%d)", totalCount))
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(palette.fgPrimary)
                        Spacer()
                    }
                }
                .buttonStyle(.plain)

                if isActivityExpanded {
                    if sortedEvents.isEmpty {
                        Text(OrbitL10n.tr("No workspace activity recorded yet."))
                            .font(.system(size: 11.5))
                            .foregroundStyle(palette.fgMuted)
                    } else {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(sortedEvents, id: \.seq) { ev in
                                HStack(alignment: .top, spacing: 7) {
                                    Image(systemName: iconForWorkspaceEvent(ev.kind))
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(colorForWorkspaceEvent(ev.kind, palette: palette))
                                        .padding(.top, 2)
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 5) {
                                            if let handle = ev.agentHandle, !handle.isEmpty {
                                                Text("@\(handle)")
                                                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                                    .foregroundStyle(palette.accentSky)
                                            }
                                            Text(ev.summary)
                                                .font(.system(size: 11.5))
                                                .foregroundStyle(palette.fgPrimary)
                                                .lineLimit(2)
                                        }
                                        if let file = ev.filePath, !file.isEmpty {
                                            Button {
                                                store.openInspectorTab(.fileViewer, title: OrbitPathLogic.basename(file), targetId: file)
                                            } label: {
                                                Text(file)
                                                    .font(.system(size: 10, design: .monospaced))
                                                    .foregroundStyle(palette.fgMuted)
                                                    .lineLimit(1)
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                    Spacer(minLength: 4)
                                    Text(OrbitMacSidebarPresentation.formatCompactRelativeTime(rfc3339: ev.createdAtRfc3339))
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(palette.fgFaint)
                                }
                            }
                        }
                    }
                }
            }
            .padding(12)
        }
    }

    @ViewBuilder
    private func resetBoardSheet(palette: OrbitPalette) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(OrbitL10n.tr("Reset Mission Board"))
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(palette.fgPrimary)

            Text(OrbitL10n.tr("Clears BOARD.md to a fresh mission template. Optionally set a new goal or preserve key notes."))
                .font(.system(size: 12))
                .foregroundStyle(palette.fgSecondary)

            VStack(alignment: .leading, spacing: 4) {
                Text(OrbitL10n.tr("New Goal (Optional)"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                TextField(OrbitL10n.tr("Leave empty to keep current goal…"), text: $resetNewGoalDraft)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(OrbitL10n.tr("Keep Notes (Optional)"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                TextField(OrbitL10n.tr("Notes or constraints to carry forward…"), text: $resetKeepNotesDraft, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(2...4)
            }

            HStack {
                Spacer()
                Button(OrbitL10n.tr("Cancel")) {
                    isResetSheetOpen = false
                }
                Button(OrbitL10n.tr("Reset Board"), role: .destructive) {
                    let goal = resetNewGoalDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    let notes = resetKeepNotesDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    isResetSheetOpen = false
                    Task { @MainActor in
                        await store.resetActiveWorkspaceBoard(
                            hostId: hostId,
                            workspaceId: workspaceId,
                            newGoal: goal.isEmpty ? nil : goal,
                            keepNotes: notes.isEmpty ? nil : notes
                        )
                        hasCasConflict = false
                        boardDraft = store.activeWorkspaceBoard?.content ?? ""
                        loadedRevision = store.activeWorkspaceBoard?.revision
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(palette.danger)
            }
        }
        .padding(18)
        .frame(width: 400)
    }

    private func refreshBoardAndEvents() async {
        await store.refreshWorkspaceBoard()
        guard let core = store.session?.core, !hostId.isEmpty, !workspaceId.isEmpty else { return }
        let hid = hostId
        let wid = workspaceId
        await OrbitCoreExecutor.shared.run(lane: .utility) {
            core.fetchWorkspaceEvents(hostId: hid, workspaceId: wid, limit: 60)
        }
        await store.fleet.refreshHostDetail(hostId: hid, core: core)
    }

    private func saveBoardWithCas(forceOverwrite: Bool) async {
        guard let core = store.session?.core, !hostId.isEmpty, !workspaceId.isEmpty else { return }
        isSavingBoard = true
        defer { isSavingBoard = false }
        let expectedRev: UInt64? = forceOverwrite ? nil : loadedRevision
        let hid = hostId
        let wid = workspaceId
        let content = boardDraft
        do {
            let outcome = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.updateWorkspaceBoardCas(
                    req: FfiUpdateWorkspaceBoardCasRequest(
                        hostId: hid,
                        workspaceId: wid,
                        content: content,
                        section: nil,
                        expectedRevision: expectedRev,
                        updatedBy: "macos-user"
                    )
                )
            }
            store.activeWorkspaceBoard = outcome.board
            if outcome.conflict {
                hasCasConflict = true
                serverConflictRevision = outcome.board.revision
                store.showToast(OrbitL10n.tr("BOARD.md conflict — choose Reload Latest or Force Overwrite"), style: .warning)
            } else {
                hasCasConflict = false
                serverConflictRevision = nil
                loadedRevision = outcome.board.revision
                boardDraft = outcome.board.content
                viewMode = .structured
                store.showToast(OrbitL10n.tr("Saved BOARD.md"), style: .success)
            }
        } catch {
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func commitTitleRename() {
        let trimmed = titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        isEditingTitle = false
        guard !trimmed.isEmpty, !hostId.isEmpty, !workspaceId.isEmpty else { return }
        store.renameWorkspace(hostId: hostId, workspaceId: workspaceId, title: trimmed)
    }

    private func commitGoalUpdate() {
        let trimmed = goalDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        isEditingGoal = false
        guard let core = store.session?.core, !hostId.isEmpty, !workspaceId.isEmpty else { return }
        let hid = hostId
        let wid = workspaceId
        Task { @MainActor in
            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.updateWorkspaceGoal(hostId: hid, workspaceId: wid, goal: trimmed)
            }
            await store.fleet.refreshHostDetail(hostId: hid, core: core)
            store.showToast(OrbitL10n.tr("Updated mission goal"), style: .success)
        }
    }

    private func iconForBoardSection(_ kind: OrbitBoardSectionKind) -> String {
        switch kind {
        case .decisions: return "checkmark.seal"
        case .tasks: return "checklist"
        case .findings: return "lightbulb"
        case .custom: return "doc.text"
        }
    }

    private func colorForBoardSection(_ kind: OrbitBoardSectionKind, palette: OrbitPalette) -> Color {
        switch kind {
        case .decisions: return palette.accentSky
        case .tasks: return palette.direct
        case .findings: return palette.warning
        case .custom: return palette.fgMuted
        }
    }

    private func iconForWorkspaceEvent(_ kind: FfiWorkspaceEventKind) -> String {
        switch kind {
        case .peerJoined: return "person.badge.plus"
        case .peerFinished: return "checkmark.circle"
        case .boardUpdated: return "rectangle.3.group"
        case .peerMessage: return "bubble.left"
        case .fileEdited: return "doc.badge.gearshape"
        case .conflictWarning: return "exclamationmark.triangle.fill"
        case .conflictResolved: return "checkmark.shield"
        case .workspaceMerged: return "arrow.triangle.merge"
        }
    }

    private func colorForWorkspaceEvent(_ kind: FfiWorkspaceEventKind, palette: OrbitPalette) -> Color {
        switch kind {
        case .conflictWarning: return palette.danger
        case .conflictResolved, .peerFinished, .workspaceMerged: return palette.direct
        case .boardUpdated, .peerJoined: return palette.accentSky
        default: return palette.fgMuted
        }
    }
}

// MARK: - 4. Upgraded Workspace Scripts Panel (Live Status, :port, proxyUrl, Tunnel Preview, Restart, ANSI Log Tail)

struct OrbitMacScriptsWorkbenchView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences

    @Environment(\.colorScheme) private var colorScheme
    @State private var busyScriptNames: Set<String> = []
    @State private var expandedLogScripts: Set<String> = []
    @State private var tunnelingScriptNames: Set<String> = []

    private var hostId: String {
        store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId ?? ""
    }

    private var isRemoteHost: Bool {
        guard let host = store.fleet.hosts.first(where: { $0.hostId == hostId }) else { return false }
        return !host.isLocal
    }

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let scripts = store.activeWorkspaceScripts
        let runningCount = scripts.filter { $0.status == .running }.count

        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "play.square.stack")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.accentSky)
                Text(OrbitL10n.tr("Workspace Scripts"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                if !scripts.isEmpty {
                    Text("\(runningCount)/\(scripts.count)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(runningCount > 0 ? palette.direct : palette.fgMuted)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background((runningCount > 0 ? palette.direct : palette.fgMuted).opacity(0.12), in: Capsule())
                }
                Spacer()
                Button {
                    Task { @MainActor in await store.refreshWorkspaceScripts() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgMuted)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(palette.drawer)

            OrbitMacHairline()

            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if scripts.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "play.square.stack")
                                .font(.system(size: 22))
                                .foregroundStyle(palette.fgMuted)
                            Text(OrbitL10n.tr("No workspace scripts detected in this workspace."))
                                .font(.system(size: 12))
                                .foregroundStyle(palette.fgMuted)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 28)
                    } else {
                        ForEach(scripts, id: \.name) { script in
                            scriptRowCard(script: script, palette: palette)
                        }
                    }
                }
                .padding(12)
            }
        }
        .task(id: "\(hostId)::\(store.activeWorkspaceId ?? "")") {
            await store.refreshWorkspaceScripts()
        }
    }

    @ViewBuilder
    private func scriptRowCard(script: FfiWorkspaceScriptInfo, palette: OrbitPalette) -> some View {
        let isBusy = busyScriptNames.contains(script.name)
        let isLogExpanded = expandedLogScripts.contains(script.name)
        let statusColor: Color = {
            switch script.status {
            case .running: return palette.direct
            case .failed: return palette.danger
            case .stopped: return palette.fgFaint
            }
        }()

        OrbitMacSurfaceCard(cornerRadius: 9, fill: palette.elevated) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 7) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 7, height: 7)

                    Text(script.name)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)

                    if let port = script.port {
                        Text(":\(port)")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(palette.accentSky)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(palette.accentSky.opacity(0.12), in: Capsule())
                    }

                    Spacer(minLength: 4)

                    if script.status == .running {
                        Button {
                            restartScript(script.name)
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                                .frame(width: 22, height: 22)
                        }
                        .buttonStyle(.plain)
                        .disabled(isBusy)
                        .help(OrbitL10n.tr("Restart Script"))

                        OrbitMacPillButton(title: OrbitL10n.tr("Stop"), systemImage: "stop.fill", tint: palette.danger) {
                            stopScript(script.name)
                        }
                        .disabled(isBusy)
                    } else {
                        OrbitMacPillButton(
                            title: isBusy ? OrbitL10n.tr("Starting…") : OrbitL10n.tr("Start"),
                            systemImage: "play.fill",
                            isProminent: true
                        ) {
                            startScript(script.name)
                        }
                        .disabled(isBusy)
                    }
                }

                Text(script.command)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(2)

                // Clickable Proxy URL, Remote Tunnel Preview, Copy URL, & Live Log Tail toggle
                HStack(spacing: 6) {
                    if let proxyUrl = script.proxyUrl, !proxyUrl.isEmpty, script.status == .running {
                        Button {
                            if isRemoteHost, let port = script.port {
                                openTunneledPreview(scriptName: script.name, port: port)
                            } else {
                                store.openInspectorTab(.browser, title: script.name, targetId: proxyUrl)
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "globe")
                                    .font(.system(size: 10))
                                Text(proxyUrl.replacingOccurrences(of: "http://", with: "").replacingOccurrences(of: "https://", with: ""))
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(palette.accentSky)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(palette.accentSky.opacity(0.11), in: Capsule())
                        }
                        .buttonStyle(.plain)

                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(proxyUrl, forType: .string)
                            store.showToast(OrbitL10n.tr("Copied service URL"), style: .info)
                        } label: {
                            Image(systemName: "doc.on.doc")
                                .font(.system(size: 10))
                                .foregroundStyle(palette.fgMuted)
                        }
                        .buttonStyle(.plain)
                        .help(OrbitL10n.tr("Copy URL"))
                    }

                    if isRemoteHost, let port = script.port, script.status == .running {
                        let isTunneling = tunnelingScriptNames.contains(script.name)
                        Button {
                            openTunneledPreview(scriptName: script.name, port: port)
                        } label: {
                            HStack(spacing: 4) {
                                if isTunneling {
                                    ProgressView().controlSize(.mini).scaleEffect(0.6)
                                } else {
                                    Image(systemName: "network.badge.shield.half.filled")
                                        .font(.system(size: 10))
                                }
                                Text(OrbitL10n.tr("Tunnel Preview"))
                                    .font(.system(size: 10.5, weight: .medium))
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .disabled(isTunneling)
                    }

                    Spacer(minLength: 4)

                    if let tid = script.terminalId, !tid.isEmpty {
                        Button {
                            if isLogExpanded {
                                expandedLogScripts.remove(script.name)
                            } else {
                                expandedLogScripts.insert(script.name)
                            }
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: isLogExpanded ? "chevron.down" : "chevron.right")
                                    .font(.system(size: 8.5, weight: .semibold))
                                Text(OrbitL10n.tr("Tail"))
                                    .font(.system(size: 10.5, weight: .medium))
                            }
                            .foregroundStyle(palette.fgSecondary)
                        }
                        .buttonStyle(.plain)

                        Button {
                            store.openInspectorTab(.terminal, title: script.name, targetId: tid)
                        } label: {
                            Label(OrbitL10n.tr("Terminal"), systemImage: "terminal")
                                .font(.system(size: 10.5, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }

                if let err = script.lastError, !err.isEmpty {
                    Text(err)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(palette.danger)
                        .padding(6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(palette.danger.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }

                if isLogExpanded, let tid = script.terminalId, !tid.isEmpty {
                    OrbitScriptAnsiLogTailView(
                        store: store,
                        hostId: hostId,
                        terminalId: tid,
                        desktop: store.desktopBridge,
                        palette: palette
                    )
                }
            }
            .padding(10)
        }
    }

    private func startScript(_ name: String) {
        busyScriptNames.insert(name)
        store.startWorkspaceScript(name: name)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 600_000_000)
            busyScriptNames.remove(name)
        }
    }

    private func stopScript(_ name: String) {
        busyScriptNames.insert(name)
        store.stopWorkspaceScript(name: name)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 600_000_000)
            busyScriptNames.remove(name)
        }
    }

    private func restartScript(_ name: String) {
        busyScriptNames.insert(name)
        Task { @MainActor in
            store.stopWorkspaceScript(name: name)
            try? await Task.sleep(nanoseconds: 500_000_000)
            store.startWorkspaceScript(name: name)
            try? await Task.sleep(nanoseconds: 600_000_000)
            busyScriptNames.remove(name)
        }
    }

    private func openTunneledPreview(scriptName: String, port: UInt16) {
        guard !hostId.isEmpty else { return }
        tunnelingScriptNames.insert(scriptName)
        Task { @MainActor in
            defer { tunnelingScriptNames.remove(scriptName) }
            if let localUrl = await store.openRemotePreviewTunnel(hostId: hostId, port: port), !localUrl.isEmpty {
                store.openInspectorTab(.browser, title: scriptName, targetId: localUrl)
            }
        }
    }
}

private struct OrbitScriptAnsiLogTailView: View {
    let store: OrbitMacAppStore
    let hostId: String
    let terminalId: String
    let desktop: OrbitDesktopCore?
    let palette: OrbitPalette

    @State private var parsedLines: [OrbitParsedAnsiLogLine] = []

    var body: some View {
        let isAppVisible = OrbitMacAppVisibilityState.shared.isVisible

        VStack(alignment: .leading, spacing: 2) {
            if parsedLines.isEmpty {
                Text(OrbitL10n.tr("No buffered output yet — open Terminal to stream live logs."))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(palette.fgMuted)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(Array(parsedLines.enumerated()), id: \.offset) { _, line in
                            Text(ansiAttributedString(line))
                                .textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 130)
            }
        }
        .padding(8)
        .background(palette.code, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .task(id: "\(hostId)::\(terminalId)::\(isAppVisible)") {
            guard isAppVisible else { return }
            await refreshTail()
            while !Task.isCancelled && OrbitMacAppVisibilityState.shared.isVisible {
                do {
                    try await Task.sleep(nanoseconds: 1_500_000_000)
                } catch {
                    break
                }
                guard !Task.isCancelled && OrbitMacAppVisibilityState.shared.isVisible else { break }
                await refreshTail()
            }
        }
    }

    private func refreshTail() async {
        let surface = OrbitTerminalSurfaceRegistry.shared.existingSurface(hostId: hostId, terminalId: terminalId)
        let localTail = surface?.recentPlainTail(maxLines: 40) ?? ""
        let rawText: String
        if !localTail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            rawText = localTail
        } else {
            let remoteLines = await store.fetchHostTerminalScrollbackLines(hostId: hostId)
            rawText = remoteLines.suffix(40).joined(separator: "\n")
        }
        guard !Task.isCancelled else { return }
        let parsed = OrbitAnsiParser.parseLogLines(rawText)
        if parsed != parsedLines {
            parsedLines = parsed
        }
    }

    private func ansiAttributedString(_ line: OrbitParsedAnsiLogLine) -> AttributedString {
        guard let spans = line.spans, !spans.isEmpty else {
            var plain = AttributedString(line.plain.isEmpty ? " " : line.plain)
            plain.swiftUI.font = .system(size: 10.5, design: .monospaced)
            plain.swiftUI.foregroundColor = palette.fgPrimary
            return plain
        }
        var combined = AttributedString()
        for span in spans {
            var segment = AttributedString(span.text)
            var font = Font.system(size: 10.5, design: .monospaced)
            if span.style?.bold == true {
                font = font.bold()
            }
            if span.style?.italic == true {
                font = font.italic()
            }
            segment.swiftUI.font = font

            if let fg = span.style?.fg {
                let color = Color(hex: OrbitAnsiParser.resolveColorHex(fg, isDark: palette.isDark))
                segment.swiftUI.foregroundColor = span.style?.dim == true ? color.opacity(0.65) : color
            } else {
                segment.swiftUI.foregroundColor = span.style?.dim == true ? palette.fgMuted : palette.fgPrimary
            }
            if let bg = span.style?.bg {
                segment.swiftUI.backgroundColor = Color(hex: OrbitAnsiParser.resolveColorHex(bg, isDark: palette.isDark))
            }
            if span.style?.underline == true {
                segment.swiftUI.underlineStyle = .single
            }
            if span.style?.strike == true {
                segment.swiftUI.strikethroughStyle = .single
            }
            combined.append(segment)
        }
        return combined
    }
}

// MARK: - 5. Strictly Sandboxed `WKWebView` Policy (Preserved Public Test Contract!)

public enum OrbitSandboxedWebPolicy {
    /// Strict scheme allowlist for sandboxed `WKWebView` panes (MCP Apps & Browser Preview):
    /// - When `isInlineHtmlMode == true` (untrusted HTML artifact loaded with `baseURL: nil`),
    ///   ONLY `about:blank` is permitted so artifacts cannot redirect to external `https://` or
    ///   loopback `http://127.0.0.1` services!
    /// - In Browser Preview mode, allows `https://`, loopback `http://`, and `about:blank`;
    ///   strictly blocks `file://`, `data:text/html`, `javascript:`, and arbitrary OS schemes.
    public static func isAllowedNavigationURL(_ url: URL, isInlineHtmlMode: Bool = false) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        if isInlineHtmlMode {
            return scheme == "about" && url.absoluteString.lowercased() == "about:blank"
        }
        switch scheme {
        case "https":
            guard let host = url.host, !host.isEmpty else { return false }
            return true
        case "about":
            return url.absoluteString.lowercased() == "about:blank"
        case "http":
            guard let host = url.host?.lowercased(), !host.isEmpty else { return false }
            return host == "127.0.0.1" || host == "localhost" || host == "::1" || host.hasSuffix(".local")
        default:
            return false
        }
    }

    /// Zero-copy first non-whitespace UTF-8 byte HTML detector (skips optional UTF-8 BOM, never
    /// allocates a trimmed copy of a multi-megabyte artifact just to check for a leading `<`).
    public static func looksLikeInlineHtml(_ content: String) -> Bool {
        let utf8 = content.utf8
        var idx = utf8.startIndex
        if utf8.count >= 3 {
            let b0 = utf8[idx]
            let i1 = utf8.index(after: idx)
            let b1 = utf8[i1]
            let i2 = utf8.index(after: i1)
            let b2 = utf8[i2]
            if b0 == 0xEF && b1 == 0xBB && b2 == 0xBF {
                idx = utf8.index(after: i2)
            }
        }
        while idx < utf8.endIndex {
            let byte = utf8[idx]
            if byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D {
                idx = utf8.index(after: idx)
                continue
            }
            return byte == 0x3C // '<'
        }
        return false
    }
}

// MARK: - 6. SEP-1865 MCP Apps `WKScriptMessageHandler` Bridge (`OrbitMcpAppWebView`)

public enum OrbitMcpUnboundErrorLogic {
    public static func isUnboundServerError(_ message: String) -> Bool {
        let lower = message.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        return lower.contains("unbound")
            || lower.contains("not bound")
            || lower.contains("no owning mcp")
            || lower.contains("owning mcp server")
            || lower.contains("no mcp server")
            || lower.contains("server not found")
            || lower.contains("server is not enabled")
    }
}

public struct OrbitArtifactDiffLine: Identifiable, Equatable, Hashable, Sendable {
    public enum Kind: Equatable, Hashable, Sendable {
        case unchanged
        case added
        case removed
    }

    public let id: Int
    public let kind: Kind
    public let oldLineNumber: Int?
    public let newLineNumber: Int?
    public let text: String

    public init(
        id: Int,
        kind: Kind,
        oldLineNumber: Int?,
        newLineNumber: Int?,
        text: String
    ) {
        self.id = id
        self.kind = kind
        self.oldLineNumber = oldLineNumber
        self.newLineNumber = newLineNumber
        self.text = text
    }
}

public enum OrbitArtifactRevisionDiffLogic {
    public struct DiffResult: Equatable, Sendable {
        public let lines: [OrbitArtifactDiffLine]
        public let additions: Int
        public let deletions: Int
        public let truncated: Bool

        public init(lines: [OrbitArtifactDiffLine], additions: Int, deletions: Int, truncated: Bool) {
            self.lines = lines
            self.additions = additions
            self.deletions = deletions
            self.truncated = truncated
        }
    }

    /// Computes a bounded line diff (LCS when within safe matrix budget, linear fallback for huge revisions).
    public static func diff(oldText: String, newText: String, maxLinesPerSide: Int = 600) -> DiffResult {
        let oldAll = oldText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        let newAll = newText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)

        let truncated = oldAll.count > maxLinesPerSide || newAll.count > maxLinesPerSide
        let oldLines = truncated ? Array(oldAll.prefix(maxLinesPerSide)) : oldAll
        let newLines = truncated ? Array(newAll.prefix(maxLinesPerSide)) : newAll

        let m = oldLines.count
        let n = newLines.count

        // Fast trim of common prefix & suffix so edits in big files stay ultra-fast.
        var prefixLen = 0
        while prefixLen < m && prefixLen < n && oldLines[prefixLen] == newLines[prefixLen] {
            prefixLen += 1
        }
        var suffixLen = 0
        while suffixLen < (m - prefixLen)
                && suffixLen < (n - prefixLen)
                && oldLines[m - 1 - suffixLen] == newLines[n - 1 - suffixLen] {
            suffixLen += 1
        }

        let midOld = Array(oldLines[prefixLen..<(m - suffixLen)])
        let midNew = Array(newLines[prefixLen..<(n - suffixLen)])

        var output: [OrbitArtifactDiffLine] = []
        var nextId = 0
        var additions = 0
        var deletions = 0

        for idx in 0..<prefixLen {
            output.append(
                OrbitArtifactDiffLine(
                    id: nextId,
                    kind: .unchanged,
                    oldLineNumber: idx + 1,
                    newLineNumber: idx + 1,
                    text: oldLines[idx]
                )
            )
            nextId += 1
        }

        let mo = midOld.count
        let mn = midNew.count
        if mo == 0 && mn == 0 {
            // Identical
        } else if mo * mn <= 160_000 {
            // Exact Myers/DP LCS over middle window
            var dp = Array(repeating: Array(repeating: 0, count: mn + 1), count: mo + 1)
            if mo > 0 && mn > 0 {
                for i in stride(from: mo - 1, through: 0, by: -1) {
                    for j in stride(from: mn - 1, through: 0, by: -1) {
                        if midOld[i] == midNew[j] {
                            dp[i][j] = dp[i + 1][j + 1] + 1
                        } else {
                            dp[i][j] = max(dp[i + 1][j], dp[i][j + 1])
                        }
                    }
                }
            }

            var i = 0
            var j = 0
            while i < mo || j < mn {
                if i < mo && j < mn && midOld[i] == midNew[j] {
                    output.append(
                        OrbitArtifactDiffLine(
                            id: nextId,
                            kind: .unchanged,
                            oldLineNumber: prefixLen + i + 1,
                            newLineNumber: prefixLen + j + 1,
                            text: midOld[i]
                        )
                    )
                    nextId += 1
                    i += 1
                    j += 1
                } else if j < mn && (i == mo || dp[i][j + 1] >= dp[i + 1][j]) {
                    output.append(
                        OrbitArtifactDiffLine(
                            id: nextId,
                            kind: .added,
                            oldLineNumber: nil,
                            newLineNumber: prefixLen + j + 1,
                            text: midNew[j]
                        )
                    )
                    additions += 1
                    nextId += 1
                    j += 1
                } else {
                    output.append(
                        OrbitArtifactDiffLine(
                            id: nextId,
                            kind: .removed,
                            oldLineNumber: prefixLen + i + 1,
                            newLineNumber: nil,
                            text: midOld[i]
                        )
                    )
                    deletions += 1
                    nextId += 1
                    i += 1
                }
            }
        } else {
            // Linear fallback for massive diverged middle chunks
            for i in 0..<mo {
                output.append(
                    OrbitArtifactDiffLine(
                        id: nextId,
                        kind: .removed,
                        oldLineNumber: prefixLen + i + 1,
                        newLineNumber: nil,
                        text: midOld[i]
                    )
                )
                deletions += 1
                nextId += 1
            }
            for j in 0..<mn {
                output.append(
                    OrbitArtifactDiffLine(
                        id: nextId,
                        kind: .added,
                        oldLineNumber: nil,
                        newLineNumber: prefixLen + j + 1,
                        text: midNew[j]
                    )
                )
                additions += 1
                nextId += 1
            }
        }

        for s in 0..<suffixLen {
            let oldIdx = m - suffixLen + s
            let newIdx = n - suffixLen + s
            output.append(
                OrbitArtifactDiffLine(
                    id: nextId,
                    kind: .unchanged,
                    oldLineNumber: oldIdx + 1,
                    newLineNumber: newIdx + 1,
                    text: oldLines[oldIdx]
                )
            )
            nextId += 1
        }

        return DiffResult(lines: output, additions: additions, deletions: deletions, truncated: truncated)
    }
}

private enum OrbitMcpPendingConfirmation: Equatable {
    case openLink(rpcId: String, url: URL)
    case message(rpcId: String, text: String)
    case updateModelContext(rpcId: String, note: String)
    case toolCall(rpcId: String, name: String, argumentsJson: String, preview: String)
}

private struct OrbitMcpUnboundToolFallback: Equatable {
    let toolName: String
    let argumentsJson: String
    let errorMessage: String
}

@MainActor
@Observable
private final class OrbitMcpAppBridgeState {
    static let clickjackLockDuration: TimeInterval = 0.30

    var pendingConfirmation: OrbitMcpPendingConfirmation? = nil {
        didSet {
            if pendingConfirmation != nil && pendingConfirmation != oldValue {
                confirmReadyAt = Date().addingTimeInterval(Self.clickjackLockDuration)
            } else if pendingConfirmation == nil {
                confirmReadyAt = .distantPast
            }
        }
    }
    var confirmReadyAt: Date = .distantPast
    var unboundToolFallback: OrbitMcpUnboundToolFallback? = nil
    var requestedHeight: CGFloat? = nil
    var isInitialized: Bool = false
    var isExecutingTool: Bool = false
    var lastStatusMessage: String? = nil

    @ObservationIgnored
    var resolveConfirmation: ((Bool, Bool) -> Void)? = nil

    @ObservationIgnored
    var activeBridgeOwner: ObjectIdentifier? = nil
}

@MainActor
private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?

    init(target: WKScriptMessageHandler) {
        self.target = target
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

private struct OrbitMcpAppWebView: NSViewRepresentable {
    let htmlContent: String
    let contentKey: String
    let hostId: String
    let artifactId: String
    let artifactVersion: UInt32
    let isDark: Bool
    let enableMcpBridge: Bool
    let desktop: OrbitDesktopCore?
    let bridgeState: OrbitMcpAppBridgeState

    private static let handlerName = "orbitMcpBridge"

    func makeCoordinator() -> Coordinator {
        Coordinator(
            hostId: hostId,
            artifactId: artifactId,
            artifactVersion: artifactVersion,
            isDark: isDark,
            enableMcpBridge: enableMcpBridge,
            desktop: enableMcpBridge ? desktop : nil,
            bridgeState: bridgeState
        )
    }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        let controller = WKUserContentController()
        if enableMcpBridge {
            controller.add(WeakScriptMessageHandler(target: context.coordinator), name: Self.handlerName)

            // SEP-1865 postMessage <-> WKScriptMessageHandler bridge shim injected at documentStart
            let bridgeScript = WKUserScript(
                source: """
                (function() {
                  if (window.__orbitMcpShimInstalled) return;
                  window.__orbitMcpShimInstalled = true;
                  const origPost = window.postMessage.bind(window);
                  const sendHost = function(msg) {
                    try {
                      if (msg && typeof msg === 'object' && msg.jsonrpc === '2.0' && typeof msg.method === 'string') {
                        window.webkit.messageHandlers.\(Self.handlerName).postMessage(msg);
                        return true;
                      }
                    } catch (_) {}
                    return false;
                  };
                  try {
                    if (window.parent === window) {
                      window.parent.postMessage = function(msg, target) {
                        if (!sendHost(msg)) { origPost(msg, target || '*'); }
                      };
                    }
                  } catch (_) {}
                  window.__orbitDeliverMcpMessage = function(msg) {
                    window.dispatchEvent(new MessageEvent('message', { data: msg, origin: 'null' }));
                  };
                })();
                """,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            )
            controller.addUserScript(bridgeScript)
        }
        config.userContentController = controller

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        context.coordinator.webView = webView
        if enableMcpBridge {
            bridgeState.activeBridgeOwner = ObjectIdentifier(context.coordinator)
            bridgeState.resolveConfirmation = { [weak coordinator = context.coordinator] approved, sendImmediately in
                coordinator?.resolveActiveConfirmation(approved: approved, sendImmediately: sendImmediately)
            }
        }
        loadIfNeeded(into: webView, coordinator: context.coordinator)
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        let coord = context.coordinator
        coord.hostId = hostId
        coord.artifactId = artifactId
        coord.artifactVersion = artifactVersion
        coord.desktop = enableMcpBridge ? desktop : nil
        let themeChanged = coord.isDark != isDark
        coord.isDark = isDark

        if enableMcpBridge {
            bridgeState.activeBridgeOwner = ObjectIdentifier(coord)
            bridgeState.resolveConfirmation = { [weak coord] approved, sendImmediately in
                coord?.resolveActiveConfirmation(approved: approved, sendImmediately: sendImmediately)
            }
        }
        loadIfNeeded(into: webView, coordinator: coord)
        if themeChanged {
            coord.pushHostThemeChanged(isDark: isDark)
        }
    }

    static func dismantleNSView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.navigationEpoch &+= 1
        let isCurrentOwner = coordinator.bridgeState.activeBridgeOwner == ObjectIdentifier(coordinator)
        if isCurrentOwner || coordinator.enableMcpBridge {
            coordinator.clearPendingOnReload()
        }
        if isCurrentOwner {
            coordinator.bridgeState.activeBridgeOwner = nil
            coordinator.bridgeState.resolveConfirmation = nil
        }
        webView.stopLoading()
        webView.navigationDelegate = nil
        let controller = webView.configuration.userContentController
        if coordinator.enableMcpBridge {
            controller.removeScriptMessageHandler(forName: Self.handlerName)
        }
        controller.removeAllUserScripts()
        webView.loadHTMLString("", baseURL: nil)
    }

    private func loadIfNeeded(into webView: WKWebView, coordinator: Coordinator) {
        guard coordinator.lastContentKey != contentKey else { return }
        coordinator.lastContentKey = contentKey
        coordinator.navigationEpoch &+= 1
        coordinator.clearPendingOnReload()
        let wrapped = Self.injectByteZeroCsp(rawHtml: htmlContent, isDark: isDark)
        webView.loadHTMLString(wrapped, baseURL: nil)
    }

    private static func injectByteZeroCsp(rawHtml: String, isDark: Bool) -> String {
        let theme = isDark ? "dark" : "light"
        let bg = isDark ? "#0f1115" : "#ffffff"
        let fg = isDark ? "#e4e4e7" : "#18181b"
        let csp = "default-src 'none'; base-uri 'none'; form-action 'none'; frame-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data: blob:; font-src data:;"
        return """
        <!doctype html>
        <html data-theme="\(theme)">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="\(csp)">
        <style id="orbit-sandbox-theme">:root{color-scheme:\(theme);--orbit-theme:\(theme);}html,body{margin:0;padding:0;box-sizing:border-box;background:\(bg);color:\(fg);font-family:-apple-system,BlinkMacSystemFont,"SF Pro Text",sans-serif;}</style>
        </head>
        <body>
        \(rawHtml)
        </body>
        </html>
        """
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        private static let maxTextBytes = 16 * 1024
        private static let maxArgsBytes = 32 * 1024
        private static let maxReqPerSec = 20
        private static let maxInFlightResourceReads = 4
        private static let maxResourceResponseBytes = 2 * 1024 * 1024

        var hostId: String
        var artifactId: String
        var artifactVersion: UInt32
        var isDark: Bool
        let enableMcpBridge: Bool
        weak var desktop: OrbitDesktopCore?
        let bridgeState: OrbitMcpAppBridgeState
        weak var webView: WKWebView?
        var lastContentKey: String = ""
        var navigationEpoch: UInt64 = 0

        private var recentRequestTimestamps: [TimeInterval] = []
        private var pendingRpcIdRaw: Any? = nil
        private var inFlightResourceReads: Int = 0

        init(
            hostId: String,
            artifactId: String,
            artifactVersion: UInt32,
            isDark: Bool,
            enableMcpBridge: Bool,
            desktop: OrbitDesktopCore?,
            bridgeState: OrbitMcpAppBridgeState
        ) {
            self.hostId = hostId
            self.artifactId = artifactId
            self.artifactVersion = artifactVersion
            self.isDark = isDark
            self.enableMcpBridge = enableMcpBridge
            self.desktop = desktop
            self.bridgeState = bridgeState
        }

        func clearPendingOnReload() {
            pendingRpcIdRaw = nil
            bridgeState.pendingConfirmation = nil
            bridgeState.unboundToolFallback = nil
            bridgeState.isInitialized = false
            bridgeState.requestedHeight = nil
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
        ) {
            guard let target = navigationAction.request.url else {
                decisionHandler(.cancel)
                return
            }
            let allowed = OrbitSandboxedWebPolicy.isAllowedNavigationURL(target, isInlineHtmlMode: true)
            decisionHandler(allowed ? .allow : .cancel)
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard enableMcpBridge else { return }
            guard let dict = message.body as? [String: Any],
                  (dict["jsonrpc"] as? String) == "2.0",
                  let method = dict["method"] as? String else {
                return
            }
            let rawId = dict["id"]
            let rpcIdStr = rawId.map { "\($0)" } ?? ""
            let params = dict["params"] as? [String: Any] ?? [:]

            // Coalesce resize notifications outside RPC rate quota
            if method == "ui/size-changed" || method == "ui/notifications/size-changed" || method == "ui/size-change" {
                if let rawHeight = (params["height"] as? NSNumber)?.doubleValue, rawHeight.isFinite {
                    bridgeState.requestedHeight = CGFloat(min(1600, max(160, rawHeight.rounded())))
                }
                return
            }

            if !consumeRateLimitToken() {
                sendRpcError(rawId: rawId, code: -32029, message: "Rate limit exceeded")
                return
            }

            switch method {
            case "ui/initialize":
                let theme = isDark ? "dark" : "light"
                sendRpcResult(rawId: rawId, result: [
                    "protocolVersion": "2026-01-26",
                    "hostInfo": ["name": "Orbit", "version": "0.3"],
                    "hostCapabilities": [
                        "openLinks": [:],
                        "message": [:],
                        "updateModelContext": [:],
                        "serverTools": [:],
                        "serverResources": [:],
                    ],
                    "hostContext": [
                        "theme": theme,
                        "displayMode": "inline",
                        "platform": "desktop",
                    ],
                ])

            case "ui/notifications/initialized":
                bridgeState.isInitialized = true
                pushHostThemeChanged(isDark: isDark)

            case "ui/open-link":
                guard let rawUrl = params["url"] as? String,
                      rawUrl.count <= 2048,
                      !rawUrl.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F }),
                      let url = URL(string: rawUrl),
                      url.scheme?.lowercased() == "https",
                      let host = url.host, !host.isEmpty,
                      url.user == nil && url.password == nil,
                      OrbitSandboxedWebPolicy.isAllowedNavigationURL(url, isInlineHtmlMode: false) else {
                    sendRpcError(rawId: rawId, code: -32602, message: "Only clean https:// URLs are permitted")
                    return
                }
                guard bridgeState.pendingConfirmation == nil else {
                    sendRpcError(rawId: rawId, code: -32002, message: "Another confirmation prompt is already pending")
                    return
                }
                pendingRpcIdRaw = rawId
                bridgeState.pendingConfirmation = .openLink(rpcId: rpcIdStr, url: url)

            case "ui/message":
                let text = extractMcpText(params["content"]) ?? extractMcpText(params["message"]) ?? ""
                guard !text.isEmpty, text.utf8.count <= Self.maxTextBytes else {
                    sendRpcError(rawId: rawId, code: -32602, message: "ui/message requires non-empty text <= 16 KiB")
                    return
                }
                guard bridgeState.pendingConfirmation == nil else {
                    sendRpcError(rawId: rawId, code: -32002, message: "Another confirmation prompt is already pending")
                    return
                }
                pendingRpcIdRaw = rawId
                bridgeState.pendingConfirmation = .message(rpcId: rpcIdStr, text: text)

            case "ui/update-model-context":
                let note = extractMcpText(params["content"]) ?? extractMcpText(params["context"]) ?? ""
                guard !note.isEmpty, note.utf8.count <= Self.maxTextBytes else {
                    sendRpcError(rawId: rawId, code: -32602, message: "ui/update-model-context requires non-empty text")
                    return
                }
                guard bridgeState.pendingConfirmation == nil else {
                    sendRpcError(rawId: rawId, code: -32002, message: "Another confirmation prompt is already pending")
                    return
                }
                pendingRpcIdRaw = rawId
                bridgeState.pendingConfirmation = .updateModelContext(rpcId: rpcIdStr, note: note)

            case "tools/call":
                guard let name = (params["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !name.isEmpty else {
                    sendRpcError(rawId: rawId, code: -32602, message: "tools/call requires tool name")
                    return
                }
                let argsObj = params["arguments"] ?? [:]
                guard JSONSerialization.isValidJSONObject(argsObj),
                      let argsData = try? JSONSerialization.data(withJSONObject: argsObj, options: [.prettyPrinted, .sortedKeys]),
                      argsData.count <= Self.maxArgsBytes,
                      let argsJson = String(data: argsData, encoding: .utf8) else {
                    sendRpcError(rawId: rawId, code: -32602, message: "tools/call arguments exceed 32 KiB or are invalid JSON")
                    return
                }
                guard bridgeState.pendingConfirmation == nil else {
                    sendRpcError(rawId: rawId, code: -32002, message: "Another confirmation prompt is already pending")
                    return
                }
                pendingRpcIdRaw = rawId
                let preview = argsJson.count > 480 ? "\(argsJson.prefix(480))…" : argsJson
                bridgeState.pendingConfirmation = .toolCall(
                    rpcId: rpcIdStr,
                    name: name,
                    argumentsJson: argsJson,
                    preview: preview
                )

            case "resources/read":
                guard let uri = params["uri"] as? String,
                      uri.hasPrefix("ui://"),
                      uri.count <= 2048,
                      !uri.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F }) else {
                    sendRpcError(rawId: rawId, code: -32602, message: "resources/read requires a valid ui:// URI")
                    return
                }
                executeReadResource(rawId: rawId, uri: uri)

            default:
                sendRpcError(rawId: rawId, code: -32601, message: "Method not supported: \(method)")
            }
        }

        func resolveActiveConfirmation(approved: Bool, sendImmediately: Bool) {
            guard let pending = bridgeState.pendingConfirmation else { return }
            // Enforce strict 300ms clickjacking lock on all approval actions.
            if approved && Date() < bridgeState.confirmReadyAt {
                return
            }
            let rawId = pendingRpcIdRaw
            pendingRpcIdRaw = nil
            bridgeState.pendingConfirmation = nil

            switch pending {
            case let .openLink(_, url):
                if approved {
                    NSWorkspace.shared.open(url)
                    sendRpcResult(rawId: rawId, result: ["opened": true])
                } else {
                    sendRpcError(rawId: rawId, code: -32001, message: "Link opening denied by user")
                }

            case .message:
                if approved {
                    sendRpcResult(rawId: rawId, result: ["accepted": true])
                } else {
                    sendRpcError(rawId: rawId, code: -32001, message: "Message dismissed by user")
                }

            case .updateModelContext:
                if approved {
                    sendRpcResult(rawId: rawId, result: ["accepted": true])
                } else {
                    sendRpcError(rawId: rawId, code: -32001, message: "Model context update dismissed by user")
                }

            case let .toolCall(_, name, argumentsJson, _):
                guard approved else {
                    sendRpcError(rawId: rawId, code: -32001, message: "Tool call denied by user")
                    return
                }
                executeToolCall(rawId: rawId, toolName: name, argumentsJson: argumentsJson)
            }
        }

        private func executeToolCall(rawId: Any?, toolName: String, argumentsJson: String) {
            guard let desktop, !hostId.isEmpty, !artifactId.isEmpty else {
                sendRpcError(rawId: rawId, code: -32000, message: "Host connection unavailable")
                return
            }
            let epoch = navigationEpoch
            let hid = hostId
            let aid = artifactId
            let ver = artifactVersion
            bridgeState.isExecutingTool = true
            Task { @MainActor [weak self] in
                defer { self?.bridgeState.isExecutingTool = false }
                do {
                    let resultJson = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                        try desktop.callArtifactMcpToolJson(
                            hostId: hid,
                            artifactId: aid,
                            artifactVersion: ver,
                            toolName: toolName,
                            argumentsJson: argumentsJson
                        )
                    }
                    guard let self, self.navigationEpoch == epoch else { return }
                    if let data = resultJson.data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: data) {
                        if let dict = obj as? [String: Any],
                           let errMsg = dict["error"] as? String,
                           OrbitMcpUnboundErrorLogic.isUnboundServerError(errMsg) {
                            self.bridgeState.unboundToolFallback = OrbitMcpUnboundToolFallback(
                                toolName: toolName,
                                argumentsJson: argumentsJson,
                                errorMessage: errMsg
                            )
                        }
                        self.sendRpcResult(rawId: rawId, result: obj)
                    } else {
                        self.sendRpcResult(rawId: rawId, result: [
                            "content": [["type": "text", "text": resultJson]],
                            "isError": false,
                        ])
                    }
                } catch {
                    guard let self, self.navigationEpoch == epoch else { return }
                    let message = error.localizedDescription
                    if OrbitMcpUnboundErrorLogic.isUnboundServerError(message) {
                        self.bridgeState.unboundToolFallback = OrbitMcpUnboundToolFallback(
                            toolName: toolName,
                            argumentsJson: argumentsJson,
                            errorMessage: message
                        )
                    }
                    self.sendRpcError(rawId: rawId, code: -32000, message: message)
                }
            }
        }

        private func executeReadResource(rawId: Any?, uri: String) {
            guard enableMcpBridge, let desktop, !hostId.isEmpty, !artifactId.isEmpty else {
                sendRpcError(rawId: rawId, code: -32000, message: "Host connection unavailable")
                return
            }
            guard inFlightResourceReads < Self.maxInFlightResourceReads else {
                sendRpcError(rawId: rawId, code: -32029, message: "Too many concurrent resources/read requests")
                return
            }
            inFlightResourceReads += 1
            let epoch = navigationEpoch
            let hid = hostId
            let aid = artifactId
            let ver = artifactVersion
            Task { @MainActor [weak self] in
                defer {
                    if let self {
                        self.inFlightResourceReads = max(0, self.inFlightResourceReads - 1)
                    }
                }
                do {
                    let resultJson = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                        try desktop.readMcpResourceJson(
                            hostId: hid,
                            artifactId: aid,
                            artifactVersion: ver,
                            uri: uri
                        )
                    }
                    guard let self, self.navigationEpoch == epoch else { return }
                    guard resultJson.utf8.count <= Self.maxResourceResponseBytes else {
                        self.sendRpcError(rawId: rawId, code: -32004, message: "Resource payload exceeds 2 MiB limit")
                        return
                    }
                    if let data = resultJson.data(using: .utf8),
                       data.count <= Self.maxResourceResponseBytes,
                       let obj = try? JSONSerialization.jsonObject(with: data) {
                        self.sendRpcResult(rawId: rawId, result: obj)
                    } else {
                        self.sendRpcResult(rawId: rawId, result: ["contents": []])
                    }
                } catch {
                    guard let self, self.navigationEpoch == epoch else { return }
                    self.sendRpcError(rawId: rawId, code: -32000, message: error.localizedDescription)
                }
            }
        }

        func pushHostThemeChanged(isDark: Bool) {
            let theme = isDark ? "dark" : "light"
            let bg = isDark ? "#0f1115" : "#ffffff"
            let fg = isDark ? "#e4e4e7" : "#18181b"
            let js = """
            (function() {
              document.documentElement.setAttribute('data-theme', '\(theme)');
              document.documentElement.style.colorScheme = '\(theme)';
              document.body.style.background = '\(bg)';
              document.body.style.color = '\(fg)';
              if (window.__orbitDeliverMcpMessage) {
                window.__orbitDeliverMcpMessage({
                  jsonrpc: '2.0',
                  method: 'ui/notifications/host-context-changed',
                  params: { theme: '\(theme)', displayMode: 'inline', platform: 'desktop' }
                });
              }
            })();
            """
            webView?.evaluateJavaScript(js, completionHandler: nil)
        }

        private func sendRpcResult(rawId: Any?, result: Any) {
            guard let rawId else { return }
            deliverJsonRpc(["jsonrpc": "2.0", "id": rawId, "result": result])
        }

        private func sendRpcError(rawId: Any?, code: Int, message: String) {
            guard let rawId else { return }
            deliverJsonRpc(["jsonrpc": "2.0", "id": rawId, "error": ["code": code, "message": message]])
        }

        private func deliverJsonRpc(_ payload: [String: Any]) {
            guard enableMcpBridge,
                  JSONSerialization.isValidJSONObject(payload),
                  let data = try? JSONSerialization.data(withJSONObject: payload),
                  data.count <= Self.maxResourceResponseBytes + 4096,
                  let json = String(data: data, encoding: .utf8) else {
                return
            }
            webView?.evaluateJavaScript("window.__orbitDeliverMcpMessage && window.__orbitDeliverMcpMessage(\(json));", completionHandler: nil)
        }

        private func consumeRateLimitToken() -> Bool {
            let now = ProcessInfo.processInfo.systemUptime
            recentRequestTimestamps.removeAll { now - $0 >= 1.0 }
            guard recentRequestTimestamps.count < Self.maxReqPerSec else { return false }
            recentRequestTimestamps.append(now)
            return true
        }

        private func extractMcpText(_ raw: Any?) -> String? {
            if let s = raw as? String {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                return t.isEmpty ? nil : t
            }
            if let arr = raw as? [Any] {
                let parts = arr.compactMap { item -> String? in
                    if let s = item as? String {
                        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                        return t.isEmpty ? nil : t
                    }
                    if let d = item as? [String: Any], let t = d["text"] as? String {
                        let cleaned = t.trimmingCharacters(in: .whitespacesAndNewlines)
                        return cleaned.isEmpty ? nil : cleaned
                    }
                    return nil
                }
                return parts.isEmpty ? nil : parts.joined(separator: "\n")
            }
            if let d = raw as? [String: Any], let t = d["text"] as? String {
                let cleaned = t.trimmingCharacters(in: .whitespacesAndNewlines)
                return cleaned.isEmpty ? nil : cleaned
            }
            return nil
        }
    }
}

/// Fast read-only AppKit `NSTextView` viewer for large non-HTML artifacts.
private struct OrbitReadOnlyArtifactTextView: NSViewRepresentable {
    let content: String
    let contentKey: String
    let palette: OrbitPalette
    let fontSize: CGFloat

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = true

        let tv = NSTextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.isRichText = false
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = true
        tv.minSize = .zero
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.textContainer?.widthTracksTextView = false
        tv.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.textContainerInset = NSSize(width: 12, height: 12)
        scroll.documentView = tv

        apply(to: tv, scrollView: scroll, coordinator: context.coordinator)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let tv = scroll.documentView as? NSTextView else { return }
        apply(to: tv, scrollView: scroll, coordinator: context.coordinator)
    }

    private func apply(to tv: NSTextView, scrollView: NSScrollView, coordinator: Coordinator) {
        if coordinator.lastPalette != palette {
            coordinator.lastPalette = palette
            let bg = NSColor(palette.code)
            let fg = NSColor(palette.fgPrimary)
            scrollView.backgroundColor = bg
            tv.backgroundColor = bg
            tv.textColor = fg
        }
        if abs(coordinator.lastFontSize - fontSize) > 0.01 {
            coordinator.lastFontSize = fontSize
            tv.font = .monospacedSystemFont(ofSize: fontSize, weight: .regular)
        }
        if coordinator.lastContentKey != contentKey {
            coordinator.lastContentKey = contentKey
            tv.string = content
            scrollView.contentView.setBoundsOrigin(.zero)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    @MainActor
    final class Coordinator {
        var lastContentKey: String = ""
        var lastPalette: OrbitPalette? = nil
        var lastFontSize: CGFloat = 0
    }
}

// MARK: - 7. Upgraded Artifacts Workbench View (Per-Tab Isolation, Revision Diff, Cached JSON/CSV, Large File Comments, MCP 300ms Lock)

private enum OrbitArtifactViewMode: String, CaseIterable {
    case preview
    case source
    case history
}

private struct OrbitArtifactRevisionComparison: Equatable {
    let baseVersion: UInt32
    let targetVersion: UInt32
    let diff: OrbitArtifactRevisionDiffLogic.DiffResult
}

struct OrbitMacArtifactsWorkbenchView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    var initialArtifactId: String? = nil

    @Environment(\.colorScheme) private var colorScheme
    @State private var selectedArtifactId: String?
    @State private var viewMode: OrbitArtifactViewMode = .preview
    @State private var viewingRevisionDetail: FfiArtifactDetail? = nil
    @State private var svgZoom: CGFloat = 1.0
    @State private var showDeleteConfirm: Bool = false
    @State private var mcpBridgeState = OrbitMcpAppBridgeState()
    @State private var isMcpConfirmLocked: Bool = false
    @State private var highlightedCodeLines: [FfiHighlightedLine] = []
    @State private var highlightedCacheKey: String = ""

    // Cached source lines + capped preview window for large >32 KB line-range commenting
    @State private var cachedSourceLines: [String] = []
    @State private var cachedSourceLinesKey: String = ""
    @State private var largeSourceLineLimit: Int = 500
    @State private var showFullRawLargeSource: Bool = false

    // Inline source line-commenting -> Send to Composer
    @State private var commentStartLine: Int? = nil
    @State private var commentEndLine: Int? = nil
    @State private var inlineCommentDraft: String = ""

    // History revision diff comparison state
    @State private var revisionComparison: OrbitArtifactRevisionComparison? = nil
    @State private var isLoadingRevisionDiff: Bool = false

    private var hostId: String {
        store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId ?? ""
    }

    private var effectiveArtifactId: String? {
        if let selected = selectedArtifactId, !selected.isEmpty {
            return selected
        }
        if let initial = initialArtifactId, !initial.isEmpty {
            return initial
        }
        return store.activeArtifacts.first?.artifactId
    }

    private func tabLatestDetail(for artifactId: String?) -> FfiArtifactDetail? {
        guard let artifactId, !artifactId.isEmpty else { return nil }
        let cacheKey = "\(hostId)::\(artifactId)::latest"
        if let cached = store.workbench.artifactDetailByCacheKey[cacheKey] {
            return cached
        }
        if let global = store.activeArtifactDetail, global.summary.artifactId == artifactId {
            return global
        }
        return nil
    }

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let targetId = effectiveArtifactId
        let latestDetail = tabLatestDetail(for: targetId)
        let activeDetail: FfiArtifactDetail? = {
            if let rev = viewingRevisionDetail, rev.summary.artifactId == targetId {
                return rev
            }
            return latestDetail
        }()
        let latestVersion = latestDetail?.summary.version
        let sourceKey = activeDetail.map { "\($0.summary.artifactId)::v\($0.summary.version)::\($0.content.utf8.count)" } ?? ""

        VStack(spacing: 0) {
            artifactsHeader(palette: palette, detail: activeDetail)
            OrbitMacHairline()

            if store.activeArtifacts.count > 1 {
                artifactPillStrip(palette: palette, activeDetail: activeDetail)
                OrbitMacHairline()
            }

            if let detail = activeDetail,
               let latest = latestVersion,
               detail.summary.version != latest {
                HStack(spacing: 8) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.warning)
                    Text(OrbitL10n.fmt("Viewing historical revision v%u (latest is v%u)", detail.summary.version, latest))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                    Spacer()
                    Button(OrbitL10n.tr("Latest")) {
                        viewingRevisionDetail = nil
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(palette.warning.opacity(0.11))
                OrbitMacHairline()
            }

            if let pending = mcpBridgeState.pendingConfirmation {
                mcpConfirmationBanner(pending: pending, palette: palette)
                OrbitMacHairline()
            }

            if let fallback = mcpBridgeState.unboundToolFallback, let detail = activeDetail {
                mcpUnboundFallbackBanner(fallback: fallback, detail: detail, palette: palette)
                OrbitMacHairline()
            }

            if let detail = activeDetail {
                switch viewMode {
                case .preview:
                    artifactPreviewBody(detail: detail, palette: palette)
                case .source:
                    artifactSourceBody(detail: detail, palette: palette)
                case .history:
                    artifactHistoryBody(detail: detail, latestVersion: latestVersion, palette: palette)
                }
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "sparkles.rectangle.stack")
                        .font(.system(size: 24))
                        .foregroundStyle(palette.fgMuted)
                    Text(OrbitL10n.tr("No artifacts generated for this workspace yet."))
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgMuted)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .confirmationDialog(
            OrbitL10n.tr("Delete Artifact?"),
            isPresented: $showDeleteConfirm,
            titleVisibility: .visible
        ) {
            if let detail = activeDetail {
                Button(OrbitL10n.tr("Delete Permanently"), role: .destructive) {
                    Task { @MainActor in
                        await deleteArtifact(artifactId: detail.summary.artifactId)
                    }
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {}
        } message: {
            if let detail = activeDetail {
                Text(OrbitL10n.fmt("Remove '%@' and all its revisions from this host?", detail.summary.title))
            }
        }
        .task(id: "\(hostId)::\(store.activeWorkspaceId ?? "")::\(store.activeScope?.agentId ?? "")::\(initialArtifactId ?? "")") {
            viewingRevisionDetail = nil
            revisionComparison = nil
            mcpBridgeState.pendingConfirmation = nil
            mcpBridgeState.unboundToolFallback = nil
            await store.refreshArtifacts()
            if let initialArtifactId, !initialArtifactId.isEmpty {
                selectedArtifactId = initialArtifactId
                _ = await store.loadArtifactDetailForTab(artifactId: initialArtifactId, version: nil)
            } else if let first = store.activeArtifacts.first {
                selectedArtifactId = first.artifactId
                _ = await store.loadArtifactDetailForTab(artifactId: first.artifactId, version: nil)
            }
        }
        .task(id: mcpBridgeState.pendingConfirmation) {
            guard mcpBridgeState.pendingConfirmation != nil else {
                isMcpConfirmLocked = false
                return
            }
            let remaining = mcpBridgeState.confirmReadyAt.timeIntervalSinceNow
            if remaining > 0 {
                isMcpConfirmLocked = true
                let delayNs = UInt64(ceil(remaining * 1_000_000_000))
                try? await Task.sleep(nanoseconds: delayNs)
                if !Task.isCancelled {
                    isMcpConfirmLocked = false
                }
            } else {
                isMcpConfirmLocked = false
            }
        }
        .onChange(of: sourceKey, initial: true) { _, nextKey in
            guard nextKey != cachedSourceLinesKey else { return }
            cachedSourceLinesKey = nextKey
            largeSourceLineLimit = 500
            showFullRawLargeSource = false
            if let content = activeDetail?.content {
                cachedSourceLines = content
                    .replacingOccurrences(of: "\r\n", with: "\n")
                    .split(separator: "\n", omittingEmptySubsequences: false)
                    .map(String.init)
            } else {
                cachedSourceLines = []
            }
        }
        .onChange(of: selectedArtifactId) { _, _ in
            mcpBridgeState.pendingConfirmation = nil
            mcpBridgeState.unboundToolFallback = nil
            revisionComparison = nil
        }
        .onChange(of: activeDetail?.summary.artifactId) { _, _ in
            mcpBridgeState.pendingConfirmation = nil
            mcpBridgeState.unboundToolFallback = nil
            revisionComparison = nil
        }
        .onChange(of: viewMode) { _, _ in
            mcpBridgeState.pendingConfirmation = nil
        }
        .task(id: highlightTaskId(for: activeDetail)) {
            guard let detail = activeDetail,
                  detail.summary.kind == .code,
                  detail.content.utf8.count <= 65_536,
                  let core = store.session?.core else {
                return
            }
            let key = highlightTaskId(for: detail)
            guard key != highlightedCacheKey else { return }
            let lang = detail.summary.language ?? "text"
            let code = detail.content
            let result: FfiHighlightedCode = await OrbitCoreExecutor.shared.run(lane: .utility) {
                core.highlightWorkspaceCode(
                    req: FfiHighlightWorkspaceCodeRequest(language: lang, code: code, maxLines: 500, plainLineNumbers: [])
                )
            }
            guard !Task.isCancelled else { return }
            highlightedCodeLines = result.lines
            highlightedCacheKey = key
        }
    }

    private func highlightTaskId(for detail: FfiArtifactDetail?) -> String {
        guard let detail else { return "" }
        return "\(detail.summary.artifactId)::v\(detail.summary.version)::\(detail.content.utf8.count)"
    }

    @ViewBuilder
    private func artifactsHeader(palette: OrbitPalette, detail: FfiArtifactDetail?) -> some View {
        HStack(spacing: 6) {
            Image(systemName: detail.map { sfSymbolForArtifactKind($0.summary.kind) } ?? "sparkles.rectangle.stack")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(palette.accentSky)

            if let detail {
                Text(detail.summary.title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                Text("v\(detail.summary.version)")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(palette.subtleFill, in: Capsule())
            } else {
                Text(OrbitL10n.tr("Artifacts"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
            }

            Spacer(minLength: 4)

            if detail != nil {
                Picker("", selection: $viewMode) {
                    Text(OrbitL10n.tr("Preview")).tag(OrbitArtifactViewMode.preview)
                    Text(OrbitL10n.tr("Source")).tag(OrbitArtifactViewMode.source)
                    Text(OrbitL10n.tr("History")).tag(OrbitArtifactViewMode.history)
                }
                .pickerStyle(.segmented)
                .controlSize(.small)
                .frame(width: 186)

                Button {
                    if let content = detail?.content {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(content, forType: .string)
                        store.showToast(OrbitL10n.tr("Copied artifact content"), style: .info)
                    }
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 10.5))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Copy"))

                Button {
                    if let detail { downloadArtifact(detail) }
                } label: {
                    Image(systemName: "arrow.down.circle")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Save Artifact As…"))

                Button {
                    showDeleteConfirm = true
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 10.5))
                        .foregroundStyle(palette.danger)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Delete Artifact"))
            }

            Button {
                Task { @MainActor in await store.refreshArtifacts() }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 10.5))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .help(OrbitL10n.tr("Refresh Artifacts"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(palette.drawer)
    }

    @ViewBuilder
    private func artifactPillStrip(palette: OrbitPalette, activeDetail: FfiArtifactDetail?) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(store.activeArtifacts, id: \.artifactId) { item in
                    let isSelected = (selectedArtifactId ?? activeDetail?.summary.artifactId) == item.artifactId
                    Button {
                        selectedArtifactId = item.artifactId
                        viewingRevisionDetail = nil
                        revisionComparison = nil
                        commentStartLine = nil
                        commentEndLine = nil
                        mcpBridgeState.pendingConfirmation = nil
                        mcpBridgeState.unboundToolFallback = nil
                        Task { @MainActor in _ = await store.loadArtifactDetailForTab(artifactId: item.artifactId, version: nil) }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: sfSymbolForArtifactKind(item.kind))
                                .font(.system(size: 9.5))
                            Text(item.title)
                                .font(.system(size: 11, weight: isSelected ? .semibold : .regular))
                                .lineLimit(1)
                            Text("v\(item.version)")
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(palette.fgMuted)
                        }
                        .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgSecondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(isSelected ? palette.activeRowFill : palette.elevated, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
    }

    @ViewBuilder
    private func mcpConfirmationBanner(pending: OrbitMcpPendingConfirmation, palette: OrbitPalette) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.accentSky)
                switch pending {
                case let .openLink(_, url):
                    Text(OrbitL10n.fmt("MCP App requests opening %@", url.absoluteString))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(2)
                case let .message(_, text):
                    Text(OrbitL10n.fmt("MCP App wants to send message: \"%@\"", String(text.prefix(120))))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(2)
                case let .updateModelContext(_, note):
                    Text(OrbitL10n.fmt("MCP App context update: \"%@\"", String(note.prefix(120))))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(2)
                case let .toolCall(_, name, _, _):
                    Text(OrbitL10n.fmt("Allow MCP tool call '%@'?", name))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                }
                Spacer()
            }

            if case let .toolCall(_, _, _, preview) = pending {
                Text(preview)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(palette.fgSecondary)
                    .lineLimit(5)
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(palette.code, in: RoundedRectangle(cornerRadius: 6))
            }

            HStack(spacing: 6) {
                Spacer()
                Button(OrbitL10n.tr("Deny")) {
                    if let resolve = mcpBridgeState.resolveConfirmation {
                        resolve(false, false)
                    } else {
                        mcpBridgeState.pendingConfirmation = nil
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)

                if case let .message(_, text) = pending {
                    Button(OrbitL10n.tr("Insert in Composer")) {
                        guard !isMcpConfirmLocked, Date() >= mcpBridgeState.confirmReadyAt else { return }
                        guard let resolve = mcpBridgeState.resolveConfirmation else {
                            mcpBridgeState.pendingConfirmation = nil
                            return
                        }
                        orbitAppendTextToComposer(text, store: store, toastMessage: OrbitL10n.tr("Inserted MCP App message"))
                        resolve(true, false)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(isMcpConfirmLocked)

                    Button(OrbitL10n.tr("Send to Agent")) {
                        guard !isMcpConfirmLocked, Date() >= mcpBridgeState.confirmReadyAt else { return }
                        guard let resolve = mcpBridgeState.resolveConfirmation else {
                            mcpBridgeState.pendingConfirmation = nil
                            return
                        }
                        if let scope = store.activeScope {
                            Task { @MainActor in
                                await store.sendDirectMessage(to: scope, prompt: text)
                            }
                        } else {
                            orbitAppendTextToComposer(text, store: store)
                        }
                        resolve(true, true)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                    .disabled(isMcpConfirmLocked)
                } else {
                    Button(OrbitL10n.tr("Allow")) {
                        guard !isMcpConfirmLocked, Date() >= mcpBridgeState.confirmReadyAt else { return }
                        guard let resolve = mcpBridgeState.resolveConfirmation else {
                            mcpBridgeState.pendingConfirmation = nil
                            return
                        }
                        if case let .updateModelContext(_, note) = pending {
                            orbitAppendTextToComposer(note, store: store, toastMessage: OrbitL10n.tr("Attached MCP context"))
                        }
                        resolve(true, false)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                    .disabled(isMcpConfirmLocked)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(palette.accentSky.opacity(0.09))
    }

    @ViewBuilder
    private func mcpUnboundFallbackBanner(
        fallback: OrbitMcpUnboundToolFallback,
        detail: FfiArtifactDetail,
        palette: OrbitPalette
    ) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "bolt.slash.circle.fill")
                .font(.system(size: 12.5))
                .foregroundStyle(palette.warning)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(OrbitL10n.fmt("MCP server unbound for '%@'", fallback.toolName))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Text(fallback.errorMessage)
                    .font(.system(size: 10.5))
                    .foregroundStyle(palette.fgSecondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 6)
            Button(OrbitL10n.tr("Send Request to Composer")) {
                let cleanTitle = detail.summary.title.replacingOccurrences(of: "\"", with: "'")
                let prompt = """
                Run MCP tool `\(fallback.toolName)` requested by Artifact "\(cleanTitle)" (v\(detail.summary.version)):
                ```json
                \(fallback.argumentsJson)
                ```
                """
                store.sendPromptTextToComposer(prompt, autoSubmit: false)
                mcpBridgeState.unboundToolFallback = nil
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.mini)

            Button {
                mcpBridgeState.unboundToolFallback = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(palette.fgMuted)
            }
            .buttonStyle(.plain)
            .help(OrbitL10n.tr("Dismiss"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(palette.warning.opacity(0.11))
    }

    // MARK: - Kind-Specific Artifact Preview Renderers

    @ViewBuilder
    private func artifactPreviewBody(detail: FfiArtifactDetail, palette: OrbitPalette) -> some View {
        let contentKey = "\(detail.summary.artifactId)::v\(detail.summary.version)::\(detail.summary.updatedAtRfc3339)::\(detail.content.utf8.count)"
        let lang = (detail.summary.language ?? "").lowercased()
        let mime = (detail.summary.mimeType ?? "").lowercased()

        switch detail.summary.kind {
        case .markdown:
            ScrollView {
                OrbitAsyncMarkdownPreviewView(
                    markdown: detail.content,
                    density: preferences.density,
                    compact: false,
                    store: store,
                    cacheKey: "art-md::\(contentKey)"
                )
                .padding(14)
            }
            .background(palette.canvas)

        case .html, .mcpApp:
            let isMcpApp = detail.summary.kind == .mcpApp
            OrbitMcpAppWebView(
                htmlContent: detail.content,
                contentKey: contentKey,
                hostId: hostId,
                artifactId: detail.summary.artifactId,
                artifactVersion: detail.summary.version,
                isDark: palette.isDark,
                enableMcpBridge: isMcpApp,
                desktop: isMcpApp ? store.desktopBridge : nil,
                bridgeState: mcpBridgeState
            )
            .id("mcp-web::\(isMcpApp ? "mcp" : "html")")

        case .svg:
            OrbitSafeSvgArtifactView(
                svgContent: detail.content,
                zoom: $svgZoom,
                palette: palette
            )

        case .mermaid:
            ScrollView {
                OrbitMacDiagramBlockView(
                    store: store,
                    language: "mermaid",
                    source: detail.content,
                    palette: palette
                )
                .padding(12)
            }
            .background(palette.canvas)

        case .code:
            let parseCacheKey = "\(detail.summary.artifactId)::v\(detail.summary.version)::\(detail.content.utf8.count)"
            if lang == "json" || mime.contains("json") {
                OrbitArtifactJsonTreeView(rawJson: detail.content, cacheKey: parseCacheKey, palette: palette)
            } else if lang == "csv" || lang == "tsv" || mime.contains("csv") {
                OrbitArtifactCsvTableView(
                    rawCsv: detail.content,
                    cacheKey: parseCacheKey,
                    delimiter: lang == "tsv" ? "\t" : ",",
                    palette: palette
                )
            } else if OrbitSandboxedWebPolicy.looksLikeInlineHtml(detail.content) && (lang == "html" || mime.contains("html")) {
                OrbitMcpAppWebView(
                    htmlContent: detail.content,
                    contentKey: contentKey,
                    hostId: hostId,
                    artifactId: detail.summary.artifactId,
                    artifactVersion: detail.summary.version,
                    isDark: palette.isDark,
                    enableMcpBridge: false,
                    desktop: nil,
                    bridgeState: mcpBridgeState
                )
            } else if detail.content.utf8.count > 65_536 {
                OrbitReadOnlyArtifactTextView(
                    content: detail.content,
                    contentKey: contentKey,
                    palette: palette,
                    fontSize: preferences.density.codeFontSize
                )
            } else {
                highlightedCodePreview(detail: detail, palette: palette)
            }
        }
    }

    @ViewBuilder
    private func highlightedCodePreview(detail: FfiArtifactDetail, palette: OrbitPalette) -> some View {
        ScrollView([.vertical, .horizontal]) {
            LazyVStack(alignment: .leading, spacing: 1) {
                if !highlightedCodeLines.isEmpty {
                    ForEach(highlightedCodeLines, id: \.lineNumber) { line in
                        HStack(alignment: .top, spacing: 10) {
                            Text("\(line.lineNumber)")
                                .font(.system(size: preferences.density.codeFontSize - 1, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(palette.fgFaint)
                                .frame(minWidth: 34, alignment: .trailing)
                            highlightedLineText(line, isDark: palette.isDark, fallback: palette.fgPrimary)
                                .font(.system(size: preferences.density.codeFontSize, design: .monospaced))
                                .textSelection(.enabled)
                        }
                    }
                } else {
                    Text(detail.content)
                        .font(.system(size: preferences.density.codeFontSize, design: .monospaced))
                        .foregroundStyle(palette.fgPrimary)
                        .textSelection(.enabled)
                }
            }
            .padding(12)
        }
        .background(palette.code)
    }

    private func highlightedLineText(_ line: FfiHighlightedLine, isDark: Bool, fallback: Color) -> Text {
        if line.tokens.isEmpty { return Text(" ") }
        return line.tokens.reduce(Text("")) { acc, token in
            let hex = isDark ? token.fgHex : (token.lightFgHex ?? token.fgHex)
            var t = Text(token.text).foregroundColor(hex.isEmpty ? fallback : Color(hex: hex))
            if token.bold { t = t.bold() }
            if token.italic { t = t.italic() }
            return acc + t
        }
    }

    // MARK: - Source Mode with Inline Line-Range Commenting -> Composer (Supports >32 KB via Capped Selectable Window)

    @ViewBuilder
    private func artifactSourceBody(detail: FfiArtifactDetail, palette: OrbitPalette) -> some View {
        let contentKey = "\(detail.summary.artifactId)::v\(detail.summary.version)::\(detail.content.utf8.count)"
        let isLargeFile = detail.content.utf8.count > 32_768
        let allLines = cachedSourceLines
        let visibleLimit = isLargeFile ? min(allLines.count, largeSourceLineLimit) : allLines.count
        let visibleLines = isLargeFile ? Array(allLines.prefix(visibleLimit)) : allLines

        VStack(spacing: 0) {
            if isLargeFile {
                HStack(spacing: 8) {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.system(size: 10.5))
                        .foregroundStyle(palette.accentSky)
                    Text(
                        showFullRawLargeSource
                            ? OrbitL10n.fmt("Full raw text (%@ · %d lines)", orbitFormatByteSize(UInt64(detail.content.utf8.count)), allLines.count)
                            : OrbitL10n.fmt("Showing lines 1–%d of %d (%@) — click lines to comment", visibleLimit, allLines.count, orbitFormatByteSize(UInt64(detail.content.utf8.count)))
                    )
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(palette.fgSecondary)
                    .lineLimit(1)
                    Spacer(minLength: 4)
                    if !showFullRawLargeSource && visibleLimit < allLines.count {
                        Button(OrbitL10n.tr("Load +500 lines")) {
                            largeSourceLineLimit = min(allLines.count, largeSourceLineLimit + 500)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                    Button(showFullRawLargeSource ? OrbitL10n.tr("Line Comments") : OrbitL10n.tr("Raw Full Text")) {
                        showFullRawLargeSource.toggle()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(palette.elevated)
                OrbitMacHairline()
            }

            if isLargeFile && showFullRawLargeSource {
                OrbitReadOnlyArtifactTextView(
                    content: detail.content,
                    contentKey: contentKey,
                    palette: palette,
                    fontSize: preferences.density.codeFontSize
                )
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(visibleLines.enumerated()), id: \.offset) { idx, lineText in
                            let lineNum = idx + 1
                            let isSelected = isLineInSelection(lineNum)
                            HStack(alignment: .top, spacing: 8) {
                                Button {
                                    handleLineClick(lineNum)
                                } label: {
                                    Text("\(lineNum)")
                                        .font(.system(size: preferences.density.codeFontSize - 1, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(isSelected ? palette.accentSky : palette.fgFaint)
                                        .frame(minWidth: 34, alignment: .trailing)
                                }
                                .buttonStyle(.plain)
                                .help(OrbitL10n.tr("Click line to comment (Shift+Click for range)"))

                                Text(lineText.isEmpty ? " " : lineText)
                                    .font(.system(size: preferences.density.codeFontSize, design: .monospaced))
                                    .foregroundStyle(palette.fgPrimary)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 1.5)
                            .background(isSelected ? palette.accentSky.opacity(0.12) : Color.clear)
                        }
                    }
                    .padding(.vertical, 8)
                }
                .background(palette.code)

                if let start = commentStartLine {
                    let end = commentEndLine ?? start
                    let rangeTag = start == end ? "L\(start)" : "L\(min(start, end))-L\(max(start, end))"
                    OrbitMacHairline()
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(OrbitL10n.fmt("Comment on %@ (v%u, %@)", detail.summary.title, detail.summary.version, rangeTag))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.accentSky)
                            Spacer()
                            Button {
                                commentStartLine = nil
                                commentEndLine = nil
                                inlineCommentDraft = ""
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(palette.fgMuted)
                            }
                            .buttonStyle(.plain)
                        }
                        HStack(spacing: 6) {
                            TextField(OrbitL10n.tr("Add feedback about these lines…"), text: $inlineCommentDraft)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 11.5))
                                .onSubmit { sendInlineLineComment(detail: detail, start: min(start, end), end: max(start, end)) }
                            Button(OrbitL10n.tr("Send to Composer")) {
                                sendInlineLineComment(detail: detail, start: min(start, end), end: max(start, end))
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(inlineCommentDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    .padding(10)
                    .background(palette.drawer)
                }
            }
        }
    }

    // MARK: - History Mode with Inline Revision Diff Comparison

    @ViewBuilder
    private func artifactHistoryBody(
        detail: FfiArtifactDetail,
        latestVersion: UInt32?,
        palette: OrbitPalette
    ) -> some View {
        let sorted = detail.revisions.sorted { $0.version > $1.version }
        let resolvedLatest = latestVersion ?? sorted.first?.version ?? detail.summary.version

        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if isLoadingRevisionDiff {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(OrbitL10n.tr("Computing revision diff…"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(palette.fgMuted)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(palette.elevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                } else if let comp = revisionComparison {
                    artifactRevisionDiffCard(comparison: comp, palette: palette)
                }

                if sorted.isEmpty {
                    Text(OrbitL10n.tr("Only one revision recorded."))
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgMuted)
                        .padding(12)
                } else {
                    ForEach(Array(sorted.enumerated()), id: \.element.version) { idx, rev in
                        let isActive = detail.summary.version == rev.version
                        let previousRev = idx + 1 < sorted.count ? sorted[idx + 1] : nil
                        HStack(spacing: 8) {
                            Button {
                                loadArtifactRevision(artifactId: detail.summary.artifactId, version: rev.version)
                            } label: {
                                HStack(spacing: 8) {
                                    Text("v\(rev.version)")
                                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(isActive ? palette.accentSky : palette.fgPrimary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(palette.subtleFill, in: Capsule())

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(rev.summaryNote?.isEmpty == false ? (rev.summaryNote ?? "") : OrbitL10n.fmt("Revision %u", rev.version))
                                            .font(.system(size: 11.5, weight: .medium))
                                            .foregroundStyle(palette.fgPrimary)
                                            .lineLimit(2)
                                        Text("\(orbitFormatByteSize(rev.byteLen)) · \(OrbitMacSidebarPresentation.formatCompactRelativeTime(rfc3339: rev.createdAtRfc3339))")
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundStyle(palette.fgMuted)
                                    }
                                    Spacer(minLength: 4)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            if rev.version != resolvedLatest {
                                Button(OrbitL10n.tr("Compare with Latest")) {
                                    compareArtifactRevisions(
                                        artifactId: detail.summary.artifactId,
                                        baseVersion: rev.version,
                                        targetVersion: resolvedLatest
                                    )
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                                .disabled(isLoadingRevisionDiff)
                            } else if let prev = previousRev {
                                Button(OrbitL10n.fmt("Diff vs v%u", prev.version)) {
                                    compareArtifactRevisions(
                                        artifactId: detail.summary.artifactId,
                                        baseVersion: prev.version,
                                        targetVersion: rev.version
                                    )
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                                .disabled(isLoadingRevisionDiff)
                            }

                            if isActive {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 12))
                                    .foregroundStyle(palette.accentSky)
                            }
                        }
                        .padding(10)
                        .background(
                            isActive ? palette.activeRowFill : palette.elevated,
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                        )
                    }
                }
            }
            .padding(12)
        }
        .background(palette.drawer)
    }

    @ViewBuilder
    private func artifactRevisionDiffCard(
        comparison: OrbitArtifactRevisionComparison,
        palette: OrbitPalette
    ) -> some View {
        OrbitMacSurfaceCard(cornerRadius: 9, fill: palette.elevated) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.left.arrow.right")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(palette.accentSky)
                    Text("v\(comparison.baseVersion) → v\(comparison.targetVersion)")
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(palette.fgPrimary)
                    Text("+\(comparison.diff.additions)")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(palette.added)
                    Text("-\(comparison.diff.deletions)")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(palette.removed)
                    if comparison.diff.truncated {
                        Text(OrbitL10n.tr("(truncated)"))
                            .font(.system(size: 10))
                            .foregroundStyle(palette.fgMuted)
                    }
                    Spacer()
                    Button {
                        revisionComparison = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(palette.fgMuted)
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Close Revision Diff"))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(palette.drawer)

                OrbitMacHairline()

                if comparison.diff.additions == 0 && comparison.diff.deletions == 0 {
                    Text(OrbitL10n.tr("No line differences between these revisions."))
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgMuted)
                        .padding(10)
                } else {
                    ScrollView([.vertical, .horizontal]) {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(comparison.diff.lines) { line in
                                let bg: Color = {
                                    switch line.kind {
                                    case .added: return palette.added.opacity(0.14)
                                    case .removed: return palette.removed.opacity(0.14)
                                    case .unchanged: return Color.clear
                                    }
                                }()
                                let prefix: String = {
                                    switch line.kind {
                                    case .added: return "+"
                                    case .removed: return "-"
                                    case .unchanged: return " "
                                    }
                                }()
                                let prefixColor: Color = {
                                    switch line.kind {
                                    case .added: return palette.added
                                    case .removed: return palette.removed
                                    case .unchanged: return palette.fgFaint
                                    }
                                }()

                                HStack(spacing: 6) {
                                    Text(line.oldLineNumber.map(String.init) ?? "")
                                        .font(.system(size: 10, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(palette.fgFaint)
                                        .frame(width: 28, alignment: .trailing)
                                    Text(line.newLineNumber.map(String.init) ?? "")
                                        .font(.system(size: 10, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(palette.fgFaint)
                                        .frame(width: 28, alignment: .trailing)
                                    Text(prefix)
                                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                                        .foregroundStyle(prefixColor)
                                    Text(line.text.isEmpty ? " " : line.text)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(palette.fgPrimary)
                                        .textSelection(.enabled)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(bg)
                            }
                        }
                        .padding(.vertical, 6)
                    }
                    .frame(maxHeight: 280)
                    .background(palette.code)
                }
            }
        }
    }

    // MARK: - Artifact Actions

    private func isLineInSelection(_ lineNum: Int) -> Bool {
        guard let start = commentStartLine else { return false }
        let end = commentEndLine ?? start
        return lineNum >= min(start, end) && lineNum <= max(start, end)
    }

    private func handleLineClick(_ lineNum: Int) {
        let shiftHeld = NSEvent.modifierFlags.contains(.shift)
        if shiftHeld, commentStartLine != nil {
            commentEndLine = lineNum
        } else {
            commentStartLine = lineNum
            commentEndLine = lineNum
        }
    }

    private func sendInlineLineComment(detail: FfiArtifactDetail, start: Int, end: Int) {
        let note = inlineCommentDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !note.isEmpty else { return }
        let range = start == end ? "L\(start)" : "L\(start)-L\(end)"
        let cleanTitle = detail.summary.title.replacingOccurrences(of: "\"", with: "'")
        let formatted = "Artifact \"\(cleanTitle)\" (v\(detail.summary.version), \(range)): \(note)"
        orbitAppendTextToComposer(formatted, store: store, toastMessage: OrbitL10n.tr("Sent artifact line comment to Composer"))
        inlineCommentDraft = ""
        commentStartLine = nil
        commentEndLine = nil
    }

    private func loadArtifactRevision(artifactId: String, version: UInt32) {
        let cacheKey = "\(hostId)::\(artifactId)::v\(version)"
        if let cached = store.workbench.artifactDetailByCacheKey[cacheKey] {
            viewingRevisionDetail = cached
            viewMode = .preview
            return
        }
        Task { @MainActor in
            if let loaded = await store.loadArtifactDetailForTab(artifactId: artifactId, version: version) {
                viewingRevisionDetail = loaded
                viewMode = .preview
            }
        }
    }

    private func compareArtifactRevisions(artifactId: String, baseVersion: UInt32, targetVersion: UInt32) {
        isLoadingRevisionDiff = true
        Task { @MainActor in
            defer { isLoadingRevisionDiff = false }
            let baseKey = "\(hostId)::\(artifactId)::v\(baseVersion)"
            let targetKey = "\(hostId)::\(artifactId)::v\(targetVersion)"
            let baseDetail: FfiArtifactDetail?
            if let cached = store.workbench.artifactDetailByCacheKey[baseKey] {
                baseDetail = cached
            } else {
                baseDetail = await store.loadArtifactDetailForTab(artifactId: artifactId, version: baseVersion)
            }
            let targetDetail: FfiArtifactDetail?
            if let cached = store.workbench.artifactDetailByCacheKey[targetKey] {
                targetDetail = cached
            } else {
                targetDetail = await store.loadArtifactDetailForTab(artifactId: artifactId, version: targetVersion)
            }
            guard let oldContent = baseDetail?.content, let newContent = targetDetail?.content else {
                return
            }
            let diff = await Task.detached(priority: .userInitiated) {
                OrbitArtifactRevisionDiffLogic.diff(oldText: oldContent, newText: newContent)
            }.value
            guard !Task.isCancelled else { return }
            revisionComparison = OrbitArtifactRevisionComparison(
                baseVersion: baseVersion,
                targetVersion: targetVersion,
                diff: diff
            )
        }
    }

    private func deleteArtifact(artifactId: String) async {
        guard let core = store.session?.core, !hostId.isEmpty else { return }
        let hid = hostId
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.deleteArtifact(hostId: hid, artifactId: artifactId)
            }
            viewingRevisionDetail = nil
            revisionComparison = nil
            store.workbench.artifactDetailByCacheKey.removeValue(forKey: "\(hid)::\(artifactId)::latest")
            if store.activeArtifactDetail?.summary.artifactId == artifactId {
                store.activeArtifactDetail = nil
            }
            selectedArtifactId = nil
            await store.refreshArtifacts()
            if let first = store.activeArtifacts.first {
                selectedArtifactId = first.artifactId
                _ = await store.loadArtifactDetailForTab(artifactId: first.artifactId, version: nil)
            }
            store.showToast(OrbitL10n.tr("Deleted artifact"), style: .success)
        } catch {
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func downloadArtifact(_ detail: FfiArtifactDetail) {
        let slug = detail.summary.title
            .lowercased()
            .replacingOccurrences(of: #"[^a-z0-9._-]+"#, with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let baseName = slug.isEmpty ? "artifact" : slug
        let ext: String = {
            switch detail.summary.kind {
            case .markdown: return "md"
            case .html, .mcpApp: return "html"
            case .svg: return "svg"
            case .mermaid: return "mmd"
            case .code:
                let lang = (detail.summary.language ?? "").lowercased()
                return lang.isEmpty ? "txt" : lang
            }
        }()

        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(baseName)-v\(detail.summary.version).\(ext)"
        panel.canCreateDirectories = true
        let handleResponse: @MainActor (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let targetUrl = panel.url else { return }
            do {
                try Data(detail.content.utf8).write(to: targetUrl, options: .atomic)
                store.showToast(OrbitL10n.fmt("Saved %@", targetUrl.lastPathComponent), style: .success)
            } catch {
                store.showToast(error.localizedDescription, style: .error)
            }
        }
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            panel.beginSheetModal(for: window) { response in
                Task { @MainActor in handleResponse(response) }
            }
        } else {
            panel.begin { response in
                Task { @MainActor in handleResponse(response) }
            }
        }
    }

    private func sfSymbolForArtifactKind(_ kind: FfiArtifactKind) -> String {
        switch kind {
        case .markdown: return "doc.richtext"
        case .html: return "safari"
        case .mcpApp: return "app.dashed"
        case .svg: return "photo.artframe"
        case .mermaid: return "point.3.connected.trianglepath.dotted"
        case .code: return "chevron.left.forwardslash.chevron.right"
        }
    }
}

// MARK: - Kind-Specific Artifact Subviews (Safe SVG + 25–400% Zoom, JSON Tree, CSV Table)

private struct OrbitSafeSvgArtifactView: View {
    let svgContent: String
    @Binding var zoom: CGFloat
    let palette: OrbitPalette

    private static let scriptStripRegex = try? NSRegularExpression(
        pattern: #"<script\b[^>]*>[\s\S]*?</script>"#,
        options: [.caseInsensitive]
    )

    private var sanitizedImage: NSImage? {
        var safe = svgContent
        if let regex = Self.scriptStripRegex {
            let range = NSRange(safe.startIndex..<safe.endIndex, in: safe)
            safe = regex.stringByReplacingMatches(in: safe, options: [], range: range, withTemplate: "")
        }
        guard let data = safe.data(using: .utf8) else { return nil }
        return NSImage(data: data)
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            if let img = sanitizedImage {
                ScrollView([.horizontal, .vertical]) {
                    let baseSize = img.size.width > 0 && img.size.height > 0
                        ? img.size
                        : CGSize(width: 480, height: 320)
                    Image(nsImage: img)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: max(60, baseSize.width * zoom), height: max(60, baseSize.height * zoom))
                        .padding(24)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .background(palette.canvas)
            } else {
                Text(OrbitL10n.tr("Unable to render SVG preview"))
                    .font(.system(size: 12))
                    .foregroundStyle(palette.fgMuted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            // Floating 25%–400% Zoom Pill
            HStack(spacing: 6) {
                Button {
                    zoom = max(0.25, ((zoom - 0.25) * 100).rounded() / 100)
                } label: {
                    Image(systemName: "minus")
                        .font(.system(size: 10, weight: .bold))
                }
                .buttonStyle(.plain)
                .disabled(zoom <= 0.25)

                Button {
                    zoom = 1.0
                } label: {
                    Text("\(Int((zoom * 100).rounded()))%")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .frame(minWidth: 38)
                }
                .buttonStyle(.plain)

                Button {
                    zoom = min(4.0, ((zoom + 0.25) * 100).rounded() / 100)
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .bold))
                }
                .buttonStyle(.plain)
                .disabled(zoom >= 4.0)
            }
            .foregroundStyle(palette.fgPrimary)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .orbitLiquidGlassSurface(cornerRadius: 14, interactive: true)
            .padding(12)
        }
    }
}

private indirect enum OrbitJsonTreeValue: Sendable {
    case object([(String, OrbitJsonTreeValue)])
    case array([OrbitJsonTreeValue])
    case string(String)
    case number(String)
    case bool(Bool)
    case null

    static func parse(_ raw: String) -> OrbitJsonTreeValue? {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return nil
        }
        return convert(obj, depth: 0)
    }

    private static func convert(_ raw: Any, depth: Int) -> OrbitJsonTreeValue {
        guard depth < 12 else { return .string("…") }
        if raw is NSNull { return .null }
        if let dict = raw as? [String: Any] {
            let sorted = dict.keys.sorted().map { ($0, convert(dict[$0] ?? NSNull(), depth: depth + 1)) }
            return .object(sorted)
        }
        if let arr = raw as? [Any] {
            return .array(arr.prefix(200).map { convert($0, depth: depth + 1) })
        }
        if let num = raw as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return .bool(num.boolValue)
            }
            return .number(num.stringValue)
        }
        if let str = raw as? String {
            return .string(str)
        }
        return .string(String(describing: raw))
    }
}

private struct OrbitArtifactJsonTreeView: View {
    let rawJson: String
    let cacheKey: String
    let palette: OrbitPalette

    @State private var parsedRoot: OrbitJsonTreeValue? = nil
    @State private var lastParsedKey: String = ""

    var body: some View {
        ScrollView {
            if let root = parsedRoot {
                OrbitJsonTreeNodeRow(key: nil, value: root, palette: palette, depth: 0)
                    .padding(12)
            } else {
                Text(rawJson)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(palette.fgPrimary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
        }
        .background(palette.code)
        .task(id: cacheKey) {
            guard cacheKey != lastParsedKey else { return }
            let raw = rawJson
            let parsed = await Task.detached(priority: .userInitiated) {
                OrbitJsonTreeValue.parse(raw)
            }.value
            guard !Task.isCancelled else { return }
            parsedRoot = parsed
            lastParsedKey = cacheKey
        }
    }
}

private struct OrbitJsonTreeNodeRow: View {
    let key: String?
    let value: OrbitJsonTreeValue
    let palette: OrbitPalette
    let depth: Int
    @State private var isExpanded: Bool = true

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            switch value {
            case let .object(pairs):
                Button { isExpanded.toggle() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(palette.fgMuted)
                        if let key {
                            Text("\"\(key)\":")
                                .foregroundStyle(palette.accentSky)
                        }
                        Text(isExpanded ? "{" : "{ \(pairs.count) keys }")
                            .foregroundStyle(palette.fgMuted)
                    }
                    .font(.system(size: 11.5, design: .monospaced))
                }
                .buttonStyle(.plain)
                if isExpanded {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(pairs.enumerated()), id: \.offset) { _, pair in
                            OrbitJsonTreeNodeRow(key: pair.0, value: pair.1, palette: palette, depth: depth + 1)
                        }
                    }
                    .padding(.leading, 14)
                }

            case let .array(items):
                Button { isExpanded.toggle() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(palette.fgMuted)
                        if let key {
                            Text("\"\(key)\":")
                                .foregroundStyle(palette.accentSky)
                        }
                        Text(isExpanded ? "[" : "[ \(items.count) items ]")
                            .foregroundStyle(palette.fgMuted)
                    }
                    .font(.system(size: 11.5, design: .monospaced))
                }
                .buttonStyle(.plain)
                if isExpanded {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(items.enumerated()), id: \.offset) { idx, item in
                            OrbitJsonTreeNodeRow(key: "[\(idx)]", value: item, palette: palette, depth: depth + 1)
                        }
                    }
                    .padding(.leading, 14)
                }

            case let .string(str):
                leafRow(valueText: "\"\(str)\"", color: palette.direct)
            case let .number(num):
                leafRow(valueText: num, color: palette.warning)
            case let .bool(flag):
                leafRow(valueText: flag ? "true" : "false", color: palette.accentViolet)
            case .null:
                leafRow(valueText: "null", color: palette.fgFaint)
            }
        }
    }

    @ViewBuilder
    private func leafRow(valueText: String, color: Color) -> some View {
        HStack(alignment: .top, spacing: 5) {
            if let key {
                Text("\"\(key)\":")
                    .foregroundStyle(palette.accentSky)
            }
            Text(valueText)
                .foregroundStyle(color)
                .textSelection(.enabled)
        }
        .font(.system(size: 11.5, design: .monospaced))
    }
}

public enum OrbitArtifactCsvParserLogic {
    public static func parseRows(rawCsv: String, delimiter: Character, maxRows: Int = 250) -> [[String]] {
        let lines = rawCsv
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: true)
            .prefix(maxRows)
        return lines.map { parseCsvRow(String($0), delimiter: delimiter) }
    }

    public static func parseCsvRow(_ line: String, delimiter: Character) -> [String] {
        var result: [String] = []
        var field = ""
        var inQuotes = false
        let chars = Array(line)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == "\"" {
                if inQuotes && i + 1 < chars.count && chars[i + 1] == "\"" {
                    field.append("\"")
                    i += 1
                } else {
                    inQuotes.toggle()
                }
            } else if c == delimiter && !inQuotes {
                result.append(field)
                field = ""
            } else {
                field.append(c)
            }
            i += 1
        }
        result.append(field)
        return result
    }
}

private struct OrbitArtifactCsvTableView: View {
    let rawCsv: String
    let cacheKey: String
    let delimiter: Character
    let palette: OrbitPalette

    @State private var cachedRows: [[String]] = []
    @State private var lastParsedKey: String = ""

    var body: some View {
        let rows = cachedRows
        ScrollView([.vertical, .horizontal]) {
            if let header = rows.first {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 0) {
                        ForEach(Array(header.enumerated()), id: \.offset) { _, col in
                            Text(col)
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(palette.fgPrimary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .frame(minWidth: 110, alignment: .leading)
                        }
                    }
                    .background(palette.drawer)
                    OrbitMacHairline()

                    ForEach(Array(rows.dropFirst().enumerated()), id: \.offset) { rIdx, row in
                        HStack(spacing: 0) {
                            ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                                Text(cell)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(palette.fgSecondary)
                                    .textSelection(.enabled)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .frame(minWidth: 110, alignment: .leading)
                            }
                        }
                        .background(rIdx.isMultiple(of: 2) ? palette.canvas : palette.elevated.opacity(0.6))
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .padding(12)
            }
        }
        .background(palette.canvas)
        .task(id: "\(cacheKey)::\(delimiter)") {
            let fullKey = "\(cacheKey)::\(delimiter)"
            guard fullKey != lastParsedKey else { return }
            let raw = rawCsv
            let sep = delimiter
            let parsed: [[String]] = await Task.detached(priority: .userInitiated) {
                OrbitArtifactCsvParserLogic.parseRows(rawCsv: raw, delimiter: sep)
            }.value
            guard !Task.isCancelled else { return }
            cachedRows = parsed
            lastParsedKey = fullKey
        }
    }
}

// MARK: - 8. Persistent Ephemeral Browser Surface Cache + True Popout Reparenting + Responsive Browser & Live CDP Mode (M9.2)

public struct OrbitActivePreviewTunnelEntry: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let hostId: String
    public let port: UInt16
    public let localUrl: String

    public init(id: String, hostId: String, port: UInt16, localUrl: String) {
        self.id = id
        self.hostId = hostId
        self.port = port
        self.localUrl = localUrl
    }
}

public enum OrbitActivePreviewTunnelLogic {
    public static func parseTunnels(from map: [String: String]) -> [OrbitActivePreviewTunnelEntry] {
        map.compactMap { key, localUrl -> OrbitActivePreviewTunnelEntry? in
            let cleanUrl = localUrl.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanUrl.isEmpty, let sep = key.range(of: "::") else { return nil }
            let hostId = String(key[..<sep.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let portStr = String(key[sep.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !hostId.isEmpty, let port = UInt16(portStr), port > 0 else { return nil }
            return OrbitActivePreviewTunnelEntry(id: key, hostId: hostId, port: port, localUrl: cleanUrl)
        }.sorted { lhs, rhs in
            if lhs.hostId != rhs.hostId { return lhs.hostId < rhs.hostId }
            return lhs.port < rhs.port
        }
    }
}

@MainActor
@Observable
public final class OrbitMacBrowserSurfaceRegistry {
    public struct PersistedBrowserState: Equatable, Sendable {
        public var urlInput: String
        public var loadedURLString: String?
        public var viewportPresetRaw: String
        public var modeRaw: String

        public init(
            urlInput: String,
            loadedURLString: String?,
            viewportPresetRaw: String,
            modeRaw: String
        ) {
            self.urlInput = urlInput
            self.loadedURLString = loadedURLString
            self.viewportPresetRaw = viewportPresetRaw
            self.modeRaw = modeRaw
        }
    }

    public static let shared = OrbitMacBrowserSurfaceRegistry()
    private static let maxCachedWebViews = 6

    public private(set) var detachedSurfaceKeys: Set<String> = []
    public private(set) var reattachNonceBySurfaceKey: [String: UInt64] = [:]

    @ObservationIgnored private var webViews: [String: WKWebView] = [:]
    @ObservationIgnored private var order: [String] = []
    @ObservationIgnored private var stateBySurfaceKey: [String: PersistedBrowserState] = [:]
    @ObservationIgnored private var detachedPopouts: [String: OrbitReparentedBrowserPopoutWindowController] = [:]
    @ObservationIgnored private var cascadeOffsetIndex: Int = 0

    private init() {}

    public func webView(for key: String) -> WKWebView {
        if let existing = webViews[key] {
            touch(key)
            return existing
        }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        let created = WKWebView(frame: .zero, configuration: config)
        created.allowsBackForwardNavigationGestures = true
        webViews[key] = created
        touch(key)
        evictOldestIfNeeded(protecting: key)
        return created
    }

    public func existingWebView(for key: String) -> WKWebView? {
        webViews[key]
    }

    public func state(for surfaceKey: String) -> PersistedBrowserState? {
        stateBySurfaceKey[surfaceKey]
    }

    public func saveState(_ state: PersistedBrowserState, for surfaceKey: String) {
        stateBySurfaceKey[surfaceKey] = state
    }

    public func isDetached(surfaceKey: String) -> Bool {
        detachedSurfaceKeys.contains(surfaceKey)
    }

    public func reattachNonce(for surfaceKey: String) -> UInt64 {
        reattachNonceBySurfaceKey[surfaceKey] ?? 0
    }

    public func bringPopoutToFront(surfaceKey: String) {
        guard let popout = detachedPopouts[surfaceKey] else { return }
        popout.present()
    }

    /// Reparents the live `WKWebView` directly into a floating popout window with ZERO page reload
    /// and ZERO login/scroll state loss, re-attaching seamlessly when the window closes or docks back.
    public func detachToPopoutWindow(
        surfaceKey: String,
        initialURL: URL?,
        title: String,
        hostId: String?,
        onDockBack: ((_ urlString: String, _ title: String, _ hostId: String?) -> Void)?
    ) {
        if let existing = detachedPopouts[surfaceKey] {
            existing.present()
            return
        }
        let liveWebView = webView(for: surfaceKey)
        if liveWebView.url == nil,
           let initialURL,
           OrbitSandboxedWebPolicy.isAllowedNavigationURL(initialURL, isInlineHtmlMode: false) {
            liveWebView.load(URLRequest(url: initialURL))
        }
        let resolvedURL = liveWebView.url ?? initialURL
        let resolvedTitle = !title.isEmpty
            ? title
            : ((liveWebView.title?.isEmpty == false ? liveWebView.title : nil) ?? resolvedURL?.host ?? "Browser")

        let controller = OrbitReparentedBrowserPopoutWindowController(
            surfaceKey: surfaceKey,
            webView: liveWebView,
            initialURL: resolvedURL,
            initialTitle: resolvedTitle,
            hostId: hostId,
            cascadeStep: cascadeOffsetIndex,
            onURLChanged: { [weak self] nextURL in
                guard let self, !nextURL.isEmpty else { return }
                var saved = self.stateBySurfaceKey[surfaceKey] ?? PersistedBrowserState(
                    urlInput: nextURL,
                    loadedURLString: nextURL,
                    viewportPresetRaw: OrbitBrowserViewportPreset.fluid.rawValue,
                    modeRaw: OrbitBrowserMode.preview.rawValue
                )
                saved.urlInput = nextURL
                saved.loadedURLString = nextURL
                self.stateBySurfaceKey[surfaceKey] = saved
            },
            onReattach: { [weak self] finalURL, finalTitle, shouldNotifyDockBack in
                guard let self else { return }
                self.detachedPopouts.removeValue(forKey: surfaceKey)
                self.detachedSurfaceKeys.remove(surfaceKey)
                if !finalURL.isEmpty {
                    var saved = self.stateBySurfaceKey[surfaceKey] ?? PersistedBrowserState(
                        urlInput: finalURL,
                        loadedURLString: finalURL,
                        viewportPresetRaw: OrbitBrowserViewportPreset.fluid.rawValue,
                        modeRaw: OrbitBrowserMode.preview.rawValue
                    )
                    saved.urlInput = finalURL
                    saved.loadedURLString = finalURL
                    self.stateBySurfaceKey[surfaceKey] = saved
                }
                self.reattachNonceBySurfaceKey[surfaceKey, default: 0] &+= 1
                if shouldNotifyDockBack {
                    onDockBack?(finalURL, finalTitle, hostId)
                }
            }
        )
        cascadeOffsetIndex = (cascadeOffsetIndex + 1) % 8
        detachedPopouts[surfaceKey] = controller
        detachedSurfaceKeys.insert(surfaceKey)
        controller.present()
    }

    public func dockBack(surfaceKey: String) {
        guard let popout = detachedPopouts[surfaceKey] else { return }
        popout.performDockBack(notifyHostDockBack: false)
    }

    public func evict(surfaceKey: String) {
        detachedPopouts.removeValue(forKey: surfaceKey)?.closeWithoutReattach()
        detachedSurfaceKeys.remove(surfaceKey)
        reattachNonceBySurfaceKey.removeValue(forKey: surfaceKey)
        stateBySurfaceKey.removeValue(forKey: surfaceKey)
        if let idx = order.firstIndex(of: surfaceKey) {
            order.remove(at: idx)
        }
        if let evicted = webViews.removeValue(forKey: surfaceKey) {
            teardown(evicted)
        }
    }

    public func evictScope(prefix: String) {
        guard !prefix.isEmpty else { return }
        let matchingKeys = Set(webViews.keys.filter { $0.hasPrefix(prefix) })
            .union(stateBySurfaceKey.keys.filter { $0.hasPrefix(prefix) })
            .union(detachedPopouts.keys.filter { $0.hasPrefix(prefix) })
        for key in matchingKeys {
            evict(surfaceKey: key)
        }
    }

    public func closeAll() {
        for (_, popout) in detachedPopouts {
            popout.closeWithoutReattach()
        }
        detachedPopouts.removeAll()
        detachedSurfaceKeys.removeAll()
        reattachNonceBySurfaceKey.removeAll()
        stateBySurfaceKey.removeAll()
        let all = Array(webViews.values)
        webViews.removeAll()
        order.removeAll()
        for webView in all {
            teardown(webView)
        }
    }

    private func evictOldestIfNeeded(protecting protectedKey: String) {
        var idx = 0
        while order.count > Self.maxCachedWebViews && idx < order.count {
            let candidate = order[idx]
            if candidate == protectedKey || detachedPopouts[candidate] != nil {
                idx += 1
                continue
            }
            order.remove(at: idx)
            if let evicted = webViews.removeValue(forKey: candidate) {
                teardown(evicted)
            }
        }
    }

    private func teardown(_ webView: WKWebView) {
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.removeFromSuperview()
        webView.loadHTMLString("", baseURL: nil)
    }

    private func touch(_ key: String) {
        if let idx = order.firstIndex(of: key) { order.remove(at: idx) }
        order.append(key)
    }
}

public extension OrbitBrowserPopoutWindowController {
    /// Reparents the live `WKWebView` from `OrbitMacBrowserSurfaceRegistry` directly into a floating
    /// browser window (ZERO page reload, ZERO login/scroll loss) and re-attaches seamlessly on close.
    func openReparentedPopout(
        surfaceKey: String,
        urlString: String,
        title: String,
        hostId: String?
    ) {
        let validated = Self.validatedHTTPURL(urlString)
        guard validated != nil || OrbitMacBrowserSurfaceRegistry.shared.existingWebView(for: surfaceKey)?.url != nil else {
            NSSound.beep()
            return
        }
        OrbitMacBrowserSurfaceRegistry.shared.detachToPopoutWindow(
            surfaceKey: surfaceKey,
            initialURL: validated,
            title: title,
            hostId: hostId,
            onDockBack: { [weak self] finalURL, finalTitle, hostId in
                self?.onDockBack?(finalURL, finalTitle, hostId)
            }
        )
    }
}

@MainActor
@Observable
private final class OrbitReparentedPopoutModel {
    var addressText: String
    var pageTitle: String
    var canGoBack: Bool = false
    var canGoForward: Bool = false
    var isLoading: Bool = false
    var loadError: String? = nil

    @ObservationIgnored weak var webView: WKWebView?

    init(initialURL: URL?, initialTitle: String) {
        self.addressText = initialURL?.absoluteString ?? ""
        self.pageTitle = initialTitle
    }

    func navigate(to raw: String) {
        guard let url = OrbitMacBrowserWorkbenchView.normalizeSmartURL(raw),
              OrbitSandboxedWebPolicy.isAllowedNavigationURL(url, isInlineHtmlMode: false) else {
            loadError = OrbitL10n.tr("Blocked URL — only HTTPS and loopback HTTP are allowed")
            return
        }
        loadError = nil
        addressText = url.absoluteString
        webView?.load(URLRequest(url: url))
    }

    func goBack() { webView?.goBack() }
    func goForward() { webView?.goForward() }
    func reloadOrStop() {
        if isLoading {
            webView?.stopLoading()
        } else {
            webView?.reload()
        }
    }
}

@MainActor
private final class OrbitReparentedBrowserPopoutWindowController: NSWindowController, NSWindowDelegate, WKNavigationDelegate {
    private let surfaceKey: String
    private weak var webView: WKWebView?
    private let hostId: String?
    private let model: OrbitReparentedPopoutModel
    private let webContainer = NSView()
    private let onURLChanged: (String) -> Void
    private let onReattach: (_ finalURL: String, _ finalTitle: String, _ notifyDockBack: Bool) -> Void
    private var didFinish = false

    init(
        surfaceKey: String,
        webView: WKWebView,
        initialURL: URL?,
        initialTitle: String,
        hostId: String?,
        cascadeStep: Int,
        onURLChanged: @escaping (String) -> Void,
        onReattach: @escaping (_ finalURL: String, _ finalTitle: String, _ notifyDockBack: Bool) -> Void
    ) {
        self.surfaceKey = surfaceKey
        self.webView = webView
        self.hostId = hostId
        self.model = OrbitReparentedPopoutModel(initialURL: initialURL, initialTitle: initialTitle)
        self.onURLChanged = onURLChanged
        self.onReattach = onReattach

        let rect = NSRect(x: 0, y: 0, width: 1120, height: 760)
        let win = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = initialTitle
        win.minSize = NSSize(width: 500, height: 380)
        win.isReleasedWhenClosed = false

        super.init(window: win)
        win.delegate = self

        let root = NSView(frame: rect)
        root.translatesAutoresizingMaskIntoConstraints = true
        root.autoresizingMask = [.width, .height]

        let toolbarHosting = NSHostingView(
            rootView: OrbitReparentedBrowserPopoutToolbarView(
                model: model,
                onDockBack: { [weak self] in
                    self?.performDockBack(notifyHostDockBack: true)
                }
            )
        )
        toolbarHosting.translatesAutoresizingMaskIntoConstraints = false

        let divider = NSBox()
        divider.boxType = .separator
        divider.translatesAutoresizingMaskIntoConstraints = false

        webContainer.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(toolbarHosting)
        root.addSubview(divider)
        root.addSubview(webContainer)

        NSLayoutConstraint.activate([
            toolbarHosting.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            toolbarHosting.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            toolbarHosting.topAnchor.constraint(equalTo: root.topAnchor),

            divider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            divider.topAnchor.constraint(equalTo: toolbarHosting.bottomAnchor),
            divider.heightAnchor.constraint(equalToConstant: 1),

            webContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            webContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            webContainer.topAnchor.constraint(equalTo: divider.bottomAnchor),
            webContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])

        win.contentView = root
        mountLiveWebView(webView)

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

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func mountLiveWebView(_ liveWebView: WKWebView) {
        liveWebView.removeFromSuperview()
        liveWebView.translatesAutoresizingMaskIntoConstraints = false
        webContainer.addSubview(liveWebView)
        NSLayoutConstraint.activate([
            liveWebView.leadingAnchor.constraint(equalTo: webContainer.leadingAnchor),
            liveWebView.trailingAnchor.constraint(equalTo: webContainer.trailingAnchor),
            liveWebView.topAnchor.constraint(equalTo: webContainer.topAnchor),
            liveWebView.bottomAnchor.constraint(equalTo: webContainer.bottomAnchor),
        ])
        liveWebView.navigationDelegate = self
        model.webView = liveWebView
        syncState(from: liveWebView)
    }

    func present() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func performDockBack(notifyHostDockBack: Bool) {
        guard !didFinish else { return }
        didFinish = true
        let finalURL = webView?.url?.absoluteString ?? model.addressText
        let finalTitle = model.pageTitle
        detachWebViewCleanly()
        window?.delegate = nil
        window?.close()
        onReattach(finalURL, finalTitle, notifyHostDockBack)
    }

    func closeWithoutReattach() {
        guard !didFinish else { return }
        didFinish = true
        detachWebViewCleanly()
        window?.delegate = nil
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard !didFinish else { return }
        didFinish = true
        let finalURL = webView?.url?.absoluteString ?? model.addressText
        let finalTitle = model.pageTitle
        detachWebViewCleanly()
        window?.delegate = nil
        onReattach(finalURL, finalTitle, false)
    }

    private func detachWebViewCleanly() {
        if let webView {
            if webView.navigationDelegate === self {
                webView.navigationDelegate = nil
            }
            if webView.superview === webContainer {
                webView.removeFromSuperview()
            }
        }
        model.webView = nil
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        guard let target = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }
        let allowed = OrbitSandboxedWebPolicy.isAllowedNavigationURL(target, isInlineHtmlMode: false)
        decisionHandler(allowed ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        syncState(from: webView)
        model.isLoading = true
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        syncState(from: webView)
        model.isLoading = false
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        syncState(from: webView)
        model.isLoading = false
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        syncState(from: webView)
        model.isLoading = false
    }

    private func syncState(from webView: WKWebView) {
        model.canGoBack = webView.canGoBack
        model.canGoForward = webView.canGoForward
        model.isLoading = webView.isLoading
        if let url = webView.url?.absoluteString, !url.isEmpty {
            model.addressText = url
            onURLChanged(url)
        }
        if let title = webView.title, !title.isEmpty {
            model.pageTitle = title
            window?.title = title
        }
    }
}

private struct OrbitReparentedBrowserPopoutToolbarView: View {
    @Bindable var model: OrbitReparentedPopoutModel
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
                        .onSubmit { model.navigate(to: model.addressText) }
                }
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(palette.code, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(palette.hairline, lineWidth: 0.5))

                Button {
                    if let url = OrbitMacBrowserWorkbenchView.normalizeSmartURL(model.addressText),
                       OrbitSandboxedWebPolicy.isAllowedNavigationURL(url, isInlineHtmlMode: false) {
                        NSWorkspace.shared.open(url)
                    }
                } label: {
                    Image(systemName: "arrow.up.right.square")
                        .font(.system(size: 12, weight: .medium))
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

            if let loadError = model.loadError {
                OrbitMacHairline()
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.danger)
                    Text(loadError)
                        .font(.system(size: 11))
                        .foregroundStyle(palette.danger)
                    Spacer()
                    Button {
                        model.loadError = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(palette.fgMuted)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(palette.danger.opacity(0.09))
            }
        }
        .environment(\.orbitPalette, palette)
    }
}

@MainActor
@Observable
private final class OrbitBrowserNavController {
    var canGoBack: Bool = false
    var canGoForward: Bool = false
    var isLoading: Bool = false
    var currentURLString: String = ""
    var pageTitle: String = ""
    @ObservationIgnored
    weak var webView: WKWebView?

    func goBack() { webView?.goBack() }
    func goForward() { webView?.goForward() }
    func reload() { webView?.reload() }
}

@MainActor
private final class OrbitBrowserHostContainerView: NSView {
    func mountIfNeeded(_ webView: WKWebView) {
        if webView.superview === self { return }
        webView.removeFromSuperview()
        webView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(webView)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: trailingAnchor),
            webView.topAnchor.constraint(equalTo: topAnchor),
            webView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
}

private struct OrbitPersistentBrowserWebView: NSViewRepresentable {
    let surfaceKey: String
    let targetURL: URL
    let isDetached: Bool
    let reattachNonce: UInt64
    let navController: OrbitBrowserNavController

    func makeCoordinator() -> Coordinator {
        Coordinator(navController: navController)
    }

    func makeNSView(context: Context) -> OrbitBrowserHostContainerView {
        let container = OrbitBrowserHostContainerView()
        sync(container: container, coordinator: context.coordinator)
        return container
    }

    func updateNSView(_ container: OrbitBrowserHostContainerView, context: Context) {
        sync(container: container, coordinator: context.coordinator)
    }

    private func sync(container: OrbitBrowserHostContainerView, coordinator: Coordinator) {
        guard !isDetached else { return }
        let webView = OrbitMacBrowserSurfaceRegistry.shared.webView(for: surfaceKey)
        let didJustReattach = coordinator.lastReattachNonce != reattachNonce
        coordinator.lastReattachNonce = reattachNonce

        container.mountIfNeeded(webView)
        webView.navigationDelegate = coordinator
        navController.webView = webView
        coordinator.syncFromWebView(webView)

        guard OrbitSandboxedWebPolicy.isAllowedNavigationURL(targetURL, isInlineHtmlMode: false) else { return }
        // Preserve live DOM/scroll/login state after reparenting or Inspector collapse/expand.
        if (coordinator.lastRequestedURL == nil || didJustReattach), webView.url != nil {
            coordinator.lastRequestedURL = targetURL
            return
        }
        if coordinator.lastRequestedURL != targetURL {
            coordinator.lastRequestedURL = targetURL
            if webView.url != targetURL {
                webView.load(URLRequest(url: targetURL))
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        let navController: OrbitBrowserNavController
        var lastRequestedURL: URL?
        var lastReattachNonce: UInt64 = 0

        init(navController: OrbitBrowserNavController) {
            self.navController = navController
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
        ) {
            guard let target = navigationAction.request.url else {
                decisionHandler(.cancel)
                return
            }
            let allowed = OrbitSandboxedWebPolicy.isAllowedNavigationURL(target, isInlineHtmlMode: false)
            decisionHandler(allowed ? .allow : .cancel)
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            syncFromWebView(webView)
            navController.isLoading = true
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            syncFromWebView(webView)
            navController.isLoading = false
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            syncFromWebView(webView)
            navController.isLoading = false
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            syncFromWebView(webView)
            navController.isLoading = false
        }

        func syncFromWebView(_ webView: WKWebView) {
            navController.canGoBack = webView.canGoBack
            navController.canGoForward = webView.canGoForward
            if let url = webView.url?.absoluteString, !url.isEmpty {
                navController.currentURLString = url
            }
            if let title = webView.title, !title.isEmpty {
                navController.pageTitle = title
            }
        }
    }
}

/// Transparent AppKit interactive overlay for the Live CDP screenshot canvas that forwards both
/// left clicks (normalized `0...1`) and coalesced trackpad/mouse wheel scroll deltas (`scroll` RPC).
private struct OrbitCdpInteractiveCanvasOverlay: NSViewRepresentable {
    let onNormalizedTap: (CGPoint) -> Void
    let onScroll: (Double, Double) -> Void

    func makeNSView(context: Context) -> InteractiveNSView {
        let view = InteractiveNSView()
        view.onNormalizedTap = onNormalizedTap
        view.onScroll = onScroll
        return view
    }

    func updateNSView(_ nsView: InteractiveNSView, context: Context) {
        nsView.onNormalizedTap = onNormalizedTap
        nsView.onScroll = onScroll
    }

    static func dismantleNSView(_ nsView: InteractiveNSView, coordinator: ()) {
        nsView.cancelPendingScrollFlush()
    }

    @MainActor
    final class InteractiveNSView: NSView {
        var onNormalizedTap: ((CGPoint) -> Void)?
        var onScroll: ((Double, Double) -> Void)?
        private var pendingDeltaX: Double = 0
        private var pendingDeltaY: Double = 0
        private var flushTask: Task<Void, Never>? = nil

        override var isFlipped: Bool { true }

        func cancelPendingScrollFlush() {
            flushTask?.cancel()
            flushTask = nil
            pendingDeltaX = 0
            pendingDeltaY = 0
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if newWindow == nil {
                cancelPendingScrollFlush()
            }
        }

        override func mouseUp(with event: NSEvent) {
            let point = convert(event.locationInWindow, from: nil)
            guard bounds.width > 1, bounds.height > 1 else { return }
            let normX = max(0, min(1, point.x / bounds.width))
            let normY = max(0, min(1, point.y / bounds.height))
            onNormalizedTap?(CGPoint(x: normX, y: normY))
        }

        override func scrollWheel(with event: NSEvent) {
            // Invert AppKit natural scrolling deltas to browser viewport scroll direction (`deltaY > 0` scrolls down).
            let multiplier: Double = event.hasPreciseScrollingDeltas ? 1.4 : 24.0
            pendingDeltaX += -Double(event.scrollingDeltaX) * multiplier
            pendingDeltaY += -Double(event.scrollingDeltaY) * multiplier
            guard flushTask == nil else { return }
            flushTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(nanoseconds: 140_000_000)
                } catch {
                    return
                }
                guard let self, !Task.isCancelled else { return }
                let dx = self.pendingDeltaX
                let dy = self.pendingDeltaY
                self.pendingDeltaX = 0
                self.pendingDeltaY = 0
                self.flushTask = nil
                if abs(dx) >= 1 || abs(dy) >= 1 {
                    self.onScroll?(dx.rounded(), dy.rounded())
                }
            }
        }
    }
}

private struct OrbitBrowserWidthPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat = 520
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 { value = next }
    }
}

// MARK: - Live CDP Decodable Protocol Models

private struct OrbitCdpBrowserSnapshotResponse: Decodable {
    let hostId: String
    let sessions: [OrbitCdpSessionSummary]
    let chromeBinary: String?

    enum CodingKeys: String, CodingKey {
        case hostId = "host_id"
        case sessions
        case chromeBinary = "chrome_binary"
    }
}

private struct OrbitCdpActionAudit: Decodable, Identifiable, Equatable {
    let id: String
    let action: String
    let target: String
    let ok: Bool
    let detail: String
    let timestampMs: UInt64

    enum CodingKeys: String, CodingKey {
        case id, action, target, ok, detail
        case timestampMs = "timestamp_ms"
    }
}

private struct OrbitCdpSessionSummary: Decodable, Identifiable, Equatable {
    var id: String { sessionId }
    let sessionId: String
    let agentId: String?
    let url: String
    let title: String
    let viewportWidth: UInt32
    let viewportHeight: UInt32
    let headless: Bool
    let elementCount: UInt32
    let consoleErrors: [String]
    let recentActions: [OrbitCdpActionAudit]
    let lastScreenshotBase64: String?
    let updatedAtMs: UInt64

    enum CodingKeys: String, CodingKey {
        case sessionId = "session_id"
        case agentId = "agent_id"
        case url, title, headless
        case viewportWidth = "viewport_width"
        case viewportHeight = "viewport_height"
        case elementCount = "element_count"
        case consoleErrors = "console_errors"
        case recentActions = "recent_actions"
        case lastScreenshotBase64 = "last_screenshot_base64"
        case updatedAtMs = "updated_at_ms"
    }
}

private struct OrbitCdpPickedElementBox: Decodable, Equatable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double
}

private struct OrbitCdpPickedElementInfo: Decodable, Equatable {
    let selector: String
    let tag: String
    let textPreview: String
    let computedBox: OrbitCdpPickedElementBox?
    let outerHtmlExcerpt: String
    let pageUrl: String

    enum CodingKeys: String, CodingKey {
        case selector, tag
        case textPreview = "text_preview"
        case computedBox = "computed_box"
        case outerHtmlExcerpt = "outer_html_excerpt"
        case pageUrl = "page_url"
    }
}

private struct OrbitCdpActionResponse: Decodable {
    let session: OrbitCdpSessionSummary
    let screenshotBase64: String?
    let pickedElement: OrbitCdpPickedElementInfo?

    enum CodingKeys: String, CodingKey {
        case session
        case screenshotBase64 = "screenshot_base64"
        case pickedElement = "picked_element"
    }
}

private enum OrbitBrowserMode: String, CaseIterable {
    case preview
    case liveCdp
}

private enum OrbitBrowserViewportPreset: String, CaseIterable, Identifiable {
    case fluid
    case desktop1280
    case tablet768
    case mobile390

    var id: String { rawValue }

    var label: String {
        switch self {
        case .fluid: return "Fluid"
        case .desktop1280: return "Desktop 1280"
        case .tablet768: return "Tablet 768"
        case .mobile390: return "Mobile 390"
        }
    }

    var targetWidth: CGFloat? {
        switch self {
        case .fluid: return nil
        case .desktop1280: return 1280
        case .tablet768: return 768
        case .mobile390: return 390
        }
    }

    var symbolName: String {
        switch self {
        case .fluid: return "rectangle.arrowtriangle.2.outward"
        case .desktop1280: return "desktopcomputer"
        case .tablet768: return "ipad"
        case .mobile390: return "iphone"
        }
    }
}

public struct OrbitMacBrowserWorkbenchView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    public var initialUrl: String?
    public var tabId: String
    public var isVisible: Bool

    public init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        initialUrl: String? = nil,
        tabId: String = "browser",
        isVisible: Bool = true
    ) {
        self.store = store
        self.preferences = preferences
        self.initialUrl = initialUrl
        self.tabId = tabId
        self.isVisible = isVisible
    }

    @Environment(\.colorScheme) private var colorScheme
    @State private var mode: OrbitBrowserMode = .preview
    @State private var urlInput: String = "http://127.0.0.1:3000"
    @State private var loadedURL: URL?
    @State private var viewportPreset: OrbitBrowserViewportPreset = .fluid
    @State private var navController = OrbitBrowserNavController()
    @State private var isOpeningTunnel: Bool = false
    @State private var isTunnelsPopoverOpen: Bool = false
    @State private var toolbarWidth: CGFloat = 520
    @State private var didRestoreSurfaceKey: String = ""
    @FocusState private var isAddressBarFocused: Bool

    // Live CDP mode state
    @State private var cdpSessions: [OrbitCdpSessionSummary] = []
    @State private var activeCdpSessionId: String? = nil
    @State private var cdpChromeBinary: String? = nil
    @State private var cdpBusy: Bool = false
    @State private var pickElementMode: Bool = false
    @State private var consoleDrawerOpen: Bool = false
    @State private var auditDrawerOpen: Bool = false
    @State private var cdpTypeInput: String = ""
    @State private var cdpTypeSubmitOnEnter: Bool = true
    @State private var cdpAutoRefreshEnabled: Bool = false
    @State private var pickedHighlight: (box: OrbitCdpPickedElementBox, vw: Double, vh: Double)? = nil
    @State private var highlightClearTask: Task<Void, Never>? = nil
    @State private var cachedCdpScreenshotImage: NSImage? = nil
    @State private var cachedCdpScreenshotSource: String? = nil
    @State private var cdpScreenshotDecodeTask: Task<Void, Never>? = nil

    private var hostId: String {
        store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId ?? ""
    }

    private var isRemoteHost: Bool {
        guard let host = store.fleet.hosts.first(where: { $0.hostId == hostId }) else { return false }
        return !host.isLocal
    }

    private var activeCdpSession: OrbitCdpSessionSummary? {
        if let activeCdpSessionId, let matched = cdpSessions.first(where: { $0.sessionId == activeCdpSessionId }) {
            return matched
        }
        return cdpSessions.first
    }

    private var browserSurfaceKey: String {
        "\(store.activeScope?.storageKey ?? hostId)::browser::\(tabId)"
    }

    private func persistBrowserState() {
        OrbitMacBrowserSurfaceRegistry.shared.saveState(
            OrbitMacBrowserSurfaceRegistry.PersistedBrowserState(
                urlInput: urlInput,
                loadedURLString: loadedURL?.absoluteString,
                viewportPresetRaw: viewportPreset.rawValue,
                modeRaw: mode.rawValue
            ),
            for: browserSurfaceKey
        )
    }

    private func restoreBrowserStateIfNeeded() {
        let key = browserSurfaceKey
        guard didRestoreSurfaceKey != key else { return }
        didRestoreSurfaceKey = key
        if let saved = OrbitMacBrowserSurfaceRegistry.shared.state(for: key) {
            urlInput = saved.urlInput
            if let loadedStr = saved.loadedURLString,
               let url = Self.normalizeSmartURL(loadedStr),
               OrbitSandboxedWebPolicy.isAllowedNavigationURL(url, isInlineHtmlMode: false) {
                loadedURL = url
            }
            if let restoredPreset = OrbitBrowserViewportPreset(rawValue: saved.viewportPresetRaw) {
                viewportPreset = restoredPreset
            }
            if let restoredMode = OrbitBrowserMode(rawValue: saved.modeRaw) {
                mode = restoredMode
            }
            return
        }
        if let liveURL = OrbitMacBrowserSurfaceRegistry.shared.existingWebView(for: key)?.url {
            urlInput = liveURL.absoluteString
            loadedURL = liveURL
            persistBrowserState()
        }
    }

    public var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let activeTunnels = OrbitActivePreviewTunnelLogic.parseTunnels(from: store.workbench.activePreviewTunnelsByKey)
        let isDetached = OrbitMacBrowserSurfaceRegistry.shared.isDetached(surfaceKey: browserSurfaceKey)
        let reattachNonce = OrbitMacBrowserSurfaceRegistry.shared.reattachNonce(for: browserSurfaceKey)
        let isAppVisible = OrbitMacAppVisibilityState.shared.isVisible

        VStack(spacing: 0) {
            browserToolbar(palette: palette, activeTunnels: activeTunnels)
            OrbitMacHairline()

            // Remote loopback tunnel helper bar
            if mode == .preview, isRemoteHost, let loopbackPort = extractLoopbackPort(from: urlInput) {
                HStack(spacing: 8) {
                    Image(systemName: "network.badge.shield.half.filled")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.accentSky)
                    Text(OrbitL10n.fmt("Remote host localhost:%u can be forwarded over an E2EE tunnel.", loopbackPort))
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(1)
                    Spacer()
                    Button {
                        openTunnelForPort(loopbackPort)
                    } label: {
                        Text(isOpeningTunnel ? OrbitL10n.tr("Tunneling…") : OrbitL10n.tr("Open Tunnel"))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                    .disabled(isOpeningTunnel)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(palette.accentSky.opacity(0.08))
                OrbitMacHairline()
            }

            if mode == .preview {
                previewCanvas(palette: palette, isDetached: isDetached, reattachNonce: reattachNonce)
            } else {
                liveCdpBody(palette: palette)
            }
        }
        .background {
            GeometryReader { geo in
                Color.clear
                    .preference(key: OrbitBrowserWidthPreferenceKey.self, value: geo.size.width)
            }
        }
        .onPreferenceChange(OrbitBrowserWidthPreferenceKey.self) { nextWidth in
            if abs(toolbarWidth - nextWidth) > 2 {
                toolbarWidth = nextWidth
            }
        }
        .background {
            if isVisible {
                // Keyboard shortcuts (`⌘L` focus URL, `⌘R` reload) — only active while this tab is visible.
                Group {
                    Button("") { isAddressBarFocused = true }
                        .keyboardShortcut("l", modifiers: .command)
                    Button("") { reloadActiveBrowser() }
                        .keyboardShortcut("r", modifiers: .command)
                }
                .frame(width: 0, height: 0)
                .opacity(0)
            }
        }
        .onChange(of: store.workbench.browserReloadNonce) { _, _ in
            guard isVisible else { return }
            reloadActiveBrowser()
        }
        .onChange(of: reattachNonce) { _, _ in
            if let liveURL = OrbitMacBrowserSurfaceRegistry.shared.existingWebView(for: browserSurfaceKey)?.url {
                urlInput = liveURL.absoluteString
                loadedURL = liveURL
                persistBrowserState()
            }
        }
        .onChange(of: navController.currentURLString) { _, updated in
            if !updated.isEmpty && !isAddressBarFocused && mode == .preview {
                urlInput = updated
                if let parsed = Self.normalizeSmartURL(updated),
                   OrbitSandboxedWebPolicy.isAllowedNavigationURL(parsed, isInlineHtmlMode: false) {
                    loadedURL = parsed
                }
                persistBrowserState()
            }
        }
        .onChange(of: mode) { _, _ in
            persistBrowserState()
        }
        .onChange(of: viewportPreset) { _, _ in
            persistBrowserState()
        }
        .onChange(of: activeCdpSession?.lastScreenshotBase64, initial: true) { _, nextBase64 in
            cdpScreenshotDecodeTask?.cancel()
            guard let nextBase64, !nextBase64.isEmpty else {
                cachedCdpScreenshotSource = nil
                cachedCdpScreenshotImage = nil
                return
            }
            if cachedCdpScreenshotSource == nextBase64, cachedCdpScreenshotImage != nil {
                return
            }
            let payload = nextBase64
            cdpScreenshotDecodeTask = Task { @MainActor in
                let decoded: (cgImage: CGImage, size: CGSize)? = await Task.detached(priority: .userInitiated) {
                    guard let data = Data(base64Encoded: payload),
                          let source = CGImageSourceCreateWithData(data as CFData, nil),
                          let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                        return nil
                    }
                    return (cgImage, CGSize(width: cgImage.width, height: cgImage.height))
                }.value
                guard !Task.isCancelled else { return }
                cachedCdpScreenshotSource = payload
                if let decoded {
                    cachedCdpScreenshotImage = NSImage(cgImage: decoded.cgImage, size: decoded.size)
                } else {
                    cachedCdpScreenshotImage = nil
                }
            }
        }
        .onDisappear {
            highlightClearTask?.cancel()
            highlightClearTask = nil
            cdpScreenshotDecodeTask?.cancel()
            cdpScreenshotDecodeTask = nil
        }
        .onAppear {
            restoreBrowserStateIfNeeded()
        }
        .task(id: "\(browserSurfaceKey)::\(initialUrl ?? "")") {
            restoreBrowserStateIfNeeded()
            if loadedURL == nil, let initialUrl, !initialUrl.isEmpty {
                urlInput = initialUrl
                navigate()
            }
        }
        .task(id: "\(mode.rawValue)::\(hostId)") {
            if mode == .liveCdp {
                await refreshCdpSessions()
            }
        }
        .task(id: "\(mode.rawValue)::\(activeCdpSession?.sessionId ?? "")::\(cdpAutoRefreshEnabled)::\(isVisible)::\(isAppVisible)") {
            guard mode == .liveCdp,
                  cdpAutoRefreshEnabled,
                  isVisible,
                  isAppVisible,
                  let sessionId = activeCdpSession?.sessionId else {
                return
            }
            while !Task.isCancelled && isVisible && OrbitMacAppVisibilityState.shared.isVisible {
                do {
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                } catch {
                    break
                }
                guard !Task.isCancelled && isVisible && OrbitMacAppVisibilityState.shared.isVisible else { break }
                if !cdpBusy {
                    await executeCdpAction(sessionId: sessionId, action: ["kind": "screenshot", "full_page": false])
                }
            }
        }
    }

    private func reloadActiveBrowser() {
        if mode == .preview {
            navController.reload()
        } else if let session = activeCdpSession {
            Task { @MainActor in
                await executeCdpAction(sessionId: session.sessionId, action: ["kind": "reload"])
            }
        }
    }

    // MARK: - Responsive Browser Toolbar (Roomy URL Bar at 320–460pt)

    @ViewBuilder
    private func browserToolbar(palette: OrbitPalette, activeTunnels: [OrbitActivePreviewTunnelEntry]) -> some View {
        let effectiveExternalURL = mode == .liveCdp ? (activeCdpSession?.url ?? urlInput) : (loadedURL?.absoluteString ?? urlInput)
        let isNarrow = toolbarWidth < 460
        let hasExternalURL = !effectiveExternalURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        HStack(spacing: isNarrow ? 4 : 6) {
            // Preview | Live CDP Switcher (compact menu when narrow to keep URL bar roomy)
            if isNarrow {
                Menu {
                    Button {
                        mode = .preview
                    } label: {
                        Label(OrbitL10n.tr("Preview"), systemImage: "safari")
                    }
                    Button {
                        mode = .liveCdp
                    } label: {
                        Label(OrbitL10n.tr("Live CDP"), systemImage: "display")
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: mode == .preview ? "safari" : "display")
                            .font(.system(size: 10.5, weight: .semibold))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 7.5, weight: .bold))
                    }
                    .foregroundStyle(palette.fgPrimary)
                    .padding(.horizontal, 6)
                    .frame(height: 22)
                    .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(mode == .preview ? OrbitL10n.tr("Mode: Preview") : OrbitL10n.tr("Mode: Live CDP"))
            } else {
                Picker("", selection: $mode) {
                    Text(OrbitL10n.tr("Preview")).tag(OrbitBrowserMode.preview)
                    Text(OrbitL10n.tr("Live CDP")).tag(OrbitBrowserMode.liveCdp)
                }
                .pickerStyle(.segmented)
                .controlSize(.small)
                .frame(width: 136)
            }

            // Back / Forward / Reload
            HStack(spacing: 1) {
                Button {
                    if mode == .preview {
                        navController.goBack()
                    } else if let s = activeCdpSession {
                        Task { @MainActor in await executeCdpAction(sessionId: s.sessionId, action: ["kind": "back"]) }
                    }
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 10.5, weight: .semibold))
                        .frame(width: 20, height: 22)
                }
                .buttonStyle(.plain)
                .foregroundStyle(palette.fgMuted)
                .disabled(mode == .preview ? !navController.canGoBack : activeCdpSession == nil)

                if mode == .preview && !isNarrow {
                    Button {
                        navController.goForward()
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10.5, weight: .semibold))
                            .frame(width: 20, height: 22)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(palette.fgMuted)
                    .disabled(!navController.canGoForward)
                }

                Button(action: reloadActiveBrowser) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10.5, weight: .semibold))
                        .frame(width: 20, height: 22)
                }
                .buttonStyle(.plain)
                .foregroundStyle(palette.fgMuted)
                .disabled(mode == .preview ? loadedURL == nil : activeCdpSession == nil)
            }

            // Smart URL Bar (`⌘L`)
            TextField(":3000, localhost, or https://…", text: $urlInput)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11.5, design: .monospaced))
                .focused($isAddressBarFocused)
                .onSubmit { navigate() }
                .frame(minWidth: 120)

            // Active Preview Tunnels Popover Trigger
            if !activeTunnels.isEmpty {
                Button {
                    isTunnelsPopoverOpen.toggle()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "network.badge.shield.half.filled")
                            .font(.system(size: 10, weight: .semibold))
                        Text("\(activeTunnels.count)")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .monospacedDigit()
                    }
                    .foregroundStyle(palette.accentSky)
                    .padding(.horizontal, 6)
                    .frame(height: 22)
                    .background(palette.accentSky.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Active Remote Preview Tunnels"))
                .popover(isPresented: $isTunnelsPopoverOpen, arrowEdge: .bottom) {
                    activePreviewTunnelsPopover(tunnels: activeTunnels, palette: palette)
                }
            }

            if isNarrow {
                // Overflow `···` Menu for narrow width (`320–460pt`)
                Menu {
                    if mode == .preview {
                        Button {
                            navController.goForward()
                        } label: {
                            Label(OrbitL10n.tr("Forward"), systemImage: "chevron.right")
                        }
                        .disabled(!navController.canGoForward)

                        Menu(OrbitL10n.fmt("Viewport (%@)", viewportPreset.label)) {
                            ForEach(OrbitBrowserViewportPreset.allCases) { preset in
                                Button {
                                    viewportPreset = preset
                                } label: {
                                    Label(preset.label, systemImage: preset.symbolName)
                                }
                            }
                        }
                        Divider()
                    }

                    Button {
                        popoutBrowser(effectiveExternalURL: effectiveExternalURL)
                    } label: {
                        Label(OrbitL10n.tr("Pop Out to Floating Window"), systemImage: "macwindow.badge.plus")
                    }
                    .disabled(!hasExternalURL)

                    Button {
                        openExternalBrowser(urlString: effectiveExternalURL)
                    } label: {
                        Label(OrbitL10n.tr("Open in Default Browser"), systemImage: "arrow.up.right.square")
                    }
                    .disabled(!hasExternalURL)
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 22, height: 22)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(OrbitL10n.tr("More Browser Actions"))
            } else {
                // Viewport Presets (Preview mode)
                if mode == .preview {
                    Menu {
                        ForEach(OrbitBrowserViewportPreset.allCases) { preset in
                            Button {
                                viewportPreset = preset
                            } label: {
                                Label(preset.label, systemImage: preset.symbolName)
                            }
                        }
                    } label: {
                        Image(systemName: viewportPreset.symbolName)
                            .font(.system(size: 11))
                            .foregroundStyle(viewportPreset == .fluid ? palette.fgMuted : palette.accentSky)
                            .frame(width: 22, height: 22)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help(OrbitL10n.fmt("Viewport: %@", viewportPreset.label))
                }

                // True Reparented Popout Window (ZERO reload!)
                Button {
                    popoutBrowser(effectiveExternalURL: effectiveExternalURL)
                } label: {
                    Image(systemName: "macwindow.badge.plus")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .disabled(!hasExternalURL)
                .help(OrbitL10n.tr("Pop Out to Floating Browser Window"))

                // Open in External System Browser
                Button {
                    openExternalBrowser(urlString: effectiveExternalURL)
                } label: {
                    Image(systemName: "arrow.up.right.square")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .disabled(!hasExternalURL)
                .help(OrbitL10n.tr("Open in Default Browser"))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(palette.drawer)
    }

    @ViewBuilder
    private func activePreviewTunnelsPopover(
        tunnels: [OrbitActivePreviewTunnelEntry],
        palette: OrbitPalette
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "network.badge.shield.half.filled")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.accentSky)
                Text(OrbitL10n.fmt("Active Preview Tunnels (%d)", tunnels.count))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
            }

            OrbitMacHairline()

            VStack(alignment: .leading, spacing: 6) {
                ForEach(tunnels) { entry in
                    let hostName = store.fleet.hosts.first(where: { $0.hostId == entry.hostId })?.displayName ?? entry.hostId
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(hostName) :\(entry.port)")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)
                            Text(entry.localUrl)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)

                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(entry.localUrl, forType: .string)
                            store.showToast(OrbitL10n.tr("Copied tunnel URL"), style: .info)
                        } label: {
                            Image(systemName: "doc.on.doc")
                                .font(.system(size: 10.5))
                                .foregroundStyle(palette.fgMuted)
                                .frame(width: 20, height: 20)
                        }
                        .buttonStyle(.plain)
                        .help(OrbitL10n.tr("Copy URL"))

                        Button {
                            urlInput = entry.localUrl
                            mode = .preview
                            navigate()
                            isTunnelsPopoverOpen = false
                        } label: {
                            Image(systemName: "arrow.up.right.square")
                                .font(.system(size: 10.5))
                                .foregroundStyle(palette.accentSky)
                                .frame(width: 20, height: 20)
                        }
                        .buttonStyle(.plain)
                        .help(OrbitL10n.tr("Open in Browser"))

                        Button {
                            Task { @MainActor in
                                let closed = await store.closeRemotePreviewTunnel(hostId: entry.hostId, port: entry.port)
                                if closed {
                                    store.showToast(OrbitL10n.fmt("Closed tunnel :%u", entry.port), style: .info)
                                }
                            }
                        } label: {
                            Image(systemName: "xmark.circle")
                                .font(.system(size: 11))
                                .foregroundStyle(palette.danger)
                                .frame(width: 20, height: 20)
                        }
                        .buttonStyle(.plain)
                        .help(OrbitL10n.tr("Close Tunnel"))
                    }
                    .padding(7)
                    .background(palette.elevated, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
            }
        }
        .padding(10)
        .frame(width: 310)
        .background(palette.drawer)
    }

    private func popoutBrowser(effectiveExternalURL: String) {
        let title = navController.pageTitle.isEmpty ? (loadedURL?.host ?? "Browser") : navController.pageTitle
        if mode == .preview {
            OrbitBrowserPopoutWindowController.shared.openReparentedPopout(
                surfaceKey: browserSurfaceKey,
                urlString: effectiveExternalURL,
                title: title,
                hostId: hostId
            )
        } else {
            OrbitBrowserPopoutWindowController.shared.openPopout(
                urlString: effectiveExternalURL,
                title: title,
                hostId: hostId
            )
        }
    }

    private func openExternalBrowser(urlString: String) {
        if let url = Self.normalizeSmartURL(urlString),
           OrbitSandboxedWebPolicy.isAllowedNavigationURL(url, isInlineHtmlMode: false) {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Preview Canvas (Responsive Presets + Reparented Popout State + Quick Localhost Launcher)

    @ViewBuilder
    private func previewCanvas(palette: OrbitPalette, isDetached: Bool, reattachNonce: UInt64) -> some View {
        if isDetached {
            VStack(spacing: 12) {
                Image(systemName: "macwindow.on.rectangle")
                    .font(.system(size: 26))
                    .foregroundStyle(palette.accentSky)
                Text(OrbitL10n.tr("Browser is Popped Out"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Text(OrbitL10n.tr("Live session state is preserved in the floating window. Close it or click Dock Back to re-attach without reloading."))
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.fgMuted)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 300)
                HStack(spacing: 8) {
                    Button(OrbitL10n.tr("Bring to Front")) {
                        OrbitMacBrowserSurfaceRegistry.shared.bringPopoutToFront(surfaceKey: browserSurfaceKey)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button(OrbitL10n.tr("Dock Back")) {
                        OrbitMacBrowserSurfaceRegistry.shared.dockBack(surfaceKey: browserSurfaceKey)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(palette.canvas)
        } else if let loadedURL {
            GeometryReader { geo in
                let fixedWidth = viewportPreset.targetWidth
                let availableW = max(240, geo.size.width - 24)
                let availableH = max(200, geo.size.height - 34)
                let scale: CGFloat = fixedWidth.map { min(1.0, availableW / $0) } ?? 1.0
                let unscaledH = availableH / max(0.2, scale)

                VStack(spacing: fixedWidth == nil ? 0 : 6) {
                    if fixedWidth != nil {
                        HStack(spacing: 6) {
                            Text("\(viewportPreset.label) · \(Int((scale * 100).rounded()))%")
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundStyle(palette.fgMuted)
                            Spacer()
                            Button(OrbitL10n.tr("Fluid")) { viewportPreset = .fluid }
                                .buttonStyle(.plain)
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(palette.accentSky)
                        }
                        .padding(.horizontal, 12)
                        .padding(.top, 6)
                    }

                    OrbitPersistentBrowserWebView(
                        surfaceKey: browserSurfaceKey,
                        targetURL: loadedURL,
                        isDetached: isDetached,
                        reattachNonce: reattachNonce,
                        navController: navController
                    )
                    .id(browserSurfaceKey)
                    .frame(
                        width: fixedWidth ?? geo.size.width,
                        height: fixedWidth == nil ? geo.size.height : unscaledH
                    )
                    .scaleEffect(fixedWidth == nil ? 1.0 : scale, anchor: .top)
                    .frame(
                        width: fixedWidth.map { $0 * scale } ?? geo.size.width,
                        height: fixedWidth == nil ? geo.size.height : availableH,
                        alignment: .top
                    )
                    .clipShape(RoundedRectangle(cornerRadius: fixedWidth == nil ? 0 : 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: fixedWidth == nil ? 0 : 10, style: .continuous)
                            .strokeBorder(
                                fixedWidth == nil ? Color.clear : palette.borderDefault,
                                lineWidth: fixedWidth == nil ? 0 : 0.75
                            )
                    )
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .background(fixedWidth == nil ? palette.canvas : palette.code)
            }
        } else {
            let suggestedServices = store.activeWorkspaceScripts.compactMap { script -> (String, String)? in
                if let url = script.proxyUrl, !url.isEmpty { return (script.name, url) }
                if let port = script.port { return (script.name, "http://127.0.0.1:\(port)") }
                return nil
            }
            VStack(spacing: 12) {
                Image(systemName: "lock.shield")
                    .font(.system(size: 24))
                    .foregroundStyle(palette.fgMuted)
                Text(OrbitL10n.tr("Ephemeral Sandboxed Preview"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Text(OrbitL10n.tr("Allows HTTPS and loopback HTTP (localhost/127.0.0.1) only; file:// and javascript: are blocked."))
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgMuted)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)

                HStack(spacing: 6) {
                    ForEach([3000, 5173, 8080], id: \.self) { port in
                        Button(":\(port)") {
                            urlInput = "http://localhost:\(port)"
                            navigate()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                if !suggestedServices.isEmpty {
                    VStack(spacing: 4) {
                        ForEach(suggestedServices, id: \.1) { name, url in
                            Button {
                                urlInput = url
                                navigate()
                            } label: {
                                HStack(spacing: 6) {
                                    Circle().fill(palette.direct).frame(width: 6, height: 6)
                                    Text(name)
                                        .font(.system(size: 11.5, weight: .medium))
                                    Text(url)
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(palette.fgMuted)
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Live CDP Mode Body (Click + Scroll Forwarding, Keyboard Input Bar, Visibility-Gated Auto-Refresh)

    @ViewBuilder
    private func liveCdpBody(palette: OrbitPalette) -> some View {
        VStack(spacing: 0) {
            if let session = activeCdpSession {
                // Live CDP Control & Audit Bar
                HStack(spacing: 6) {
                    if cdpSessions.count > 1 {
                        Menu {
                            ForEach(cdpSessions) { item in
                                Button(item.title.isEmpty ? item.sessionId : "\(item.title) (\(item.sessionId.prefix(6)))") {
                                    activeCdpSessionId = item.sessionId
                                }
                            }
                        } label: {
                            Text(String(session.sessionId.prefix(10)))
                                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(palette.fgPrimary)
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                    } else {
                        Text(String(session.sessionId.prefix(10)))
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(palette.fgMuted)
                    }

                    Text("\(session.elementCount) refs")
                        .font(.system(size: 10, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(palette.fgMuted)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(palette.subtleFill, in: Capsule())

                    Spacer(minLength: 4)

                    // Pick Element Crosshair Toggle (attaches DOM selector chip to Composer!)
                    Button {
                        pickElementMode.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "scope")
                                .font(.system(size: 10.5, weight: .semibold))
                            Text(OrbitL10n.tr("Pick"))
                                .font(.system(size: 10.5, weight: .semibold))
                        }
                        .foregroundStyle(pickElementMode ? palette.onPrimary : palette.fgPrimary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(pickElementMode ? palette.accentSky : palette.subtleFill, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(cdpBusy)
                    .help(OrbitL10n.tr("Pick DOM element to attach to Composer"))

                    // Visibility-Gated Auto-Refresh Toggle
                    Button {
                        cdpAutoRefreshEnabled.toggle()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .font(.system(size: 9.5, weight: .semibold))
                            Text(OrbitL10n.tr("Auto"))
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(cdpAutoRefreshEnabled ? palette.direct : palette.fgMuted)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2.5)
                        .background(
                            cdpAutoRefreshEnabled ? palette.direct.opacity(0.14) : palette.subtleFill,
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Auto-refresh screenshot every 2s while visible"))

                    Button {
                        Task { @MainActor in
                            await executeCdpAction(sessionId: session.sessionId, action: ["kind": "screenshot", "full_page": false])
                        }
                    } label: {
                        Image(systemName: "camera")
                            .font(.system(size: 10.5))
                            .foregroundStyle(palette.fgMuted)
                    }
                    .buttonStyle(.plain)
                    .disabled(cdpBusy)
                    .help(OrbitL10n.tr("Refresh CDP Screenshot"))

                    Button {
                        consoleDrawerOpen.toggle()
                    } label: {
                        Text("\(session.consoleErrors.count) err")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(session.consoleErrors.isEmpty ? palette.fgMuted : palette.warning)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(palette.subtleFill, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        auditDrawerOpen.toggle()
                    } label: {
                        Text(OrbitL10n.tr("Audit"))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(auditDrawerOpen ? palette.accentSky : palette.fgMuted)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(palette.subtleFill, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        Task { @MainActor in await closeCdpSession(session.sessionId) }
                    } label: {
                        Image(systemName: "xmark.circle")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.danger)
                    }
                    .buttonStyle(.plain)
                    .disabled(cdpBusy)
                    .help(OrbitL10n.tr("Close CDP Session"))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(palette.elevated)
                OrbitMacHairline()

                if pickElementMode {
                    HStack(spacing: 6) {
                        Image(systemName: "scope")
                            .font(.system(size: 10.5))
                            .foregroundStyle(palette.accentSky)
                        Text(OrbitL10n.tr("Click any element on the live canvas to attach its DOM selector chip to the Composer."))
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgSecondary)
                        Spacer()
                        Button(OrbitL10n.tr("Cancel")) { pickElementMode = false }
                            .buttonStyle(.plain)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(palette.accentSky)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(palette.accentSky.opacity(0.09))
                    OrbitMacHairline()
                }

                if consoleDrawerOpen {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            if session.consoleErrors.isEmpty {
                                Text(OrbitL10n.tr("No console errors captured."))
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(palette.fgMuted)
                            } else {
                                ForEach(Array(session.consoleErrors.enumerated()), id: \.offset) { _, err in
                                    Text(err)
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(palette.warning)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                    }
                    .frame(maxHeight: 110)
                    .background(palette.code)
                    OrbitMacHairline()
                }

                // Interactive CDP Screenshot Canvas (Click + Scroll Wheel Forwarding)
                cdpScreenshotCanvas(session: session, palette: palette)

                OrbitMacHairline()

                // Compact Keyboard Input Bar (`type` & `press_key` actions)
                HStack(spacing: 6) {
                    Image(systemName: "keyboard")
                        .font(.system(size: 10.5))
                        .foregroundStyle(palette.fgMuted)

                    TextField(OrbitL10n.tr("Type into active element…"), text: $cdpTypeInput)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11, design: .monospaced))
                        .onSubmit { sendCdpTypedText(sessionId: session.sessionId) }

                    Button {
                        cdpTypeSubmitOnEnter.toggle()
                    } label: {
                        Text("↵")
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(cdpTypeSubmitOnEnter ? palette.accentSky : palette.fgMuted)
                            .frame(width: 22, height: 22)
                            .background(
                                cdpTypeSubmitOnEnter ? palette.accentSky.opacity(0.14) : palette.subtleFill,
                                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                            )
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Submit Enter after typing"))

                    Button(OrbitL10n.tr("Type")) {
                        sendCdpTypedText(sessionId: session.sessionId)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                    .disabled(cdpBusy || cdpTypeInput.isEmpty)

                    Menu {
                        Button("Enter") { sendCdpPressKey(sessionId: session.sessionId, key: "Enter") }
                        Button("Tab") { sendCdpPressKey(sessionId: session.sessionId, key: "Tab") }
                        Button("Escape") { sendCdpPressKey(sessionId: session.sessionId, key: "Escape") }
                        Button("Backspace") { sendCdpPressKey(sessionId: session.sessionId, key: "Backspace") }
                        Divider()
                        Button("Page Down") {
                            Task { @MainActor in
                                await executeCdpAction(sessionId: session.sessionId, action: ["kind": "scroll", "delta_x": 0.0, "delta_y": 480.0])
                            }
                        }
                        Button("Page Up") {
                            Task { @MainActor in
                                await executeCdpAction(sessionId: session.sessionId, action: ["kind": "scroll", "delta_x": 0.0, "delta_y": -480.0])
                            }
                        }
                    } label: {
                        Image(systemName: "command")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: 22, height: 22)
                            .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .disabled(cdpBusy)
                    .help(OrbitL10n.tr("Send Special Key or Scroll"))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(palette.drawer)

                if auditDrawerOpen {
                    OrbitMacHairline()
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(session.recentActions.reversed()) { audit in
                                HStack(spacing: 6) {
                                    Image(systemName: audit.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                                        .font(.system(size: 9.5))
                                        .foregroundStyle(audit.ok ? palette.direct : palette.danger)
                                    Text(audit.action)
                                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(palette.fgPrimary)
                                    Text(audit.target)
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(palette.fgMuted)
                                        .lineLimit(1)
                                    Spacer()
                                }
                            }
                        }
                        .padding(8)
                    }
                    .frame(maxHeight: 120)
                    .background(palette.drawer)
                }
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "display")
                        .font(.system(size: 26))
                        .foregroundStyle(palette.fgMuted)
                    Text(OrbitL10n.tr("Live CDP Browser Session"))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                    Text(OrbitL10n.tr("Launch an isolated Chromium CDP session with live click, scroll, keyboard forwarding, and DOM element picking."))
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.fgMuted)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 320)
                    Button {
                        Task { @MainActor in await startNewCdpSession() }
                    } label: {
                        Label(cdpBusy ? OrbitL10n.tr("Starting…") : OrbitL10n.tr("Start CDP Session"), systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(cdpBusy || hostId.isEmpty)

                    if let binary = cdpChromeBinary, !binary.isEmpty {
                        Text("Chrome: \(OrbitPathLogic.basename(binary))")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(palette.fgFaint)
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    @ViewBuilder
    private func cdpScreenshotCanvas(session: OrbitCdpSessionSummary, palette: OrbitPalette) -> some View {
        if let image = cachedCdpScreenshotImage {
            GeometryReader { geo in
                let imgSize = image.size.width > 0 && image.size.height > 0
                    ? image.size
                    : CGSize(width: CGFloat(max(1, session.viewportWidth)), height: CGFloat(max(1, session.viewportHeight)))
                let padW = max(1, geo.size.width - 16)
                let padH = max(1, geo.size.height - 16)
                let scale = min(padW / imgSize.width, padH / imgSize.height)
                let renderedW = imgSize.width * scale
                let renderedH = imgSize.height * scale

                ZStack(alignment: .topLeading) {
                    Image(nsImage: image)
                        .resizable()
                        .frame(width: renderedW, height: renderedH)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(pickElementMode ? palette.accentSky : palette.borderDefault, lineWidth: pickElementMode ? 1.5 : 0.75)
                        )
                        .overlay {
                            OrbitCdpInteractiveCanvasOverlay(
                                onNormalizedTap: { norm in
                                    let vpX = Double(norm.x) * Double(max(1, session.viewportWidth))
                                    let vpY = Double(norm.y) * Double(max(1, session.viewportHeight))
                                    handleCdpCanvasTap(session: session, x: vpX, y: vpY)
                                },
                                onScroll: { dx, dy in
                                    guard !cdpBusy else { return }
                                    Task { @MainActor in
                                        await executeCdpAction(
                                            sessionId: session.sessionId,
                                            action: ["kind": "scroll", "delta_x": dx, "delta_y": dy]
                                        )
                                    }
                                }
                            )
                        }

                    if let hl = pickedHighlight {
                        let rx = CGFloat(hl.box.x / max(1, hl.vw)) * renderedW
                        let ry = CGFloat(hl.box.y / max(1, hl.vh)) * renderedH
                        let rw = max(4, CGFloat(hl.box.width / max(1, hl.vw)) * renderedW)
                        let rh = max(4, CGFloat(hl.box.height / max(1, hl.vh)) * renderedH)
                        RoundedRectangle(cornerRadius: 3)
                            .fill(palette.accentSky.opacity(0.18))
                            .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(palette.accentSky, lineWidth: 1.5))
                            .frame(width: rw, height: rh)
                            .offset(x: rx, y: ry)
                            .allowsHitTesting(false)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(palette.code)
        } else {
            VStack(spacing: 8) {
                if cdpBusy {
                    ProgressView().controlSize(.small)
                }
                Text(OrbitL10n.tr("No screenshot captured yet"))
                    .font(.system(size: 12))
                    .foregroundStyle(palette.fgMuted)
                Button(OrbitL10n.tr("Capture Screenshot")) {
                    Task { @MainActor in
                        await executeCdpAction(sessionId: session.sessionId, action: ["kind": "screenshot", "full_page": false])
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(cdpBusy)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(palette.code)
        }
    }

    private func sendCdpTypedText(sessionId: String) {
        let text = cdpTypeInput
        guard !text.isEmpty, !cdpBusy else { return }
        cdpTypeInput = ""
        let shouldSubmit = cdpTypeSubmitOnEnter
        Task { @MainActor in
            await executeCdpAction(
                sessionId: sessionId,
                action: ["kind": "type", "text": text, "submit": shouldSubmit]
            )
        }
    }

    private func sendCdpPressKey(sessionId: String, key: String) {
        guard !cdpBusy else { return }
        Task { @MainActor in
            await executeCdpAction(
                sessionId: sessionId,
                action: ["kind": "press_key", "key": key]
            )
        }
    }

    // MARK: - Smart URL Normalization & CDP Execution

    private static func hasExplicitNonPortScheme(_ value: String) -> Bool {
        let authorityBoundary = value.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? value.endIndex
        guard let colonIdx = value[..<authorityBoundary].firstIndex(of: ":"),
              colonIdx > value.startIndex else {
            return false
        }
        let schemePart = value[..<colonIdx]
        guard let first = schemePart.first, first.isASCII, first.isLetter else {
            return false
        }
        guard schemePart.allSatisfy({ ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || ch == "+" || ch == "-" || ch == ".")
        }) else {
            return false
        }
        let afterColon = value[value.index(after: colonIdx)..<authorityBoundary]
        if !afterColon.isEmpty,
           afterColon.allSatisfy({ $0.isASCII && $0.isNumber }),
           let port = Int(afterColon),
           (1...65535).contains(port) {
            return false
        }
        return true
    }

    static func normalizeSmartURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix(":") {
            return URL(string: "http://localhost\(trimmed)")
        }
        if trimmed.contains("://") || hasExplicitNonPortScheme(trimmed) {
            return URL(string: trimmed)
        }
        if let probe = URL(string: "http://\(trimmed)"),
           let host = probe.host?.lowercased(), !host.isEmpty,
           (host == "localhost" || host == "127.0.0.1" || host == "::1" || host.hasSuffix(".local")) {
            return probe
        }
        return URL(string: "https://\(trimmed)")
    }

    private func navigate() {
        guard let parsed = Self.normalizeSmartURL(urlInput),
              OrbitSandboxedWebPolicy.isAllowedNavigationURL(parsed, isInlineHtmlMode: false) else {
            store.showToast(OrbitL10n.tr("Blocked URL — only HTTPS and loopback HTTP are allowed"), style: .warning)
            return
        }
        urlInput = parsed.absoluteString
        if mode == .preview {
            loadedURL = parsed
            persistBrowserState()
        } else if let session = activeCdpSession {
            persistBrowserState()
            Task { @MainActor in
                await executeCdpAction(sessionId: session.sessionId, action: ["kind": "navigate", "url": parsed.absoluteString])
            }
        } else {
            persistBrowserState()
            Task { @MainActor in await startNewCdpSession() }
        }
    }

    private func extractLoopbackPort(from raw: String) -> UInt16? {
        guard let url = Self.normalizeSmartURL(raw),
              url.scheme?.lowercased() == "http",
              let host = url.host?.lowercased(),
              (host == "127.0.0.1" || host == "localhost" || host == "::1"),
              let port = url.port,
              port > 0 && port <= 65535 else {
            return nil
        }
        return UInt16(port)
    }

    private func openTunnelForPort(_ port: UInt16) {
        guard !hostId.isEmpty else { return }
        isOpeningTunnel = true
        Task { @MainActor in
            defer { isOpeningTunnel = false }
            if let localUrl = await store.openRemotePreviewTunnel(hostId: hostId, port: port),
               let parsed = URL(string: localUrl),
               OrbitSandboxedWebPolicy.isAllowedNavigationURL(parsed, isInlineHtmlMode: false) {
                urlInput = parsed.absoluteString
                loadedURL = parsed
                persistBrowserState()
                store.showToast(OrbitL10n.fmt("Tunneled remote :%u -> %@", port, localUrl), style: .success)
            }
        }
    }

    private func refreshCdpSessions() async {
        guard let desktop = store.desktopBridge, !hostId.isEmpty else { return }
        let hid = hostId
        do {
            let json = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.listBrowserSessionsJson(hostId: hid)
            }
            guard let data = json.data(using: .utf8) else { return }
            let snap = try JSONDecoder().decode(OrbitCdpBrowserSnapshotResponse.self, from: data)
            cdpSessions = snap.sessions
            cdpChromeBinary = snap.chromeBinary
            if activeCdpSessionId == nil || !snap.sessions.contains(where: { $0.sessionId == activeCdpSessionId }) {
                activeCdpSessionId = snap.sessions.first?.sessionId
            }
        } catch {
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func startNewCdpSession() async {
        guard let desktop = store.desktopBridge, !hostId.isEmpty else { return }
        cdpBusy = true
        defer { cdpBusy = false }
        var payload: [String: Any] = [
            "host_id": hostId,
            "headless": true,
            "viewport_width": 1280,
            "viewport_height": 800,
            "workspace_root": store.activeCwd,
        ]
        if let aid = store.activeScope?.agentId { payload["agent_id"] = aid }
        if let url = Self.normalizeSmartURL(urlInput),
           OrbitSandboxedWebPolicy.isAllowedNavigationURL(url, isInlineHtmlMode: false) {
            payload["initial_url"] = url.absoluteString
        }
        guard let reqData = try? JSONSerialization.data(withJSONObject: payload),
              let reqJson = String(data: reqData, encoding: .utf8) else {
            return
        }
        do {
            let respJson = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.createBrowserSessionJson(reqJson: reqJson)
            }
            if let data = respJson.data(using: .utf8),
               let created = try? JSONDecoder().decode(OrbitCdpSessionSummary.self, from: data) {
                upsertCdpSession(created)
                activeCdpSessionId = created.sessionId
                await executeCdpAction(sessionId: created.sessionId, action: ["kind": "screenshot", "full_page": false])
            } else {
                await refreshCdpSessions()
            }
        } catch {
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func executeCdpAction(sessionId: String, action: [String: Any]) async {
        guard let desktop = store.desktopBridge, !hostId.isEmpty else { return }
        cdpBusy = true
        defer { cdpBusy = false }
        let payload: [String: Any] = [
            "host_id": hostId,
            "session_id": sessionId,
            "action": action,
        ]
        guard let reqData = try? JSONSerialization.data(withJSONObject: payload),
              let reqJson = String(data: reqData, encoding: .utf8) else {
            return
        }
        do {
            let respJson = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.executeBrowserActionJson(reqJson: reqJson)
            }
            guard let data = respJson.data(using: .utf8) else { return }
            let resp = try JSONDecoder().decode(OrbitCdpActionResponse.self, from: data)
            var updated = resp.session
            if updated.lastScreenshotBase64 == nil, let shot = resp.screenshotBase64 {
                updated = OrbitCdpSessionSummary(
                    sessionId: updated.sessionId,
                    agentId: updated.agentId,
                    url: updated.url,
                    title: updated.title,
                    viewportWidth: updated.viewportWidth,
                    viewportHeight: updated.viewportHeight,
                    headless: updated.headless,
                    elementCount: updated.elementCount,
                    consoleErrors: updated.consoleErrors,
                    recentActions: updated.recentActions,
                    lastScreenshotBase64: shot,
                    updatedAtMs: updated.updatedAtMs
                )
            }
            upsertCdpSession(updated)
            if !updated.url.isEmpty { urlInput = updated.url }

            if let picked = resp.pickedElement {
                attachPickedElementToComposer(picked, session: updated)
            }
        } catch {
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func closeCdpSession(_ sessionId: String) async {
        guard let desktop = store.desktopBridge, !hostId.isEmpty else { return }
        cdpBusy = true
        defer { cdpBusy = false }
        let hid = hostId
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.closeBrowserSessionJson(hostId: hid, sessionId: sessionId)
            }
            cdpSessions.removeAll { $0.sessionId == sessionId }
            if activeCdpSessionId == sessionId {
                activeCdpSessionId = cdpSessions.first?.sessionId
            }
            pickElementMode = false
        } catch {
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func handleCdpCanvasTap(session: OrbitCdpSessionSummary, x: Double, y: Double) {
        guard !cdpBusy else { return }
        if pickElementMode {
            pickElementMode = false
            Task { @MainActor in
                await executeCdpAction(
                    sessionId: session.sessionId,
                    action: ["kind": "pick_element", "x": x, "y": y, "interactive": false]
                )
            }
        } else {
            Task { @MainActor in
                await executeCdpAction(
                    sessionId: session.sessionId,
                    action: ["kind": "click", "x": x, "y": y]
                )
            }
        }
    }

    private func attachPickedElementToComposer(_ picked: OrbitCdpPickedElementInfo, session: OrbitCdpSessionSummary) {
        if let box = picked.computedBox {
            pickedHighlight = (box, Double(max(1, session.viewportWidth)), Double(max(1, session.viewportHeight)))
            highlightClearTask?.cancel()
            highlightClearTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_600_000_000)
                if !Task.isCancelled { pickedHighlight = nil }
            }
        }

        let summaryParts = [
            "<\(picked.tag)>",
            picked.textPreview.isEmpty ? nil : "\"\(picked.textPreview.prefix(80))\"",
            picked.outerHtmlExcerpt.isEmpty ? nil : String(picked.outerHtmlExcerpt.prefix(160)),
        ].compactMap { $0 }
        let summary = summaryParts.joined(separator: " ")
        store.addRichAttachment(
            OrbitMacRichAttachment(
                kind: .domElement(selector: picked.selector, summary: summary),
                displayName: "<\(picked.tag)> \(picked.selector)",
                referencePath: picked.pageUrl.isEmpty ? nil : picked.pageUrl,
                subtitle: picked.textPreview.isEmpty ? picked.pageUrl : picked.textPreview
            )
        )
        store.showToast(OrbitL10n.fmt("Attached DOM element %@", picked.selector), style: .success)
    }

    private func upsertCdpSession(_ session: OrbitCdpSessionSummary) {
        if let idx = cdpSessions.firstIndex(where: { $0.sessionId == session.sessionId }) {
            cdpSessions[idx] = session
        } else {
            cdpSessions.insert(session, at: 0)
        }
    }
}

// MARK: - 9. Workspace Plugins Popover & Declarative AST UI Renderer (`OrbitPluginAstNode`)

public enum OrbitPluginAstDirection: String, Decodable, Equatable, Sendable {
    case horizontal
    case vertical
}

public enum OrbitPluginAstTone: String, Decodable, Equatable, Sendable {
    case neutral
    case info
    case success
    case warning
    case danger
}

public enum OrbitPluginAstButtonVariant: String, Decodable, Equatable, Sendable {
    case secondary
    case primary
}

public enum OrbitPluginAnyJsonValue: Decodable, Equatable, Sendable {
    case object([String: OrbitPluginAnyJsonValue])
    case array([OrbitPluginAnyJsonValue])
    case string(String)
    case number(Double)
    case bool(Bool)
    case null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let n = try? container.decode(Double.self) {
            self = .number(n)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let arr = try? container.decode([OrbitPluginAnyJsonValue].self) {
            self = .array(arr)
        } else if let dict = try? container.decode([String: OrbitPluginAnyJsonValue].self) {
            self = .object(dict)
        } else {
            self = .null
        }
    }

    func toFoundationObject() -> Any {
        switch self {
        case .null: return NSNull()
        case let .bool(b): return b
        case let .number(n): return n
        case let .string(s): return s
        case let .array(arr): return arr.map { $0.toFoundationObject() }
        case let .object(dict): return dict.mapValues { $0.toFoundationObject() }
        }
    }
}

/// Safe declarative plugin UI AST matching Rust `orbit_protocol::plugins::OrbitPluginUiNode`.
public indirect enum OrbitPluginAstNode: Decodable, Equatable, Sendable {
    case stack(direction: OrbitPluginAstDirection, gap: Int, children: [OrbitPluginAstNode])
    case card(title: String, subtitle: String?, children: [OrbitPluginAstNode])
    case keyValue(label: String, value: String, tone: OrbitPluginAstTone)
    case badge(text: String, tone: OrbitPluginAstTone)
    case table(columns: [String], rows: [[String]])
    case markdown(content: String)
    case button(label: String, actionId: String, variant: OrbitPluginAstButtonVariant, payload: OrbitPluginAnyJsonValue)
    case formInput(fieldId: String, label: String, placeholder: String?, value: String?)

    private enum CodingKeys: String, CodingKey {
        case type, direction, gap, children, title, subtitle, label, value, tone
        case text, columns, rows, content
        case actionId = "action_id"
        case variant, payload
        case fieldId = "field_id"
        case placeholder
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.decode(String.self, forKey: .type)
        switch kind {
        case "stack":
            let dir = try c.decodeIfPresent(OrbitPluginAstDirection.self, forKey: .direction) ?? .vertical
            let gap = try c.decodeIfPresent(Int.self, forKey: .gap) ?? 8
            let children = try c.decodeIfPresent([OrbitPluginAstNode].self, forKey: .children) ?? []
            self = .stack(direction: dir, gap: gap, children: children)
        case "card":
            let title = try c.decode(String.self, forKey: .title)
            let subtitle = try c.decodeIfPresent(String.self, forKey: .subtitle)
            let children = try c.decodeIfPresent([OrbitPluginAstNode].self, forKey: .children) ?? []
            self = .card(title: title, subtitle: subtitle, children: children)
        case "key_value":
            let label = try c.decode(String.self, forKey: .label)
            let value = try c.decode(String.self, forKey: .value)
            let tone = try c.decodeIfPresent(OrbitPluginAstTone.self, forKey: .tone) ?? .neutral
            self = .keyValue(label: label, value: value, tone: tone)
        case "badge":
            let text = try c.decode(String.self, forKey: .text)
            let tone = try c.decodeIfPresent(OrbitPluginAstTone.self, forKey: .tone) ?? .neutral
            self = .badge(text: text, tone: tone)
        case "table":
            let columns = try c.decodeIfPresent([String].self, forKey: .columns) ?? []
            let rows = try c.decodeIfPresent([[String]].self, forKey: .rows) ?? []
            self = .table(columns: columns, rows: rows)
        case "markdown":
            let content = try c.decodeIfPresent(String.self, forKey: .content) ?? ""
            self = .markdown(content: content)
        case "button":
            let label = try c.decode(String.self, forKey: .label)
            let actionId = try c.decode(String.self, forKey: .actionId)
            let variant = try c.decodeIfPresent(OrbitPluginAstButtonVariant.self, forKey: .variant) ?? .secondary
            let payload = try c.decodeIfPresent(OrbitPluginAnyJsonValue.self, forKey: .payload) ?? .null
            self = .button(label: label, actionId: actionId, variant: variant, payload: payload)
        case "form_input":
            let fieldId = try c.decode(String.self, forKey: .fieldId)
            let label = try c.decode(String.self, forKey: .label)
            let placeholder = try c.decodeIfPresent(String.self, forKey: .placeholder)
            let value = try c.decodeIfPresent(String.self, forKey: .value)
            self = .formInput(fieldId: fieldId, label: label, placeholder: placeholder, value: value)
        default:
            self = .markdown(content: "Unsupported plugin UI node: \(kind)")
        }
    }

    func collectInitialFormValues(into out: inout [String: String], depth: Int = 0) {
        guard depth <= 8 else { return }
        switch self {
        case let .formInput(fieldId, _, _, value):
            out[fieldId] = value ?? ""
        case let .stack(_, _, children), let .card(_, _, children):
            for child in children {
                child.collectInitialFormValues(into: &out, depth: depth + 1)
            }
        default:
            break
        }
    }
}

public struct OrbitPluginAstSpec: Decodable, Equatable, Sendable {
    public let root: OrbitPluginAstNode
}

public struct OrbitMacWorkspacePluginsPopover: View {
    @Bindable var store: OrbitMacAppStore

    @Environment(\.colorScheme) private var colorScheme
    @State private var plugins: [FfiInstalledPlugin] = []
    @State private var selectedPluginId: String? = nil
    @State private var isLoadingList: Bool = false

    public init(store: OrbitMacAppStore) {
        self.store = store
    }

    private var palette: OrbitPalette {
        if let prefs = store.windowPreferences {
            return prefs.resolvedPalette(for: colorScheme)
        }
        return colorScheme == .dark ? .raycastObsidian : .light
    }

    private var hostId: String {
        store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId ?? ""
    }

    private var workspacePlugins: [FfiInstalledPlugin] {
        let source = plugins.isEmpty ? store.installedPlugins : plugins
        return source.filter { plugin in
            plugin.enabled && plugin.manifest.uiSlots.contains(where: {
                $0.slot == .sidePanelTab || $0.slot == .stageCard
            })
        }
    }

    public var body: some View {
        let pal = palette
        let activeList = workspacePlugins
        let selectedPlugin = activeList.first(where: { $0.manifest.id == selectedPluginId }) ?? activeList.first

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "puzzlepiece.extension")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(pal.accentSky)
                Text(OrbitL10n.tr("Workspace Plugins"))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(pal.fgPrimary)
                Spacer()
                Button {
                    Task { @MainActor in await loadPlugins() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10.5))
                        .foregroundStyle(pal.fgMuted)
                }
                .buttonStyle(.plain)
            }

            OrbitMacHairline()

            if isLoadingList && activeList.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(OrbitL10n.tr("Loading plugins…"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(pal.fgMuted)
                }
                .padding(.vertical, 12)
            } else if activeList.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(OrbitL10n.tr("No active workspace UI plugins"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(pal.fgSecondary)
                    Text(OrbitL10n.tr("Enable WASM plugins declaring side_panel_tab or stage_card UI slots in Settings → Plugins."))
                        .font(.system(size: 11))
                        .foregroundStyle(pal.fgMuted)
                }
                .padding(.vertical, 8)
            } else {
                if activeList.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 5) {
                            ForEach(activeList, id: \.manifest.id) { item in
                                let isSelected = item.manifest.id == selectedPlugin?.manifest.id
                                Button {
                                    selectedPluginId = item.manifest.id
                                } label: {
                                    Text(item.manifest.name)
                                        .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                                        .foregroundStyle(isSelected ? pal.fgPrimary : pal.fgSecondary)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(isSelected ? pal.activeRowFill : pal.elevated, in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }

                if let plugin = selectedPlugin,
                   let slotDecl = plugin.manifest.uiSlots.first(where: { $0.slot == .sidePanelTab || $0.slot == .stageCard }) {
                    ScrollView {
                        OrbitPluginSlotRendererCard(
                            store: store,
                            hostId: hostId,
                            plugin: plugin,
                            slotDecl: slotDecl,
                            palette: pal
                        )
                    }
                    .frame(maxHeight: 420)
                }
            }
        }
        .padding(12)
        .frame(width: 360)
        .background(pal.drawer)
        .task(id: hostId) {
            await loadPlugins()
        }
    }

    private func loadPlugins() async {
        guard let core = store.session?.core, !hostId.isEmpty else { return }
        isLoadingList = true
        defer { isLoadingList = false }
        let hid = hostId
        do {
            let loaded = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.listPlugins(hostId: hid)
            }
            plugins = loaded
            if selectedPluginId == nil {
                selectedPluginId = workspacePlugins.first?.manifest.id
            }
        } catch {
            store.showToast(error.localizedDescription, style: .error)
        }
    }
}

private struct OrbitPluginSlotRendererCard: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String
    let plugin: FfiInstalledPlugin
    let slotDecl: FfiOrbitPluginUiSlotDecl
    let palette: OrbitPalette

    @State private var spec: OrbitPluginAstSpec? = nil
    @State private var formValues: [String: String] = [:]
    @State private var isLoading: Bool = false
    @State private var busyActionId: String? = nil
    @State private var errorMessage: String? = nil
    @State private var lastOpOutput: String? = nil

    private var slotJsonString: String {
        switch slotDecl.slot {
        case .sidePanelTab: return "\"side_panel_tab\""
        case .stageCard: return "\"stage_card\""
        case .settingsPanel: return "\"settings_panel\""
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(slotDecl.title.isEmpty ? plugin.manifest.name : slotDecl.title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                    Text("\(plugin.manifest.id) · v\(plugin.manifest.version)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(palette.fgFaint)
                }
                Spacer()
                Button {
                    Task { @MainActor in await renderPluginUI(actionId: nil, payloadJson: nil) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10))
                        .foregroundStyle(palette.fgMuted)
                }
                .buttonStyle(.plain)
                .disabled(isLoading || busyActionId != nil)
            }

            if let errorMessage {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.danger)
                    Text(errorMessage)
                        .font(.system(size: 11))
                        .foregroundStyle(palette.danger)
                    Spacer()
                    Button(OrbitL10n.tr("Retry")) {
                        Task { @MainActor in await renderPluginUI(actionId: nil, payloadJson: nil) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                .padding(8)
                .background(palette.danger.opacity(0.09), in: RoundedRectangle(cornerRadius: 7))
            }

            if isLoading && spec == nil {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(OrbitL10n.tr("Rendering plugin UI…"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.fgMuted)
                }
                .padding(.vertical, 12)
            } else if let spec {
                OrbitPluginAstNodeView(
                    node: spec.root,
                    depth: 1,
                    palette: palette,
                    formValues: $formValues,
                    busyActionId: busyActionId,
                    onAction: { actionId, payload in
                        Task { @MainActor in
                            await dispatchPluginAction(actionId: actionId, payload: payload)
                        }
                    }
                )
            }

            if let output = lastOpOutput, !output.isEmpty {
                ScrollView {
                    Text(output)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(palette.fgSecondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .frame(maxHeight: 120)
                .background(palette.code, in: RoundedRectangle(cornerRadius: 7))
            }
        }
        .padding(10)
        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
        .task(id: "\(hostId)::\(plugin.manifest.id)::\(slotJsonString)::\(store.activeCwd)") {
            await renderPluginUI(actionId: nil, payloadJson: nil)
        }
    }

    private func renderPluginUI(actionId: String?, payloadJson: String?) async {
        guard let desktop = store.desktopBridge, !hostId.isEmpty else { return }
        if actionId != nil {
            busyActionId = actionId
        } else {
            isLoading = true
        }
        errorMessage = nil
        defer {
            isLoading = false
            busyActionId = nil
        }

        let hid = hostId
        let pid = plugin.manifest.id
        let slot = slotJsonString
        let cwd = store.activeCwd
        do {
            let json = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.renderPluginUiJson(
                    hostId: hid,
                    pluginId: pid,
                    slotJson: slot,
                    cwd: cwd.isEmpty ? nil : cwd,
                    actionId: actionId,
                    payloadJson: payloadJson
                )
            }
            guard let data = json.data(using: .utf8) else {
                errorMessage = OrbitL10n.tr("Plugin returned empty UI payload")
                return
            }
            let decoded = try JSONDecoder().decode(OrbitPluginAstSpec.self, from: data)
            spec = decoded
            var initial: [String: String] = [:]
            decoded.root.collectInitialFormValues(into: &initial)
            for (k, v) in initial where formValues[k] == nil {
                formValues[k] = v
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func dispatchPluginAction(actionId: String, payload: OrbitPluginAnyJsonValue) async {
        let mergedObj: [String: Any]
        if case let .object(dict) = payload {
            var base = dict.mapValues { $0.toFoundationObject() }
            base["fields"] = formValues
            mergedObj = base
        } else {
            mergedObj = ["payload": payload.toFoundationObject(), "fields": formValues]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: mergedObj),
              let mergedJson = String(data: data, encoding: .utf8) else {
            return
        }

        let isMcpOp = plugin.manifest.mcpOps.contains(where: { $0.name == actionId })
        if isMcpOp, let desktop = store.desktopBridge {
            busyActionId = actionId
            errorMessage = nil
            defer { busyActionId = nil }
            let hid = hostId
            let pid = plugin.manifest.id
            let cwd = store.activeCwd
            do {
                let output = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try desktop.invokePluginOpJson(
                        hostId: hid,
                        pluginId: pid,
                        op: actionId,
                        argsJson: mergedJson,
                        cwd: cwd.isEmpty ? nil : cwd
                    )
                }
                lastOpOutput = output
            } catch {
                errorMessage = error.localizedDescription
            }
            return
        }

        await renderPluginUI(actionId: actionId, payloadJson: mergedJson)
    }
}

private struct OrbitPluginAstNodeView: View {
    let node: OrbitPluginAstNode
    let depth: Int
    let palette: OrbitPalette
    @Binding var formValues: [String: String]
    let busyActionId: String?
    let onAction: (String, OrbitPluginAnyJsonValue) -> Void

    var body: some View {
        if depth > 8 {
            EmptyView()
        } else {
            renderBody()
        }
    }

    @ViewBuilder
    private func renderBody() -> some View {
        switch node {
        case let .stack(direction, gap, children):
            let spacing = CGFloat(min(32, max(0, gap)))
            if direction == .horizontal {
                HStack(alignment: .center, spacing: spacing) {
                    ForEach(Array(children.enumerated()), id: \.offset) { _, child in
                        OrbitPluginAstNodeView(
                            node: child,
                            depth: depth + 1,
                            palette: palette,
                            formValues: $formValues,
                            busyActionId: busyActionId,
                            onAction: onAction
                        )
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: spacing) {
                    ForEach(Array(children.enumerated()), id: \.offset) { _, child in
                        OrbitPluginAstNodeView(
                            node: child,
                            depth: depth + 1,
                            palette: palette,
                            formValues: $formValues,
                            busyActionId: busyActionId,
                            onAction: onAction
                        )
                    }
                }
            }

        case let .card(title, subtitle, children):
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgSecondary)
                    }
                }
                if !children.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(children.enumerated()), id: \.offset) { _, child in
                            OrbitPluginAstNodeView(
                                node: child,
                                depth: depth + 1,
                                palette: palette,
                                formValues: $formValues,
                                busyActionId: busyActionId,
                                onAction: onAction
                            )
                        }
                    }
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(palette.drawer, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(palette.hairline, lineWidth: 0.5)
            )

        case let .keyValue(label, value, tone):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(label)
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.fgSecondary)
                Spacer(minLength: 6)
                Text(value)
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(toneColor(tone))
                    .textSelection(.enabled)
            }
            .padding(.vertical, 2)

        case let .badge(text, tone):
            let color = toneColor(tone)
            Text(text)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(color)
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(color.opacity(0.12), in: Capsule())

        case let .table(columns, rows):
            ScrollView(.horizontal, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 0) {
                        ForEach(Array(columns.enumerated()), id: \.offset) { _, col in
                            Text(col)
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .frame(minWidth: 84, alignment: .leading)
                        }
                    }
                    .background(palette.subtleFill)
                    OrbitMacHairline()
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        HStack(spacing: 0) {
                            ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                                Text(cell)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(palette.fgPrimary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .frame(minWidth: 84, alignment: .leading)
                            }
                        }
                        OrbitMacHairline()
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }

        case let .markdown(content):
            OrbitSafePluginMarkdownView(content: content, palette: palette)

        case let .button(label, actionId, variant, payload):
            let isBusy = busyActionId == actionId
            if variant == .primary {
                Button {
                    onAction(actionId, payload)
                } label: {
                    HStack(spacing: 5) {
                        if isBusy { ProgressView().controlSize(.mini).scaleEffect(0.65) }
                        Text(label)
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(busyActionId != nil)
            } else {
                Button {
                    onAction(actionId, payload)
                } label: {
                    HStack(spacing: 5) {
                        if isBusy { ProgressView().controlSize(.mini).scaleEffect(0.65) }
                        Text(label)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(busyActionId != nil)
            }

        case let .formInput(fieldId, label, placeholder, _):
            VStack(alignment: .leading, spacing: 3) {
                Text(label)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.fgSecondary)
                TextField(
                    placeholder ?? "",
                    text: Binding(
                        get: { formValues[fieldId] ?? "" },
                        set: { formValues[fieldId] = $0 }
                    )
                )
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11.5))
            }
        }
    }

    private func toneColor(_ tone: OrbitPluginAstTone) -> Color {
        switch tone {
        case .neutral: return palette.fgPrimary
        case .info: return palette.accentSky
        case .success: return palette.direct
        case .warning: return palette.warning
        case .danger: return palette.danger
        }
    }
}

private struct OrbitSafePluginMarkdownView: View {
    let content: String
    let palette: OrbitPalette

    var body: some View {
        let lines = content
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, rawLine in
                let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty {
                    Spacer().frame(height: 2)
                } else if trimmed.hasPrefix("### ") || trimmed.hasPrefix("## ") || trimmed.hasPrefix("# ") {
                    let headingText = trimmed.drop(while: { $0 == "#" || $0 == " " })
                    renderInlineLine(String(headingText), isHeading: true)
                } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                    HStack(alignment: .top, spacing: 6) {
                        Text("•").foregroundStyle(palette.fgFaint)
                        renderInlineLine(String(trimmed.dropFirst(2)), isHeading: false)
                    }
                } else {
                    renderInlineLine(rawLine, isHeading: false)
                }
            }
        }
    }

    @ViewBuilder
    private func renderInlineLine(_ line: String, isHeading: Bool) -> some View {
        let tokens = OrbitPluginUiSafety.tokenizeSafeMarkdownLine(line)
        let firstLink: (String, String)? = tokens.compactMap {
            if case let .link(label, href) = $0 { return (label, href) }
            return nil
        }.first

        HStack(spacing: 4) {
            tokens.reduce(Text("")) { acc, tok in
                switch tok {
                case let .text(s):
                    return acc + Text(s)
                case let .code(s):
                    return acc + Text(s).font(.system(size: 11, design: .monospaced))
                case let .strong(s):
                    return acc + Text(s).bold()
                case let .link(label, _):
                    return acc + Text(label).underline().foregroundColor(palette.accentSky)
                }
            }
            .font(.system(size: isHeading ? 12.5 : 11.5, weight: isHeading ? .semibold : .regular))
            .foregroundStyle(isHeading ? palette.fgPrimary : palette.fgSecondary)
            .textSelection(.enabled)

            if let link = firstLink,
               OrbitPluginUiSafety.isSafePluginUrl(link.1),
               let url = URL(string: link.1) {
                Button {
                    NSWorkspace.shared.open(url)
                } label: {
                    Image(systemName: "arrow.up.right.square")
                        .font(.system(size: 9.5))
                        .foregroundStyle(palette.accentSky)
                }
                .buttonStyle(.plain)
                .help(link.1)
            }
        }
    }
}
