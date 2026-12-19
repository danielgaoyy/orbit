import AppKit
import OrbitAppleDesign
import SwiftUI

// MARK: - Public 4-Tab Automations Workbench (`OrbitMacAutomationsView`)

public struct OrbitMacAutomationsView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    public let onOpenSettings: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var activeTab: OrbitAutomationsTab = .schedules
    @State private var selectedHostFilterId: String? = nil

    // Tab 1: Schedules state
    @State private var scheduleStatusFilter: OrbitScheduleFilter = .all
    @State private var showTemplates: Bool = false
    @State private var scheduleSheetContext: ScheduleSheetContext? = nil
    @State private var scheduleRunsByKey: [String: [FfiScheduleRunRecord]] = [:]
    @State private var scheduleRunsLoadingKeys: Set<String> = []
    @State private var scheduleRunsErrorByKey: [String: String] = [:]
    @State private var expandedScheduleHistoryKeys: Set<String> = []
    @State private var pendingDeleteSchedule: (hostId: String, schedule: FfiScheduleSpec)? = nil

    // Tab 2: Event Triggers state
    @State private var triggerSnapshotsByHost: [String: OrbitEventTriggersSnapshot] = [:]
    @State private var triggerLoadingHosts: Set<String> = []
    @State private var triggerErrorByHost: [String: String] = [:]
    @State private var triggerSheetContext: TriggerSheetContext? = nil
    @State private var testingTriggerKeys: Set<String> = []
    @State private var expandedTriggerDeliveryKeys: Set<String> = []
    @State private var showAllDeliveriesDisclosure: Bool = false
    @State private var copiedWebhookKey: String? = nil
    @State private var pendingDeleteTrigger: (hostId: String, trigger: OrbitEventTriggerRecord)? = nil

    // Tab 3: Live Runs state
    @State private var isCreateTimerPresented: Bool = false
    @State private var pendingCancelGoal: (hostId: String, goal: FfiGoalRunRecord)? = nil
    @State private var stoppingMonitorKeys: Set<String> = []

    // Tab 4: Workflows state
    @State private var isWorkflowLauncherPresented: Bool = false
    @State private var collapsedWorkflowKeys: Set<String> = []
    @State private var expandedAllStepsWorkflowKeys: Set<String> = []
    @State private var applyingWinnerKeys: Set<String> = []
    @State private var pendingCancelWorkflow: (hostId: String, workflow: FfiWorkflowRunRecord)? = nil

    public init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        onOpenSettings: @escaping () -> Void = {}
    ) {
        self.store = store
        self.preferences = preferences
        self.onOpenSettings = onOpenSettings
    }

    private struct ScheduleSheetContext: Identifiable {
        let id = UUID()
        let hostId: String
        let editingSchedule: FfiScheduleSpec?
        let prefillTemplate: OrbitScheduleTemplate?
    }

    private struct TriggerSheetContext: Identifiable {
        let id = UUID()
        let hostId: String
        let editingTrigger: OrbitEventTriggerRecord?
    }

    private struct ScopedHostAutomations: Identifiable {
        let id: String
        let hostName: String
        let isOnline: Bool
        let isLocal: Bool
        let detail: FfiHostDetail
    }

    private var allHostEntries: [ScopedHostAutomations] {
        var result: [ScopedHostAutomations] = []
        var seen: Set<String> = []
        for host in store.fleet.hosts {
            let online = host.connectionState == .onlineDirect || host.connectionState == .onlineRelay
            if let detail = store.fleet.detail(forHostId: host.hostId) {
                seen.insert(host.hostId)
                result.append(
                    ScopedHostAutomations(
                        id: host.hostId,
                        hostName: host.displayName,
                        isOnline: online,
                        isLocal: host.isLocal,
                        detail: detail
                    )
                )
            }
        }
        for (hostId, detail) in store.fleet.hostDetailsById where !seen.contains(hostId) {
            let online = detail.host.connectionState == .onlineDirect || detail.host.connectionState == .onlineRelay
            result.append(
                ScopedHostAutomations(
                    id: hostId,
                    hostName: detail.host.displayName,
                    isOnline: online,
                    isLocal: detail.host.isLocal,
                    detail: detail
                )
            )
        }
        return result
    }

    private var filteredHostEntries: [ScopedHostAutomations] {
        guard let filterId = selectedHostFilterId else { return allHostEntries }
        return allHostEntries.filter { $0.id == filterId }
    }

    private var defaultCreationHostId: String {
        if let filterId = selectedHostFilterId,
           allHostEntries.contains(where: { $0.id == filterId })
        {
            return filterId
        }
        if let selected = store.fleet.selectedHostId,
           allHostEntries.contains(where: { $0.id == selected && $0.isOnline })
        {
            return selected
        }
        return allHostEntries.first(where: \.isOnline)?.id
            ?? store.fleet.hosts.first?.hostId
            ?? ""
    }

    private var allSchedules: [(hostId: String, hostName: String, schedule: FfiScheduleSpec)] {
        filteredHostEntries.flatMap { entry in
            entry.detail.schedules
                .filter { $0.kind == .schedule }
                .map { (entry.id, entry.hostName, $0) }
        }
    }

    private var allHeartbeats: [(hostId: String, hostName: String, schedule: FfiScheduleSpec)] {
        filteredHostEntries.flatMap { entry in
            entry.detail.schedules
                .filter { $0.kind == .heartbeat }
                .map { (entry.id, entry.hostName, $0) }
        }
    }

    private var allTriggers: [(hostId: String, hostName: String, baseUrl: String, trigger: OrbitEventTriggerRecord)] {
        filteredHostEntries.flatMap { entry in
            let snap = triggerSnapshotsByHost[entry.id]
            return (snap?.triggers ?? []).map { (entry.id, entry.hostName, snap?.baseWebhookUrl ?? "", $0) }
        }
    }

    private var allTriggerDeliveries: [(hostId: String, hostName: String, delivery: OrbitEventTriggerDelivery)] {
        filteredHostEntries.flatMap { entry in
            (triggerSnapshotsByHost[entry.id]?.recentDeliveries ?? []).map { (entry.id, entry.hostName, $0) }
        }
        .sorted { $0.delivery.receivedAtMs > $1.delivery.receivedAtMs }
    }

    private var allGoals: [(hostId: String, hostName: String, goal: FfiGoalRunRecord)] {
        filteredHostEntries.flatMap { entry in
            entry.detail.goalRuns.map { (entry.id, entry.hostName, $0) }
        }
    }

    private var allTimers: [(hostId: String, hostName: String, timer: FfiConditionalTimerRecord)] {
        filteredHostEntries.flatMap { entry in
            entry.detail.conditionalTimers.map { (entry.id, entry.hostName, $0) }
        }
    }

    private var allMonitors: [(hostId: String, hostName: String, monitor: FfiMonitorWatchRecord)] {
        filteredHostEntries.flatMap { entry in
            entry.detail.monitorWatches.map { (entry.id, entry.hostName, $0) }
        }
    }

    private var allWorkflows: [(hostId: String, hostName: String, workflow: FfiWorkflowRunRecord)] {
        filteredHostEntries.flatMap { entry in
            entry.detail.workflowRuns.map { (entry.id, entry.hostName, $0) }
        }
        .sorted { $0.workflow.updatedAtMs > $1.workflow.updatedAtMs }
    }

    private var liveRunsBadgeCount: Int {
        let activeGoals = allGoals.filter { $0.goal.status == .running || $0.goal.status == .verifying || $0.goal.status == .paused }.count
        let armedTimers = allTimers.filter { $0.timer.state == .armed }.count
        let activeMonitors = allMonitors.filter { $0.monitor.status == .active || $0.monitor.status == .paused }.count
        return activeGoals + armedTimers + activeMonitors
    }

    public var body: some View {
        let _ = OrbitLocalizationState.shared.revision
        let palette = preferences.resolvedPalette(for: colorScheme)
        let multiHost = allHostEntries.count > 1

        VStack(spacing: 0) {
            // Sticky Workbench Header + 4-Tab Segmented Bar + Host Filter Strip
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: OrbitMacSidebarNavIcon.automations)
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                    Text(OrbitL10n.tr("Automations"))
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)

                    Spacer(minLength: 10)

                    primaryActionButton(palette: palette)

                    OrbitMacPillButton(
                        title: OrbitL10n.tr("Settings"),
                        systemImage: "gearshape",
                        action: onOpenSettings
                    )
                }

                // 4-Tab Bar with Live Count Badges
                HStack(spacing: 8) {
                    OrbitLiquidGlassGroup(spacing: 4) {
                        HStack(spacing: 4) {
                            ForEach(OrbitAutomationsTab.allCases) { tab in
                                tabButton(tab, count: countForTab(tab), palette: palette)
                            }
                        }
                        .padding(3)
                        .background(palette.recessed, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(palette.hairline, lineWidth: 0.5)
                        )
                    }

                    Spacer(minLength: 8)

                    if activeTab == .triggers {
                        OrbitMacPillButton(
                            title: OrbitL10n.tr("Refresh"),
                            systemImage: "arrow.clockwise"
                        ) {
                            Task { @MainActor in
                                await loadTriggersForVisibleHosts()
                            }
                        }
                    }
                }

                // Multi-Host Filter Strip
                if multiHost {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            hostFilterPill(
                                label: OrbitL10n.tr("All Hosts"),
                                isSelected: selectedHostFilterId == nil,
                                isOnline: nil,
                                palette: palette
                            ) {
                                selectedHostFilterId = nil
                            }

                            ForEach(allHostEntries) { entry in
                                hostFilterPill(
                                    label: entry.hostName,
                                    isSelected: selectedHostFilterId == entry.id,
                                    isOnline: entry.isOnline,
                                    palette: palette
                                ) {
                                    selectedHostFilterId = entry.id
                                }
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: 920, alignment: .leading)
            .padding(.horizontal, 28)
            .padding(.top, 20)
            .padding(.bottom, 14)
            .frame(maxWidth: .infinity)

            OrbitMacHairline()

            // Active Tab Scroll Canvas
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 18) {
                    switch activeTab {
                    case .schedules:
                        schedulesTabContent(palette: palette, multiHost: multiHost)
                    case .triggers:
                        triggersTabContent(palette: palette, multiHost: multiHost)
                    case .liveRuns:
                        liveRunsTabContent(palette: palette, multiHost: multiHost)
                    case .workflows:
                        workflowsTabContent(palette: palette, multiHost: multiHost)
                    }
                }
                .frame(maxWidth: 920, alignment: .leading)
                .padding(.horizontal, 28)
                .padding(.top, 20)
                .padding(.bottom, 36)
                .frame(maxWidth: .infinity)
            }
        }
        .background(palette.canvas)
        .environment(\.orbitPalette, palette)
        .task(id: "\(activeTab.rawValue)|\(selectedHostFilterId ?? "all")|\(allHostEntries.count)") {
            if activeTab == .triggers {
                await loadTriggersForVisibleHosts()
            }
        }
        // Sheets
        .sheet(item: $scheduleSheetContext) { ctx in
            OrbitMacScheduleEditorSheet(
                store: store,
                preferences: preferences,
                defaultHostId: ctx.hostId,
                editingSchedule: ctx.editingSchedule,
                prefillTemplate: ctx.prefillTemplate,
                onDismiss: { scheduleSheetContext = nil }
            )
        }
        .sheet(item: $triggerSheetContext) { ctx in
            OrbitMacEventTriggerEditorSheet(
                store: store,
                preferences: preferences,
                defaultHostId: ctx.hostId,
                editingTrigger: ctx.editingTrigger,
                onSaved: { hostId, snapshot in
                    triggerSnapshotsByHost[hostId] = snapshot
                },
                onDismiss: { triggerSheetContext = nil }
            )
        }
        .sheet(isPresented: $isCreateTimerPresented) {
            OrbitMacCreateTimerSheet(
                store: store,
                preferences: preferences,
                defaultHostId: defaultCreationHostId,
                onDismiss: { isCreateTimerPresented = false }
            )
        }
        .sheet(isPresented: $isWorkflowLauncherPresented) {
            OrbitMacWorkflowLauncherSheet(
                store: store,
                preferences: preferences,
                defaultHostId: defaultCreationHostId,
                onDismiss: { isWorkflowLauncherPresented = false }
            )
        }
        // Native Deletion / Cancellation Confirmations
        .confirmationDialog(
            OrbitL10n.tr("Delete Schedule?"),
            isPresented: Binding(
                get: { pendingDeleteSchedule != nil },
                set: { if !$0 { pendingDeleteSchedule = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(OrbitL10n.tr("Delete Schedule"), role: .destructive) {
                if let target = pendingDeleteSchedule {
                    pendingDeleteSchedule = nil
                    Task { @MainActor in
                        await deleteSchedule(hostId: target.hostId, schedule: target.schedule)
                    }
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {
                pendingDeleteSchedule = nil
            }
        } message: {
            if let target = pendingDeleteSchedule {
                Text(OrbitL10n.fmt("Permanently remove \"%@\" (%@).", target.schedule.name, target.schedule.cronExpr))
            }
        }
        .confirmationDialog(
            OrbitL10n.tr("Delete Event Trigger?"),
            isPresented: Binding(
                get: { pendingDeleteTrigger != nil },
                set: { if !$0 { pendingDeleteTrigger = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(OrbitL10n.tr("Delete Trigger"), role: .destructive) {
                if let target = pendingDeleteTrigger {
                    pendingDeleteTrigger = nil
                    Task { @MainActor in
                        await deleteEventTrigger(hostId: target.hostId, trigger: target.trigger)
                    }
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {
                pendingDeleteTrigger = nil
            }
        } message: {
            if let target = pendingDeleteTrigger {
                Text(OrbitL10n.fmt("Webhook deliveries for \"%@\" will stop immediately.", target.trigger.name))
            }
        }
        .confirmationDialog(
            OrbitL10n.tr("Cancel Autonomous Goal?"),
            isPresented: Binding(
                get: { pendingCancelGoal != nil },
                set: { if !$0 { pendingCancelGoal = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(OrbitL10n.tr("Cancel Goal"), role: .destructive) {
                if let target = pendingCancelGoal {
                    pendingCancelGoal = nil
                    Task { @MainActor in
                        await store.controlGoalRun(
                            hostId: target.hostId,
                            goalId: target.goal.goalId,
                            action: .cancel
                        )
                    }
                }
            }
            Button(OrbitL10n.tr("Keep Running"), role: .cancel) {
                pendingCancelGoal = nil
            }
        } message: {
            if let target = pendingCancelGoal {
                Text(target.goal.objective)
            }
        }
        .confirmationDialog(
            OrbitL10n.tr("Cancel Workflow Run?"),
            isPresented: Binding(
                get: { pendingCancelWorkflow != nil },
                set: { if !$0 { pendingCancelWorkflow = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(OrbitL10n.tr("Cancel Workflow"), role: .destructive) {
                if let target = pendingCancelWorkflow {
                    pendingCancelWorkflow = nil
                    Task { @MainActor in
                        await cancelWorkflowRun(hostId: target.hostId, runId: target.workflow.runId)
                    }
                }
            }
            Button(OrbitL10n.tr("Keep Running"), role: .cancel) {
                pendingCancelWorkflow = nil
            }
        } message: {
            if let target = pendingCancelWorkflow {
                Text(target.workflow.name)
            }
        }
    }

    // MARK: - Header Controls

    private func countForTab(_ tab: OrbitAutomationsTab) -> Int {
        switch tab {
        case .schedules: return allSchedules.count + allHeartbeats.count
        case .triggers: return allTriggers.count
        case .liveRuns: return liveRunsBadgeCount
        case .workflows: return allWorkflows.count
        }
    }

    @ViewBuilder
    private func primaryActionButton(palette: OrbitPalette) -> some View {
        switch activeTab {
        case .schedules:
            OrbitMacPillButton(
                title: OrbitL10n.tr("New Schedule"),
                systemImage: "plus",
                isProminent: true
            ) {
                scheduleSheetContext = ScheduleSheetContext(
                    hostId: defaultCreationHostId,
                    editingSchedule: nil,
                    prefillTemplate: nil
                )
            }
        case .triggers:
            OrbitMacPillButton(
                title: OrbitL10n.tr("New Trigger"),
                systemImage: "plus",
                isProminent: true
            ) {
                triggerSheetContext = TriggerSheetContext(
                    hostId: defaultCreationHostId,
                    editingTrigger: nil
                )
            }
        case .liveRuns:
            OrbitMacPillButton(
                title: OrbitL10n.tr("New Timer"),
                systemImage: "alarm.waves.left.and.right",
                isProminent: true
            ) {
                isCreateTimerPresented = true
            }
        case .workflows:
            OrbitMacPillButton(
                title: OrbitL10n.tr("Launch Workflow"),
                systemImage: "play.fill",
                isProminent: true
            ) {
                isWorkflowLauncherPresented = true
            }
        }
    }

    @ViewBuilder
    private func tabButton(_ tab: OrbitAutomationsTab, count: Int, palette: OrbitPalette) -> some View {
        let selected = activeTab == tab
        Button {
            OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                activeTab = tab
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: tab.systemImage)
                    .font(.system(size: 11, weight: .medium))
                Text(tab.title)
                    .font(.system(size: 12, weight: selected ? .semibold : .medium))
                if count > 0 {
                    Text("\(count)")
                        .font(.system(size: 10.5, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(selected ? palette.fgPrimary : palette.fgMuted)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(
                            (selected ? palette.subtleFill : palette.hairline),
                            in: Capsule()
                        )
                }
            }
            .foregroundStyle(selected ? palette.fgPrimary : palette.fgSecondary)
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(
                selected ? palette.elevated : Color.clear,
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(selected ? palette.borderDefault : Color.clear, lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func hostFilterPill(
        label: String,
        isSelected: Bool,
        isOnline: Bool?,
        palette: OrbitPalette,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let isOnline {
                    Circle()
                        .fill(isOnline ? palette.direct : palette.fgMuted)
                        .frame(width: 6, height: 6)
                }
                Text(label)
                    .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgSecondary)
            .padding(.horizontal, 10)
            .frame(height: 25)
            .background(
                isSelected ? palette.elevated : palette.subtleFill,
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(isSelected ? palette.borderStrong : palette.hairline, lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Tab 1: Schedules & Heartbeats

    @ViewBuilder
    private func schedulesTabContent(palette: OrbitPalette, multiHost: Bool) -> some View {
        let filteredSchedules = allSchedules.filter { entry in
            switch scheduleStatusFilter {
            case .all: return true
            case .active: return entry.schedule.status == .active
            case .paused: return entry.schedule.status == .paused
            }
        }

        // Filter bar + Starter Templates disclosure toggle
        HStack(spacing: 8) {
            ForEach(OrbitScheduleFilter.allCases) { filter in
                let selected = scheduleStatusFilter == filter
                let count: Int = {
                    switch filter {
                    case .all: return allSchedules.count
                    case .active: return allSchedules.filter { $0.schedule.status == .active }.count
                    case .paused: return allSchedules.filter { $0.schedule.status == .paused }.count
                    }
                }()
                Button {
                    scheduleStatusFilter = filter
                } label: {
                    HStack(spacing: 4) {
                        Text(filter.title)
                        Text("\(count)")
                            .font(.system(size: 10.5, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(palette.fgMuted)
                    }
                    .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? palette.fgPrimary : palette.fgSecondary)
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(selected ? palette.elevated : palette.subtleFill, in: Capsule())
                    .overlay(
                        Capsule().strokeBorder(selected ? palette.borderDefault : palette.hairline, lineWidth: 0.5)
                    )
                }
                .buttonStyle(.plain)
            }

            Spacer()

            OrbitMacPillButton(
                title: showTemplates ? OrbitL10n.tr("Hide Templates") : OrbitL10n.tr("Templates"),
                systemImage: "sparkles"
            ) {
                OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                    showTemplates.toggle()
                }
            }
        }

        // Starter Templates Gallery (auto-shown when empty or toggled open)
        let templates = OrbitAutomationsProviderCatalog.scheduleTemplates
        if showTemplates || allSchedules.isEmpty {
            sectionBlock(title: OrbitL10n.tr("Starter Templates"), count: templates.count, palette: palette) {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 260), spacing: 10)],
                    spacing: 10
                ) {
                    ForEach(templates) { template in
                        OrbitMacSurfaceCard(cornerRadius: 11) {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 8) {
                                    Image(systemName: template.icon)
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundStyle(palette.fgPrimary)
                                        .frame(width: 24, height: 24)
                                        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(template.name)
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundStyle(palette.fgPrimary)
                                        Text(template.subtitle)
                                            .font(.system(size: 11))
                                            .foregroundStyle(palette.fgMuted)
                                            .lineLimit(1)
                                    }
                                }

                                Text(template.prompt)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(palette.fgSecondary)
                                    .lineLimit(2)

                                HStack {
                                    Text(template.cronExpr)
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(palette.fgMuted)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(palette.recessed, in: Capsule())
                                    Spacer()
                                    OrbitMacPillButton(title: OrbitL10n.tr("Use Template"), systemImage: "plus") {
                                        scheduleSheetContext = ScheduleSheetContext(
                                            hostId: defaultCreationHostId,
                                            editingSchedule: nil,
                                            prefillTemplate: template
                                        )
                                    }
                                }
                            }
                            .padding(13)
                        }
                    }
                }
            }
        }

        // Configured Schedules
        sectionBlock(title: OrbitL10n.tr("Cron Schedules"), count: filteredSchedules.count, palette: palette) {
            if filteredSchedules.isEmpty {
                emptyCard(
                    allSchedules.isEmpty
                        ? OrbitL10n.tr("No schedules configured yet. Pick a template above or click New Schedule.")
                        : OrbitL10n.tr("No schedules match the selected filter."),
                    palette: palette
                )
            } else {
                VStack(spacing: 10) {
                    ForEach(filteredSchedules, id: \.schedule.scheduleId) { entry in
                        scheduleCard(entry: entry, multiHost: multiHost, palette: palette)
                    }
                }
            }
        }

        // Heartbeats Indicator Section
        if !allHeartbeats.isEmpty {
            sectionBlock(title: OrbitL10n.tr("Agent Heartbeats"), count: allHeartbeats.count, palette: palette) {
                VStack(spacing: 8) {
                    ForEach(allHeartbeats, id: \.schedule.scheduleId) { entry in
                        OrbitMacSurfaceCard(cornerRadius: 10) {
                            HStack(spacing: 12) {
                                Image(systemName: "heart.text.square")
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(entry.schedule.status == .active ? palette.direct : palette.fgMuted)

                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(entry.schedule.name)
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundStyle(palette.fgPrimary)
                                        statusPill(
                                            scheduleStatusLabel(entry.schedule.status),
                                            color: scheduleStatusColor(entry.schedule.status, palette: palette)
                                        )
                                    }
                                    HStack(spacing: 6) {
                                        Text(entry.schedule.cronExpr)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(palette.fgMuted)
                                        if let lastRun = entry.schedule.lastRunAtRfc3339,
                                           !OrbitAutomationsTimeHelpers.formatShortTimestamp(lastRun).isEmpty
                                        {
                                            Text("· \(OrbitL10n.tr("Last beat")): \(OrbitAutomationsTimeHelpers.formatShortTimestamp(lastRun))")
                                                .font(.system(size: 11))
                                                .foregroundStyle(palette.fgMuted)
                                        }
                                        if multiHost {
                                            Text("· \(entry.hostName)")
                                                .font(.system(size: 11))
                                                .foregroundStyle(palette.fgFaint)
                                        }
                                    }
                                }

                                Spacer(minLength: 8)

                                OrbitMacPillButton(
                                    title: entry.schedule.status == .active ? OrbitL10n.tr("Pause") : OrbitL10n.tr("Resume")
                                ) {
                                    Task { @MainActor in
                                        await store.toggleSchedulePaused(entry.schedule, hostId: entry.hostId)
                                    }
                                }

                                if let targetAgentId = entry.schedule.targetAgentId, !targetAgentId.isEmpty {
                                    OrbitMacPillButton(title: OrbitL10n.tr("Open")) {
                                        store.selectSession(hostId: entry.hostId, agentId: targetAgentId)
                                    }
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 11)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func scheduleCard(
        entry: (hostId: String, hostName: String, schedule: FfiScheduleSpec),
        multiHost: Bool,
        palette: OrbitPalette
    ) -> some View {
        let key = "\(entry.hostId)::\(entry.schedule.scheduleId)"
        let isExpanded = expandedScheduleHistoryKeys.contains(key)
        let runs = scheduleRunsByKey[key] ?? []
        let isLoadingRuns = scheduleRunsLoadingKeys.contains(key)
        let runsError = scheduleRunsErrorByKey[key]

        OrbitMacSurfaceCard(cornerRadius: 11) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 7) {
                            if let provider = entry.schedule.provider {
                                OrbitProviderIcon(provider: provider, size: 14)
                            }
                            Text(entry.schedule.name)
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)
                            statusPill(
                                scheduleStatusLabel(entry.schedule.status),
                                color: scheduleStatusColor(entry.schedule.status, palette: palette)
                            )
                            if multiHost {
                                metaChip(entry.hostName, palette: palette)
                            }
                        }

                        HStack(spacing: 6) {
                            Text(entry.schedule.cronExpr)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(palette.fgPrimary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                            Text(OrbitAutomationsProviderCatalog.describeCronExpression(entry.schedule.cronExpr))
                                .font(.system(size: 11.5))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                        }

                        if !entry.schedule.prompt.isEmpty {
                            Text(entry.schedule.prompt)
                                .font(.system(size: 12))
                                .foregroundStyle(palette.fgSecondary)
                                .lineLimit(2)
                        }

                        HStack(spacing: 8) {
                            if let cwd = entry.schedule.cwd, !cwd.isEmpty {
                                Label(OrbitPathLogic.basename(cwd), systemImage: "folder")
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.fgMuted)
                            }
                            if entry.schedule.worktree {
                                metaChip(OrbitL10n.tr("Worktree"), palette: palette)
                            }
                            if entry.schedule.archiveOnFinish {
                                metaChip(OrbitL10n.tr("Auto-Archive"), palette: palette)
                            }
                            if let maxRuns = entry.schedule.maxRuns {
                                Text("\(entry.schedule.runCount)/\(maxRuns) \(OrbitL10n.tr("runs"))")
                                    .font(.system(size: 11, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(palette.fgMuted)
                            } else if entry.schedule.runCount > 0 {
                                Text("\(entry.schedule.runCount) \(OrbitL10n.tr("runs"))")
                                    .font(.system(size: 11, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(palette.fgMuted)
                            }
                            if let nextRun = entry.schedule.nextRunAtRfc3339,
                               !OrbitAutomationsTimeHelpers.formatShortTimestamp(nextRun).isEmpty
                            {
                                Text("· \(OrbitL10n.tr("Next")): \(OrbitAutomationsTimeHelpers.formatShortTimestamp(nextRun))")
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.fgFaint)
                            }
                        }
                    }

                    Spacer(minLength: 8)

                    VStack(alignment: .trailing, spacing: 6) {
                        HStack(spacing: 6) {
                            Toggle(
                                "",
                                isOn: Binding(
                                    get: { entry.schedule.status == .active },
                                    set: { _ in
                                        Task { @MainActor in
                                            await store.toggleSchedulePaused(entry.schedule, hostId: entry.hostId)
                                        }
                                    }
                                )
                            )
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .disabled(entry.schedule.status == .completed)
                            .help(entry.schedule.status == .active ? OrbitL10n.tr("Disable Schedule") : OrbitL10n.tr("Enable Schedule"))

                            OrbitMacPillButton(title: OrbitL10n.tr("Run Now"), systemImage: "play.fill") {
                                Task { @MainActor in
                                    await store.runScheduleOnce(entry.schedule, hostId: entry.hostId)
                                }
                            }

                            OrbitMacPillButton(title: OrbitL10n.tr("Edit"), systemImage: "pencil") {
                                scheduleSheetContext = ScheduleSheetContext(
                                    hostId: entry.hostId,
                                    editingSchedule: entry.schedule,
                                    prefillTemplate: nil
                                )
                            }

                            Button {
                                pendingDeleteSchedule = (entry.hostId, entry.schedule)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(palette.danger)
                                    .frame(width: 26, height: 26)
                                    .background(palette.danger.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .help(OrbitL10n.tr("Delete Schedule"))
                        }
                    }
                }

                // Expandable Run History Disclosure
                OrbitMacHairline()

                Button {
                    let willExpand = !isExpanded
                    OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                        if willExpand {
                            expandedScheduleHistoryKeys.insert(key)
                        } else {
                            expandedScheduleHistoryKeys.remove(key)
                        }
                    }
                    if willExpand {
                        Task { @MainActor in
                            await loadScheduleRuns(hostId: entry.hostId, scheduleId: entry.schedule.scheduleId)
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(palette.fgFaint)
                        Text(OrbitL10n.tr("Run History"))
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(palette.fgSecondary)
                        if let lastRun = entry.schedule.lastRunAtRfc3339,
                           !OrbitAutomationsTimeHelpers.formatShortTimestamp(lastRun).isEmpty
                        {
                            Text("· \(OrbitL10n.tr("Last")): \(OrbitAutomationsTimeHelpers.formatShortTimestamp(lastRun))")
                                .font(.system(size: 11))
                                .foregroundStyle(palette.fgFaint)
                        }
                        Spacer()
                        if isLoadingRuns {
                            ProgressView().controlSize(.mini)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if isExpanded {
                    if let runsError, !runsError.isEmpty {
                        HStack(spacing: 8) {
                            Text(runsError)
                                .font(.system(size: 11.5))
                                .foregroundStyle(palette.danger)
                            Spacer()
                            OrbitMacPillButton(title: OrbitL10n.tr("Retry")) {
                                Task { @MainActor in
                                    await loadScheduleRuns(hostId: entry.hostId, scheduleId: entry.schedule.scheduleId)
                                }
                            }
                        }
                        .padding(8)
                        .background(palette.danger.opacity(0.08), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    } else if runs.isEmpty && !isLoadingRuns {
                        Text(OrbitL10n.tr("No runs recorded yet."))
                            .font(.system(size: 11.5))
                            .foregroundStyle(palette.fgMuted)
                            .padding(.vertical, 4)
                    } else {
                        VStack(spacing: 5) {
                            ForEach(runs, id: \.runId) { run in
                                HStack(alignment: .center, spacing: 8) {
                                    statusPill(
                                        scheduleRunStatusLabel(run.status),
                                        color: scheduleRunStatusColor(run.status, palette: palette)
                                    )
                                    VStack(alignment: .leading, spacing: 1.5) {
                                        HStack(spacing: 6) {
                                            Text(OrbitAutomationsTimeHelpers.formatShortTimestamp(run.startedAtRfc3339))
                                                .font(.system(size: 11, design: .monospaced))
                                                .foregroundStyle(palette.fgPrimary)
                                            if let dur = OrbitAutomationsTimeHelpers.formatDuration(
                                                startRfc3339: run.startedAtRfc3339,
                                                finishRfc3339: run.finishedAtRfc3339
                                            ) {
                                                Text("· \(dur)")
                                                    .font(.system(size: 11, design: .monospaced))
                                                    .foregroundStyle(palette.fgMuted)
                                            }
                                        }
                                        if let err = run.error, !err.isEmpty {
                                            Text(err)
                                                .font(.system(size: 11))
                                                .foregroundStyle(palette.danger)
                                                .lineLimit(2)
                                        } else if let summary = run.summary, !summary.isEmpty {
                                            Text(summary)
                                                .font(.system(size: 11))
                                                .foregroundStyle(palette.fgSecondary)
                                                .lineLimit(2)
                                        }
                                    }
                                    Spacer()
                                    if let agentId = run.agentId, !agentId.isEmpty {
                                        OrbitMacPillButton(title: OrbitL10n.tr("Open")) {
                                            store.selectSession(hostId: entry.hostId, agentId: agentId)
                                        }
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            }
                        }
                    }
                }
            }
            .padding(14)
        }
    }

    // MARK: - Tab 2: Event Triggers

    @ViewBuilder
    private func triggersTabContent(palette: OrbitPalette, multiHost: Bool) -> some View {
        let activeErrors: [(hostName: String, hostId: String, message: String)] = filteredHostEntries.compactMap { entry in
            guard let msg = triggerErrorByHost[entry.id], !msg.isEmpty else { return nil }
            return (entry.hostName, entry.id, msg)
        }
        let isLoadingAny = filteredHostEntries.contains { triggerLoadingHosts.contains($0.id) }

        if !activeErrors.isEmpty {
            VStack(spacing: 6) {
                ForEach(activeErrors, id: \.hostId) { err in
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(palette.danger)
                        Text("\(err.hostName): \(err.message)")
                            .font(.system(size: 12))
                            .foregroundStyle(palette.danger)
                        Spacer()
                        OrbitMacPillButton(title: OrbitL10n.tr("Retry")) {
                            Task { @MainActor in
                                await loadTriggers(forHostId: err.hostId)
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(palette.danger.opacity(0.09), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
            }
        }

        sectionBlock(title: OrbitL10n.tr("Event Triggers"), count: allTriggers.count, palette: palette) {
            if isLoadingAny && allTriggers.isEmpty {
                OrbitMacSurfaceCard(cornerRadius: 10) {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(OrbitL10n.tr("Loading event triggers…"))
                            .font(.system(size: 12.5))
                            .foregroundStyle(palette.fgMuted)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                }
            } else if allTriggers.isEmpty {
                OrbitMacSurfaceCard(cornerRadius: 11, fill: palette.subtleFill) {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(OrbitL10n.tr("No event triggers configured"))
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(palette.fgPrimary)
                            Text(OrbitL10n.tr("React to GitHub webhooks & PR polling, Slack mentions, Linear issues, or custom HTTP webhooks."))
                                .font(.system(size: 12))
                                .foregroundStyle(palette.fgMuted)
                        }
                        Spacer()
                        OrbitMacPillButton(title: OrbitL10n.tr("New Trigger"), systemImage: "plus", isProminent: true) {
                            triggerSheetContext = TriggerSheetContext(hostId: defaultCreationHostId, editingTrigger: nil)
                        }
                    }
                    .padding(16)
                }
            } else {
                VStack(spacing: 10) {
                    ForEach(allTriggers, id: \.trigger.triggerId) { entry in
                        triggerCard(entry: entry, multiHost: multiHost, palette: palette)
                    }
                }
            }
        }

        // Fleet Delivery Logs Disclosure
        if !allTriggerDeliveries.isEmpty {
            OrbitMacSurfaceCard(cornerRadius: 11) {
                VStack(alignment: .leading, spacing: 10) {
                    Button {
                        OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                            showAllDeliveriesDisclosure.toggle()
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: showAllDeliveriesDisclosure ? "chevron.down" : "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(palette.fgFaint)
                            Text(OrbitL10n.tr("RECENT DELIVERY LOGS"))
                                .font(.system(size: 11, weight: .semibold))
                                .tracking(0.55)
                                .foregroundStyle(palette.fgMuted)
                            Text("\(allTriggerDeliveries.count)")
                                .font(.system(size: 11, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(palette.fgFaint)
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if showAllDeliveriesDisclosure {
                        VStack(spacing: 6) {
                            ForEach(Array(allTriggerDeliveries.prefix(25)), id: \.delivery.deliveryId) { item in
                                deliveryRow(
                                    hostId: item.hostId,
                                    hostName: item.hostName,
                                    delivery: item.delivery,
                                    multiHost: multiHost,
                                    palette: palette
                                )
                            }
                        }
                    }
                }
                .padding(14)
            }
        }
    }

    @ViewBuilder
    private func triggerCard(
        entry: (hostId: String, hostName: String, baseUrl: String, trigger: OrbitEventTriggerRecord),
        multiHost: Bool,
        palette: OrbitPalette
    ) -> some View {
        let key = "\(entry.hostId)::\(entry.trigger.triggerId)"
        let fullWebhookUrl = entry.baseUrl.isEmpty
            ? entry.trigger.webhookPath
            : "\(entry.baseUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/")))\(entry.trigger.webhookPath)"
        let triggerDeliveries = (triggerSnapshotsByHost[entry.hostId]?.recentDeliveries ?? [])
            .filter { $0.triggerId == entry.trigger.triggerId }
        let isExpanded = expandedTriggerDeliveryKeys.contains(key)
        let isTesting = testingTriggerKeys.contains(key)

        OrbitMacSurfaceCard(cornerRadius: 11) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 7) {
                            Label(entry.trigger.source.displayName, systemImage: entry.trigger.source.systemImage)
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(palette.fgPrimary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2.5)
                                .background(palette.subtleFill, in: Capsule())

                            Text(entry.trigger.name)
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)

                            statusPill(
                                entry.trigger.enabled ? OrbitL10n.tr("Enabled") : OrbitL10n.tr("Disabled"),
                                color: entry.trigger.enabled ? palette.direct : palette.fgMuted
                            )

                            if multiHost {
                                metaChip(entry.hostName, palette: palette)
                            }
                        }

                        // Webhook URL Copy Bar
                        HStack(spacing: 6) {
                            Text(fullWebhookUrl)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(palette.fgSecondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)

                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(fullWebhookUrl, forType: .string)
                                copiedWebhookKey = key
                                store.showToast(OrbitL10n.tr("Copied webhook URL"), style: .info)
                            } label: {
                                Image(systemName: copiedWebhookKey == key ? "checkmark" : "doc.on.doc")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(copiedWebhookKey == key ? palette.direct : palette.fgMuted)
                            }
                            .buttonStyle(.plain)
                            .help(OrbitL10n.tr("Copy Webhook URL"))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(palette.recessed, in: RoundedRectangle(cornerRadius: 6, style: .continuous))

                        // Metadata Pills (Filters, Target, Secret, Poll, Count)
                        HStack(spacing: 6) {
                            if !entry.trigger.eventFilters.isEmpty {
                                metaChip(entry.trigger.eventFilters.prefix(3).joined(separator: ", "), palette: palette)
                            }
                            if entry.trigger.target.type == "existing_agent", let aid = entry.trigger.target.agentId {
                                metaChip("\(OrbitL10n.tr("Agent")): \(aid.prefix(8))", palette: palette)
                            } else if let cwd = entry.trigger.target.cwd {
                                metaChip("\(OrbitL10n.tr("Spawn")): \(OrbitPathLogic.basename(cwd))", palette: palette)
                            }
                            if entry.trigger.hasSecret {
                                metaChip(OrbitL10n.tr("Signed"), palette: palette)
                            }
                            if let poll = entry.trigger.githubPoll {
                                metaChip("Poll \(poll.repo) · \(poll.pollIntervalSecs)s", palette: palette)
                            }
                            if entry.trigger.triggerCount > 0 {
                                Text("\(entry.trigger.triggerCount) \(OrbitL10n.tr("events"))")
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(palette.fgMuted)
                            }
                            let rel = OrbitAutomationsTimeHelpers.formatRelativeMs(entry.trigger.lastTriggeredAtMs)
                            if !rel.isEmpty {
                                Text("· \(rel) \(OrbitL10n.tr("ago"))")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(palette.fgFaint)
                            }
                        }
                    }

                    Spacer(minLength: 8)

                    HStack(spacing: 6) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { entry.trigger.enabled },
                                set: { next in
                                    Task { @MainActor in
                                        await toggleTriggerEnabled(hostId: entry.hostId, trigger: entry.trigger, enabled: next)
                                    }
                                }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)

                        OrbitMacPillButton(
                            title: isTesting ? OrbitL10n.tr("Testing…") : OrbitL10n.tr("Test"),
                            systemImage: "paperplane"
                        ) {
                            Task { @MainActor in
                                await testEventTrigger(hostId: entry.hostId, trigger: entry.trigger)
                            }
                        }
                        .disabled(isTesting)

                        OrbitMacPillButton(title: OrbitL10n.tr("Edit"), systemImage: "pencil") {
                            triggerSheetContext = TriggerSheetContext(
                                hostId: entry.hostId,
                                editingTrigger: entry.trigger
                            )
                        }

                        Button {
                            pendingDeleteTrigger = (entry.hostId, entry.trigger)
                        } label: {
                            Image(systemName: "trash")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(palette.danger)
                                .frame(width: 26, height: 26)
                                .background(palette.danger.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .help(OrbitL10n.tr("Delete Trigger"))
                    }
                }

                // Per-Trigger Delivery Logs Disclosure
                OrbitMacHairline()

                Button {
                    OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                        if isExpanded {
                            expandedTriggerDeliveryKeys.remove(key)
                        } else {
                            expandedTriggerDeliveryKeys.insert(key)
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(palette.fgFaint)
                        Text(OrbitL10n.tr("Delivery Logs"))
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(palette.fgSecondary)
                        Text("\(triggerDeliveries.count)")
                            .font(.system(size: 10.5, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(palette.fgFaint)
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if isExpanded {
                    if triggerDeliveries.isEmpty {
                        Text(OrbitL10n.tr("No deliveries received yet. Click Test to simulate a sample event."))
                            .font(.system(size: 11.5))
                            .foregroundStyle(palette.fgMuted)
                            .padding(.vertical, 3)
                    } else {
                        VStack(spacing: 5) {
                            ForEach(Array(triggerDeliveries.prefix(10)), id: \.deliveryId) { delivery in
                                deliveryRow(
                                    hostId: entry.hostId,
                                    hostName: entry.hostName,
                                    delivery: delivery,
                                    multiHost: false,
                                    palette: palette
                                )
                            }
                        }
                    }
                }
            }
            .padding(14)
        }
    }

    @ViewBuilder
    private func deliveryRow(
        hostId: String,
        hostName: String,
        delivery: OrbitEventTriggerDelivery,
        multiHost: Bool,
        palette: OrbitPalette
    ) -> some View {
        let color: Color = {
            if delivery.status == "dispatched" { return palette.direct }
            if delivery.status == "error" || delivery.status == "rejected_signature" || delivery.status == "rate_limited" {
                return palette.danger
            }
            return palette.fgMuted
        }()
        let rel = OrbitAutomationsTimeHelpers.formatRelativeMs(delivery.receivedAtMs)

        HStack(alignment: .center, spacing: 8) {
            statusPill(delivery.status.replacingOccurrences(of: "_", with: " ").capitalized, color: color)
            VStack(alignment: .leading, spacing: 1.5) {
                HStack(spacing: 6) {
                    Text(delivery.eventType)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(palette.fgPrimary)
                    if !rel.isEmpty {
                        Text("· \(rel) \(OrbitL10n.tr("ago"))")
                            .font(.system(size: 10.5))
                            .foregroundStyle(palette.fgFaint)
                    }
                    if multiHost {
                        Text("· \(hostName)")
                            .font(.system(size: 10.5))
                            .foregroundStyle(palette.fgFaint)
                    }
                }
                if !delivery.summary.isEmpty {
                    Text(delivery.summary)
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            if let aid = delivery.dispatchedAgentId, !aid.isEmpty {
                OrbitMacPillButton(title: OrbitL10n.tr("Open")) {
                    store.selectSession(hostId: hostId, agentId: aid)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(palette.recessed, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    // MARK: - Tab 3: Live Runs (Goals, Conditional Timers & Monitor Watches)

    @ViewBuilder
    private func liveRunsTabContent(palette: OrbitPalette, multiHost: Bool) -> some View {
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
                    ForEach(allMonitors, id: \.monitor.monitorId) { entry in
                        let key = "\(entry.hostId)::\(entry.monitor.monitorId)"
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
                                        .font(.system(size: 11.5, design: .monospaced))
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
            ForEach(allGoals, id: \.goal.goalId) { entry in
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
                                    .font(.system(size: 13.5, weight: .semibold))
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
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(palette.fgMuted)
                                ForEach(goal.criteria, id: \.id) { criterion in
                                    HStack(alignment: .top, spacing: 6) {
                                        Image(systemName: criterion.passed ? "checkmark.circle.fill" : "circle")
                                            .font(.system(size: 11.5))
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
                                    .font(.system(size: 10.5))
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
                                    .font(.system(size: 11.5))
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
            ForEach(allTimers, id: \.timer.timerId) { entry in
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
                                .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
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

    // MARK: - Tab 4: Workflows (Arena / Batch CSV / DAG + Visual Step Cards + Apply Winner)

    @ViewBuilder
    private func workflowsTabContent(palette: OrbitPalette, multiHost: Bool) -> some View {
        sectionBlock(title: OrbitL10n.tr("Workflow Runs"), count: allWorkflows.count, palette: palette) {
            if allWorkflows.isEmpty {
                OrbitMacSurfaceCard(cornerRadius: 11, fill: palette.subtleFill) {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(OrbitL10n.tr("No workflows launched yet"))
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(palette.fgPrimary)
                            Text(OrbitL10n.tr("Run multi-model Best-of-N Arena bakeoffs, CSV batch fan-outs, or multi-step DAG pipelines in parallel worktrees."))
                                .font(.system(size: 12))
                                .foregroundStyle(palette.fgMuted)
                        }
                        Spacer()
                        OrbitMacPillButton(
                            title: OrbitL10n.tr("Launch Workflow"),
                            systemImage: "play.fill",
                            isProminent: true
                        ) {
                            isWorkflowLauncherPresented = true
                        }
                    }
                    .padding(16)
                }
            } else {
                VStack(spacing: 12) {
                    ForEach(allWorkflows, id: \.workflow.runId) { entry in
                        workflowRunCard(entry: entry, multiHost: multiHost, palette: palette)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func workflowRunCard(
        entry: (hostId: String, hostName: String, workflow: FfiWorkflowRunRecord),
        multiHost: Bool,
        palette: OrbitPalette
    ) -> some View {
        let wf = entry.workflow
        let key = "\(entry.hostId)::\(wf.runId)"
        let isActive = wf.status == .pending || wf.status == .running
        let isCollapsed = collapsedWorkflowKeys.contains(key)
        let showAllSteps = expandedAllStepsWorkflowKeys.contains(key)
        let visibleSteps = showAllSteps ? wf.steps : Array(wf.steps.prefix(12))
        let succeededCount = wf.steps.filter { $0.status == .succeeded }.count

        OrbitMacSurfaceCard(cornerRadius: 12) {
            VStack(alignment: .leading, spacing: 11) {
                // Workflow Header
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 7) {
                            Label(workflowKindLabel(wf.kind), systemImage: workflowKindIcon(wf.kind))
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(palette.fgPrimary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2.5)
                                .background(palette.subtleFill, in: Capsule())

                            Text(wf.name)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)

                            statusPill(
                                workflowStatusLabel(wf.status),
                                color: workflowStatusColor(wf.status, palette: palette)
                            )

                            if multiHost {
                                metaChip(entry.hostName, palette: palette)
                            }
                        }

                        HStack(spacing: 8) {
                            Text("\(succeededCount)/\(wf.steps.count) \(OrbitL10n.tr("steps succeeded"))")
                                .font(.system(size: 11.5, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(palette.fgSecondary)
                            if !wf.workspaceCwd.isEmpty {
                                Label(OrbitPathLogic.basename(wf.workspaceCwd), systemImage: "folder")
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.fgMuted)
                            }
                            if let verifyCmd = wf.verifyCommand, !verifyCmd.isEmpty {
                                metaChip("\(OrbitL10n.tr("Verify")): \(verifyCmd)", palette: palette)
                            }
                            if wf.winnerStepId != nil {
                                statusPill(OrbitL10n.tr("Winner Applied"), color: palette.direct)
                            }
                        }
                    }

                    Spacer(minLength: 8)

                    HStack(spacing: 6) {
                        if isActive {
                            OrbitMacPillButton(
                                title: OrbitL10n.tr("Cancel Workflow"),
                                systemImage: "stop.fill",
                                tint: palette.danger
                            ) {
                                pendingCancelWorkflow = (entry.hostId, wf)
                            }
                        }
                        if let ownerId = wf.ownerAgentId, !ownerId.isEmpty {
                            OrbitMacPillButton(title: OrbitL10n.tr("Open"), systemImage: "arrow.up.right") {
                                store.selectSession(hostId: entry.hostId, agentId: ownerId)
                            }
                        }
                        Button {
                            OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                                if isCollapsed {
                                    collapsedWorkflowKeys.remove(key)
                                } else {
                                    collapsedWorkflowKeys.insert(key)
                                }
                            }
                        } label: {
                            Image(systemName: isCollapsed ? "chevron.down" : "chevron.up")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)
                                .frame(width: 26, height: 26)
                        }
                        .buttonStyle(.plain)
                    }
                }

                // Visual Step Cards Grid / List
                if !isCollapsed && !wf.steps.isEmpty {
                    OrbitMacHairline()

                    LazyVGrid(
                        columns: wf.kind == .bestOfN
                            ? [GridItem(.adaptive(minimum: 260), spacing: 10)]
                            : [GridItem(.flexible())],
                        spacing: 8
                    ) {
                        ForEach(visibleSteps, id: \.stepId) { step in
                            workflowStepCard(
                                hostId: entry.hostId,
                                workflow: wf,
                                step: step,
                                palette: palette
                            )
                        }
                    }

                    if wf.steps.count > 12 {
                        Button {
                            if showAllSteps {
                                expandedAllStepsWorkflowKeys.remove(key)
                            } else {
                                expandedAllStepsWorkflowKeys.insert(key)
                            }
                        } label: {
                            Text(
                                showAllSteps
                                    ? OrbitL10n.tr("Show fewer steps")
                                    : OrbitL10n.fmt("Show all %d steps", wf.steps.count)
                            )
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(14)
        }
    }

    @ViewBuilder
    private func workflowStepCard(
        hostId: String,
        workflow: FfiWorkflowRunRecord,
        step: FfiWorkflowStepRecord,
        palette: OrbitPalette
    ) -> some View {
        let isWinner = step.isWinner || workflow.winnerStepId == step.stepId
        let canApplyWinner = workflow.kind == .bestOfN && step.status == .succeeded
        let applyKey = "\(hostId)::\(workflow.runId)::\(step.stepId)"
        let isApplying = applyingWinnerKeys.contains(applyKey)
        let durationLabel: String? = {
            guard let start = step.startedAtMs, start > 0 else { return nil }
            let end = step.finishedAtMs ?? UInt64(max(0, Int64(Date().timeIntervalSince1970 * 1_000)))
            guard end >= start else { return nil }
            return OrbitMacStageOverviewLogic.formatDurationCompact(milliseconds: Int64(clamping: end - start))
        }()

        VStack(alignment: .leading, spacing: 7) {
            // Step Title & Status
            HStack(spacing: 6) {
                Image(systemName: stepStatusIcon(step.status))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(stepStatusColor(step.status, palette: palette))

                OrbitProviderIcon(provider: step.provider, size: 13)

                Text(step.name.isEmpty ? step.stepId : step.name)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)

                if isWinner {
                    Label(OrbitL10n.tr("Winner"), systemImage: "crown.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.direct)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(palette.direct.opacity(0.14), in: Capsule())
                }

                Spacer(minLength: 4)

                if let durationLabel {
                    Text(durationLabel)
                        .font(.system(size: 10.5, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(palette.fgFaint)
                }
            }

            // Provider / Model / Diff / Verify / Dependencies
            HStack(spacing: 6) {
                if let model = step.model, !model.isEmpty {
                    Text(model)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                } else {
                    Text(OrbitAutomationsProviderCatalog.label(for: OrbitAutomationsProviderCatalog.slug(for: step.provider)))
                        .font(.system(size: 10.5))
                        .foregroundStyle(palette.fgMuted)
                }

                if step.diffFiles > 0 || step.diffAdditions > 0 || step.diffDeletions > 0 {
                    HStack(spacing: 3) {
                        Text("+\(step.diffAdditions)")
                            .foregroundStyle(palette.added)
                        Text("-\(step.diffDeletions)")
                            .foregroundStyle(palette.removed)
                        if step.diffFiles > 0 {
                            Text("(\(step.diffFiles)f)")
                                .foregroundStyle(palette.fgFaint)
                        }
                    }
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                }

                if let verifyPassed = step.verifyPassed {
                    statusPill(
                        verifyPassed ? OrbitL10n.tr("Verified") : OrbitL10n.tr("Verify Failed"),
                        color: verifyPassed ? palette.direct : palette.danger
                    )
                }

                if !step.dependsOn.isEmpty {
                    metaChip("← \(step.dependsOn.joined(separator: ", "))", palette: palette)
                }
            }

            // Output Preview or Error
            if let err = step.error, !err.isEmpty {
                Text(err)
                    .font(.system(size: 11))
                    .foregroundStyle(palette.danger)
                    .lineLimit(3)
                    .padding(7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(palette.danger.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            } else if let preview = step.outputPreview?.trimmingCharacters(in: .whitespacesAndNewlines), !preview.isEmpty {
                Text(preview)
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgSecondary)
                    .lineLimit(3)
                    .padding(7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(palette.canvas, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }

            // Actions: Jump to Step Session + Apply Winner (Best-of-N Arena)
            HStack(spacing: 6) {
                if let stepAgentId = step.agentId, !stepAgentId.isEmpty {
                    OrbitMacPillButton(title: OrbitL10n.tr("Open Session"), systemImage: "arrow.up.right") {
                        store.selectSession(hostId: hostId, agentId: stepAgentId)
                    }
                }
                Spacer()
                if canApplyWinner {
                    OrbitMacPillButton(
                        title: isApplying
                            ? OrbitL10n.tr("Applying…")
                            : (isWinner ? OrbitL10n.tr("Re-Apply Winner") : OrbitL10n.tr("Apply Winner")),
                        systemImage: "crown.fill",
                        isProminent: !isWinner && workflow.winnerStepId == nil
                    ) {
                        Task { @MainActor in
                            await applyArenaWinner(hostId: hostId, runId: workflow.runId, stepId: step.stepId)
                        }
                    }
                    .disabled(isApplying)
                }
            }
        }
        .padding(11)
        .background(palette.recessed, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(
                    isWinner ? palette.direct.opacity(0.45) : palette.hairline,
                    lineWidth: isWinner ? 1.0 : 0.5
                )
        )
    }

    // MARK: - Shared UI Primitives

    @ViewBuilder
    private func sectionBlock<Content: View, Trailing: View>(
        title: String,
        count: Int,
        palette: OrbitPalette,
        @ViewBuilder headerTrailing: () -> Trailing = { EmptyView() },
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text(title.uppercased())
                    .font(.system(size: 11, weight: .semibold))
                    .tracking(0.6)
                    .foregroundStyle(palette.fgMuted)
                Text("\(count)")
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(palette.fgFaint)
                Spacer()
                headerTrailing()
            }
            content()
        }
    }

    @ViewBuilder
    private func emptyCard(_ message: String, palette: OrbitPalette) -> some View {
        OrbitMacSurfaceCard(cornerRadius: 10, fill: palette.subtleFill) {
            Text(message)
                .font(.system(size: 12.5))
                .foregroundStyle(palette.fgMuted)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
        }
    }

    @ViewBuilder
    private func statusPill(_ label: String, color: Color) -> some View {
        Text(label)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(color.opacity(0.12), in: Capsule())
    }

    @ViewBuilder
    private func metaChip(_ label: String, palette: OrbitPalette) -> some View {
        Text(label)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(palette.fgSecondary)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(palette.subtleFill, in: Capsule())
    }

    // MARK: - Status Formatters

    private func scheduleStatusLabel(_ status: FfiScheduleStatus) -> String {
        switch status {
        case .active: return OrbitL10n.tr("Active")
        case .paused: return OrbitL10n.tr("Paused")
        case .completed: return OrbitL10n.tr("Completed")
        }
    }

    private func scheduleStatusColor(_ status: FfiScheduleStatus, palette: OrbitPalette) -> Color {
        switch status {
        case .active: return palette.direct
        case .paused: return palette.warning
        case .completed: return palette.fgMuted
        }
    }

    private func scheduleRunStatusLabel(_ status: FfiScheduleRunStatus) -> String {
        switch status {
        case .running: return OrbitL10n.tr("Running")
        case .succeeded: return OrbitL10n.tr("Succeeded")
        case .failed: return OrbitL10n.tr("Failed")
        case .skipped: return OrbitL10n.tr("Skipped")
        }
    }

    private func scheduleRunStatusColor(_ status: FfiScheduleRunStatus, palette: OrbitPalette) -> Color {
        switch status {
        case .running: return palette.accentSky
        case .succeeded: return palette.direct
        case .failed: return palette.danger
        case .skipped: return palette.fgMuted
        }
    }

    private func goalStatusLabel(_ status: FfiGoalStatus) -> String {
        switch status {
        case .running: return OrbitL10n.tr("Running")
        case .verifying: return OrbitL10n.tr("Verifying")
        case .paused: return OrbitL10n.tr("Paused")
        case .succeeded: return OrbitL10n.tr("Succeeded")
        case .failed: return OrbitL10n.tr("Failed")
        case .canceled: return OrbitL10n.tr("Canceled")
        }
    }

    private func goalStatusColor(_ status: FfiGoalStatus, palette: OrbitPalette) -> Color {
        switch status {
        case .running: return palette.direct
        case .verifying: return palette.accentSky
        case .paused: return palette.warning
        case .succeeded: return palette.direct
        case .failed: return palette.danger
        case .canceled: return palette.fgMuted
        }
    }

    private func timerStateLabel(_ state: FfiConditionalTimerState) -> String {
        switch state {
        case .armed: return OrbitL10n.tr("Armed")
        case .fired: return OrbitL10n.tr("Fired")
        case .canceledEarly: return OrbitL10n.tr("Resolved Early")
        case .canceledManual: return OrbitL10n.tr("Canceled")
        }
    }

    private func monitorIcon(_ kind: FfiMonitorKind) -> String {
        switch kind {
        case .commandStream: return "terminal"
        case .logFileTail: return "doc.text.magnifyingglass"
        case .httpHealth: return "network"
        }
    }

    private func monitorDetailDescription(_ kind: FfiMonitorKind) -> String {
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

    private func monitorStatusLabel(_ status: FfiMonitorStatus) -> String {
        switch status {
        case .active: return OrbitL10n.tr("Watching")
        case .paused: return OrbitL10n.tr("Paused")
        case .triggered: return OrbitL10n.tr("Triggered")
        case .stopped: return OrbitL10n.tr("Stopped")
        case .error: return OrbitL10n.tr("Error")
        }
    }

    private func monitorStatusColor(_ status: FfiMonitorStatus, palette: OrbitPalette) -> Color {
        switch status {
        case .active: return palette.direct
        case .paused: return palette.warning
        case .triggered: return palette.accentSky
        case .stopped: return palette.fgMuted
        case .error: return palette.danger
        }
    }

    private func workflowKindLabel(_ kind: FfiWorkflowKind) -> String {
        switch kind {
        case .bestOfN: return OrbitL10n.tr("Arena")
        case .batchCsv: return OrbitL10n.tr("Batch CSV")
        case .dag: return OrbitL10n.tr("DAG")
        }
    }

    private func workflowKindIcon(_ kind: FfiWorkflowKind) -> String {
        switch kind {
        case .bestOfN: return "trophy"
        case .batchCsv: return "tablecells"
        case .dag: return "point.3.connected.trianglepath.dotted"
        }
    }

    private func workflowStatusLabel(_ status: FfiWorkflowRunStatus) -> String {
        switch status {
        case .pending: return OrbitL10n.tr("Pending")
        case .running: return OrbitL10n.tr("Running")
        case .succeeded: return OrbitL10n.tr("Succeeded")
        case .partialFailure: return OrbitL10n.tr("Partial Failure")
        case .failed: return OrbitL10n.tr("Failed")
        case .canceled: return OrbitL10n.tr("Canceled")
        }
    }

    private func workflowStatusColor(_ status: FfiWorkflowRunStatus, palette: OrbitPalette) -> Color {
        switch status {
        case .pending: return palette.fgMuted
        case .running: return palette.accentSky
        case .succeeded: return palette.direct
        case .partialFailure: return palette.warning
        case .failed: return palette.danger
        case .canceled: return palette.fgMuted
        }
    }

    private func stepStatusIcon(_ status: FfiWorkflowStepStatus) -> String {
        switch status {
        case .pending: return "clock"
        case .running: return "bolt.circle.fill"
        case .verifying: return "checkmark.shield"
        case .succeeded: return "checkmark.circle.fill"
        case .failed: return "xmark.circle.fill"
        case .canceled: return "stop.circle"
        case .skipped: return "forward.circle"
        }
    }

    private func stepStatusColor(_ status: FfiWorkflowStepStatus, palette: OrbitPalette) -> Color {
        switch status {
        case .pending, .skipped, .canceled: return palette.fgMuted
        case .running, .verifying: return palette.accentSky
        case .succeeded: return palette.direct
        case .failed: return palette.danger
        }
    }

    // MARK: - Off-Main-Thread FFI Operations

    private func loadScheduleRuns(hostId: String, scheduleId: String) async {
        guard let core = store.session?.core else { return }
        let key = "\(hostId)::\(scheduleId)"
        scheduleRunsLoadingKeys.insert(key)
        scheduleRunsErrorByKey.removeValue(forKey: key)
        defer { scheduleRunsLoadingKeys.remove(key) }

        do {
            let runs = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.fetchScheduleRunsConfirmed(hostId: hostId, scheduleId: scheduleId, limit: 15)
            }
            scheduleRunsByKey[key] = runs
        } catch is CancellationError {
            return
        } catch {
            scheduleRunsErrorByKey[key] = error.localizedDescription
        }
    }

    private func deleteSchedule(hostId: String, schedule: FfiScheduleSpec) async {
        guard let core = store.session?.core else { return }
        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.deleteSchedule(hostId: hostId, scheduleId: schedule.scheduleId)
        }
        await store.fleet.refreshHostDetail(hostId: hostId, core: core)
        store.showToast(OrbitL10n.fmt("Deleted schedule %@", schedule.name), style: .info)
    }

    private func loadTriggersForVisibleHosts() async {
        let targets = filteredHostEntries.filter(\.isOnline).map(\.id)
        await withTaskGroup(of: Void.self) { group in
            for hostId in targets {
                group.addTask { @MainActor in
                    await loadTriggers(forHostId: hostId)
                }
            }
        }
    }

    private func loadTriggers(forHostId hostId: String) async {
        guard let desktop = store.session?.desktop, !hostId.isEmpty else { return }
        triggerLoadingHosts.insert(hostId)
        triggerErrorByHost.removeValue(forKey: hostId)
        defer { triggerLoadingHosts.remove(hostId) }

        do {
            let rawJson = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.listEventTriggersJson(hostId: hostId)
            }
            guard let data = rawJson.data(using: .utf8) else {
                triggerErrorByHost[hostId] = OrbitL10n.tr("Invalid UTF-8 response from event triggers RPC")
                return
            }
            let decoded = try JSONDecoder().decode(OrbitEventTriggersSnapshot.self, from: data)
            triggerSnapshotsByHost[hostId] = decoded
        } catch is CancellationError {
            return
        } catch {
            triggerErrorByHost[hostId] = error.localizedDescription
        }
    }

    private func toggleTriggerEnabled(hostId: String, trigger: OrbitEventTriggerRecord, enabled: Bool) async {
        guard let desktop = store.session?.desktop else { return }
        let payload = OrbitUpsertEventTriggerRequestPayload(
            hostId: hostId,
            triggerId: trigger.triggerId,
            name: trigger.name,
            source: trigger.source,
            eventFilters: trigger.eventFilters,
            promptTemplate: trigger.promptTemplate,
            target: trigger.target,
            secret: nil,
            keepExistingSecret: trigger.hasSecret,
            githubPoll: trigger.githubPoll,
            githubToken: nil,
            keepExistingToken: trigger.githubPoll?.hasToken ?? false,
            enabled: enabled
        )
        do {
            let encoded = try JSONEncoder().encode(payload)
            guard let reqJson = String(data: encoded, encoding: .utf8) else { return }
            let rawJson = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.upsertEventTriggerJson(reqJson: reqJson)
            }
            if let data = rawJson.data(using: .utf8) {
                let decoded = try JSONDecoder().decode(OrbitEventTriggersSnapshot.self, from: data)
                triggerSnapshotsByHost[hostId] = decoded
            }
            store.showToast(
                enabled ? OrbitL10n.tr("Enabled event trigger") : OrbitL10n.tr("Disabled event trigger"),
                style: .info
            )
        } catch {
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func testEventTrigger(hostId: String, trigger: OrbitEventTriggerRecord) async {
        guard let desktop = store.session?.desktop else { return }
        let key = "\(hostId)::\(trigger.triggerId)"
        testingTriggerKeys.insert(key)
        defer { testingTriggerKeys.remove(key) }

        let (eventType, payloadDict) = buildSampleEvent(for: trigger)
        do {
            let payloadData = try JSONSerialization.data(withJSONObject: payloadDict, options: [])
            guard let payloadJson = String(data: payloadData, encoding: .utf8) else { return }
            let rawDelivery = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.testEventTriggerJson(
                    hostId: hostId,
                    triggerId: trigger.triggerId,
                    sampleEventType: eventType,
                    samplePayloadJson: payloadJson
                )
            }
            if let data = rawDelivery.data(using: .utf8) {
                let delivery = try JSONDecoder().decode(OrbitEventTriggerDelivery.self, from: data)
                store.showToast(
                    "\(OrbitL10n.tr("Test delivery")): \(delivery.status) — \(delivery.summary)",
                    style: delivery.status == "dispatched" ? .success : .info
                )
            } else {
                store.showToast(OrbitL10n.tr("Sent sample test event"), style: .success)
            }
            expandedTriggerDeliveryKeys.insert(key)
            showAllDeliveriesDisclosure = true
            await loadTriggers(forHostId: hostId)
        } catch {
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func deleteEventTrigger(hostId: String, trigger: OrbitEventTriggerRecord) async {
        guard let desktop = store.session?.desktop else { return }
        do {
            let rawJson = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.deleteEventTriggerJson(hostId: hostId, triggerId: trigger.triggerId)
            }
            if let data = rawJson.data(using: .utf8) {
                let decoded = try JSONDecoder().decode(OrbitEventTriggersSnapshot.self, from: data)
                triggerSnapshotsByHost[hostId] = decoded
            }
            store.showToast(OrbitL10n.fmt("Deleted trigger %@", trigger.name), style: .info)
        } catch {
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func buildSampleEvent(for trigger: OrbitEventTriggerRecord) -> (eventType: String, payload: [String: Any]) {
        let firstFilter = trigger.eventFilters
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty && $0 != "*" }
        let cleanFilter = firstFilter?.replacingOccurrences(of: ".*", with: ".opened")

        switch trigger.source {
        case .github:
            let repo = trigger.githubPoll?.repo ?? "owner/repo"
            return (
                cleanFilter ?? "pull_request.opened",
                [
                    "action": "opened",
                    "repository": ["full_name": repo],
                    "sender": ["login": "orbit-test"],
                    "pull_request": [
                        "number": 42,
                        "title": "Sample PR health check",
                        "html_url": "https://github.com/\(repo)/pull/42",
                        "body": "Synthetic test payload triggered from Orbit macOS."
                    ]
                ]
            )
        case .slack:
            return (
                cleanFilter ?? "app_mention",
                [
                    "type": "event_callback",
                    "event": [
                        "type": "app_mention",
                        "user": "U_ORBIT_TEST",
                        "channel": "C_ENGINEERING",
                        "text": "<@ORBIT> Please run a quick status check."
                    ]
                ]
            )
        case .linear:
            return (
                cleanFilter ?? "Issue.create",
                [
                    "action": "create",
                    "type": "Issue",
                    "data": [
                        "identifier": "ORB-101",
                        "title": "Sample Linear triage issue",
                        "url": "https://linear.app/orbit/issue/ORB-101",
                        "description": "Synthetic Linear event payload triggered from Orbit macOS."
                    ]
                ]
            )
        case .genericWebhook:
            return (
                cleanFilter ?? "webhook.test",
                [
                    "event": cleanFilter ?? "webhook.test",
                    "title": "Orbit Webhook Test",
                    "body": "Synthetic webhook test payload triggered from Orbit macOS."
                ]
            )
        }
    }

    private func stopMonitorWatch(hostId: String, monitorId: String) async {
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

    private func cancelWorkflowRun(hostId: String, runId: String) async {
        guard let core = store.session?.core else { return }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.cancelWorkflowRun(hostId: hostId, runId: runId)
            }
            await store.fleet.refreshHostDetail(hostId: hostId, core: core)
            store.showToast(OrbitL10n.tr("Canceled workflow run"), style: .info)
        } catch {
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func applyArenaWinner(hostId: String, runId: String, stepId: String) async {
        guard let desktop = store.session?.desktop, let core = store.session?.core else { return }
        let key = "\(hostId)::\(workflowRunKeySafe(runId))::\(stepId)"
        applyingWinnerKeys.insert(key)
        defer { applyingWinnerKeys.remove(key) }

        let payload = OrbitSelectBestOfNWinnerPayload(
            hostId: hostId,
            runId: runId,
            winnerStepId: stepId,
            applyToWorkspace: true
        )
        do {
            let encoded = try JSONEncoder().encode(payload)
            guard let reqJson = String(data: encoded, encoding: .utf8) else { return }
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.selectBestOfNWinnerJson(reqJson: reqJson)
            }
            await store.fleet.refreshHostDetail(hostId: hostId, core: core)
            store.showToast(OrbitL10n.tr("Applied winning candidate to workspace"), style: .success)
        } catch {
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func workflowRunKeySafe(_ runId: String) -> String {
        runId
    }
}
