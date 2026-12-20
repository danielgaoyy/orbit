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

private func compactRemoteHostLabel(
    childHostId: String?,
    parentHostId: String?,
    hosts: [FfiHostCard]
) -> String? {
    let cleanChild = childHostId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let cleanParent = parentHostId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard !cleanChild.isEmpty, !cleanParent.isEmpty, cleanChild != cleanParent else { return nil }
    if let host = hosts.first(where: { $0.hostId == cleanChild }) {
        return OrbitFormatters.compactHostLabel(for: host, in: hosts)
    }
    return OrbitFormatters.compactHostLabel(hostId: cleanChild, displayName: "", in: hosts)
}

private struct SubagentLineageStep: Identifiable, Equatable {
    let hostId: String
    let agentId: String
    let title: String

    var id: String { "\(hostId)::\(agentId)" }
}

private struct SubagentPillPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.68 : 1.0)
            .scaleEffect(!reduceMotion && configuration.isPressed ? 0.97 : 1.0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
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

    var requestId: String? {
        switch self {
        case let .permission(item):
            if case let .permissionRequest(_, rid, _, _, _, _, _, _, _, _, _) = item { return rid }
            return nil
        case let .question(item):
            if case let .questionRequest(_, rid, _, _, _) = item { return rid }
            return nil
        case let .planApproval(plan):
            return plan.requestId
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

/// Approval banner surfaced whenever managed subagents are waiting for permission.
struct SubagentApprovalBanner: View {
    @ObservedObject var store: OrbitIosStore
    @Environment(\.orbitPalette) private var palette

    var body: some View {
        let pendingChildren = store.isDraftNewSession ? [] : store.activePendingSubagentApprovals
        if !pendingChildren.isEmpty {
            let childAvatars = OrbitSubagentAvatarRoster.assign(seeds: pendingChildren.map(\.agentId))
            let hostIdByChildId = Dictionary(
                store.activeManagedSubagentsWithHost.map { ($0.agent.agentId, $0.hostId) },
                uniquingKeysWith: { first, _ in first }
            )
            let parentHostId = store.selectedHostId
            let hosts = store.hosts
            VStack(spacing: 6) {
                ForEach(pendingChildren, id: \.agentId) { child in
                    let childHostId = hostIdByChildId[child.agentId] ?? parentHostId ?? ""
                    let displayTitle = child.title.isEmpty
                        ? OrbitL10n.tr("Subagent awaiting approval")
                        : child.title
                    let remoteHost = compactRemoteHostLabel(
                        childHostId: childHostId,
                        parentHostId: parentHostId,
                        hosts: hosts
                    )
                    HStack(spacing: OrbitSpacing.xs) {
                        CachedSubagentAvatarView(
                            seed: child.agentId,
                            size: 28,
                            assetOverride: childAvatars[child.agentId],
                            statusDotColor: palette.warning
                        )

                        VStack(alignment: .leading, spacing: 1) {
                            Text(displayTitle)
                                .font(OrbitTypography.meta(.semibold))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)
                            HStack(spacing: 4) {
                                Text(OrbitL10n.fmt("%@ · Needs permission", child.providerLabel))
                                    .font(.system(size: 11, weight: .regular))
                                    .foregroundStyle(palette.warning)
                                    .lineLimit(1)
                                if let remoteHost {
                                    Text("·")
                                        .font(.system(size: 11, weight: .regular))
                                        .foregroundStyle(palette.fgMuted)
                                        .accessibilityHidden(true)
                                    Text(remoteHost)
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(palette.fgMuted)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }
                        }
                        .padding(.leading, 4)
                        .accessibilityElement(children: .combine)

                        Spacer(minLength: 4)

                        Button {
                            guard !childHostId.isEmpty else { return }
                            store.hapticLight()
                            store.subagentInspectorTarget = OrbitSubagentInspectorTarget(
                                hostId: childHostId,
                                parentHostId: parentHostId,
                                parentAgentId: store.selectedAgentId ?? "",
                                childAgentId: child.agentId,
                                title: child.title.isEmpty ? OrbitL10n.tr("Subagent") : child.title
                            )
                        } label: {
                            Text(OrbitL10n.tr("Inspect"))
                                .font(OrbitTypography.meta(.semibold))
                                .foregroundStyle(palette.fgPrimary)
                                .padding(.horizontal, 10)
                                .frame(minHeight: 28)
                                .background(palette.subtleFill, in: Capsule())
                                .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(SubagentPillPressStyle())
                        .accessibilityLabel(OrbitL10n.tr("Inspect"))
                        .accessibilityHint(displayTitle)

                        Button {
                            guard !childHostId.isEmpty else { return }
                            store.hapticLight()
                            store.selectAgent(hostId: childHostId, agentId: child.agentId)
                        } label: {
                            Text(OrbitL10n.tr("Open"))
                                .font(OrbitTypography.meta(.semibold))
                                .foregroundStyle(palette.warning)
                                .padding(.horizontal, 10)
                                .frame(minHeight: 28)
                                .background(palette.warning.opacity(0.14), in: Capsule())
                                .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(SubagentPillPressStyle())
                        .accessibilityLabel(OrbitL10n.tr("Open"))
                        .accessibilityHint(displayTitle)
                    }
                    .padding(.leading, OrbitSpacing.md)
                    .padding(.trailing, OrbitSpacing.sm)
                    .padding(.vertical, 4)
                    .background(palette.warning.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(palette.warning.opacity(0.35), lineWidth: 0.5)
                    )
                }
            }
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(.vertical, 4)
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
    @State private var activeTargetId: String = ""
    @State private var submitTask: Task<Void, Never>? = nil

    var body: some View {
        let trimmed = steerText.trimmingCharacters(in: .whitespacesAndNewlines)
        let canSend = !trimmed.isEmpty && !isSending
        HStack(alignment: .bottom, spacing: OrbitSpacing.xs) {
            TextField(OrbitL10n.tr("Message or steer subagent…"), text: $steerText, axis: .vertical)
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(1...4)
                .padding(.horizontal, OrbitSpacing.md)
                .padding(.vertical, 8)
                .frame(minHeight: 36)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )
                .padding(.vertical, 4)

            Button {
                submit()
            } label: {
                Text(OrbitL10n.tr("Send"))
                    .font(OrbitTypography.meta(.semibold))
                    .foregroundStyle(canSend ? palette.onPrimary : palette.fgMuted)
                    .padding(.horizontal, 14)
                    .frame(minHeight: 36)
                    .background(
                        canSend ? palette.primary : palette.subtleFill,
                        in: Capsule()
                    )
                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(SubagentPillPressStyle())
            .disabled(!canSend)
            .accessibilityLabel(OrbitL10n.tr("Send"))
        }
        .padding(.horizontal, OrbitSpacing.md)
        .padding(.vertical, 4)
        .background(palette.canvas)
        .onAppear {
            activeTargetId = targetId
        }
        .onDisappear {
            submitTask?.cancel()
            submitTask = nil
            isSending = false
        }
        .onChange(of: targetId) { _, nextTargetId in
            submitTask?.cancel()
            submitTask = nil
            activeTargetId = nextTargetId
            steerText = ""
            isSending = false
        }
        .onChange(of: pendingQuoteText) { _, nextQuote in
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
        let submittedTargetId = targetId
        let submittedHostId = hostId
        let submittedChildId = childId
        let behavior: FfiActiveTurnBehavior = isForegroundRunning ? .steer : .queue
        activeTargetId = submittedTargetId
        isSending = true
        steerText = ""
        store.hapticLight()
        submitTask?.cancel()
        submitTask = Task { @MainActor in
            let outcome = await store.sendPromptWithBehavior(
                hostId: submittedHostId,
                agentId: submittedChildId,
                prompt: clean,
                behavior: behavior
            )
            guard !Task.isCancelled, activeTargetId == submittedTargetId else { return }
            submitTask = nil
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

    @Environment(\.dismiss) private var dismiss
    @Environment(\.orbitPalette) private var palette
    @State private var paneDockMetrics = OrbitStageDockMetrics()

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
    @State private var permissionReleaseTasks: [String: Task<Void, Never>] = [:]
    @State private var activeInspectorTargetId: String = ""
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

    private var isProviderSubagent: Bool {
        target.childAgentId == nil && target.providerSubagentId != nil
    }

    private var effectiveParentAgentId: String? {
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

    private var effectiveParentHostId: String? {
        if let raw = managedChild?.parentHostId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            return raw
        }
        let fallback = target.resolvedParentHostId.trimmingCharacters(in: .whitespacesAndNewlines)
        return fallback.isEmpty ? nil : fallback
    }

    private var resolvedParentDisplayTitle: String? {
        StageTurnActions.resolveDirectiveSourceTitle(
            store: store,
            hostId: effectiveParentHostId,
            agentId: effectiveParentAgentId,
            explicitTitle: nil
        )
    }

    private var delegatedPromptContext: StageDelegatedPromptContext {
        StageDelegatedPromptContext(
            isProviderSubagent: isProviderSubagent,
            parentHostId: effectiveParentHostId,
            parentAgentId: effectiveParentAgentId,
            parentTitle: resolvedParentDisplayTitle
        )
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

    private var isManagedFailed: Bool {
        guard let child = managedChild else { return false }
        let lower = child.statusLabel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.contains("error") || lower.contains("fail")
    }

    private var isManagedStopped: Bool {
        guard let child = managedChild else { return false }
        let lower = child.statusLabel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower == "closed" || lower.contains("stopped") || lower.contains("cancel")
    }

    private var statusText: String {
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

    private var statusDotColor: Color? {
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

    private var statusLabelColor: Color {
        if managedChild?.isAwaitingPermission == true { return palette.warning }
        if isManagedFailed || providerDescriptor?.status == .failed { return palette.danger }
        if isForegroundRunning { return palette.fgSecondary }
        return palette.fgMuted
    }

    private var runtimeDisplayParts: (primary: String, effort: String) {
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

    private var remoteHostLabel: String? {
        guard target.childAgentId != nil else { return nil }
        return compactRemoteHostLabel(
            childHostId: target.hostId,
            parentHostId: target.resolvedParentHostId,
            hosts: store.hosts
        )
    }

    private var ancestorLineage: [SubagentLineageStep] {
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

    private func buildScopedDecisionQueue(
        source: (hostId: String, agentId: String, stage: FfiAgentStage)?
    ) -> [ScopedSubagentDecisionEntry] {
        guard let source else { return [] }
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
                            .frame(width: 32, height: 32)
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
                                .frame(width: 32, height: 32)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(OrbitL10n.tr("Close Subagent"))
                    }
                }
                .padding(.horizontal, OrbitSpacing.md)
                .padding(.vertical, 6)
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

    private func closeInspector() {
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
                                .font(.system(size: 8.5, weight: .semibold))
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
                    .font(.system(size: 11.5, weight: .medium))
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
                        .font(.system(size: 9.5, weight: .medium))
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
                    .font(.system(size: 10.5, weight: .medium))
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

    private func planReviewCard(
        plan: OrbitParsedPlanApproval,
        hostId: String,
        agentId: String,
        queuePosition: Int,
        totalQueued: Int
    ) -> some View {
        let capturedTargetId = target.id
        return PlanReviewCardView(
            store: store,
            plan: plan,
            queuePosition: queuePosition,
            totalQueued: totalQueued,
            isSubmitting: submittingRequestIds.contains(plan.requestId),
            scopedCwd: effectiveCwd,
            scopedMode: store.detail(forHostId: hostId)?.agents.first(where: { $0.agentId == agentId })?.mode,
            onStepQueue: { delta in stepDecisionQueue(delta: delta, total: totalQueued) },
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
                ) { ok, errMsg in
                    guard activeInspectorTargetId == capturedTargetId else { return }
                    submittingRequestIds.remove(plan.requestId)
                    if !ok, let errMsg, !errMsg.isEmpty {
                        let humanized = OrbitErrorFormatter.humanize(errMsg)
                        if store.toastMessage != humanized {
                            store.showToast(humanized, isWarning: true)
                        }
                    }
                }
            }
        )
    }

    @ViewBuilder
    private func scopedDecisionDock(
        hostId: String,
        agentId: String,
        queue: [ScopedSubagentDecisionEntry]
    ) -> some View {
        let idx = min(max(0, focusedDecisionIndex), max(0, queue.count - 1))
        let total = queue.count
        if !queue.isEmpty {
            let entry = queue[idx]
            let capturedTargetId = target.id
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
                    planReviewCard(
                        plan: parsed,
                        hostId: hostId,
                        agentId: agentId,
                        queuePosition: idx + 1,
                        totalQueued: total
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
                            planReviewCard(
                                plan: parsedPlan,
                                hostId: hostId,
                                agentId: agentId,
                                queuePosition: idx + 1,
                                totalQueued: total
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
                                    permissionReleaseTasks[requestId]?.cancel()
                                    permissionReleaseTasks[requestId] = Task { @MainActor in
                                        try? await Task.sleep(nanoseconds: 3_000_000_000)
                                        guard !Task.isCancelled, activeInspectorTargetId == capturedTargetId else { return }
                                        permissionReleaseTasks.removeValue(forKey: requestId)
                                        submittingRequestIds.remove(requestId)
                                    }
                                    store.resolvePermission(
                                        hostId: hostId,
                                        agentId: agentId,
                                        requestId: requestId,
                                        decision: decision
                                    ) { ok, errMsg in
                                        guard activeInspectorTargetId == capturedTargetId else { return }
                                        if !ok || (errMsg?.isEmpty == false) {
                                            permissionReleaseTasks.removeValue(forKey: requestId)?.cancel()
                                            submittingRequestIds.remove(requestId)
                                            if let errMsg, !errMsg.isEmpty {
                                                store.showToast(OrbitErrorFormatter.humanize(errMsg), isWarning: true)
                                            }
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
                                        store.showToast(OrbitErrorFormatter.humanize(errMsg), isWarning: true)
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
        for task in permissionReleaseTasks.values {
            task.cancel()
        }
        permissionReleaseTasks.removeAll()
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
        if activeInspectorTargetId.isEmpty {
            activeInspectorTargetId = capturedTargetId
        }
        reloadTask = Task { @MainActor in
            if !immediate {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            guard !Task.isCancelled, activeInspectorTargetId == capturedTargetId else { return }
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
            guard !Task.isCancelled, activeInspectorTargetId == capturedTargetId else { return }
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
            guard !Task.isCancelled, activeInspectorTargetId == capturedTargetId else { return }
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
            guard !Task.isCancelled, activeInspectorTargetId == capturedTargetId else { return }
            if isForegroundRunning
                && !(target.resolvedParentHostId == store.selectedHostId && target.parentAgentId == store.selectedAgentId) {
                let pStage = await store.loadScopedAgentStage(
                    hostId: target.resolvedParentHostId,
                    agentId: target.parentAgentId,
                    subscribe: false
                )
                guard !Task.isCancelled, activeInspectorTargetId == capturedTargetId else { return }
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

    var body: some View {
        let isDraft = store.isDraftNewSession
        let managed = isDraft ? [] : store.visibleManagedSubagents
        let native = isDraft ? [] : store.visibleProviderSubagents
        let totalCount = managed.count + native.count

        if totalCount > 0 {
            let parentInFlight = store.isActiveAgentTurnBusy || store.activeAgent?.isSessionInFlight == true
            let awaitingCount = managed.reduce(0) { $0 + ($1.isAwaitingPermission ? 1 : 0) }
            let runningCount = managed.reduce(0) { $0 + ($1.isSessionInFlight && !$1.isAwaitingPermission ? 1 : 0) }
                + (parentInFlight ? native.reduce(0) { $0 + ($1.status == .running ? 1 : 0) } : 0)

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
                                .accessibilityHidden(true)
                        } else if runningCount > 0 {
                            OrbitSpinnerRingView(color: palette.primary, size: 11.5)
                                .accessibilityHidden(true)
                        } else {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(palette.fgSecondary)
                                .accessibilityHidden(true)
                        }

                        Text(OrbitL10n.fmt("Subagents · %d", totalCount))
                            .font(OrbitTypography.meta(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(palette.fgPrimary)

                        if awaitingCount > 0 {
                            Text(OrbitL10n.fmt("%d waiting", awaitingCount))
                                .font(.system(size: 11, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(palette.warning)
                        } else if runningCount > 0 {
                            Text(OrbitL10n.fmt("%d running", runningCount))
                                .font(.system(size: 11, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(palette.fgSecondary)
                        }

                        Image(systemName: "chevron.up")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                            .accessibilityHidden(true)
                    }
                    .padding(.horizontal, 12)
                    .frame(minHeight: 32)
                    .orbitGlassSurface(
                        in: Capsule(),
                        tint: awaitingCount > 0 ? palette.warning.opacity(0.08) : nil,
                        interactive: true,
                        fallbackFill: palette.elevated,
                        fallbackBorder: awaitingCount > 0 ? palette.warning.opacity(0.45) : palette.hairline,
                        fallbackShadowOpacity: 0.08
                    )
                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)

                Spacer()
            }
            .padding(.horizontal, OrbitSpacing.lg)
        }
    }
}

struct SubagentsListSheet: View {
    @ObservedObject var store: OrbitIosStore

    @Environment(\.dismiss) private var dismiss
    @Environment(\.orbitPalette) private var palette

    private func buildAvatarAssignments(
        managed: [FfiAgentCard],
        native: [FfiProviderSubagentDescriptor]
    ) -> [String: OrbitSubagentAvatarAsset] {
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

    var body: some View {
        let managed = store.visibleManagedSubagents
        let native = store.visibleProviderSubagents
        let parentInFlight = store.isActiveAgentTurnBusy || store.activeAgent?.isSessionInFlight == true
        let hasFinished = managed.contains { !$0.isSessionInFlight && !$0.isAwaitingPermission }
            || native.contains { !(parentInFlight && $0.status == .running) }
        let avatars: [String: OrbitSubagentAvatarAsset] = (managed.isEmpty && native.isEmpty)
            ? [:]
            : buildAvatarAssignments(managed: managed, native: native)
        let hostIdByChildId: [String: String] = managed.isEmpty
            ? [:]
            : Dictionary(
                store.activeManagedSubagentsWithHost.map { ($0.agent.agentId, $0.hostId) },
                uniquingKeysWith: { first, _ in first }
            )
        let parentHostId = store.selectedHostId
        let hosts = store.hosts

        NavigationStack {
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: OrbitSpacing.lg) {
                    if managed.isEmpty && native.isEmpty {
                        if #available(iOS 17.0, *) {
                            ContentUnavailableView(
                                OrbitL10n.tr("No active subagents"),
                                systemImage: "arrow.triangle.branch"
                            )
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 40)
                        } else {
                            VStack(spacing: OrbitSpacing.sm) {
                                Image(systemName: "arrow.triangle.branch")
                                    .font(.system(size: 24, weight: .medium))
                                    .foregroundStyle(palette.fgMuted)
                                    .accessibilityHidden(true)
                                Text(OrbitL10n.tr("No active subagents"))
                                    .font(OrbitTypography.subhead(.medium))
                                    .foregroundStyle(palette.fgSecondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 40)
                        }
                    } else {
                        if !managed.isEmpty {
                            sectionBlock(title: OrbitL10n.fmt("Orbit Managed Subagents (%d)", managed.count)) {
                                ForEach(managed, id: \.agentId) { child in
                                    let childHostId = hostIdByChildId[child.agentId] ?? parentHostId
                                    let remoteHost = compactRemoteHostLabel(
                                        childHostId: childHostId,
                                        parentHostId: parentHostId,
                                        hosts: hosts
                                    )
                                    managedSubagentCard(
                                        child,
                                        avatar: avatars[child.agentId],
                                        childHostId: childHostId,
                                        parentHostId: parentHostId,
                                        remoteHost: remoteHost
                                    )
                                }
                            }
                        }

                        if !native.isEmpty {
                            sectionBlock(title: OrbitL10n.fmt("Provider Native Subagents (%d)", native.count)) {
                                ForEach(native, id: \.subagentId) { sub in
                                    nativeSubagentCard(
                                        sub,
                                        avatar: avatars[sub.subagentId],
                                        parentInFlight: parentInFlight
                                    )
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, OrbitSpacing.lg)
                .padding(.vertical, OrbitSpacing.md)
            }
            .orbitSoftScrollEdgeEffect()
            .background(palette.groupedCanvas.ignoresSafeArea())
            .navigationTitle(OrbitL10n.tr("Subagents"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if hasFinished {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(OrbitL10n.tr("Archive Finished")) {
                            store.hapticLight()
                            store.archiveFinishedSubagents()
                        }
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.fgSecondary)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(OrbitL10n.tr("Done")) { dismiss() }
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
                .monospacedDigit()
                .foregroundStyle(palette.fgMuted)
                .padding(.horizontal, 4)

            LazyVStack(spacing: OrbitSpacing.sm) {
                content()
            }
        }
    }

    private func managedSubagentCard(
        _ child: FfiAgentCard,
        avatar: OrbitSubagentAvatarAsset?,
        childHostId: String?,
        parentHostId: String?,
        remoteHost: String?
    ) -> some View {
        let dotColor: Color? = {
            if child.isAwaitingPermission { return palette.warning }
            if child.isSessionInFlight { return palette.direct }
            return nil
        }()
        let displayTitle = child.title.isEmpty ? OrbitL10n.tr("Subagent") : child.title
        let statusText = child.statusLabel.isEmpty
            ? (child.isAwaitingPermission
                ? OrbitL10n.tr("Needs permission")
                : (child.isSessionInFlight ? OrbitL10n.tr("Running") : OrbitL10n.tr("Idle")))
            : OrbitFormatters.localizedStatusLabel(child.statusLabel)

        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: OrbitSpacing.xs) {
                CachedSubagentAvatarView(
                    seed: child.agentId,
                    size: 28,
                    assetOverride: avatar,
                    statusDotColor: dotColor
                )

                VStack(alignment: .leading, spacing: 2) {
                    Text(displayTitle)
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)

                    HStack(spacing: 4) {
                        Text("\(child.providerLabel) · \(statusText)")
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(child.isAwaitingPermission ? palette.warning : palette.fgMuted)
                            .lineLimit(1)

                        if let remoteHost {
                            Text("·")
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .accessibilityHidden(true)
                            Text(remoteHost)
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }
                .padding(.leading, 4)
                .accessibilityElement(children: .combine)

                Spacer(minLength: 4)

                Button {
                    let resolvedHost = childHostId ?? ""
                    guard !resolvedHost.isEmpty else { return }
                    store.hapticLight()
                    if store.canShowInlineDiffInspector {
                        dismiss()
                    }
                    store.subagentInspectorTarget = OrbitSubagentInspectorTarget(
                        hostId: resolvedHost,
                        parentHostId: parentHostId,
                        parentAgentId: store.selectedAgentId ?? "",
                        childAgentId: child.agentId,
                        title: displayTitle
                    )
                } label: {
                    Text(OrbitL10n.tr("Inspect"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.fgSecondary)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 28)
                        .background(palette.subtleFill, in: Capsule())
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(SubagentPillPressStyle())
                .accessibilityLabel(OrbitL10n.tr("Inspect"))
                .accessibilityHint(displayTitle)

                Button {
                    let resolvedHost = childHostId ?? ""
                    guard !resolvedHost.isEmpty else { return }
                    store.hapticLight()
                    dismiss()
                    store.selectAgent(hostId: resolvedHost, agentId: child.agentId)
                } label: {
                    Text(OrbitL10n.tr("Open"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.primary)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 28)
                        .background(palette.subtleFill, in: Capsule())
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(SubagentPillPressStyle())
                .accessibilityLabel(OrbitL10n.tr("Open"))
                .accessibilityHint(displayTitle)
            }

            HStack(spacing: OrbitSpacing.md) {
                if child.isForegroundRunning || child.isAwaitingPermission {
                    Button {
                        store.hapticLight()
                        store.interruptAgent(agentId: child.agentId, hostId: childHostId)
                    } label: {
                        Label(OrbitL10n.tr("Stop"), systemImage: "stop.circle")
                            .font(OrbitTypography.meta(.semibold))
                            .foregroundStyle(palette.warning)
                            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(SubagentPillPressStyle())
                    .accessibilityHint(displayTitle)
                }

                Button {
                    store.hapticLight()
                    store.detachAgent(child.agentId, hostId: childHostId)
                } label: {
                    Label(OrbitL10n.tr("Detach"), systemImage: "arrow.up.right.square")
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.fgSecondary)
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(SubagentPillPressStyle())
                .accessibilityHint(displayTitle)

                Spacer()

                Button {
                    store.hapticLight()
                    store.archiveManagedSubagent(
                        child.agentId,
                        childHostId: childHostId,
                        parentHostId: store.selectedHostId
                    )
                } label: {
                    Label(OrbitL10n.tr("Archive"), systemImage: "archivebox")
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.danger)
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(SubagentPillPressStyle())
                .accessibilityHint(displayTitle)
            }
        }
        .padding(.horizontal, OrbitSpacing.md)
        .padding(.vertical, OrbitSpacing.xs)
        .background(palette.elevated)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(child.isAwaitingPermission ? palette.warning.opacity(0.4) : palette.hairline, lineWidth: 0.5)
        )
    }

    private func nativeSubagentCard(
        _ sub: FfiProviderSubagentDescriptor,
        avatar: OrbitSubagentAvatarAsset?,
        parentInFlight: Bool
    ) -> some View {
        let nativeDotColor: Color? = {
            switch sub.status {
            case .running: return parentInFlight ? palette.direct : nil
            case .completed: return palette.direct
            case .failed: return palette.danger
            case .canceled: return nil
            }
        }()
        let nativeStatusLabel: String = {
            switch sub.status {
            case .running: return parentInFlight ? OrbitL10n.tr("Running") : OrbitL10n.tr("Completed")
            case .completed: return OrbitL10n.tr("Completed")
            case .failed: return OrbitL10n.tr("Failed")
            case .canceled: return OrbitL10n.tr("Canceled")
            }
        }()
        let displayTitle = sub.title.isEmpty ? sub.subagentId : sub.title

        let openInspector: () -> Void = {
            store.hapticLight()
            guard let hostId = store.selectedHostId, !hostId.isEmpty else { return }
            if store.canShowInlineDiffInspector {
                dismiss()
            }
            store.subagentInspectorTarget = OrbitSubagentInspectorTarget(
                hostId: hostId,
                parentHostId: hostId,
                parentAgentId: sub.parentAgentId,
                providerSubagentId: sub.subagentId,
                title: displayTitle,
                fallbackPrompt: OrbitSubagentDisplayLogic.sanitizedProviderFallbackPrompt(sub.subtitle)
            )
        }

        return HStack(spacing: OrbitSpacing.xs) {
            Button(action: openInspector) {
                HStack(spacing: OrbitSpacing.sm) {
                    CachedSubagentAvatarView(
                        seed: sub.subagentId,
                        size: 28,
                        assetOverride: avatar,
                        statusDotColor: nativeDotColor
                    )

                    VStack(alignment: .leading, spacing: 2) {
                        Text(displayTitle)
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
                .frame(minHeight: OrbitSpacing.hitTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(SubagentPillPressStyle())
            .accessibilityElement(children: .combine)
            .accessibilityValue(nativeStatusLabel)

            Button(action: openInspector) {
                Text(OrbitL10n.tr("Inspect"))
                    .font(OrbitTypography.meta(.semibold))
                    .foregroundStyle(palette.fgSecondary)
                    .padding(.horizontal, 10)
                    .frame(minHeight: 28)
                    .background(palette.subtleFill, in: Capsule())
                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(SubagentPillPressStyle())
            .accessibilityLabel(OrbitL10n.tr("Inspect"))
            .accessibilityHint(displayTitle)

            if parentInFlight && sub.status == .running {
                Button {
                    store.hapticLight()
                    store.interruptActiveAgent()
                } label: {
                    Label(OrbitL10n.tr("Stop"), systemImage: "stop.circle")
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.warning)
                        .padding(.horizontal, 8)
                        .frame(minHeight: 28)
                        .background(palette.warning.opacity(0.12), in: Capsule())
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(SubagentPillPressStyle())
                .accessibilityLabel(OrbitL10n.tr("Stop Running Subagent"))
                .accessibilityHint(displayTitle)
            } else {
                Button {
                    store.hapticLight()
                    store.archiveNativeSubagent(sub.subagentId)
                } label: {
                    Image(systemName: "archivebox")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 28, height: 28)
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(SubagentPillPressStyle())
                .accessibilityLabel(OrbitL10n.tr("Archive Native Subagent"))
                .accessibilityHint(displayTitle)
            }
        }
        .padding(.leading, OrbitSpacing.md)
        .padding(.trailing, OrbitSpacing.sm)
        .padding(.vertical, OrbitSpacing.sm)
        .background(palette.elevated)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
    }
}

