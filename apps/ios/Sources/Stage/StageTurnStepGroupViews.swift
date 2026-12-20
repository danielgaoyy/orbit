import SwiftUI

// MARK: - Step Group Disclosure & Live Segments

/// Shared geometry tokens for collapsed/expanded step disclosures and vertical trace rails,
/// keeping uniform row pitch across interactive and non-interactive steps (aligned with Desktop & HarmonyOS).
enum OrbitStepRailMetrics {
    static let iconSlotWidth: CGFloat = 16
    static let iconTextSpacing: CGFloat = 8
    static let headerRowMinHeight: CGFloat = 32
    static let headerRowVerticalPadding: CGFloat = 4
    static let childRowMinHeight: CGFloat = 30
    static let childRowVerticalPadding: CGFloat = 3
    static let childRowSpacing: CGFloat = 2
    /// Hairline sits centered inside the 16pt slot (x = 8pt); child icons start at x = 20pt (12pt gap).
    static let railLeadingInset: CGFloat = 20
    static let railTopPadding: CGFloat = 2
    static let railBottomPadding: CGFloat = 2
    static let railHairlineVerticalInset: CGFloat = 6
    static let detailTopPadding: CGFloat = 3
    static let detailBottomPadding: CGFloat = 6
    static let embeddedCardVerticalPadding: CGFloat = 4
}

struct StepSummaryDisclosureButton: View, Equatable {
    let label: String
    var durationBadge: String? = nil
    let unrecoveredFailureCount: UInt32
    let labelIncludesFailure: Bool
    let isExpanded: Bool
    let showInlineDiffStat: Bool
    let additions: UInt32
    let deletions: UInt32
    let isLiveRunning: Bool
    var isThoughtOnly: Bool = false
    let action: () -> Void

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static func == (lhs: StepSummaryDisclosureButton, rhs: StepSummaryDisclosureButton) -> Bool {
        lhs.label == rhs.label
            && lhs.durationBadge == rhs.durationBadge
            && lhs.unrecoveredFailureCount == rhs.unrecoveredFailureCount
            && lhs.labelIncludesFailure == rhs.labelIncludesFailure
            && lhs.isExpanded == rhs.isExpanded
            && lhs.showInlineDiffStat == rhs.showInlineDiffStat
            && lhs.additions == rhs.additions
            && lhs.deletions == rhs.deletions
            && lhs.isLiveRunning == rhs.isLiveRunning
            && lhs.isThoughtOnly == rhs.isThoughtOnly
    }

    private var showsLeadingSlot: Bool {
        isLiveRunning || unrecoveredFailureCount > 0 || isThoughtOnly
    }

    private var accessibilitySummary: String {
        var parts = [label]
        if unrecoveredFailureCount > 0 && !labelIncludesFailure {
            parts.append(OrbitL10n.fmt("%d failed", Int(unrecoveredFailureCount)))
        }
        if let dur = durationBadge, !dur.isEmpty {
            parts.append(dur)
        }
        if showInlineDiffStat && (additions > 0 || deletions > 0) {
            if additions > 0 { parts.append("+\(additions)") }
            if deletions > 0 { parts.append("-\(deletions)") }
        }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: showsLeadingSlot ? 8 : 6) {
                if showsLeadingSlot {
                    Group {
                        if isLiveRunning {
                            OrbitPulsingSymbolView(
                                systemName: OrbitStageParityLogic.thinkingSymbol,
                                isActive: true,
                                color: palette.fgSecondary
                            )
                        } else if unrecoveredFailureCount > 0 {
                            Image(systemName: OrbitStageParityLogic.failureSymbol)
                                .font(OrbitTypography.iconSmall)
                                .foregroundStyle(palette.danger)
                        } else {
                            Image(systemName: OrbitStageParityLogic.thinkingSymbol)
                                .font(OrbitTypography.iconSmall)
                                .foregroundStyle(palette.fgMuted)
                        }
                    }
                    .frame(width: 16, alignment: .center)
                    .accessibilityHidden(true)
                }

                Text(label)
                    .font(OrbitTypography.subhead(.regular))
                    .foregroundStyle(labelIncludesFailure ? palette.danger : palette.fgSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .monospacedDigit()

                if unrecoveredFailureCount > 0 && !labelIncludesFailure {
                    Text("· \(OrbitL10n.fmt("%d failed", Int(unrecoveredFailureCount)))")
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.danger)
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(1)
                }

                if let dur = durationBadge, !dur.isEmpty {
                    Text("· \(dur)")
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(1)
                }

                if showInlineDiffStat && (additions > 0 || deletions > 0) {
                    HStack(spacing: 4) {
                        if additions > 0 {
                            Text("+\(additions)")
                                .font(OrbitTypography.code(.regular))
                                .foregroundStyle(palette.added)
                                .monospacedDigit()
                        }
                        if deletions > 0 {
                            Text("-\(deletions)")
                                .font(OrbitTypography.code(.regular))
                                .foregroundStyle(palette.removed)
                                .monospacedDigit()
                        }
                    }
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(1)
                }

                StepDisclosureChevron(isExpanded: isExpanded, opacity: 0.75)

                Spacer(minLength: 0)
            }
            .padding(.vertical, OrbitStepRailMetrics.headerRowVerticalPadding)
            .frame(minHeight: OrbitSpacing.hitTarget, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilitySummary)
        .accessibilityValue(isExpanded ? OrbitL10n.tr("Expanded") : OrbitL10n.tr("Collapsed"))
    }
}

/// Shared inline disclosure chevron rendered immediately after trace/step label & metadata
/// (Desktop `TraceCollapsibleTrigger` parity; pair with trailing `Spacer(minLength: 0)` to keep full-row hit targets).
struct StepDisclosureChevron: View {
    let isExpanded: Bool
    let opacity: Double

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(palette.fgMuted.opacity(opacity))
            .rotationEffect(.degrees(isExpanded ? 90 : 0))
            .animation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion), value: isExpanded)
            .fixedSize()
            .layoutPriority(1)
            .accessibilityHidden(true)
    }
}

struct LiveStepGroupView: View, Equatable {
    let selectedHostId: String?
    let activeCwd: String
    let expandAllWorkGroupsByDefault: Bool
    let expandFirstStepByDefault: Bool
    let actions: StageTurnActions
    let segmentKey: String
    let items: [FfiTimelineItem]
    let summary: FfiWorkSummaryResult
    let settledLabel: String?
    let settledDurationMs: Int64?
    let labelIncludesDuration: Bool
    let unrecoveredFailureCountOverride: UInt32?
    let fallbackLiveLabel: String
    let fallbackLiveDetail: String?
    let startedAtMs: Int64?
    let latestActivityMs: Int64?
    let isHostOnline: Bool
    let stepDisplayMode: OrbitStepDisplayMode
    let keepOpenForTrailingFailure: Bool
    let isAutoExpandCandidate: Bool
    let isLiveActive: Bool
    let showInlineDiffStat: Bool
    let foldHint: FfiTurnFoldHint?
    var livePendingPermissionIds: Set<String>? = nil
    @Binding var userExpanded: Bool?

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var holdState: OrbitStepAutoCollapseHoldState
    @State private var autoCollapseTask: Task<Void, Never>? = nil

    private struct AutoCollapseSyncToken: Equatable {
        let segmentKey: String
        let stepDisplayMode: OrbitStepDisplayMode
        let isAutoExpandCandidate: Bool
        let userExpanded: Bool?
        let keepOpenForTrailingFailure: Bool
        let isLargeGroup: Bool
    }

    init(
        selectedHostId: String?,
        activeCwd: String = "",
        expandAllWorkGroupsByDefault: Bool,
        expandFirstStepByDefault: Bool,
        actions: StageTurnActions,
        segmentKey: String,
        items: [FfiTimelineItem],
        summary: FfiWorkSummaryResult,
        settledLabel: String? = nil,
        settledDurationMs: Int64? = nil,
        labelIncludesDuration: Bool = false,
        unrecoveredFailureCountOverride: UInt32? = nil,
        fallbackLiveLabel: String,
        fallbackLiveDetail: String? = nil,
        startedAtMs: Int64? = nil,
        latestActivityMs: Int64? = nil,
        isHostOnline: Bool = true,
        stepDisplayMode: OrbitStepDisplayMode = .defaultMode,
        keepOpenForTrailingFailure: Bool = false,
        isAutoExpandCandidate: Bool = false,
        isLiveActive: Bool,
        showInlineDiffStat: Bool,
        foldHint: FfiTurnFoldHint? = nil,
        livePendingPermissionIds: Set<String>? = nil,
        userExpanded: Binding<Bool?>
    ) {
        self.selectedHostId = selectedHostId
        self.activeCwd = activeCwd
        self.expandAllWorkGroupsByDefault = expandAllWorkGroupsByDefault
        self.expandFirstStepByDefault = expandFirstStepByDefault
        self.actions = actions
        self.segmentKey = segmentKey
        self.items = items
        self.summary = summary
        self.settledLabel = settledLabel
        self.settledDurationMs = settledDurationMs
        self.labelIncludesDuration = labelIncludesDuration
        self.unrecoveredFailureCountOverride = unrecoveredFailureCountOverride
        self.fallbackLiveLabel = fallbackLiveLabel
        self.fallbackLiveDetail = fallbackLiveDetail
        self.startedAtMs = startedAtMs
        self.latestActivityMs = latestActivityMs
        self.isHostOnline = isHostOnline
        self.stepDisplayMode = stepDisplayMode
        self.keepOpenForTrailingFailure = keepOpenForTrailingFailure
        self.isAutoExpandCandidate = isAutoExpandCandidate
        self.isLiveActive = isLiveActive
        self.showInlineDiffStat = showInlineDiffStat
        self.foldHint = foldHint
        self.livePendingPermissionIds = livePendingPermissionIds
        self._userExpanded = userExpanded
        self._holdState = State(initialValue: OrbitStepAutoCollapseHoldState(
            scopeKey: segmentKey,
            mode: stepDisplayMode,
            wasCandidate: isAutoExpandCandidate,
            holding: false
        ))
    }

    static func == (lhs: LiveStepGroupView, rhs: LiveStepGroupView) -> Bool {
        lhs.actions === rhs.actions
            && lhs.segmentKey == rhs.segmentKey
            && lhs.selectedHostId == rhs.selectedHostId
            && lhs.activeCwd == rhs.activeCwd
            && lhs.expandAllWorkGroupsByDefault == rhs.expandAllWorkGroupsByDefault
            && lhs.expandFirstStepByDefault == rhs.expandFirstStepByDefault
            && lhs.isLiveActive == rhs.isLiveActive
            && lhs.stepDisplayMode == rhs.stepDisplayMode
            && lhs.keepOpenForTrailingFailure == rhs.keepOpenForTrailingFailure
            && lhs.isAutoExpandCandidate == rhs.isAutoExpandCandidate
            && lhs.userExpanded == rhs.userExpanded
            && lhs.settledLabel == rhs.settledLabel
            && lhs.settledDurationMs == rhs.settledDurationMs
            && lhs.labelIncludesDuration == rhs.labelIncludesDuration
            && lhs.unrecoveredFailureCountOverride == rhs.unrecoveredFailureCountOverride
            && lhs.fallbackLiveLabel == rhs.fallbackLiveLabel
            && lhs.fallbackLiveDetail == rhs.fallbackLiveDetail
            && lhs.startedAtMs == rhs.startedAtMs
            && lhs.latestActivityMs == rhs.latestActivityMs
            && lhs.isHostOnline == rhs.isHostOnline
            && lhs.showInlineDiffStat == rhs.showInlineDiffStat
            && lhs.foldHint == rhs.foldHint
            && lhs.livePendingPermissionIds == rhs.livePendingPermissionIds
            && lhs.items.count == rhs.items.count
            && lhs.summary == rhs.summary
            && lhs.items.last == rhs.items.last
            && lhs.items == rhs.items
    }

    private var syncToken: AutoCollapseSyncToken {
        AutoCollapseSyncToken(
            segmentKey: segmentKey,
            stepDisplayMode: stepDisplayMode,
            isAutoExpandCandidate: isAutoExpandCandidate,
            userExpanded: userExpanded,
            keepOpenForTrailingFailure: keepOpenForTrailingFailure,
            isLargeGroup: items.count > 12
        )
    }

    private func advanceHoldState(for token: AutoCollapseSyncToken) -> OrbitStepAutoCollapseHoldState {
        OrbitStepGroupExpansionLogic.advanceHoldState(
            holdState,
            scopeKey: token.segmentKey,
            mode: token.stepDisplayMode,
            isAutoExpandCandidate: token.isAutoExpandCandidate,
            userExpanded: token.userExpanded,
            keepOpenForTrailingFailure: token.keepOpenForTrailingFailure
        )
    }

    private var effectiveHoldState: OrbitStepAutoCollapseHoldState {
        advanceHoldState(for: syncToken)
    }

    private var forceExpanded: Bool {
        expandAllWorkGroupsByDefault || expandFirstStepByDefault
    }

    private var isExpanded: Bool {
        OrbitStepGroupExpansionLogic.resolveTargetExpanded(
            stepDisplayMode: stepDisplayMode,
            userExpanded: userExpanded,
            keepOpenForTrailingFailure: keepOpenForTrailingFailure,
            isAutoExpandCandidate: isAutoExpandCandidate,
            holdingAutoCollapse: effectiveHoldState.holding,
            forceExpanded: forceExpanded
        )
    }

    private func cancelAutoCollapseTask() {
        autoCollapseTask?.cancel()
        autoCollapseTask = nil
    }

    /// Always consumes the explicit `token` parameter instead of `self.*` because SwiftUI's
    /// iOS 16-compatible 1-arg `onChange(of:perform:)` can invoke a closure capturing the prior
    /// render's `self` value while passing only the fresh `newValue` argument.
    private func syncAutoCollapseState(for token: AutoCollapseSyncToken) {
        let next = advanceHoldState(for: token)
        let scopeOrModeChanged = holdState.scopeKey != next.scopeKey || holdState.mode != next.mode
        if scopeOrModeChanged || !next.holding {
            cancelAutoCollapseTask()
        }
        if holdState != next {
            holdState = next
        }
        if next.holding, autoCollapseTask == nil {
            let expectedScope = next.scopeKey
            let isLargeGroup = token.isLargeGroup
            autoCollapseTask = Task { @MainActor in
                do {
                    try await Task.sleep(nanoseconds: OrbitStepGroupExpansionLogic.autoCollapseDelayNanoseconds)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                autoCollapseTask = nil
                guard holdState.scopeKey == expectedScope, holdState.holding else { return }
                let clearHold = {
                    holdState = OrbitStepAutoCollapseHoldState(
                        scopeKey: holdState.scopeKey,
                        mode: holdState.mode,
                        wasCandidate: holdState.wasCandidate,
                        holding: false
                    )
                }
                if isLargeGroup {
                    clearHold()
                } else {
                    OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                        clearHold()
                    }
                }
            }
        }
    }

    private func toggleManualExpansion() {
        let nextExpanded = !isExpanded
        actions.notifyManualDisclosureToggle(expanding: nextExpanded)
        cancelAutoCollapseTask()
        let resetHold = OrbitStepAutoCollapseHoldState(
            scopeKey: segmentKey,
            mode: stepDisplayMode,
            wasCandidate: isAutoExpandCandidate,
            holding: false
        )
        let applyToggle = {
            if holdState != resetHold {
                holdState = resetHold
            }
            userExpanded = nextExpanded
        }
        if items.count > 12 {
            applyToggle()
        } else {
            OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                applyToggle()
            }
        }
    }

    private var isThoughtOnly: Bool {
        OrbitStageFoldLogic.isThoughtOnlyGroup(items, actionSteps: summary.counts.actionSteps)
    }

    private var effectiveUnrecoveredFailureCount: UInt32 {
        unrecoveredFailureCountOverride ?? OrbitStageFoldLogic.countTrailingUnrecoveredFailures(
            items: items,
            foldHint: foldHint,
            summaryUnrecoveredCount: summary.counts.unrecoveredFailureCount
        )
    }

    private var liveTitleText: String {
        OrbitStageLocalization.localizedLiveStepLabel(
            items: items,
            rawLiveLabel: summary.liveLabel,
            fallbackLiveLabel: fallbackLiveLabel
        )
    }

    private var activeLiveIconSymbol: String {
        OrbitStageLocalization.activeLiveToolIconSymbol(in: items)
            ?? OrbitStageParityLogic.thinkingSymbol
    }

    private var resolvedSettledSummary: (label: String, includesDuration: Bool) {
        if let settled = settledLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !settled.isEmpty {
            return (settled, labelIncludesDuration)
        }
        return OrbitStageFoldLogic.settledSummary(
            items: items,
            rawSummaryLabel: summary.label,
            itemCount: items.count,
            isThoughtOnly: isThoughtOnly,
            thoughtDurationMs: nil,
            effectiveWorkDurationMs: settledDurationMs,
            isWorkedOnlyFoldable: foldHint?.isWorkedOnlyFoldable ?? false
        )
    }

    private var settledDurationBadge: String? {
        let resolved = resolvedSettledSummary
        guard !resolved.includesDuration, let ms = settledDurationMs, ms >= 1000 else { return nil }
        let localized = OrbitFormatters.formatStageDuration(ms)
        let compact = OrbitFormatters.formatDurationCompact(UInt64(ms))
        // Locale-independent safeguard against duplicating embedded duration across en / zh-Hans / ja.
        if resolved.label.contains(localized) || resolved.label.contains(compact) {
            return nil
        }
        if let formatted = OrbitFormatters.formatDurationMs(ms), resolved.label.contains(formatted) {
            return nil
        }
        return localized
    }

    private var liveAccessibilityLabel: String {
        var parts = [liveTitleText]
        if items.count >= 2 {
            parts.append(OrbitL10n.fmt("%d steps", items.count))
        }
        if !isHostOnline {
            parts.append(OrbitL10n.tr("Offline"))
        }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        let expanded = isExpanded
        // Single outer container preserves inner `StepRailListView` fold state and timers
        // seamlessly when an active trailing group transitions to settled during the 300ms hold.
        let currentSyncToken = syncToken
        VStack(alignment: .leading, spacing: 0) {
            if isLiveActive {
                // Desktop parity (`TurnActivityDisclosure`): calm `[icon] [active label] [elapsed] [chevron]`
                // directly above the active step rail with full 44pt tap target.
                Button {
                    actions.hapticLight()
                    toggleManualExpansion()
                } label: {
                    HStack(spacing: 8) {
                        OrbitPulsingSymbolView(
                            systemName: activeLiveIconSymbol,
                            isActive: true,
                            color: palette.fgSecondary
                        )
                        .frame(width: 16, alignment: .center)

                        Text(liveTitleText)
                            .font(OrbitTypography.subhead(.regular))
                            .foregroundStyle(palette.fgSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        InlineLiveElapsedText(
                            startedAtMs: startedAtMs,
                            latestActivityMs: latestActivityMs,
                            isHostOnline: isHostOnline,
                            showIdleHint: false
                        )
                        .layoutPriority(1)

                        StepDisclosureChevron(isExpanded: expanded, opacity: 0.75)

                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, OrbitStepRailMetrics.headerRowVerticalPadding)
                    .frame(minHeight: OrbitSpacing.hitTarget, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(liveAccessibilityLabel)
                .accessibilityValue(expanded ? OrbitL10n.tr("Expanded") : OrbitL10n.tr("Collapsed"))
                .zIndex(1)
            } else {
                let resolved = resolvedSettledSummary
                StepSummaryDisclosureButton(
                    label: resolved.label,
                    durationBadge: settledDurationBadge,
                    unrecoveredFailureCount: effectiveUnrecoveredFailureCount,
                    labelIncludesFailure: summary.labelIncludesFailure && effectiveUnrecoveredFailureCount > 0,
                    isExpanded: expanded,
                    showInlineDiffStat: showInlineDiffStat,
                    additions: summary.counts.additions,
                    deletions: summary.counts.deletions,
                    isLiveRunning: false,
                    isThoughtOnly: isThoughtOnly
                ) {
                    actions.hapticLight()
                    toggleManualExpansion()
                }
                .equatable()
                .zIndex(1)
            }

            if expanded && !items.isEmpty {
                if let singleThought = OrbitStageFoldLogic.singleThoughtItem(in: items) {
                    let cleanThought = singleThought.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    // Avoid double-disclosure and phantom vertical gaps on single-thought groups (H-17)
                    if !cleanThought.isEmpty {
                        SingleThoughtDirectBodyView(text: cleanThought)
                            .equatable()
                            .padding(.top, OrbitStepRailMetrics.railTopPadding)
                            .padding(.bottom, OrbitStepRailMetrics.railBottomPadding)
                            .transition(orbitDisclosureTransition(reduceMotion: reduceMotion))
                    }
                } else {
                    StepRailListView(
                        selectedHostId: selectedHostId,
                        activeCwd: activeCwd,
                        actions: actions,
                        items: items,
                        expandFirstToolStep: expandFirstStepByDefault,
                        isLiveActive: isLiveActive,
                        preserveLiveRollUp: effectiveHoldState.holding,
                        autoExpandErrors: !isLiveActive && effectiveUnrecoveredFailureCount > 0,
                        foldHint: foldHint,
                        livePendingPermissionIds: livePendingPermissionIds
                    )
                    .padding(.top, OrbitStepRailMetrics.railTopPadding)
                    .padding(.bottom, OrbitStepRailMetrics.railBottomPadding)
                    .transition(items.count > 12 ? .identity : orbitDisclosureTransition(reduceMotion: reduceMotion))
                }
            }
        }
        .onAppear {
            syncAutoCollapseState(for: currentSyncToken)
        }
        .onChange(of: currentSyncToken) { _, nextToken in
            syncAutoCollapseState(for: nextToken)
        }
        .onDisappear {
            cancelAutoCollapseTask()
            if holdState.holding || holdState.wasCandidate {
                holdState = OrbitStepAutoCollapseHoldState(
                    scopeKey: holdState.scopeKey,
                    mode: holdState.mode,
                    wasCandidate: false,
                    holding: false
                )
            }
        }
    }
}

// MARK: - Vertical Hairline Rail & Step Rows

private struct IndexedStepRow: Identifiable {
    let id: String
    let item: FfiTimelineItem
}

struct StepRailListView: View {
    let selectedHostId: String?
    var activeCwd: String = ""
    let actions: StageTurnActions
    let items: [FfiTimelineItem]
    var expandFirstToolStep: Bool = false
    var isLiveActive: Bool = false
    var preserveLiveRollUp: Bool = false
    var autoExpandErrors: Bool = false
    var foldHint: FfiTurnFoldHint? = nil
    var livePendingPermissionIds: Set<String>? = nil

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showAllLiveSteps = false
    @State private var revealedSettledCount = 12

    private let settledStepRevealPageSize = 24

    private var effectiveCollapseThreshold: Int {
        if let t = foldHint?.threshold, t > 0 {
            return Int(t)
        }
        return liveStepAutoCollapseThreshold
    }

    private var effectiveVisibleTailCount: Int {
        if let v = foldHint?.recentVisible, v > 0 {
            return Int(v)
        }
        return liveStepVisibleTailCount
    }

    private var canRollUpEarlier: Bool {
        (isLiveActive || preserveLiveRollUp) && items.count >= effectiveCollapseThreshold
    }

    private var hiddenCount: Int {
        canRollUpEarlier ? max(0, items.count - effectiveVisibleTailCount) : 0
    }

    private var hiddenSettledCount: Int {
        (!canRollUpEarlier && !isLiveActive && !preserveLiveRollUp && items.count > revealedSettledCount)
            ? (items.count - revealedSettledCount)
            : 0
    }

    private var firstToolCallSeq: UInt64? {
        items.first(where: {
            if case .toolCall = $0 { return true }
            return false
        }).map(stepSeq) ?? items.first.map(stepSeq)
    }

    private var lastSeq: UInt64? {
        items.last.map(stepSeq)
    }

    var body: some View {
        let resolvedFirstToolSeq = firstToolCallSeq
        let resolvedLastSeq = lastSeq

        let isLiveRollUp = canRollUpEarlier && hiddenCount > 0
        let earlierLiveCount = isLiveRollUp ? (items.count - effectiveVisibleTailCount) : 0
        let earlierLiveRows = isLiveRollUp
            ? indexedRows(for: Array(items.prefix(earlierLiveCount)), indexOffset: 0)
            : []
        let primaryRows: [IndexedStepRow] = {
            if isLiveRollUp {
                return indexedRows(for: Array(items.suffix(effectiveVisibleTailCount)), indexOffset: earlierLiveCount)
            }
            if hiddenSettledCount > 0 {
                return indexedRows(for: Array(items.suffix(revealedSettledCount)), indexOffset: hiddenSettledCount)
            }
            return indexedRows(for: items, indexOffset: 0)
        }()

        // Single unified plain `VStack` avoids nested vertical `LazyVStack` measurement bugs
        // and preserves child `@State` (`isDetailExpanded`) across 4↔5 / 12↔13 / reveal transitions.
        VStack(alignment: .leading, spacing: OrbitStepRailMetrics.childRowSpacing) {
            if isLiveRollUp {
                let earlierA11yLabel = showAllLiveSteps
                    ? OrbitL10n.tr("Hide steps")
                    : (hiddenCount == 1
                        ? OrbitL10n.tr("Show 1 earlier step")
                        : OrbitL10n.fmt("Show %d earlier steps", hiddenCount))

                VStack(alignment: .leading, spacing: OrbitStepRailMetrics.childRowSpacing) {
                    Button {
                        actions.hapticLight()
                        let nextExpanded = !showAllLiveSteps
                        actions.notifyManualDisclosureToggle(expanding: nextExpanded)
                        if earlierLiveRows.count > 12 {
                            showAllLiveSteps = nextExpanded
                        } else {
                            OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                                showAllLiveSteps = nextExpanded
                            }
                        }
                    } label: {
                        HStack(spacing: OrbitStepRailMetrics.iconTextSpacing) {
                            Image(systemName: OrbitStageParityLogic.earlierStepsSymbol)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(palette.fgMuted.opacity(0.85))
                                .frame(width: OrbitStepRailMetrics.iconSlotWidth, alignment: .center)
                                .accessibilityHidden(true)

                            Text(earlierA11yLabel)
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .monospacedDigit()

                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, OrbitStepRailMetrics.childRowVerticalPadding)
                        .frame(minHeight: OrbitSpacing.hitTarget, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(earlierA11yLabel)
                    .accessibilityValue(showAllLiveSteps ? OrbitL10n.tr("Expanded") : OrbitL10n.tr("Collapsed"))
                    .zIndex(1)

                    if showAllLiveSteps {
                        VStack(alignment: .leading, spacing: OrbitStepRailMetrics.childRowSpacing) {
                            ForEach(earlierLiveRows) { row in
                                stepRowView(
                                    for: row.item,
                                    firstToolCallSeq: resolvedFirstToolSeq,
                                    lastSeq: resolvedLastSeq
                                )
                            }
                        }
                        .transition(earlierLiveRows.count > 12 ? .identity : orbitDisclosureTransition(reduceMotion: reduceMotion))
                    }
                }
            } else if hiddenSettledCount > 0 {
                let revealTitle = hiddenSettledCount == 1
                    ? OrbitL10n.tr("Show 1 earlier step")
                    : OrbitL10n.fmt("Show %d earlier steps", hiddenSettledCount)
                Button {
                    actions.hapticLight()
                    actions.notifyManualDisclosureToggle(expanding: true)
                    revealedSettledCount += settledStepRevealPageSize
                } label: {
                    HStack(spacing: OrbitStepRailMetrics.iconTextSpacing) {
                        Image(systemName: OrbitStageParityLogic.earlierStepsSymbol)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.fgMuted.opacity(0.85))
                            .frame(width: OrbitStepRailMetrics.iconSlotWidth, alignment: .center)
                            .accessibilityHidden(true)

                        Text(revealTitle)
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .monospacedDigit()

                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, OrbitStepRailMetrics.childRowVerticalPadding)
                    .frame(minHeight: OrbitStepRailMetrics.childRowMinHeight, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(revealTitle)
                .accessibilityValue(OrbitL10n.tr("Collapsed"))
            }

            ForEach(primaryRows) { row in
                stepRowView(
                    for: row.item,
                    firstToolCallSeq: resolvedFirstToolSeq,
                    lastSeq: resolvedLastSeq
                )
            }
        }
        .padding(.leading, OrbitStepRailMetrics.railLeadingInset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .leading) {
            OrbitHairline(axis: .vertical)
                .frame(width: OrbitStepRailMetrics.iconSlotWidth, alignment: .center)
                .padding(.vertical, OrbitStepRailMetrics.railHairlineVerticalInset)
                .allowsHitTesting(false)
        }
    }

    private func stepRowView(
        for item: FfiTimelineItem,
        firstToolCallSeq: UInt64?,
        lastSeq: UInt64?
    ) -> some View {
        let seq = stepSeq(item)
        let isLastInLiveGroup = isLiveActive && seq == lastSeq
        let isActivelyThinking: Bool = {
            if case .assistantThinking = item { return isLastInLiveGroup }
            return false
        }()

        return StepRowView(
            selectedHostId: selectedHostId,
            activeCwd: activeCwd,
            actions: actions,
            item: item,
            autoExpandOnAppear: expandFirstToolStep && (seq == firstToolCallSeq),
            autoExpandError: autoExpandErrors,
            isActivelyThinking: isActivelyThinking,
            isLiveActive: isLiveActive,
            livePendingPermissionIds: livePendingPermissionIds
        )
        .equatable()
    }

    private func indexedRows(for slice: [FfiTimelineItem], indexOffset: Int) -> [IndexedStepRow] {
        slice.enumerated().map { idx, item in
            IndexedStepRow(
                id: stepRowKey(item, fallbackIndex: indexOffset + idx),
                item: item
            )
        }
    }

    private func stepRowKey(_ item: FfiTimelineItem, fallbackIndex: Int) -> String {
        switch item {
        case let .userPrompt(seq, id, _, _, _, _, _, _, _):
            return id.isEmpty ? "prompt-seq-\(seq)" : "prompt-\(id)"
        case let .assistantThinking(seq, id, _, _, _):
            return id.isEmpty ? "think-seq-\(seq)" : "think-\(id)"
        case let .assistantMessage(seq, id, _, _, _, _):
            return id.isEmpty ? "msg-seq-\(seq)" : "msg-\(id)"
        case let .toolCall(seq, callId, _, _, _, _, _, _, _):
            return callId.isEmpty ? "tool-seq-\(seq)" : "tool-\(callId)"
        case let .permissionRequest(seq, id, _, _, _, _, _, _, _, _, _):
            return id.isEmpty ? "perm-seq-\(seq)" : "perm-\(id)"
        case let .questionRequest(seq, id, _, _, _):
            return id.isEmpty ? "q-seq-\(seq)" : "q-\(id)"
        case let .notice(seq, _, _, _, _):
            return "notice-\(seq)-\(fallbackIndex)"
        case let .agentMessage(seq, id, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _):
            return id.isEmpty ? "agmsg-seq-\(seq)" : "agmsg-\(id)"
        }
    }

    private func stepSeq(_ item: FfiTimelineItem) -> UInt64 {
        switch item {
        case let .userPrompt(seq, _, _, _, _, _, _, _, _): return seq
        case let .assistantThinking(seq, _, _, _, _): return seq
        case let .assistantMessage(seq, _, _, _, _, _): return seq
        case let .toolCall(seq, _, _, _, _, _, _, _, _): return seq
        case let .permissionRequest(seq, _, _, _, _, _, _, _, _, _, _): return seq
        case let .questionRequest(seq, _, _, _, _): return seq
        case let .notice(seq, _, _, _, _): return seq
        case let .agentMessage(seq, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _): return seq
        }
    }
}
