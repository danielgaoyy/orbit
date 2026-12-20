import AppKit
import Foundation
import SwiftUI

// MARK: - Docked Collapsible Autonomous Goal Shelf Above Composer

public struct OrbitMacComposerGoalShelfView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    public let hostId: String
    public let agentId: String
    public var bottomSpacing: CGFloat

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
        agentId: String,
        bottomSpacing: CGFloat = 0
    ) {
        self.store = store
        self.preferences = preferences
        self.hostId = hostId
        self.agentId = agentId
        self.bottomSpacing = bottomSpacing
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
                .padding(.bottom, bottomSpacing)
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
        // Gate the 1Hz `TimelineView` on app visibility so minimized/backgrounded windows stay 0% CPU.
        let isLive = (goal.status == .running || goal.status == .verifying)
            && OrbitMacAppVisibilityState.shared.isVisible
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
