import AppKit
import OrbitAppleCore
import OrbitAppleDesign
import OrbitAppleLogic
import SwiftUI

// MARK: - Unified Floating Bottom Dock Overlay (Main Stage Liquid Glass Parity for All Conversation Surfaces)

/// Floats pending decisions / banners + composer pill cleanly over the bottom scroll veil inside a
/// single `OrbitLiquidGlassGroup`, measuring live dock height into `controller.bottomDockInset` so
/// `OrbitMacStageBottomFadeMaskOverlay`, `OrbitMacStageBottomSpacer`, and `OrbitMacStageJumpToLatestOverlay`
/// track multi-line composer growth and approval cards with zero layout drift.
struct OrbitMacConversationFloatingDockOverlay<DockContent: View>: View {
    @Bindable var controller: OrbitMacStageConversationController
    var horizontalPadding: CGFloat = 14
    var bottomPadding: CGFloat = OrbitStageBottomDockLayout.bottomPadding
    @ViewBuilder let dockContent: () -> DockContent

    var body: some View {
        OrbitLiquidGlassGroup(spacing: 8) {
            dockContent()
        }
        .padding(.horizontal, horizontalPadding)
        .padding(.bottom, bottomPadding)
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear { syncDockInset(geo.size.height) }
                    .onChange(of: geo.size.height) { _, nextHeight in
                        syncDockInset(nextHeight)
                    }
            }
        )
    }

    private func syncDockInset(_ rawHeight: CGFloat) {
        let clamped = rawHeight.isFinite ? max(0, rawHeight) : 0
        if abs(controller.bottomDockInset - clamped) > 1.0 {
            controller.bottomDockInset = clamped
        }
    }
}

// MARK: - Unified Managed Conversation Surface (Managed Subagent & Mission Peer Split)

/// Canonical reusable conversation surface for any `OrbitStageStore`-backed session rendered inside
/// Inspector / secondary split panes (Managed Subagent, Mission Peer Split).
/// Reuses `OrbitMacStageConversationView` verbatim (120Hz `OrbitMacScrollViewObserver`, native
/// Liquid Glass user bubbles, collapsible step groups, full Markdown & math, cross-block selection,
/// bottom fade veil, floating Jump-to-Latest) paired with a floating Liquid Glass dock for pending
/// approvals, live stall banners, failover notices, and composer input.
struct OrbitMacManagedConversationSurface<EmptyOverlay: View, BottomDock: View>: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    @Bindable var controller: OrbitMacStageConversationController
    let scope: OrbitSessionScopeKey
    let showsEmptyOverlay: Bool
    @ViewBuilder let emptyOverlay: () -> EmptyOverlay
    @ViewBuilder let bottomDock: () -> BottomDock

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let stageStore = store.stagePool.existingStore(for: scope)

        ZStack(alignment: .bottom) {
            palette.canvas
                .ignoresSafeArea()

            if showsEmptyOverlay {
                emptyOverlay()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.bottom, max(56, controller.bottomDockInset))
            } else {
                OrbitMacStageConversationView(
                    store: store,
                    preferences: preferences,
                    controller: controller,
                    explicitScope: scope,
                    compactMode: true,
                    mountsInlineDecisionsDeck: false,
                    hasFloatingBottomDock: true
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .overlay(alignment: .bottom) {
            OrbitMacConversationFloatingDockOverlay(controller: controller) {
                VStack(spacing: 0) {
                    OrbitMacStageCompactDecisionFooter(
                        store: store,
                        preferences: preferences,
                        stageStore: stageStore,
                        scope: scope,
                        horizontalPadding: 0
                    )
                    bottomDock()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.canvas)
        .environment(\.orbitPalette, palette)
    }
}

// MARK: - Unified Ephemeral Conversation Surface (Provider-Native Subagent & `/btw` Side Question)

/// Canonical reusable conversation surface for turn streams not backed by `OrbitStageStore`
/// (Provider-Native Subagent transcripts and `/btw` Side Question threads).
/// Mounts the exact same AppKit 120Hz `OrbitMacScrollViewObserver` (native bottom pinning, scroll
/// physics calibration, cross-block drag selection), `OrbitMacStageBottomFadeMaskOverlay`,
/// `OrbitMacStageBottomSpacer`, `OrbitMacStageJumpToLatestOverlay`, and floating Liquid Glass
/// `OrbitMacConversationFloatingDockOverlay` as Main Stage.
struct OrbitMacStreamConversationSurface<StreamContent: View, EmptyOverlay: View, BottomDock: View>: View {
    @Bindable var preferences: OrbitMacWindowPreferences
    @Bindable var controller: OrbitMacStageConversationController
    let scopeKey: String
    let orderedTurnKeys: [String]
    let contentRevision: UInt64
    let isRunning: Bool
    let hasTurns: Bool
    var maxColumnWidth: CGFloat = 680
    var horizontalInset: CGFloat = 14
    var topPadding: CGFloat = 14
    var centersEmptyOverlay: Bool = true
    let anchorRegistry: OrbitMacStageTurnAnchorRegistry
    @ViewBuilder let content: () -> StreamContent
    @ViewBuilder let emptyOverlay: () -> EmptyOverlay
    @ViewBuilder let bottomDock: () -> BottomDock

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)

        ZStack(alignment: .bottom) {
            palette.canvas
                .ignoresSafeArea()

            if !hasTurns {
                if centersEmptyOverlay {
                    emptyOverlay()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding(.bottom, max(56, controller.bottomDockInset))
                } else {
                    ScrollView(.vertical) {
                        VStack(alignment: .leading, spacing: 0) {
                            emptyOverlay()
                        }
                        .frame(maxWidth: maxColumnWidth, alignment: .leading)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, horizontalInset)
                        .padding(.top, topPadding)

                        OrbitMacStageBottomSpacer(
                            controller: controller,
                            compactMode: true,
                            hasFloatingBottomDock: true,
                            isLastTurnStreamingWithoutFooter: false
                        )
                    }
                }
            } else {
                ZStack(alignment: .top) {
                    ScrollViewReader { proxy in
                        ScrollView(.vertical) {
                            VStack(spacing: 0) {
                                OrbitMacScrollViewObserver(
                                    scopeKey: scopeKey,
                                    turnsCount: orderedTurnKeys.count,
                                    turnsOrderVersion: UInt64(orderedTurnKeys.count),
                                    contentRevision: contentRevision,
                                    latestSeq: contentRevision,
                                    oldestLoadedSeq: 0,
                                    prependCommitVersion: 0,
                                    canPaginateTop: false,
                                    isLoadingOlderTurns: false,
                                    isTurnWindowingActive: orderedTurnKeys.count > OrbitMacStreamTurnWindowing.windowThresholdCount,
                                    shouldPreExpandWindowAtBottom: orderedTurnKeys.count > OrbitMacStreamTurnWindowing.windowThresholdCount,
                                    scrollToBottomNonce: controller.scrollToBottomNonce,
                                    scrollToTurnKey: controller.scrollToTurnKey,
                                    scrollToTurnNonce: controller.scrollToTurnNonce,
                                    orderedTurnKeys: orderedTurnKeys,
                                    anchorRegistry: anchorRegistry,
                                    onNearBottomChanged: { nearBottom in
                                        if controller.isNearBottom != nearBottom {
                                            controller.isNearBottom = nearBottom
                                        }
                                    },
                                    onActiveTurnChanged: { activeKey in
                                        if controller.activeVisibleTurnKey != activeKey {
                                            controller.activeVisibleTurnKey = activeKey
                                        }
                                    },
                                    onVisibleTurnWindowChanged: { nextWindow in
                                        if controller.visibleTurnWindow != nextWindow {
                                            controller.visibleTurnWindow = nextWindow
                                        }
                                    },
                                    onTopSafeAreaInsetChanged: { topInset in
                                        controller.updateTopSafeAreaInset(topInset)
                                    },
                                    onFallbackScrollToTurn: { key in
                                        withAnimation(.easeOut(duration: 0.2)) {
                                            proxy.scrollTo(key, anchor: .top)
                                        }
                                    },
                                    onReachedTop: { _ in }
                                )
                                .frame(height: 0)

                                VStack(alignment: .leading, spacing: 0) {
                                    content()
                                }
                                .id(scopeKey)
                                .frame(maxWidth: maxColumnWidth, alignment: .leading)
                                .frame(maxWidth: .infinity)
                                .padding(.horizontal, horizontalInset)
                                .padding(.top, topPadding)

                                OrbitMacStageBottomSpacer(
                                    controller: controller,
                                    compactMode: true,
                                    hasFloatingBottomDock: true,
                                    isLastTurnStreamingWithoutFooter: false
                                )
                            }
                            .coordinateSpace(name: OrbitMacTurnFrameReporter.coordinateSpaceName)
                        }
                        .orbitGlassScrollEdgeEffect(.top)
                    }

                    OrbitMacStageTopFadeMaskOverlay(
                        controller: controller,
                        canvasColor: palette.canvas,
                        compactMode: true,
                        fadeHeightOverride: topPadding
                    )

                    OrbitMacStageBottomFadeMaskOverlay(
                        controller: controller,
                        canvasColor: palette.canvas
                    )

                    OrbitMacStageJumpToLatestOverlay(
                        controller: controller,
                        stageStore: nil,
                        compactMode: true,
                        hasFloatingBottomDock: true,
                        hasTurnsOverride: hasTurns,
                        isRunningOverride: isRunning
                    )
                }
            }
        }
        .overlay(alignment: .bottom) {
            OrbitMacConversationFloatingDockOverlay(controller: controller) {
                bottomDock()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.canvas)
        .environment(\.orbitPalette, palette)
        .onChange(of: scopeKey) { _, _ in
            anchorRegistry.removeAll()
            controller.isNearBottom = true
            controller.visibleTurnWindow = nil
            controller.activeVisibleTurnKey = orderedTurnKeys.last
        }
    }
}

/// Shared off-screen placeholder helper for `OrbitMacStreamConversationSurface` callers (`/btw` and
/// Provider-Native Subagent transcripts). Collapses already-measured distant turns outside the live
/// scroll window to exact `anchorRegistry` heights so scroll offsets never shift by even `0.1pt`.
enum OrbitMacStreamTurnWindowing {
    static let windowThresholdCount = 24
    static let overscanTurns = 6
    static let pinnedTailTurns = 8

    static func mountedIndexRange(
        orderedTurnKeys: [String],
        visibleWindow: OrbitVisibleTurnWindow?,
        isNearBottom: Bool,
        scrollToTurnKey: String?
    ) -> ClosedRange<Int>? {
        let total = orderedTurnKeys.count
        guard total > windowThresholdCount else { return nil }
        guard let window = visibleWindow else {
            return isNearBottom
                ? max(0, total - (pinnedTailTurns + overscanTurns))...(total - 1)
                : nil
        }
        let firstKey = window.mountedFirstKey ?? window.firstKey
        let lastKey = window.mountedLastKey ?? window.lastKey
        guard let loIdx = orderedTurnKeys.firstIndex(of: firstKey),
              let hiIdx = orderedTurnKeys.firstIndex(of: lastKey) else {
            return nil
        }
        var lo = max(0, min(loIdx, hiIdx) - overscanTurns)
        var hi = min(total - 1, max(loIdx, hiIdx) + overscanTurns)
        if isNearBottom {
            lo = min(lo, max(0, total - pinnedTailTurns))
            hi = total - 1
        }
        if let target = scrollToTurnKey, let targetIdx = orderedTurnKeys.firstIndex(of: target) {
            lo = min(lo, max(0, targetIdx - 2))
            hi = max(hi, min(total - 1, targetIdx + 2))
        }
        return lo...max(lo, hi)
    }

    @MainActor
    static func collapsedHeight(
        forIndex index: Int,
        turnKey: String,
        isLastTurn: Bool,
        mountedRange: ClosedRange<Int>?,
        anchorRegistry: OrbitMacStageTurnAnchorRegistry
    ) -> CGFloat? {
        guard !isLastTurn, let mountedRange, !mountedRange.contains(index) else {
            return nil
        }
        guard let measured = anchorRegistry.frame(for: turnKey)?.height, measured > 12 else {
            return nil
        }
        return measured
    }
}

struct OrbitMacStreamOffscreenTurnPlaceholder: View, Equatable {
    let turnKey: String
    let height: CGFloat
    let topGap: CGFloat
    let anchorRegistry: OrbitMacStageTurnAnchorRegistry

    static func == (lhs: OrbitMacStreamOffscreenTurnPlaceholder, rhs: OrbitMacStreamOffscreenTurnPlaceholder) -> Bool {
        lhs.turnKey == rhs.turnKey
            && abs(lhs.height - rhs.height) <= 0.25
            && lhs.topGap == rhs.topGap
            && lhs.anchorRegistry === rhs.anchorRegistry
    }

    var body: some View {
        Color.clear
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .background(
                OrbitMacTurnFrameReporter(
                    turnKey: turnKey,
                    anchorRegistry: anchorRegistry
                )
            )
            .padding(.top, topGap)
    }
}

// MARK: - Pure `/btw` Side Question -> Stage Turn Projection (Reuses Stage Bubbles & Step Disclosures)

public struct OrbitProjectedSideQuestionTurn: Identifiable, Equatable, Sendable {
    public let id: String
    public let turnIndex: Int
    public let userMessage: OrbitSideQuestionMessage?
    public let assistantMessage: OrbitSideQuestionMessage?
    public let traceSteps: [OrbitSideQuestionTraceStep]
    public let writeBlockedReason: String?
    public let promoteInitialPrompt: String?
    public let isStreaming: Bool

    public var assistantText: String {
        assistantMessage?.text ?? ""
    }

    public var userPromptItem: FfiTimelineItem? {
        guard let userMessage else { return nil }
        return .userPrompt(
            seq: UInt64(turnIndex + 1),
            messageId: userMessage.id,
            text: userMessage.text,
            displayText: userMessage.text,
            slashDirective: nil,
            badges: [],
            inferredBadges: [],
            blocks: [],
            timestampMs: nil
        )
    }
}

public struct OrbitProjectedStepGroup: Equatable, Sendable {
    public let items: [FfiTimelineItem]
    public let summary: FfiWorkSummaryResult
    public let hasError: Bool
}

public enum OrbitSideQuestionTurnProjection {
    /// Pairs flat `[OrbitSideQuestionMessage]` into Main-Stage-compatible turns whose `id` stays
    /// anchored to `userMessage.id` across streaming arrival of the assistant reply, preventing
    /// SwiftUI identity resets, scroll jumps, or step-disclosure collapses.
    public static func buildTurns(
        messages: [OrbitSideQuestionMessage],
        threadTraceSteps: [OrbitSideQuestionTraceStep],
        isStreaming: Bool,
        threadWriteBlockedReason: String?,
        storageKey: String,
        stepsByEntryId: [String: [OrbitSideQuestionTraceStep]] = [:],
        writeBlockedByEntryId: [String: String] = [:]
    ) -> [OrbitProjectedSideQuestionTurn] {
        var rawPairs: [(user: OrbitSideQuestionMessage?, assistant: OrbitSideQuestionMessage?)] = []
        rawPairs.reserveCapacity((messages.count + 1) / 2)

        for msg in messages {
            if msg.isUser {
                rawPairs.append((user: msg, assistant: nil))
            } else if let lastIdx = rawPairs.indices.last, rawPairs[lastIdx].assistant == nil {
                rawPairs[lastIdx].assistant = msg
            } else {
                rawPairs.append((user: nil, assistant: msg))
            }
        }

        if rawPairs.isEmpty && isStreaming {
            rawPairs.append((user: nil, assistant: nil))
        }

        let fallbackPromotePrompt = messages.last(where: { $0.isUser })?.text
            ?? messages.last(where: { !$0.isUser && !$0.text.isEmpty })?.text

        var result: [OrbitProjectedSideQuestionTurn] = []
        result.reserveCapacity(rawPairs.count)

        for (idx, pair) in rawPairs.enumerated() {
            let isLastPair = idx == rawPairs.count - 1
            let isTurnStreaming = isStreaming && isLastPair

            let resolvedSteps: [OrbitSideQuestionTraceStep] = {
                if let assistant = pair.assistant {
                    let entryKey = assistant.entryId ?? assistant.id
                    if let live = stepsByEntryId[entryKey], !live.isEmpty, live.count >= assistant.steps.count {
                        return live
                    }
                    if !assistant.steps.isEmpty {
                        return assistant.steps
                    }
                    if isTurnStreaming {
                        return threadTraceSteps
                    }
                    return []
                }
                return isTurnStreaming ? threadTraceSteps : []
            }()

            let resolvedBlockedReason: String? = {
                if let assistant = pair.assistant {
                    if let direct = assistant.writeBlockedReason, !direct.isEmpty { return direct }
                    if let eid = assistant.entryId,
                       let byEntry = writeBlockedByEntryId[eid],
                       !byEntry.isEmpty {
                        return byEntry
                    }
                    if let byId = writeBlockedByEntryId[assistant.id], !byId.isEmpty {
                        return byId
                    }
                    if isLastPair,
                       let threadBlocked = threadWriteBlockedReason,
                       !threadBlocked.isEmpty {
                        return threadBlocked
                    }
                    return nil
                }
                if isLastPair, let threadBlocked = threadWriteBlockedReason, !threadBlocked.isEmpty {
                    return threadBlocked
                }
                return nil
            }()

            let turnId = pair.user?.id
                ?? pair.assistant?.id
                ?? "inflight-\(storageKey)-\(idx)"

            result.append(
                OrbitProjectedSideQuestionTurn(
                    id: turnId,
                    turnIndex: idx,
                    userMessage: pair.user,
                    assistantMessage: pair.assistant,
                    traceSteps: resolvedSteps,
                    writeBlockedReason: resolvedBlockedReason,
                    promoteInitialPrompt: pair.user?.text ?? fallbackPromotePrompt,
                    isStreaming: isTurnStreaming
                )
            )
        }

        return result
    }

    /// Projects `/btw` trace steps into canonical `[FfiTimelineItem]` + `FfiWorkSummaryResult` so
    /// `/btw` reuses Main Stage's `OrbitMacStepGroupDisclosure` (semantic icons, file-open targets,
    /// `stepDisplayMode` auto-expand/collapse, and live activity pulse).
    public static func projectStepGroup(
        steps: [OrbitSideQuestionTraceStep],
        turnIndex: Int,
        isStreaming: Bool
    ) -> OrbitProjectedStepGroup {
        var items: [FfiTimelineItem] = []
        items.reserveCapacity(steps.count)

        var readFileCount: UInt32 = 0
        var searchCount: UInt32 = 0
        var commandCount: UInt32 = 0
        var otherToolCount: UInt32 = 0
        var thoughtCount: UInt32 = 0
        var failedCount: UInt32 = 0
        var runningStep: OrbitSideQuestionTraceStep? = nil

        let seqBase = UInt64(max(1, turnIndex + 1)) * 1_000

        for (stepIdx, step) in steps.enumerated() {
            let seq = seqBase + UInt64(stepIdx + 1)
            let lowerKind = step.kind.lowercased()
            let lowerLabel = step.label.lowercased()
            if step.isRunning {
                runningStep = step
            }
            if step.isError {
                failedCount += 1
            }

            if lowerKind.contains("think") || lowerKind.contains("reason") {
                thoughtCount += 1
                let bodyText = (step.detail?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                    ? (step.detail ?? step.label)
                    : step.label
                items.append(
                    .assistantThinking(
                        seq: seq,
                        itemId: step.id,
                        text: bodyText,
                        headline: step.label,
                        timestampMs: nil
                    )
                )
                continue
            }

            let status: FfiToolStatus = step.isRunning ? .running : (step.isError ? .failed : .completed)
            let trimmedDetail = step.detail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let locations = trimmedDetail.isEmpty ? [] : OrbitSideQuestionTracePathLogic.extractLocations(from: trimmedDetail)
            let primaryLoc = locations.first
            let hasExpandableDetail = !trimmedDetail.isEmpty

            let detail: FfiToolCallDetail
            let descriptor: FfiToolStepDescriptor

            let isFileRead = lowerKind.contains("read")
                || lowerKind.contains("view")
                || lowerKind.contains("open")
                || (primaryLoc != nil && (lowerLabel.contains("read") || lowerLabel.contains("view") || lowerLabel.contains("inspect") || lowerLabel.contains("check")))
            let isSearch = lowerKind.contains("search")
                || lowerKind.contains("grep")
                || lowerKind.contains("glob")
                || lowerKind.contains("find")
                || lowerKind.contains("list")
            let isShell = lowerKind.contains("shell")
                || lowerKind.contains("bash")
                || lowerKind.contains("cmd")
                || lowerKind.contains("exec")
                || lowerKind.contains("command")

            if isFileRead {
                readFileCount += 1
                let path = primaryLoc?.path ?? (trimmedDetail.isEmpty ? step.label : trimmedDetail)
                let lineNum = primaryLoc?.line.map { UInt32(max(1, $0)) }
                detail = .fileRead(path: path, startLine: lineNum, endLine: lineNum)
                descriptor = FfiToolStepDescriptor(
                    kind: .fileRead,
                    verb: step.label,
                    target: primaryLoc?.displayText ?? path,
                    secondaryMeta: nil,
                    openPath: primaryLoc?.path ?? (trimmedDetail.isEmpty ? nil : path),
                    additions: 0,
                    deletions: 0,
                    exitCode: nil,
                    isRunning: step.isRunning,
                    isFailed: step.isError,
                    isDenied: false,
                    hasExpandableDetail: hasExpandableDetail,
                    iconKind: .fileRead
                )
            } else if isSearch {
                searchCount += 1
                let query = trimmedDetail.isEmpty ? step.label : trimmedDetail
                detail = .search(query: query, scope: nil)
                descriptor = FfiToolStepDescriptor(
                    kind: .search,
                    verb: step.label,
                    target: query,
                    secondaryMeta: nil,
                    openPath: primaryLoc?.path,
                    additions: 0,
                    deletions: 0,
                    exitCode: nil,
                    isRunning: step.isRunning,
                    isFailed: step.isError,
                    isDenied: false,
                    hasExpandableDetail: hasExpandableDetail,
                    iconKind: (lowerKind.contains("glob") || lowerKind.contains("file")) ? .searchFiles : .searchText
                )
            } else if isShell {
                commandCount += 1
                let cmd = trimmedDetail.isEmpty ? step.label : trimmedDetail
                detail = .shell(
                    command: cmd,
                    cwd: nil,
                    exitCode: step.isError ? 1 : (step.isRunning ? nil : 0),
                    outputPreview: trimmedDetail.isEmpty ? nil : trimmedDetail
                )
                descriptor = FfiToolStepDescriptor(
                    kind: .shell,
                    verb: step.label,
                    target: cmd,
                    secondaryMeta: nil,
                    openPath: primaryLoc?.path,
                    additions: 0,
                    deletions: 0,
                    exitCode: step.isError ? 1 : nil,
                    isRunning: step.isRunning,
                    isFailed: step.isError,
                    isDenied: false,
                    hasExpandableDetail: hasExpandableDetail,
                    iconKind: .shell
                )
            } else {
                otherToolCount += 1
                let iconKind: FfiToolIconKind = (lowerKind.contains("web") || lowerKind.contains("fetch")) ? .web : .generic
                detail = .generic(toolName: step.label, argumentsJson: trimmedDetail)
                descriptor = FfiToolStepDescriptor(
                    kind: .generic,
                    verb: step.label,
                    target: primaryLoc?.displayText ?? trimmedDetail,
                    secondaryMeta: nil,
                    openPath: primaryLoc?.path,
                    additions: 0,
                    deletions: 0,
                    exitCode: nil,
                    isRunning: step.isRunning,
                    isFailed: step.isError,
                    isDenied: false,
                    hasExpandableDetail: hasExpandableDetail,
                    iconKind: iconKind
                )
            }

            items.append(
                .toolCall(
                    seq: seq,
                    callId: step.id,
                    status: status,
                    summaryTitle: step.label,
                    previewBody: trimmedDetail.isEmpty ? nil : trimmedDetail,
                    detail: detail,
                    stepDescriptor: descriptor,
                    diffFiles: [],
                    timestampMs: nil
                )
            )
        }

        let actionSteps = readFileCount + searchCount + commandCount + otherToolCount
        let totalSteps = actionSteps + thoughtCount

        let counts = FfiTurnWorkCounts(
            editedFileCount: 0,
            createdFileCount: 0,
            commandCount: commandCount,
            readFileCount: readFileCount,
            searchCount: searchCount,
            subagentCount: 0,
            mcpServerCount: 0,
            otherToolCount: otherToolCount,
            thoughtCount: thoughtCount,
            narrationCount: 0,
            actionSteps: actionSteps,
            totalSteps: totalSteps,
            failedCount: failedCount,
            deniedCount: 0,
            unrecoveredFailureCount: failedCount,
            additions: 0,
            deletions: 0
        )

        let summaryLabel = buildSummaryLabel(
            readFileCount: readFileCount,
            searchCount: searchCount,
            commandCount: commandCount,
            otherToolCount: otherToolCount,
            thoughtCount: thoughtCount
        )
        let liveLabel = runningStep?.label ?? (isStreaming ? OrbitL10n.tr("Thinking…") : summaryLabel)
        let liveDetail = runningStep?.detail

        return OrbitProjectedStepGroup(
            items: items,
            summary: FfiWorkSummaryResult(
                counts: counts,
                label: summaryLabel,
                liveLabel: liveLabel,
                liveDetail: liveDetail,
                labelIncludesFailure: failedCount > 0
            ),
            hasError: failedCount > 0
        )
    }

    private static func buildSummaryLabel(
        readFileCount: UInt32,
        searchCount: UInt32,
        commandCount: UInt32,
        otherToolCount: UInt32,
        thoughtCount: UInt32
    ) -> String {
        var parts: [String] = []
        if readFileCount > 0 {
            parts.append(readFileCount == 1 ? OrbitL10n.tr("Read 1 file") : OrbitL10n.fmt("Read %d files", Int(readFileCount)))
        }
        if searchCount > 0 {
            parts.append(searchCount == 1 ? OrbitL10n.tr("1 search") : OrbitL10n.fmt("%d searches", Int(searchCount)))
        }
        if commandCount > 0 {
            parts.append(commandCount == 1 ? OrbitL10n.tr("Ran 1 command") : OrbitL10n.fmt("Ran %d commands", Int(commandCount)))
        }
        if otherToolCount > 0 {
            parts.append(otherToolCount == 1 ? OrbitL10n.tr("1 tool call") : OrbitL10n.fmt("%d tool calls", Int(otherToolCount)))
        }
        if parts.isEmpty {
            if thoughtCount > 0 {
                return OrbitL10n.tr("Thought")
            }
            return OrbitL10n.tr("Worked")
        }
        return parts.joined(separator: ", ")
    }

    /// Deterministic content revision hash so `OrbitMacScrollViewObserver` smoothly follows streaming
    /// deltas in `/btw` and Provider-Native subagent surfaces when pinned to bottom.
    public static func contentRevision(
        turns: [OrbitProjectedSideQuestionTurn],
        isStreaming: Bool
    ) -> UInt64 {
        var hasher = Hasher()
        hasher.combine(turns.count)
        hasher.combine(isStreaming)
        if let last = turns.last {
            hasher.combine(last.id)
            hasher.combine(last.userMessage?.text.utf8.count ?? 0)
            hasher.combine(last.assistantMessage?.id)
            hasher.combine(last.assistantText.utf8.count)
            hasher.combine(last.traceSteps.count)
            hasher.combine(last.traceSteps.last?.id)
            hasher.combine(last.traceSteps.last?.isRunning ?? false)
            hasher.combine(last.writeBlockedReason)
        }
        return UInt64(bitPattern: Int64(hasher.finalize()))
    }
}
