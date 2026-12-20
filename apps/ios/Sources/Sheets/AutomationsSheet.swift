import SwiftUI

// MARK: - Standalone Full-Screen Minimalist Grouped-Inset Automations (H-48, H-49, H-50)

struct AutomationsSheet: View {
    @ObservedObject var store: OrbitIosStore

    @Environment(\.dismiss) private var dismiss
    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var navPath: [OrbitAutomationRoute] = []
    @State private var activeFilter: OrbitAutomationFilter = .all
    @State private var overrideHostId: String? = nil

    // Host-scoped automation lists (strict host isolation; never bleed across hosts)
    @State private var goals: [FfiGoalRunRecord] = []
    @State private var monitors: [FfiMonitorWatchRecord] = []
    @State private var timers: [FfiConditionalTimerRecord] = []
    @State private var workflows: [FfiWorkflowRunRecord] = []
    @State private var pendingScheduleToggles: [String: Bool] = [:]

    @State private var isInitialLoading = false
    @State private var loadError: String? = nil
    @State private var loadNonce: UInt64 = 0
    @State private var historyExpanded = false
    @State private var historyVisibleLimit = 20
    @State private var toggleTasks: [String: Task<Void, Never>] = [:]

    private struct AutomationsViewSnapshot {
        let visibleSchedules: [FfiScheduleSpec]
        let activeRuntimeItems: [OrbitAutomationActiveItem]
        let historyItems: [OrbitAutomationActiveItem]
        let activeScheduleCount: Int
        let activeGoalCount: Int
        let activeMonitorCount: Int
        let activeWorkflowCount: Int
        let armedTimerCount: Int

        var totalActiveRuntimeCount: Int {
            activeGoalCount + activeMonitorCount + activeWorkflowCount + armedTimerCount
        }

        func badgeCount(for filter: OrbitAutomationFilter) -> Int {
            switch filter {
            case .all: return totalActiveRuntimeCount + activeScheduleCount
            case .schedules: return activeScheduleCount
            case .goals: return activeGoalCount
            case .timers: return armedTimerCount
            case .monitors: return activeMonitorCount
            case .workflows: return activeWorkflowCount
            }
        }
    }

    private var activeHostId: String {
        if let overrideHostId, store.hosts.contains(where: { $0.hostId == overrideHostId }) {
            return overrideHostId
        }
        return store.selectedHostId ?? store.hosts.first?.hostId ?? ""
    }

    private func makeSnapshot(hostId: String, filter: OrbitAutomationFilter) -> AutomationsViewSnapshot {
        let rawSchedules = store.detail(forHostId: hostId)?.schedules ?? []
        var activeScheduleCount = 0
        for sched in rawSchedules where sched.status == .active {
            activeScheduleCount += 1
        }
        let visibleSchedules: [FfiScheduleSpec] = {
            guard filter == .all || filter == .schedules else { return [] }
            return rawSchedules.sorted { lhs, rhs in
                let lActive = lhs.status == .active
                let rActive = rhs.status == .active
                if lActive != rActive { return lActive }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
        }()

        var activeGoalCount = 0
        var activeMonitorCount = 0
        var activeWorkflowCount = 0
        var armedTimerCount = 0

        var primaryActive: [OrbitAutomationActiveItem] = []
        var armedTimers: [FfiConditionalTimerRecord] = []
        var history: [OrbitAutomationActiveItem] = []

        let includeGoals = (filter == .all || filter == .goals)
        for goal in goals {
            if OrbitAutomationFormatters.isGoalActive(goal.status) {
                activeGoalCount += 1
                if includeGoals { primaryActive.append(.goal(goal)) }
            } else if includeGoals {
                history.append(.goal(goal))
            }
        }

        let includeMonitors = (filter == .all || filter == .monitors)
        for mon in monitors {
            if OrbitAutomationFormatters.isMonitorActive(mon.status) {
                activeMonitorCount += 1
                if includeMonitors { primaryActive.append(.monitor(mon)) }
            } else if includeMonitors {
                history.append(.monitor(mon))
            }
        }

        let includeWorkflows = (filter == .all || filter == .workflows)
        for run in workflows {
            if OrbitAutomationFormatters.isWorkflowActive(run.status) {
                activeWorkflowCount += 1
                if includeWorkflows { primaryActive.append(.workflow(run)) }
            } else if includeWorkflows {
                history.append(.workflow(run))
            }
        }

        let includeTimers = (filter == .all || filter == .timers)
        for timer in timers {
            if timer.state == .armed {
                armedTimerCount += 1
                if includeTimers { armedTimers.append(timer) }
            } else if includeTimers {
                history.append(.timer(timer))
            }
        }

        primaryActive.sort { $0.sortTimestampMs > $1.sortTimestampMs }
        armedTimers.sort { $0.fireAtMs < $1.fireAtMs }
        history.sort { $0.sortTimestampMs > $1.sortTimestampMs }

        return AutomationsViewSnapshot(
            visibleSchedules: visibleSchedules,
            activeRuntimeItems: primaryActive + armedTimers.map { .timer($0) },
            historyItems: history,
            activeScheduleCount: activeScheduleCount,
            activeGoalCount: activeGoalCount,
            activeMonitorCount: activeMonitorCount,
            activeWorkflowCount: activeWorkflowCount,
            armedTimerCount: armedTimerCount
        )
    }

    private func calmStatusSummary(for snapshot: AutomationsViewSnapshot, hostLabel: String?) -> String {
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

    var body: some View {
        ZStack(alignment: .top) {
            NavigationStack(path: $navPath) {
                automationsRootList
                    .background(palette.groupedCanvas.ignoresSafeArea())
                    .navigationTitle(OrbitL10n.tr("Automations"))
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            Button {
                                OrbitHaptics.trigger(.selection)
                                dismiss()
                            } label: {
                                Image(systemName: "xmark")
                                    .font(OrbitTypography.iconSmall.weight(.semibold))
                                    .foregroundStyle(palette.fgSecondary)
                                    .frame(width: 30, height: 30)
                                    .background(palette.subtleFill, in: Circle())
                                    .orbitHitTarget()
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(OrbitL10n.tr("Close"))
                        }
                        ToolbarItem(placement: .topBarTrailing) {
                            Menu {
                                Section(OrbitL10n.tr("New Automation")) {
                                    ForEach(OrbitAutomationCreateKind.allCases) { kind in
                                        Button {
                                            OrbitHaptics.trigger(.selection)
                                            navPath.append(
                                                .create(
                                                    kind: kind,
                                                    presetName: nil,
                                                    presetCron: nil,
                                                    presetPrompt: nil
                                                )
                                            )
                                        } label: {
                                            Label(kind.label, systemImage: kind.systemImage)
                                        }
                                    }
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "plus")
                                        .font(OrbitTypography.iconMicro)
                                        .accessibilityHidden(true)
                                    Text(OrbitL10n.tr("New"))
                                        .font(OrbitTypography.meta(.semibold))
                                        .lineLimit(1)
                                }
                                .foregroundStyle(activeHostId.isEmpty ? palette.fgMuted : palette.onPrimary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .frame(minHeight: 32)
                                .background(activeHostId.isEmpty ? palette.subtleFill : palette.primary, in: Capsule())
                                .frame(minHeight: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                            } primaryAction: {
                                OrbitHaptics.trigger(.selection)
                                navPath.append(
                                    .create(
                                        kind: activeFilter.createKind,
                                        presetName: nil,
                                        presetCron: nil,
                                        presetPrompt: nil
                                    )
                                )
                            }
                            .disabled(activeHostId.isEmpty)
                            .accessibilityLabel(OrbitL10n.tr("Create new automation"))
                        }
                    }
                    .navigationDestination(for: OrbitAutomationRoute.self) { route in
                        destinationView(for: route)
                    }
            }

            OrbitFullScreenToastOverlay(store: store)
        }
        .task(id: activeHostId) {
            cancelAllToggleTasks()
            goals = []
            monitors = []
            timers = []
            workflows = []
            loadError = nil
            pendingScheduleToggles.removeAll()
            historyExpanded = false
            historyVisibleLimit = 20
            await loadAutomations(hostId: activeHostId, showSpinnerIfEmpty: true)
        }
        .onChange(of: activeFilter) {
            historyExpanded = false
            historyVisibleLimit = 20
        }
        .onDisappear {
            loadNonce &+= 1
            cancelAllToggleTasks()
        }
    }

    private func cancelAllToggleTasks() {
        for task in toggleTasks.values {
            task.cancel()
        }
        toggleTasks.removeAll()
    }

    // MARK: - Root List Surface

    private var automationsRootList: some View {
        let hostId = activeHostId
        let snapshot = makeSnapshot(hostId: hostId, filter: activeFilter)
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

    // MARK: - Navigation Destination Router (Single NavigationStack, Zero Nested Sheets)

    @ViewBuilder
    private func destinationView(for route: OrbitAutomationRoute) -> some View {
        switch route {
        case .scheduleDetail(let scheduleId):
            OrbitScheduleDetailPage(
                store: store,
                hostId: activeHostId,
                scheduleId: scheduleId,
                onEdit: {
                    navPath.append(.editSchedule(scheduleId))
                },
                onDeleted: {
                    if !navPath.isEmpty { navPath.removeLast() }
                }
            )

        case .editSchedule(let scheduleId):
            OrbitEditSchedulePage(
                store: store,
                hostId: activeHostId,
                scheduleId: scheduleId,
                onSaved: {
                    if !navPath.isEmpty { navPath.removeLast() }
                }
            )

        case .goalDetail(let goalId):
            OrbitGoalDetailPage(
                store: store,
                hostId: activeHostId,
                goalId: goalId,
                goal: goals.first(where: { $0.goalId == goalId }),
                onUpdated: { updated in
                    upsertGoal(updated)
                }
            )

        case .timerDetail(let timerId):
            OrbitTimerDetailPage(
                store: store,
                hostId: activeHostId,
                timerId: timerId,
                timer: timers.first(where: { $0.timerId == timerId }),
                onUpdated: { updated in
                    upsertTimer(updated)
                }
            )

        case .monitorDetail(let monitorId):
            OrbitMonitorDetailPage(
                store: store,
                hostId: activeHostId,
                monitorId: monitorId,
                monitor: monitors.first(where: { $0.monitorId == monitorId }),
                onUpdated: { updated in
                    upsertMonitor(updated)
                }
            )

        case .workflowDetail(let runId):
            OrbitWorkflowDetailPage(
                store: store,
                hostId: activeHostId,
                runId: runId,
                workflow: workflows.first(where: { $0.runId == runId }),
                onUpdated: { updated in
                    upsertWorkflow(updated)
                }
            )

        case .create(let kind, let presetName, let presetCron, let presetPrompt):
            OrbitCreateAutomationPage(
                store: store,
                hostId: activeHostId,
                initialKind: kind,
                presetName: presetName,
                presetCron: presetCron,
                presetPrompt: presetPrompt,
                onCreatedGoal: { record in
                    upsertGoal(record)
                    if !navPath.isEmpty { navPath.removeLast() }
                },
                onCreatedMonitor: { record in
                    upsertMonitor(record)
                    if !navPath.isEmpty { navPath.removeLast() }
                },
                onCreatedTimer: { record in
                    upsertTimer(record)
                    if !navPath.isEmpty { navPath.removeLast() }
                },
                onCreatedWorkflow: { record in
                    upsertWorkflow(record)
                    if !navPath.isEmpty { navPath.removeLast() }
                },
                onCreatedSchedule: {
                    store.reloadHostDetail(activeHostId)
                    if !navPath.isEmpty { navPath.removeLast() }
                }
            )
        }
    }

    // MARK: - Scoped Data Loading & Mutations

    private func loadAutomations(hostId: String, showSpinnerIfEmpty: Bool) async {
        guard !hostId.isEmpty else {
            goals = []
            monitors = []
            timers = []
            workflows = []
            isInitialLoading = false
            return
        }
        loadNonce &+= 1
        let nonce = loadNonce
        if showSpinnerIfEmpty && goals.isEmpty && monitors.isEmpty && timers.isEmpty && workflows.isEmpty {
            isInitialLoading = true
        }
        loadError = nil

        // Refresh host detail in parallel so recurring schedules stay up to date
        store.reloadHostDetail(hostId)

        async let goalsOutcome = store.runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.listGoalRuns(hostId: hid, agentId: nil)
        }
        async let monitorsOutcome = store.runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.listMonitorWatches(hostId: hid, agentId: nil)
        }
        async let timersOutcome = store.runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.listConditionalTimers(hostId: hid, agentId: nil, includeResolved: true)
        }
        async let workflowsOutcome = store.runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.listWorkflowRuns(hostId: hid, includeCompleted: true)
        }

        let (gOut, mOut, tOut, wOut) = await (goalsOutcome, monitorsOutcome, timersOutcome, workflowsOutcome)
        guard !Task.isCancelled, loadNonce == nonce, activeHostId == hostId else { return }
        isInitialLoading = false

        var firstError: String? = nil
        var succeededCount = 0
        var sawStale = false

        let fetchedGoals: [FfiGoalRunRecord]
        switch gOut {
        case .success(let items):
            fetchedGoals = items
            succeededCount += 1
        case .failure(let msg):
            fetchedGoals = []
            if firstError == nil { firstError = msg }
        case .stale:
            fetchedGoals = []
            sawStale = true
        }

        let fetchedMonitors: [FfiMonitorWatchRecord]
        switch mOut {
        case .success(let items):
            fetchedMonitors = items
            succeededCount += 1
        case .failure(let msg):
            fetchedMonitors = []
            if firstError == nil { firstError = msg }
        case .stale:
            fetchedMonitors = []
            sawStale = true
        }

        let fetchedTimers: [FfiConditionalTimerRecord]
        switch tOut {
        case .success(let items):
            fetchedTimers = items
            succeededCount += 1
        case .failure(let msg):
            fetchedTimers = []
            if firstError == nil { firstError = msg }
        case .stale:
            fetchedTimers = []
            sawStale = true
        }

        let fetchedWorkflows: [FfiWorkflowRunRecord]
        switch wOut {
        case .success(let items):
            fetchedWorkflows = items
            succeededCount += 1
        case .failure(let msg):
            fetchedWorkflows = []
            if firstError == nil { firstError = msg }
        case .stale:
            fetchedWorkflows = []
            sawStale = true
        }

        if sawStale && succeededCount == 0 && firstError == nil {
            return
        }
        if succeededCount == 0, let err = firstError {
            goals = []
            monitors = []
            timers = []
            workflows = []
            loadError = err
        } else {
            goals = fetchedGoals
            monitors = fetchedMonitors
            timers = fetchedTimers
            workflows = fetchedWorkflows
            loadError = firstError
            if hostId == store.selectedHostId {
                store.goalRuns = fetchedGoals
                store.monitorWatches = fetchedMonitors
                store.conditionalTimers = fetchedTimers
                store.workflowRuns = fetchedWorkflows
            }
        }
    }

    private func toggleSchedule(_ sched: FfiScheduleSpec, active: Bool) {
        let hid = activeHostId
        guard !hid.isEmpty else { return }
        let scheduleId = sched.scheduleId
        toggleTasks[scheduleId]?.cancel()
        pendingScheduleToggles[scheduleId] = active
        OrbitHaptics.trigger(.selection)
        toggleTasks[scheduleId] = Task {
            let outcome = await store.runScopedCoreRpc(hostId: hid) { core, resolvedHid in
                if active {
                    core.resumeSchedule(hostId: resolvedHid, scheduleId: scheduleId)
                } else {
                    core.pauseSchedule(hostId: resolvedHid, scheduleId: scheduleId)
                }
            }
            guard !Task.isCancelled, activeHostId == hid else { return }
            toggleTasks.removeValue(forKey: scheduleId)
            switch outcome {
            case .success:
                store.reloadHostDetail(hid)
                store.showToast(
                    active
                        ? OrbitL10n.fmt("Resumed %@", sched.name)
                        : OrbitL10n.fmt("Paused %@", sched.name)
                )
            case .stale:
                pendingScheduleToggles.removeValue(forKey: scheduleId)
            case .failure(let msg):
                pendingScheduleToggles.removeValue(forKey: scheduleId)
                store.showToast(msg)
            }
        }
    }

    private func upsertGoal(_ record: FfiGoalRunRecord) {
        if let idx = goals.firstIndex(where: { $0.goalId == record.goalId }) {
            goals[idx] = record
        } else {
            goals.insert(record, at: 0)
        }
        if activeHostId == store.selectedHostId {
            store.goalRuns = goals
        }
    }

    private func upsertMonitor(_ record: FfiMonitorWatchRecord) {
        if let idx = monitors.firstIndex(where: { $0.monitorId == record.monitorId }) {
            monitors[idx] = record
        } else {
            monitors.insert(record, at: 0)
        }
        if activeHostId == store.selectedHostId {
            store.monitorWatches = monitors
        }
    }

    private func upsertTimer(_ record: FfiConditionalTimerRecord) {
        if let idx = timers.firstIndex(where: { $0.timerId == record.timerId }) {
            timers[idx] = record
        } else {
            timers.insert(record, at: 0)
        }
        if activeHostId == store.selectedHostId {
            store.conditionalTimers = timers
        }
    }

    private func upsertWorkflow(_ record: FfiWorkflowRunRecord) {
        if let idx = workflows.firstIndex(where: { $0.runId == record.runId }) {
            workflows[idx] = record
        } else {
            workflows.insert(record, at: 0)
        }
        if activeHostId == store.selectedHostId {
            store.workflowRuns = workflows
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
