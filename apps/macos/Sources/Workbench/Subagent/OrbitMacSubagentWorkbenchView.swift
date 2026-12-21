import AppKit
import Foundation
import SwiftUI

// MARK: - Subagent Workbench View (Cross-Host Lineage, Live Provider-Native Turns, Scoped Composer)

struct OrbitMacSubagentWorkbenchView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let targetAgentId: String?
    var providerSubagentId: String? = nil
    var parentAgentId: String? = nil
    var tab: OrbitSidePanelTab? = nil
    var paneSlot: Int = 0

    @State private var subagentStageController = OrbitMacStageConversationController()
    @State private var pinOwnerId: String = "subagent-\(UUID().uuidString)"
    @State private var currentlyPinnedScope: OrbitSessionScopeKey? = nil
    @State private var activeOverrideTarget: String? = nil
    @State private var activeOverrideProviderSubagentId: String? = nil
    @State private var activeOverrideParentAgentId: String? = nil
    @State private var activeOverrideParentHostId: String? = nil
    @State private var isLineagePopoverOpen: Bool = false
    @State private var providerRouter: OrbitMacStageActionRouter

    @Environment(\.colorScheme) private var colorScheme

    init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        targetAgentId: String? = nil,
        providerSubagentId: String? = nil,
        parentAgentId: String? = nil,
        tab: OrbitSidePanelTab? = nil,
        paneSlot: Int = 0
    ) {
        self.store = store
        self.preferences = preferences
        self.targetAgentId = targetAgentId ?? tab?.targetId
        self.providerSubagentId = providerSubagentId ?? tab?.providerSubagentId
        self.parentAgentId = parentAgentId ?? tab?.parentAgentId
        self.tab = tab
        self.paneSlot = paneSlot
        let initialHost = tab?.hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let initialCwd = tab?.cwd?.trimmingCharacters(in: .whitespacesAndNewlines)
        self._providerRouter = State(
            initialValue: Self.makeProviderRouter(
                store: store,
                hostId: initialHost,
                cwd: initialCwd
            )
        )
    }

    @MainActor
    private static func makeProviderRouter(
        store: OrbitMacAppStore,
        hostId: String?,
        cwd: String?
    ) -> OrbitMacStageActionRouter {
        let cleanHost = (hostId?.isEmpty == false) ? hostId : nil
        let cleanCwd = (cwd?.isEmpty == false) ? cwd : nil
        return OrbitMacStageActionRouter(
            onOpenFile: { [weak store] path in
                store?.openInspectorTab(
                    .fileViewer,
                    title: OrbitPathLogic.basename(path),
                    targetId: path,
                    explicitHostId: cleanHost,
                    explicitCwd: cleanCwd
                )
            },
            onOpenDiff: { [weak store] path in
                store?.openInspectorTab(
                    .review,
                    title: OrbitL10n.tr("sidePanel.actionReview", defaultValue: "Review"),
                    targetId: path,
                    explicitHostId: cleanHost,
                    explicitCwd: cleanCwd
                )
            },
            onOpenLink: { raw in
                if let url = URL(string: raw), OrbitSandboxedWebPolicy.isAllowedNavigationURL(url, isInlineHtmlMode: false) {
                    NSWorkspace.shared.open(url)
                }
            },
            store: store,
            onOpenFileAtLine: { [weak store] path, line, endLine, col in
                store?.openFileAtLocation(
                    path: path,
                    line: line,
                    endLine: endLine,
                    column: col,
                    hostId: cleanHost,
                    cwd: cleanCwd
                )
            }
        )
    }

    private func resolveTargetScope(rawTarget: String?) -> (hostId: String, agentId: String) {
        let tabHost = tab?.hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackHost = (tabHost?.isEmpty == false ? tabHost : nil)
            ?? store.activeInspectorScope?.hostId
            ?? store.activeScope?.hostId
            ?? store.fleet.selectedHostId
            ?? store.fleet.hosts.first?.hostId
            ?? ""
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

    private func findAgentAcrossFleet(agentId: String, preferredHostId: String) -> (hostId: String, card: FfiAgentCard)? {
        guard !agentId.isEmpty else { return nil }
        if !preferredHostId.isEmpty, let detail = store.fleet.hostDetailsById[preferredHostId] {
            if let card = detail.agents.first(where: { $0.agentId == agentId })
                ?? detail.archivedAgents.first(where: { $0.agentId == agentId }) {
                return (preferredHostId, card)
            }
        }
        for (hid, detail) in store.fleet.hostDetailsById where hid != preferredHostId {
            if let card = detail.agents.first(where: { $0.agentId == agentId })
                ?? detail.archivedAgents.first(where: { $0.agentId == agentId }) {
                return (hid, card)
            }
        }
        return nil
    }

    private func resolveEffectiveSelection() -> (
        hostId: String,
        parentHostId: String,
        managedAgentId: String?,
        providerSubagentId: String?,
        parentAgentId: String?,
        managedCard: FfiAgentCard?,
        providerDescriptor: FfiProviderSubagentDescriptor?
    ) {
        let rawTarget = activeOverrideTarget ?? targetAgentId
        let parsed = resolveTargetScope(rawTarget: rawTarget)
        let hostId = parsed.hostId
        let explicitProvId = activeOverrideProviderSubagentId ?? providerSubagentId
        let explicitParentId = activeOverrideParentAgentId ?? parentAgentId
        let tabParentHost = (activeOverrideParentHostId ?? tab?.parentHostId)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let preferredParentHost = (tabParentHost?.isEmpty == false ? tabParentHost : nil) ?? hostId

        // 1. Explicit provider-native subagent descriptor
        if let provId = explicitProvId, !provId.isEmpty {
            let sameHostActiveAgent = (preferredParentHost == store.activeScope?.hostId) ? store.activeScope?.agentId : nil
            let resolvedParent = explicitParentId ?? sameHostActiveAgent ?? parsed.agentId
            let parentHostDetail = store.fleet.hostDetailsById[preferredParentHost] ?? store.fleet.hostDetailsById[hostId]
            let descriptor = parentHostDetail?.providerSubagents[resolvedParent]?.first(where: { $0.subagentId == provId })
                ?? parentHostDetail?.providerSubagents.values.flatMap({ $0 }).first(where: { $0.subagentId == provId })
            return (
                preferredParentHost,
                preferredParentHost,
                nil,
                provId,
                descriptor?.parentAgentId ?? resolvedParent,
                nil,
                descriptor
            )
        }

        // 2. Managed Orbit agent card (supports cross-host lookup)
        let candidateId = parsed.agentId
        if !candidateId.isEmpty, let located = findAgentAcrossFleet(agentId: candidateId, preferredHostId: hostId) {
            let card = located.card
            let resolvedParent = card.parentAgentId ?? explicitParentId
            let resolvedParentHost: String = {
                if let pid = resolvedParent, let pLoc = findAgentAcrossFleet(agentId: pid, preferredHostId: preferredParentHost) {
                    return pLoc.hostId
                }
                return preferredParentHost
            }()
            return (located.hostId, resolvedParentHost, card.agentId, nil, resolvedParent, card, nil)
        }

        // 3. Fallback: check if `candidateId` matches a provider-native subagent descriptor
        if !candidateId.isEmpty {
            for probeHost in [preferredParentHost, hostId] where !probeHost.isEmpty {
                if let detail = store.fleet.hostDetailsById[probeHost] {
                    for (pId, list) in detail.providerSubagents {
                        if let desc = list.first(where: { $0.subagentId == candidateId }) {
                            return (probeHost, probeHost, nil, desc.subagentId, pId, nil, desc)
                        }
                    }
                }
            }
        }

        // 4. Managed scope fallback (may still be hydrating)
        return (hostId, preferredParentHost, candidateId.isEmpty ? nil : candidateId, nil, explicitParentId, nil, nil)
    }

    private func siblingCrew(hostId: String, parentHostId: String, parentId: String?) -> [OrbitSubagentCrewEntry] {
        guard let parentId, !parentId.isEmpty else { return [] }
        let effectiveParentHost = parentHostId.isEmpty ? hostId : parentHostId
        let parentInsights = store.stagePool.existingStore(
            for: OrbitSessionScopeKey(hostId: effectiveParentHost, agentId: parentId)
        )?.insights?.subagents ?? []

        var slugById: [String: String] = [:]
        for entry in parentInsights {
            guard let slug = entry.avatarSlug, !slug.isEmpty else { continue }
            if let cid = entry.childAgentId, !cid.isEmpty { slugById[cid] = slug }
            if let pid = entry.providerSubagentId, !pid.isEmpty { slugById[pid] = slug }
            slugById[entry.id] = slug
        }

        var items: [OrbitSubagentCrewEntry] = []

        // Collect managed children across ALL online hosts so cross-host workers appear in `< 1/N >` crew!
        var managedChildren: [(hostId: String, card: FfiAgentCard)] = []
        for (hid, detail) in store.fleet.hostDetailsById {
            for card in detail.agents where card.archivedAtRfc3339 == nil && card.parentAgentId == parentId {
                managedChildren.append((hid, card))
            }
        }
        managedChildren.sort { ($0.card.createdAtRfc3339 ?? "") < ($1.card.createdAtRfc3339 ?? "") }

        for entry in managedChildren {
            let card = entry.card
            let title = !card.title.isEmpty ? card.title : (card.handle.map { "@\($0)" } ?? card.agentId)
            let statusLower = card.statusLabel.lowercased()
            items.append(
                OrbitSubagentCrewEntry(
                    id: "managed::\(entry.hostId)::\(card.agentId)",
                    hostId: entry.hostId,
                    managedAgentId: card.agentId,
                    providerSubagentId: nil,
                    parentAgentId: parentId,
                    parentHostId: effectiveParentHost,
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

        if let parentDetail = store.fleet.hostDetailsById[effectiveParentHost],
           let providerList = parentDetail.providerSubagents[parentId] {
            let parentProvider = parentDetail.agents.first(where: { $0.agentId == parentId })?.provider
            for desc in providerList.sorted(by: { $0.createdAtRfc3339 < $1.createdAtRfc3339 }) {
                items.append(
                    OrbitSubagentCrewEntry(
                        id: "provider::\(effectiveParentHost)::\(desc.subagentId)",
                        hostId: effectiveParentHost,
                        managedAgentId: nil,
                        providerSubagentId: desc.subagentId,
                        parentAgentId: desc.parentAgentId,
                        parentHostId: effectiveParentHost,
                        title: desc.title.isEmpty ? desc.subagentId : desc.title,
                        subtitle: desc.subtitle,
                        provider: parentProvider,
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

    private func ancestorLineage(startingParentHostId: String, startingParentId: String?) -> [(hostId: String, card: FfiAgentCard)] {
        var chain: [(hostId: String, card: FfiAgentCard)] = []
        var visited = Set<String>()
        var cursorId = startingParentId
        var cursorHost = startingParentHostId
        while let current = cursorId, !current.isEmpty, visited.insert(current).inserted, chain.count < 8 {
            if let located = findAgentAcrossFleet(agentId: current, preferredHostId: cursorHost) {
                chain.append(located)
                cursorId = located.card.parentAgentId
                cursorHost = located.hostId
            } else {
                break
            }
        }
        return chain.reversed()
    }

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let scopeCtx = OrbitInspectorTabScopeContext.resolve(tab: tab, paneSlot: paneSlot, store: store)
        let selection = resolveEffectiveSelection()
        let hostId = selection.hostId
        let parentHostId = selection.parentHostId

        let managedScope: OrbitSessionScopeKey? = {
            guard let agentId = selection.managedAgentId, !hostId.isEmpty, !agentId.isEmpty else { return nil }
            return OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
        }()
        let parentScope: OrbitSessionScopeKey? = {
            guard let pId = selection.parentAgentId, !parentHostId.isEmpty, !pId.isEmpty else { return nil }
            return OrbitSessionScopeKey(hostId: parentHostId, agentId: pId)
        }()
        let desiredPinnedScope: OrbitSessionScopeKey? = managedScope ?? (selection.providerSubagentId != nil ? parentScope : nil)

        let crew = siblingCrew(hostId: hostId, parentHostId: parentHostId, parentId: selection.parentAgentId)
        let currentCrewIndex: Int? = {
            if let provId = selection.providerSubagentId {
                return crew.firstIndex(where: { $0.providerSubagentId == provId })
            }
            if let aid = selection.managedAgentId {
                return crew.firstIndex(where: { $0.managedAgentId == aid && $0.hostId == hostId })
                    ?? crew.firstIndex(where: { $0.managedAgentId == aid })
            }
            return nil
        }()
        let lineage = ancestorLineage(startingParentHostId: parentHostId, startingParentId: selection.parentAgentId)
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
        let isCanceled: Bool = {
            if let desc = selection.providerDescriptor { return desc.status == .canceled }
            let lower = (selection.managedCard?.statusLabel ?? "").lowercased()
            return lower.contains("cancel") || lower.contains("stop")
        }()
        let hostCard = store.fleet.hosts.first(where: { $0.hostId == hostId })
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
            // Single 36pt Quiet Header
            OrbitInspectorPaneHeader(palette: palette) {
                if let directParent = lineage.last {
                    OrbitInspectorIconButton(
                        systemName: "chevron.left",
                        help: OrbitL10n.fmt("Back to %@", directParent.card.title.isEmpty ? directParent.card.agentId : directParent.card.title),
                        palette: palette
                    ) {
                        if directParent.card.parentAgentId != nil {
                            activeOverrideTarget = "\(directParent.hostId)::\(directParent.card.agentId)"
                            activeOverrideProviderSubagentId = nil
                            activeOverrideParentAgentId = directParent.card.parentAgentId
                            activeOverrideParentHostId = directParent.hostId
                        } else {
                            store.selectSession(hostId: directParent.hostId, agentId: directParent.card.agentId)
                        }
                    }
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
                            OrbitProviderIcon(provider: provider, size: 12)
                        }

                        Text(displayTitle)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)

                        if selection.providerSubagentId != nil {
                            Text(OrbitL10n.tr("Native"))
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundStyle(palette.fgMuted)
                        }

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
                .popover(isPresented: $isLineagePopoverOpen, arrowEdge: .bottom) {
                    lineageAndCrewPopover(
                        palette: palette,
                        lineage: lineage,
                        crew: crew,
                        activeHostId: hostId,
                        activeManagedId: selection.managedAgentId,
                        activeProviderId: selection.providerSubagentId,
                        branch: selection.managedCard?.worktreeBranch,
                        hostCard: hostCard
                    )
                }
            } trailing: {
                if crew.count > 1, let idx = currentCrewIndex {
                    HStack(spacing: 1) {
                        Button {
                            let prevIdx = (idx - 1 + crew.count) % crew.count
                            switchToCrewMember(crew[prevIdx])
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                                .frame(width: 20, height: 22)
                        }
                        .buttonStyle(.plain)

                        Text("\(idx + 1)/\(crew.count)")
                            .font(.system(size: 11, design: .monospaced).monospacedDigit())
                            .foregroundStyle(palette.fgSecondary)

                        Button {
                            let nextIdx = (idx + 1) % crew.count
                            switchToCrewMember(crew[nextIdx])
                        } label: {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                                .frame(width: 20, height: 22)
                        }
                        .buttonStyle(.plain)
                    }
                    .help(OrbitL10n.tr("Switch Between Sibling Subagents"))
                }

                if let scope = managedScope, isRunning {
                    OrbitInspectorIconButton(
                        systemName: "stop.fill",
                        help: OrbitL10n.tr("Interrupt Subagent"),
                        tint: palette.danger,
                        palette: palette
                    ) {
                        interruptAgent(scope: scope)
                    }
                }

                if let scope = managedScope {
                    OrbitInspectorIconButton(
                        systemName: "arrow.up.left.square",
                        help: OrbitL10n.tr("Focus in Main Stage"),
                        palette: palette
                    ) {
                        store.selectSession(hostId: scope.hostId, agentId: scope.agentId)
                    }
                }
            }

            // Main Subagent Body
            if let scope = managedScope {
                let managedStage = store.stagePool.existingStore(for: scope)
                if managedStage == nil || (managedStage?.hasLoadedStage == false && managedStage?.turns.isEmpty == true) {
                    OrbitInspectorStateView(
                        kind: .loading,
                        title: OrbitL10n.tr("Loading subagent transcript…"),
                        palette: palette
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if managedStage?.turns.isEmpty == true {
                    OrbitInspectorStateView(
                        kind: .empty,
                        systemImage: "person.2.wave.2",
                        title: displayTitle,
                        message: isRunning
                            ? OrbitL10n.tr("Waiting for delegated subagent turns…")
                            : OrbitL10n.tr("No turns recorded yet."),
                        palette: palette
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    OrbitMacStageConversationView(
                        store: store,
                        preferences: preferences,
                        controller: subagentStageController,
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
                    placeholder: OrbitL10n.tr("Message or steer subagent…"),
                    isBusy: isRunning,
                    palette: palette
                )
                .id(scope.storageKey)
            } else if let provId = selection.providerSubagentId,
                      let pId = selection.parentAgentId,
                      !parentHostId.isEmpty
            {
                let parentAgentCwd = store.fleet.hostDetailsById[parentHostId]?.agents
                    .first(where: { $0.agentId == pId })?.cwd
                let scopedCwd = scopeCtx.validCwd
                    ?? OrbitMacAppStore.validNonHomeCwd(parentAgentCwd)
                    ?? scopeCtx.effectiveCwd
                OrbitProviderNativeSubagentTranscriptView(
                    store: store,
                    preferences: preferences,
                    parentHostId: parentHostId,
                    parentAgentId: pId,
                    subagentId: provId,
                    cwd: scopedCwd,
                    descriptor: selection.providerDescriptor,
                    router: providerRouter,
                    palette: palette
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                OrbitInspectorStateView(
                    kind: .empty,
                    systemImage: "person.2.wave.2",
                    title: OrbitL10n.tr("Select a subagent to inspect live output"),
                    palette: palette
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.canvas)
        .onAppear {
            syncPinnedStageScope(desiredPinnedScope)
        }
        .onDisappear {
            releasePinnedStageScope()
        }
        .onChange(of: desiredPinnedScope) { _, nextScope in
            syncPinnedStageScope(nextScope)
        }
        .onChange(of: targetAgentId) { _, _ in
            activeOverrideTarget = nil
            activeOverrideProviderSubagentId = nil
            activeOverrideParentAgentId = nil
            activeOverrideParentHostId = nil
        }
        .onChange(of: tab?.id) { _, _ in
            activeOverrideTarget = nil
            activeOverrideProviderSubagentId = nil
            activeOverrideParentAgentId = nil
            activeOverrideParentHostId = nil
        }
        .onChange(of: "\(hostId)::\(scopeCtx.effectiveCwd)", initial: true) { _, _ in
            providerRouter = Self.makeProviderRouter(
                store: store,
                hostId: hostId,
                cwd: scopeCtx.validCwd ?? scopeCtx.effectiveCwd
            )
        }
    }

    // MARK: - Clean StagePool Retain / Release (Zero `Task.sleep(UInt64.max / 2)`)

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

    // MARK: - Lineage & Crew Popover (<= 280pt)

    @ViewBuilder
    private func lineageAndCrewPopover(
        palette: OrbitPalette,
        lineage: [(hostId: String, card: FfiAgentCard)],
        crew: [OrbitSubagentCrewEntry],
        activeHostId: String,
        activeManagedId: String?,
        activeProviderId: String?,
        branch: String?,
        hostCard: FfiHostCard?
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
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

            if !lineage.isEmpty {
                Text(OrbitL10n.tr("Lineage"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(lineage.enumerated()), id: \.element.card.agentId) { depth, entry in
                        Button {
                            isLineagePopoverOpen = false
                            if entry.card.parentAgentId != nil {
                                activeOverrideTarget = "\(entry.hostId)::\(entry.card.agentId)"
                                activeOverrideProviderSubagentId = nil
                                activeOverrideParentAgentId = entry.card.parentAgentId
                                activeOverrideParentHostId = entry.hostId
                            } else {
                                store.selectSession(hostId: entry.hostId, agentId: entry.card.agentId)
                            }
                        } label: {
                            HStack(spacing: 6) {
                                OrbitProviderIcon(provider: entry.card.provider, size: 12)
                                Text(entry.card.title.isEmpty ? entry.card.agentId : entry.card.title)
                                    .font(.system(size: 13, weight: .medium))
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

            if !crew.isEmpty {
                let crewAvatarsBySeed = OrbitSubagentAvatarRoster.assign(seeds: crew.map(\.avatarSeed))
                OrbitMacHairline()
                Text(OrbitL10n.fmt("Sibling Crew (%d)", crew.count))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(crew) { member in
                            let isCurrent = (member.managedAgentId != nil && member.managedAgentId == activeManagedId && member.hostId == activeHostId)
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
                                            .font(.system(size: 13, weight: isCurrent ? .semibold : .medium))
                                            .foregroundStyle(palette.fgPrimary)
                                            .lineLimit(1)
                                        if let subtitle = member.subtitle, !subtitle.isEmpty {
                                            Text(subtitle)
                                                .font(.system(size: 11))
                                                .foregroundStyle(palette.fgMuted)
                                                .lineLimit(1)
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
                .frame(maxHeight: 220)
            }
        }
        .padding(10)
        .frame(width: 280)
        .background(palette.drawer)
    }

    private func switchToCrewMember(_ member: OrbitSubagentCrewEntry) {
        if let managedId = member.managedAgentId {
            activeOverrideTarget = "\(member.hostId)::\(managedId)"
            activeOverrideProviderSubagentId = nil
            activeOverrideParentAgentId = member.parentAgentId
            activeOverrideParentHostId = member.parentHostId
        } else if let provId = member.providerSubagentId {
            activeOverrideTarget = "\(member.hostId)::\(provId)"
            activeOverrideProviderSubagentId = provId
            activeOverrideParentAgentId = member.parentAgentId
            activeOverrideParentHostId = member.parentHostId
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

// MARK: - Isolated Provider-Native Subagent Transcript View (Coalesced Turn Polling + LazyVStack)

private struct OrbitProviderNativeSubagentTranscriptView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let parentHostId: String
    let parentAgentId: String
    let subagentId: String
    let cwd: String
    let descriptor: FfiProviderSubagentDescriptor?
    let router: OrbitMacStageActionRouter
    let palette: OrbitPalette

    @State private var providerTurns: [FfiStageTurn] = []
    @State private var isLoadingProviderTurns: Bool = false
    @State private var loadedKey: String = ""

    private var subagentKey: String {
        "\(parentHostId)::\(parentAgentId)::\(subagentId)"
    }

    var body: some View {
        // Observe `auxRevision` (tool/subagent transitions) instead of 30Hz `revision`/`latestSeq`
        // so parent prose streaming never invalidates this view or cancels in-flight poll sleeps.
        let parentScope = OrbitSessionScopeKey(hostId: parentHostId, agentId: parentAgentId)
        let parentStage = store.stagePool.existingStore(for: parentScope)
        let parentAuxRevision = parentStage?.auxRevision ?? 0
        let descriptorStatusRaw = descriptor.map { String(describing: $0.status) } ?? "none"
        let isSubagentRunning = descriptor?.status == .running
        let eventPollTaskId = "prov::\(subagentKey)::\(descriptorStatusRaw)::\(parentAuxRevision)"
        let livePollingTaskId = "prov-live::\(subagentKey)::\(isSubagentRunning)"

        VStack(spacing: 0) {
            if isLoadingProviderTurns && providerTurns.isEmpty {
                OrbitInspectorStateView(
                    kind: .loading,
                    title: OrbitL10n.tr("Loading subagent transcript…"),
                    palette: palette
                )
            } else if providerTurns.isEmpty {
                OrbitInspectorStateView(
                    kind: .empty,
                    systemImage: "sparkles",
                    title: descriptor?.title ?? subagentId,
                    message: descriptor?.subtitle ?? OrbitL10n.tr("Waiting for delegated subagent turns…"),
                    palette: palette
                )
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(Array(providerTurns.enumerated()), id: \.element.key) { idx, turn in
                            OrbitMacStageTurnCardView(
                                turn: turn,
                                cwd: cwd,
                                density: preferences.density,
                                isTurnActive: isSubagentRunning && (idx == providerTurns.count - 1),
                                isLastTurn: idx == providerTurns.count - 1,
                                isHighlighted: false,
                                canForkWorktree: false,
                                highlightQuery: "",
                                router: router,
                                agentId: parentAgentId,
                                stepDisplayMode: preferences.stepDisplayMode,
                                hasParentAgent: true
                            )
                            .equatable()
                        }
                    }
                    .padding(12)
                }
            }

            OrbitMacHairline()
            HStack(spacing: 6) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 11))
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
        .onChange(of: subagentKey) { _, nextKey in
            if nextKey != loadedKey {
                providerTurns = []
                isLoadingProviderTurns = true
                loadedKey = nextKey
            }
        }
        .task(id: eventPollTaskId) {
            await fetchProviderSubagentTurns(coalesceBeforeFetch: loadedKey == subagentKey && !providerTurns.isEmpty)
        }
        .task(id: livePollingTaskId) {
            guard isSubagentRunning else { return }
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: 350_000_000)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                guard OrbitMacAppVisibilityState.shared.isVisible else { continue }
                await fetchProviderSubagentTurns(coalesceBeforeFetch: false)
            }
        }
    }

    private func fetchProviderSubagentTurns(coalesceBeforeFetch: Bool) async {
        guard !parentHostId.isEmpty, let core = store.session?.core else {
            providerTurns = []
            isLoadingProviderTurns = false
            return
        }
        let currentKey = subagentKey
        let isFirstLoadForKey = currentKey != loadedKey || providerTurns.isEmpty
        if currentKey != loadedKey {
            providerTurns = []
            loadedKey = currentKey
        }
        if isFirstLoadForKey {
            isLoadingProviderTurns = true
        } else if coalesceBeforeFetch {
            do {
                try await Task.sleep(nanoseconds: 120_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
        }
        let host = parentHostId
        let parent = parentAgentId
        let subId = subagentId
        let fallbackSubtitle = descriptor?.subtitle
        let turns: [FfiStageTurn] = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.openProviderSubagentTimeline(hostId: host, parentAgentId: parent, subagentId: subId)
            return core.providerSubagentTurns(
                hostId: host,
                parentAgentId: parent,
                subagentId: subId,
                fallbackPrompt: fallbackSubtitle
            )
        }
        guard !Task.isCancelled, subagentKey == currentKey else { return }
        if providerTurns != turns {
            providerTurns = turns
        }
        isLoadingProviderTurns = false
    }
}
