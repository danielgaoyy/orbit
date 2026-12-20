import AppKit
import OrbitAppleDesign
import SwiftUI

// MARK: - Automations Tab 3: Live Runs (Goals, Conditional Timers & Monitor Watches)

extension OrbitMacAutomationsView {
    @ViewBuilder
    func liveRunsTabContent(palette: OrbitPalette, multiHost: Bool) -> some View {
        let isAppVisible = OrbitMacAppVisibilityState.shared.isVisible
        let hasLiveGoal = allGoals.contains { $0.goal.status == .running || $0.goal.status == .verifying }
        let hasArmedTimers = allTimers.contains { $0.timer.state == .armed }

        // 1. Autonomous Goals (TimelineView strictly gated on live goals AND app visibility!)
        sectionBlock(title: OrbitL10n.tr("Autonomous Goals"), count: allGoals.count, palette: palette) {
            if allGoals.isEmpty {
                emptyCard(OrbitL10n.tr("No autonomous goals running across online hosts"), palette: palette)
            } else if hasLiveGoal && isAppVisible {
                TimelineView(.periodic(from: .now, by: 1.0)) { context in
                    let nowMs = Int64(context.date.timeIntervalSince1970 * 1_000)
                    goalsListBody(nowMs: nowMs, multiHost: multiHost, palette: palette)
                }
            } else {
                goalsListBody(
                    nowMs: Int64(Date().timeIntervalSince1970 * 1_000),
                    multiHost: multiHost,
                    palette: palette
                )
            }
        }

        // 2. Conditional Timers (TimelineView strictly gated on armed timers AND app visibility!)
        sectionBlock(
            title: OrbitL10n.tr("Conditional Timers"),
            count: allTimers.count,
            palette: palette,
            headerTrailing: {
                OrbitMacPillButton(title: OrbitL10n.tr("New Timer"), systemImage: "plus") {
                    isCreateTimerPresented = true
                }
            }
        ) {
            if allTimers.isEmpty {
                emptyCard(OrbitL10n.tr("No conditional timers armed"), palette: palette)
            } else if hasArmedTimers && isAppVisible {
                TimelineView(.periodic(from: .now, by: 1.0)) { context in
                    let nowMs = Int64(context.date.timeIntervalSince1970 * 1_000)
                    timersListBody(nowMs: nowMs, multiHost: multiHost, palette: palette)
                }
            } else {
                timersListBody(
                    nowMs: Int64(Date().timeIntervalSince1970 * 1_000),
                    multiHost: multiHost,
                    palette: palette
                )
            }
        }

        // 3. Monitor Watches
        sectionBlock(title: OrbitL10n.tr("Monitor Watches"), count: allMonitors.count, palette: palette) {
            if allMonitors.isEmpty {
                emptyCard(OrbitL10n.tr("No active monitor watches"), palette: palette)
            } else {
                VStack(spacing: 8) {
                    ForEach(allMonitors, id: \.key) { entry in
                        let key = entry.key
                        let isActive = entry.monitor.status == .active || entry.monitor.status == .paused
                        let isStopping = stoppingMonitorKeys.contains(key)

                        OrbitMacSurfaceCard(cornerRadius: 10) {
                            HStack(alignment: .top, spacing: 12) {
                                Image(systemName: monitorIcon(entry.monitor.kind))
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(isActive ? palette.direct : palette.fgMuted)
                                    .padding(.top, 2)

                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 7) {
                                        Text(entry.monitor.name)
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundStyle(palette.fgPrimary)
                                        statusPill(
                                            monitorStatusLabel(entry.monitor.status),
                                            color: monitorStatusColor(entry.monitor.status, palette: palette)
                                        )
                                        if multiHost {
                                            metaChip(entry.hostName, palette: palette)
                                        }
                                    }

                                    Text(monitorDetailDescription(entry.monitor.kind))
                                        .font(.system(size: 12, design: .monospaced))
                                        .foregroundStyle(palette.fgMuted)
                                        .lineLimit(2)

                                    HStack(spacing: 8) {
                                        Text("\(entry.monitor.matchCount) \(OrbitL10n.tr("matches"))")
                                            .font(.system(size: 11, design: .monospaced))
                                            .monospacedDigit()
                                            .foregroundStyle(palette.fgSecondary)
                                        if let preview = entry.monitor.lastEventPreview, !preview.isEmpty {
                                            Text("· \(preview)")
                                                .font(.system(size: 11))
                                                .foregroundStyle(palette.fgMuted)
                                                .lineLimit(1)
                                        }
                                    }
                                }

                                Spacer(minLength: 8)

                                HStack(spacing: 6) {
                                    if isActive {
                                        OrbitMacPillButton(
                                            title: isStopping ? OrbitL10n.tr("Stopping…") : OrbitL10n.tr("Stop Monitor"),
                                            systemImage: "stop.fill",
                                            tint: palette.danger
                                        ) {
                                            Task { @MainActor in
                                                await stopMonitorWatch(hostId: entry.hostId, monitorId: entry.monitor.monitorId)
                                            }
                                        }
                                        .disabled(isStopping)
                                    }
                                    if !entry.monitor.agentId.isEmpty {
                                        OrbitMacPillButton(title: OrbitL10n.tr("Open")) {
                                            store.selectSession(hostId: entry.hostId, agentId: entry.monitor.agentId)
                                        }
                                    }
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func goalsListBody(nowMs: Int64, multiHost: Bool, palette: OrbitPalette) -> some View {
        VStack(spacing: 10) {
            ForEach(allGoals, id: \.key) { entry in
                let goal = entry.goal
                let isPaused = goal.status == .paused
                let isLive = goal.status == .running || goal.status == .verifying
                let isTerminal = goal.status == .succeeded || goal.status == .failed || goal.status == .canceled
                let progress: Double = {
                    guard goal.maxIterations > 0 else { return 0 }
                    return min(1.0, Double(goal.currentIteration) / Double(goal.maxIterations))
                }()
                let elapsedSecs = isLive
                    ? OrbitMacStageOverviewLogic.computeGoalElapsedSeconds(goal: goal, nowMs: nowMs)
                    : goal.activeDurationSecs
                let passedCriteria = goal.criteria.filter(\.passed).count

                OrbitMacSurfaceCard(cornerRadius: 11) {
                    VStack(alignment: .leading, spacing: 10) {
                        // Top Row: Objective + Actions
                        HStack(alignment: .top, spacing: 12) {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 7) {
                                    statusPill(
                                        goalStatusLabel(goal.status),
                                        color: goalStatusColor(goal.status, palette: palette)
                                    )
                                    Text("Iter \(goal.currentIteration)/\(goal.maxIterations)")
                                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(palette.fgMuted)
                                    if elapsedSecs > 0 {
                                        Text("· \(OrbitMacStageOverviewLogic.formatGoalDuration(seconds: elapsedSecs))")
                                            .font(.system(size: 11, design: .monospaced))
                                            .monospacedDigit()
                                            .foregroundStyle(palette.fgMuted)
                                    }
                                    if multiHost {
                                        metaChip(entry.hostName, palette: palette)
                                    }
                                }

                                Text(goal.objective)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(palette.fgPrimary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }

                            Spacer(minLength: 8)

                            HStack(spacing: 6) {
                                if !isTerminal {
                                    OrbitMacPillButton(title: OrbitL10n.tr("Verify Now"), systemImage: "checkmark.circle") {
                                        Task { @MainActor in
                                            await store.controlGoalRun(
                                                hostId: entry.hostId,
                                                goalId: goal.goalId,
                                                action: .verifyNow
                                            )
                                        }
                                    }
                                    OrbitMacPillButton(
                                        title: isPaused ? OrbitL10n.tr("Resume") : OrbitL10n.tr("Pause"),
                                        systemImage: isPaused ? "play.fill" : "pause.fill"
                                    ) {
                                        Task { @MainActor in
                                            await store.controlGoalRun(
                                                hostId: entry.hostId,
                                                goalId: goal.goalId,
                                                action: isPaused ? .resume : .pause
                                            )
                                        }
                                    }
                                    OrbitMacPillButton(title: OrbitL10n.tr("Edit"), systemImage: "pencil") {
                                        store.ui.editGoalRequest = OrbitMacEditGoalRequest(
                                            hostId: entry.hostId,
                                            goal: goal
                                        )
                                    }
                                    OrbitMacPillButton(
                                        title: OrbitL10n.tr("Cancel"),
                                        systemImage: "stop.fill",
                                        tint: palette.danger
                                    ) {
                                        pendingCancelGoal = (entry.hostId, goal)
                                    }
                                }
                                if !goal.agentId.isEmpty {
                                    OrbitMacPillButton(title: OrbitL10n.tr("Open"), systemImage: "arrow.up.right") {
                                        store.selectSession(hostId: entry.hostId, agentId: goal.agentId)
                                    }
                                }
                            }
                        }

                        // Iteration Progress Bar
                        if goal.maxIterations > 0 {
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Capsule()
                                        .fill(palette.subtleFill)
                                    Capsule()
                                        .fill(goalStatusColor(goal.status, palette: palette))
                                        .frame(width: max(4, geo.size.width * progress))
                                }
                            }
                            .frame(height: 5)
                        }

                        // Criteria Checklist
                        if !goal.criteria.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("\(OrbitL10n.tr("Success Criteria")) (\(passedCriteria)/\(goal.criteria.count))")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(palette.fgMuted)
                                ForEach(goal.criteria, id: \.id) { criterion in
                                    HStack(alignment: .top, spacing: 6) {
                                        Image(systemName: criterion.passed ? "checkmark.circle.fill" : "circle")
                                            .font(.system(size: 12))
                                            .foregroundStyle(criterion.passed ? palette.direct : palette.fgFaint)
                                            .padding(.top, 1)
                                        Text(criterion.label)
                                            .font(.system(size: 12))
                                            .foregroundStyle(criterion.passed ? palette.fgMuted : palette.fgPrimary)
                                            .strikethrough(criterion.passed, color: palette.fgFaint)
                                    }
                                }
                            }
                            .padding(9)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(palette.recessed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }

                        // Verify command / last exit code
                        if let verifyCmd = goal.verifyCommand, !verifyCmd.isEmpty {
                            HStack(spacing: 6) {
                                Image(systemName: "terminal")
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.fgMuted)
                                Text(verifyCmd)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(palette.fgSecondary)
                                    .lineLimit(1)
                                if let code = goal.lastVerifyExitCode {
                                    statusPill(
                                        code == 0 ? OrbitL10n.tr("Verify Passed") : "Exit \(code)",
                                        color: code == 0 ? palette.direct : palette.danger
                                    )
                                }
                            }
                        }

                        // Pause Reason Callout
                        if let reason = goal.pauseReason?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !reason.isEmpty
                        {
                            HStack(alignment: .top, spacing: 7) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.system(size: 12))
                                    .foregroundStyle(palette.warning)
                                    .padding(.top, 1)
                                Text(reason)
                                    .font(.system(size: 12))
                                    .foregroundStyle(palette.fgPrimary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(palette.warning.opacity(0.11), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(palette.warning.opacity(0.32), lineWidth: 0.5)
                            )
                        }
                    }
                    .padding(14)
                }
            }
        }
    }

    @ViewBuilder
    private func timersListBody(nowMs: Int64, multiHost: Bool, palette: OrbitPalette) -> some View {
        VStack(spacing: 8) {
            ForEach(allTimers, id: \.key) { entry in
                let timer = entry.timer
                let isArmed = timer.state == .armed
                let countdown = isArmed
                    ? OrbitMacStageOverviewLogic.formatTimerCountdown(fireAtMs: timer.fireAtMs, nowMs: nowMs)
                    : timerStateLabel(timer.state)

                OrbitMacSurfaceCard(cornerRadius: 10) {
                    HStack(alignment: .center, spacing: 12) {
                        HStack(spacing: 5) {
                            Image(systemName: "alarm")
                                .font(.system(size: 12, weight: .medium))
                            Text(countdown)
                                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                                .monospacedDigit()
                        }
                        .foregroundStyle(isArmed ? palette.accentSky : palette.fgMuted)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(
                            (isArmed ? palette.accentSky : palette.fgMuted).opacity(0.11),
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                        )

                        VStack(alignment: .leading, spacing: 3) {
                            Text(timer.prompt)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(2)
                            HStack(spacing: 6) {
                                Text(timer.conditionLabel.isEmpty ? OrbitL10n.tr("Fixed timer") : timer.conditionLabel)
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.fgMuted)
                                if let reason = timer.resolvedReason, !reason.isEmpty {
                                    Text("· \(reason)")
                                        .font(.system(size: 11))
                                        .foregroundStyle(palette.fgFaint)
                                }
                                if multiHost {
                                    Text("· \(entry.hostName)")
                                        .font(.system(size: 11))
                                        .foregroundStyle(palette.fgFaint)
                                }
                            }
                        }

                        Spacer(minLength: 8)

                        HStack(spacing: 6) {
                            if isArmed {
                                OrbitMacPillButton(title: OrbitL10n.tr("Fire Now"), systemImage: "play.fill") {
                                    Task { @MainActor in
                                        await store.fireConditionalTimerNow(
                                            hostId: entry.hostId,
                                            timerId: timer.timerId
                                        )
                                    }
                                }
                                OrbitMacPillButton(
                                    title: OrbitL10n.tr("Cancel"),
                                    systemImage: "xmark",
                                    tint: palette.danger
                                ) {
                                    Task { @MainActor in
                                        await store.cancelConditionalTimer(
                                            hostId: entry.hostId,
                                            timerId: timer.timerId
                                        )
                                    }
                                }
                            }
                            if !timer.agentId.isEmpty {
                                OrbitMacPillButton(title: OrbitL10n.tr("Open")) {
                                    store.selectSession(hostId: entry.hostId, agentId: timer.agentId)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                }
            }
        }
    }

    // MARK: - Live Runs Status Formatters & Monitor Operations

    func goalStatusLabel(_ status: FfiGoalStatus) -> String {
        switch status {
        case .running: return OrbitL10n.tr("Running")
        case .verifying: return OrbitL10n.tr("Verifying")
        case .paused: return OrbitL10n.tr("Paused")
        case .succeeded: return OrbitL10n.tr("Succeeded")
        case .failed: return OrbitL10n.tr("Failed")
        case .canceled: return OrbitL10n.tr("Canceled")
        }
    }

    func goalStatusColor(_ status: FfiGoalStatus, palette: OrbitPalette) -> Color {
        switch status {
        case .running: return palette.direct
        case .verifying: return palette.accentSky
        case .paused: return palette.warning
        case .succeeded: return palette.direct
        case .failed: return palette.danger
        case .canceled: return palette.fgMuted
        }
    }

    func timerStateLabel(_ state: FfiConditionalTimerState) -> String {
        switch state {
        case .armed: return OrbitL10n.tr("Armed")
        case .fired: return OrbitL10n.tr("Fired")
        case .canceledEarly: return OrbitL10n.tr("Resolved Early")
        case .canceledManual: return OrbitL10n.tr("Canceled")
        }
    }

    func monitorIcon(_ kind: FfiMonitorKind) -> String {
        switch kind {
        case .commandStream: return "terminal"
        case .logFileTail: return "doc.text.magnifyingglass"
        case .httpHealth: return "network"
        }
    }

    func monitorDetailDescription(_ kind: FfiMonitorKind) -> String {
        switch kind {
        case let .commandStream(command, args, pattern):
            let cmd = ([command] + args).joined(separator: " ")
            if let pattern, !pattern.isEmpty {
                return "\(cmd)  ·  /\(pattern)/"
            }
            return cmd
        case let .logFileTail(path, pattern):
            return "\(path)  ·  /\(pattern)/"
        case let .httpHealth(url, expectStatus, intervalSecs):
            return "\(url)  ·  HTTP \(expectStatus) every \(intervalSecs)s"
        }
    }

    func monitorStatusLabel(_ status: FfiMonitorStatus) -> String {
        switch status {
        case .active: return OrbitL10n.tr("Watching")
        case .paused: return OrbitL10n.tr("Paused")
        case .triggered: return OrbitL10n.tr("Triggered")
        case .stopped: return OrbitL10n.tr("Stopped")
        case .error: return OrbitL10n.tr("Error")
        }
    }

    func monitorStatusColor(_ status: FfiMonitorStatus, palette: OrbitPalette) -> Color {
        switch status {
        case .active: return palette.direct
        case .paused: return palette.warning
        case .triggered: return palette.accentSky
        case .stopped: return palette.fgMuted
        case .error: return palette.danger
        }
    }

    func stopMonitorWatch(hostId: String, monitorId: String) async {
        guard let core = store.session?.core else { return }
        let key = "\(hostId)::\(monitorId)"
        stoppingMonitorKeys.insert(key)
        defer { stoppingMonitorKeys.remove(key) }

        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.stopMonitorWatch(hostId: hostId, monitorId: monitorId)
            }
            await store.fleet.refreshHostDetail(hostId: hostId, core: core)
            store.showToast(OrbitL10n.tr("Stopped monitor watch"), style: .info)
        } catch {
            store.showToast(error.localizedDescription, style: .error)
        }
    }
}
