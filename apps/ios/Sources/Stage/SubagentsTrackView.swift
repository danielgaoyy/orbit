import Combine
import SwiftUI

private func hasProviderSubagentTurnContent(_ turns: [FfiStageTurn]) -> Bool {
    turns.contains { turn in
        !turn.liveSegments.isEmpty
            || !turn.foldedSteps.isEmpty
            || turn.terminalReply != nil
            || turn.agentMessage != nil
            || !turn.notices.isEmpty
            || !turn.compactions.isEmpty
            || !turn.turnDiffs.isEmpty
    }
}

private func isProjectedProviderSubagentPromptOnly(
    _ turns: [FfiStageTurn],
    providerSubagentId: String
) -> Bool {
    guard turns.count == 1 else { return false }
    let hasContent = hasProviderSubagentTurnContent(turns)
    let promptInfo: (UInt64, String)? = {
        guard case let .userPrompt(seq, messageId, _, _, _, _, _, _, _)? = turns[0].userPrompt else {
            return nil
        }
        return (seq, messageId)
    }()
    return OrbitSubagentDisplayLogic.isProjectedProviderPromptOnly(
        turnCount: turns.count,
        hasContent: hasContent,
        promptSeq: promptInfo?.0,
        promptMessageId: promptInfo?.1,
        providerSubagentId: providerSubagentId
    )
}

private func formatScopedEffortLabel(_ effort: FfiReasoningEffort?) -> String {
    guard let effort else { return "" }
    switch effort {
    case .off: return ""
    case .low: return "Low"
    case .medium: return "Med"
    case .high: return "High"
    case .xhigh: return "XHigh"
    case .max: return "Max"
    case .ultra: return "Ultra"
    }
}

private enum ScopedSubagentDecisionEntry: Identifiable {
    case permission(FfiTimelineItem)
    case question(FfiTimelineItem)
    case planApproval(FfiPendingPlanApproval)

    var id: String {
        switch self {
        case let .permission(item):
            if case let .permissionRequest(_, rid, _, _, _, _, _, _, _, _, _) = item { return "perm::\(rid)" }
            return "perm::\(seq)"
        case let .question(item):
            if case let .questionRequest(_, rid, _, _, _) = item { return "q::\(rid)" }
            return "q::\(seq)"
        case let .planApproval(plan):
            return "plan::\(plan.requestId)"
        }
    }

    var seq: UInt64 {
        switch self {
        case let .permission(item):
            if case let .permissionRequest(seq, _, _, _, _, _, _, _, _, _, _) = item { return seq }
            return 0
        case let .question(item):
            if case let .questionRequest(seq, _, _, _, _) = item { return seq }
            return 0
        case let .planApproval(plan):
            return plan.seq
        }
    }
}

/// Approval banner surfaced whenever same-host managed subagents are waiting for permission.
struct SubagentApprovalBanner: View {
    @ObservedObject var store: OrbitIosStore
    @Environment(\.orbitPalette) private var palette

    private var pendingChildren: [FfiAgentCard] {
        store.activePendingSubagentApprovals
    }

    var body: some View {
        if !pendingChildren.isEmpty && !store.isDraftNewSession {
            let childAvatars = OrbitSubagentAvatarRoster.assign(seeds: pendingChildren.map(\.agentId))
            VStack(spacing: 6) {
                ForEach(pendingChildren, id: \.agentId) { child in
                    HStack(spacing: OrbitSpacing.sm) {
                        OrbitSubagentAvatarView(
                            seed: child.agentId,
                            size: 26,
                            assetOverride: childAvatars[child.agentId],
                            statusDotColor: palette.warning
                        )

                        VStack(alignment: .leading, spacing: 1) {
                            Text(child.title.isEmpty ? "Subagent awaiting approval" : child.title)
                                .font(OrbitTypography.meta(.semibold))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)
                            Text("\(child.providerLabel) · Needs permission")
                                .font(.system(size: 11, weight: .regular))
                                .foregroundStyle(palette.warning)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 4)

                        Button {
                            let childHostId = store.hostIdForManagedChild(child.agentId) ?? store.selectedHostId ?? ""
                            store.subagentInspectorTarget = OrbitSubagentInspectorTarget(
                                hostId: childHostId,
                                parentHostId: store.selectedHostId,
                                parentAgentId: store.selectedAgentId ?? "",
                                childAgentId: child.agentId,
                                title: child.title.isEmpty ? "Subagent" : child.title
                            )
                        } label: {
                            Text("Inspect")
                                .font(OrbitTypography.meta(.semibold))
                                .foregroundStyle(palette.fgPrimary)
                                .padding(.horizontal, 10)
                                .frame(height: 26)
                                .background(palette.subtleFill, in: Capsule())
                        }
                        .buttonStyle(.plain)

                        Button {
                            if let hid = store.hostIdForManagedChild(child.agentId) {
                                store.selectAgent(hostId: hid, agentId: child.agentId)
                            }
                        } label: {
                            Text("Open")
                                .font(OrbitTypography.meta(.semibold))
                                .foregroundStyle(palette.warning)
                                .padding(.horizontal, 10)
                                .frame(height: 26)
                                .background(palette.warning.opacity(0.14), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, OrbitSpacing.md)
                    .padding(.vertical, 8)
                    .background(palette.warning.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(palette.warning.opacity(0.35), lineWidth: 0.5)
                    )
                }
            }
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(.top, 4)
        }
    }
}

/// Dedicated steer composer bar isolated from `StageScopedConversationView` so typing never
/// re-flattens conversation rows or invalidates the scroll viewport.
private struct SubagentSteerComposerBar: View {
    @ObservedObject var store: OrbitIosStore
    let targetId: String
    let hostId: String
    let childId: String
    let isForegroundRunning: Bool
    @Binding var pendingQuoteText: String?
    let onSubmitted: () -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var steerText: String = ""
    @State private var isSending: Bool = false

    var body: some View {
        let trimmed = steerText.trimmingCharacters(in: .whitespacesAndNewlines)
        HStack(spacing: OrbitSpacing.xs) {
            TextField(OrbitL10n.tr("Message or steer subagent…"), text: $steerText)
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgPrimary)
                .padding(.horizontal, OrbitSpacing.md)
                .frame(height: 36)
                .background(palette.recessed, in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )
                .onSubmit {
                    submit()
                }

            Button {
                submit()
            } label: {
                Text(OrbitL10n.tr("Send"))
                    .font(OrbitTypography.meta(.semibold))
                    .foregroundStyle(!trimmed.isEmpty && !isSending ? palette.onPrimary : palette.fgMuted)
                    .padding(.horizontal, 14)
                    .frame(height: 36)
                    .background(
                        !trimmed.isEmpty && !isSending ? palette.primary : palette.subtleFill,
                        in: Capsule()
                    )
            }
            .buttonStyle(.plain)
            .disabled(trimmed.isEmpty || isSending)
        }
        .padding(.horizontal, OrbitSpacing.md)
        .padding(.vertical, OrbitSpacing.sm)
        .background(palette.canvas)
        .onChange(of: targetId) { _ in
            steerText = ""
            isSending = false
        }
        .onChange(of: pendingQuoteText) { nextQuote in
            guard let quote = nextQuote?.trimmingCharacters(in: .whitespacesAndNewlines), !quote.isEmpty else {
                return
            }
            let formatted = quote.split(separator: "\n", omittingEmptySubsequences: false)
                .map { "> \($0)" }
                .joined(separator: "\n")
            if steerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                steerText = formatted + "\n\n"
            } else {
                steerText += "\n" + formatted + "\n"
            }
            pendingQuoteText = nil
        }
    }

    @MainActor
    private func submit() {
        let clean = steerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !isSending else { return }
        isSending = true
        steerText = ""
        store.hapticLight()
        let behavior: FfiActiveTurnBehavior = isForegroundRunning ? .steer : .queue
        Task {
            let outcome = await store.sendPromptWithBehavior(
                hostId: hostId,
                agentId: childId,
                prompt: clean,
                behavior: behavior
            )
            await MainActor.run {
                isSending = false
                if let err = outcome.errorMessage, !err.isEmpty {
                    if steerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        steerText = clean
                    }
                    store.showToast(OrbitErrorFormatter.humanize(err))
                } else if outcome.isStale {
                    if steerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        steerText = clean
                    }
                } else {
                    onSubmitted()
                }
            }
        }
    }
}

/// Unified Subagent Inspector Sheet aligned 1:1 with Desktop `SubagentTab`:
/// - Reuses `StageScopedConversationView` (`OrbitStageRowBuilder.flatten` + `StageDisplayRowView`)
///   for BOTH Orbit-managed child subagents AND provider-native subagents (`providerSubagentTurns`).
/// - Surfaces Desktop-parity semantic context header, scoped Plan / Permission / Question decision cards
///   (including parent fallback dock for active provider-native subagents), and an isolated Steer bar.
struct SubagentInspectorSheet: View {
    @ObservedObject var store: OrbitIosStore
    let target: OrbitSubagentInspectorTarget

    @Environment(\.dismiss) private var dismiss
    @Environment(\.orbitPalette) private var palette

    @State private var scopedStage: FfiAgentStage? = nil
    @State private var parentFallbackStage: FfiAgentStage? = nil
    @State private var providerTurns: [FfiStageTurn] = []
    @State private var providerEmptyPrompt: String = ""
    @State private var isLoading: Bool = true
    @State private var pendingQuoteToInsert: String? = nil
    @State private var submittingRequestIds: Set<String> = []
    @State private var focusedDecisionIndex: Int = 0
    @State private var transitionGuardUntil: CFTimeInterval = 0
    @State private var reloadTask: Task<Void, Never>? = nil
    @State private var hydrationTimeoutTask: Task<Void, Never>? = nil
    @State private var isReloadInFlight: Bool = false
    @State private var hasPendingCoalescedReload: Bool = false
    @State private var pendingReloadSubscribe: Bool = false
    @State private var didRetryEmptyProviderSubscribe: Bool = false

    private var managedChild: FfiAgentCard? {
        guard let childId = target.childAgentId else { return nil }
        return store.detail(forHostId: target.hostId)?.agents.first(where: { $0.agentId == childId })
            ?? scopedStage?.agent
    }

    private var parentAgentCard: FfiAgentCard? {
        store.detail(forHostId: target.resolvedParentHostId)?.agents.first(where: { $0.agentId == target.parentAgentId })
    }

    private var providerDescriptor: FfiProviderSubagentDescriptor? {
        guard let subId = target.providerSubagentId else { return nil }
        return store.detail(forHostId: target.resolvedParentHostId)?
            .providerSubagents[target.parentAgentId]?
            .first(where: { $0.subagentId == subId })
    }

    private var effectiveHostId: String {
        if target.childAgentId != nil {
            return target.hostId
        }
        return target.resolvedParentHostId
    }

    private var effectiveAgentId: String {
        target.childAgentId ?? target.providerSubagentId ?? target.parentAgentId
    }

    private var effectiveCwd: String {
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

    private var effectiveProvider: FfiProviderKind? {
        managedChild?.provider ?? parentAgentCard?.provider
    }

    private var isHostOnline: Bool {
        guard let host = store.hosts.first(where: { $0.hostId == effectiveHostId }) else { return true }
        switch host.connectionState {
        case .onlineDirect, .onlineRelay: return true
        case .connectingDirect, .connectingRelay, .disconnected: return false
        }
    }

    private var isManagedArchived: Bool {
        managedChild?.archivedAtRfc3339 != nil
    }

    private var isForegroundRunning: Bool {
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

    private var statusText: String {
        if let child = managedChild {
            if isManagedArchived {
                return OrbitL10n.tr("Completed")
            }
            return child.statusLabel.isEmpty
                ? (child.isAwaitingPermission ? OrbitL10n.tr("Needs permission") : (isForegroundRunning ? OrbitL10n.tr("Running") : OrbitL10n.tr("Idle")))
                : child.statusLabel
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

    private var statusDotColor: Color? {
        if let child = managedChild {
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

    private var runtimeMetaSummary: String {
        if let child = managedChild {
            var parts: [String] = []
            if !child.providerLabel.isEmpty {
                parts.append(child.providerLabel)
            }
            if let model = child.model, !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let effort = formatScopedEffortLabel(child.effort)
                parts.append(effort.isEmpty ? model : "\(model) \(effort)")
            }
            return parts.joined(separator: " · ")
        }
        if let parent = parentAgentCard, !parent.providerLabel.isEmpty {
            return parent.providerLabel
        }
        return ""
    }

    private var remoteHostLabel: String? {
        guard target.childAgentId != nil else { return nil }
        let childHost = target.hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        let parentHost = target.resolvedParentHostId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !childHost.isEmpty, !parentHost.isEmpty, childHost != parentHost else { return nil }
        if let host = store.hosts.first(where: { $0.hostId == childHost }) {
            return host.displayName.isEmpty ? host.hostname : host.displayName
        }
        return childHost
    }

    private var canOpenInMainStage: Bool {
        guard let child = managedChild, !target.hostId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        return !(store.selectedHostId == target.hostId && store.selectedAgentId == child.agentId)
    }

    private var displayTurns: [FfiStageTurn] {
        if target.childAgentId != nil {
            return scopedStage?.turns ?? []
        }
        return providerTurns
    }

    private var contentRevisionToken: String {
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

    private var sanitizedExplicitFallbackPrompt: String? {
        if let fromTarget = OrbitSubagentDisplayLogic.sanitizedProviderFallbackPrompt(target.fallbackPrompt) {
            return fromTarget
        }
        return OrbitSubagentDisplayLogic.sanitizedProviderFallbackPrompt(providerDescriptor?.subtitle)
    }

    private var decisionSourceScope: (hostId: String, agentId: String, stage: FfiAgentStage)? {
        if let childId = target.childAgentId, let stage = scopedStage {
            return (target.hostId, childId, stage)
        }
        if target.providerSubagentId != nil, isForegroundRunning {
            let parentHost = target.resolvedParentHostId
            let parentId = target.parentAgentId
            if parentHost == store.selectedHostId,
               parentId == store.selectedAgentId,
               let mainStage = store.agentStage {
                return (parentHost, parentId, mainStage)
            }
            if let fallback = parentFallbackStage {
                return (parentHost, parentId, fallback)
            }
        }
        return nil
    }

    private var scopedDecisionQueue: [ScopedSubagentDecisionEntry] {
        guard let source = decisionSourceScope else { return [] }
        let stage = source.stage
        var entries: [ScopedSubagentDecisionEntry] = []
        var seenPermIds: Set<String> = []
        for item in stage.pendingPermissions {
            if case let .permissionRequest(_, rid, _, _, _, _, _, _, _, _, _) = item {
                seenPermIds.insert(rid)
            }
            entries.append(.permission(item))
        }
        for item in stage.pendingQuestions {
            entries.append(.question(item))
        }
        if let plan = stage.pendingPlanApproval, !seenPermIds.contains(plan.requestId) {
            entries.append(.planApproval(plan))
        }
        return entries.sorted { $0.seq < $1.seq }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                contextHeaderBar
                OrbitHairline()

                conversationBody

                if !scopedDecisionQueue.isEmpty, let decisionSource = decisionSourceScope {
                    OrbitHairline()
                    scopedDecisionDock(hostId: decisionSource.hostId, agentId: decisionSource.agentId)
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
                    Button(OrbitL10n.tr("Done")) { dismiss() }
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.primary)
                }
            }
            .task(id: target.id) {
                cancelBackgroundTasks()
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
            .onChange(of: isHostOnline) { online in
                if online {
                    scheduleCoalescedReload(subscribe: true, immediate: true)
                }
            }
            .onChange(of: scopedDecisionQueue.count) { newCount in
                if focusedDecisionIndex >= newCount {
                    focusedDecisionIndex = max(0, newCount - 1)
                }
                let liveIds = Set(scopedDecisionQueue.compactMap { entry -> String? in
                    switch entry {
                    case let .permission(item):
                        if case let .permissionRequest(_, rid, _, _, _, _, _, _, _, _, _) = item { return rid }
                        return nil
                    case let .question(item):
                        if case let .questionRequest(_, rid, _, _, _) = item { return rid }
                        return nil
                    case let .planApproval(plan):
                        return plan.requestId
                    }
                })
                submittingRequestIds = submittingRequestIds.intersection(liveIds)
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
        }
    }

    private var contextHeaderBar: some View {
        HStack(spacing: OrbitSpacing.sm) {
            OrbitSubagentAvatarView(
                seed: effectiveAgentId,
                size: 28,
                statusDotColor: statusDotColor
            )

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    if let provider = effectiveProvider {
                        OrbitProviderIcon(provider: provider, size: 12)
                    }
                    if !runtimeMetaSummary.isEmpty {
                        Text(runtimeMetaSummary)
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.fgSecondary)
                            .lineLimit(1)
                    }
                    if let branch = managedChild?.worktreeBranch, !branch.isEmpty {
                        HStack(spacing: 3) {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.system(size: 9.5, weight: .medium))
                            Text(branch)
                                .font(OrbitTypography.code(.regular))
                                .lineLimit(1)
                        }
                        .foregroundStyle(palette.fgMuted)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(palette.subtleFill, in: Capsule())
                    }
                    if let remoteHost = remoteHostLabel {
                        Text(remoteHost)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(palette.subtleFill, in: Capsule())
                    }
                }

                HStack(spacing: 5) {
                    if let dot = statusDotColor {
                        Circle()
                            .fill(dot)
                            .frame(width: 6, height: 6)
                    }
                    Text(statusText)
                        .font(.system(size: 11, weight: managedChild?.isAwaitingPermission == true ? .semibold : .regular))
                        .foregroundStyle(managedChild?.isAwaitingPermission == true ? palette.warning : palette.fgMuted)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            if let child = managedChild, !isManagedArchived && (child.isForegroundRunning || child.isAwaitingPermission) {
                Button {
                    store.hapticLight()
                    store.interruptAgent(agentId: child.agentId, hostId: target.hostId)
                } label: {
                    Image(systemName: "stop.circle")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(palette.warning)
                        .frame(width: 28, height: 28)
                        .background(palette.warning.opacity(0.12), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(OrbitL10n.tr("Stop"))
            }

            if canOpenInMainStage, let child = managedChild {
                Button {
                    store.hapticLight()
                    dismiss()
                    store.selectAgent(hostId: target.hostId, agentId: child.agentId)
                } label: {
                    Text(OrbitL10n.tr("Open Thread"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.primary)
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .background(palette.subtleFill, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.vertical, OrbitSpacing.sm)
        .background(palette.elevated.opacity(0.6))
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
                } else if !providerEmptyPrompt.isEmpty {
                    ScrollView(.vertical, showsIndicators: true) {
                        Text(providerEmptyPrompt)
                            .orbitBodyStyle(.regular)
                            .foregroundStyle(palette.fgSecondary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(OrbitSpacing.lg)
                    }
                } else {
                    if isForegroundRunning {
                        OrbitSpinnerRingView(color: palette.primary, size: 20)
                        Text(OrbitL10n.tr("Working…"))
                            .font(OrbitTypography.subhead(.medium))
                            .foregroundStyle(palette.fgSecondary)
                    } else {
                        Image(systemName: "square.stack.3d.up")
                            .font(.system(size: 24, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                        Text(OrbitL10n.tr("No messages yet"))
                            .font(OrbitTypography.subhead(.regular))
                            .foregroundStyle(palette.fgMuted)
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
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
                bottomInset: OrbitSpacing.lg,
                onQuoteIntoSteer: (target.childAgentId != nil && !isManagedArchived) ? { excerpt in
                    pendingQuoteToInsert = excerpt
                } : nil,
                onNavigateAgent: { hId, aId in
                    dismiss()
                    store.selectAgent(hostId: hId, agentId: aId)
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private func scopedDecisionDock(hostId: String, agentId: String) -> some View {
        let queue = scopedDecisionQueue
        let idx = min(max(0, focusedDecisionIndex), max(0, queue.count - 1))
        let total = queue.count
        if !queue.isEmpty {
            let entry = queue[idx]
            VStack(spacing: OrbitSpacing.xs) {
                switch entry {
                case let .planApproval(plan):
                    let resolvedTitle = (plan.planTitle?.isEmpty == false) ? (plan.planTitle ?? plan.title) : plan.title
                    let parsed = OrbitParsedPlanApproval(
                        requestId: plan.requestId,
                        title: resolvedTitle,
                        planMarkdown: plan.planMarkdown,
                        planFilePath: plan.planFilePath,
                        allowedPrompts: plan.allowedPrompts
                    )
                    PlanReviewCardView(
                        store: store,
                        plan: parsed,
                        queuePosition: idx + 1,
                        totalQueued: total,
                        isSubmitting: submittingRequestIds.contains(plan.requestId),
                        scopedCwd: effectiveCwd,
                        scopedMode: store.detail(forHostId: hostId)?.agents.first(where: { $0.agentId == agentId })?.mode,
                        onStepQueue: { delta in stepDecisionQueue(delta: delta, total: total) },
                        onResolvePlan: { action, editedMd, feedback, mode in
                            guard !submittingRequestIds.contains(plan.requestId) else { return }
                            submittingRequestIds.insert(plan.requestId)
                            store.resolvePlanApproval(
                                hostId: hostId,
                                agentId: agentId,
                                requestId: plan.requestId,
                                action: action,
                                editedPlanMarkdown: editedMd,
                                feedback: feedback,
                                targetMode: mode
                            ) { _, _ in
                                submittingRequestIds.remove(plan.requestId)
                            }
                        }
                    )

                case let .permission(item):
                    if case let .permissionRequest(_, requestId, title, commandOrPath, detail, allowedDecisions, _, _, planApproval, _, _) = item {
                        let (toolName, argsJson): (String?, String?) = {
                            if case let .generic(tn, args) = detail { return (tn, args) }
                            return (nil, nil)
                        }()
                        let resolvedPlan: OrbitParsedPlanApproval? = {
                            if let p = planApproval {
                                let resolvedTitle = (p.planTitle?.isEmpty == false) ? (p.planTitle ?? title) : title
                                return OrbitParsedPlanApproval(
                                    requestId: requestId,
                                    title: resolvedTitle,
                                    planMarkdown: p.planMarkdown,
                                    planFilePath: p.planFilePath,
                                    allowedPrompts: p.allowedPrompts
                                )
                            }
                            return OrbitPlanApprovalLogic.parsePlanApproval(
                                requestId: requestId,
                                title: title,
                                commandOrPath: commandOrPath,
                                toolName: toolName,
                                argumentsJson: argsJson
                            )
                        }()
                        if let parsedPlan = resolvedPlan {
                            PlanReviewCardView(
                                store: store,
                                plan: parsedPlan,
                                queuePosition: idx + 1,
                                totalQueued: total,
                                isSubmitting: submittingRequestIds.contains(requestId),
                                scopedCwd: effectiveCwd,
                                scopedMode: store.detail(forHostId: hostId)?.agents.first(where: { $0.agentId == agentId })?.mode,
                                onStepQueue: { delta in stepDecisionQueue(delta: delta, total: total) },
                                onResolvePlan: { action, editedMd, feedback, mode in
                                    guard !submittingRequestIds.contains(requestId) else { return }
                                    submittingRequestIds.insert(requestId)
                                    store.resolvePlanApproval(
                                        hostId: hostId,
                                        agentId: agentId,
                                        requestId: requestId,
                                        action: action,
                                        editedPlanMarkdown: editedMd,
                                        feedback: feedback,
                                        targetMode: mode
                                    ) { _, _ in
                                        submittingRequestIds.remove(requestId)
                                    }
                                }
                            )
                        } else {
                            PermissionApprovalCard(
                                store: store,
                                requestId: requestId,
                                title: title,
                                commandOrPath: commandOrPath,
                                detail: detail,
                                allowedDecisions: allowedDecisions,
                                queuePosition: idx + 1,
                                totalQueued: total,
                                isSubmitting: submittingRequestIds.contains(requestId)
                                    || CFAbsoluteTimeGetCurrent() < transitionGuardUntil,
                                onResolve: { decision in
                                    guard CFAbsoluteTimeGetCurrent() >= transitionGuardUntil else { return }
                                    guard !submittingRequestIds.contains(requestId) else { return }
                                    submittingRequestIds.insert(requestId)
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                                        submittingRequestIds.remove(requestId)
                                    }
                                    store.resolvePermission(
                                        hostId: hostId,
                                        agentId: agentId,
                                        requestId: requestId,
                                        decision: decision
                                    ) { _, errMsg in
                                        if let errMsg, !errMsg.isEmpty {
                                            submittingRequestIds.remove(requestId)
                                            store.showToast(OrbitErrorFormatter.humanize(errMsg))
                                        }
                                    }
                                },
                                onStepQueue: { delta in stepDecisionQueue(delta: delta, total: total) }
                            )
                        }
                    }

                case let .question(item):
                    if case let .questionRequest(_, requestId, questions, _, _) = item {
                        QuestionDecisionCard(
                            store: store,
                            requestId: requestId,
                            questions: questions,
                            viewportBudget: 320,
                            queuePosition: idx + 1,
                            totalQueued: total,
                            onDidSubmit: {
                                transitionGuardUntil = CFAbsoluteTimeGetCurrent() + 0.35
                            },
                            onStepQueue: { delta in stepDecisionQueue(delta: delta, total: total) },
                            onSubmitAnswers: { answers in
                                store.answerQuestion(
                                    hostId: hostId,
                                    agentId: agentId,
                                    requestId: requestId,
                                    answers: answers
                                ) { _, errMsg in
                                    if let errMsg, !errMsg.isEmpty {
                                        store.showToast(OrbitErrorFormatter.humanize(errMsg))
                                    }
                                }
                            }
                        )
                    }
                }
            }
            .padding(.horizontal, OrbitSpacing.md)
            .padding(.vertical, OrbitSpacing.sm)
            .background(palette.canvas)
        }
    }

    private func stepDecisionQueue(delta: Int, total: Int) {
        guard total > 1 else { return }
        store.hapticLight()
        let current = min(max(0, focusedDecisionIndex), total - 1)
        focusedDecisionIndex = (current + delta + total) % total
    }

    private func cancelBackgroundTasks() {
        reloadTask?.cancel()
        reloadTask = nil
        hydrationTimeoutTask?.cancel()
        hydrationTimeoutTask = nil
    }

    private func armHydrationTimeout() {
        hydrationTimeoutTask?.cancel()
        hydrationTimeoutTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            isLoading = false
        }
    }

    @MainActor
    private func scheduleCoalescedReload(subscribe: Bool, immediate: Bool) {
        if subscribe {
            pendingReloadSubscribe = true
        }
        if isReloadInFlight {
            hasPendingCoalescedReload = true
            return
        }
        reloadTask?.cancel()
        let capturedTargetId = target.id
        reloadTask = Task { @MainActor in
            if !immediate {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            guard !Task.isCancelled, target.id == capturedTargetId else { return }
            await drainCoalescedReloads(capturedTargetId: capturedTargetId)
        }
    }

    @MainActor
    private func drainCoalescedReloads(capturedTargetId: String) async {
        isReloadInFlight = true
        defer { isReloadInFlight = false }
        repeat {
            let shouldSubscribe = pendingReloadSubscribe
            pendingReloadSubscribe = false
            hasPendingCoalescedReload = false
            await executeReloadOnce(subscribe: shouldSubscribe, capturedTargetId: capturedTargetId)
            guard !Task.isCancelled, target.id == capturedTargetId else { return }
        } while hasPendingCoalescedReload
    }

    @MainActor
    private func executeReloadOnce(subscribe: Bool, capturedTargetId: String) async {
        if let childId = target.childAgentId {
            let loaded = await store.loadScopedAgentStage(
                hostId: target.hostId,
                agentId: childId,
                subscribe: subscribe
            )
            guard !Task.isCancelled, target.id == capturedTargetId else { return }
            if let loaded {
                if !loaded.turns.isEmpty || (scopedStage?.turns.isEmpty ?? true) {
                    scopedStage = loaded
                }
                if !loaded.turns.isEmpty {
                    isLoading = false
                    hydrationTimeoutTask?.cancel()
                }
            }
            if !subscribe {
                isLoading = false
            }
        } else if let subId = target.providerSubagentId {
            let fallback = sanitizedExplicitFallbackPrompt
            let loadedTurns = await store.loadScopedProviderSubagentTurns(
                hostId: target.resolvedParentHostId,
                parentAgentId: target.parentAgentId,
                subagentId: subId,
                fallbackPrompt: OrbitSubagentDisplayLogic.sanitizedProviderFallbackPrompt(target.fallbackPrompt),
                subscribe: subscribe
            )
            guard !Task.isCancelled, target.id == capturedTargetId else { return }
            if isForegroundRunning
                && !(target.resolvedParentHostId == store.selectedHostId && target.parentAgentId == store.selectedAgentId) {
                let pStage = await store.loadScopedAgentStage(
                    hostId: target.resolvedParentHostId,
                    agentId: target.parentAgentId,
                    subscribe: false
                )
                guard !Task.isCancelled, target.id == capturedTargetId else { return }
                if let pStage {
                    parentFallbackStage = pStage
                }
            }
            // Preserve existing transcript on transient empty refresh (e.g. Core 8-entry LRU eviction)
            if loadedTurns.isEmpty && !providerTurns.isEmpty {
                if !subscribe && !didRetryEmptyProviderSubscribe {
                    didRetryEmptyProviderSubscribe = true
                    hasPendingCoalescedReload = true
                    pendingReloadSubscribe = true
                }
                isLoading = false
                return
            }
            if !loadedTurns.isEmpty {
                didRetryEmptyProviderSubscribe = false
            }
            if isProjectedProviderSubagentPromptOnly(loadedTurns, providerSubagentId: subId) {
                let synthetic: String = {
                    if case let .userPrompt(_, _, text, _, _, _, _, _, _)? = loadedTurns.first?.userPrompt {
                        return text.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    return ""
                }()
                providerEmptyPrompt = synthetic.isEmpty ? (fallback ?? "") : synthetic
                providerTurns = []
            } else {
                providerEmptyPrompt = loadedTurns.isEmpty ? (fallback ?? "") : ""
                providerTurns = loadedTurns
                if !loadedTurns.isEmpty {
                    isLoading = false
                    hydrationTimeoutTask?.cancel()
                }
            }
            if !subscribe {
                isLoading = false
            }
        } else {
            isLoading = false
        }
    }
}

/// Floating Liquid Glass Subagents pill docked above the composer + detail sheet
/// for both Orbit Managed Subagents and Provider Native Subagents.
struct SubagentsTrackPill: View {
    @ObservedObject var store: OrbitIosStore

    @Environment(\.orbitPalette) private var palette

    private var managed: [FfiAgentCard] { store.visibleManagedSubagents }
    private var native: [FfiProviderSubagentDescriptor] { store.visibleProviderSubagents }
    private var totalCount: Int { managed.count + native.count }

    private var parentInFlight: Bool {
        store.isActiveAgentTurnBusy || store.activeAgent?.isSessionInFlight == true
    }

    private var runningCount: Int {
        managed.filter { $0.isSessionInFlight && !$0.isAwaitingPermission }.count
            + (parentInFlight ? native.filter { $0.status == .running }.count : 0)
    }

    private var awaitingCount: Int {
        managed.filter { $0.isAwaitingPermission }.count
    }

    var body: some View {
        if totalCount > 0 && !store.isDraftNewSession {
            HStack {
                Button {
                    store.hapticLight()
                    store.presentSheetSafely(.subagentsList)
                } label: {
                    HStack(spacing: 6) {
                        if awaitingCount > 0 {
                            Circle()
                                .fill(palette.warning)
                                .frame(width: 6.5, height: 6.5)
                        } else if runningCount > 0 {
                            OrbitSpinnerRingView(color: palette.primary, size: 11.5)
                        } else {
                            Image(systemName: "square.stack.3d.up")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(palette.fgSecondary)
                        }

                        Text("Subagents · \(totalCount)")
                            .font(OrbitTypography.meta(.semibold))
                            .foregroundStyle(palette.fgPrimary)

                        if awaitingCount > 0 {
                            Text("\(awaitingCount) waiting")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.warning)
                        } else if runningCount > 0 {
                            Text("\(runningCount) running")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(palette.fgSecondary)
                        }

                        Image(systemName: "chevron.up")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 30)
                    .background(palette.elevated)
                    .clipShape(Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(awaitingCount > 0 ? palette.warning.opacity(0.45) : palette.hairline, lineWidth: 0.75)
                    )
                    .shadow(color: Color.black.opacity(0.08), radius: 8, y: 2)
                }
                .buttonStyle(.plain)

                Spacer()
            }
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(.top, 4)
        }
    }
}

struct SubagentsListSheet: View {
    @ObservedObject var store: OrbitIosStore

    @Environment(\.dismiss) private var dismiss
    @Environment(\.orbitPalette) private var palette

    private var managed: [FfiAgentCard] { store.visibleManagedSubagents }
    private var native: [FfiProviderSubagentDescriptor] { store.visibleProviderSubagents }

    private var avatarAssignments: [String: OrbitSubagentAvatarAsset] {
        var resolved = OrbitSubagentAvatarRoster.assign(
            seeds: managed.map(\.agentId) + native.map(\.subagentId)
        )
        for entry in store.agentStage?.insights.subagents ?? [] {
            guard let asset = OrbitSubagentAvatarRoster.asset(forSlug: entry.avatarSlug) else {
                continue
            }
            if let childId = entry.childAgentId, !childId.isEmpty {
                resolved[childId] = asset
            }
            if let nativeId = entry.providerSubagentId, !nativeId.isEmpty {
                resolved[nativeId] = asset
            }
            if !entry.id.isEmpty {
                resolved[entry.id] = asset
            }
        }
        return resolved
    }

    private var parentInFlight: Bool {
        store.isActiveAgentTurnBusy || store.activeAgent?.isSessionInFlight == true
    }

    private var hasFinished: Bool {
        managed.contains { !$0.isSessionInFlight && !$0.isAwaitingPermission }
            || native.contains { !(parentInFlight && $0.status == .running) }
    }

    var body: some View {
        NavigationStack {
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: OrbitSpacing.lg) {
                    if managed.isEmpty && native.isEmpty {
                        VStack(spacing: OrbitSpacing.sm) {
                            Image(systemName: "square.stack.3d.up")
                                .font(.system(size: 24, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                            Text("No active subagents")
                                .font(OrbitTypography.subhead(.medium))
                                .foregroundStyle(palette.fgSecondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 40)
                    } else {
                        if !managed.isEmpty {
                            sectionBlock(title: "Orbit Managed Subagents (\(managed.count))") {
                                ForEach(managed, id: \.agentId) { child in
                                    managedSubagentCard(child)
                                }
                            }
                        }

                        if !native.isEmpty {
                            sectionBlock(title: "Provider Native Subagents (\(native.count))") {
                                ForEach(native, id: \.subagentId) { sub in
                                    nativeSubagentCard(sub)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, OrbitSpacing.lg)
                .padding(.vertical, OrbitSpacing.md)
            }
            .background(palette.groupedCanvas.ignoresSafeArea())
            .navigationTitle("Subagents")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if hasFinished {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Archive Finished") {
                            store.archiveFinishedSubagents()
                        }
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.fgSecondary)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.primary)
                }
            }
        }
    }

    private func sectionBlock<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            Text(title)
                .font(OrbitTypography.meta(.semibold))
                .foregroundStyle(palette.fgMuted)
                .padding(.horizontal, 4)

            VStack(spacing: OrbitSpacing.sm) {
                content()
            }
        }
    }

    private func managedSubagentCard(_ child: FfiAgentCard) -> some View {
        let dotColor: Color? = {
            if child.isAwaitingPermission { return palette.warning }
            if child.isSessionInFlight { return palette.direct }
            return nil
        }()
        return VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack(spacing: OrbitSpacing.sm) {
                OrbitSubagentAvatarView(
                    seed: child.agentId,
                    size: 28,
                    assetOverride: avatarAssignments[child.agentId],
                    statusDotColor: dotColor
                )

                VStack(alignment: .leading, spacing: 2) {
                    Text(child.title.isEmpty ? "Subagent" : child.title)
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)

                    Text("\(child.providerLabel) · \(child.statusLabel)")
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(child.isAwaitingPermission ? palette.warning : palette.fgMuted)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Button {
                    let childHostId = store.hostIdForManagedChild(child.agentId) ?? store.selectedHostId ?? ""
                    guard !childHostId.isEmpty else { return }
                    store.subagentInspectorTarget = OrbitSubagentInspectorTarget(
                        hostId: childHostId,
                        parentHostId: store.selectedHostId,
                        parentAgentId: store.selectedAgentId ?? "",
                        childAgentId: child.agentId,
                        title: child.title.isEmpty ? "Subagent" : child.title
                    )
                } label: {
                    Text("Inspect")
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.fgSecondary)
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .background(palette.subtleFill, in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    let childHostId = store.hostIdForManagedChild(child.agentId) ?? store.selectedHostId ?? ""
                    guard !childHostId.isEmpty else { return }
                    dismiss()
                    store.selectAgent(hostId: childHostId, agentId: child.agentId)
                } label: {
                    Text("Open")
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.primary)
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .background(palette.subtleFill, in: Capsule())
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: OrbitSpacing.sm) {
                let childHostId = store.hostIdForManagedChild(child.agentId)
                if child.isForegroundRunning || child.isAwaitingPermission {
                    Button {
                        store.interruptAgent(agentId: child.agentId, hostId: childHostId)
                    } label: {
                        Label(OrbitL10n.tr("Stop"), systemImage: "stop.circle")
                            .font(OrbitTypography.meta(.semibold))
                            .foregroundStyle(palette.warning)
                            .frame(minHeight: 34)
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    store.detachAgent(child.agentId, hostId: childHostId)
                } label: {
                    Label("Detach", systemImage: "arrow.up.right.square")
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.fgSecondary)
                        .frame(minHeight: 34)
                }
                .buttonStyle(.plain)

                Spacer()

                Button {
                    store.archiveManagedSubagent(child.agentId)
                } label: {
                    Label("Archive", systemImage: "archivebox")
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.danger)
                        .frame(minHeight: 34)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(OrbitSpacing.md)
        .background(palette.elevated)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(child.isAwaitingPermission ? palette.warning.opacity(0.4) : palette.hairline, lineWidth: 0.5)
        )
    }

    private func nativeSubagentCard(_ sub: FfiProviderSubagentDescriptor) -> some View {
        let nativeDotColor: Color? = {
            switch sub.status {
            case .running: return parentInFlight ? palette.direct : nil
            case .completed: return palette.direct
            case .failed: return palette.danger
            case .canceled: return nil
            }
        }()

        let openInspector: () -> Void = {
            store.hapticLight()
            guard let hostId = store.selectedHostId, !hostId.isEmpty else { return }
            store.subagentInspectorTarget = OrbitSubagentInspectorTarget(
                hostId: hostId,
                parentHostId: hostId,
                parentAgentId: sub.parentAgentId,
                providerSubagentId: sub.subagentId,
                title: sub.title.isEmpty ? sub.subagentId : sub.title,
                fallbackPrompt: OrbitSubagentDisplayLogic.sanitizedProviderFallbackPrompt(sub.subtitle)
            )
        }

        return VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack(spacing: OrbitSpacing.sm) {
                Button(action: openInspector) {
                    HStack(spacing: OrbitSpacing.sm) {
                        OrbitSubagentAvatarView(
                            seed: sub.subagentId,
                            size: 26,
                            assetOverride: avatarAssignments[sub.subagentId],
                            statusDotColor: nativeDotColor
                        )

                        VStack(alignment: .leading, spacing: 2) {
                            Text(sub.title.isEmpty ? sub.subagentId : sub.title)
                                .font(OrbitTypography.subhead(.semibold))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)

                            if let subtitle = sub.subtitle, !subtitle.isEmpty {
                                Text(subtitle)
                                    .font(OrbitTypography.meta(.regular))
                                    .foregroundStyle(palette.fgMuted)
                                    .lineLimit(1)
                            }
                        }

                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button(action: openInspector) {
                    Text(OrbitL10n.tr("Inspect"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.fgSecondary)
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .background(palette.subtleFill, in: Capsule())
                }
                .buttonStyle(.plain)

                if store.isActiveAgentTurnBusy && sub.status == .running {
                    Button {
                        store.interruptActiveAgent()
                    } label: {
                        Label(OrbitL10n.tr("Stop"), systemImage: "stop.circle")
                            .font(OrbitTypography.meta(.semibold))
                            .foregroundStyle(palette.warning)
                            .padding(.horizontal, 8)
                            .frame(height: 28)
                            .background(palette.warning.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Stop Running Subagent")
                } else {
                    Button {
                        store.archiveNativeSubagent(sub.subagentId)
                    } label: {
                        Image(systemName: "archivebox")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: 28, height: 28)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Archive Native Subagent")
                }
            }
        }
        .padding(OrbitSpacing.md)
        .background(palette.elevated)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
    }

    @ViewBuilder
    private func statusBadge(_ status: FfiProviderSubagentStatus) -> some View {
        switch status {
        case .running:
            if store.isActiveAgentTurnBusy {
                OrbitSpinnerRingView(color: palette.primary, size: 12.5)
            } else {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(palette.fgMuted)
            }
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 13))
                .foregroundStyle(palette.direct)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13))
                .foregroundStyle(palette.danger)
        case .canceled:
            Image(systemName: "minus.circle")
                .font(.system(size: 13))
                .foregroundStyle(palette.fgMuted)
        }
    }
}

