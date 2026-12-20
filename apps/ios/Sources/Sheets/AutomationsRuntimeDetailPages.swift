import SwiftUI

// MARK: - In-Page Detail: Goal

struct OrbitGoalDetailPage: View {
    @ObservedObject var store: OrbitIosStore
    let hostId: String
    let goalId: String
    let goal: FfiGoalRunRecord?
    let onUpdated: (FfiGoalRunRecord) -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var busyAction: String? = nil

    var body: some View {
        let compactHost = store.hosts.count > 1 ? automationsCompactHostLabel(for: hostId, in: store) : nil
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: OrbitSpacing.xl) {
                if let goal {
                    // Objective + Progress Card
                    VStack(alignment: .leading, spacing: OrbitSpacing.md) {
                        HStack(alignment: .top, spacing: OrbitSpacing.sm) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(goal.objective)
                                    .font(OrbitTypography.body(.semibold))
                                    .foregroundStyle(palette.fgPrimary)
                                if let compactHost {
                                    Text(compactHost)
                                        .font(OrbitTypography.meta(.regular))
                                        .foregroundStyle(palette.fgMuted)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            Text(OrbitAutomationFormatters.goalStatusLabel(goal.status))
                                .font(OrbitTypography.meta(.semibold))
                                .foregroundStyle(palette.accentSky)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(palette.accentSky.opacity(palette.isDark ? 0.18 : 0.14), in: Capsule())
                        }

                        let progress = goal.maxIterations > 0
                            ? min(1.0, Double(goal.currentIteration) / Double(goal.maxIterations))
                            : 0.0
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                Text(OrbitL10n.fmt("Iteration %d of %d", Int(goal.currentIteration), Int(goal.maxIterations)))
                                    .font(OrbitTypography.meta(.medium))
                                    .foregroundStyle(palette.fgSecondary)
                                    .monospacedDigit()
                                Spacer()
                                Text(OrbitAutomationFormatters.durationLabel(goal.activeDurationSecs))
                                    .font(OrbitTypography.meta(.regular))
                                    .foregroundStyle(palette.fgMuted)
                                    .monospacedDigit()
                            }
                            ProgressView(value: progress)
                                .tint(palette.accentSky)
                        }
                        .accessibilityElement(children: .combine)
                    }
                    .padding(OrbitSpacing.lg)
                    .orbitGroupedInsetCard()

                    if OrbitAutomationFormatters.isGoalActive(goal.status) {
                        HStack(spacing: OrbitSpacing.sm) {
                            actionChip(title: OrbitL10n.tr("Verify Now"), icon: "checkmark.seal", tone: palette.accentSky) {
                                Task { await control(.verifyNow, key: "verify") }
                            }
                            if goal.status == .paused {
                                actionChip(title: OrbitL10n.tr("Resume"), icon: "play.fill", tone: palette.direct) {
                                    Task { await control(.resume, key: "resume") }
                                }
                            } else {
                                actionChip(title: OrbitL10n.tr("Pause"), icon: "pause.fill", tone: palette.warning) {
                                    Task { await control(.pause, key: "pause") }
                                }
                            }
                            actionChip(title: OrbitL10n.tr("Stop"), icon: "stop.fill", tone: palette.danger) {
                                Task { await control(.cancel, key: "cancel") }
                            }
                        }
                    }

                    if !goal.criteria.isEmpty {
                        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                            OrbitAutomationSectionHeader(title: OrbitL10n.tr("Success Criteria"))
                            LazyVStack(spacing: 0) {
                                ForEach(Array(goal.criteria.enumerated()), id: \.element.id) { idx, c in
                                    if idx > 0 { OrbitHairline().padding(.leading, 44) }
                                    HStack(spacing: OrbitSpacing.md) {
                                        Image(systemName: c.passed ? "checkmark.circle.fill" : "circle")
                                            .font(OrbitTypography.icon)
                                            .foregroundStyle(c.passed ? palette.direct : palette.fgMuted)
                                            .accessibilityHidden(true)
                                        Text(c.label)
                                            .font(OrbitTypography.subhead(.regular))
                                            .foregroundStyle(palette.fgPrimary)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                    .padding(.horizontal, OrbitSpacing.lg)
                                    .padding(.vertical, 11)
                                    .accessibilityElement(children: .combine)
                                    .accessibilityValue(c.passed ? OrbitL10n.tr("Passed") : OrbitL10n.tr("Pending"))
                                }
                            }
                            .orbitGroupedInsetCard()
                        }
                    }

                    if let cmd = goal.verifyCommand, !cmd.isEmpty {
                        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                            OrbitAutomationSectionHeader(title: OrbitL10n.tr("Verification Command"))
                            Text(cmd)
                                .font(OrbitTypography.code())
                                .foregroundStyle(palette.fgPrimary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(OrbitSpacing.lg)
                                .orbitGroupedInsetCard()
                        }
                    }

                    if let reason = goal.pauseReason, !reason.isEmpty {
                        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                            OrbitAutomationSectionHeader(title: OrbitL10n.tr("Pause Reason"))
                            Text(reason)
                                .font(OrbitTypography.subhead(.regular))
                                .foregroundStyle(palette.warning)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(OrbitSpacing.lg)
                                .orbitGroupedInsetCard()
                        }
                    }

                    if let out = goal.lastVerifyOutput, !out.isEmpty {
                        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                            OrbitAutomationSectionHeader(title: OrbitL10n.tr("Last Verification Output"))
                            Text(out)
                                .font(OrbitTypography.code())
                                .foregroundStyle(palette.fgSecondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(OrbitSpacing.lg)
                                .orbitGroupedInsetCard()
                        }
                    }
                } else {
                    OrbitSettingsEmptyCard(icon: "target", title: OrbitL10n.tr("Goal not found"))
                }
            }
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(.top, OrbitSpacing.md)
            .padding(.bottom, OrbitSpacing.xxl)
        }
        .orbitSoftScrollEdgeEffect()
        .background(palette.groupedCanvas.ignoresSafeArea())
        .navigationTitle(OrbitL10n.tr("Goal"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func actionChip(title: String, icon: String, tone: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(OrbitTypography.iconMicro)
                    .accessibilityHidden(true)
                Text(title)
                    .font(OrbitTypography.meta(.semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(tone)
            .padding(.horizontal, OrbitSpacing.xs)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 40)
            .background(tone.opacity(palette.isDark ? 0.18 : 0.12), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .frame(minHeight: OrbitSpacing.hitTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(busyAction != nil)
    }

    private func control(_ action: FfiGoalControlAction, key: String) async {
        busyAction = key
        let outcome = await store.runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.controlGoalRun(hostId: hid, goalId: goalId, action: action)
        }
        busyAction = nil
        switch outcome {
        case .success(let updated):
            OrbitHaptics.trigger(.action)
            onUpdated(updated)
        case .stale:
            break
        case .failure(let msg):
            OrbitHaptics.trigger(.warning)
            store.showToast(msg, isWarning: true)
        }
    }
}

// MARK: - In-Page Detail: Conditional Timer

struct OrbitTimerDetailPage: View {
    @ObservedObject var store: OrbitIosStore
    let hostId: String
    let timerId: String
    let timer: FfiConditionalTimerRecord?
    let onUpdated: (FfiConditionalTimerRecord) -> Void

    @Environment(\.orbitPalette) private var palette
    @ScaledMetric(relativeTo: .largeTitle) private var heroCountdownSize: CGFloat = 36
    @State private var isBusy = false

    var body: some View {
        let compactHost = store.hosts.count > 1 ? automationsCompactHostLabel(for: hostId, in: store) : nil
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: OrbitSpacing.xl) {
                if let timer {
                    VStack(spacing: OrbitSpacing.sm) {
                        if timer.state == .armed {
                            OrbitTimerCountdownText(
                                fireAtMs: timer.fireAtMs,
                                font: .system(size: heroCountdownSize, weight: .semibold, design: .rounded),
                                color: palette.accentSky
                            )
                            .minimumScaleFactor(0.6)
                            .lineLimit(1)
                            Text(OrbitL10n.tr("Armed Countdown"))
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.fgMuted)
                        } else {
                            Text(OrbitAutomationFormatters.timerStateLabel(timer.state))
                                .font(OrbitTypography.body(.semibold))
                                .foregroundStyle(palette.fgPrimary)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, OrbitSpacing.md)
                    .padding(.vertical, OrbitSpacing.xl)
                    .orbitGroupedInsetCard()
                    .accessibilityElement(children: .combine)

                    if timer.state == .armed {
                        HStack(spacing: OrbitSpacing.sm) {
                            Button {
                                Task { await fireNow() }
                            } label: {
                                Text(OrbitL10n.tr("Fire Now"))
                                    .font(OrbitTypography.subhead(.semibold))
                                    .lineLimit(1)
                                    .foregroundStyle(palette.onPrimary)
                                    .padding(.vertical, 10)
                                    .frame(maxWidth: .infinity, minHeight: 40)
                                    .background(palette.primary, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                                    .frame(minHeight: OrbitSpacing.hitTarget)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(isBusy)

                            Button {
                                Task { await cancelTimer() }
                            } label: {
                                Text(OrbitL10n.tr("Cancel Timer"))
                                    .font(OrbitTypography.subhead(.semibold))
                                    .lineLimit(1)
                                    .foregroundStyle(palette.danger)
                                    .padding(.vertical, 10)
                                    .frame(maxWidth: .infinity, minHeight: 40)
                                    .background(
                                        palette.danger.opacity(palette.isDark ? 0.18 : 0.12),
                                        in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    )
                                    .frame(minHeight: OrbitSpacing.hitTarget)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(isBusy)
                        }
                    }

                    VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                        OrbitAutomationSectionHeader(title: OrbitL10n.tr("Timer Details"))
                        VStack(spacing: 0) {
                            if let compactHost {
                                row(OrbitL10n.tr("Host"), value: compactHost, truncateMiddle: true)
                                OrbitHairline().padding(.leading, OrbitSpacing.lg)
                            }
                            row(OrbitL10n.tr("State"), value: OrbitAutomationFormatters.timerStateLabel(timer.state))
                            OrbitHairline().padding(.leading, OrbitSpacing.lg)
                            row(OrbitL10n.tr("Duration"), value: OrbitAutomationFormatters.durationLabel(timer.durationSeconds))
                            OrbitHairline().padding(.leading, OrbitSpacing.lg)
                            row(OrbitL10n.tr("Condition"), value: timer.conditionLabel.isEmpty ? OrbitL10n.tr("None") : timer.conditionLabel)
                            if let reason = timer.resolvedReason, !reason.isEmpty {
                                OrbitHairline().padding(.leading, OrbitSpacing.lg)
                                row(OrbitL10n.tr("Resolved"), value: reason)
                            }
                        }
                        .orbitGroupedInsetCard()
                    }

                    VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                        OrbitAutomationSectionHeader(title: OrbitL10n.tr("Wakeup Prompt"))
                        Text(timer.prompt)
                            .font(OrbitTypography.subhead(.regular))
                            .foregroundStyle(palette.fgPrimary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(OrbitSpacing.lg)
                            .orbitGroupedInsetCard()
                    }
                } else {
                    OrbitSettingsEmptyCard(icon: "timer", title: OrbitL10n.tr("Timer not found"))
                }
            }
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(.top, OrbitSpacing.md)
            .padding(.bottom, OrbitSpacing.xxl)
        }
        .orbitSoftScrollEdgeEffect()
        .background(palette.groupedCanvas.ignoresSafeArea())
        .navigationTitle(OrbitL10n.tr("Timer"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func row(_ label: String, value: String, truncateMiddle: Bool = false) -> some View {
        HStack {
            Text(label)
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgMuted)
            Spacer(minLength: OrbitSpacing.sm)
            Text(value)
                .font(OrbitTypography.subhead(.medium))
                .monospacedDigit()
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(truncateMiddle ? 1 : nil)
                .truncationMode(truncateMiddle ? .middle : .tail)
                .multilineTextAlignment(.trailing)
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.vertical, 11)
        .accessibilityElement(children: .combine)
    }

    private func fireNow() async {
        isBusy = true
        let outcome = await store.runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.fireConditionalTimerNow(hostId: hid, timerId: timerId)
        }
        isBusy = false
        switch outcome {
        case .success(let updated):
            OrbitHaptics.trigger(.action)
            onUpdated(updated)
            store.showToast(OrbitL10n.tr("Timer fired"))
        case .stale:
            break
        case .failure(let msg):
            OrbitHaptics.trigger(.warning)
            store.showToast(msg, isWarning: true)
        }
    }

    private func cancelTimer() async {
        isBusy = true
        let outcome = await store.runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.cancelConditionalTimer(hostId: hid, timerId: timerId)
        }
        isBusy = false
        switch outcome {
        case .success(let updated):
            OrbitHaptics.trigger(.action)
            onUpdated(updated)
            store.showToast(OrbitL10n.tr("Timer canceled"))
        case .stale:
            break
        case .failure(let msg):
            OrbitHaptics.trigger(.warning)
            store.showToast(msg, isWarning: true)
        }
    }
}

// MARK: - In-Page Detail: Monitor Watch

struct OrbitMonitorDetailPage: View {
    @ObservedObject var store: OrbitIosStore
    let hostId: String
    let monitorId: String
    let monitor: FfiMonitorWatchRecord?
    let onUpdated: (FfiMonitorWatchRecord) -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var isBusy = false

    var body: some View {
        let compactHost = store.hosts.count > 1 ? automationsCompactHostLabel(for: hostId, in: store) : nil
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: OrbitSpacing.xl) {
                if let mon = monitor {
                    VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                        OrbitAutomationSectionHeader(title: OrbitL10n.tr("Monitor Overview"))
                        VStack(spacing: 0) {
                            if let compactHost {
                                row(OrbitL10n.tr("Host"), value: compactHost, lineLimit: 1, truncateMiddle: true)
                                OrbitHairline().padding(.leading, OrbitSpacing.lg)
                            }
                            row(OrbitL10n.tr("Name"), value: mon.name)
                            OrbitHairline().padding(.leading, OrbitSpacing.lg)
                            row(OrbitL10n.tr("Status"), value: OrbitAutomationFormatters.monitorStatusLabel(mon.status))
                            OrbitHairline().padding(.leading, OrbitSpacing.lg)
                            row(OrbitL10n.tr("Matches"), value: "\(mon.matchCount)")
                            OrbitHairline().padding(.leading, OrbitSpacing.lg)
                            row(OrbitL10n.tr("Target"), value: monitorKindDescription(mon.kind), monospaced: true, lineLimit: 2, truncateMiddle: true)
                        }
                        .orbitGroupedInsetCard()
                    }

                    if let preview = mon.lastEventPreview, !preview.isEmpty {
                        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                            OrbitAutomationSectionHeader(title: OrbitL10n.tr("Last Matched Event"))
                            Text(preview)
                                .font(OrbitTypography.code())
                                .foregroundStyle(palette.fgSecondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(OrbitSpacing.lg)
                                .orbitGroupedInsetCard()
                        }
                    }

                    if OrbitAutomationFormatters.isMonitorActive(mon.status) {
                        Button {
                            Task { await stopMonitor() }
                        } label: {
                            Text(OrbitL10n.tr("Stop Monitor"))
                                .font(OrbitTypography.subhead(.semibold))
                                .foregroundStyle(palette.danger)
                                .padding(.vertical, 11)
                                .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                                .background(
                                    palette.danger.opacity(palette.isDark ? 0.18 : 0.12),
                                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                                )
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(isBusy)
                    }
                } else {
                    OrbitSettingsEmptyCard(icon: "waveform.path.ecg", title: OrbitL10n.tr("Monitor not found"))
                }
            }
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(.top, OrbitSpacing.md)
            .padding(.bottom, OrbitSpacing.xxl)
        }
        .orbitSoftScrollEdgeEffect()
        .background(palette.groupedCanvas.ignoresSafeArea())
        .navigationTitle(OrbitL10n.tr("Monitor"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func row(
        _ label: String,
        value: String,
        monospaced: Bool = false,
        lineLimit: Int? = nil,
        truncateMiddle: Bool = false
    ) -> some View {
        HStack(alignment: .top, spacing: OrbitSpacing.md) {
            Text(label)
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgMuted)
            Spacer(minLength: OrbitSpacing.sm)
            Text(value)
                .font(monospaced ? OrbitTypography.code() : OrbitTypography.subhead(.medium))
                .monospacedDigit()
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(lineLimit)
                .truncationMode(truncateMiddle ? .middle : .tail)
                .multilineTextAlignment(.trailing)
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.vertical, 11)
        .accessibilityElement(children: .combine)
    }

    private func monitorKindDescription(_ kind: FfiMonitorKind) -> String {
        switch kind {
        case .commandStream(let cmd, let args, let pattern):
            let full = ([cmd] + args).joined(separator: " ")
            return pattern.map { "\(full) /\($0)/" } ?? full
        case .logFileTail(let path, let pattern):
            return "\(path) /\(pattern)/"
        case .httpHealth(let url, let expectStatus, let intervalSecs):
            return "\(url) (HTTP \(expectStatus) · \(intervalSecs)s)"
        }
    }

    private func stopMonitor() async {
        isBusy = true
        let outcome = await store.runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.stopMonitorWatch(hostId: hid, monitorId: monitorId)
        }
        isBusy = false
        switch outcome {
        case .success(let updated):
            OrbitHaptics.trigger(.action)
            onUpdated(updated)
            store.showToast(OrbitL10n.tr("Monitor stopped"))
        case .stale:
            break
        case .failure(let msg):
            OrbitHaptics.trigger(.warning)
            store.showToast(msg, isWarning: true)
        }
    }
}

// MARK: - In-Page Detail: Workflow Run

struct OrbitWorkflowDetailPage: View {
    @ObservedObject var store: OrbitIosStore
    let hostId: String
    let runId: String
    let workflow: FfiWorkflowRunRecord?
    let onUpdated: (FfiWorkflowRunRecord) -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var isBusy = false

    var body: some View {
        let compactHost = store.hosts.count > 1 ? automationsCompactHostLabel(for: hostId, in: store) : nil
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: OrbitSpacing.xl) {
                if let run = workflow {
                    VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                        OrbitAutomationSectionHeader(title: OrbitL10n.tr("Workflow Overview"))
                        VStack(spacing: 0) {
                            if let compactHost {
                                row(OrbitL10n.tr("Host"), value: compactHost, truncateMiddle: true)
                                OrbitHairline().padding(.leading, OrbitSpacing.lg)
                            }
                            row(OrbitL10n.tr("Name"), value: run.name)
                            OrbitHairline().padding(.leading, OrbitSpacing.lg)
                            row(OrbitL10n.tr("Status"), value: OrbitAutomationFormatters.workflowStatusLabel(run.status))
                            OrbitHairline().padding(.leading, OrbitSpacing.lg)
                            row(OrbitL10n.tr("Kind"), value: workflowKindLabel(run.kind))
                            OrbitHairline().padding(.leading, OrbitSpacing.lg)
                            row(OrbitL10n.tr("Workspace"), value: run.workspaceCwd, monospaced: true, truncateMiddle: true)
                            OrbitHairline().padding(.leading, OrbitSpacing.lg)
                            row(OrbitL10n.tr("Concurrency"), value: "\(run.maxConcurrency)")
                        }
                        .orbitGroupedInsetCard()
                    }

                    VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                        OrbitAutomationSectionHeader(title: OrbitL10n.fmt("%d Steps", run.steps.count))
                        LazyVStack(spacing: 0) {
                            ForEach(Array(run.steps.enumerated()), id: \.element.stepId) { idx, step in
                                if idx > 0 { OrbitHairline().padding(.leading, OrbitSpacing.lg) }
                                stepRow(step)
                            }
                        }
                        .orbitGroupedInsetCard()
                    }

                    if OrbitAutomationFormatters.isWorkflowActive(run.status) {
                        Button {
                            Task { await cancelWorkflow() }
                        } label: {
                            Text(OrbitL10n.tr("Cancel Workflow"))
                                .font(OrbitTypography.subhead(.semibold))
                                .foregroundStyle(palette.danger)
                                .padding(.vertical, 11)
                                .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                                .background(
                                    palette.danger.opacity(palette.isDark ? 0.18 : 0.12),
                                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                                )
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(isBusy)
                    }
                } else {
                    OrbitSettingsEmptyCard(icon: "square.3.layers.3d", title: OrbitL10n.tr("Workflow not found"))
                }
            }
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(.top, OrbitSpacing.md)
            .padding(.bottom, OrbitSpacing.xxl)
        }
        .orbitSoftScrollEdgeEffect()
        .background(palette.groupedCanvas.ignoresSafeArea())
        .navigationTitle(OrbitL10n.tr("Workflow"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func row(
        _ label: String,
        value: String,
        monospaced: Bool = false,
        truncateMiddle: Bool = false
    ) -> some View {
        HStack(alignment: .top, spacing: OrbitSpacing.md) {
            Text(label)
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgMuted)
            Spacer(minLength: OrbitSpacing.sm)
            Text(value)
                .font(monospaced ? OrbitTypography.code() : OrbitTypography.subhead(.medium))
                .monospacedDigit()
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(truncateMiddle ? 1 : nil)
                .truncationMode(truncateMiddle ? .middle : .tail)
                .multilineTextAlignment(.trailing)
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.vertical, 11)
        .accessibilityElement(children: .combine)
    }

    private func stepRow(_ step: FfiWorkflowStepRecord) -> some View {
        let tone: Color = {
            switch step.status {
            case .running, .verifying: return palette.accentSky
            case .succeeded: return palette.direct
            case .failed: return palette.danger
            case .pending, .canceled, .skipped: return palette.fgMuted
            }
        }()

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Circle()
                    .fill(tone)
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                Text(step.name)
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                if step.isWinner {
                    Image(systemName: "star.fill")
                        .font(OrbitTypography.iconMicro)
                        .foregroundStyle(palette.warning)
                        .accessibilityLabel(OrbitL10n.tr("Winner"))
                }
                Spacer(minLength: 4)
                Text(OrbitAutomationFormatters.stepStatusLabel(step.status))
                    .font(OrbitTypography.meta(.semibold))
                    .foregroundStyle(tone)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(tone.opacity(palette.isDark ? 0.18 : 0.14), in: Capsule())
            }

            if step.diffFiles > 0 || step.diffAdditions > 0 || step.diffDeletions > 0 {
                Text(OrbitL10n.fmt("+%d -%d · %d files", step.diffAdditions, step.diffDeletions, step.diffFiles))
                    .font(OrbitTypography.code())
                    .monospacedDigit()
                    .foregroundStyle(palette.fgMuted)
            }

            if let err = step.error, !err.isEmpty {
                Text(err)
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.danger)
                    .lineLimit(2)
            }
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.vertical, 11)
        .accessibilityElement(children: .combine)
    }

    private func workflowKindLabel(_ kind: FfiWorkflowKind) -> String {
        switch kind {
        case .dag: return "DAG"
        case .batchCsv: return OrbitL10n.tr("Batch CSV")
        case .bestOfN: return OrbitL10n.tr("Best of N")
        }
    }

    private func cancelWorkflow() async {
        isBusy = true
        let outcome = await store.runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.cancelWorkflowRun(hostId: hid, runId: runId)
        }
        isBusy = false
        switch outcome {
        case .success(let updated):
            OrbitHaptics.trigger(.action)
            onUpdated(updated)
            store.showToast(OrbitL10n.tr("Workflow canceled"))
        case .stale:
            break
        case .failure(let msg):
            OrbitHaptics.trigger(.warning)
            store.showToast(msg, isWarning: true)
        }
    }
}
