import AppKit
import OrbitAppleDesign
import SwiftUI

// MARK: - Completed Turn Worked Disclosure, Interleaved Step-Group Disclosure & Vertical Timeline Rail

fileprivate struct OrbitSettledStepBoundarySignature: Equatable {
    let seq: UInt64
    let statusTag: UInt8
    let payloadBytes: Int

    init(_ item: FfiTimelineItem) {
        switch item {
        case let .toolCall(seq, _, status, title, preview, _, _, diffs, _):
            self.seq = seq
            switch status {
            case .running: self.statusTag = 1
            case .completed: self.statusTag = 2
            case .failed: self.statusTag = 3
            case .denied: self.statusTag = 4
            }
            self.payloadBytes = title.utf8.count &+ (preview?.utf8.count ?? 0) &+ diffs.count
        case let .assistantThinking(seq, _, text, headline, _):
            self.seq = seq
            self.statusTag = 5
            self.payloadBytes = text.utf8.count &+ headline.utf8.count
        case let .assistantMessage(seq, _, text, _, blocks, _):
            self.seq = seq
            self.statusTag = 6
            self.payloadBytes = text.utf8.count &+ blocks.count
        default:
            self.seq = OrbitMacStageLogic.timelineItemSeq(item)
            self.statusTag = 0
            self.payloadBytes = 0
        }
    }
}

struct OrbitMacTurnWorkedDisclosure: View, Equatable {
    let fold: OrbitStageCompletedWorkFold
    let cwd: String
    let density: OrbitPlatformDensity
    let highlightQuery: String
    let router: OrbitMacStageActionRouter
    let agentId: String
    let turnIndex: Int
    let anchorSeq: Int64
    let stepDisplayMode: OrbitMacWindowPreferences.StepDisplayMode
    let liveSubagents: [OrbitOverviewSubagentItem]
    var subagentEntries: [FfiSessionSubagentEntry] = []
    let onAskSideQuestion: ((String) -> Void)?

    static func == (lhs: OrbitMacTurnWorkedDisclosure, rhs: OrbitMacTurnWorkedDisclosure) -> Bool {
        guard lhs.router === rhs.router
            && lhs.cwd == rhs.cwd
            && lhs.density == rhs.density
            && lhs.highlightQuery == rhs.highlightQuery
            && lhs.agentId == rhs.agentId
            && lhs.turnIndex == rhs.turnIndex
            && lhs.anchorSeq == rhs.anchorSeq
            && lhs.stepDisplayMode == rhs.stepDisplayMode
            && lhs.liveSubagents == rhs.liveSubagents
            && lhs.subagentEntries == rhs.subagentEntries else {
            return false
        }
        if lhs.anchorSeq > 0
            && lhs.fold.items.count == rhs.fold.items.count
            && lhs.fold.durationMs == rhs.fold.durationMs
            && lhs.fold.fallbackLabel == rhs.fold.fallbackLabel
            && lhs.fold.unrecoveredFailureCount == rhs.fold.unrecoveredFailureCount
            && lhs.fold.autoOpenForError == rhs.fold.autoOpenForError
            && lhs.fold.foldHint == rhs.fold.foldHint
            && lhs.fold.items.first.map(OrbitSettledStepBoundarySignature.init)
                == rhs.fold.items.first.map(OrbitSettledStepBoundarySignature.init)
            && lhs.fold.items.last.map(OrbitSettledStepBoundarySignature.init)
                == rhs.fold.items.last.map(OrbitSettledStepBoundarySignature.init) {
            return true
        }
        return lhs.fold == rhs.fold
    }

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isExpanded: Bool
    @State private var hasManualOverride: Bool
    @State private var isHeaderHovered: Bool = false
    @State private var trackedStructuralKey: String
    @State private var confirmedAnchorSeq: Int64
    @State private var resetNonce: UInt64 = 0

    private var structuralScopeKey: String {
        "\(agentId)::t\(turnIndex)::w-1"
    }

    init(
        fold: OrbitStageCompletedWorkFold,
        cwd: String,
        density: OrbitPlatformDensity,
        highlightQuery: String,
        router: OrbitMacStageActionRouter,
        agentId: String = "",
        turnIndex: Int = 0,
        anchorSeq: Int64 = 0,
        stepDisplayMode: OrbitMacWindowPreferences.StepDisplayMode = .expandActive,
        liveSubagents: [OrbitOverviewSubagentItem] = [],
        subagentEntries: [FfiSessionSubagentEntry] = [],
        onAskSideQuestion: ((String) -> Void)? = nil
    ) {
        self.fold = fold
        self.cwd = cwd
        self.density = density
        self.highlightQuery = highlightQuery
        self.router = router
        self.agentId = agentId
        self.turnIndex = turnIndex
        self.anchorSeq = anchorSeq
        self.stepDisplayMode = stepDisplayMode
        self.liveSubagents = liveSubagents
        self.subagentEntries = subagentEntries
        self.onAskSideQuestion = onAskSideQuestion
        _trackedStructuralKey = State(initialValue: "\(agentId)::t\(turnIndex)::w-1")
        _confirmedAnchorSeq = State(initialValue: anchorSeq)

        let saved = Self.resolveSavedExpansion(
            agentId: agentId,
            turnIndex: turnIndex,
            anchorSeq: anchorSeq,
            mergedWorkOrdinals: fold.mergedWorkOrdinals,
            touchLRU: false
        )
        if let saved {
            _isExpanded = State(initialValue: saved)
            _hasManualOverride = State(initialValue: true)
        } else {
            _isExpanded = State(
                initialValue: OrbitMacDisclosureCoordinator.defaultExpanded(
                    mode: stepDisplayMode,
                    isWorkActive: false,
                    autoOpenForError: fold.autoOpenForError
                )
            )
            _hasManualOverride = State(initialValue: false)
        }
    }

    /// Resolves persisted manual disclosure state for a settled `Worked for…` fold:
    /// prefers an explicit toggle on the folded header (`workOrdinal = -1`), falling back to
    /// any manually toggled source `StepGroup` ordinal (e.g., `workOrdinal = 0` opened mid-stream)
    /// so settling a turn never slams shut a step list the user just expanded.
    static func resolveSavedExpansion(
        agentId: String,
        turnIndex: Int,
        anchorSeq: Int64,
        mergedWorkOrdinals: [Int],
        touchLRU: Bool
    ) -> Bool? {
        let lookup: (Int) -> Bool? = { ordinal in
            if touchLRU {
                return OrbitMacDisclosureCoordinator.shared.get(
                    agentId: agentId,
                    turnIndex: turnIndex,
                    workOrdinal: ordinal,
                    anchorSeq: anchorSeq
                )
            }
            return OrbitMacDisclosureCoordinator.shared.peek(
                agentId: agentId,
                turnIndex: turnIndex,
                workOrdinal: ordinal,
                anchorSeq: anchorSeq
            )
        }
        if let explicit = lookup(-1) {
            return explicit
        }
        var fallback: Bool? = nil
        for ordinal in mergedWorkOrdinals {
            if let saved = lookup(ordinal) {
                if saved { return true }
                fallback = false
            }
        }
        return fallback
    }

    private var headlineText: String {
        if let durationMs = fold.durationMs, durationMs >= 1_000 {
            return OrbitL10n.fmtKey(
                "stage.workedFor",
                defaultValue: "Worked for %@",
                OrbitMacStageLogic.formatCompactDuration(ms: durationMs)
            )
        }
        if !OrbitL10n.isEnglish && !fold.items.isEmpty {
            let localized = OrbitMacStageLogic.localizeWorkSummary(items: fold.items).label
            if !localized.isEmpty { return localized }
        }
        let trimmed = fold.fallbackLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? OrbitL10n.tr("stage.worked", defaultValue: "Worked") : trimmed
    }

    private var hasFailure: Bool {
        fold.unrecoveredFailureCount > 0
    }

    private var containsSearchMatch: Bool {
        guard !highlightQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        return fold.items.contains {
            OrbitStageTraceSearchHelper.itemMatchesQuery($0, query: highlightQuery, cwd: cwd)
        }
    }

    var body: some View {
        let _ = OrbitLocalizationState.shared.revision
        let effectiveExpanded = isExpanded || containsSearchMatch

        VStack(alignment: .leading, spacing: 0) {
            Button {
                let next = !effectiveExpanded
                hasManualOverride = true
                OrbitMacDisclosureCoordinator.shared.set(
                    agentId: agentId,
                    turnIndex: turnIndex,
                    workOrdinal: -1,
                    anchorSeq: anchorSeq,
                    expanded: next
                )
                isExpanded = next
            } label: {
                HStack(spacing: 8) {
                    if hasFailure {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(palette.danger)
                            .frame(width: 16, height: 16)
                    }

                    Text(headlineText)
                        .font(.system(size: 13, weight: .regular))
                        .foregroundStyle(
                            OrbitStageTraceHierarchy.foldHeaderForeground(
                                isActive: false,
                                isHovered: isHeaderHovered,
                                hasFailure: hasFailure,
                                in: palette
                            )
                        )
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if hasFailure {
                        Text(
                            "· " + OrbitL10n.fmtKey(
                                "stage.failedCount",
                                defaultValue: "%d failed",
                                Int(fold.unrecoveredFailureCount)
                            )
                        )
                        .font(.system(size: 13, weight: .medium).monospacedDigit())
                        .foregroundStyle(palette.danger)
                        .fixedSize()
                        .layoutPriority(2)
                    }

                    OrbitMacDisclosureChevron(
                        isExpanded: effectiveExpanded,
                        isError: hasFailure,
                        isHovered: isHeaderHovered,
                        size: 11
                    )
                    .layoutPriority(2)
                }
                .frame(minHeight: 24)
                .contentShape(Rectangle())
                .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isHeaderHovered)
            }
            .buttonStyle(OrbitMacTactilePlainButtonStyle())
            .onHover { hovering in
                if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                    return
                }
                if isHeaderHovered != hovering {
                    isHeaderHovered = hovering
                }
            }
            .zIndex(1)

            OrbitMacCollapsibleRegion(
                isExpanded: effectiveExpanded,
                resetIdentity: "\(structuralScopeKey)#\(resetNonce)"
            ) {
                OrbitMacStepTimelineRail(
                    items: fold.items,
                    cwd: cwd,
                    density: density,
                    isLiveActive: false,
                    autoExpandErrors: fold.autoOpenForError,
                    foldHint: fold.foldHint,
                    highlightQuery: highlightQuery,
                    router: router,
                    scopeKey: structuralScopeKey,
                    anchorSeq: anchorSeq,
                    liveSubagents: liveSubagents,
                    subagentEntries: subagentEntries,
                    onAskSideQuestion: onAskSideQuestion
                )
                .padding(.top, 8)
                .padding(.bottom, 4)
            }
        }
        .onAppear {
            if let saved = Self.resolveSavedExpansion(
                agentId: agentId,
                turnIndex: turnIndex,
                anchorSeq: anchorSeq,
                mergedWorkOrdinals: fold.mergedWorkOrdinals,
                touchLRU: true
            ) {
                hasManualOverride = true
                if isExpanded != saved {
                    resetNonce &+= 1
                    isExpanded = saved
                }
            }
        }
        .onChange(of: "\(structuralScopeKey)::\(anchorSeq)") { _, _ in
            let transition = OrbitMacStageLogic.resolveDisclosureScopeTransition(
                previousStructuralKey: trackedStructuralKey,
                previousConfirmedAnchorSeq: confirmedAnchorSeq,
                nextStructuralKey: structuralScopeKey,
                nextAnchorSeq: anchorSeq
            )
            trackedStructuralKey = structuralScopeKey
            confirmedAnchorSeq = transition.nextConfirmedAnchorSeq
            guard !transition.isSameScope else { return }

            resetNonce &+= 1
            if let saved = Self.resolveSavedExpansion(
                agentId: agentId,
                turnIndex: turnIndex,
                anchorSeq: anchorSeq,
                mergedWorkOrdinals: fold.mergedWorkOrdinals,
                touchLRU: true
            ) {
                hasManualOverride = true
                isExpanded = saved
            } else {
                hasManualOverride = false
                isExpanded = OrbitMacDisclosureCoordinator.defaultExpanded(
                    mode: stepDisplayMode,
                    isWorkActive: false,
                    autoOpenForError: fold.autoOpenForError
                )
            }
        }
        .onChange(of: stepDisplayMode) { _, nextMode in
            guard !hasManualOverride else { return }
            let target = OrbitMacDisclosureCoordinator.defaultExpanded(
                mode: nextMode,
                isWorkActive: false,
                autoOpenForError: fold.autoOpenForError
            )
            if isExpanded != target {
                resetNonce &+= 1
                isExpanded = target
            }
        }
        .onChange(of: fold.autoOpenForError) { _, shouldOpen in
            guard shouldOpen, !hasManualOverride, !isExpanded else { return }
            isExpanded = true
        }
    }
}

struct OrbitMacStepGroupDisclosure: View, Equatable {
    let items: [FfiTimelineItem]
    let summary: FfiWorkSummaryResult
    let isWorkActive: Bool
    let isTrailingLatest: Bool
    let preserveExpandedForCompaction: Bool
    let isAwaitingStaleRefresh: Bool
    let thoughtDurationMs: Int64?
    let autoOpenForError: Bool
    let liveStartedAtMs: Int64?
    let foldHint: FfiTurnFoldHint?
    let cwd: String
    let density: OrbitPlatformDensity
    let highlightQuery: String
    let router: OrbitMacStageActionRouter
    let agentId: String
    let turnIndex: Int
    let workOrdinal: Int
    let anchorSeq: Int64
    let stepDisplayMode: OrbitMacWindowPreferences.StepDisplayMode
    let liveSubagents: [OrbitOverviewSubagentItem]
    let subagentEntries: [FfiSessionSubagentEntry]
    let onAskSideQuestion: ((String) -> Void)?

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isExpanded: Bool
    @State private var hasManualOverride: Bool
    @State private var isHeaderHovered: Bool = false
    @State private var trackedStructuralKey: String
    @State private var confirmedAnchorSeq: Int64
    @State private var resetNonce: UInt64 = 0
    @State private var wasAwaitingStaleRefresh: Bool

    static func == (lhs: OrbitMacStepGroupDisclosure, rhs: OrbitMacStepGroupDisclosure) -> Bool {
        guard lhs.router === rhs.router
            && lhs.isWorkActive == rhs.isWorkActive
            && lhs.isTrailingLatest == rhs.isTrailingLatest
            && lhs.preserveExpandedForCompaction == rhs.preserveExpandedForCompaction
            && lhs.isAwaitingStaleRefresh == rhs.isAwaitingStaleRefresh
            && lhs.thoughtDurationMs == rhs.thoughtDurationMs
            && lhs.autoOpenForError == rhs.autoOpenForError
            && lhs.liveStartedAtMs == rhs.liveStartedAtMs
            && lhs.foldHint == rhs.foldHint
            && lhs.cwd == rhs.cwd
            && lhs.density == rhs.density
            && lhs.highlightQuery == rhs.highlightQuery
            && lhs.agentId == rhs.agentId
            && lhs.turnIndex == rhs.turnIndex
            && lhs.workOrdinal == rhs.workOrdinal
            && lhs.anchorSeq == rhs.anchorSeq
            && lhs.stepDisplayMode == rhs.stepDisplayMode
            && lhs.liveSubagents == rhs.liveSubagents
            && lhs.subagentEntries == rhs.subagentEntries
            && lhs.items.count == rhs.items.count
            && lhs.summary == rhs.summary else {
            return false
        }
        // O(1) settled fast-path (`P2-PERF-04`): skip O(N) deep timeline array scan for settled groups.
        if !lhs.isWorkActive
            && !rhs.isWorkActive
            && lhs.anchorSeq > 0
            && lhs.items.first.map(OrbitSettledStepBoundarySignature.init)
                == rhs.items.first.map(OrbitSettledStepBoundarySignature.init)
            && lhs.items.last.map(OrbitSettledStepBoundarySignature.init)
                == rhs.items.last.map(OrbitSettledStepBoundarySignature.init) {
            return true
        }
        return lhs.items == rhs.items
    }

    init(
        items: [FfiTimelineItem],
        summary: FfiWorkSummaryResult,
        isWorkActive: Bool,
        isTrailingLatest: Bool = true,
        preserveExpandedForCompaction: Bool = false,
        isAwaitingStaleRefresh: Bool = false,
        thoughtDurationMs: Int64? = nil,
        autoOpenForError: Bool,
        liveStartedAtMs: Int64?,
        foldHint: FfiTurnFoldHint?,
        cwd: String,
        density: OrbitPlatformDensity,
        highlightQuery: String,
        router: OrbitMacStageActionRouter,
        agentId: String = "",
        turnIndex: Int = 0,
        workOrdinal: Int = 0,
        anchorSeq: Int64 = 0,
        stepDisplayMode: OrbitMacWindowPreferences.StepDisplayMode = .expandActive,
        liveSubagents: [OrbitOverviewSubagentItem] = [],
        subagentEntries: [FfiSessionSubagentEntry] = [],
        onAskSideQuestion: ((String) -> Void)? = nil
    ) {
        self.items = items
        self.summary = summary
        self.isWorkActive = isWorkActive
        self.isTrailingLatest = isTrailingLatest
        self.preserveExpandedForCompaction = preserveExpandedForCompaction
        self.isAwaitingStaleRefresh = isAwaitingStaleRefresh
        self.thoughtDurationMs = thoughtDurationMs
        self.autoOpenForError = autoOpenForError
        self.liveStartedAtMs = liveStartedAtMs
        self.foldHint = foldHint
        self.cwd = cwd
        self.density = density
        self.highlightQuery = highlightQuery
        self.router = router
        self.agentId = agentId
        self.turnIndex = turnIndex
        self.workOrdinal = workOrdinal
        self.anchorSeq = anchorSeq
        self.stepDisplayMode = stepDisplayMode
        self.liveSubagents = liveSubagents
        self.subagentEntries = subagentEntries
        self.onAskSideQuestion = onAskSideQuestion
        _trackedStructuralKey = State(initialValue: "\(agentId)::t\(turnIndex)::w\(workOrdinal)")
        _confirmedAnchorSeq = State(initialValue: anchorSeq)
        _wasAwaitingStaleRefresh = State(initialValue: isAwaitingStaleRefresh)

        let autoExpandActive = !isAwaitingStaleRefresh
            && !items.isEmpty
            && ((isWorkActive && isTrailingLatest) || preserveExpandedForCompaction)
        let saved = OrbitMacDisclosureCoordinator.shared.peek(
            agentId: agentId,
            turnIndex: turnIndex,
            workOrdinal: workOrdinal,
            anchorSeq: anchorSeq
        )
        if let saved {
            _isExpanded = State(initialValue: saved)
            _hasManualOverride = State(initialValue: true)
        } else {
            _isExpanded = State(
                initialValue: OrbitMacDisclosureCoordinator.defaultExpanded(
                    mode: stepDisplayMode,
                    isWorkActive: autoExpandActive,
                    autoOpenForError: autoOpenForError
                )
            )
            _hasManualOverride = State(initialValue: false)
        }
    }

    private var isThoughtOnly: Bool {
        OrbitMacStageLogic.isThoughtOnlyStepGroup(items: items, summary: summary)
    }

    private var localizedSummaryOverride: OrbitMacStageLogic.LocalizedWorkSummary? {
        guard !OrbitL10n.isEnglish, !items.isEmpty else { return nil }
        return OrbitMacStageLogic.localizeWorkSummary(
            items: items,
            thoughtDurationMs: thoughtDurationMs
        )
    }

    private var effectiveLabelIncludesFailure: Bool {
        localizedSummaryOverride?.labelIncludesFailure ?? summary.labelIncludesFailure
    }

    private var showFailureBadge: Bool {
        !isWorkActive && summary.counts.unrecoveredFailureCount > 0 && !effectiveLabelIncludesFailure
    }

    private var hasFailure: Bool {
        !isWorkActive && (effectiveLabelIncludesFailure || showFailureBadge)
    }

    private var isAutoExpandCandidate: Bool {
        stepDisplayMode == .expandActive
            && !isAwaitingStaleRefresh
            && !items.isEmpty
            && ((isWorkActive && isTrailingLatest) || preserveExpandedForCompaction)
    }

    private var containsSearchMatch: Bool {
        guard !highlightQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        return items.contains {
            OrbitStageTraceSearchHelper.itemMatchesQuery($0, query: highlightQuery, cwd: cwd)
        }
    }

    private var structuralScopeKey: String {
        "\(agentId)::t\(turnIndex)::w\(workOrdinal)"
    }

    private var disclosureScopeKey: String {
        "\(structuralScopeKey)::\(anchorSeq)"
    }

    private var headerTitle: String {
        if isWorkActive {
            let live = (localizedSummaryOverride?.liveLabel ?? summary.liveLabel)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !live.isEmpty { return live }
            return OrbitL10n.tr("stage.working", defaultValue: "Working…")
        }
        if isThoughtOnly {
            let thoughtCount = max(
                1,
                Int(summary.counts.thoughtCount > 0 ? summary.counts.thoughtCount : UInt32(items.count))
            )
            return OrbitMacStageLogic.formatThoughtSummaryLabel(
                durationMs: thoughtDurationMs,
                thoughtCount: thoughtCount
            )
        }
        let settled = (localizedSummaryOverride?.label ?? summary.label)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !settled.isEmpty { return settled }
        return items.count == 1 ? OrbitL10n.tr("1 step") : OrbitL10n.fmt("%d steps", items.count)
    }

    private var liveActivityGlyph: OrbitLucideGlyph? {
        func toolGlyph(
            status: FfiToolStatus,
            summaryTitle: String,
            detail: FfiToolCallDetail,
            descriptor: FfiToolStepDescriptor?,
            diffFiles: [FfiDiffFile]
        ) -> OrbitLucideGlyph {
            if case let .generic(toolName, argumentsJson) = detail {
                if OrbitStageParityLogic.isTimerToolName(toolName) {
                    return .timer
                }
                if OrbitStageParityLogic.parseWaitAgentsToolCall(toolName: toolName, argumentsJson: argumentsJson) != nil {
                    return .gitBranch
                }
                if OrbitStageParityLogic.classifyGenericSubagentTool(toolName) == .message {
                    return .messageSquareText
                }
            }
            let step = OrbitMacStageLogic.resolveToolStep(
                status: status,
                summaryTitle: summaryTitle,
                detail: detail,
                descriptor: descriptor,
                diffFiles: diffFiles,
                cwd: cwd
            )
            return OrbitMacStageLogic.lucideGlyph(for: step.iconKind)
        }

        for item in items.reversed() {
            if case let .toolCall(_, _, status, summaryTitle, _, detail, descriptor, diffFiles, _) = item,
               status == .running {
                return toolGlyph(
                    status: status,
                    summaryTitle: summaryTitle,
                    detail: detail,
                    descriptor: descriptor,
                    diffFiles: diffFiles
                )
            }
        }
        if let tail = items.last {
            switch tail {
            case let .toolCall(_, _, status, summaryTitle, _, detail, descriptor, diffFiles, _):
                return toolGlyph(
                    status: status,
                    summaryTitle: summaryTitle,
                    detail: detail,
                    descriptor: descriptor,
                    diffFiles: diffFiles
                )
            case .assistantThinking:
                return .brain
            default:
                break
            }
        }
        if headerTitle == OrbitL10n.tr("Thinking…") {
            return .brain
        }
        return nil
    }

    var body: some View {
        let _ = OrbitLocalizationState.shared.revision
        if items.isEmpty && !isWorkActive {
            EmptyView()
        } else {
            let effectiveExpanded = isExpanded || containsSearchMatch

            VStack(alignment: .leading, spacing: 0) {
                if items.isEmpty {
                    liveIndicatorHeader
                } else {
                    Button {
                        let next = !effectiveExpanded
                        hasManualOverride = true
                        OrbitMacDisclosureCoordinator.shared.set(
                            agentId: agentId,
                            turnIndex: turnIndex,
                            workOrdinal: workOrdinal,
                            anchorSeq: anchorSeq,
                            expanded: next
                        )
                        isExpanded = next
                    } label: {
                        HStack(spacing: 8) {
                            if isWorkActive {
                                if let glyph = liveActivityGlyph {
                                    OrbitMacPulsingLucideIcon(
                                        glyph: glyph,
                                        size: 14,
                                        isActive: !reduceMotion && OrbitMacAppVisibilityState.shared.isVisible
                                    )
                                    .foregroundStyle(palette.fgMuted)
                                    .frame(width: 16, height: 16)
                                } else {
                                    OrbitMacActivitySpinner(.inline)
                                        .frame(width: 16, height: 16)
                                }
                            } else if isThoughtOnly {
                                OrbitLucideIcon(.brain, size: 14)
                                    .foregroundStyle(
                                        OrbitStageTraceHierarchy.stepIconForeground(
                                            isHovered: isHeaderHovered,
                                            isError: false,
                                            in: palette
                                        )
                                    )
                                    .frame(width: 16, height: 16)
                            } else if hasFailure {
                                OrbitLucideIcon(.triangleAlert, size: 14)
                                    .foregroundStyle(palette.danger)
                                    .frame(width: 16, height: 16)
                            }

                            Text(headerTitle)
                                .font(.system(size: 13, weight: isWorkActive ? .medium : .regular))
                                .foregroundStyle(
                                    OrbitStageTraceHierarchy.foldHeaderForeground(
                                        isActive: isWorkActive,
                                        isHovered: isHeaderHovered,
                                        hasFailure: hasFailure,
                                        in: palette
                                    )
                                )
                                .lineLimit(1)
                                .truncationMode(.tail)

                            if isWorkActive, let startedAtMs = liveStartedAtMs {
                                OrbitMacLiveElapsedLabel(startedAtMs: startedAtMs)
                                    .fixedSize()
                                    .layoutPriority(2)
                            } else if showFailureBadge {
                                Text(
                                    "· " + OrbitL10n.fmtKey(
                                        "stage.failedCount",
                                        defaultValue: "%d failed",
                                        Int(summary.counts.unrecoveredFailureCount)
                                    )
                                )
                                .font(.system(size: 13, weight: .medium).monospacedDigit())
                                .foregroundStyle(palette.danger)
                                .fixedSize()
                                .layoutPriority(2)
                            }

                            OrbitMacDisclosureChevron(
                                isExpanded: effectiveExpanded,
                                isError: hasFailure,
                                isHovered: isHeaderHovered,
                                size: 11
                            )
                            .layoutPriority(2)
                        }
                        .frame(minHeight: 24)
                        .contentShape(Rectangle())
                        .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isHeaderHovered)
                    }
                    .buttonStyle(OrbitMacTactilePlainButtonStyle())
                    .onHover { hovering in
                        if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                            return
                        }
                        if isHeaderHovered != hovering {
                            isHeaderHovered = hovering
                        }
                    }
                    .zIndex(1)

                    OrbitMacCollapsibleRegion(
                        isExpanded: effectiveExpanded,
                        resetIdentity: "\(structuralScopeKey)#\(resetNonce)"
                    ) {
                        OrbitMacStepTimelineRail(
                            items: items,
                            cwd: cwd,
                            density: density,
                            isLiveActive: isWorkActive,
                            autoExpandErrors: !isWorkActive && summary.counts.unrecoveredFailureCount > 0,
                            foldHint: foldHint,
                            highlightQuery: highlightQuery,
                            router: router,
                            groupThoughtDurationMs: thoughtDurationMs,
                            scopeKey: structuralScopeKey,
                            anchorSeq: anchorSeq,
                            liveSubagents: liveSubagents,
                            subagentEntries: subagentEntries,
                            onAskSideQuestion: onAskSideQuestion
                        )
                        .padding(.top, 8)
                        .padding(.bottom, 4)
                    }
                }
            }
            .onAppear {
                if let saved = OrbitMacDisclosureCoordinator.shared.get(
                    agentId: agentId,
                    turnIndex: turnIndex,
                    workOrdinal: workOrdinal,
                    anchorSeq: anchorSeq
                ) {
                    hasManualOverride = true
                    if isExpanded != saved {
                        isExpanded = saved
                    }
                }
            }
            .onChange(of: disclosureScopeKey) { _, _ in
                let transition = OrbitMacStageLogic.resolveDisclosureScopeTransition(
                    previousStructuralKey: trackedStructuralKey,
                    previousConfirmedAnchorSeq: confirmedAnchorSeq,
                    nextStructuralKey: structuralScopeKey,
                    nextAnchorSeq: anchorSeq
                )
                trackedStructuralKey = structuralScopeKey
                confirmedAnchorSeq = transition.nextConfirmedAnchorSeq
                guard !transition.isSameScope else {
                    _ = OrbitMacDisclosureCoordinator.shared.get(
                        agentId: agentId,
                        turnIndex: turnIndex,
                        workOrdinal: workOrdinal,
                        anchorSeq: anchorSeq
                    )
                    return
                }

                resetNonce &+= 1
                if let saved = OrbitMacDisclosureCoordinator.shared.get(
                    agentId: agentId,
                    turnIndex: turnIndex,
                    workOrdinal: workOrdinal,
                    anchorSeq: anchorSeq
                ) {
                    hasManualOverride = true
                    isExpanded = saved
                } else {
                    hasManualOverride = false
                    isExpanded = OrbitMacDisclosureCoordinator.defaultExpanded(
                        mode: stepDisplayMode,
                        isWorkActive: isAutoExpandCandidate,
                        autoOpenForError: autoOpenForError
                    )
                }
            }
            .onChange(of: isAutoExpandCandidate) { _, candidate in
                guard !hasManualOverride else { return }

                switch stepDisplayMode {
                case .alwaysExpanded:
                    if !isExpanded {
                        isExpanded = true
                    }
                case .alwaysCollapsed:
                    if !candidate && !autoOpenForError && isExpanded {
                        resetNonce &+= 1
                        isExpanded = false
                    }
                case .expandActive:
                    if candidate {
                        if !isExpanded {
                            // Reconciling a stale cached session that is still live snaps open cleanly
                            // without replaying an entrance animation after switching tabs.
                            if wasAwaitingStaleRefresh {
                                resetNonce &+= 1
                            }
                            isExpanded = true
                        }
                    } else if !autoOpenForError && isExpanded {
                        if isAwaitingStaleRefresh || wasAwaitingStaleRefresh {
                            // Never replay a collapse animation when reconciling a stale snapshot.
                            resetNonce &+= 1
                        }
                        isExpanded = false
                    }
                }
            }
            .onChange(of: isAwaitingStaleRefresh) { _, next in
                wasAwaitingStaleRefresh = next
            }
            .onChange(of: stepDisplayMode) { _, nextMode in
                guard !hasManualOverride else { return }
                let target = OrbitMacDisclosureCoordinator.defaultExpanded(
                    mode: nextMode,
                    isWorkActive: !isAwaitingStaleRefresh
                        && !items.isEmpty
                        && ((isWorkActive && isTrailingLatest) || preserveExpandedForCompaction),
                    autoOpenForError: autoOpenForError
                )
                if isExpanded != target {
                    resetNonce &+= 1
                    isExpanded = target
                }
            }
            .onChange(of: autoOpenForError) { _, shouldOpen in
                guard shouldOpen, !hasManualOverride else { return }
                if !isExpanded {
                    isExpanded = true
                }
            }
        }
    }

    private var liveIndicatorHeader: some View {
        HStack(spacing: 8) {
            if let glyph = liveActivityGlyph {
                OrbitMacPulsingLucideIcon(
                    glyph: glyph,
                    size: 14,
                    isActive: !reduceMotion && OrbitMacAppVisibilityState.shared.isVisible
                )
                .foregroundStyle(palette.fgMuted)
                .frame(width: 16, height: 16)
            } else {
                OrbitMacActivitySpinner(.inline)
                    .frame(width: 16, height: 16)
            }
            Text(headerTitle)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(
                    OrbitStageTraceHierarchy.foldHeaderForeground(
                        isActive: true,
                        isHovered: false,
                        hasFailure: false,
                        in: palette
                    )
                )
                .lineLimit(1)
            if let startedAtMs = liveStartedAtMs {
                OrbitMacLiveElapsedLabel(startedAtMs: startedAtMs)
            }
        }
        .frame(minHeight: 24)
    }
}
