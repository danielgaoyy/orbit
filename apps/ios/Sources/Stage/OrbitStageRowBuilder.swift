import Foundation

// MARK: - Pure Row-Flattening Builder (H-09)

enum OrbitStageRowBuilder {
    static func flatten(
        turns: [FfiStageTurn],
        isLatestTurnActive: Bool,
        activeTurnKey: String? = nil,
        agentStatusLabel: String?,
        hasLiveBackgroundTasks: Bool,
        stepDisplayMode: OrbitStepDisplayMode,
        isPersonalAgentSession: Bool
    ) -> [StageDisplayRow] {
        let slices = flattenTurnRange(
            turns: turns,
            fromTurnIndex: 0,
            isLatestTurnActive: isLatestTurnActive,
            activeTurnKey: activeTurnKey,
            agentStatusLabel: agentStatusLabel,
            hasLiveBackgroundTasks: hasLiveBackgroundTasks,
            stepDisplayMode: stepDisplayMode,
            isPersonalAgentSession: isPersonalAgentSession
        )
        let total = slices.reduce(0) { $0 + $1.count }
        var rows: [StageDisplayRow] = []
        rows.reserveCapacity(total)
        for slice in slices {
            rows.append(contentsOf: slice)
        }
        return rows
    }

    static func firstStepBearingTurnKey(
        in turns: [FfiStageTurn],
        isPersonalAgentSession: Bool
    ) -> String? {
        turns.first(where: { turnHasSteps($0, isPersonalAgentSession: isPersonalAgentSession) })?.key
    }

    /// Flattens `turns[fromTurnIndex...]` into per-turn row slices so streaming tail updates
    /// only re-flatten the mutated tail turn(s) while preserving identical row IDs & spacing.
    static func flattenTurnRange(
        turns: [FfiStageTurn],
        fromTurnIndex: Int,
        isLatestTurnActive: Bool,
        activeTurnKey: String? = nil,
        agentStatusLabel: String?,
        hasLiveBackgroundTasks: Bool,
        stepDisplayMode: OrbitStepDisplayMode,
        isPersonalAgentSession: Bool,
        firstStepBearingTurnKeyOverride: String? = nil,
        hasFirstStepBearingOverride: Bool = false,
        hasPriorRows: Bool = false,
        existingIdLookup: ((String) -> Bool)? = nil
    ) -> [[StageDisplayRow]] {
        let start = max(0, min(fromTurnIndex, turns.count))
        guard start < turns.count else { return [] }

        var slices: [[StageDisplayRow]] = []
        slices.reserveCapacity(turns.count - start)

        let firstTurnKey = turns.first?.key
        let lastTurnKey = turns.last?.key
        let firstStepBearingTurnKey = hasFirstStepBearingOverride
            ? firstStepBearingTurnKeyOverride
            : Self.firstStepBearingTurnKey(in: turns, isPersonalAgentSession: isPersonalAgentSession)

        var seenIds: Set<String> = []
        var anyEmittedYet = hasPriorRows

        let resolvedActiveTurnKey: String? = {
            if let explicit = activeTurnKey?.trimmingCharacters(in: .whitespacesAndNewlines),
               !explicit.isEmpty,
               turns.contains(where: { $0.key == explicit }) {
                return explicit
            }
            return lastTurnKey
        }()

        for turnOffset in start..<turns.count {
            let turn = turns[turnOffset]
            var turnRows: [StageDisplayRow] = []
            turnRows.reserveCapacity(4)

            func appendRow(
                baseId: String,
                turn: FfiStageTurn,
                spacing: StageDisplayRowSpacing,
                kind: StageDisplayRowKind
            ) {
                var uniqueId = baseId
                let isTaken: (String) -> Bool = { candidate in
                    seenIds.contains(candidate) || (existingIdLookup?(candidate) == true)
                }
                if isTaken(uniqueId) {
                    var suffix = 2
                    while isTaken("\(baseId)#\(suffix)") {
                        suffix += 1
                    }
                    uniqueId = "\(baseId)#\(suffix)"
                }
                seenIds.insert(uniqueId)
                let resolvedSpacing: StageDisplayRowSpacing = anyEmittedYet ? spacing : .compactGap
                anyEmittedYet = true
                turnRows.append(StageDisplayRow(
                    id: uniqueId,
                    turnKey: turn.key,
                    turnAnchorSeq: turn.anchorSeq,
                    spacing: resolvedSpacing,
                    kind: kind
                ))
            }

            let isLastTurn = (turn.key == lastTurnKey)
            let isTurnActive = isLatestTurnActive && (turn.key == resolvedActiveTurnKey)
            let isFirstTurn = (turn.key == firstTurnKey)
            let isFirstStepBearingTurn = (turn.key == firstStepBearingTurnKey)
            let turnStableAnchor = stableTurnAnchorKey(for: turn)
            let turnTailAnchor = stableTurnTailAnchorKey(for: turn)
            let turnStartSpacing: StageDisplayRowSpacing = turnOffset == 0 ? .compactGap : .turnGap
            var emittedInTurn = false
            var emittedAssistantBody = false

            func appendTurnRow(
                baseId: String,
                turn: FfiStageTurn,
                spacing: StageDisplayRowSpacing,
                kind: StageDisplayRowKind
            ) {
                switch kind {
                case .prompt, .wakeup, .compaction, .changesBar, .turnFooter:
                    break
                case .stepGroup, .thinking, .tool, .markdownBlock, .diagram, .agentMessage, .personalAgentReportDetail, .notice, .liveCompaction, .trailingActivity:
                    emittedAssistantBody = true
                }
                appendRow(baseId: baseId, turn: turn, spacing: spacing, kind: kind)
            }

            func nextTurnSpacing(_ normal: StageDisplayRowSpacing) -> StageDisplayRowSpacing {
                if !emittedInTurn {
                    emittedInTurn = true
                    return turnStartSpacing
                }
                return normal
            }

            // Pure compaction command turn
            if turn.isCompactionCommand && effectiveDisplaySegments(for: turn, isPersonalAgentSession: isPersonalAgentSession).isEmpty && turn.terminalReply == nil {
                appendTurnRow(
                    baseId: "compaction::\(turnStableAnchor)",
                    turn: turn,
                    spacing: nextTurnSpacing(.sectionGap),
                    kind: (isTurnActive && turn.compactions.isEmpty)
                        ? .liveCompaction(startedAtMs: turn.startedAtMs)
                        : .compaction(label: OrbitL10n.tr("Context compacted"))
                )
                slices.append(turnRows)
                continue
            }

            // 1. User Prompt Bubble
            if let promptItem = turn.userPrompt,
               case let .userPrompt(promptSeq, _, text, displayText, slashDirective, badges, inferredBadges, blocks, timestampMs) = promptItem {
                let itemKey = stableItemKey(promptItem)
                appendTurnRow(
                    baseId: "prompt::\(itemKey)",
                    turn: turn,
                    spacing: nextTurnSpacing(.sectionGap),
                    kind: .prompt(
                        turnIndex: turn.turnIndex,
                        seq: promptSeq,
                        text: text,
                        displayText: displayText,
                        slashDirective: slashDirective,
                        badges: badges,
                        inferredBadges: inferredBadges,
                        blocks: blocks,
                        timestampMs: timestampMs
                    )
                )
            }

            // 2. Top-level Inter-Agent Message / Personal Agent Report Header
            var personalAgentDetailPayload: (itemKey: String, sourceHostId: String?, sourceAgentId: String?, sourceTitle: String?, text: String)? = nil
            if let agentMsg = turn.agentMessage,
               case let .agentMessage(_, _, kind, sourceAgentId, sourceHostId, sourceTitle, _, displaySourceAgentId, displaySourceHostId, displaySourceTitle, _, text, permissionContext, _, _, _, _, _, _, visibility, cleanText, _, _) = agentMsg {
                let isPersonalReport = isPersonalAgentSession && permissionContext == nil && kind != .heartbeat
                let isEmptyDirectDirective = !isPersonalReport
                    && visibility == .directPromptBubble
                    && permissionContext == nil
                    && OrbitSubagentDisplayLogic.sanitizeDelegatedDirectiveText(cleanText ?? text).isEmpty
                if (visibility != .hidden && !isEmptyDirectDirective) || isPersonalReport {
                    let itemKey = stableItemKey(agentMsg)
                    appendTurnRow(
                        baseId: isPersonalReport ? "pareport-hdr::\(itemKey)" : "agmsg::\(itemKey)",
                        turn: turn,
                        spacing: nextTurnSpacing(.sectionGap),
                        kind: .agentMessage(item: agentMsg, isPersonalAgentReport: isPersonalReport)
                    )
                    if isPersonalReport {
                        personalAgentDetailPayload = (
                            itemKey,
                            displaySourceHostId ?? sourceHostId,
                            displaySourceAgentId ?? sourceAgentId,
                            displaySourceTitle ?? sourceTitle,
                            cleanText ?? text
                        )
                    }
                }
            }

            // 3. Body: Prefer Wave 0 `displaySegments` when present (except Personal Agent sessions,
            // which preserve inline worker finish reports from `liveSegments`).
            let rawSegments = effectiveDisplaySegments(for: turn, isPersonalAgentSession: isPersonalAgentSession)
            let visibleSegments = OrbitStageFoldLogic.filterVisibleSegments(rawSegments)
            let trailingLabel = computeTrailingActivityLabel(
                turn: turn,
                rawSegments: visibleSegments,
                isTurnActive: isTurnActive,
                agentStatusLabel: agentStatusLabel,
                hasLiveBackgroundTasks: hasLiveBackgroundTasks
            )
            let workedFoldableFromSegments = OrbitStageFoldLogic.isTurnWorkedOnlyFoldableSettled(
                turn: turn,
                rawSegments: rawSegments,
                isTurnActive: isTurnActive
            )
            let combinedWorkedSteps: [FfiTimelineItem] = workedFoldableFromSegments
                ? OrbitStageFoldLogic.resolveCombinedWorkedSteps(for: turn, rawSegments: rawSegments)
                : turn.foldedSteps
            let workedFinalReply: FfiTimelineItem? = workedFoldableFromSegments
                ? OrbitStageFoldLogic.resolveWorkedFinalReply(for: turn, rawSegments: rawSegments)
                : turn.terminalReply
            let canFoldPreReplyWork = workedFinalReply != nil
                && !combinedWorkedSteps.isEmpty
                && (rawSegments.isEmpty || workedFoldableFromSegments)

            let effectiveWorkMs = OrbitStageFoldLogic.resolveEffectiveWorkDurationMs(turn: turn)

            if canFoldPreReplyWork {
                let firstItemKey = combinedWorkedSteps.first.map(stableItemKey) ?? turnStableAnchor
                // Unified `grp::` prefix keeps expansion state intact when a live turn settles.
                let groupId = "grp::\(firstItemKey)"
                let isThoughtOnly = OrbitStageFoldLogic.isThoughtOnlyGroup(
                    combinedWorkedSteps,
                    actionSteps: turn.workCounts.actionSteps
                )
                let unrecovered = OrbitStageFoldLogic.countTrailingUnrecoveredFailures(
                    items: combinedWorkedSteps,
                    foldHint: turn.foldHint,
                    summaryUnrecoveredCount: turn.workCounts.unrecoveredFailureCount
                )
                let isWorkedFoldable = (turn.foldHint?.isWorkedOnlyFoldable ?? false) || workedFoldableFromSegments
                let settled = OrbitStageFoldLogic.settledSummary(
                    items: combinedWorkedSteps,
                    rawSummaryLabel: turn.workSummaryLabel,
                    itemCount: combinedWorkedSteps.count,
                    isThoughtOnly: isThoughtOnly,
                    thoughtDurationMs: turn.thoughtDurationMs,
                    effectiveWorkDurationMs: effectiveWorkMs,
                    isWorkedOnlyFoldable: isWorkedFoldable
                )
                let summary = FfiWorkSummaryResult(
                    counts: turn.workCounts,
                    label: settled.label,
                    liveLabel: turn.workSummaryLiveLabel,
                    liveDetail: turn.workSummaryLiveDetail,
                    labelIncludesFailure: turn.workSummaryIncludesFailure
                )
                let keepOpenForTrailingFailure = turn.hasUnrecoveredError && unrecovered > 0
                appendTurnRow(
                    baseId: groupId,
                    turn: turn,
                    spacing: nextTurnSpacing(.sectionGap),
                    kind: .stepGroup(
                        groupId: groupId,
                        items: combinedWorkedSteps,
                        summary: summary,
                        settledLabel: settled.label,
                        settledDurationMs: nil,
                        labelIncludesDuration: settled.includesDuration,
                        unrecoveredFailureCount: unrecovered,
                        fallbackLiveLabel: turn.workSummaryLiveLabel,
                        fallbackLiveDetail: turn.workSummaryLiveDetail,
                        startedAtMs: turn.startedAtMs,
                        latestActivityMs: nil,
                        stepDisplayMode: stepDisplayMode,
                        keepOpenForTrailingFailure: keepOpenForTrailingFailure,
                        isAutoExpandCandidate: false,
                        isLiveActive: false,
                        showInlineDiffStat: false,
                        isFirstStepBearingTurn: isFirstStepBearingTurn,
                        isFirstTurn: isFirstTurn,
                        foldHint: turn.foldHint,
                        itemsDigest: stepGroupItemsDigest(combinedWorkedSteps)
                    )
                )

                for noticeItem in turn.notices {
                    if case let .notice(seq, level, message, retry, _) = noticeItem {
                        appendTurnRow(
                            baseId: "notice::seq-\(seq)",
                            turn: turn,
                            spacing: nextTurnSpacing(.blockGap),
                            kind: .notice(level: level, message: message, retry: retry)
                        )
                    }
                }

                if let replyItem = workedFinalReply {
                    appendAssistantMessageRows(
                        item: replyItem,
                        turn: turn,
                        nextSpacing: { nextTurnSpacing($0) },
                        append: appendTurnRow
                    )
                }
            } else if !visibleSegments.isEmpty || trailingLabel != nil {
                for (segIdx, segment) in visibleSegments.enumerated() {
                    switch segment {
                    case let .stepGroup(_, _, items, summary, thoughtDurationMs, workDurationMs, segStartedAtMs, segLatestActivityMs, hasFollowingContent, hasRunningStep, _, segFoldHint):
                        let isLastVisible = (segIdx == visibleSegments.count - 1)
                        let effectiveFoldHint = segFoldHint ?? (isLastVisible ? turn.foldHint : nil)
                        let unrecovered = OrbitStageFoldLogic.countTrailingUnrecoveredFailures(
                            items: items,
                            foldHint: effectiveFoldHint,
                            summaryUnrecoveredCount: summary.counts.unrecoveredFailureCount
                        )
                        let isSegLiveActive = OrbitAgentLogic.isStepGroupLiveActive(
                            isTurnActive: isTurnActive,
                            hasFollowingContent: hasFollowingContent,
                            hasRunningStep: hasRunningStep,
                            isLastVisibleSegment: isLastVisible,
                            unrecoveredFailureCount: unrecovered
                        )
                        let keepOpenForTrailingFailure = !isSegLiveActive && !hasFollowingContent && unrecovered > 0
                        let isAutoExpandCandidate = OrbitStepGroupExpansionLogic.isAutoExpandCandidate(
                            stepDisplayMode: stepDisplayMode,
                            isLiveActive: isSegLiveActive,
                            hasFollowingContent: hasFollowingContent,
                            isLastVisibleSegment: isLastVisible,
                            isLastTurn: isLastTurn,
                            itemCount: items.count
                        )
                        // Always keep the outer step-group disclosure container across all three modes
                        // (`always_collapsed` / `expand_active` / `always_expanded`) so outer-only auto-expand,
                        // 300ms settle debounce, inner earlier-step folding, and manual collapse stay intact
                        // with a stable `grp::` row ID.
                        let firstItemKey = items.first.map(stableItemKey) ?? "\(turnStableAnchor)-sg\(segIdx)"
                        let groupId = "grp::\(firstItemKey)"
                        let isThoughtOnly = OrbitStageFoldLogic.isThoughtOnlyGroup(
                            items,
                            actionSteps: summary.counts.actionSteps
                        )
                        let combinedDurationMs: Int64? = {
                            if isThoughtOnly { return nil }
                            let sum = max(0, workDurationMs ?? 0) + max(0, thoughtDurationMs ?? 0)
                            if sum > 0 { return sum }
                            return effectiveWorkMs
                        }()
                        let settled = OrbitStageFoldLogic.settledSummary(
                            items: items,
                            rawSummaryLabel: summary.label,
                            itemCount: items.count,
                            isThoughtOnly: isThoughtOnly,
                            thoughtDurationMs: thoughtDurationMs,
                            effectiveWorkDurationMs: combinedDurationMs,
                            isWorkedOnlyFoldable: effectiveFoldHint?.isWorkedOnlyFoldable ?? false
                        )
                        appendTurnRow(
                            baseId: groupId,
                            turn: turn,
                            spacing: nextTurnSpacing(.sectionGap),
                            kind: .stepGroup(
                                groupId: groupId,
                                items: items,
                                summary: summary,
                                settledLabel: settled.label,
                                settledDurationMs: nil,
                                labelIncludesDuration: settled.includesDuration,
                                unrecoveredFailureCount: unrecovered,
                                fallbackLiveLabel: turn.workSummaryLiveLabel,
                                fallbackLiveDetail: turn.workSummaryLiveDetail,
                                startedAtMs: segStartedAtMs ?? turn.startedAtMs,
                                latestActivityMs: segLatestActivityMs,
                                stepDisplayMode: stepDisplayMode,
                                keepOpenForTrailingFailure: keepOpenForTrailingFailure,
                                isAutoExpandCandidate: isAutoExpandCandidate,
                                isLiveActive: isSegLiveActive,
                                showInlineDiffStat: isTurnActive,
                                isFirstStepBearingTurn: isFirstStepBearingTurn,
                                isFirstTurn: isFirstTurn,
                                foldHint: effectiveFoldHint,
                                itemsDigest: stepGroupItemsDigest(items)
                            )
                        )

                    case let .assistantMessage(_, item):
                        appendAssistantMessageRows(
                            item: item,
                            turn: turn,
                            nextSpacing: { nextTurnSpacing($0) },
                            append: appendTurnRow
                        )

                    case let .agentMessage(_, item):
                        let itemKey = stableItemKey(item)
                        if case let .agentMessage(_, _, kind, sourceAgentId, sourceHostId, sourceTitle, _, displaySourceAgentId, displaySourceHostId, displaySourceTitle, _, text, permissionContext, _, _, _, _, _, _, visibility, cleanText, _, _) = item {
                            let isPersonalReport = isPersonalAgentSession && permissionContext == nil && kind != .heartbeat
                            if isPersonalReport {
                                appendTurnRow(
                                    baseId: "pareport-hdr::\(itemKey)",
                                    turn: turn,
                                    spacing: nextTurnSpacing(.sectionGap),
                                    kind: .agentMessage(item: item, isPersonalAgentReport: true)
                                )
                                appendTurnRow(
                                    baseId: "pareport-dtl::\(itemKey)",
                                    turn: turn,
                                    spacing: nextTurnSpacing(.compactGap),
                                    kind: .personalAgentReportDetail(
                                        sourceHostId: displaySourceHostId ?? sourceHostId,
                                        sourceAgentId: displaySourceAgentId ?? sourceAgentId,
                                        sourceTitle: displaySourceTitle ?? sourceTitle,
                                        text: cleanText ?? text
                                    )
                                )
                            } else if visibility != .hidden {
                                let isEmptyDirectDirective = visibility == .directPromptBubble
                                    && permissionContext == nil
                                    && OrbitSubagentDisplayLogic.sanitizeDelegatedDirectiveText(cleanText ?? text).isEmpty
                                if !isEmptyDirectDirective {
                                    appendTurnRow(
                                        baseId: "agmsg::\(itemKey)",
                                        turn: turn,
                                        spacing: nextTurnSpacing(.sectionGap),
                                        kind: .agentMessage(item: item, isPersonalAgentReport: false)
                                    )
                                }
                            }
                        }

                    case let .notice(_, item):
                        if case let .notice(seq, level, message, retry, _) = item {
                            appendTurnRow(
                                baseId: "notice::seq-\(seq)",
                                turn: turn,
                                spacing: nextTurnSpacing(.blockGap),
                                kind: .notice(level: level, message: message, retry: retry)
                            )
                        }

                    case let .compaction(segKey, label):
                        let cleanKey = stableSegmentKey(segKey, fallbackAnchor: turnStableAnchor, index: segIdx, tag: "cmp")
                        if OrbitStageParityLogic.isLiveCompactionSegment(key: segKey, label: label) {
                            if isTurnActive {
                                appendTurnRow(
                                    baseId: "compaction::\(cleanKey)",
                                    turn: turn,
                                    spacing: nextTurnSpacing(.sectionGap),
                                    kind: .liveCompaction(
                                        startedAtMs: turn.trailingActivityStartedAtMs ?? turn.latestActivityMs ?? turn.startedAtMs
                                    )
                                )
                            }
                        } else {
                            appendTurnRow(
                                baseId: "compaction::\(cleanKey)",
                                turn: turn,
                                spacing: nextTurnSpacing(.sectionGap),
                                kind: .compaction(label: OrbitStageLocalization.localizeCompactionLabel(label))
                            )
                        }

                    case let .wakeup(segKey, label):
                        let cleanKey = stableSegmentKey(segKey, fallbackAnchor: turnStableAnchor, index: segIdx, tag: "wk")
                        appendTurnRow(
                            baseId: "wakeup::\(cleanKey)",
                            turn: turn,
                            spacing: nextTurnSpacing(.sectionGap),
                            kind: .wakeup(label: OrbitStageLocalization.localizeWakeupLabel(label))
                        )
                    }
                }

                if let trailingLabel {
                    appendTurnRow(
                        baseId: "trailing::\(turnStableAnchor)",
                        turn: turn,
                        spacing: nextTurnSpacing(.compactGap),
                        kind: .trailingActivity(
                            label: trailingLabel,
                            startedAtMs: turn.trailingActivityStartedAtMs ?? turn.startedAtMs
                        )
                    )
                }
            } else {
                for noticeItem in turn.notices {
                    if case let .notice(seq, level, message, retry, _) = noticeItem {
                        appendTurnRow(
                            baseId: "notice::seq-\(seq)",
                            turn: turn,
                            spacing: nextTurnSpacing(.blockGap),
                            kind: .notice(level: level, message: message, retry: retry)
                        )
                    }
                }

                if let replyItem = turn.terminalReply {
                    appendAssistantMessageRows(
                        item: replyItem,
                        turn: turn,
                        nextSpacing: { nextTurnSpacing($0) },
                        append: appendTurnRow
                    )
                }
            }

            // 4. Personal Agent Report Collapsible Detail
            if let detail = personalAgentDetailPayload {
                appendTurnRow(
                    baseId: "pareport-dtl::\(detail.itemKey)",
                    turn: turn,
                    spacing: nextTurnSpacing(.compactGap),
                    kind: .personalAgentReportDetail(
                        sourceHostId: detail.sourceHostId,
                        sourceAgentId: detail.sourceAgentId,
                        sourceTitle: detail.sourceTitle,
                        text: detail.text
                    )
                )
            }

            // 5. Turn-End Aggregated File Changes Bar (anchored to tail item for prepend stability)
            if !isTurnActive && !turn.turnDiffs.isEmpty {
                appendTurnRow(
                    baseId: "changes::\(turnTailAnchor)",
                    turn: turn,
                    spacing: nextTurnSpacing(.blockGap),
                    kind: .changesBar(diffs: turn.turnDiffs)
                )
            }

            // 6. Settled Turn Footer (copy, quote, fork, timestamp, compact duration)
            let replyText = resolveFooterReplyText(turn: turn)
            let hasFooterBody = !isTurnActive && (replyText != nil || turn.completedAtMs != nil)
            let hasAssistantBody = emittedAssistantBody || turn.hasVisibleBody || replyText != nil
            if hasFooterBody && hasAssistantBody {
                appendTurnRow(
                    baseId: "footer::\(turnTailAnchor)",
                    turn: turn,
                    spacing: nextTurnSpacing(.compactGap),
                    kind: .turnFooter(
                        isTurnActive: isTurnActive,
                        startedAtMs: turn.startedAtMs,
                        completedAtMs: turn.completedAtMs,
                        turnDurationMs: turn.turnDurationMs,
                        workDurationMs: effectiveWorkMs ?? turn.workDurationMs,
                        thoughtDurationMs: turn.thoughtDurationMs,
                        replyText: replyText,
                        forkUpToSeq: turn.forkUpToSeq,
                        isLastTurn: isLastTurn
                    )
                )
            }

            slices.append(turnRows)
        }

        return slices
    }

    static func firstRowId(forTurnKey turnKey: String, in rows: [StageDisplayRow]) -> String? {
        rows.first(where: { $0.turnKey == turnKey })?.id
    }
}
