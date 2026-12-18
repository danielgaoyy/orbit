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
    let worktreeBranch: String?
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
        var items: [OrbitSubagentCrewEntry] = []
        let managedSiblings = detail.agents
            .filter { $0.archivedAtRfc3339 == nil && $0.parentAgentId == parentId }
            .sorted { ($0.createdAtRfc3339 ?? "") < ($1.createdAtRfc3339 ?? "") }
        for card in managedSiblings {
            let title = !card.title.isEmpty ? card.title : (card.handle.map { "@\($0)" } ?? card.agentId)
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
                    isFailed: card.statusLabel.lowercased().contains("err") || card.statusLabel.lowercased().contains("fail"),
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
        let avatarSeed = selection.providerSubagentId ?? selection.managedAgentId ?? "subagent"

        VStack(spacing: 0) {
            // Semantic Header with Parent Breadcrumb, Lineage Popover, Sibling < 1/N > Stepper, Stop & Focus Main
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
                            .font(.system(size: 10.5, weight: .semibold))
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
                    statusDotColor: isAwaiting ? palette.warning : (isRunning ? palette.direct : nil)
                )

                Button {
                    isLineagePopoverOpen.toggle()
                } label: {
                    HStack(spacing: 5) {
                        if let provider = selection.managedCard?.provider {
                            OrbitProviderIcon(provider: provider, size: 12)
                        }
                        Text(displayTitle)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                        if selection.providerSubagentId != nil {
                            Text(OrbitL10n.tr("Native"))
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(palette.fgMuted)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(palette.subtleFill, in: Capsule())
                        }
                        if isAwaiting {
                            Text(OrbitL10n.tr("Approval"))
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(palette.warning)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(palette.warning.opacity(0.14), in: Capsule())
                        } else if isRunning {
                            ProgressView()
                                .controlSize(.mini)
                                .scaleEffect(0.65)
                        }
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8.5, weight: .semibold))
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

                Spacer(minLength: 4)

                // Sibling `< 1/N >` Stepper
                if crew.count > 1, let idx = currentCrewIndex {
                    HStack(spacing: 3) {
                        Button {
                            let prevIdx = (idx - 1 + crew.count) % crew.count
                            switchToCrewMember(crew[prevIdx])
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)
                                .frame(width: 18, height: 20)
                        }
                        .buttonStyle(.plain)

                        Text("\(idx + 1)/\(crew.count)")
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(palette.fgSecondary)

                        Button {
                            let nextIdx = (idx + 1) % crew.count
                            switchToCrewMember(crew[nextIdx])
                        } label: {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)
                                .frame(width: 18, height: 20)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 4)
                    .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .help(OrbitL10n.tr("Switch Between Sibling Subagents"))
                }

                if let scope = managedScope, isRunning {
                    Button {
                        interruptAgent(scope: scope)
                    } label: {
                        Label(OrbitL10n.tr("Stop"), systemImage: "stop.fill")
                            .font(.system(size: 10.5, weight: .semibold))
                    }
                    .buttonStyle(.bordered)
                    .tint(.red)
                    .controlSize(.mini)
                }

                if let scope = managedScope {
                    Button {
                        store.selectSession(hostId: scope.hostId, agentId: scope.agentId)
                    } label: {
                        Image(systemName: "arrow.up.left.square")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Focus in Main Stage"))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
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
                OrbitMacHairline()
                Text(OrbitL10n.fmt("Sibling Crew (%d)", crew.count))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(crew) { member in
                            let isCurrent = (member.managedAgentId != nil && member.managedAgentId == activeManagedId)
                                || (member.providerSubagentId != nil && member.providerSubagentId == activeProviderId)
                            Button {
                                switchToCrewMember(member)
                                isLineagePopoverOpen = false
                            } label: {
                                HStack(spacing: 7) {
                                    OrbitSubagentAvatarView(
                                        seed: member.providerSubagentId ?? member.managedAgentId ?? member.id,
                                        size: 18,
                                        statusDotColor: member.isAwaitingPermission ? palette.warning : (member.isRunning ? palette.direct : nil)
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
        let hostCard = scope.flatMap { s in store.fleet.hosts.first(where: { $0.hostId == s.hostId }) }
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

        VStack(spacing: 0) {
            // Peer Split Header: Semantic @handle, Provider Icon, Branch/Host Badges, Board & Focus Swap
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    if let provider = peerCard?.provider {
                        OrbitProviderIcon(provider: provider, size: 14)
                    } else {
                        Image(systemName: "person.2.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.accentSky)
                    }

                    Text(peerTitle)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)

                    if isBusy {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.65)
                    } else if peerCard?.isAwaitingPermission == true {
                        Circle()
                            .fill(palette.warning)
                            .frame(width: 7, height: 7)
                    }

                    if let branch = peerCard?.worktreeBranch, !branch.isEmpty {
                        HStack(spacing: 3) {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.system(size: 9))
                            Text(branch)
                                .font(.system(size: 10, design: .monospaced))
                                .lineLimit(1)
                        }
                        .foregroundStyle(palette.fgMuted)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(palette.subtleFill, in: Capsule())
                    }

                    if let host = hostCard, !host.isLocal {
                        Text(host.displayName)
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(palette.subtleFill, in: Capsule())
                    }

                    Spacer(minLength: 4)

                    Button {
                        store.openInspectorTab(.board, title: OrbitL10n.tr("Board"))
                    } label: {
                        Image(systemName: "rectangle.3.group")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Open Mission Board"))

                    if let scope {
                        Button {
                            swapWithMainStage(peerScope: scope)
                        } label: {
                            Label(OrbitL10n.tr("Focus in Main Stage"), systemImage: "arrow.left.arrow.right.square")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }

                if let summary = peerCard?.taskSummary, !summary.isEmpty {
                    Text(summary)
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(2)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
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

// MARK: - 2. Scope-Isolated Multi-Thread `/btw` Side Question Workbench Pane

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

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let hostId = effectiveHostId
        let agentId = effectiveAgentId
        let key = fullThreadKey
        let messages = store.ui.sideQuestionsByThreadKey[key] ?? []
        let traceSteps = store.ui.sideQuestionStepsByThreadKey[key] ?? []
        let isStreaming = store.ui.sideQuestionStreamingByThreadKey[key] ?? false
        let writeBlockedReason = store.ui.sideQuestionWriteBlockedByThreadKey[key]

        VStack(spacing: 0) {
            // Header with Multi-Thread Switcher, `+ New /btw`, Promote & Reset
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
                    if let lastAssistant = messages.last(where: { !$0.isUser && !$0.text.isEmpty }) {
                        Button {
                            Task { @MainActor in
                                await store.promoteSideQuestionToMainSession(
                                    hostId: hostId,
                                    agentId: agentId,
                                    threadKey: activeThreadKey,
                                    text: lastAssistant.text
                                )
                            }
                        } label: {
                            Image(systemName: "arrow.up.right.square")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                                .frame(width: 22, height: 22)
                        }
                        .buttonStyle(.plain)
                        .help(OrbitL10n.tr("Promote to Main Session"))
                    }

                    Button {
                        Task { @MainActor in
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
            .padding(.vertical, 7)
            .background(palette.drawer)

            OrbitMacHairline()

            // Write-Blocked Recovery Banner (`BTW-02`)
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
                    Button(OrbitL10n.tr("Promote to Main Session")) {
                        let promptText = messages.last(where: { $0.isUser })?.text
                            ?? messages.last?.text
                            ?? blocked
                        Task { @MainActor in
                            await store.promoteSideQuestionToMainSession(
                                hostId: hostId,
                                agentId: agentId,
                                threadKey: activeThreadKey,
                                text: promptText
                            )
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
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
                            emptySideQuestionPrompts(palette: palette, hostId: hostId, agentId: agentId)
                        } else {
                            ForEach(messages) { msg in
                                sideQuestionMessageBubble(
                                    msg: msg,
                                    palette: palette,
                                    hostId: hostId,
                                    agentId: agentId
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

            if let pendingContext = store.workbench.pendingSideQuestionContextByThreadKey[key]?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !pendingContext.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "text.quote")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.accentSky)
                        .padding(.top, 2)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(OrbitL10n.tr("Quoted Context"))
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                        Text(pendingContext)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(palette.fgSecondary)
                            .lineLimit(3)
                    }
                    Spacer(minLength: 4)
                    Button {
                        store.workbench.pendingSideQuestionContextByThreadKey.removeValue(forKey: key)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgMuted)
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Remove Quoted Context"))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(palette.elevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )
                .padding(.horizontal, 10)
                .padding(.top, 8)
                .background(palette.drawer)
            }

            OrbitMacMiniComposerView(
                placeholder: OrbitL10n.tr("Ask /btw without interrupting the active turn…"),
                isBusy: isStreaming,
                onSubmit: { question in
                    let contextSnippet = store.workbench.pendingSideQuestionContextByThreadKey.removeValue(forKey: key)
                    Task { @MainActor in
                        await store.askSideQuestionScoped(
                            hostId: hostId,
                            agentId: agentId,
                            threadKey: activeThreadKey,
                            question: question,
                            contextSnippet: contextSnippet
                        )
                    }
                },
                onStop: {
                    store.cancelSideQuestionScoped(
                        hostId: hostId,
                        agentId: effectiveAgentId,
                        threadKey: activeThreadKey
                    )
                },
                sendOnEnter: preferences.sendOnEnter,
                fontSize: max(12, preferences.density.readingFontSize - 1),
                focusNonce: composerFocusNonce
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

    @ViewBuilder
    private func emptySideQuestionPrompts(palette: OrbitPalette, hostId: String, agentId: String) -> some View {
        let suggestions: [String] = [
            OrbitL10n.tr("Explain what the agent is currently changing"),
            OrbitL10n.tr("Check this diff for edge cases or regressions"),
            OrbitL10n.tr("Summarize the architecture of this module"),
        ]

        VStack(alignment: .leading, spacing: 10) {
            Text(OrbitL10n.tr("Ask a read-only side question without interrupting the active turn."))
                .font(.system(size: 12))
                .foregroundStyle(palette.fgMuted)

            VStack(alignment: .leading, spacing: 6) {
                ForEach(suggestions, id: \.self) { prompt in
                    Button {
                        let storageKey = store.sideQuestionStorageKey(hostId: hostId, agentId: agentId, threadKey: activeThreadKey)
                        let contextSnippet = store.workbench.pendingSideQuestionContextByThreadKey.removeValue(forKey: storageKey)
                        Task { @MainActor in
                            await store.askSideQuestionScoped(
                                hostId: hostId,
                                agentId: agentId,
                                threadKey: activeThreadKey,
                                question: prompt,
                                contextSnippet: contextSnippet
                            )
                        }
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
        palette: OrbitPalette,
        hostId: String,
        agentId: String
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
                        Task { @MainActor in
                            await store.promoteSideQuestionToMainSession(
                                hostId: hostId,
                                agentId: agentId,
                                threadKey: activeThreadKey,
                                text: msg.text
                            )
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "arrow.up.right.square")
                                .font(.system(size: 9.5))
                            Text(OrbitL10n.tr("Main"))
                                .font(.system(size: 10, weight: .medium))
                        }
                        .foregroundStyle(palette.fgMuted)
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Send to Main Session"))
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
                    Image(systemName: "brain.head.profile")
                        .font(.system(size: 10.5))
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
                        HStack(alignment: .top, spacing: 6) {
                            stepIcon(for: step, palette: palette)
                                .padding(.top, 2)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(step.label)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(step.isError ? palette.danger : palette.fgPrimary)
                                if let detail = step.detail, !detail.isEmpty {
                                    Text(detail)
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(palette.fgMuted)
                                        .lineLimit(4)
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

// MARK: - 3. Full Mission Board (`BOARD.md` Structured Cards, Inline Title/Goal, CAS Conflict, Reset, Conflicts, Peers, Activity)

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

    private var workspacePeers: [FfiAgentCard] {
        guard !workspaceId.isEmpty else { return [] }
        return (store.fleet.hostDetailsById[hostId]?.agents ?? [])
            .filter { $0.archivedAtRfc3339 == nil && $0.workspaceId == workspaceId }
            .sorted { $0.updatedAtRfc3339 > $1.updatedAtRfc3339 }
    }

    /// Active unresolved file conflicts derived from `.conflictWarning` vs `.conflictResolved` events.
    private var activeConflicts: [FfiWorkspaceEvent] {
        var resolvedSeqByPath: [String: UInt64] = [:]
        var latestWarningByPath: [String: FfiWorkspaceEvent] = [:]
        for ev in workspaceEvents {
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
        return latestWarningByPath.compactMap { key, ev in
            let resolvedSeq = resolvedSeqByPath[key] ?? 0
            return ev.seq > resolvedSeq ? ev : nil
        }.sorted { $0.seq > $1.seq }
    }

    private var touchedFiles: [String] {
        var seen = Set<String>()
        var out: [String] = []
        for ev in workspaceEvents.sorted(by: { $0.seq > $1.seq }) {
            guard let path = ev.filePath, !path.isEmpty else { continue }
            if seen.insert(path).inserted {
                out.append(path)
                if out.count >= 24 { break }
            }
        }
        return out
    }

    private var isBoardDirty: Bool {
        let serverContent = store.activeWorkspaceBoard?.content ?? ""
        return viewMode == .markdown && boardDraft != serverContent
    }

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let board = store.activeWorkspaceBoard
        let parsedBoard = OrbitBoardParser.parse(board?.content ?? "")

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
                            goal: activeWorkspace?.missionGoal ?? parsedBoard.extractedGoal ?? ""
                        )

                        // 2. Active File Conflict Alerts
                        if !activeConflicts.isEmpty {
                            conflictAlertsSection(palette: palette, conflicts: activeConflicts)
                        }

                        // 3. Structured Board Sections (Decisions / Tasks / Findings / Notes)
                        if parsedBoard.sections.isEmpty {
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
                            ForEach(parsedBoard.sections) { section in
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
                        activePeersSection(palette: palette, peers: workspacePeers)

                        // 5. Touched Files Summary
                        if !touchedFiles.isEmpty {
                            touchedFilesSection(palette: palette, files: touchedFiles)
                        }

                        // 6. Collapsible Workspace Activity Feed
                        activityFeedSection(palette: palette, events: workspaceEvents)
                    }
                    .padding(12)
                }
                .background(palette.drawer)
            }
        }
        .sheet(isPresented: $isResetSheetOpen) {
            resetBoardSheet(palette: palette)
        }
        .task(id: "\(hostId)::\(workspaceId)") {
            hasCasConflict = false
            isEditingTitle = false
            isEditingGoal = false
            await refreshBoardAndEvents()
            boardDraft = store.activeWorkspaceBoard?.content ?? ""
            loadedRevision = store.activeWorkspaceBoard?.revision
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
            .tint(.orange)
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
                    VStack(spacing: 4) {
                        ForEach(peers, id: \.agentId) { peer in
                            let label = peer.handle.map { "@\($0)" } ?? (peer.title.isEmpty ? peer.agentId : peer.title)
                            let isCurrentMain = store.activeScope?.agentId == peer.agentId && store.activeScope?.hostId == hostId
                            HStack(spacing: 7) {
                                OrbitProviderIcon(provider: peer.provider, size: 13)
                                Circle()
                                    .fill(
                                        peer.isAwaitingPermission ? palette.warning
                                        : (peer.isForegroundRunning ? palette.direct : palette.fgFaint)
                                    )
                                    .frame(width: 6, height: 6)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(label)
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundStyle(palette.fgPrimary)
                                        .lineLimit(1)
                                    if let branch = peer.worktreeBranch, !branch.isEmpty {
                                        Text(branch)
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(palette.fgMuted)
                                            .lineLimit(1)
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
    private func activityFeedSection(palette: OrbitPalette, events: [FfiWorkspaceEvent]) -> some View {
        let sortedEvents = events.sorted { $0.seq > $1.seq }.prefix(40)
        OrbitMacSurfaceCard(cornerRadius: 10, fill: palette.elevated) {
            VStack(alignment: .leading, spacing: 6) {
                Button {
                    isActivityExpanded.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isActivityExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                        Text(OrbitL10n.fmt("Workspace Activity (%d)", events.count))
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
                            ForEach(Array(sortedEvents), id: \.seq) { ev in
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
                .tint(.red)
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
    let hostId: String
    let terminalId: String
    let desktop: OrbitDesktopCore?
    let palette: OrbitPalette

    @State private var parsedLines: [OrbitParsedAnsiLogLine] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if parsedLines.isEmpty {
                Text(OrbitL10n.tr("No buffered output yet — open Terminal to stream live logs."))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(palette.fgMuted)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(Array(parsedLines.enumerated()), id: \.offset) { _, line in
                            ansiLineText(line)
                                .font(.system(size: 10.5, design: .monospaced))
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
        .task(id: "\(hostId)::\(terminalId)") {
            refreshTail()
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: 1_500_000_000)
                } catch {
                    break
                }
                refreshTail()
            }
        }
    }

    private func refreshTail() {
        let surface = OrbitTerminalSurfaceRegistry.shared.existingSurface(hostId: hostId, terminalId: terminalId)
        let raw = surface?.recentPlainTail(maxLines: 40) ?? ""
        parsedLines = OrbitAnsiParser.parseLogLines(raw)
    }

    private func ansiLineText(_ line: OrbitParsedAnsiLogLine) -> Text {
        guard let spans = line.spans, !spans.isEmpty else {
            return Text(line.plain).foregroundColor(palette.fgPrimary)
        }
        return spans.reduce(Text("")) { acc, span in
            var seg = Text(span.text)
            if let fg = span.style?.fg {
                seg = seg.foregroundColor(Color(hex: OrbitAnsiParser.resolveColorHex(fg, isDark: palette.isDark)))
            } else {
                seg = seg.foregroundColor(palette.fgPrimary)
            }
            if span.style?.bold == true { seg = seg.bold() }
            if span.style?.italic == true { seg = seg.italic() }
            return acc + seg
        }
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

private enum OrbitMcpPendingConfirmation: Equatable {
    case openLink(rpcId: String, url: URL)
    case message(rpcId: String, text: String)
    case updateModelContext(rpcId: String, note: String)
    case toolCall(rpcId: String, name: String, argumentsJson: String, preview: String)
}

@MainActor
@Observable
private final class OrbitMcpAppBridgeState {
    var pendingConfirmation: OrbitMcpPendingConfirmation? = nil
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
                        self.sendRpcResult(rawId: rawId, result: obj)
                    } else {
                        self.sendRpcResult(rawId: rawId, result: [
                            "content": [["type": "text", "text": resultJson]],
                            "isError": false,
                        ])
                    }
                } catch {
                    guard let self, self.navigationEpoch == epoch else { return }
                    self.sendRpcError(rawId: rawId, code: -32000, message: error.localizedDescription)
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

/// Fast read-only AppKit `NSTextView` viewer for large non-HTML artifacts (>32 KB).
private struct OrbitReadOnlyArtifactTextView: NSViewRepresentable {
    let content: String
    let contentKey: String
    let isDark: Bool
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
        if coordinator.lastIsDark != isDark {
            coordinator.lastIsDark = isDark
            let bg = isDark ? NSColor.orbitHex("#0B0C10") : NSColor.orbitHex("#F5F6F8")
            let fg = isDark ? NSColor.orbitHex("#E6E8F0") : NSColor.orbitHex("#14161D")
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
        var lastIsDark: Bool? = nil
        var lastFontSize: CGFloat = 0
    }
}

// MARK: - 7. Upgraded Artifacts Workbench View (Preview | Source | History, Multi-Kind Renderers, MCP Apps, Line Comments)

private enum OrbitArtifactViewMode: String, CaseIterable {
    case preview
    case source
    case history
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
    @State private var highlightedCodeLines: [FfiHighlightedLine] = []
    @State private var highlightedCacheKey: String = ""

    // Inline source line-commenting -> Send to Composer
    @State private var commentStartLine: Int? = nil
    @State private var commentEndLine: Int? = nil
    @State private var inlineCommentDraft: String = ""

    private var hostId: String {
        store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId ?? ""
    }

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let activeDetail = viewingRevisionDetail ?? store.activeArtifactDetail
        let latestVersion = store.activeArtifactDetail?.summary.version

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

            if let detail = activeDetail {
                switch viewMode {
                case .preview:
                    artifactPreviewBody(detail: detail, palette: palette)
                case .source:
                    artifactSourceBody(detail: detail, palette: palette)
                case .history:
                    artifactHistoryBody(detail: detail, palette: palette)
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
            mcpBridgeState.pendingConfirmation = nil
            await store.refreshArtifacts()
            if let initialArtifactId, !initialArtifactId.isEmpty {
                selectedArtifactId = initialArtifactId
                await store.loadArtifactDetail(artifactId: initialArtifactId)
            } else if let first = store.activeArtifacts.first {
                selectedArtifactId = first.artifactId
                await store.loadArtifactDetail(artifactId: first.artifactId)
            }
        }
        .onChange(of: selectedArtifactId) { _, _ in
            mcpBridgeState.pendingConfirmation = nil
        }
        .onChange(of: activeDetail?.summary.artifactId) { _, _ in
            mcpBridgeState.pendingConfirmation = nil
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
                        commentStartLine = nil
                        commentEndLine = nil
                        mcpBridgeState.pendingConfirmation = nil
                        Task { @MainActor in await store.loadArtifactDetail(artifactId: item.artifactId) }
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
                        guard let resolve = mcpBridgeState.resolveConfirmation else {
                            mcpBridgeState.pendingConfirmation = nil
                            return
                        }
                        orbitAppendTextToComposer(text, store: store, toastMessage: OrbitL10n.tr("Inserted MCP App message"))
                        resolve(true, false)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    Button(OrbitL10n.tr("Send to Agent")) {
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
                } else {
                    Button(OrbitL10n.tr("Allow")) {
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
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(palette.accentSky.opacity(0.09))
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
            if lang == "json" || mime.contains("json") {
                OrbitArtifactJsonTreeView(rawJson: detail.content, palette: palette)
            } else if lang == "csv" || lang == "tsv" || mime.contains("csv") {
                OrbitArtifactCsvTableView(
                    rawCsv: detail.content,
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
                    isDark: palette.isDark,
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

    // MARK: - Source Mode with Inline Line-Range Commenting -> Composer

    @ViewBuilder
    private func artifactSourceBody(detail: FfiArtifactDetail, palette: OrbitPalette) -> some View {
        let contentKey = "\(detail.summary.artifactId)::v\(detail.summary.version)::\(detail.content.utf8.count)"
        if detail.content.utf8.count > 32_768 {
            OrbitReadOnlyArtifactTextView(
                content: detail.content,
                contentKey: contentKey,
                isDark: palette.isDark,
                fontSize: preferences.density.codeFontSize
            )
        } else {
            let lines = detail.content
                .replacingOccurrences(of: "\r\n", with: "\n")
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map(String.init)
            VStack(spacing: 0) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(lines.enumerated()), id: \.offset) { idx, lineText in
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

    // MARK: - History Mode

    @ViewBuilder
    private func artifactHistoryBody(detail: FfiArtifactDetail, palette: OrbitPalette) -> some View {
        let sorted = detail.revisions.sorted { $0.version > $1.version }
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if sorted.isEmpty {
                    Text(OrbitL10n.tr("Only one revision recorded."))
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgMuted)
                        .padding(12)
                } else {
                    ForEach(sorted, id: \.version) { rev in
                        let isActive = detail.summary.version == rev.version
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
                                Spacer()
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
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(12)
        }
        .background(palette.drawer)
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
        guard let core = store.session?.core, !hostId.isEmpty else { return }
        let hid = hostId
        Task { @MainActor in
            do {
                let loaded = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.getArtifact(hostId: hid, artifactId: artifactId, version: version)
                }
                viewingRevisionDetail = loaded
                viewMode = .preview
            } catch {
                store.showToast(error.localizedDescription, style: .error)
            }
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
            store.activeArtifactDetail = nil
            selectedArtifactId = nil
            await store.refreshArtifacts()
            if let first = store.activeArtifacts.first {
                selectedArtifactId = first.artifactId
                await store.loadArtifactDetail(artifactId: first.artifactId)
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
        panel.begin { response in
            guard response == .OK, let targetUrl = panel.url else { return }
            do {
                try Data(detail.content.utf8).write(to: targetUrl, options: .atomic)
                Task { @MainActor in
                    store.showToast(OrbitL10n.fmt("Saved %@", targetUrl.lastPathComponent), style: .success)
                }
            } catch {
                Task { @MainActor in
                    store.showToast(error.localizedDescription, style: .error)
                }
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

private indirect enum OrbitJsonTreeValue {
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
    let palette: OrbitPalette

    var body: some View {
        ScrollView {
            if let root = OrbitJsonTreeValue.parse(rawJson) {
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

private struct OrbitArtifactCsvTableView: View {
    let rawCsv: String
    let delimiter: Character
    let palette: OrbitPalette

    private var parsedRows: [[String]] {
        let lines = rawCsv
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: true)
            .prefix(250)
        return lines.map { parseCsvRow(String($0), delimiter: delimiter) }
    }

    var body: some View {
        let rows = parsedRows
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
    }

    private func parseCsvRow(_ line: String, delimiter: Character) -> [String] {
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

// MARK: - 8. Persistent Ephemeral Browser Surface Cache + Upgraded Browser & Live CDP Mode

@MainActor
public final class OrbitMacBrowserSurfaceRegistry {
    public static let shared = OrbitMacBrowserSurfaceRegistry()
    private static let maxCachedWebViews = 6

    private var webViews: [String: WKWebView] = [:]
    private var order: [String] = []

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
        webViews[key] = created
        touch(key)
        while order.count > Self.maxCachedWebViews {
            let oldest = order.removeFirst()
            if let evicted = webViews.removeValue(forKey: oldest) {
                teardown(evicted)
            }
        }
        return created
    }

    public func evict(surfaceKey: String) {
        if let idx = order.firstIndex(of: surfaceKey) {
            order.remove(at: idx)
        }
        if let evicted = webViews.removeValue(forKey: surfaceKey) {
            teardown(evicted)
        }
    }

    public func closeAll() {
        let all = Array(webViews.values)
        webViews.removeAll()
        order.removeAll()
        for webView in all {
            teardown(webView)
        }
    }

    private func teardown(_ webView: WKWebView) {
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.loadHTMLString("", baseURL: nil)
    }

    private func touch(_ key: String) {
        if let idx = order.firstIndex(of: key) { order.remove(at: idx) }
        order.append(key)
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

private struct OrbitPersistentBrowserWebView: NSViewRepresentable {
    let surfaceKey: String
    let targetURL: URL
    let navController: OrbitBrowserNavController

    func makeCoordinator() -> Coordinator {
        Coordinator(navController: navController)
    }

    func makeNSView(context: Context) -> WKWebView {
        let webView = OrbitMacBrowserSurfaceRegistry.shared.webView(for: surfaceKey)
        webView.navigationDelegate = context.coordinator
        navController.webView = webView
        loadIfNeeded(into: webView, coordinator: context.coordinator)
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        webView.navigationDelegate = context.coordinator
        navController.webView = webView
        loadIfNeeded(into: webView, coordinator: context.coordinator)
    }

    private func loadIfNeeded(into webView: WKWebView, coordinator: Coordinator) {
        guard OrbitSandboxedWebPolicy.isAllowedNavigationURL(targetURL, isInlineHtmlMode: false) else { return }
        if coordinator.lastRequestedURL == nil, webView.url == targetURL {
            coordinator.lastRequestedURL = targetURL
            return
        }
        if coordinator.lastRequestedURL != targetURL {
            coordinator.lastRequestedURL = targetURL
            webView.load(URLRequest(url: targetURL))
        }
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        let navController: OrbitBrowserNavController
        var lastRequestedURL: URL?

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
            sync(webView)
            navController.isLoading = true
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            sync(webView)
            navController.isLoading = false
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            sync(webView)
            navController.isLoading = false
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            sync(webView)
            navController.isLoading = false
        }

        private func sync(_ webView: WKWebView) {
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
    @FocusState private var isAddressBarFocused: Bool

    // Live CDP mode state
    @State private var cdpSessions: [OrbitCdpSessionSummary] = []
    @State private var activeCdpSessionId: String? = nil
    @State private var cdpChromeBinary: String? = nil
    @State private var cdpBusy: Bool = false
    @State private var pickElementMode: Bool = false
    @State private var consoleDrawerOpen: Bool = false
    @State private var auditDrawerOpen: Bool = false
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

    public var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)

        VStack(spacing: 0) {
            browserToolbar(palette: palette)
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
                previewCanvas(palette: palette)
            } else {
                liveCdpBody(palette: palette)
            }
        }
        .background {
            if isVisible {
                // Keyboard shortcuts (`⌘L` focus URL, `⌘R` reload) — only active while this tab is visible.
                Group {
                    Button("") { isAddressBarFocused = true }
                        .keyboardShortcut("l", modifiers: .command)
                    Button("") {
                        if mode == .preview {
                            navController.reload()
                        } else if let session = activeCdpSession {
                            Task { @MainActor in await executeCdpAction(sessionId: session.sessionId, action: ["kind": "reload"]) }
                        }
                    }
                    .keyboardShortcut("r", modifiers: .command)
                }
                .frame(width: 0, height: 0)
                .opacity(0)
            }
        }
        .onChange(of: navController.currentURLString) { _, updated in
            if !updated.isEmpty && !isAddressBarFocused && mode == .preview {
                urlInput = updated
            }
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
        .task(id: initialUrl) {
            guard let initialUrl, !initialUrl.isEmpty else { return }
            urlInput = initialUrl
            navigate()
        }
        .task(id: "\(mode.rawValue)::\(hostId)") {
            if mode == .liveCdp {
                await refreshCdpSessions()
            }
        }
    }

    // MARK: - Browser Toolbar

    @ViewBuilder
    private func browserToolbar(palette: OrbitPalette) -> some View {
        let effectiveExternalURL = mode == .liveCdp ? (activeCdpSession?.url ?? urlInput) : (loadedURL?.absoluteString ?? urlInput)

        HStack(spacing: 6) {
            // Preview | Live CDP Switcher
            Picker("", selection: $mode) {
                Text(OrbitL10n.tr("Preview")).tag(OrbitBrowserMode.preview)
                Text(OrbitL10n.tr("Live CDP")).tag(OrbitBrowserMode.liveCdp)
            }
            .pickerStyle(.segmented)
            .controlSize(.small)
            .frame(width: 140)

            // Back / Forward / Reload
            HStack(spacing: 2) {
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

                if mode == .preview {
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

                Button {
                    if mode == .preview {
                        navController.reload()
                    } else if let s = activeCdpSession {
                        Task { @MainActor in await executeCdpAction(sessionId: s.sessionId, action: ["kind": "reload"]) }
                    }
                } label: {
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

            // Popout Window (`OrbitBrowserPopoutWindowController.shared.openPopout`)
            Button {
                let title = navController.pageTitle.isEmpty ? (loadedURL?.host ?? "Browser") : navController.pageTitle
                OrbitBrowserPopoutWindowController.shared.openPopout(
                    urlString: effectiveExternalURL,
                    title: title,
                    hostId: hostId
                )
            } label: {
                Image(systemName: "macwindow.badge.plus")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .disabled(effectiveExternalURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .help(OrbitL10n.tr("Pop Out to Floating Browser Window"))

            // Open in External System Browser
            Button {
                if let url = Self.normalizeSmartURL(effectiveExternalURL),
                   OrbitSandboxedWebPolicy.isAllowedNavigationURL(url, isInlineHtmlMode: false) {
                    NSWorkspace.shared.open(url)
                }
            } label: {
                Image(systemName: "arrow.up.right.square")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .disabled(effectiveExternalURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .help(OrbitL10n.tr("Open in Default Browser"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(palette.drawer)
    }

    // MARK: - Preview Canvas (Responsive Presets + Quick Localhost Launcher)

    @ViewBuilder
    private func previewCanvas(palette: OrbitPalette) -> some View {
        if let loadedURL {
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

    // MARK: - Live CDP Mode Body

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
                            Text(OrbitL10n.tr("Pick Element"))
                                .font(.system(size: 10.5, weight: .semibold))
                        }
                        .foregroundStyle(pickElementMode ? palette.onPrimary : palette.fgPrimary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(pickElementMode ? palette.accentSky : palette.subtleFill, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(cdpBusy)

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

                // Interactive CDP Screenshot Canvas
                cdpScreenshotCanvas(session: session, palette: palette)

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
                    Text(OrbitL10n.tr("Launch an isolated Chromium CDP session with live click forwarding and DOM element picking."))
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
                        .contentShape(Rectangle())
                        .onTapGesture { location in
                            let normX = max(0, min(1, location.x / max(1, renderedW)))
                            let normY = max(0, min(1, location.y / max(1, renderedH)))
                            let vpX = normX * Double(max(1, session.viewportWidth))
                            let vpY = normY * Double(max(1, session.viewportHeight))
                            handleCdpCanvasTap(session: session, x: vpX, y: vpY)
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
        } else if let session = activeCdpSession {
            Task { @MainActor in
                await executeCdpAction(sessionId: session.sessionId, action: ["kind": "navigate", "url": parsed.absoluteString])
            }
        } else {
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
