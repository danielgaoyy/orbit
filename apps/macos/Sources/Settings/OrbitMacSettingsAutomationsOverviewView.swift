import Foundation
import SwiftUI

private struct WireEventTriggerSummary: Decodable, Equatable, Identifiable, Sendable {
    var id: String { trigger_id }
    let trigger_id: String
    let name: String
    let source: String
    let enabled: Bool
    let trigger_count: UInt64?
}

private struct WireEventTriggersSnapshot: Decodable, Equatable, Sendable {
    let triggers: [WireEventTriggerSummary]
}

// MARK: - 9. OrbitMacSettingsAutomationsOverviewView (Settings Summary + Workbench Launcher)

public struct OrbitMacSettingsAutomationsOverviewView: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String?
    var highlightedSettingId: String? = nil
    var jumpNonce: UInt64 = 0
    let onOpenFullAutomations: () -> Void

    @Environment(\.orbitPalette) private var palette
    @Environment(\.orbitSettingsIsVisible) private var isSettingsVisible
    private let l10n = OrbitLocalizationState.shared

    @State private var eventTriggers: [WireEventTriggerSummary] = []
    @State private var isLoadingTriggers: Bool = false
    @State private var errorMessage: String?

    public init(
        store: OrbitMacAppStore,
        hostId: String?,
        highlightedSettingId: String? = nil,
        jumpNonce: UInt64 = 0,
        onOpenFullAutomations: @escaping () -> Void
    ) {
        self.store = store
        self.hostId = hostId
        self.highlightedSettingId = highlightedSettingId
        self.jumpNonce = jumpNonce
        self.onOpenFullAutomations = onOpenFullAutomations
    }

    private var resolvedHostId: String? {
        OrbitSettingsHostScope.resolveHostId(explicit: hostId, store: store)
    }

    private func isCurrentHost(_ capturedHostId: String?) -> Bool {
        OrbitSettingsHostScope.isActiveHost(capturedHostId, resolvedHostId: resolvedHostId, store: store)
    }

    private var hostDetail: FfiHostDetail? {
        guard let hid = resolvedHostId else { return nil }
        return store.fleet.detail(forHostId: hid)
    }

    public var body: some View {
        let _ = l10n.revision

        Group {
            if let hid = resolvedHostId {
                let schedules = hostDetail?.schedules ?? []
                let goals = hostDetail?.goalRuns ?? []
                let timers = hostDetail?.conditionalTimers ?? []
                let monitors = hostDetail?.monitorWatches ?? []
                let workflows = hostDetail?.workflowRuns ?? []

                let activeSchedules = schedules.filter { $0.status == .active }.count
                let enabledTriggers = eventTriggers.filter(\.enabled).count
                let activeGoals = goals.filter { $0.status == .running || $0.status == .verifying || $0.status == .paused }.count
                let armedTimers = timers.filter { $0.state == .armed }.count
                let activeMonitors = monitors.filter { $0.status == .active || $0.status == .triggered }.count
                let runningWorkflows = workflows.filter { $0.status == .running || $0.status == .pending }.count

                OrbitSettingsScrollContainer(highlightedSettingId: highlightedSettingId, jumpNonce: jumpNonce) {
                    Form {
                        Section {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(OrbitL10n.tr("Automations Workbench"))
                                        .font(.system(size: 14, weight: .semibold))
                                    Text(OrbitL10n.tr("Create cron schedules, webhook/GitHub event triggers, conditional timers, live monitors, autonomous goals, and Best-of-N / Batch / DAG workflows."))
                                        .font(.system(size: 12))
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button(action: onOpenFullAutomations) {
                                    Label(OrbitL10n.tr("Open Automations Workbench →"), systemImage: "arrow.up.right.square")
                                }
                                .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                            }
                            .padding(.vertical, 4)

                            OrbitMacAdaptiveGridLayout(
                                minItemWidth: 96,
                                horizontalSpacing: 8,
                                verticalSpacing: 8
                            ) {
                                overviewStatTile(label: OrbitL10n.tr("Schedules"), active: activeSchedules, total: schedules.count)
                                overviewStatTile(label: OrbitL10n.tr("Triggers"), active: enabledTriggers, total: eventTriggers.count)
                                overviewStatTile(label: OrbitL10n.tr("Goals"), active: activeGoals, total: goals.count)
                                overviewStatTile(label: OrbitL10n.tr("Timers"), active: armedTimers, total: timers.count)
                                overviewStatTile(label: OrbitL10n.tr("Monitors"), active: activeMonitors, total: monitors.count)
                                overviewStatTile(label: OrbitL10n.tr("Workflows"), active: runningWorkflows, total: workflows.count)
                            }
                            .padding(.vertical, 4)

                            if let errorMessage {
                                OrbitSettingsFeedbackBanner(
                                    message: errorMessage,
                                    tone: .danger,
                                    onRetry: { Task { @MainActor in await loadEventTriggers(hostId: hid) } },
                                    onDismiss: { self.errorMessage = nil }
                                )
                            }
                        } header: {
                            HStack {
                                Text(OrbitL10n.tr("Host Automations Summary"))
                                Spacer()
                                if let name = hostDetail?.host.displayName {
                                    OrbitSettingsStatusBadge(text: name, tone: .info)
                                }
                                if isLoadingTriggers {
                                    OrbitMacActivitySpinner(.compact)
                                }
                            }
                        }

                        Section {
                            if schedules.isEmpty {
                                Text(OrbitL10n.tr("No scheduled jobs configured on this host."))
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                            } else {
                                ForEach(schedules.prefix(4)) { schedule in
                                    HStack(spacing: 10) {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(schedule.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                                            Text(schedule.cronExpr)
                                                .font(.system(size: 11, design: .monospaced))
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        OrbitSettingsStatusBadge(
                                            text: schedule.status == .active ? OrbitL10n.tr("Active") : OrbitL10n.tr("Paused"),
                                            tone: schedule.status == .active ? .success : .warning
                                        )
                                        Button(OrbitL10n.tr("Run")) {
                                            Task { @MainActor in await store.runScheduleOnce(schedule, hostId: hid) }
                                        }
                                        .controlSize(.small)
                                        Button(schedule.status == .active ? OrbitL10n.tr("Pause") : OrbitL10n.tr("Resume")) {
                                            Task { @MainActor in await store.toggleSchedulePaused(schedule, hostId: hid) }
                                        }
                                        .controlSize(.small)
                                    }
                                }
                            }
                        } header: {
                            Text(OrbitL10n.fmt("Schedules (%d)", schedules.count))
                        }

                        Section {
                            if eventTriggers.isEmpty {
                                Text(OrbitL10n.tr("No webhook or polling event triggers configured."))
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                            } else {
                                ForEach(eventTriggers.prefix(4)) { trigger in
                                    HStack {
                                        Text(trigger.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                                        OrbitSettingsStatusBadge(text: trigger.source, tone: .info)
                                        Spacer()
                                        OrbitSettingsStatusBadge(
                                            text: trigger.enabled ? OrbitL10n.tr("Enabled") : OrbitL10n.tr("Disabled"),
                                            tone: trigger.enabled ? .success : .neutral
                                        )
                                    }
                                }
                            }
                        } header: {
                            Text(OrbitL10n.fmt("Event Triggers (%d)", eventTriggers.count))
                        }

                        Section {
                            if goals.isEmpty && timers.isEmpty && monitors.isEmpty && workflows.isEmpty {
                                Text(OrbitL10n.tr("No active goals, timers, monitors, or workflows."))
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                            } else {
                                ForEach(goals.prefix(4), id: \.goalId) { goal in
                                    goalRunRow(goal: goal, hostId: hid)
                                }
                                ForEach(timers.prefix(4), id: \.timerId) { timer in
                                    HStack(spacing: 10) {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(timer.prompt).font(.system(size: 13, weight: .medium)).lineLimit(1)
                                            Text("Timer · \(timer.conditionLabel)")
                                                .font(.system(size: 11))
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        OrbitSettingsStatusBadge(
                                            text: timer.state == .armed ? OrbitL10n.tr("Armed") : OrbitL10n.tr("Resolved"),
                                            tone: timer.state == .armed ? .warning : .neutral
                                        )
                                    }
                                }
                                ForEach(monitors.prefix(4), id: \.monitorId) { monitor in
                                    monitorWatchRow(monitor: monitor)
                                }
                                ForEach(workflows.prefix(4), id: \.runId) { workflow in
                                    HStack(spacing: 10) {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(workflow.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                                            Text("Workflow · \(workflow.steps.count) steps")
                                                .font(.system(size: 11, design: .monospaced))
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        OrbitSettingsStatusBadge(
                                            text: workflowStatusLabel(workflow.status),
                                            tone: workflowStatusTone(workflow.status)
                                        )
                                    }
                                }
                            }
                        } header: {
                            Text(OrbitL10n.tr("Live Runs, Monitors & Workflows"))
                        }
                    }
                    .formStyle(.grouped)
                }
                .task(id: "\(isSettingsVisible)::\(hid)") {
                    guard isSettingsVisible else { return }
                    await loadEventTriggers(hostId: hid)
                }
            } else {
                OrbitSettingsEmptyHostPlaceholder(
                    title: OrbitL10n.tr("No Host Selected"),
                    subtitle: OrbitL10n.tr("Connect a host to inspect schedules, triggers, goals, timers, monitors, and workflows.")
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func goalRunRow(goal: FfiGoalRunRecord, hostId: String) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(goal.objective).font(.system(size: 13, weight: .medium)).lineLimit(1)
                Text("Goal · Iter \(goal.currentIteration)/\(goal.maxIterations)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            OrbitSettingsStatusBadge(
                text: goalStatusLabel(goal.status),
                tone: goalStatusTone(goal.status)
            )
            if goal.status == .running || goal.status == .verifying {
                Button(OrbitL10n.tr("Pause")) {
                    Task { @MainActor in
                        await store.controlGoalRun(hostId: hostId, goalId: goal.goalId, action: .pause)
                    }
                }
                .controlSize(.small)
            } else if goal.status == .paused {
                Button(OrbitL10n.tr("Resume")) {
                    Task { @MainActor in
                        await store.controlGoalRun(hostId: hostId, goalId: goal.goalId, action: .resume)
                    }
                }
                .controlSize(.small)
            }
        }
    }

    private func monitorWatchRow(monitor: FfiMonitorWatchRecord) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(monitor.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                Text("Monitor · \(monitorKindSummary(monitor.kind)) · \(monitor.matchCount) matches")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            OrbitSettingsStatusBadge(
                text: monitorStatusLabel(monitor.status),
                tone: monitorStatusTone(monitor.status)
            )
        }
    }

    private func overviewStatTile(label: String, active: Int, total: Int) -> some View {
        OrbitMacSurfaceCard(cornerRadius: 9) {
            VStack(alignment: .leading, spacing: 3) {
                Text(label)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(1)
                Text("\(active)/\(total)")
                    .font(.system(size: 15, weight: .semibold, design: .monospaced))
                    .foregroundStyle(active > 0 ? palette.fgPrimary : palette.fgSecondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
    }

    private func goalStatusLabel(_ s: FfiGoalStatus) -> String {
        switch s {
        case .running: return OrbitL10n.tr("Running")
        case .verifying: return OrbitL10n.tr("Verifying")
        case .paused: return OrbitL10n.tr("Paused")
        case .succeeded: return OrbitL10n.tr("Completed")
        case .failed: return OrbitL10n.tr("Failed")
        case .canceled: return OrbitL10n.tr("Canceled")
        }
    }

    private func goalStatusTone(_ s: FfiGoalStatus) -> OrbitSettingsBadgeTone {
        switch s {
        case .running, .verifying: return .info
        case .paused: return .warning
        case .succeeded: return .success
        case .failed: return .danger
        case .canceled: return .neutral
        }
    }

    private func monitorKindSummary(_ kind: FfiMonitorKind) -> String {
        switch kind {
        case let .commandStream(command, _, _):
            return command
        case let .logFileTail(path, _):
            return OrbitPathLogic.compactPath(path)
        case let .httpHealth(url, expectStatus, _):
            return "\(url) (\(expectStatus))"
        }
    }

    private func monitorStatusLabel(_ s: FfiMonitorStatus) -> String {
        switch s {
        case .active: return OrbitL10n.tr("Active")
        case .paused: return OrbitL10n.tr("Paused")
        case .triggered: return OrbitL10n.tr("Triggered")
        case .stopped: return OrbitL10n.tr("Stopped")
        case .error: return OrbitL10n.tr("Error")
        }
    }

    private func monitorStatusTone(_ s: FfiMonitorStatus) -> OrbitSettingsBadgeTone {
        switch s {
        case .active: return .success
        case .triggered: return .info
        case .paused: return .warning
        case .stopped: return .neutral
        case .error: return .danger
        }
    }

    private func workflowStatusLabel(_ s: FfiWorkflowRunStatus) -> String {
        switch s {
        case .pending: return OrbitL10n.tr("Pending")
        case .running: return OrbitL10n.tr("Running")
        case .succeeded: return OrbitL10n.tr("Succeeded")
        case .partialFailure: return OrbitL10n.tr("Partial")
        case .failed: return OrbitL10n.tr("Failed")
        case .canceled: return OrbitL10n.tr("Canceled")
        }
    }

    private func workflowStatusTone(_ s: FfiWorkflowRunStatus) -> OrbitSettingsBadgeTone {
        switch s {
        case .running, .pending: return .info
        case .succeeded: return .success
        case .partialFailure: return .warning
        case .failed: return .danger
        case .canceled: return .neutral
        }
    }

    private func loadEventTriggers(hostId: String) async {
        let capturedHostId = hostId
        guard let desktop = store.session?.desktop else { return }
        isLoadingTriggers = true
        errorMessage = nil
        eventTriggers = []
        defer {
            if isCurrentHost(capturedHostId) {
                isLoadingTriggers = false
            }
        }
        do {
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.listEventTriggersJson(hostId: capturedHostId)
            }
            guard !Task.isCancelled, isCurrentHost(capturedHostId) else { return }
            if let data = raw.data(using: .utf8) {
                let snap = try JSONDecoder().decode(WireEventTriggersSnapshot.self, from: data)
                eventTriggers = snap.triggers
            }
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
            errorMessage = error.localizedDescription
        }
    }
}
