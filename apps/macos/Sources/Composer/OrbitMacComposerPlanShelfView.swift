import AppKit
import Foundation
import SwiftUI

// MARK: - Plan Shelf Extraction Logic (Rust SSOT Insights + Turn TodoWrite / update_plan Fallback)

public enum OrbitComposerPlanShelfLogic {
    private static let planToolNames: Set<String> = [
        "todowrite",
        "todo_write",
        "write_todos",
        "update_plan",
        "update_steps",
        "task_update",
        "taskupdate",
        "task_create",
        "taskcreate",
    ]

    /// Incremental scan outcome returned by `scanPlanStepsDelta(in:afterTurnIndex:afterMaxSeq:)`.
    struct IncrementalPlanScanResult {
        /// Newly discovered plan steps in the unscanned suffix, or `nil` if no plan tool call
        /// appeared since the previous watermark (allowing callers to preserve cached steps).
        let updatedSteps: [OrbitPlanStepItem]?
        let latestTurnIndex: UInt32?
        let highestScannedSeq: UInt64
    }

    /// Extracts the latest checklist steps for the docked Plan Shelf.
    /// Prefers authoritative Rust SSOT `insightsPlanSteps` when non-empty, and otherwise scans
    /// `turns` in reverse order for the most recent `TodoWrite` / `update_plan` tool call.
    public static func extractPlanShelf(
        from turns: [FfiStageTurn],
        insightsPlanSteps: [SessionPlanStepView] = []
    ) -> [OrbitPlanStepItem] {
        if !insightsPlanSteps.isEmpty {
            return insightsPlanSteps.map { step in
                OrbitPlanStepItem(
                    id: step.id,
                    title: step.title,
                    status: mapFfiStatus(step.status),
                    activeForm: step.activeForm,
                    updatedSeq: Int64(min(step.updatedSeq, UInt64(Int64.max)))
                )
            }
        }

        return scanPlanStepsDelta(
            in: turns,
            afterTurnIndex: nil,
            afterMaxSeq: 0
        ).updatedSteps ?? []
    }

    public static func extractPlanShelf(from turns: [FfiStageTurn]) -> [OrbitPlanStepItem] {
        extractPlanShelf(from: turns, insightsPlanSteps: [])
    }

    /// Incrementally scans only turns/tool calls newer than `(afterTurnIndex, afterMaxSeq)` so
    /// plan-less sessions do not re-scan every historical turn on each streamed tool call.
    static func scanPlanStepsDelta(
        in turns: [FfiStageTurn],
        afterTurnIndex: UInt32?,
        afterMaxSeq: UInt64
    ) -> IncrementalPlanScanResult {
        guard let lastTurn = turns.last else {
            return IncrementalPlanScanResult(
                updatedSteps: [],
                latestTurnIndex: nil,
                highestScannedSeq: 0
            )
        }

        var highestSeq = afterMaxSeq
        var foundSteps: [OrbitPlanStepItem]? = nil

        for turn in turns.reversed() {
            if let watermarkTurnIndex = afterTurnIndex, turn.turnIndex < watermarkTurnIndex {
                break
            }

            if turn.anchorSeq > highestSeq {
                highestSeq = turn.anchorSeq
            }

            var candidateItems: [FfiTimelineItem] = []
            for segment in turn.liveSegments {
                if case let .stepGroup(_, _, items, _, _, _, _, _, _, _, _, _) = segment {
                    candidateItems.append(contentsOf: items)
                }
            }
            candidateItems.append(contentsOf: turn.foldedSteps)

            for item in candidateItems.reversed() {
                guard case let .toolCall(seq, _, _, _, _, detail, _, _, _) = item else {
                    continue
                }
                if seq > highestSeq {
                    highestSeq = seq
                }
                if let watermarkTurnIndex = afterTurnIndex,
                   turn.turnIndex == watermarkTurnIndex,
                   seq <= afterMaxSeq {
                    continue
                }
                guard foundSteps == nil,
                      case let .generic(toolName, argumentsJson) = detail else {
                    continue
                }
                let normalizedTool = toolName
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                guard planToolNames.contains(normalizedTool) else { continue }
                let parsed = parsePlanSteps(fromArgumentsJson: argumentsJson, seq: seq)
                if !parsed.isEmpty {
                    foundSteps = parsed
                }
            }

            // Once a newer plan update has been discovered in the latest turn, we have already
            // captured the highest sequence in that turn and can stop immediately.
            if foundSteps != nil {
                break
            }
        }

        return IncrementalPlanScanResult(
            updatedSteps: foundSteps,
            latestTurnIndex: lastTurn.turnIndex,
            highestScannedSeq: highestSeq
        )
    }

    private static func mapFfiStatus(_ status: SessionPlanStepStatus) -> OrbitPlanInputStepStatus {
        switch status {
        case .pending: return .pending
        case .inProgress: return .inProgress
        case .completed: return .completed
        case .skipped: return .skipped
        case .failed: return .failed
        }
    }

    private static func parsePlanSteps(fromArgumentsJson json: String, seq: UInt64) -> [OrbitPlanStepItem] {
        guard let data = json.data(using: .utf8),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }

        let entries: [[String: Any]]? = (raw["todos"] as? [[String: Any]])
            ?? (raw["plan"] as? [[String: Any]])
            ?? (raw["steps"] as? [[String: Any]])
            ?? (raw["items"] as? [[String: Any]])

        guard let entries, !entries.isEmpty else { return [] }
        let safeSeq = Int64(min(seq, UInt64(Int64.max)))

        var out: [OrbitPlanStepItem] = []
        out.reserveCapacity(entries.count)
        for (idx, dict) in entries.enumerated() {
            let title = (dict["content"] as? String)
                ?? (dict["title"] as? String)
                ?? (dict["step"] as? String)
                ?? (dict["subject"] as? String)
                ?? ""
            let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanTitle.isEmpty else { continue }

            let rawId = (dict["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let id = (rawId?.isEmpty == false) ? (rawId ?? "step-\(idx)") : "step-\(idx)-\(cleanTitle.prefix(24))"
            let rawStatus = ((dict["status"] as? String) ?? "pending")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let status: OrbitPlanInputStepStatus = {
                switch rawStatus {
                case "in_progress", "in-progress", "running", "active":
                    return .inProgress
                case "completed", "done", "finished":
                    return .completed
                case "skipped", "canceled", "cancelled":
                    return .skipped
                case "failed", "error":
                    return .failed
                default:
                    return .pending
                }
            }()
            let activeForm = ((dict["activeForm"] as? String) ?? (dict["active_form"] as? String))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            out.append(
                OrbitPlanStepItem(
                    id: id,
                    title: cleanTitle,
                    status: status,
                    activeForm: (activeForm?.isEmpty == false) ? activeForm : nil,
                    updatedSeq: safeSeq
                )
            )
        }
        return out
    }
}

// MARK: - Docked Collapsible ToDo / Plan Checklist Shelf Above Composer

public struct OrbitMacComposerPlanShelfView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    @Bindable var stageStore: OrbitStageStore
    public var bottomSpacing: CGFloat

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var storedPreference: OrbitPlanShelfPreference?
    @State private var isHeaderHovered: Bool = false
    @State private var cachedScopeKey: String = ""
    @State private var cachedSteps: [OrbitPlanStepItem] = []
    @State private var cachedLatestAnchorSeq: Int64? = nil
    @State private var cachedSourceTurn: Int64? = nil
    @State private var cachedPlan: OrbitPlanDescription? = nil

    // Incremental turn scan watermark: prevents plan-less sessions from re-scanning every
    // historical turn on every tool call (`auxRevision` bump).
    @State private var lastScannedScopeKey: String = ""
    @State private var lastScannedPrependVersion: UInt64 = 0
    @State private var lastScannedTurnIndex: UInt32? = nil
    @State private var lastScannedMaxSeq: UInt64 = 0
    @State private var lastDerivedFromInsights: Bool = false

    private struct PlanDerivationKey: Equatable {
        let scope: String
        let stageMetadataVersion: UInt64
        let auxRevision: UInt64
        let outlineVersion: UInt64
        let totalTurnCount: UInt32
        let loadedTurnCount: Int
        let prependCommitVersion: UInt64
        let insightsPlanSteps: [SessionPlanStepView]
        let activityMode: OrbitPlanActivityMode
    }

    public init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        stageStore: OrbitStageStore,
        bottomSpacing: CGFloat = 0
    ) {
        self.store = store
        self.preferences = preferences
        self.stageStore = stageStore
        self.bottomSpacing = bottomSpacing
    }

    public var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let scope = stageStore.scope.storageKey
        let insightsPlanSteps = stageStore.insights?.planSteps ?? []
        let hasPendingDecisions = !stageStore.pendingPermissions.isEmpty
            || !stageStore.pendingQuestions.isEmpty
            || stageStore.pendingPlanApproval != nil
        let agent = stageStore.agentCard ?? store.activeAgent
        let hasPotentialPlanSteps = !insightsPlanSteps.isEmpty
            || (cachedScopeKey == scope && !cachedSteps.isEmpty)
        // Avoid observing `store.fleet.hostDetailsById` on the 95%+ of sessions that have no plan
        // steps at all; `agent?.hasArmedTimers` already mirrors timer presence on `stageStore.agentCard`.
        let activeGoal: FfiGoalRunRecord? = hasPotentialPlanSteps
            ? store.activeGoalForSession(hostId: stageStore.scope.hostId, agentId: stageStore.scope.agentId)
            : nil
        let armedTimersCount: Int = hasPotentialPlanSteps
            ? OrbitMacStageOverviewLogic.armedTimers(
                for: stageStore.scope.agentId,
                in: store.fleet.hostDetailsById[stageStore.scope.hostId]
            ).count
            : (agent?.hasArmedTimers == true ? 1 : 0)
        let activityMode = OrbitPlanShelfModel.resolveActivityMode(
            OrbitPlanActivityInput(
                isForegroundRunning: agent?.isForegroundRunning ?? false,
                hasPendingDecisions: hasPendingDecisions,
                isAwaitingPermission: agent?.isAwaitingPermission ?? false,
                hasBackgroundTasks: agent?.hasBackgroundTasks ?? false,
                hasRunningSubagents: agent?.hasRunningSubagents ?? false,
                hasArmedTimers: agent?.hasArmedTimers ?? false,
                activeSubagentsCount: stageStore.insights?.subagents.filter({ $0.status == .running }).count ?? 0,
                runningBackgroundTasksCount: stageStore.insights?.backgroundTasks.filter({ $0.status == .running }).count ?? 0,
                armedTimersCount: armedTimersCount,
                hasActiveGoal: activeGoal != nil
            )
        )
        // NEVER read `stageStore.revision` or `stageStore.turns` inside `body`: in normal plan-less
        // conversations (`insightsPlanSteps.isEmpty == true`), observing `revision` or `turns` would
        // invalidate this view 30×/sec on every streamed prose token. `orbit-client-core` increments
        // `auxRevision` whenever tool calls or `insights.planSteps` mutate, and `cachedOrderedTurnKeys`
        // mirrors `turns.count` under `@ObservationIgnored`.
        let derivationKey = PlanDerivationKey(
            scope: scope,
            stageMetadataVersion: stageStore.stageMetadataVersion,
            auxRevision: stageStore.auxRevision,
            outlineVersion: stageStore.outlineVersion,
            totalTurnCount: stageStore.totalTurnCount,
            loadedTurnCount: stageStore.cachedOrderedTurnKeys.count,
            prependCommitVersion: stageStore.prependCommitVersion,
            insightsPlanSteps: insightsPlanSteps,
            activityMode: activityMode
        )
        let plan = (cachedScopeKey == scope) ? cachedPlan : nil
        let sourceTurn = (cachedScopeKey == scope) ? cachedSourceTurn : nil
        let baselinePref = (cachedScopeKey == scope ? storedPreference : nil)
            ?? store.composerParity.planShelfCache.get(scope: scope)
        let effectivePref = OrbitPlanShelfModel.reconcile(
            previous: baselinePref,
            plan: plan,
            sourceTurn: sourceTurn
        )

        Group {
            if let plan, let pref = effectivePref, !pref.dismissed {
                let isOpen = pref.open && !hasPendingDecisions
                let progressRatio = plan.rows.isEmpty ? 0.0 : Double(plan.done) / Double(plan.rows.count)
                let summaryText = plan.headline?.title
                    ?? (plan.skipped > 0 ? OrbitL10n.tr("Finished") : OrbitL10n.tr("All steps completed"))
                let isActivelyRunning = plan.headline?.state == .running

                VStack(alignment: .leading, spacing: 0) {
                    // Compact Header Row
                    HStack(spacing: 8) {
                        Button {
                            guard !hasPendingDecisions else { return }
                            let next = OrbitPlanShelfModel.toggledOpen(preference: pref, plan: plan)
                            storedPreference = next
                            if store.composerParity.planShelfCache.get(scope: scope) != next {
                                store.composerParity.planShelfCache.save(scope: scope, preference: next)
                            }
                        } label: {
                            HStack(spacing: 8) {
                                OrbitMacPlanProgressRing(
                                    progress: progressRatio,
                                    allSettled: plan.allSettled,
                                    hasFailure: plan.hasFailure,
                                    isRunning: isActivelyRunning,
                                    palette: palette,
                                    reduceMotion: reduceMotion
                                )

                                Text(OrbitL10n.tr("plan.label", defaultValue: "Plan"))
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(palette.fgPrimary)

                                if !isOpen {
                                    Text("·")
                                        .font(.system(size: 12))
                                        .foregroundStyle(palette.fgFaint)

                                    Text(summaryText)
                                        .font(.system(size: 13))
                                        .foregroundStyle(
                                            plan.hasFailure
                                                ? palette.danger
                                                : (plan.allSettled ? palette.direct : palette.fgSecondary)
                                        )
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                }

                                Spacer(minLength: 6)

                                Text("\(plan.done) / \(plan.rows.count) \(OrbitL10n.tr("done"))")
                                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(plan.allSettled ? palette.direct : palette.fgMuted)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(
                                        (plan.allSettled ? palette.direct.opacity(0.12) : palette.subtleFill),
                                        in: Capsule()
                                    )

                                Image(systemName: "chevron.down")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(palette.fgMuted)
                                    .rotationEffect(.degrees(isOpen ? 180 : 0))
                                    .animation(OrbitMotion.resolve(OrbitMacDisclosureMotion.curve, reduceMotion: reduceMotion), value: isOpen)
                            }
                            .padding(.leading, 13)
                            .padding(.trailing, plan.canDismiss ? 6 : 13)
                            .frame(minHeight: 34)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(hasPendingDecisions)
                        .orbitPointingHandCursor(!hasPendingDecisions)

                        if plan.canDismiss {
                            Button {
                                var next = pref
                                next.dismissed = true
                                next.open = false
                                OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                                    storedPreference = next
                                    if store.composerParity.planShelfCache.get(scope: scope) != next {
                                        store.composerParity.planShelfCache.save(scope: scope, preference: next)
                                    }
                                }
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(palette.fgMuted)
                                    .frame(width: 22, height: 22)
                                    .background(palette.subtleFill.opacity(isHeaderHovered ? 1 : 0.6), in: Circle())
                            }
                            .buttonStyle(.plain)
                            .orbitPointingHandCursor()
                            .padding(.trailing, 8)
                            .help(OrbitL10n.tr("Dismiss Plan Checklist"))
                        }
                    }
                    .background(
                        isHeaderHovered && !hasPendingDecisions ? palette.subtleFill.opacity(0.55) : Color.clear,
                        in: UnevenRoundedRectangle(
                            topLeadingRadius: 16,
                            bottomLeadingRadius: isOpen ? 0 : 16,
                            bottomTrailingRadius: isOpen ? 0 : 16,
                            topTrailingRadius: 16,
                            style: .continuous
                        )
                    )
                    .onHover { isHeaderHovered = $0 }

                    // Expanded Checklist Body (bottom-anchored so checklist rows stay motionless
                    // while the top header glides smoothly down toward the stationary Composer).
                    OrbitMacCollapsibleRegion(
                        isExpanded: isOpen,
                        anchor: .bottom,
                        resetIdentity: scope,
                        showTopHairline: true
                    ) {
                        OrbitMacBoundedScrollBox(maxHeight: 176) {
                            VStack(alignment: .leading, spacing: 5) {
                                ForEach(plan.rows) { row in
                                    OrbitMacPlanStepRowView(
                                        row: row,
                                        palette: palette,
                                        reduceMotion: reduceMotion
                                    )
                                }
                            }
                            .padding(.horizontal, 13)
                            .padding(.vertical, 9)
                        }
                    }
                }
                .opacity(hasPendingDecisions ? 0.72 : 1.0)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .orbitLiquidGlassSurface(cornerRadius: 16)
                .padding(.bottom, bottomSpacing)
                .environment(\.orbitPalette, palette)
            }
        }
        .onChange(of: scope) { _, nextScope in
            if cachedScopeKey != nextScope {
                isHeaderHovered = false
                storedPreference = store.composerParity.planShelfCache.get(scope: nextScope)
            }
        }
        .onChange(of: derivationKey, initial: true) { _, nextKey in
            recomputeDerivedPlan(for: nextKey)
        }
    }

    private func recomputeDerivedPlan(for key: PlanDerivationKey) {
        let turns = stageStore.turns
        let scopeChanged = cachedScopeKey != key.scope
        let steps: [OrbitPlanStepItem]

        if !key.insightsPlanSteps.isEmpty {
            steps = OrbitComposerPlanShelfLogic.extractPlanShelf(
                from: [],
                insightsPlanSteps: key.insightsPlanSteps
            )
            lastDerivedFromInsights = true
            lastScannedScopeKey = key.scope
            lastScannedPrependVersion = key.prependCommitVersion
            lastScannedTurnIndex = nil
            lastScannedMaxSeq = 0
        } else {
            let needsFullScan: Bool = {
                if scopeChanged || lastScannedScopeKey != key.scope { return true }
                if lastDerivedFromInsights { return true }
                if lastScannedPrependVersion != key.prependCommitVersion { return true }
                guard let prevTurnIndex = lastScannedTurnIndex else { return true }
                guard let latestTurn = turns.last else { return true }
                return latestTurn.turnIndex < prevTurnIndex
            }()

            let scan = OrbitComposerPlanShelfLogic.scanPlanStepsDelta(
                in: turns,
                afterTurnIndex: needsFullScan ? nil : lastScannedTurnIndex,
                afterMaxSeq: needsFullScan ? 0 : lastScannedMaxSeq
            )
            lastDerivedFromInsights = false
            lastScannedScopeKey = key.scope
            lastScannedPrependVersion = key.prependCommitVersion
            lastScannedTurnIndex = scan.latestTurnIndex
            lastScannedMaxSeq = scan.highestScannedSeq

            if let updated = scan.updatedSteps {
                steps = updated
            } else if needsFullScan {
                steps = []
            } else {
                steps = cachedSteps
            }
        }

        let lastTurn = turns.last
        let latestAnchorSeq: Int64? = lastTurn.map { Int64(min($0.anchorSeq, UInt64(Int64.max))) }
        let sourceTurn: Int64? = lastTurn.map { Int64($0.turnIndex) }

        if scopeChanged {
            isHeaderHovered = false
        }
        let inputsChanged = scopeChanged
            || cachedSteps != steps
            || cachedLatestAnchorSeq != latestAnchorSeq
            || cachedSourceTurn != sourceTurn
            || cachedPlan?.activityMode != key.activityMode

        if inputsChanged {
            let nextPlan = OrbitPlanShelfModel.describePlan(
                steps: steps,
                activityMode: key.activityMode,
                latestTurnAnchorSeq: latestAnchorSeq
            )
            cachedScopeKey = key.scope
            if cachedSteps != steps { cachedSteps = steps }
            if cachedLatestAnchorSeq != latestAnchorSeq { cachedLatestAnchorSeq = latestAnchorSeq }
            if cachedSourceTurn != sourceTurn { cachedSourceTurn = sourceTurn }
            if cachedPlan != nextPlan { cachedPlan = nextPlan }
        }

        let baselinePref = (scopeChanged ? nil : storedPreference)
            ?? store.composerParity.planShelfCache.get(scope: key.scope)
        let reconciled = OrbitPlanShelfModel.reconcile(
            previous: baselinePref,
            plan: cachedPlan,
            sourceTurn: cachedSourceTurn
        )
        if storedPreference != reconciled {
            storedPreference = reconciled
        }
        if store.composerParity.planShelfCache.get(scope: key.scope) != reconciled {
            store.composerParity.planShelfCache.save(scope: key.scope, preference: reconciled)
        }
    }
}

private struct OrbitMacPlanProgressRing: View, Equatable {
    let progress: Double
    let allSettled: Bool
    let hasFailure: Bool
    let isRunning: Bool
    let palette: OrbitPalette
    let reduceMotion: Bool

    var body: some View {
        let clamped = min(max(progress, 0), 1)
        let ringTint: Color = hasFailure ? palette.danger : (allSettled ? palette.direct : palette.fgPrimary)

        ZStack {
            Circle()
                .stroke(palette.borderDefault, lineWidth: 2)

            Circle()
                .trim(from: 0, to: clamped)
                .stroke(ringTint, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion), value: clamped)

            if allSettled {
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .bold))
                    .scaleEffect(0.75)
                    .foregroundStyle(palette.direct)
            } else if hasFailure {
                Image(systemName: "exclamationmark")
                    .font(.system(size: 10, weight: .bold))
                    .scaleEffect(0.75)
                    .foregroundStyle(palette.danger)
            } else if isRunning {
                Circle()
                    .fill(palette.fgPrimary)
                    .frame(width: 4, height: 4)
            }
        }
        .frame(width: 15, height: 15)
    }
}

private struct OrbitMacPlanStepRowView: View, Equatable {
    let row: OrbitPlanPresentedRow
    let palette: OrbitPalette
    let reduceMotion: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            stepIcon
                .frame(width: 14, height: 18)

            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(row.title)
                    .font(.system(size: 13, weight: row.state == .running ? .medium : .regular))
                    .foregroundStyle(titleColor)
                    .strikethrough(row.state == .completed || row.state == .skipped, color: palette.fgFaint)
                    .fixedSize(horizontal: false, vertical: true)

                if let suffix = inlineStateLabel {
                    Text("(\(suffix))")
                        .font(.system(size: 11))
                        .foregroundStyle(row.state == .failed ? palette.danger : palette.fgMuted)
                }
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var stepIcon: some View {
        switch row.state {
        case .running:
            if reduceMotion {
                Image(systemName: "circle.inset.filled")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
            } else {
                OrbitMacActivitySpinner(.inline)
            }
        case .waiting:
            Image(systemName: "clock")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.warning)
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.direct)
        case .skipped:
            Image(systemName: "minus.circle")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.fgFaint)
        case .failed:
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.danger)
        case .pending:
            Image(systemName: "circle")
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(palette.fgFaint)
        }
    }

    private var titleColor: Color {
        switch row.state {
        case .running: return palette.fgPrimary
        case .completed, .skipped: return palette.fgMuted
        case .failed: return palette.danger
        case .pending, .waiting: return palette.fgSecondary
        }
    }

    private var inlineStateLabel: String? {
        switch row.state {
        case .waiting: return OrbitL10n.tr("Waiting")
        case .skipped: return OrbitL10n.tr("Skipped")
        case .failed: return OrbitL10n.tr("Failed")
        case .running, .completed, .pending: return nil
        }
    }
}
