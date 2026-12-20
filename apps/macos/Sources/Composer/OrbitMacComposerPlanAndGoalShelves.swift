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

        for turn in turns.reversed() {
            var candidateItems: [FfiTimelineItem] = []
            for segment in turn.liveSegments {
                if case let .stepGroup(_, _, items, _, _, _, _, _, _, _, _, _) = segment {
                    candidateItems.append(contentsOf: items)
                }
            }
            candidateItems.append(contentsOf: turn.foldedSteps)

            for item in candidateItems.reversed() {
                guard case let .toolCall(seq, _, _, _, _, detail, _, _, _) = item,
                      case let .generic(toolName, argumentsJson) = detail else {
                    continue
                }
                let normalizedTool = toolName
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                guard planToolNames.contains(normalizedTool) else { continue }
                let parsed = parsePlanSteps(fromArgumentsJson: argumentsJson, seq: seq)
                if !parsed.isEmpty {
                    return parsed
                }
            }
        }
        return []
    }

    public static func extractPlanShelf(from turns: [FfiStageTurn]) -> [OrbitPlanStepItem] {
        extractPlanShelf(from: turns, insightsPlanSteps: [])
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

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var storedPreference: OrbitPlanShelfPreference?
    @State private var isHeaderHovered: Bool = false
    @State private var cachedScopeKey: String = ""
    @State private var cachedSteps: [OrbitPlanStepItem] = []
    @State private var cachedLatestAnchorSeq: Int64? = nil
    @State private var cachedSourceTurn: Int64? = nil
    @State private var cachedPlan: OrbitPlanDescription? = nil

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
        stageStore: OrbitStageStore
    ) {
        self.store = store
        self.preferences = preferences
        self.stageStore = stageStore
    }

    public var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let scope = stageStore.scope.storageKey
        let insightsPlanSteps = stageStore.insights?.planSteps ?? []
        let hasPendingDecisions = !stageStore.pendingPermissions.isEmpty
            || !stageStore.pendingQuestions.isEmpty
            || stageStore.pendingPlanApproval != nil
        let agent = store.activeAgent ?? stageStore.agentCard
        let activeGoal = store.activeGoalForSession(hostId: stageStore.scope.hostId, agentId: stageStore.scope.agentId)
        let armedTimersCount = OrbitMacStageOverviewLogic.armedTimers(
            for: stageStore.scope.agentId,
            in: store.fleet.hostDetailsById[stageStore.scope.hostId]
        ).count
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

                                Text(OrbitL10n.tr("Plan"))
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
                    .background(isHeaderHovered && !hasPendingDecisions ? palette.subtleFill.opacity(0.55) : Color.clear)
                    .onHover { isHeaderHovered = $0 }

                    // Expanded Checklist Body (bottom-anchored so checklist rows stay motionless
                    // while the top header glides smoothly down toward the stationary Composer).
                    OrbitMacCollapsibleRegion(
                        isExpanded: isOpen,
                        anchor: .bottom,
                        resetIdentity: scope,
                        showTopHairline: true
                    ) {
                        ScrollView(.vertical, showsIndicators: true) {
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
                        .frame(maxHeight: 176)
                    }
                }
                .opacity(hasPendingDecisions ? 0.72 : 1.0)
                .orbitLiquidGlassSurface(cornerRadius: 16)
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
        let steps: [OrbitPlanStepItem]
        if !key.insightsPlanSteps.isEmpty {
            steps = OrbitComposerPlanShelfLogic.extractPlanShelf(
                from: [],
                insightsPlanSteps: key.insightsPlanSteps
            )
        } else {
            steps = OrbitComposerPlanShelfLogic.extractPlanShelf(
                from: stageStore.turns,
                insightsPlanSteps: []
            )
        }

        let lastTurn = stageStore.turns.last
        let latestAnchorSeq: Int64? = lastTurn.map { Int64(min($0.anchorSeq, UInt64(Int64.max))) }
        let sourceTurn: Int64? = lastTurn.map { Int64($0.turnIndex) }

        let scopeChanged = cachedScopeKey != key.scope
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
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.72)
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

// MARK: - Docked Collapsible Autonomous Goal Shelf Above Composer

public struct OrbitMacComposerGoalShelfView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    public let hostId: String
    public let agentId: String

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var cachedScopeKey: String = ""
    @State private var cachedLatestAnchorSeq: Int64? = nil
    @State private var storedPreference: OrbitGoalShelfPreference?
    @State private var isHovered: Bool = false
    @State private var isActionBusy: Bool = false
    @State private var autoDismissTask: Task<Void, Never>?

    private struct GoalAnchorKey: Equatable {
        let scope: String
        let stageMetadataVersion: UInt64
        let outlineVersion: UInt64
        let totalTurnCount: UInt32
        let lastTurnKey: String?
    }

    public init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        hostId: String,
        agentId: String
    ) {
        self.store = store
        self.preferences = preferences
        self.hostId = hostId
        self.agentId = agentId
    }

    public var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let scope = "\(hostId)::\(agentId)"
        let goal = store.dockGoalForSession(hostId: hostId, agentId: agentId)
        let stageStore = store.stagePool.existingStore(for: OrbitSessionScopeKey(hostId: hostId, agentId: agentId))
        let hasPendingDecisions = (stageStore?.pendingPermissions.isEmpty == false)
            || (stageStore?.pendingQuestions.isEmpty == false)
            || (stageStore?.pendingPlanApproval != nil)
        let anchorKey = GoalAnchorKey(
            scope: scope,
            stageMetadataVersion: stageStore?.stageMetadataVersion ?? 0,
            outlineVersion: stageStore?.outlineVersion ?? 0,
            totalTurnCount: stageStore?.totalTurnCount ?? 0,
            lastTurnKey: stageStore?.cachedOrderedTurnKeys.last
        )
        let latestAnchorSeq: Int64? = (cachedScopeKey == scope) ? cachedLatestAnchorSeq : nil
        let shelfRecord = goal.map(Self.toShelfRecord)
        let baselinePref = (cachedScopeKey == scope ? storedPreference : nil)
            ?? store.composerParity.goalShelfCache.get(scope: scope)
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        let effectivePref = OrbitGoalShelfModel.reconcile(
            previous: baselinePref,
            goal: shelfRecord,
            latestTurnAnchorSeq: latestAnchorSeq,
            isDismissed: { store.sidebarPrefs.dismissedGoalIds.contains($0) },
            nowMs: nowMs
        )
        let syncId = "\(scope)::\(goal?.goalId ?? "none")::\(goal?.status.hashValue ?? 0)::\(goal?.updatedAtMs ?? 0)::\(latestAnchorSeq ?? -1)::\(store.sidebarPrefs.dismissedGoalIds.count)"
        let shouldAutoDismiss = OrbitGoalShelfModel.shouldScheduleAutoDismiss(
            preference: effectivePref,
            isHovered: isHovered
        ) && !hasPendingDecisions

        Group {
            if let goal, let pref = effectivePref, !pref.dismissed {
                let isOpen = pref.open && !hasPendingDecisions
                let isControllable = goal.status == .running || goal.status == .verifying || goal.status == .paused
                let isPaused = goal.status == .paused
                let isFailed = goal.status == .failed
                let isCanceled = goal.status == .canceled
                let isVerifying = goal.status == .verifying
                let isFinished = !isControllable
                let passedCount = goal.criteria.filter(\.passed).count
                let totalCount = goal.criteria.count
                let collapsedSummary = collapsedHeaderSummary(for: goal)

                VStack(alignment: .leading, spacing: 0) {
                    // Header Bar
                    HStack(spacing: 6) {
                        Button {
                            guard !hasPendingDecisions else { return }
                            var next = pref
                            next.open.toggle()
                            if next.open {
                                next.settledLive = false
                            }
                            cachedScopeKey = scope
                            storedPreference = next
                            if store.composerParity.goalShelfCache.get(scope: scope) != next {
                                store.composerParity.goalShelfCache.save(scope: scope, preference: next)
                            }
                        } label: {
                            HStack(spacing: 7) {
                                goalStatusIcon(for: goal.status, palette: palette)
                                    .frame(width: 15, height: 15)

                                Text(goalStatusLabel(for: goal.status))
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(goalStatusColor(for: goal.status, palette: palette))

                                if !isOpen {
                                    Text("·")
                                        .font(.system(size: 12))
                                        .foregroundStyle(palette.fgFaint)

                                    Text(collapsedSummary)
                                        .font(.system(size: 13))
                                        .foregroundStyle(
                                            isFailed ? palette.danger.opacity(0.92) : (isCanceled ? palette.fgMuted : palette.fgSecondary)
                                        )
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                }

                                Spacer(minLength: 6)

                                if totalCount > 0 {
                                    Text("\(passedCount)/\(totalCount)")
                                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(
                                            isFailed ? palette.danger : (passedCount == totalCount ? palette.direct : palette.fgMuted)
                                        )
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(palette.subtleFill, in: Capsule())
                                }

                                if goal.maxIterations > 0 {
                                    Text("\(goal.currentIteration)/\(goal.maxIterations)")
                                        .font(.system(size: 11, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(palette.fgFaint)
                                }

                                goalElapsedView(goal: goal, palette: palette)

                                Image(systemName: "chevron.down")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(palette.fgMuted)
                                    .rotationEffect(.degrees(isOpen ? 180 : 0))
                                    .animation(OrbitMotion.resolve(OrbitMacDisclosureMotion.curve, reduceMotion: reduceMotion), value: isOpen)
                            }
                            .padding(.leading, 13)
                            .padding(.trailing, 4)
                            .frame(minHeight: 34)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(hasPendingDecisions)
                        .orbitPointingHandCursor(!hasPendingDecisions)

                        // Inline Control Buttons
                        HStack(spacing: 2) {
                            if isControllable && !isVerifying,
                               let cmd = goal.verifyCommand, !cmd.isEmpty {
                                OrbitShelfIconButton(
                                    symbol: "checkmark.circle",
                                    tooltip: OrbitL10n.tr("Verify Now"),
                                    disabled: isActionBusy
                                ) {
                                    runGoalAction {
                                        await store.triggerGoalVerify(hostId: hostId, goalId: goal.goalId)
                                    }
                                }
                            }

                            if isControllable && !isVerifying {
                                OrbitShelfIconButton(
                                    symbol: isPaused ? "play.fill" : "pause.fill",
                                    tooltip: isPaused ? OrbitL10n.tr("Resume Goal") : OrbitL10n.tr("Pause Goal"),
                                    disabled: isActionBusy
                                ) {
                                    runGoalAction {
                                        await store.pauseOrResumeGoal(hostId: hostId, goalId: goal.goalId, pause: !isPaused)
                                    }
                                }
                            }

                            if isControllable {
                                OrbitShelfIconButton(
                                    symbol: "pencil",
                                    tooltip: OrbitL10n.tr("Edit Goal"),
                                    disabled: isActionBusy
                                ) {
                                    store.ui.editGoalRequest = OrbitMacEditGoalRequest(hostId: hostId, goal: goal)
                                }

                                OrbitShelfIconButton(
                                    symbol: "stop.fill",
                                    tooltip: OrbitL10n.tr("Cancel Goal"),
                                    tint: palette.danger,
                                    disabled: isActionBusy
                                ) {
                                    runGoalAction {
                                        await store.cancelGoal(hostId: hostId, goalId: goal.goalId)
                                    }
                                }
                            }

                            if isFinished {
                                OrbitShelfIconButton(
                                    symbol: "xmark",
                                    tooltip: OrbitL10n.tr("Dismiss"),
                                    disabled: false
                                ) {
                                    dismissFinishedGoal(goalId: goal.goalId, scope: scope, currentPref: pref)
                                }
                            }
                        }
                        .padding(.trailing, 8)
                    }

                    // Expanded Details (bottom-anchored so goal content stays motionless above Composer).
                    OrbitMacCollapsibleRegion(
                        isExpanded: isOpen,
                        anchor: .bottom,
                        resetIdentity: "\(scope)::\(goal.goalId)",
                        showTopHairline: true
                    ) {
                        ScrollView(.vertical, showsIndicators: true) {
                            VStack(alignment: .leading, spacing: 10) {
                                Text(goal.objective)
                                    .font(.system(size: 13))
                                    .foregroundStyle(palette.fgPrimary)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)

                                if isPaused && (goal.pauseReason != nil || !goal.pausedByUser) {
                                    HStack(alignment: .top, spacing: 8) {
                                        Image(systemName: "exclamationmark.triangle.fill")
                                            .font(.system(size: 12))
                                            .foregroundStyle(palette.warning)
                                            .padding(.top, 1)
                                        VStack(alignment: .leading, spacing: 2) {
                                            if let reason = goal.pauseReason, !reason.isEmpty {
                                                Text(reason)
                                                    .font(.system(size: 12, weight: .medium))
                                                    .foregroundStyle(palette.fgPrimary)
                                            }
                                            if !goal.pausedByUser {
                                                Text(OrbitL10n.tr("Auto-paused after consecutive verification failures. Resume when ready."))
                                                    .font(.system(size: 11))
                                                    .foregroundStyle(palette.fgMuted)
                                            }
                                        }
                                        Spacer(minLength: 6)
                                        OrbitMacPillButton(
                                            title: OrbitL10n.tr("Resume"),
                                            systemImage: "play.fill"
                                        ) {
                                            runGoalAction {
                                                await store.pauseOrResumeGoal(hostId: hostId, goalId: goal.goalId, pause: false)
                                            }
                                        }
                                        .disabled(isActionBusy)
                                    }
                                    .padding(9)
                                    .background(
                                        palette.warning.opacity(palette.isDark ? 0.14 : 0.09),
                                        in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                                            .strokeBorder(palette.warning.opacity(0.32), lineWidth: 0.5)
                                    )
                                }

                                if isFailed || isCanceled {
                                    terminalDiagnosticBanner(
                                        goal: goal,
                                        isFailed: isFailed,
                                        palette: palette
                                    )
                                }

                                if !goal.criteria.isEmpty {
                                    VStack(alignment: .leading, spacing: 4) {
                                        ForEach(goal.criteria, id: \.id) { criterion in
                                            OrbitMacGoalCriterionRow(criterion: criterion, palette: palette)
                                        }
                                    }
                                }

                                let hasVerifyCmd = (goal.verifyCommand?.isEmpty == false)
                                let verifyOutput = goal.lastVerifyOutput?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                                let hasFailedOutput = !verifyOutput.isEmpty
                                    && ((goal.lastVerifyExitCode != nil && goal.lastVerifyExitCode != 0) || isFailed)

                                if hasVerifyCmd || hasFailedOutput {
                                    VStack(alignment: .leading, spacing: 5) {
                                        if let cmd = goal.verifyCommand, !cmd.isEmpty {
                                            HStack(spacing: 6) {
                                                Image(systemName: "terminal")
                                                    .font(.system(size: 11, weight: .medium))
                                                    .foregroundStyle(palette.fgMuted)
                                                Text("$ \(cmd)")
                                                    .font(.system(size: 12, design: .monospaced))
                                                    .foregroundStyle(palette.fgSecondary)
                                                    .lineLimit(1)
                                                    .truncationMode(.middle)
                                                Spacer(minLength: 6)
                                                if let exitCode = goal.lastVerifyExitCode {
                                                    let ok = exitCode == 0
                                                    Text("exit \(exitCode)")
                                                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                                                        .foregroundStyle(ok ? palette.direct : palette.danger)
                                                        .padding(.horizontal, 6)
                                                        .padding(.vertical, 2)
                                                        .background(
                                                            (ok ? palette.direct : palette.danger).opacity(0.13),
                                                            in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                                                        )
                                                }
                                            }
                                        }

                                        if hasFailedOutput {
                                            let tail = String(verifyOutput.suffix(600))
                                            ScrollView(.vertical, showsIndicators: true) {
                                                Text(tail)
                                                    .font(.system(size: 11, design: .monospaced))
                                                    .foregroundStyle(palette.fgMuted)
                                                    .frame(maxWidth: .infinity, alignment: .leading)
                                                    .textSelection(.enabled)
                                            }
                                            .frame(maxHeight: 86)
                                            .padding(8)
                                            .background(palette.recessed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                    .strokeBorder(palette.hairline, lineWidth: 0.5)
                                            )
                                        }
                                    }
                                }
                            }
                            .padding(.horizontal, 13)
                            .padding(.vertical, 10)
                        }
                        .frame(maxHeight: 224)
                    }
                }
                .opacity(hasPendingDecisions ? 0.72 : 1.0)
                .orbitLiquidGlassSurface(cornerRadius: 16)
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(
                            isFailed
                                ? palette.danger.opacity(0.42)
                                : (isPaused ? palette.warning.opacity(0.45) : Color.clear),
                            lineWidth: 0.75
                        )
                )
                .onHover { hovering in
                    isHovered = hovering
                }
                .environment(\.orbitPalette, palette)
            }
        }
        .onChange(of: scope, initial: true) { _, nextScope in
            if cachedScopeKey != nextScope {
                autoDismissTask?.cancel()
                autoDismissTask = nil
                isHovered = false
                isActionBusy = false
                cachedScopeKey = nextScope
                cachedLatestAnchorSeq = stageStore?.turns.last.map { Int64(min($0.anchorSeq, UInt64(Int64.max))) }
                storedPreference = store.composerParity.goalShelfCache.get(scope: nextScope)
            }
        }
        .onChange(of: anchorKey, initial: true) { _, _ in
            let nextAnchor = stageStore?.turns.last.map { Int64(min($0.anchorSeq, UInt64(Int64.max))) }
            if cachedLatestAnchorSeq != nextAnchor {
                cachedLatestAnchorSeq = nextAnchor
            }
        }
        .task(id: syncId) {
            cachedScopeKey = scope
            if storedPreference != effectivePref {
                storedPreference = effectivePref
            }
            if store.composerParity.goalShelfCache.get(scope: scope) != effectivePref {
                store.composerParity.goalShelfCache.save(scope: scope, preference: effectivePref)
            }
        }
        .onChange(of: shouldAutoDismiss, initial: true) { _, eligible in
            autoDismissTask?.cancel()
            autoDismissTask = nil
            guard eligible, let goal, let pref = effectivePref else { return }
            let targetGoalId = goal.goalId
            let targetScope = scope
            autoDismissTask = Task { @MainActor in
                do {
                    try await Task.sleep(nanoseconds: UInt64(OrbitGoalShelfModel.succeededAutoDismissMs) * 1_000_000)
                } catch {
                    return
                }
                guard !Task.isCancelled,
                      !isHovered,
                      "\(hostId)::\(agentId)" == targetScope,
                      store.dockGoalForSession(hostId: hostId, agentId: agentId)?.goalId == targetGoalId else {
                    return
                }
                dismissFinishedGoal(goalId: targetGoalId, scope: targetScope, currentPref: pref)
            }
        }
        .onDisappear {
            autoDismissTask?.cancel()
            autoDismissTask = nil
        }
    }

    private func collapsedHeaderSummary(for goal: FfiGoalRunRecord) -> String {
        guard goal.status == .failed || goal.status == .canceled else {
            return goal.objective
        }
        if let reason = goal.pauseReason?.trimmingCharacters(in: .whitespacesAndNewlines),
           !reason.isEmpty {
            return "\(goal.objective) — \(reason)"
        }
        return goal.objective
    }

    @ViewBuilder
    private func terminalDiagnosticBanner(
        goal: FfiGoalRunRecord,
        isFailed: Bool,
        palette: OrbitPalette
    ) -> some View {
        let trimmedReason = goal.pauseReason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let primaryText: String = {
            if !trimmedReason.isEmpty {
                return trimmedReason
            }
            if isFailed {
                if let exitCode = goal.lastVerifyExitCode, exitCode != 0 {
                    return OrbitL10n.fmt("Verification exited with status %d.", Int(exitCode))
                }
                if goal.maxIterations > 0 && goal.currentIteration >= goal.maxIterations {
                    return OrbitL10n.fmt(
                        "Reached maximum iteration budget (%d/%d).",
                        Int(goal.currentIteration),
                        Int(goal.maxIterations)
                    )
                }
                return OrbitL10n.tr("Autonomous goal ended with a failure.")
            }
            return OrbitL10n.tr("Autonomous goal was canceled.")
        }()
        let accent = isFailed ? palette.danger : palette.fgMuted
        let fill = isFailed
            ? palette.danger.opacity(palette.isDark ? 0.14 : 0.08)
            : palette.subtleFill

        HStack(alignment: .top, spacing: 8) {
            Image(systemName: isFailed ? "exclamationmark.triangle.fill" : "slash.circle")
                .font(.system(size: 12))
                .foregroundStyle(accent)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 2) {
                Text(primaryText)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isFailed ? palette.fgPrimary : palette.fgSecondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)

                if isFailed && goal.consecutiveIdenticalFailures > 1 {
                    Text(
                        OrbitL10n.fmt(
                            "%d consecutive identical verification failures.",
                            Int(goal.consecutiveIdenticalFailures)
                        )
                    )
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgMuted)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(9)
        .background(fill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(
                    isFailed ? palette.danger.opacity(0.32) : palette.hairline,
                    lineWidth: 0.5
                )
        )
    }

    private func runGoalAction(_ operation: @escaping @MainActor () async -> Void) {
        guard !isActionBusy else { return }
        isActionBusy = true
        Task { @MainActor in
            defer { isActionBusy = false }
            await operation()
        }
    }

    private func dismissFinishedGoal(goalId: String, scope: String, currentPref: OrbitGoalShelfPreference) {
        autoDismissTask?.cancel()
        autoDismissTask = nil
        var next = currentPref
        next.open = false
        next.dismissed = true
        next.settledLive = false
        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
            if cachedScopeKey == scope {
                storedPreference = next
            }
            if store.composerParity.goalShelfCache.get(scope: scope) != next {
                store.composerParity.goalShelfCache.save(scope: scope, preference: next)
            }
        }
        store.persistDismissedGoalId(goalId)
    }

    @ViewBuilder
    private func goalStatusIcon(for status: FfiGoalStatus, palette: OrbitPalette) -> some View {
        switch status {
        case .running:
            if reduceMotion {
                Circle().fill(palette.direct).frame(width: 7, height: 7)
            } else {
                ProgressView().controlSize(.mini).scaleEffect(0.72).tint(palette.direct)
            }
        case .verifying:
            if reduceMotion {
                Circle().fill(palette.accentSky).frame(width: 7, height: 7)
            } else {
                ProgressView().controlSize(.mini).scaleEffect(0.72).tint(palette.accentSky)
            }
        case .paused:
            Image(systemName: "pause.circle.fill")
                .font(.system(size: 13))
                .foregroundStyle(palette.warning)
        case .succeeded:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 13))
                .foregroundStyle(palette.direct)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundStyle(palette.danger)
        case .canceled:
            Image(systemName: "slash.circle")
                .font(.system(size: 12))
                .foregroundStyle(palette.fgMuted)
        }
    }

    private func goalStatusLabel(for status: FfiGoalStatus) -> String {
        switch status {
        case .running: return OrbitL10n.tr("Goal Running")
        case .verifying: return OrbitL10n.tr("Verifying")
        case .paused: return OrbitL10n.tr("Goal Paused")
        case .succeeded: return OrbitL10n.tr("Goal Succeeded")
        case .failed: return OrbitL10n.tr("Goal Failed")
        case .canceled: return OrbitL10n.tr("Goal Canceled")
        }
    }

    private func goalStatusColor(for status: FfiGoalStatus, palette: OrbitPalette) -> Color {
        switch status {
        case .paused: return palette.warning
        case .succeeded: return palette.direct
        case .failed: return palette.danger
        case .verifying: return palette.accentSky
        case .canceled: return palette.fgMuted
        case .running: return palette.fgPrimary
        }
    }

    @ViewBuilder
    private func goalElapsedView(goal: FfiGoalRunRecord, palette: OrbitPalette) -> some View {
        let isLive = goal.status == .running || goal.status == .verifying
        let record = Self.toShelfRecord(goal)
        if isLive {
            TimelineView(.periodic(from: .now, by: 1.0)) { context in
                let nowMs = Int64(context.date.timeIntervalSince1970 * 1_000)
                let secs = OrbitGoalShelfModel.computeGoalElapsedSecs(record, nowMs: nowMs)
                Text(OrbitGoalShelfModel.formatGoalDuration(totalSeconds: secs))
                    .font(.system(size: 11, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(palette.fgMuted)
            }
        } else {
            let secs = OrbitGoalShelfModel.computeGoalElapsedSecs(
                record,
                nowMs: Int64(Date().timeIntervalSince1970 * 1_000)
            )
            Text(OrbitGoalShelfModel.formatGoalDuration(totalSeconds: secs))
                .font(.system(size: 11, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(palette.fgMuted)
        }
    }

    private static func toShelfRecord(_ goal: FfiGoalRunRecord) -> OrbitGoalShelfRecord {
        let status: OrbitGoalRunStatus = {
            switch goal.status {
            case .running: return .running
            case .verifying: return .verifying
            case .paused: return .paused
            case .succeeded: return .succeeded
            case .failed: return .failed
            case .canceled: return .canceled
            }
        }()
        return OrbitGoalShelfRecord(
            goalId: goal.goalId,
            status: status,
            startedAtMs: Int64(min(goal.startedAtMs, UInt64(Int64.max))),
            updatedAtMs: Int64(min(goal.updatedAtMs, UInt64(Int64.max))),
            finishedAtMs: goal.finishedAtMs.map { Int64(min($0, UInt64(Int64.max))) },
            activeDurationSecs: Int64(min(goal.activeDurationSecs, UInt64(Int64.max)))
        )
    }
}

private struct OrbitMacGoalCriterionRow: View, Equatable {
    let criterion: FfiGoalCriterion
    let palette: OrbitPalette

    var body: some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: criterion.passed ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(criterion.passed ? palette.direct : palette.fgFaint)
                .padding(.top, 1.5)
            Text(criterion.label)
                .font(.system(size: 12))
                .foregroundStyle(criterion.passed ? palette.fgMuted : palette.fgSecondary)
                .strikethrough(criterion.passed, color: palette.fgFaint)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }
}

struct OrbitShelfIconButton: View {
    let symbol: String
    let tooltip: String
    var tint: Color? = nil
    let disabled: Bool
    let action: () -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(tint ?? (isHovered ? palette.fgPrimary : palette.fgMuted))
                .frame(width: 22, height: 22)
                .background(
                    isHovered ? palette.subtleFill : Color.clear,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .orbitPointingHandCursor(!disabled)
        .help(tooltip)
        .onHover { isHovered = $0 }
    }
}

// MARK: - Native macOS Edit Goal Form Sheet & Replace Goal Confirmation Sheet

public struct OrbitMacEditGoalSheet: View {
    @Bindable var store: OrbitMacAppStore
    public let request: OrbitMacEditGoalRequest
    public let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var objective: String
    @State private var criteriaText: String
    @State private var verifyCommand: String
    @State private var maxIterations: Int
    @State private var maxDurationMinutes: Int
    @State private var isSaving: Bool = false
    @State private var errorMessage: String? = nil

    public init(
        store: OrbitMacAppStore,
        request: OrbitMacEditGoalRequest,
        onDismiss: @escaping () -> Void
    ) {
        self.store = store
        self.request = request
        self.onDismiss = onDismiss
        let goal = request.goal
        _objective = State(initialValue: goal.objective)
        _criteriaText = State(initialValue: goal.criteria.map(\.label).joined(separator: "\n"))
        _verifyCommand = State(initialValue: goal.verifyCommand ?? "")
        let clampedIter = goal.maxIterations > 0 ? min(200, max(1, Int(goal.maxIterations))) : 25
        _maxIterations = State(initialValue: clampedIter)
        let mins = goal.maxDurationSecs > 0 ? max(5, Int((goal.maxDurationSecs + 59) / 60)) : 60
        _maxDurationMinutes = State(initialValue: min(1_440, mins))
    }

    private var palette: OrbitPalette {
        store.windowPreferences?.resolvedPalette(for: colorScheme)
            ?? (colorScheme == .dark ? .raycastObsidian : .light)
    }

    public var body: some View {
        let pal = palette
        let criteriaLines = criteriaText
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let canSave = !isSaving && !objective.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        VStack(spacing: 0) {
            // Sheet Header
            HStack(spacing: 10) {
                Image(systemName: "target")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(pal.fgPrimary)
                    .frame(width: 30, height: 30)
                    .background(pal.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text(OrbitL10n.tr("Edit Autonomous Goal"))
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(pal.fgPrimary)
                    Text(OrbitL10n.tr("Adjust objective, criteria, verification command, or run budget."))
                        .font(.system(size: 12))
                        .foregroundStyle(pal.fgMuted)
                }

                Spacer()

                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(pal.fgMuted)
                        .frame(width: 24, height: 24)
                        .background(pal.subtleFill, in: Circle())
                }
                .buttonStyle(.plain)
                .orbitPointingHandCursor(!isSaving)
                .keyboardShortcut(.cancelAction)
                .disabled(isSaving)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 15)

            OrbitMacHairline()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    // Objective Section
                    VStack(alignment: .leading, spacing: 6) {
                        Text(OrbitL10n.tr("Objective"))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(pal.fgPrimary)

                        TextEditor(text: $objective)
                            .font(.system(size: 13))
                            .foregroundStyle(pal.fgPrimary)
                            .scrollContentBackground(.hidden)
                            .padding(8)
                            .frame(minHeight: 84, maxHeight: 132)
                            .background(pal.recessed, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .strokeBorder(pal.borderDefault, lineWidth: 0.5)
                            )
                            .disabled(isSaving)
                    }

                    // Success Criteria Section
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(OrbitL10n.tr("Success Criteria (one per line)"))
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(pal.fgPrimary)
                            Spacer()
                            if !criteriaLines.isEmpty {
                                Text("\(criteriaLines.count)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(pal.fgMuted)
                            }
                        }

                        TextEditor(text: $criteriaText)
                            .font(.system(size: 13))
                            .foregroundStyle(pal.fgPrimary)
                            .scrollContentBackground(.hidden)
                            .padding(8)
                            .frame(minHeight: 68, maxHeight: 112)
                            .background(pal.recessed, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .strokeBorder(pal.borderDefault, lineWidth: 0.5)
                            )
                            .disabled(isSaving)
                    }

                    // Verify Command Section
                    VStack(alignment: .leading, spacing: 6) {
                        Text(OrbitL10n.tr("Verification Command"))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(pal.fgPrimary)

                        TextField(OrbitL10n.tr("e.g. cargo test --workspace"), text: $verifyCommand)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(pal.fgPrimary)
                            .padding(.horizontal, 10)
                            .frame(height: 32)
                            .background(pal.recessed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(pal.borderDefault, lineWidth: 0.5)
                            )
                            .disabled(isSaving)
                    }

                    // Budget Controls (Max Iterations + Max Duration)
                    OrbitMacSurfaceCard(cornerRadius: 10, fill: pal.recessed) {
                        VStack(spacing: 10) {
                            HStack {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(OrbitL10n.tr("Max Turns"))
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(pal.fgPrimary)
                                    Text(OrbitL10n.tr("Maximum autonomous iterations (1–200)"))
                                        .font(.system(size: 11))
                                        .foregroundStyle(pal.fgMuted)
                                }
                                Spacer()
                                Stepper(value: $maxIterations, in: 1...200) {
                                    Text("\(maxIterations)")
                                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(pal.fgPrimary)
                                        .frame(minWidth: 34, alignment: .trailing)
                                }
                                .disabled(isSaving)
                            }

                            OrbitMacHairline()

                            HStack {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(OrbitL10n.tr("Max Duration"))
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(pal.fgPrimary)
                                    Text(OrbitL10n.tr("Time budget before pausing"))
                                        .font(.system(size: 11))
                                        .foregroundStyle(pal.fgMuted)
                                }
                                Spacer()
                                Stepper(value: $maxDurationMinutes, in: 5...1_440, step: 5) {
                                    Text(OrbitGoalShelfModel.formatGoalDuration(totalSeconds: Int64(maxDurationMinutes) * 60))
                                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(pal.fgPrimary)
                                        .frame(minWidth: 52, alignment: .trailing)
                                }
                                .disabled(isSaving)
                            }
                        }
                        .padding(12)
                    }

                    if let errorMessage {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(pal.danger)
                            Text(errorMessage)
                                .font(.system(size: 12))
                                .foregroundStyle(pal.danger)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(pal.danger.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
                .padding(20)
            }

            OrbitMacHairline()

            HStack(spacing: 8) {
                if isSaving {
                    ProgressView()
                        .controlSize(.small)
                }
                Spacer()
                OrbitMacPillButton(title: OrbitL10n.tr("Cancel"), action: onDismiss)
                    .disabled(isSaving)
                OrbitMacPillButton(
                    title: OrbitL10n.tr("Save Changes"),
                    isProminent: true,
                    action: { saveGoal(criteria: criteriaLines) }
                )
                .disabled(!canSave)
                .keyboardShortcut(.return, modifiers: .command)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 520, height: 540)
        .background(pal.canvas)
        .environment(\.orbitPalette, pal)
    }

    private func saveGoal(criteria: [String]) {
        let trimmed = objective.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            errorMessage = OrbitL10n.tr("Goal objective is required")
            return
        }
        isSaving = true
        errorMessage = nil
        let clampedIterations = UInt32(min(200, max(1, maxIterations)))
        let durationSecs = UInt64(max(5, maxDurationMinutes)) * 60
        let cleanVerify = verifyCommand.trimmingCharacters(in: .whitespacesAndNewlines)

        Task { @MainActor in
            let saved = await store.updateGoalSettings(
                hostId: request.hostId,
                goalId: request.goal.goalId,
                objective: trimmed,
                criteria: criteria,
                verifyCommand: cleanVerify.isEmpty ? nil : cleanVerify,
                maxIterations: clampedIterations,
                maxDurationSecs: durationSecs
            )
            isSaving = false
            if saved {
                onDismiss()
            } else {
                errorMessage = store.lastActionError ?? OrbitL10n.tr("Unable to save goal settings")
            }
        }
    }
}

public struct OrbitMacReplaceGoalConfirmSheet: View {
    @Bindable var store: OrbitMacAppStore
    public let request: OrbitMacReplaceGoalRequest
    public let onConfirm: (() -> Void)?
    public let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isSubmitting: Bool = false

    public init(
        store: OrbitMacAppStore,
        request: OrbitMacReplaceGoalRequest,
        onConfirm: (() -> Void)? = nil,
        onDismiss: @escaping () -> Void
    ) {
        self.store = store
        self.request = request
        self.onConfirm = onConfirm
        self.onDismiss = onDismiss
    }

    private var palette: OrbitPalette {
        store.windowPreferences?.resolvedPalette(for: colorScheme)
            ?? (colorScheme == .dark ? .raycastObsidian : .light)
    }

    public var body: some View {
        let pal = palette
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(pal.warning)
                    .frame(width: 30, height: 30)
                    .background(pal.warning.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text(OrbitL10n.tr("Replace Active Goal?"))
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(pal.fgPrimary)
                    Text(OrbitL10n.tr("Starting a new goal will cancel the current autonomous loop."))
                        .font(.system(size: 12))
                        .foregroundStyle(pal.fgMuted)
                }

                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)

            OrbitMacHairline()

            VStack(alignment: .leading, spacing: 10) {
                OrbitMacSurfaceCard(cornerRadius: 9, fill: pal.recessed) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(OrbitL10n.tr("Current Goal"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(pal.fgMuted)
                        Text(request.currentGoal.objective)
                            .font(.system(size: 13))
                            .foregroundStyle(pal.fgSecondary)
                            .lineLimit(3)
                    }
                    .padding(11)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                OrbitMacSurfaceCard(cornerRadius: 9, fill: pal.elevated) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(OrbitL10n.tr("New Goal"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(pal.accentSky)
                        Text(request.newObjective)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(pal.fgPrimary)
                            .lineLimit(4)
                    }
                    .padding(11)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(20)

            OrbitMacHairline()

            HStack(spacing: 8) {
                if isSubmitting {
                    ProgressView()
                        .controlSize(.small)
                }
                Spacer()
                OrbitMacPillButton(title: OrbitL10n.tr("Cancel"), action: onDismiss)
                    .keyboardShortcut(.cancelAction)
                    .disabled(isSubmitting)
                OrbitMacPillButton(
                    title: OrbitL10n.tr("Replace Goal"),
                    isProminent: true,
                    action: confirmReplace
                )
                .disabled(isSubmitting)
                .keyboardShortcut(.return, modifiers: .command)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 460)
        .background(pal.canvas)
        .environment(\.orbitPalette, pal)
    }

    private func confirmReplace() {
        guard !isSubmitting else { return }
        if let onConfirm {
            onConfirm()
            onDismiss()
            return
        }
        isSubmitting = true
        Task { @MainActor in
            await store.confirmPendingReplaceGoal(request)
            isSubmitting = false
            onDismiss()
        }
    }
}
