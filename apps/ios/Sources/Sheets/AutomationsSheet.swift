import SwiftUI

// MARK: - Standalone Full-Screen Minimalist Grouped-Inset Automations (H-48, H-49, H-50)

struct AutomationsSheet: View {
    @ObservedObject var store: OrbitIosStore

    @Environment(\.dismiss) var dismiss
    @Environment(\.orbitPalette) var palette
    @Environment(\.accessibilityReduceMotion) var reduceMotion

    @State var navPath: [OrbitAutomationRoute] = []
    @State var activeFilter: OrbitAutomationFilter = .all
    @State var overrideHostId: String? = nil

    // Host-scoped automation lists (strict host isolation; never bleed across hosts)
    @State var goals: [FfiGoalRunRecord] = []
    @State var monitors: [FfiMonitorWatchRecord] = []
    @State var timers: [FfiConditionalTimerRecord] = []
    @State var workflows: [FfiWorkflowRunRecord] = []
    @State var pendingScheduleToggles: [String: Bool] = [:]

    @State var isInitialLoading = false
    @State var loadError: String? = nil
    @State var loadNonce: UInt64 = 0
    @State var historyExpanded = false
    @State var historyVisibleLimit = 20
    @State var toggleTasks: [String: Task<Void, Never>] = [:]
    @State var cachedSnapshot: AutomationsViewSnapshot = .empty

    struct AutomationsViewSnapshot {
        let visibleSchedules: [FfiScheduleSpec]
        let activeRuntimeItems: [OrbitAutomationActiveItem]
        let historyItems: [OrbitAutomationActiveItem]
        let activeScheduleCount: Int
        let activeGoalCount: Int
        let activeMonitorCount: Int
        let activeWorkflowCount: Int
        let armedTimerCount: Int

        static let empty = AutomationsViewSnapshot(
            visibleSchedules: [],
            activeRuntimeItems: [],
            historyItems: [],
            activeScheduleCount: 0,
            activeGoalCount: 0,
            activeMonitorCount: 0,
            activeWorkflowCount: 0,
            armedTimerCount: 0
        )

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

    var activeHostId: String {
        if let overrideHostId, store.hosts.contains(where: { $0.hostId == overrideHostId }) {
            return overrideHostId
        }
        return store.selectedHostId ?? store.hosts.first?.hostId ?? ""
    }

    private var schedulesFingerprint: Int {
        let rawSchedules = store.detail(forHostId: activeHostId)?.schedules ?? []
        var hasher = Hasher()
        hasher.combine(activeHostId)
        hasher.combine(rawSchedules.count)
        for sched in rawSchedules {
            hasher.combine(sched.scheduleId)
            hasher.combine(sched.name)
            hasher.combine(sched.status)
            hasher.combine(sched.cronExpr)
            hasher.combine(sched.runCount)
        }
        return hasher.finalize()
    }

    func rebuildSnapshot() {
        cachedSnapshot = makeSnapshot(hostId: activeHostId, filter: activeFilter)
    }

    func makeSnapshot(hostId: String, filter: OrbitAutomationFilter) -> AutomationsViewSnapshot {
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
            rebuildSnapshot()
            await loadAutomations(hostId: activeHostId, showSpinnerIfEmpty: true)
        }
        .onChange(of: activeFilter) {
            historyExpanded = false
            historyVisibleLimit = 20
            rebuildSnapshot()
        }
        .onChange(of: schedulesFingerprint) {
            rebuildSnapshot()
        }
        .onDisappear {
            loadNonce &+= 1
            cancelAllToggleTasks()
        }
    }

    func cancelAllToggleTasks() {
        for task in toggleTasks.values {
            task.cancel()
        }
        toggleTasks.removeAll()
    }

    // MARK: - Navigation Destination Router (Single NavigationStack, Zero Nested Sheets)

    @ViewBuilder
    private func destinationView(for route: OrbitAutomationRoute) -> some View {
        let routeHostId = activeHostId
        switch route {
        case .scheduleDetail(let scheduleId):
            OrbitScheduleDetailPage(
                store: store,
                hostId: routeHostId,
                scheduleId: scheduleId,
                onEdit: {
                    guard activeHostId == routeHostId else { return }
                    navPath.append(.editSchedule(scheduleId))
                },
                onDeleted: {
                    guard activeHostId == routeHostId else { return }
                    if !navPath.isEmpty { navPath.removeLast() }
                }
            )

        case .editSchedule(let scheduleId):
            OrbitEditSchedulePage(
                store: store,
                hostId: routeHostId,
                scheduleId: scheduleId,
                onSaved: {
                    guard activeHostId == routeHostId else { return }
                    if !navPath.isEmpty { navPath.removeLast() }
                }
            )

        case .goalDetail(let goalId):
            OrbitGoalDetailPage(
                store: store,
                hostId: routeHostId,
                goalId: goalId,
                goal: goals.first(where: { $0.goalId == goalId }),
                onUpdated: { updated in
                    guard activeHostId == routeHostId else { return }
                    upsertGoal(updated)
                }
            )

        case .timerDetail(let timerId):
            OrbitTimerDetailPage(
                store: store,
                hostId: routeHostId,
                timerId: timerId,
                timer: timers.first(where: { $0.timerId == timerId }),
                onUpdated: { updated in
                    guard activeHostId == routeHostId else { return }
                    upsertTimer(updated)
                }
            )

        case .monitorDetail(let monitorId):
            OrbitMonitorDetailPage(
                store: store,
                hostId: routeHostId,
                monitorId: monitorId,
                monitor: monitors.first(where: { $0.monitorId == monitorId }),
                onUpdated: { updated in
                    guard activeHostId == routeHostId else { return }
                    upsertMonitor(updated)
                }
            )

        case .workflowDetail(let runId):
            OrbitWorkflowDetailPage(
                store: store,
                hostId: routeHostId,
                runId: runId,
                workflow: workflows.first(where: { $0.runId == runId }),
                onUpdated: { updated in
                    guard activeHostId == routeHostId else { return }
                    upsertWorkflow(updated)
                }
            )

        case .create(let kind, let presetName, let presetCron, let presetPrompt):
            OrbitCreateAutomationPage(
                store: store,
                hostId: routeHostId,
                initialKind: kind,
                presetName: presetName,
                presetCron: presetCron,
                presetPrompt: presetPrompt,
                onCreatedGoal: { record in
                    guard activeHostId == routeHostId else { return }
                    upsertGoal(record)
                    if !navPath.isEmpty { navPath.removeLast() }
                },
                onCreatedMonitor: { record in
                    guard activeHostId == routeHostId else { return }
                    upsertMonitor(record)
                    if !navPath.isEmpty { navPath.removeLast() }
                },
                onCreatedTimer: { record in
                    guard activeHostId == routeHostId else { return }
                    upsertTimer(record)
                    if !navPath.isEmpty { navPath.removeLast() }
                },
                onCreatedWorkflow: { record in
                    guard activeHostId == routeHostId else { return }
                    upsertWorkflow(record)
                    if !navPath.isEmpty { navPath.removeLast() }
                },
                onCreatedSchedule: {
                    guard activeHostId == routeHostId else { return }
                    store.reloadHostDetail(routeHostId)
                    rebuildSnapshot()
                    if !navPath.isEmpty { navPath.removeLast() }
                }
            )
        }
    }

    // MARK: - Scoped Data Loading & Mutations

    func loadAutomations(hostId: String, showSpinnerIfEmpty: Bool) async {
        guard !hostId.isEmpty else {
            goals = []
            monitors = []
            timers = []
            workflows = []
            isInitialLoading = false
            rebuildSnapshot()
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
        rebuildSnapshot()
    }

    func toggleSchedule(_ sched: FfiScheduleSpec, active: Bool) {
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
                rebuildSnapshot()
                store.showToast(
                    active
                        ? OrbitL10n.fmt("Resumed %@", sched.name)
                        : OrbitL10n.fmt("Paused %@", sched.name)
                )
            case .stale:
                pendingScheduleToggles.removeValue(forKey: scheduleId)
            case .failure(let msg):
                pendingScheduleToggles.removeValue(forKey: scheduleId)
                OrbitHaptics.trigger(.warning)
                store.showToast(msg, isWarning: true)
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
        rebuildSnapshot()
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
        rebuildSnapshot()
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
        rebuildSnapshot()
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
        rebuildSnapshot()
    }
}
