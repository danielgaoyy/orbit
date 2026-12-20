import SwiftUI

// MARK: - Automations Root List Sections & Rows

extension AutomationsSheet {
    func calmStatusSummary(for snapshot: AutomationsViewSnapshot, hostLabel: String?) -> String {
        let base: String = {
            if isInitialLoading {
                return OrbitL10n.tr("Loading automations…")
            }
            let active = snapshot.totalActiveRuntimeCount
            let sched = snapshot.activeScheduleCount
            if active > 0 && sched > 0 {
                return OrbitL10n.fmt("%d active · %d scheduled", active, sched)
            } else if active > 0 {
                return OrbitL10n.fmt("%d active", active)
            } else if sched > 0 {
                return OrbitL10n.fmt("%d scheduled", sched)
            } else if let loadError, !loadError.isEmpty {
                return OrbitL10n.tr("Unable to load automations")
            } else {
                return OrbitL10n.tr("All quiet")
            }
        }()
        if let hostLabel, !hostLabel.isEmpty {
            return "\(hostLabel) · \(base)"
        }
        return base
    }

    var automationsRootList: some View {
        let hostId = activeHostId
        let snapshot = cachedSnapshot
        let compactHost = store.hosts.count > 1 ? automationsCompactHostLabel(for: hostId, in: store) : nil
        let timersPaused = !navPath.isEmpty

        return ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: OrbitSpacing.lg) {
                // Calm status summary + multi-host selector
                VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                    Text(calmStatusSummary(for: snapshot, hostLabel: compactHost))
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.fgMuted)
                        .monospacedDigit()
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.horizontal, OrbitSpacing.xs)

                    OrbitAutomationsHostScopeBar(
                        hosts: store.hosts,
                        selectedHostId: hostId
                    ) { hid in
                        if hid != hostId {
                            cancelAllToggleTasks()
                            goals = []
                            monitors = []
                            timers = []
                            workflows = []
                            loadError = nil
                            pendingScheduleToggles.removeAll()
                            isInitialLoading = !hid.isEmpty
                            cachedSnapshot = .empty
                        }
                        overrideHostId = hid
                    }
                }

                // 6-Pill Filter Strip (All, Schedules, Goals, Timers, Monitors, Workflows — NO Hooks/Guardian!)
                filterPillStrip(snapshot: snapshot)

                if let loadError, !loadError.isEmpty {
                    OrbitSettingsErrorCard(message: loadError)
                }

                if hostId.isEmpty {
                    OrbitSettingsEmptyCard(
                        icon: "desktopcomputer",
                        title: OrbitL10n.tr("No host connected"),
                        subtitle: OrbitL10n.tr("Pair or connect a host in Settings to manage automations.")
                    )
                } else if isInitialLoading && snapshot.activeRuntimeItems.isEmpty && snapshot.visibleSchedules.isEmpty && snapshot.historyItems.isEmpty {
                    OrbitSettingsLoadingCard(message: OrbitL10n.tr("Loading automations…"))
                } else {
                    if !snapshot.activeRuntimeItems.isEmpty {
                        activeRuntimeSection(items: snapshot.activeRuntimeItems, hostLabel: compactHost, timersPaused: timersPaused)
                    }

                    if !snapshot.visibleSchedules.isEmpty {
                        schedulesSection(items: snapshot.visibleSchedules, hostLabel: compactHost)
                    }

                    if snapshot.activeRuntimeItems.isEmpty && snapshot.visibleSchedules.isEmpty && (loadError == nil || loadError?.isEmpty == true) {
                        emptyOrTemplatesSection(hasHistory: !snapshot.historyItems.isEmpty)
                    }

                    if !snapshot.historyItems.isEmpty {
                        historySection(items: snapshot.historyItems, hostLabel: compactHost, timersPaused: timersPaused)
                    }
                }
            }
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(.top, OrbitSpacing.sm)
            .padding(.bottom, OrbitSpacing.xxl)
        }
        .orbitSoftScrollEdgeEffect()
        .refreshable {
            let hid = activeHostId
            await OrbitSettingsRefreshHelper.settle {
                await loadAutomations(hostId: hid, showSpinnerIfEmpty: false)
            }
        }
    }

    private func filterPillStrip(snapshot: AutomationsViewSnapshot) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(OrbitAutomationFilter.allCases) { filter in
                    let selected = activeFilter == filter
                    let count = snapshot.badgeCount(for: filter)
                    Button {
                        OrbitHaptics.trigger(.selection)
                        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                            activeFilter = filter
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(filter.label)
                                .font(OrbitTypography.meta(selected ? .semibold : .medium))
                                .lineLimit(1)
                            if count > 0 {
                                Text("\(count)")
                                    .font(OrbitTypography.meta(.semibold))
                                    .monospacedDigit()
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(
                                        (selected ? palette.onPrimary : palette.fgPrimary).opacity(0.14),
                                        in: Capsule()
                                    )
                            }
                        }
                        .foregroundStyle(selected ? palette.onPrimary : palette.fgSecondary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .frame(minHeight: 32)
                        .background(selected ? palette.primary : palette.elevated, in: Capsule())
                        .overlay(
                            Capsule().strokeBorder(
                                selected ? Color.clear : palette.hairline,
                                lineWidth: 0.5
                            )
                        )
                        .frame(minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(count > 0 ? "\(filter.label), \(count)" : filter.label)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
    }

    // MARK: - Section 1: Active Runtime Work

    private func activeRuntimeSection(
        items: [OrbitAutomationActiveItem],
        hostLabel: String?,
        timersPaused: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            OrbitAutomationSectionHeader(title: OrbitL10n.tr("Active"))
            LazyVStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                    if idx > 0 { OrbitHairline().padding(.leading, 48) }
                    runtimeItemRow(item, hostLabel: hostLabel, dimmed: false, timersPaused: timersPaused)
                }
            }
            .orbitGroupedInsetCard()
        }
    }

    // MARK: - Section 2: Recurring Schedules

    private func schedulesSection(items: [FfiScheduleSpec], hostLabel: String?) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            OrbitAutomationSectionHeader(title: OrbitL10n.tr("Schedules"))
            LazyVStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.element.scheduleId) { idx, sched in
                    if idx > 0 { OrbitHairline().padding(.leading, 48) }
                    scheduleRow(sched, hostLabel: hostLabel)
                }
            }
            .orbitGroupedInsetCard()
        }
    }

    /// Schedule row with strictly isolated trailing `Toggle` (tapping row body pushes Detail; toggling switch only pauses/resumes).
    private func scheduleRow(_ sched: FfiScheduleSpec, hostLabel: String?) -> some View {
        let isActive = pendingScheduleToggles[sched.scheduleId] ?? (sched.status == .active)
        let cadence = OrbitAutomationFormatters.humanCron(sched.cronExpr)
        let subtitle: String = {
            var parts = [cadence]
            if sched.status == .completed {
                parts.append(OrbitL10n.tr("Completed"))
            } else if sched.runCount > 0 {
                parts.append(OrbitL10n.fmt("%d runs", Int(sched.runCount)))
            }
            if let hostLabel, !hostLabel.isEmpty {
                parts.append(hostLabel)
            }
            return parts.joined(separator: " · ")
        }()

        return HStack(spacing: OrbitSpacing.sm) {
            Button {
                OrbitHaptics.trigger(.selection)
                navPath.append(.scheduleDetail(sched.scheduleId))
            } label: {
                HStack(spacing: OrbitSpacing.md) {
                    Image(systemName: sched.kind == .heartbeat ? "heart.text.square" : "clock.arrow.circlepath")
                        .font(OrbitTypography.icon)
                        .foregroundStyle(isActive ? palette.fgPrimary : palette.fgMuted)
                        .frame(width: 24, alignment: .center)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(sched.name)
                            .font(OrbitTypography.subhead(.medium))
                            .foregroundStyle(isActive ? palette.fgPrimary : palette.fgSecondary)
                            .lineLimit(1)
                        Text(subtitle)
                            .font(OrbitTypography.meta(.regular))
                            .monospacedDigit()
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.vertical, 11)
                .frame(minHeight: OrbitSpacing.hitTarget)
                .contentShape(Rectangle())
                .accessibilityElement(children: .combine)
            }
            .buttonStyle(.plain)

            if sched.status != .completed {
                Toggle(OrbitL10n.fmt("Enable schedule %@", sched.name), isOn: Binding(
                    get: { isActive },
                    set: { nextOn in
                        toggleSchedule(sched, active: nextOn)
                    }
                ))
                .labelsHidden()
                .tint(palette.direct)
                .onChange(of: sched.status) { _, confirmed in
                    let confirmedOn = (confirmed == .active)
                    if pendingScheduleToggles[sched.scheduleId] == confirmedOn {
                        pendingScheduleToggles.removeValue(forKey: sched.scheduleId)
                    }
                }
            } else {
                Image(systemName: "chevron.right")
                    .font(OrbitTypography.iconMicro)
                    .foregroundStyle(palette.fgFaint)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .frame(minHeight: 56)
    }

    @ViewBuilder
    private func runtimeItemRow(
        _ item: OrbitAutomationActiveItem,
        hostLabel: String?,
        dimmed: Bool,
        timersPaused: Bool
    ) -> some View {
        switch item {
        case .goal(let goal):
            let passed = goal.criteria.filter(\.passed).count
            let subtitle: String = {
                var parts = ["\(goal.currentIteration)/\(goal.maxIterations)"]
                if !goal.criteria.isEmpty {
                    parts.append("\(passed)/\(goal.criteria.count)")
                }
                parts.append(OrbitAutomationFormatters.goalStatusLabel(goal.status))
                if let hostLabel, !hostLabel.isEmpty {
                    parts.append(hostLabel)
                }
                return parts.joined(separator: " · ")
            }()
            automationNavRow(
                icon: "target",
                title: goal.objective,
                subtitle: subtitle,
                trailingText: nil,
                statusTone: goalTone(goal.status),
                dimmed: dimmed
            ) {
                navPath.append(.goalDetail(goal.goalId))
            }

        case .timer(let timer):
            let timerSubtitle: String = {
                var parts: [String] = []
                if !timer.conditionLabel.isEmpty {
                    parts.append(timer.conditionLabel)
                }
                parts.append(OrbitAutomationFormatters.timerStateLabel(timer.state))
                if let hostLabel, !hostLabel.isEmpty {
                    parts.append(hostLabel)
                }
                return parts.joined(separator: " · ")
            }()
            Button {
                OrbitHaptics.trigger(.selection)
                navPath.append(.timerDetail(timer.timerId))
            } label: {
                HStack(spacing: OrbitSpacing.md) {
                    Image(systemName: "timer")
                        .font(OrbitTypography.icon)
                        .foregroundStyle(dimmed ? palette.fgMuted : palette.fgPrimary)
                        .frame(width: 24, alignment: .center)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(timer.prompt)
                            .font(OrbitTypography.subhead(.medium))
                            .foregroundStyle(dimmed ? palette.fgSecondary : palette.fgPrimary)
                            .lineLimit(1)
                        Text(timerSubtitle)
                            .font(OrbitTypography.meta(.regular))
                            .monospacedDigit()
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if timer.state == .armed {
                        OrbitTimerCountdownText(
                            fireAtMs: timer.fireAtMs,
                            font: OrbitTypography.meta(.semibold),
                            color: palette.accentSky,
                            isPaused: timersPaused
                        )
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(palette.accentSky.opacity(palette.isDark ? 0.18 : 0.12), in: Capsule())
                    }

                    Image(systemName: "chevron.right")
                        .font(OrbitTypography.iconMicro)
                        .foregroundStyle(palette.fgFaint)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, OrbitSpacing.lg)
                .padding(.vertical, 11)
                .frame(minHeight: 56)
                .opacity(dimmed ? 0.72 : 1.0)
                .contentShape(Rectangle())
                .accessibilityElement(children: .combine)
            }
            .buttonStyle(.plain)

        case .monitor(let mon):
            let subtitle: String = {
                var parts = [
                    OrbitAutomationFormatters.monitorStatusLabel(mon.status),
                    OrbitL10n.fmt("%d matches", Int(mon.matchCount))
                ]
                if let hostLabel, !hostLabel.isEmpty {
                    parts.append(hostLabel)
                }
                return parts.joined(separator: " · ")
            }()
            automationNavRow(
                icon: "waveform.path.ecg",
                title: mon.name,
                subtitle: subtitle,
                trailingText: nil,
                statusTone: monitorTone(mon.status),
                dimmed: dimmed
            ) {
                navPath.append(.monitorDetail(mon.monitorId))
            }

        case .workflow(let run):
            let completed = run.steps.filter { $0.status == .succeeded }.count
            let subtitle: String = {
                var parts = [
                    OrbitAutomationFormatters.workflowStatusLabel(run.status),
                    "\(completed)/\(run.steps.count) \(OrbitL10n.tr("steps"))"
                ]
                if let hostLabel, !hostLabel.isEmpty {
                    parts.append(hostLabel)
                }
                return parts.joined(separator: " · ")
            }()
            automationNavRow(
                icon: "square.3.layers.3d",
                title: run.name,
                subtitle: subtitle,
                trailingText: nil,
                statusTone: workflowTone(run.status),
                dimmed: dimmed
            ) {
                navPath.append(.workflowDetail(run.runId))
            }
        }
    }

    private func automationNavRow(
        icon: String,
        title: String,
        subtitle: String,
        trailingText: String?,
        statusTone: Color,
        dimmed: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            OrbitHaptics.trigger(.selection)
            action()
        } label: {
            HStack(spacing: OrbitSpacing.md) {
                Image(systemName: icon)
                    .font(OrbitTypography.icon)
                    .foregroundStyle(dimmed ? palette.fgMuted : statusTone)
                    .frame(width: 24, alignment: .center)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(OrbitTypography.subhead(.medium))
                        .foregroundStyle(dimmed ? palette.fgSecondary : palette.fgPrimary)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(OrbitTypography.meta(.regular))
                        .monospacedDigit()
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if let trailingText {
                    Text(trailingText)
                        .font(OrbitTypography.meta(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(statusTone)
                }

                Image(systemName: "chevron.right")
                    .font(OrbitTypography.iconMicro)
                    .foregroundStyle(palette.fgFaint)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(.vertical, 11)
            .frame(minHeight: 56)
            .opacity(dimmed ? 0.72 : 1.0)
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Empty & Quick-Start Templates Section

    @ViewBuilder
    private func emptyOrTemplatesSection(hasHistory: Bool) -> some View {
        if activeFilter == .all || activeFilter == .schedules {
            if !hasHistory {
                OrbitSettingsEmptyCard(
                    icon: "clock.arrow.circlepath",
                    title: activeFilter == .schedules
                        ? OrbitL10n.tr("No schedules yet")
                        : OrbitL10n.tr("No active automations"),
                    subtitle: activeFilter == .schedules
                        ? OrbitL10n.tr("Create a recurring cron job or start from a quick template below.")
                        : OrbitL10n.tr("Schedules, goals, timers, monitors, and workflows on this host appear here.")
                )
            }

            VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                OrbitAutomationSectionHeader(title: OrbitL10n.tr("Quick-Start Templates"))
                VStack(spacing: 0) {
                    ForEach(Array(OrbitAutomationTemplates.all.enumerated()), id: \.element.id) { idx, tpl in
                        if idx > 0 { OrbitHairline().padding(.leading, 48) }
                        Button {
                            OrbitHaptics.trigger(.selection)
                            navPath.append(
                                .create(
                                    kind: .schedules,
                                    presetName: tpl.title,
                                    presetCron: tpl.cron,
                                    presetPrompt: tpl.prompt
                                )
                            )
                        } label: {
                            HStack(spacing: OrbitSpacing.md) {
                                Image(systemName: tpl.icon)
                                    .font(OrbitTypography.icon)
                                    .foregroundStyle(palette.accentSky)
                                    .frame(width: 24, alignment: .center)
                                    .accessibilityHidden(true)

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(tpl.title)
                                            .font(OrbitTypography.subhead(.medium))
                                            .foregroundStyle(palette.fgPrimary)
                                            .lineLimit(1)
                                            .layoutPriority(1)
                                        Text(tpl.cadenceLabel)
                                            .font(OrbitTypography.meta(.semibold))
                                            .monospacedDigit()
                                            .foregroundStyle(palette.fgSecondary)
                                            .lineLimit(1)
                                            .fixedSize(horizontal: true, vertical: false)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 2)
                                            .background(palette.subtleFill, in: Capsule())
                                    }
                                    Text(tpl.description)
                                        .font(OrbitTypography.meta(.regular))
                                        .foregroundStyle(palette.fgMuted)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)

                                Image(systemName: "plus.circle")
                                    .font(OrbitTypography.icon)
                                    .foregroundStyle(palette.accentSky)
                                    .accessibilityHidden(true)
                            }
                            .padding(.horizontal, OrbitSpacing.lg)
                            .padding(.vertical, 11)
                            .frame(minHeight: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                            .accessibilityElement(children: .combine)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .orbitGroupedInsetCard()
            }
        } else {
            OrbitSettingsEmptyCard(
                icon: activeFilter.createKind.systemImage,
                title: emptyTitleForFilter,
                subtitle: emptySubtitleForFilter
            )
        }
    }

    private var emptyTitleForFilter: String {
        switch activeFilter {
        case .goals: return OrbitL10n.tr("No active goals")
        case .timers: return OrbitL10n.tr("No armed timers")
        case .monitors: return OrbitL10n.tr("No active monitors")
        case .workflows: return OrbitL10n.tr("No running workflows")
        case .all, .schedules: return OrbitL10n.tr("No active automations")
        }
    }

    private var emptySubtitleForFilter: String {
        switch activeFilter {
        case .goals: return OrbitL10n.tr("Tap New to launch a self-verifying autonomous goal loop.")
        case .timers: return OrbitL10n.tr("Tap New to arm a conditional wakeup timer.")
        case .monitors: return OrbitL10n.tr("Tap New to watch a log file, command output, or HTTP endpoint.")
        case .workflows: return OrbitL10n.tr("Tap New to orchestrate a multi-step DAG workflow.")
        case .all, .schedules: return OrbitL10n.tr("Tap New to create an automation.")
        }
    }

    // MARK: - Section 3: Collapsible History

    private func historySection(
        items: [OrbitAutomationActiveItem],
        hostLabel: String?,
        timersPaused: Bool
    ) -> some View {
        let visible = Array(items.prefix(historyVisibleLimit))
        let remaining = max(0, items.count - visible.count)

        return VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            VStack(spacing: 0) {
                Button {
                    OrbitHaptics.trigger(.selection)
                    OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                        historyExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: OrbitSpacing.sm) {
                        Text(OrbitL10n.tr("History"))
                            .font(OrbitTypography.subhead(.medium))
                            .foregroundStyle(palette.fgPrimary)
                        Text(OrbitL10n.fmt("%d items", items.count))
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .monospacedDigit()
                        Spacer(minLength: 0)
                        Image(systemName: historyExpanded ? "chevron.up" : "chevron.down")
                            .font(OrbitTypography.iconMicro)
                            .foregroundStyle(palette.fgMuted)
                            .accessibilityHidden(true)
                    }
                    .padding(.horizontal, OrbitSpacing.lg)
                    .padding(.vertical, 13)
                    .frame(minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityValue(historyExpanded ? OrbitL10n.tr("Expanded") : OrbitL10n.tr("Collapsed"))

                if historyExpanded {
                    LazyVStack(spacing: 0) {
                        ForEach(visible) { item in
                            OrbitHairline().padding(.leading, 48)
                            runtimeItemRow(item, hostLabel: hostLabel, dimmed: true, timersPaused: timersPaused)
                        }

                        if remaining > 0 {
                            OrbitHairline().padding(.leading, OrbitSpacing.lg)
                            Button {
                                OrbitHaptics.trigger(.selection)
                                historyVisibleLimit += 20
                            } label: {
                                Text(OrbitL10n.fmt("Show more (%d remaining)", remaining))
                                    .font(OrbitTypography.meta(.semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(palette.accentSky)
                                    .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                                    .padding(.vertical, 10)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .orbitGroupedInsetCard()
        }
    }

    // MARK: - Semantic Tones

    private func goalTone(_ status: FfiGoalStatus) -> Color {
        switch status {
        case .running, .verifying: return palette.accentSky
        case .paused: return palette.warning
        case .succeeded: return palette.direct
        case .failed: return palette.danger
        case .canceled: return palette.fgMuted
        }
    }

    private func monitorTone(_ status: FfiMonitorStatus) -> Color {
        switch status {
        case .active: return palette.direct
        case .triggered: return palette.accentSky
        case .paused: return palette.warning
        case .error: return palette.danger
        case .stopped: return palette.fgMuted
        }
    }

    private func workflowTone(_ status: FfiWorkflowRunStatus) -> Color {
        switch status {
        case .pending, .running: return palette.accentSky
        case .succeeded: return palette.direct
        case .partialFailure: return palette.warning
        case .failed: return palette.danger
        case .canceled: return palette.fgMuted
        }
    }
}
