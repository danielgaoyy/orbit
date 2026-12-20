import Combine
import SwiftUI

/// Unified Subagent Inspector Sheet aligned 1:1 with Desktop `SubagentTab`:
/// - Reuses `StageScopedConversationView` (`OrbitStageRowBuilder.flatten` + `StageDisplayRowView`)
///   for BOTH Orbit-managed child subagents AND provider-native subagents (`providerSubagentTurns`).
/// - Surfaces Desktop-parity semantic context header, scoped Plan / Permission / Question decision cards
///   (including parent fallback dock for active provider-native subagents), and an isolated Steer bar.
struct SubagentInspectorSheet: View {
    @ObservedObject var store: OrbitIosStore
    let target: OrbitSubagentInspectorTarget
    var isInlinePane: Bool = false
    var onClose: (() -> Void)? = nil

    @Environment(\.dismiss) var dismiss
    @Environment(\.orbitPalette) var palette
    @State var paneDockMetrics = OrbitStageDockMetrics()

    @State var scopedStage: FfiAgentStage? = nil
    @State var parentFallbackStage: FfiAgentStage? = nil
    @State var providerTurns: [FfiStageTurn] = []
    @State var providerEmptyPrompt: String = ""
    @State var isLoading: Bool = true
    @State var pendingQuoteToInsert: String? = nil
    @State var submittingRequestIds: Set<String> = []
    @State var focusedDecisionIndex: Int = 0
    @State var transitionGuardUntil: CFTimeInterval = 0
    @State var reloadTask: Task<Void, Never>? = nil
    @State var hydrationTimeoutTask: Task<Void, Never>? = nil
    @State var permissionReleaseTasks: [String: Task<Void, Never>] = [:]
    @State var activeInspectorTargetId: String = ""
    @State var reloadGeneration: UInt64 = 0
    @State var isReloadInFlight: Bool = false
    @State var hasPendingCoalescedReload: Bool = false
    @State var pendingReloadSubscribe: Bool = false
    @State var didRetryEmptyProviderSubscribe: Bool = false

    var managedChild: FfiAgentCard? {
        guard let childId = target.childAgentId else { return nil }
        return store.detail(forHostId: target.hostId)?.agents.first(where: { $0.agentId == childId })
            ?? scopedStage?.agent
    }

    var parentAgentCard: FfiAgentCard? {
        store.detail(forHostId: target.resolvedParentHostId)?.agents.first(where: { $0.agentId == target.parentAgentId })
    }

    var isProviderSubagent: Bool {
        target.childAgentId == nil && target.providerSubagentId != nil
    }

    var effectiveParentAgentId: String? {
        if let childId = target.childAgentId {
            if let child = managedChild {
                let raw = child.parentAgentId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return raw.isEmpty ? nil : raw
            }
            let fallback = target.parentAgentId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !fallback.isEmpty else { return nil }
            if fallback == childId.trimmingCharacters(in: .whitespacesAndNewlines),
               target.resolvedParentHostId == target.hostId {
                return nil
            }
            return fallback
        }
        let raw = target.parentAgentId.trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? nil : raw
    }

    var effectiveParentHostId: String? {
        if let raw = managedChild?.parentHostId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            return raw
        }
        let fallback = target.resolvedParentHostId.trimmingCharacters(in: .whitespacesAndNewlines)
        return fallback.isEmpty ? nil : fallback
    }

    var resolvedParentDisplayTitle: String? {
        StageTurnActions.resolveDirectiveSourceTitle(
            store: store,
            hostId: effectiveParentHostId,
            agentId: effectiveParentAgentId,
            explicitTitle: nil
        )
    }

    var delegatedPromptContext: StageDelegatedPromptContext {
        StageDelegatedPromptContext(
            isProviderSubagent: isProviderSubagent,
            parentHostId: effectiveParentHostId,
            parentAgentId: effectiveParentAgentId,
            parentTitle: resolvedParentDisplayTitle
        )
    }

    var providerDescriptor: FfiProviderSubagentDescriptor? {
        guard let subId = target.providerSubagentId else { return nil }
        return store.detail(forHostId: target.resolvedParentHostId)?
            .providerSubagents[target.parentAgentId]?
            .first(where: { $0.subagentId == subId })
    }

    var effectiveHostId: String {
        if target.childAgentId != nil {
            return target.hostId
        }
        return target.resolvedParentHostId
    }

    var effectiveAgentId: String {
        target.childAgentId ?? target.providerSubagentId ?? target.parentAgentId
    }

    var effectiveCwd: String {
        if let cwd = managedChild?.cwd, !cwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return cwd
        }
        if let cwd = parentAgentCard?.cwd, !cwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return cwd
        }
        if effectiveHostId == store.selectedHostId {
            return store.activeCwd
        }
        return ""
    }

    var effectiveProvider: FfiProviderKind? {
        managedChild?.provider ?? parentAgentCard?.provider
    }

    var isHostOnline: Bool {
        guard let host = store.hosts.first(where: { $0.hostId == effectiveHostId }) else { return true }
        switch host.connectionState {
        case .onlineDirect, .onlineRelay: return true
        case .connectingDirect, .connectingRelay, .disconnected: return false
        }
    }

    var isManagedArchived: Bool {
        managedChild?.archivedAtRfc3339 != nil
    }

    var isForegroundRunning: Bool {
        if let child = managedChild {
            return !isManagedArchived && child.isForegroundRunning && !child.isAwaitingPermission
        }
        if let desc = providerDescriptor {
            let parentRunning: Bool = {
                if let parent = parentAgentCard {
                    return parent.archivedAtRfc3339 == nil && parent.isSessionInFlight
                }
                if target.resolvedParentHostId == store.selectedHostId && target.parentAgentId == store.selectedAgentId {
                    return store.isActiveAgentTurnBusy
                }
                return false
            }()
            return desc.status == .running && parentRunning
        }
        return false
    }

    var isManagedFailed: Bool {
        guard let child = managedChild else { return false }
        let lower = child.statusLabel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.contains("error") || lower.contains("fail")
    }

    var isManagedStopped: Bool {
        guard let child = managedChild else { return false }
        let lower = child.statusLabel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower == "closed" || lower.contains("stopped") || lower.contains("cancel")
    }

    var statusText: String {
        if let child = managedChild {
            if isManagedFailed {
                return OrbitL10n.tr("Failed")
            }
            if isManagedStopped {
                return OrbitL10n.tr("Canceled")
            }
            if isManagedArchived {
                return OrbitL10n.tr("Completed")
            }
            return child.statusLabel.isEmpty
                ? (child.isAwaitingPermission ? OrbitL10n.tr("Needs permission") : (isForegroundRunning ? OrbitL10n.tr("Running") : OrbitL10n.tr("Idle")))
                : OrbitFormatters.localizedStatusLabel(child.statusLabel)
        }
        if let desc = providerDescriptor {
            switch desc.status {
            case .running: return isForegroundRunning ? OrbitL10n.tr("Running") : OrbitL10n.tr("Completed")
            case .completed: return OrbitL10n.tr("Completed")
            case .failed: return OrbitL10n.tr("Failed")
            case .canceled: return OrbitL10n.tr("Canceled")
            }
        }
        return OrbitL10n.tr("Idle")
    }

    var statusDotColor: Color? {
        if let child = managedChild {
            if isManagedFailed { return palette.danger }
            if isManagedArchived { return nil }
            if child.isAwaitingPermission { return palette.warning }
            if isForegroundRunning { return palette.direct }
            return nil
        }
        if let desc = providerDescriptor {
            switch desc.status {
            case .running: return isForegroundRunning ? palette.direct : nil
            case .failed: return palette.danger
            case .completed, .canceled: return nil
            }
        }
        return nil
    }

    var statusLabelColor: Color {
        if managedChild?.isAwaitingPermission == true { return palette.warning }
        if isManagedFailed || providerDescriptor?.status == .failed { return palette.danger }
        if isForegroundRunning { return palette.fgSecondary }
        return palette.fgMuted
    }

    var runtimeDisplayParts: (primary: String, effort: String) {
        let catalogs = store.detail(forHostId: effectiveHostId)?.providerCatalogs
            ?? store.detail(forHostId: target.resolvedParentHostId)?.providerCatalogs
            ?? []
        if let child = managedChild {
            let model = OrbitFormatters.compactAgentModelLabel(agent: child, catalogs: catalogs)
            let primary = model.isEmpty ? OrbitFormatters.agentFallbackProviderLabel(for: child) : model
            let effort: String = {
                guard let e = child.effort, e != .off else { return "" }
                return OrbitFormatters.compactEffortLabel(e)
            }()
            return (primary, effort)
        }
        if let parent = parentAgentCard {
            let fallback = OrbitFormatters.agentFallbackProviderLabel(for: parent)
            return (fallback.isEmpty ? parent.providerLabel : fallback, "")
        }
        return ("", "")
    }

    var remoteHostLabel: String? {
        guard target.childAgentId != nil else { return nil }
        return compactRemoteHostLabel(
            childHostId: target.hostId,
            parentHostId: target.resolvedParentHostId,
            hosts: store.hosts
        )
    }

    var ancestorLineage: [SubagentLineageStep] {
        guard let childId = target.childAgentId else { return [] }
        var chain: [SubagentLineageStep] = []
        var visited: Set<String> = []
        var curHostId = target.hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        var curAgentId = childId.trimmingCharacters(in: .whitespacesAndNewlines)
        var steps = 0
        while !curHostId.isEmpty, !curAgentId.isEmpty, steps < 8 {
            let key = "\(curHostId)::\(curAgentId)"
            guard visited.insert(key).inserted else { break }
            let detail = store.detail(forHostId: curHostId)
            let found = detail?.agents.first(where: { $0.agentId == curAgentId })
                ?? detail?.archivedAgents.first(where: { $0.agentId == curAgentId })
                ?? (steps == 0 ? scopedStage?.agent : nil)
            let rawTitle = found?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let fallbackTitle = steps == 0 ? target.title : OrbitL10n.tr("Subagent")
            chain.append(SubagentLineageStep(
                hostId: curHostId,
                agentId: curAgentId,
                title: rawTitle.isEmpty ? fallbackTitle : rawTitle
            ))
            if let nextParent = found?.parentAgentId?.trimmingCharacters(in: .whitespacesAndNewlines),
               !nextParent.isEmpty {
                let nextHostRaw = found?.parentHostId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                curHostId = nextHostRaw.isEmpty ? curHostId : nextHostRaw
                curAgentId = nextParent
            } else if steps == 0 {
                let fallbackParent = target.parentAgentId.trimmingCharacters(in: .whitespacesAndNewlines)
                let fallbackParentHost = target.resolvedParentHostId.trimmingCharacters(in: .whitespacesAndNewlines)
                if !fallbackParent.isEmpty, !(fallbackParentHost == curHostId && fallbackParent == curAgentId) {
                    curHostId = fallbackParentHost
                    curAgentId = fallbackParent
                } else {
                    break
                }
            } else {
                break
            }
            steps += 1
        }
        return chain.reversed()
    }

    var canOpenInMainStage: Bool {
        guard let child = managedChild, !target.hostId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        return !(store.selectedHostId == target.hostId && store.selectedAgentId == child.agentId)
    }

    var displayTurns: [FfiStageTurn] {
        if target.childAgentId != nil {
            return scopedStage?.turns ?? []
        }
        return providerTurns
    }

    var contentRevisionToken: String {
        if target.childAgentId != nil {
            let rev = scopedStage?.revision ?? 0
            let latest = scopedStage?.latestSeq ?? 0
            let tailActivity = displayTurns.last?.latestActivityMs ?? 0
            return "m:\(rev):\(latest):\(displayTurns.count):\(tailActivity)"
        }
        let tail = displayTurns.last
        let segCount = tail?.liveSegments.count ?? 0
        let tailActivity = tail?.latestActivityMs ?? 0
        let replyLen = tail?.footerReplyText?.count ?? 0
        return "p:\(displayTurns.count):\(tail?.anchorSeq ?? 0):\(segCount):\(tailActivity):\(replyLen)"
    }

    var sanitizedExplicitFallbackPrompt: String? {
        if let fromTarget = OrbitSubagentDisplayLogic.sanitizedProviderFallbackPrompt(target.fallbackPrompt) {
            return fromTarget
        }
        return OrbitSubagentDisplayLogic.sanitizedProviderFallbackPrompt(providerDescriptor?.subtitle)
    }

    var body: some View {
        let decisionSource = decisionSourceScope
        let decisionQueue = buildScopedDecisionQueue(source: decisionSource)
        let coreContent = VStack(spacing: 0) {
            if isInlinePane {
                HStack(spacing: OrbitSpacing.xs) {
                    Text(target.title)
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Button {
                        store.hapticLight()
                        scheduleCoalescedReload(subscribe: true, immediate: true)
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(palette.fgSecondary)
                            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(OrbitL10n.tr("Refresh"))
                    if onClose != nil {
                        Button {
                            store.hapticLight()
                            closeInspector()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                                .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(OrbitL10n.tr("Close Subagent"))
                    }
                }
                .padding(.leading, OrbitSpacing.md)
                .padding(.trailing, OrbitSpacing.xs)
                .padding(.vertical, 2)
                .background(palette.elevated)
                OrbitHairline()
            }

            contextHeaderBar
            OrbitHairline()

            conversationBody

            if !decisionQueue.isEmpty, let decisionSource {
                OrbitHairline()
                scopedDecisionDock(
                    hostId: decisionSource.hostId,
                    agentId: decisionSource.agentId,
                    queue: decisionQueue
                )
            }

            if let childId = target.childAgentId, !isManagedArchived {
                OrbitHairline()
                SubagentSteerComposerBar(
                    store: store,
                    targetId: target.id,
                    hostId: target.hostId,
                    childId: childId,
                    isForegroundRunning: isForegroundRunning,
                    pendingQuoteText: $pendingQuoteToInsert,
                    onSubmitted: {
                        scheduleCoalescedReload(subscribe: false, immediate: true)
                    }
                )
            }
        }
        .background(palette.canvas.ignoresSafeArea())
        .environment(\.orbitStageDockMetrics, paneDockMetrics)
        .task(id: target.id) {
            cancelBackgroundTasks()
            activeInspectorTargetId = target.id
            scopedStage = nil
            parentFallbackStage = nil
            providerTurns = []
            providerEmptyPrompt = ""
            isLoading = true
            submittingRequestIds = []
            focusedDecisionIndex = 0
            transitionGuardUntil = 0
            pendingQuoteToInsert = nil
            didRetryEmptyProviderSubscribe = false
            isReloadInFlight = false
            hasPendingCoalescedReload = false
            pendingReloadSubscribe = false
            armHydrationTimeout()
            scheduleCoalescedReload(subscribe: true, immediate: true)
        }
        .onDisappear {
            cancelBackgroundTasks()
        }
        .onChange(of: isHostOnline) { _, online in
            if online {
                scheduleCoalescedReload(subscribe: true, immediate: true)
            }
        }
        .onChange(of: decisionQueue.count) { _, newCount in
            if focusedDecisionIndex >= newCount {
                focusedDecisionIndex = max(0, newCount - 1)
            }
            let liveIds = Set(decisionQueue.compactMap(\.requestId))
            submittingRequestIds = submittingRequestIds.intersection(liveIds)
            for reqId in Array(permissionReleaseTasks.keys) where !liveIds.contains(reqId) {
                permissionReleaseTasks.removeValue(forKey: reqId)?.cancel()
            }
        }
        .onReceive(store.timelineChangedSubject) { event in
            if let childId = target.childAgentId {
                if event.hostId == target.hostId && event.agentId == childId {
                    scheduleCoalescedReload(subscribe: false, immediate: false)
                }
            } else if target.providerSubagentId != nil {
                if event.hostId == target.resolvedParentHostId && event.agentId == target.parentAgentId {
                    scheduleCoalescedReload(subscribe: false, immediate: false)
                }
            }
        }
        .onReceive(store.hostChangedSubject) { changedHostId in
            if target.providerSubagentId != nil && changedHostId == target.resolvedParentHostId {
                scheduleCoalescedReload(subscribe: false, immediate: false)
            }
        }

        if isInlinePane {
            coreContent
        } else {
            NavigationStack {
                coreContent
                    .navigationTitle(target.title)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            Button {
                                store.hapticLight()
                                scheduleCoalescedReload(subscribe: true, immediate: true)
                            } label: {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(palette.fgSecondary)
                            }
                            .accessibilityLabel(OrbitL10n.tr("Refresh"))
                        }
                        ToolbarItem(placement: .topBarTrailing) {
                            Button(OrbitL10n.tr("Done")) {
                                closeInspector()
                            }
                            .font(OrbitTypography.subhead(.semibold))
                            .foregroundStyle(palette.primary)
                        }
                    }
            }
        }
    }

    func closeInspector() {
        if let onClose {
            onClose()
        } else {
            dismiss()
        }
    }

    private var contextHeaderBar: some View {
        let lineage = ancestorLineage
        let ancestorCrumbs = lineage.count > 2 ? Array(lineage.dropLast()) : []
        let runtime = runtimeDisplayParts
        let child = managedChild
        let canStop = child != nil && !isManagedArchived && (child?.isForegroundRunning == true || child?.isAwaitingPermission == true)
        let showOpenThread = canOpenInMainStage && child != nil
        let hasTrailingActions = canStop || showOpenThread
        let hasInteractiveControls = hasTrailingActions || !ancestorCrumbs.isEmpty
        let branch = child?.worktreeBranch?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let remoteHost = remoteHostLabel

        return HStack(spacing: 6) {
            CachedSubagentAvatarView(
                seed: effectiveAgentId,
                size: 20,
                statusDotColor: nil
            )

            if !ancestorCrumbs.isEmpty {
                HStack(spacing: 2) {
                    ForEach(Array(ancestorCrumbs.enumerated()), id: \.element.id) { idx, step in
                        if idx > 0 {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)
                                .accessibilityHidden(true)
                        }
                        Button {
                            store.hapticLight()
                            if idx == 0 {
                                closeInspector()
                                store.selectAgent(hostId: step.hostId, agentId: step.agentId)
                            } else {
                                let prev = lineage[idx - 1]
                                store.openSubagentInspector(
                                    OrbitSubagentInspectorTarget(
                                        hostId: step.hostId,
                                        parentHostId: prev.hostId,
                                        parentAgentId: prev.agentId,
                                        childAgentId: step.agentId,
                                        title: step.title
                                    )
                                )
                            }
                        } label: {
                            Text(step.title)
                                .font(.system(size: 11, weight: .regular))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                                .frame(maxWidth: 84, alignment: .leading)
                                .padding(.horizontal, 3)
                                .frame(minHeight: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(SubagentPillPressStyle())
                    }
                }
                .layoutPriority(0.5)
                .accessibilityElement(children: .contain)
                .accessibilityLabel(OrbitL10n.tr("Subagent lineage"))

                Rectangle()
                    .fill(palette.hairline)
                    .frame(width: 1, height: 12)
                    .accessibilityHidden(true)
            }

            if let provider = effectiveProvider {
                OrbitProviderIcon(provider: provider, size: 12)
                    .accessibilityHidden(true)
            }

            if !runtime.primary.isEmpty {
                Text(runtime.primary)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                    .layoutPriority(1.5)
            }

            if !runtime.effort.isEmpty {
                Text(runtime.effort)
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(1.4)
            }

            if !branch.isEmpty {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 10, weight: .medium))
                        .accessibilityHidden(true)
                    Text(branch)
                        .font(OrbitTypography.code(.regular))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .foregroundStyle(palette.fgMuted)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .frame(maxWidth: 110)
                .layoutPriority(0.8)
            }

            if let remoteHost {
                Text(remoteHost)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(palette.recessed, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(palette.hairline, lineWidth: 0.5)
                    )
                    .frame(maxWidth: 110)
                    .layoutPriority(1.0)
            }

            Spacer(minLength: 4)

            HStack(spacing: 4) {
                HStack(spacing: 5) {
                    if let dot = statusDotColor {
                        Circle()
                            .fill(dot)
                            .frame(width: 6, height: 6)
                            .accessibilityHidden(true)
                    }
                    Text(statusText)
                        .font(.system(size: 11, weight: child?.isAwaitingPermission == true ? .semibold : .regular))
                        .foregroundStyle(statusLabelColor)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .accessibilityElement(children: .combine)

                if canStop, let child {
                    Button {
                        store.hapticLight()
                        store.interruptAgent(agentId: child.agentId, hostId: target.hostId)
                    } label: {
                        Image(systemName: "stop.circle")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(palette.warning)
                            .frame(width: 28, height: 28)
                            .background(palette.warning.opacity(0.12), in: Circle())
                            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(SubagentPillPressStyle())
                    .accessibilityLabel(OrbitL10n.tr("Stop"))
                }

                if showOpenThread, let child {
                    Button {
                        store.hapticLight()
                        closeInspector()
                        store.selectAgent(hostId: target.hostId, agentId: child.agentId)
                    } label: {
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(palette.fgSecondary)
                            .frame(width: 28, height: 28)
                            .background(palette.subtleFill, in: Circle())
                            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(SubagentPillPressStyle())
                    .accessibilityLabel(OrbitL10n.tr("Open Thread"))
                }
            }
            .layoutPriority(2)
        }
        .frame(minHeight: 32)
        .padding(.leading, OrbitSpacing.lg)
        .padding(.trailing, hasTrailingActions ? OrbitSpacing.sm : OrbitSpacing.lg)
        .padding(.vertical, hasInteractiveControls ? 0 : 6)
        .background(palette.canvas)
    }

    @ViewBuilder
    private var conversationBody: some View {
        let turns = displayTurns
        if turns.isEmpty {
            VStack(spacing: OrbitSpacing.sm) {
                Spacer(minLength: 0)
                if isLoading {
                    OrbitSpinnerRingView(color: palette.fgMuted, size: 20)
                    Text(OrbitL10n.tr("Loading conversation…"))
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                } else if !OrbitSubagentDisplayLogic.sanitizeDelegatedDirectiveText(providerEmptyPrompt).isEmpty {
                    let cleanFallbackPrompt = OrbitSubagentDisplayLogic.sanitizeDelegatedDirectiveText(providerEmptyPrompt)
                    let emptyPromptNavTarget = StageTurnActions.resolveNavigableSourceTarget(
                        store: store,
                        sourceHostId: effectiveParentHostId,
                        sourceAgentId: effectiveParentAgentId,
                        selectedHostId: effectiveHostId,
                        currentAgentId: effectiveAgentId
                    )
                    ScrollView(.vertical, showsIndicators: true) {
                        DelegatedDirectiveCardView(
                            sourceTitle: resolvedParentDisplayTitle,
                            text: cleanFallbackPrompt,
                            rawText: providerEmptyPrompt,
                            hostId: effectiveHostId,
                            workspaceCwd: effectiveCwd,
                            onOpenSource: emptyPromptNavTarget.map { nav in
                                {
                                    store.hapticLight()
                                    closeInspector()
                                    store.selectAgent(hostId: nav.hostId, agentId: nav.agentId)
                                }
                            },
                            onCopy: {
                                store.copyPromptText(cleanFallbackPrompt)
                            }
                        )
                        .padding(.horizontal, OrbitSpacing.lg)
                        .padding(.vertical, OrbitSpacing.md)
                    }
                } else if isForegroundRunning {
                    OrbitSpinnerRingView(color: palette.primary, size: 20)
                    Text(OrbitL10n.tr("Working…"))
                        .font(OrbitTypography.subhead(.medium))
                        .foregroundStyle(palette.fgSecondary)
                } else {
                    if #available(iOS 17.0, *) {
                        ContentUnavailableView(
                            OrbitL10n.tr("No messages yet"),
                            systemImage: "arrow.triangle.branch"
                        )
                    } else {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 24, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                            .accessibilityHidden(true)
                        Text(OrbitL10n.tr("No messages yet"))
                            .font(OrbitTypography.subhead(.regular))
                            .foregroundStyle(palette.fgMuted)
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let nestedWave = (target.childAgentId != nil && !isManagedArchived)
                ? store.stageActivityWaveState(
                    forHostId: effectiveHostId,
                    agentId: effectiveAgentId,
                    parentAgent: managedChild,
                    insights: scopedStage?.insights,
                    isForegroundRunning: isForegroundRunning
                )
                : nil
            let onTapNestedWave: (() -> Void)? = nestedWave?.firstActiveSubagent.map { nextActive in
                {
                    store.hapticLight()
                    switch nextActive {
                    case let .managed(childHostId, childAgentId, title, fallbackPrompt):
                        store.openSubagentInspector(
                            OrbitSubagentInspectorTarget(
                                hostId: childHostId,
                                parentHostId: effectiveHostId,
                                parentAgentId: effectiveAgentId,
                                childAgentId: childAgentId,
                                providerSubagentId: nil,
                                title: title.isEmpty ? OrbitL10n.tr("Subagent") : title,
                                fallbackPrompt: fallbackPrompt
                            )
                        )
                    case let .provider(subagentId, title, fallbackPrompt):
                        store.openSubagentInspector(
                            OrbitSubagentInspectorTarget(
                                hostId: effectiveHostId,
                                parentHostId: effectiveHostId,
                                parentAgentId: effectiveAgentId,
                                childAgentId: nil,
                                providerSubagentId: subagentId,
                                title: title.isEmpty ? OrbitL10n.tr("Subagent") : title,
                                fallbackPrompt: fallbackPrompt
                            )
                        )
                    }
                }
            }

            StageScopedConversationView(
                store: store,
                scopeKey: target.id,
                turns: turns,
                contentRevisionToken: contentRevisionToken,
                hostId: effectiveHostId,
                agentId: effectiveAgentId,
                activeCwd: effectiveCwd,
                isLatestTurnActive: isForegroundRunning,
                agentStatusLabel: managedChild?.statusLabel,
                hasLiveBackgroundTasks: managedChild?.hasBackgroundTasks ?? false,
                isHostOnline: isHostOnline,
                allowInterrupt: target.childAgentId != nil && !isManagedArchived,
                bottomInset: 12,
                delegatedPromptContext: delegatedPromptContext,
                activityWave: nestedWave?.summary,
                onTapActivityWave: onTapNestedWave,
                onQuoteIntoSteer: (target.childAgentId != nil && !isManagedArchived) ? { excerpt in
                    pendingQuoteToInsert = excerpt
                } : nil,
                onNavigateAgent: { hId, aId in
                    closeInspector()
                    store.selectAgent(hostId: hId, agentId: aId)
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
