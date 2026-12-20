import AppKit
import OrbitAppleDesign
import SwiftUI

// MARK: - Public 4-Tab Automations Workbench (`OrbitMacAutomationsView`)

public struct OrbitMacAutomationsView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    public let onOpenSettings: () -> Void

    @Environment(\.colorScheme) var colorScheme
    @Environment(\.accessibilityReduceMotion) var reduceMotion

    @State var activeTab: OrbitAutomationsTab = .schedules
    @State var selectedHostFilterId: String? = nil

    // Tab 1: Schedules state
    @State var scheduleStatusFilter: OrbitScheduleFilter = .all
    @State var showTemplates: Bool = false
    @State var scheduleSheetContext: ScheduleSheetContext? = nil
    @State var scheduleRunsByKey: [String: [FfiScheduleRunRecord]] = [:]
    @State var scheduleRunsLoadingKeys: Set<String> = []
    @State var scheduleRunsErrorByKey: [String: String] = [:]
    @State var expandedScheduleHistoryKeys: Set<String> = []
    @State var pendingDeleteSchedule: (hostId: String, schedule: FfiScheduleSpec)? = nil

    // Tab 2: Event Triggers state
    @State var triggerSnapshotsByHost: [String: OrbitEventTriggersSnapshot] = [:]
    @State var triggerLoadingHosts: Set<String> = []
    @State var triggerErrorByHost: [String: String] = [:]
    @State var triggerSheetContext: TriggerSheetContext? = nil
    @State var testingTriggerKeys: Set<String> = []
    @State var expandedTriggerDeliveryKeys: Set<String> = []
    @State var showAllDeliveriesDisclosure: Bool = false
    @State var copiedWebhookKey: String? = nil
    @State var copiedWebhookResetTask: Task<Void, Never>? = nil
    @State var pendingDeleteTrigger: (hostId: String, trigger: OrbitEventTriggerRecord)? = nil

    // Tab 3: Live Runs state
    @State var isCreateTimerPresented: Bool = false
    @State var pendingCancelGoal: (hostId: String, goal: FfiGoalRunRecord)? = nil
    @State var stoppingMonitorKeys: Set<String> = []

    // Tab 4: Workflows state
    @State var isWorkflowLauncherPresented: Bool = false
    @State var collapsedWorkflowKeys: Set<String> = []
    @State var expandedAllStepsWorkflowKeys: Set<String> = []
    @State var applyingWinnerKeys: Set<String> = []
    @State var pendingCancelWorkflow: (hostId: String, workflow: FfiWorkflowRunRecord)? = nil

    public init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        onOpenSettings: @escaping () -> Void = {}
    ) {
        self.store = store
        self.preferences = preferences
        self.onOpenSettings = onOpenSettings
    }

    struct ScheduleSheetContext: Identifiable {
        let id = UUID()
        let hostId: String
        let editingSchedule: FfiScheduleSpec?
        let prefillTemplate: OrbitScheduleTemplate?
    }

    struct TriggerSheetContext: Identifiable {
        let id = UUID()
        let hostId: String
        let editingTrigger: OrbitEventTriggerRecord?
    }

    struct ScopedHostAutomations: Identifiable {
        let id: String
        let hostName: String
        let isOnline: Bool
        let isLocal: Bool
        let detail: FfiHostDetail
    }

    var allHostEntries: [ScopedHostAutomations] {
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

    var filteredHostEntries: [ScopedHostAutomations] {
        guard let filterId = selectedHostFilterId else { return allHostEntries }
        let matched = allHostEntries.filter { $0.id == filterId }
        return matched.isEmpty ? allHostEntries : matched
    }

    var defaultCreationHostId: String {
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

    var allSchedules: [(key: String, hostId: String, hostName: String, schedule: FfiScheduleSpec)] {
        filteredHostEntries.flatMap { entry in
            entry.detail.schedules
                .filter { $0.kind == .schedule }
                .map { ("\(entry.id)::\($0.scheduleId)", entry.id, entry.hostName, $0) }
        }
    }

    var allHeartbeats: [(key: String, hostId: String, hostName: String, schedule: FfiScheduleSpec)] {
        filteredHostEntries.flatMap { entry in
            entry.detail.schedules
                .filter { $0.kind == .heartbeat }
                .map { ("\(entry.id)::\($0.scheduleId)", entry.id, entry.hostName, $0) }
        }
    }

    var allTriggers: [(key: String, hostId: String, hostName: String, baseUrl: String, trigger: OrbitEventTriggerRecord)] {
        filteredHostEntries.flatMap { entry in
            let snap = triggerSnapshotsByHost[entry.id]
            return (snap?.triggers ?? []).map { ("\(entry.id)::\($0.triggerId)", entry.id, entry.hostName, snap?.baseWebhookUrl ?? "", $0) }
        }
    }

    var allTriggerDeliveries: [(key: String, hostId: String, hostName: String, delivery: OrbitEventTriggerDelivery)] {
        filteredHostEntries.flatMap { entry in
            (triggerSnapshotsByHost[entry.id]?.recentDeliveries ?? []).map { ("\(entry.id)::\($0.deliveryId)", entry.id, entry.hostName, $0) }
        }
        .sorted { $0.delivery.receivedAtMs > $1.delivery.receivedAtMs }
    }

    var allGoals: [(key: String, hostId: String, hostName: String, goal: FfiGoalRunRecord)] {
        filteredHostEntries.flatMap { entry in
            entry.detail.goalRuns.map { ("\(entry.id)::\($0.goalId)", entry.id, entry.hostName, $0) }
        }
    }

    var allTimers: [(key: String, hostId: String, hostName: String, timer: FfiConditionalTimerRecord)] {
        filteredHostEntries.flatMap { entry in
            entry.detail.conditionalTimers.map { ("\(entry.id)::\($0.timerId)", entry.id, entry.hostName, $0) }
        }
    }

    var allMonitors: [(key: String, hostId: String, hostName: String, monitor: FfiMonitorWatchRecord)] {
        filteredHostEntries.flatMap { entry in
            entry.detail.monitorWatches.map { ("\(entry.id)::\($0.monitorId)", entry.id, entry.hostName, $0) }
        }
    }

    var allWorkflows: [(key: String, hostId: String, hostName: String, workflow: FfiWorkflowRunRecord)] {
        filteredHostEntries.flatMap { entry in
            entry.detail.workflowRuns.map { ("\(entry.id)::\($0.runId)", entry.id, entry.hostName, $0) }
        }
        .sorted { $0.workflow.updatedAtMs > $1.workflow.updatedAtMs }
    }

    var liveRunsBadgeCount: Int {
        let activeGoals = allGoals.filter { $0.goal.status == .running || $0.goal.status == .verifying || $0.goal.status == .paused }.count
        let armedTimers = allTimers.filter { $0.timer.state == .armed }.count
        let activeMonitors = allMonitors.filter { $0.monitor.status == .active || $0.monitor.status == .paused }.count
        return activeGoals + armedTimers + activeMonitors
    }

    public var body: some View {
        let _ = OrbitLocalizationState.shared.revision
        let palette = preferences.resolvedPalette(for: colorScheme)
        let hostIds = allHostEntries.map(\.id)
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
        .onChange(of: hostIds) { _, nextHostIds in
            if let filterId = selectedHostFilterId, !nextHostIds.contains(filterId) {
                selectedHostFilterId = nil
            }
        }
        .onDisappear {
            copiedWebhookResetTask?.cancel()
            copiedWebhookResetTask = nil
        }
        .task(id: "\(selectedHostFilterId ?? "all")|\(allHostEntries.map { "\($0.id):\($0.isOnline)" }.joined(separator: ","))") {
            await loadTriggersForVisibleHosts()
        }
        .onChange(of: activeTab) { _, nextTab in
            if nextTab == .triggers {
                Task { @MainActor in
                    await loadTriggersForVisibleHosts()
                }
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
                        .font(.system(size: 10, weight: .semibold))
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
                    .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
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

    // MARK: - Shared UI Primitives

    @ViewBuilder
    func sectionBlock<Content: View, Trailing: View>(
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
    func emptyCard(_ message: String, palette: OrbitPalette) -> some View {
        OrbitMacSurfaceCard(cornerRadius: 10, fill: palette.subtleFill) {
            Text(message)
                .font(.system(size: 13))
                .foregroundStyle(palette.fgMuted)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
        }
    }

    @ViewBuilder
    func statusPill(_ label: String, color: Color) -> some View {
        Text(label)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(color.opacity(0.12), in: Capsule())
    }

    @ViewBuilder
    func metaChip(_ label: String, palette: OrbitPalette) -> some View {
        Text(label)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(palette.fgSecondary)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(palette.subtleFill, in: Capsule())
    }
}
