import SwiftUI
import UIKit

// MARK: - Automations Filter, Route & Quick-Start Models (H-48, H-49, H-50)

private enum OrbitAutomationFilter: String, CaseIterable, Identifiable {
    case all
    case schedules
    case goals
    case timers
    case monitors
    case workflows

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return OrbitL10n.tr("All")
        case .schedules: return OrbitL10n.tr("Schedules")
        case .goals: return OrbitL10n.tr("Goals")
        case .timers: return OrbitL10n.tr("Timers")
        case .monitors: return OrbitL10n.tr("Monitors")
        case .workflows: return OrbitL10n.tr("Workflows")
        }
    }

    var createKind: OrbitAutomationCreateKind {
        switch self {
        case .all, .schedules: return .schedules
        case .goals: return .goals
        case .timers: return .timers
        case .monitors: return .monitors
        case .workflows: return .workflows
        }
    }
}

private enum OrbitAutomationCreateKind: String, CaseIterable, Identifiable, Hashable {
    case schedules
    case goals
    case timers
    case monitors
    case workflows

    var id: String { rawValue }

    var label: String {
        switch self {
        case .schedules: return OrbitL10n.tr("Schedules")
        case .goals: return OrbitL10n.tr("Goals")
        case .timers: return OrbitL10n.tr("Timers")
        case .monitors: return OrbitL10n.tr("Monitors")
        case .workflows: return OrbitL10n.tr("Workflows")
        }
    }

    var systemImage: String {
        switch self {
        case .schedules: return "clock.arrow.circlepath"
        case .goals: return "target"
        case .timers: return "timer"
        case .monitors: return "waveform.path.ecg"
        case .workflows: return "square.3.layers.3d"
        }
    }
}

private enum OrbitAutomationRoute: Hashable {
    case scheduleDetail(String)
    case editSchedule(String)
    case goalDetail(String)
    case timerDetail(String)
    case monitorDetail(String)
    case workflowDetail(String)
    case create(kind: OrbitAutomationCreateKind, presetName: String?, presetCron: String?, presetPrompt: String?)
}

private struct OrbitAutomationTemplate: Identifiable {
    let id: String
    let icon: String
    let cron: String
    let cadenceLabel: String
    let title: String
    let description: String
    let prompt: String
}

private enum OrbitAutomationTemplates {
    static var all: [OrbitAutomationTemplate] {
        [
            OrbitAutomationTemplate(
                id: "morning-brief",
                icon: "sunrise",
                cron: "0 9 * * 1-5",
                cadenceLabel: OrbitL10n.tr("Weekdays 09:00"),
                title: OrbitL10n.tr("Weekday Morning Brief"),
                description: OrbitL10n.tr("Summarize overnight commits, open PRs, and failing checks."),
                prompt: "Review git commits from the last 24 hours, summarize key changes, and highlight any failing checks or TODOs."
            ),
            OrbitAutomationTemplate(
                id: "diff-audit",
                icon: "arrow.left.arrow.right",
                cron: "0 * * * *",
                cadenceLabel: OrbitL10n.tr("Hourly"),
                title: OrbitL10n.tr("Hourly Diff Audit"),
                description: OrbitL10n.tr("Scan working tree changes for regressions or unintended secrets."),
                prompt: "Inspect current git status and diff, check for accidental secrets, lint issues, or regressions, and post a brief summary."
            ),
            OrbitAutomationTemplate(
                id: "quality-gate",
                icon: "checkmark.shield",
                cron: "0 9 * * *",
                cadenceLabel: OrbitL10n.tr("Daily 09:00"),
                title: OrbitL10n.tr("Daily Quality Gate"),
                description: OrbitL10n.tr("Run tests and static checks, reporting any newly introduced failures."),
                prompt: "Run the project test suite and linter, then report any newly introduced failures with concrete root causes."
            )
        ]
    }
}

private enum OrbitAutomationActiveItem: Identifiable {
    case goal(FfiGoalRunRecord)
    case monitor(FfiMonitorWatchRecord)
    case workflow(FfiWorkflowRunRecord)
    case timer(FfiConditionalTimerRecord)

    var id: String {
        switch self {
        case .goal(let g): return "goal:\(g.goalId)"
        case .monitor(let m): return "monitor:\(m.monitorId)"
        case .workflow(let w): return "workflow:\(w.runId)"
        case .timer(let t): return "timer:\(t.timerId)"
        }
    }

    var sortTimestampMs: UInt64 {
        switch self {
        case .goal(let g): return g.updatedAtMs
        case .monitor(let m): return m.lastTriggeredAtMs ?? m.createdAtMs
        case .workflow(let w): return w.updatedAtMs
        case .timer(let t): return t.resolvedAtMs ?? t.createdAtMs
        }
    }
}

private enum OrbitAutomationFormatters {
    static func humanCron(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        switch trimmed {
        case "*/5 * * * *": return OrbitL10n.tr("Every 5 min")
        case "*/15 * * * *": return OrbitL10n.tr("Every 15 min")
        case "*/30 * * * *": return OrbitL10n.tr("Every 30 min")
        case "0 * * * *", "@hourly": return OrbitL10n.tr("Hourly")
        case "0 9 * * 1-5": return OrbitL10n.tr("Weekdays 09:00")
        case "0 9 * * *", "@daily": return OrbitL10n.tr("Daily 09:00")
        case "0 9 * * 1", "@weekly": return OrbitL10n.tr("Weekly Mon 09:00")
        default: return trimmed
        }
    }

    static func durationLabel(_ secs: UInt64) -> String {
        if secs < 60 { return "\(secs)s" }
        let mins = secs / 60
        let remSecs = secs % 60
        if mins < 60 {
            return remSecs == 0 ? "\(mins)m" : "\(mins)m \(remSecs)s"
        }
        let hours = mins / 60
        let remMins = mins % 60
        return remMins == 0 ? "\(hours)h" : "\(hours)h \(remMins)m"
    }

    static func countdownLabel(fireAtMs: UInt64, now: Date) -> String {
        let nowMs = UInt64(max(0, now.timeIntervalSince1970 * 1000))
        guard fireAtMs > nowMs else { return OrbitL10n.tr("Due now") }
        let remainingSecs = (fireAtMs - nowMs + 999) / 1000
        let hours = remainingSecs / 3600
        let mins = (remainingSecs % 3600) / 60
        let secs = remainingSecs % 60
        if hours > 0 {
            return String(format: "%llu:%02llu:%02llu", hours, mins, secs)
        }
        return String(format: "%02llu:%02llu", mins, secs)
    }

    static func isGoalActive(_ status: FfiGoalStatus) -> Bool {
        switch status {
        case .running, .verifying, .paused: return true
        case .succeeded, .failed, .canceled: return false
        }
    }

    static func isMonitorActive(_ status: FfiMonitorStatus) -> Bool {
        switch status {
        case .active, .triggered, .paused: return true
        case .stopped, .error: return false
        }
    }

    static func isWorkflowActive(_ status: FfiWorkflowRunStatus) -> Bool {
        switch status {
        case .pending, .running: return true
        case .succeeded, .partialFailure, .failed, .canceled: return false
        }
    }

    static func goalStatusLabel(_ status: FfiGoalStatus) -> String {
        switch status {
        case .running: return OrbitL10n.tr("Running")
        case .verifying: return OrbitL10n.tr("Verifying")
        case .paused: return OrbitL10n.tr("Paused")
        case .succeeded: return OrbitL10n.tr("Succeeded")
        case .failed: return OrbitL10n.tr("Failed")
        case .canceled: return OrbitL10n.tr("Canceled")
        }
    }

    static func monitorStatusLabel(_ status: FfiMonitorStatus) -> String {
        switch status {
        case .active: return OrbitL10n.tr("Active")
        case .paused: return OrbitL10n.tr("Paused")
        case .triggered: return OrbitL10n.tr("Triggered")
        case .stopped: return OrbitL10n.tr("Stopped")
        case .error: return OrbitL10n.tr("Error")
        }
    }

    static func timerStateLabel(_ state: FfiConditionalTimerState) -> String {
        switch state {
        case .armed: return OrbitL10n.tr("Armed")
        case .fired: return OrbitL10n.tr("Fired")
        case .canceledEarly: return OrbitL10n.tr("Canceled Early")
        case .canceledManual: return OrbitL10n.tr("Canceled")
        }
    }

    static func workflowStatusLabel(_ status: FfiWorkflowRunStatus) -> String {
        switch status {
        case .pending: return OrbitL10n.tr("Pending")
        case .running: return OrbitL10n.tr("Running")
        case .succeeded: return OrbitL10n.tr("Succeeded")
        case .partialFailure: return OrbitL10n.tr("Partial")
        case .failed: return OrbitL10n.tr("Failed")
        case .canceled: return OrbitL10n.tr("Canceled")
        }
    }

    static func stepStatusLabel(_ status: FfiWorkflowStepStatus) -> String {
        switch status {
        case .pending: return OrbitL10n.tr("Pending")
        case .running: return OrbitL10n.tr("Running")
        case .verifying: return OrbitL10n.tr("Verifying")
        case .succeeded: return OrbitL10n.tr("Succeeded")
        case .failed: return OrbitL10n.tr("Failed")
        case .canceled: return OrbitL10n.tr("Canceled")
        case .skipped: return OrbitL10n.tr("Skipped")
        }
    }
}

@MainActor
private func dismissAutomationsKeyboard() {
    UIApplication.shared.sendAction(
        #selector(UIResponder.resignFirstResponder),
        to: nil,
        from: nil,
        for: nil
    )
}

@MainActor
private func automationsCompactHostLabel(for hostId: String, in store: OrbitIosStore) -> String? {
    guard !hostId.isEmpty else { return nil }
    if let host = store.hosts.first(where: { $0.hostId == hostId }) {
        let label = OrbitFormatters.compactHostLabel(for: host, in: store.hosts)
        return label.isEmpty ? nil : label
    }
    if let detailHost = store.detail(forHostId: hostId)?.host {
        let label = OrbitFormatters.compactHostLabel(for: detailHost, in: store.hosts)
        return label.isEmpty ? nil : label
    }
    return nil
}

/// Restrained uppercase section heading with VoiceOver header trait and 44pt trailing action target.
private struct OrbitAutomationSectionHeader: View {
    let title: String
    var trailingTitle: String? = nil
    var trailingAction: (() -> Void)? = nil

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        HStack(spacing: OrbitSpacing.sm) {
            Text(title)
                .font(OrbitTypography.meta(.medium))
                .monospacedDigit()
                .foregroundStyle(palette.fgMuted)
                .textCase(.uppercase)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: OrbitSpacing.xs)
            if let trailingTitle, let trailingAction {
                Button(action: trailingAction) {
                    Text(trailingTitle)
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.accentSky)
                        .padding(.horizontal, OrbitSpacing.xs)
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, OrbitSpacing.xs)
        .padding(.bottom, trailingTitle == nil ? 2 : 0)
    }
}

/// Parity-5 compact host selector using `OrbitFormatters.compactHostLabel(for:in:)` with middle truncation,
/// 44pt HIG hit targets, and a native `Menu` + `Section` picker when more than 4 hosts are paired.
private struct OrbitAutomationsHostScopeBar: View {
    let hosts: [FfiHostCard]
    let selectedHostId: String
    let onSelect: (String) -> Void

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        if hosts.count > 1 {
            VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                Text(OrbitL10n.tr("Target Host"))
                    .font(OrbitTypography.meta(.medium))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.horizontal, OrbitSpacing.xs)
                    .accessibilityAddTraits(.isHeader)

                if hosts.count <= 4 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: OrbitSpacing.xs + 2) {
                            ForEach(hosts, id: \.hostId) { host in
                                let isSelected = host.hostId == selectedHostId
                                let label = OrbitFormatters.compactHostLabel(for: host, in: hosts)
                                Button {
                                    OrbitHaptics.trigger(.selection)
                                    onSelect(host.hostId)
                                } label: {
                                    HStack(spacing: 6) {
                                        Circle()
                                            .fill(palette.connectionColor(host.connectionState))
                                            .frame(width: 6, height: 6)
                                            .accessibilityHidden(true)
                                        Text(label)
                                            .font(OrbitTypography.meta(isSelected ? .semibold : .medium))
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                    .foregroundStyle(isSelected ? palette.onPrimary : palette.fgSecondary)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .frame(minHeight: 32)
                                    .background(
                                        isSelected ? palette.primary : palette.elevated,
                                        in: Capsule()
                                    )
                                    .overlay(
                                        Capsule()
                                            .strokeBorder(
                                                isSelected ? Color.clear : palette.hairline,
                                                lineWidth: 0.5
                                            )
                                    )
                                    .frame(minHeight: OrbitSpacing.hitTarget)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(label)
                                .accessibilityValue(OrbitFormatters.connectionLabel(host.connectionState))
                                .accessibilityAddTraits(isSelected ? .isSelected : [])
                            }
                        }
                    }
                } else {
                    let selectedHost = hosts.first(where: { $0.hostId == selectedHostId })
                    let selectedLabel = selectedHost.map { OrbitFormatters.compactHostLabel(for: $0, in: hosts) }
                        ?? OrbitL10n.tr("Target Host")
                    Menu {
                        Section(OrbitL10n.tr("Target Host")) {
                            ForEach(hosts, id: \.hostId) { host in
                                let isSelected = host.hostId == selectedHostId
                                let label = OrbitFormatters.compactHostLabel(for: host, in: hosts)
                                Button {
                                    OrbitHaptics.trigger(.selection)
                                    onSelect(host.hostId)
                                } label: {
                                    if isSelected {
                                        Label(label, systemImage: "checkmark")
                                    } else {
                                        Text(label)
                                    }
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: OrbitSpacing.sm) {
                            if let selectedHost {
                                Circle()
                                    .fill(palette.connectionColor(selectedHost.connectionState))
                                    .frame(width: 7, height: 7)
                                    .accessibilityHidden(true)
                            }
                            Text(selectedLabel)
                                .font(OrbitTypography.subhead(.medium))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: OrbitSpacing.xs)
                            if let selectedHost {
                                Text(OrbitFormatters.compactTopBarConnectionLabel(for: selectedHost))
                                    .font(OrbitTypography.meta(.regular))
                                    .foregroundStyle(palette.fgMuted)
                                    .lineLimit(1)
                            }
                            Image(systemName: "chevron.up.chevron.down")
                                .font(OrbitTypography.iconMicro)
                                .foregroundStyle(palette.fgMuted)
                                .accessibilityHidden(true)
                        }
                        .padding(.horizontal, OrbitSpacing.md)
                        .padding(.vertical, 10)
                        .frame(minHeight: OrbitSpacing.hitTarget)
                        .orbitGroupedInsetCard(cornerRadius: 12)
                        .contentShape(Rectangle())
                    }
                    .accessibilityLabel(OrbitL10n.tr("Switch host"))
                    .accessibilityValue(selectedLabel)
                }
            }
        }
    }
}

/// Bounded countdown entries anchored to `fireAtDate` that emit one final `"Due now"` tick and then stop permanently.
private struct OrbitBoundedCountdownEntries: Sequence, IteratorProtocol, Sendable {
    private var initialDate: Date?
    private var nextAlignedDate: Date?
    private let fireAtDate: Date
    private let step: TimeInterval
    private var emittedTerminal = false

    init(startDate: Date, fireAtDate: Date, step: TimeInterval) {
        self.fireAtDate = fireAtDate
        self.step = Swift.max(1.0, step)
        if startDate >= fireAtDate {
            self.initialDate = startDate
            self.nextAlignedDate = nil
            self.emittedTerminal = true
        } else {
            self.initialDate = startDate
            let remaining = fireAtDate.timeIntervalSince(startDate)
            let stepsLeft = floor(remaining / self.step)
            let candidate = fireAtDate.addingTimeInterval(-stepsLeft * self.step)
            if candidate > startDate.addingTimeInterval(0.05) && candidate < fireAtDate {
                self.nextAlignedDate = candidate
            } else {
                let following = candidate.addingTimeInterval(self.step)
                self.nextAlignedDate = following < fireAtDate ? following : nil
            }
        }
    }

    mutating func next() -> Date? {
        if let first = initialDate {
            initialDate = nil
            return first
        }
        if let current = nextAlignedDate {
            let candidate = current.addingTimeInterval(step)
            nextAlignedDate = candidate < fireAtDate ? candidate : nil
            return current
        }
        if !emittedTerminal {
            emittedTerminal = true
            return fireAtDate
        }
        return nil
    }
}

private struct OrbitBoundedCountdownSchedule: TimelineSchedule, Sendable {
    let fireAtDate: Date

    func entries(from startDate: Date, mode: TimelineScheduleMode) -> OrbitBoundedCountdownEntries {
        let step: TimeInterval = (mode == .lowFrequency) ? 60.0 : 1.0
        return OrbitBoundedCountdownEntries(startDate: startDate, fireAtDate: fireAtDate, step: step)
    }
}

/// Isolated leaf countdown view anchored to `fireAtMs` that pauses off-screen/background/covered routes
/// and detaches immediately once expired.
private struct OrbitTimerCountdownText: View {
    let fireAtMs: UInt64
    let font: Font
    let color: Color
    var isPaused: Bool = false

    @Environment(\.scenePhase) private var scenePhase
    @State private var isVisible = false

    private var fireAtDate: Date {
        Date(timeIntervalSince1970: Double(fireAtMs) / 1000.0)
    }

    var body: some View {
        let targetDate = fireAtDate
        let now = Date()
        let shouldTick = isVisible && !isPaused && scenePhase == .active && targetDate > now

        Group {
            if shouldTick {
                TimelineView(OrbitBoundedCountdownSchedule(fireAtDate: targetDate)) { context in
                    Text(OrbitAutomationFormatters.countdownLabel(fireAtMs: fireAtMs, now: context.date))
                        .font(font)
                        .foregroundStyle(color)
                        .monospacedDigit()
                }
            } else {
                Text(OrbitAutomationFormatters.countdownLabel(fireAtMs: fireAtMs, now: now))
                    .font(font)
                    .foregroundStyle(color)
                    .monospacedDigit()
            }
        }
        .onAppear { isVisible = true }
        .onDisappear { isVisible = false }
    }
}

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
        .onChange(of: activeFilter) { _ in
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
                .onChange(of: sched.status) { confirmed in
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

// MARK: - In-Page Detail: Schedule Detail + Run History + Edit + Delete

private struct OrbitScheduleDetailPage: View {
    @ObservedObject var store: OrbitIosStore
    let hostId: String
    let scheduleId: String
    let onEdit: () -> Void
    let onDeleted: () -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var runs: [FfiScheduleRunRecord] = []
    @State private var isLoadingRuns = true
    @State private var runsVerified = false
    @State private var runsError: String?
    @State private var runsGeneration: UInt64 = 0
    @State private var confirmDelete = false
    @State private var pendingActive: Bool? = nil

    private var schedule: FfiScheduleSpec? {
        store.detail(forHostId: hostId)?.schedules.first(where: { $0.scheduleId == scheduleId })
    }

    var body: some View {
        let compactHost = store.hosts.count > 1 ? automationsCompactHostLabel(for: hostId, in: store) : nil
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: OrbitSpacing.xl) {
                if let sched = schedule {
                    // Status & Toggle Card
                    VStack(spacing: 0) {
                        HStack(spacing: OrbitSpacing.md) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(sched.name)
                                    .font(OrbitTypography.body(.semibold))
                                    .foregroundStyle(palette.fgPrimary)
                                Text(OrbitAutomationFormatters.humanCron(sched.cronExpr))
                                    .font(OrbitTypography.meta(.regular))
                                    .monospacedDigit()
                                    .foregroundStyle(palette.fgMuted)
                            }
                            Spacer(minLength: 8)
                            if sched.status != .completed {
                                Toggle(OrbitL10n.fmt("Enable schedule %@", sched.name), isOn: Binding(
                                    get: { pendingActive ?? (sched.status == .active) },
                                    set: { next in toggleActive(sched, active: next) }
                                ))
                                .labelsHidden()
                                .tint(palette.direct)
                                .onChange(of: sched.status) { confirmed in
                                    if pendingActive == (confirmed == .active) {
                                        pendingActive = nil
                                    }
                                }
                            } else {
                                Text(OrbitL10n.tr("Completed"))
                                    .font(OrbitTypography.meta(.semibold))
                                    .foregroundStyle(palette.fgSecondary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(palette.subtleFill, in: Capsule())
                            }
                        }
                        .padding(.horizontal, OrbitSpacing.lg)
                        .padding(.vertical, 14)
                    }
                    .orbitGroupedInsetCard()

                    // Actions Card
                    HStack(spacing: OrbitSpacing.sm) {
                        Button {
                            runNow(sched)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "play.fill")
                                    .font(OrbitTypography.iconMicro)
                                    .accessibilityHidden(true)
                                Text(OrbitL10n.tr("Run Now"))
                                    .font(OrbitTypography.subhead(.semibold))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(palette.onPrimary)
                            .padding(.vertical, 10)
                            .frame(maxWidth: .infinity, minHeight: 40)
                            .background(palette.primary, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                            .frame(minHeight: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Button {
                            OrbitHaptics.trigger(.selection)
                            onEdit()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "pencil")
                                    .font(OrbitTypography.iconMicro)
                                    .accessibilityHidden(true)
                                Text(OrbitL10n.tr("Edit"))
                                    .font(OrbitTypography.subhead(.semibold))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(palette.fgPrimary)
                            .padding(.vertical, 10)
                            .frame(maxWidth: .infinity, minHeight: 40)
                            .background(palette.elevated, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .strokeBorder(palette.hairline, lineWidth: 0.5)
                            )
                            .frame(minHeight: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }

                    // Configuration Details
                    VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                        OrbitAutomationSectionHeader(title: OrbitL10n.tr("Schedule Details"))
                        VStack(spacing: 0) {
                            if let compactHost {
                                detailRow(OrbitL10n.tr("Host"), value: compactHost, truncateMiddle: true)
                                OrbitHairline().padding(.leading, OrbitSpacing.lg)
                            }
                            detailRow(OrbitL10n.tr("Cron"), value: sched.cronExpr, monospaced: true)
                            if let tz = sched.timezone, !tz.isEmpty {
                                OrbitHairline().padding(.leading, OrbitSpacing.lg)
                                detailRow(OrbitL10n.tr("Timezone"), value: tz)
                            }
                            if let cwd = sched.cwd, !cwd.isEmpty {
                                OrbitHairline().padding(.leading, OrbitSpacing.lg)
                                detailRow(OrbitL10n.tr("Directory"), value: cwd, monospaced: true, truncateMiddle: true)
                            }
                            OrbitHairline().padding(.leading, OrbitSpacing.lg)
                            let runsValue = sched.maxRuns.map { "\(sched.runCount) / \($0)" } ?? "\(sched.runCount)"
                            detailRow(OrbitL10n.tr("Runs"), value: runsValue)
                            if let nextRun = sched.nextRunAtRfc3339, !nextRun.isEmpty {
                                OrbitHairline().padding(.leading, OrbitSpacing.lg)
                                detailRow(OrbitL10n.tr("Next Run"), value: nextRun)
                            }
                            if let lastRun = sched.lastRunAtRfc3339, !lastRun.isEmpty {
                                OrbitHairline().padding(.leading, OrbitSpacing.lg)
                                detailRow(OrbitL10n.tr("Last Run"), value: lastRun)
                            }
                        }
                        .orbitGroupedInsetCard()
                    }

                    // Prompt Card
                    VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                        OrbitAutomationSectionHeader(title: OrbitL10n.tr("Prompt"))
                        Text(sched.prompt)
                            .font(OrbitTypography.subhead(.regular))
                            .foregroundStyle(palette.fgPrimary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(OrbitSpacing.lg)
                            .orbitGroupedInsetCard()
                    }

                    // Run History Card
                    VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                        OrbitAutomationSectionHeader(title: OrbitL10n.tr("Run History"))
                        if isLoadingRuns {
                            OrbitSettingsLoadingCard(message: OrbitL10n.tr("Loading run history…"))
                        } else if let error = runsError {
                            OrbitSettingsErrorCard(message: error)
                            Button {
                                OrbitHaptics.trigger(.selection)
                                Task { await reloadRuns() }
                            } label: {
                                Text(OrbitL10n.tr("Retry"))
                                    .font(OrbitTypography.subhead(.semibold))
                                    .foregroundStyle(palette.accentSky)
                                    .padding(.horizontal, OrbitSpacing.md)
                                    .frame(minHeight: OrbitSpacing.hitTarget)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        } else if runsVerified && runs.isEmpty {
                            OrbitSettingsEmptyCard(
                                icon: "clock",
                                title: OrbitL10n.tr("No runs recorded yet"),
                                subtitle: OrbitL10n.tr("Trigger Run Now or wait for the next scheduled execution.")
                            )
                        }
                        if !runs.isEmpty {
                            LazyVStack(spacing: 0) {
                                ForEach(Array(runs.enumerated()), id: \.element.runId) { idx, run in
                                    if idx > 0 { OrbitHairline().padding(.leading, OrbitSpacing.lg) }
                                    runRow(run)
                                }
                            }
                            .orbitGroupedInsetCard()
                        }
                    }

                    // Delete Destructive Card
                    VStack(spacing: 0) {
                        Button {
                            OrbitHaptics.trigger(.warning)
                            confirmDelete = true
                        } label: {
                            Text(OrbitL10n.tr("Delete Schedule"))
                                .font(OrbitTypography.subhead(.semibold))
                                .foregroundStyle(palette.danger)
                                .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                                .padding(.vertical, 11)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    .orbitGroupedInsetCard()
                } else {
                    OrbitSettingsEmptyCard(
                        icon: "clock.arrow.circlepath",
                        title: OrbitL10n.tr("Schedule not found"),
                        subtitle: OrbitL10n.tr("This schedule may have been removed on the host.")
                    )
                }
            }
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(.top, OrbitSpacing.md)
            .padding(.bottom, OrbitSpacing.xxl)
        }
        .orbitSoftScrollEdgeEffect()
        .background(palette.groupedCanvas.ignoresSafeArea())
        .navigationTitle(OrbitL10n.tr("Schedule"))
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            await OrbitSettingsRefreshHelper.settle {
                store.reloadHostDetail(hostId)
                await reloadRuns()
            }
        }
        .task(id: "\(hostId)-\(scheduleId)-\(store.hostSelectionEpoch)") {
            runs = []
            pendingActive = nil
            await reloadRuns()
        }
        .onChange(of: schedule?.runCount) { _ in
            guard !isLoadingRuns else { return }
            Task { await reloadRuns() }
        }
        .onDisappear {
            runsGeneration &+= 1
        }
        .confirmationDialog(
            OrbitL10n.tr("Delete schedule?"),
            isPresented: $confirmDelete,
            titleVisibility: .visible
        ) {
            Button(OrbitL10n.tr("Delete Schedule"), role: .destructive) {
                deleteSchedule()
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {}
        }
    }

    private func detailRow(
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

    private func runRow(_ run: FfiScheduleRunRecord) -> some View {
        let (label, tone): (String, Color) = {
            switch run.status {
            case .running: return (OrbitL10n.tr("Running"), palette.accentSky)
            case .succeeded: return (OrbitL10n.tr("Succeeded"), palette.direct)
            case .failed: return (OrbitL10n.tr("Failed"), palette.danger)
            case .skipped: return (OrbitL10n.tr("Skipped"), palette.warning)
            }
        }()
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Circle()
                    .fill(tone)
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                Text(label)
                    .font(OrbitTypography.subhead(.medium))
                    .foregroundStyle(palette.fgPrimary)
                Spacer(minLength: 4)
                Text(run.startedAtRfc3339)
                    .font(OrbitTypography.meta(.regular))
                    .monospacedDigit()
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(1)
            }
            if let summary = run.summary, !summary.isEmpty {
                Text(summary)
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgSecondary)
                    .lineLimit(3)
            }
            if let err = run.error, !err.isEmpty {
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

    private func reloadRuns() async {
        runsGeneration &+= 1
        let generation = runsGeneration
        let targetSchedule = scheduleId
        guard let scope = store.captureHostScope(hostId: hostId) else {
            isLoadingRuns = false
            runsError = OrbitL10n.tr("No host connected")
            return
        }
        isLoadingRuns = true
        runsError = nil
        runsVerified = false
        defer {
            if runsGeneration == generation {
                isLoadingRuns = false
            }
        }

        let outcome = await store.fetchScheduleRunsConfirmed(hostId: scope.hostId, scheduleId: targetSchedule, limit: 20)
        guard !Task.isCancelled, generation == runsGeneration, store.isScopeCurrent(scope) else { return }

        switch outcome {
        case let .success(confirmedRuns):
            runs = confirmedRuns
            runsVerified = true
            runsError = nil
        case let .failure(error):
            runsError = error
        case .stale:
            return
        }
    }

    private func toggleActive(_ sched: FfiScheduleSpec, active: Bool) {
        pendingActive = active
        OrbitHaptics.trigger(.selection)
        Task {
            let outcome = await store.runScopedCoreRpc(hostId: hostId) { core, hid in
                if active {
                    core.resumeSchedule(hostId: hid, scheduleId: sched.scheduleId)
                } else {
                    core.pauseSchedule(hostId: hid, scheduleId: sched.scheduleId)
                }
            }
            switch outcome {
            case .success:
                store.reloadHostDetail(hostId)
                store.showToast(
                    active
                        ? OrbitL10n.fmt("Resumed %@", sched.name)
                        : OrbitL10n.fmt("Paused %@", sched.name)
                )
            case .stale:
                pendingActive = nil
            case .failure(let msg):
                pendingActive = nil
                store.showToast(msg)
            }
        }
    }

    private func runNow(_ sched: FfiScheduleSpec) {
        OrbitHaptics.trigger(.action)
        let targetSchedule = sched.scheduleId
        Task {
            let outcome = await store.runScopedCoreRpc(hostId: hostId) { core, hid in
                core.runScheduleOnce(hostId: hid, scheduleId: targetSchedule)
            }
            switch outcome {
            case .success:
                store.showToast(OrbitL10n.tr("Automation run queued"))
                await reloadRuns()
            case .stale:
                break
            case .failure(let msg):
                store.showToast(msg)
            }
        }
    }

    private func deleteSchedule() {
        Task {
            let outcome = await store.runScopedCoreRpc(hostId: hostId) { core, hid in
                core.deleteSchedule(hostId: hid, scheduleId: scheduleId)
            }
            switch outcome {
            case .success:
                OrbitHaptics.trigger(.action)
                store.reloadHostDetail(hostId)
                store.showToast(OrbitL10n.tr("Schedule deleted"))
                onDeleted()
            case .stale:
                break
            case .failure(let msg):
                store.showToast(msg)
            }
        }
    }
}

// MARK: - In-Page Edit Schedule (Backed by Wave 0 store.updateSchedule)

private struct OrbitEditSchedulePage: View {
    @ObservedObject var store: OrbitIosStore
    let hostId: String
    let scheduleId: String
    let onSaved: () -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var name = ""
    @State private var cronExpr = ""
    @State private var timezone = ""
    @State private var prompt = ""
    @State private var maxRunsText = ""
    @State private var archiveOnFinish = false
    @State private var isSubmitting = false
    @State private var hasHydrated = false

    private var cronValidationError: String? {
        OrbitCronLogic.validate(cronExpr)
    }

    private var canSubmit: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && cronValidationError == nil
            && !isSubmitting
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: OrbitSpacing.xl) {
                VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                    OrbitAutomationSectionHeader(title: OrbitL10n.tr("Identity & Cadence"))
                    VStack(spacing: 0) {
                        fieldRow(label: OrbitL10n.tr("Name")) {
                            TextField(OrbitL10n.tr("Schedule name"), text: $name)
                                .font(OrbitTypography.subhead(.regular))
                        }
                        OrbitHairline().padding(.leading, OrbitSpacing.lg)
                        fieldRow(label: OrbitL10n.tr("Cron Expression")) {
                            TextField(OrbitL10n.tr("0 9 * * 1-5"), text: $cronExpr)
                                .font(OrbitTypography.code())
                                .monospacedDigit()
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                        if let err = cronValidationError {
                            Text(err)
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.danger)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, OrbitSpacing.lg)
                                .padding(.bottom, 10)
                        }
                        OrbitHairline().padding(.leading, OrbitSpacing.lg)
                        fieldRow(label: OrbitL10n.tr("Timezone")) {
                            TextField(TimeZone.current.identifier, text: $timezone)
                                .font(OrbitTypography.subhead(.regular))
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                        OrbitHairline().padding(.leading, OrbitSpacing.lg)
                        fieldRow(label: OrbitL10n.tr("Max Runs (optional)")) {
                            TextField(OrbitL10n.tr("Unlimited"), text: $maxRunsText)
                                .font(OrbitTypography.subhead(.regular))
                                .monospacedDigit()
                                .keyboardType(.numberPad)
                        }
                        OrbitHairline().padding(.leading, OrbitSpacing.lg)
                        Toggle(isOn: $archiveOnFinish) {
                            Text(OrbitL10n.tr("Archive session after run"))
                                .font(OrbitTypography.subhead(.medium))
                                .foregroundStyle(palette.fgPrimary)
                        }
                        .tint(palette.direct)
                        .padding(.horizontal, OrbitSpacing.lg)
                        .padding(.vertical, 11)
                        .frame(minHeight: OrbitSpacing.hitTarget)
                    }
                    .orbitGroupedInsetCard()
                }

                VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                    OrbitAutomationSectionHeader(title: OrbitL10n.tr("Prompt"))
                    TextEditor(text: $prompt)
                        .font(OrbitTypography.subhead(.regular))
                        .foregroundStyle(palette.fgPrimary)
                        .scrollContentBackground(.hidden)
                        .frame(minHeight: 120)
                        .padding(OrbitSpacing.md)
                        .orbitGroupedInsetCard()
                }

                Button {
                    dismissAutomationsKeyboard()
                    Task { await saveChanges() }
                } label: {
                    HStack(spacing: 8) {
                        if isSubmitting {
                            OrbitSpinnerRingView(color: palette.onPrimary, size: 14)
                        }
                        Text(OrbitL10n.tr("Save Changes"))
                            .font(OrbitTypography.subhead(.semibold))
                    }
                    .foregroundStyle(canSubmit ? palette.onPrimary : palette.fgMuted)
                    .padding(.vertical, 11)
                    .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                    .background(
                        canSubmit ? palette.primary : palette.subtleFill,
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!canSubmit)
            }
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(.top, OrbitSpacing.md)
            .padding(.bottom, OrbitSpacing.xxl)
        }
        .scrollDismissesKeyboard(.interactively)
        .orbitSoftScrollEdgeEffect()
        .background(palette.groupedCanvas.ignoresSafeArea())
        .navigationTitle(OrbitL10n.tr("Edit Schedule"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button(OrbitL10n.tr("Done")) {
                    dismissAutomationsKeyboard()
                }
                .font(OrbitTypography.subhead(.semibold))
                .foregroundStyle(palette.primary)
            }
        }
        .onAppear {
            guard !hasHydrated else { return }
            if let sched = store.detail(forHostId: hostId)?.schedules.first(where: { $0.scheduleId == scheduleId }) {
                name = sched.name
                cronExpr = sched.cronExpr
                timezone = sched.timezone ?? TimeZone.current.identifier
                prompt = sched.prompt
                maxRunsText = sched.maxRuns.map(String.init) ?? ""
                archiveOnFinish = sched.archiveOnFinish
                hasHydrated = true
            }
        }
    }

    private func fieldRow<Content: View>(label: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(OrbitTypography.meta(.medium))
                .foregroundStyle(palette.fgMuted)
            content()
                .foregroundStyle(palette.fgPrimary)
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.vertical, 10)
    }

    private func saveChanges() async {
        guard canSubmit else { return }
        isSubmitting = true
        let cleanMaxRuns = UInt32(maxRunsText.trimmingCharacters(in: .whitespacesAndNewlines))
        let cleanTz = timezone.trimmingCharacters(in: .whitespacesAndNewlines)
        let outcome = await store.updateSchedule(
            hostId: hostId,
            scheduleId: scheduleId,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            cronExpr: cronExpr.trimmingCharacters(in: .whitespacesAndNewlines),
            timezone: cleanTz.isEmpty ? nil : cleanTz,
            prompt: prompt.trimmingCharacters(in: .whitespacesAndNewlines),
            maxRuns: cleanMaxRuns,
            archiveOnFinish: archiveOnFinish
        )
        isSubmitting = false
        switch outcome {
        case .success:
            OrbitHaptics.trigger(.success)
            store.reloadHostDetail(hostId)
            store.showToast(OrbitL10n.tr("Schedule updated"))
            onSaved()
        case .stale:
            break
        case .failure(let msg):
            store.showToast(msg)
        }
    }
}

// MARK: - In-Page Detail: Goal

private struct OrbitGoalDetailPage: View {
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
            store.showToast(msg)
        }
    }
}

// MARK: - In-Page Detail: Conditional Timer

private struct OrbitTimerDetailPage: View {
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
            store.showToast(msg)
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
            store.showToast(msg)
        }
    }
}

// MARK: - In-Page Detail: Monitor Watch

private struct OrbitMonitorDetailPage: View {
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
            store.showToast(msg)
        }
    }
}

// MARK: - In-Page Detail: Workflow Run

private struct OrbitWorkflowDetailPage: View {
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
            store.showToast(msg)
        }
    }
}

// MARK: - In-Page Create Automation (5 Automation Types: Schedule, Goal, Timer, Monitor, Workflow)

private struct OrbitWorkflowStepDraft: Identifiable {
    let id = UUID()
    var name: String
    var prompt: String
    var isolatedWorktree: Bool
    var dependsOnPrevious: Bool
}

private enum OrbitMonitorKindChoice: String, CaseIterable, Identifiable {
    case logFile
    case command
    case http

    var id: String { rawValue }
    var label: String {
        switch self {
        case .logFile: return OrbitL10n.tr("Log File")
        case .command: return OrbitL10n.tr("Command")
        case .http: return OrbitL10n.tr("HTTP")
        }
    }
}

private enum OrbitTimerConditionChoice: String, CaseIterable, Identifiable {
    case never
    case anyMessage
    case allSubagentsSettled
    case allPeersSettled
    case fileChanged

    var id: String { rawValue }
    var label: String {
        switch self {
        case .never: return OrbitL10n.tr("None (always fire)")
        case .anyMessage: return OrbitL10n.tr("Any incoming message")
        case .allSubagentsSettled: return OrbitL10n.tr("All subagents settled")
        case .allPeersSettled: return OrbitL10n.tr("All peers settled")
        case .fileChanged: return OrbitL10n.tr("File changed")
        }
    }
}

private struct OrbitCreateAutomationPage: View {
    @ObservedObject var store: OrbitIosStore
    let hostId: String
    let initialKind: OrbitAutomationCreateKind
    let presetName: String?
    let presetCron: String?
    let presetPrompt: String?
    let onCreatedGoal: (FfiGoalRunRecord) -> Void
    let onCreatedMonitor: (FfiMonitorWatchRecord) -> Void
    let onCreatedTimer: (FfiConditionalTimerRecord) -> Void
    let onCreatedWorkflow: (FfiWorkflowRunRecord) -> Void
    let onCreatedSchedule: () -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var selectedKind: OrbitAutomationCreateKind = .schedules
    @State private var isSubmitting = false
    @State private var hasHydrated = false

    // Schedule fields
    @State private var schedName = ""
    @State private var schedCron = "0 9 * * 1-5"
    @State private var schedCwd = ""
    @State private var schedPrompt = ""
    @State private var schedProvider: FfiProviderKind = .antigravity
    @State private var schedMode: FfiSessionMode = .auto
    @State private var schedWorktree = false
    @State private var schedArchiveOnFinish = false

    // Goal fields
    @State private var goalObjective = ""
    @State private var goalCriteriaText = ""
    @State private var goalVerifyCmd = ""
    @State private var goalMaxIterations = 10
    @State private var goalDurationMins = 30

    // Timer fields
    @State private var timerMinutes = 15
    @State private var timerPrompt = ""
    @State private var timerCondition: OrbitTimerConditionChoice = .anyMessage
    @State private var timerFilePath = ""

    // Monitor fields
    @State private var monName = ""
    @State private var monKind: OrbitMonitorKindChoice = .logFile
    @State private var monLogPath = ""
    @State private var monPattern = "ERROR|FATAL"
    @State private var monCommand = ""
    @State private var monArgs = ""
    @State private var monUrl = "https://"
    @State private var monExpectStatus = "200"
    @State private var monIntervalSecs = "30"
    @State private var monExpiryHours: Int = 6

    // Workflow fields
    @State private var wfName = ""
    @State private var wfCwd = ""
    @State private var wfProvider: FfiProviderKind = .antigravity
    @State private var wfMode: FfiSessionMode = .auto
    @State private var wfConcurrency = 2
    @State private var wfSteps: [OrbitWorkflowStepDraft] = [
        OrbitWorkflowStepDraft(name: OrbitL10n.tr("Analyze"), prompt: "", isolatedWorktree: false, dependsOnPrevious: false),
        OrbitWorkflowStepDraft(name: OrbitL10n.tr("Implement"), prompt: "", isolatedWorktree: true, dependsOnPrevious: true)
    ]

    private var hostCwds: [String] {
        orbitCollectHostProjectCwds(store: store, hostId: hostId)
    }

    private var availableProviders: [FfiProviderKind] {
        let live = store.detail(forHostId: hostId)?.host.availableProviders
            ?? store.hosts.first(where: { $0.hostId == hostId })?.availableProviders
            ?? []
        return live.isEmpty ? [.antigravity, .claudeCode, .codex, .pi] : live
    }

    private var targetAgentId: String? {
        if hostId == store.selectedHostId, let aid = store.selectedAgentId, !aid.isEmpty {
            return aid
        }
        return store.detail(forHostId: hostId)?.agents.first(where: { $0.archivedAtRfc3339 == nil })?.agentId
    }

    private var canSubmit: Bool {
        guard !isSubmitting, !hostId.isEmpty else { return false }
        switch selectedKind {
        case .schedules:
            return !schedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !schedPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && OrbitCronLogic.validate(schedCron) == nil
        case .goals:
            return targetAgentId != nil
                && !goalObjective.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .timers:
            let pathOk = timerCondition != .fileChanged || !timerFilePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            return targetAgentId != nil
                && timerMinutes >= 1
                && !timerPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && pathOk
        case .monitors:
            guard targetAgentId != nil, !monName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return false
            }
            switch monKind {
            case .logFile:
                return !monLogPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && !monPattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            case .command:
                return !monCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            case .http:
                return !monUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        case .workflows:
            return !wfName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && wfSteps.contains(where: { !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !$0.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        }
    }

    var body: some View {
        let compactHost = store.hosts.count > 1 ? automationsCompactHostLabel(for: hostId, in: store) : nil
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: OrbitSpacing.xl) {
                if let compactHost {
                    HStack(spacing: OrbitSpacing.xs) {
                        Text(OrbitL10n.tr("Target Host"))
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.fgMuted)
                        Text("·")
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgFaint)
                            .accessibilityHidden(true)
                        Text(compactHost)
                            .font(OrbitTypography.meta(.semibold))
                            .foregroundStyle(palette.fgSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .padding(.horizontal, OrbitSpacing.xs)
                    .accessibilityElement(children: .combine)
                }

                // 5-Kind Pill Switcher
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(OrbitAutomationCreateKind.allCases) { kind in
                            let selected = selectedKind == kind
                            Button {
                                OrbitHaptics.trigger(.selection)
                                selectedKind = kind
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: kind.systemImage)
                                        .font(OrbitTypography.iconMicro)
                                        .accessibilityHidden(true)
                                    Text(kind.label)
                                        .font(OrbitTypography.meta(selected ? .semibold : .medium))
                                        .lineLimit(1)
                                }
                                .foregroundStyle(selected ? palette.onPrimary : palette.fgSecondary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .frame(minHeight: 32)
                                .background(selected ? palette.primary : palette.elevated, in: Capsule())
                                .overlay(
                                    Capsule().strokeBorder(selected ? Color.clear : palette.hairline, lineWidth: 0.5)
                                )
                                .frame(minHeight: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                        }
                    }
                }

                switch selectedKind {
                case .schedules: scheduleForm
                case .goals: goalForm
                case .timers: timerForm
                case .monitors: monitorForm
                case .workflows: workflowForm
                }

                Button {
                    dismissAutomationsKeyboard()
                    Task { await submit() }
                } label: {
                    HStack(spacing: 8) {
                        if isSubmitting {
                            OrbitSpinnerRingView(color: palette.onPrimary, size: 14)
                        }
                        Text(submitLabel)
                            .font(OrbitTypography.subhead(.semibold))
                    }
                    .foregroundStyle(canSubmit ? palette.onPrimary : palette.fgMuted)
                    .padding(.vertical, 11)
                    .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                    .background(
                        canSubmit ? palette.primary : palette.subtleFill,
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!canSubmit)
            }
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(.top, OrbitSpacing.md)
            .padding(.bottom, OrbitSpacing.xxl)
        }
        .scrollDismissesKeyboard(.interactively)
        .orbitSoftScrollEdgeEffect()
        .background(palette.groupedCanvas.ignoresSafeArea())
        .navigationTitle(OrbitL10n.tr("New Automation"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button(OrbitL10n.tr("Done")) {
                    dismissAutomationsKeyboard()
                }
                .font(OrbitTypography.subhead(.semibold))
                .foregroundStyle(palette.primary)
            }
        }
        .onAppear {
            guard !hasHydrated else { return }
            selectedKind = initialKind
            if let presetName { schedName = presetName }
            if let presetCron { schedCron = presetCron }
            if let presetPrompt { schedPrompt = presetPrompt }
            let defaultCwd = hostCwds.first ?? "~"
            schedCwd = defaultCwd
            wfCwd = defaultCwd
            let providers = availableProviders
            let resolvedProvider = providers.contains(store.selectedProvider)
                ? store.selectedProvider
                : (providers.first ?? .antigravity)
            schedProvider = resolvedProvider
            wfProvider = resolvedProvider
            let inheritedMode = store.defaultPermissionMode
            schedMode = inheritedMode
            wfMode = inheritedMode
            hasHydrated = true
        }
    }

    private var submitLabel: String {
        switch selectedKind {
        case .schedules: return OrbitL10n.tr("Create Schedule")
        case .goals: return OrbitL10n.tr("Start Goal")
        case .timers: return OrbitL10n.tr("Arm Timer")
        case .monitors: return OrbitL10n.tr("Start Monitor")
        case .workflows: return OrbitL10n.tr("Start Workflow")
        }
    }

    // MARK: - 1. Schedule Form

    private var scheduleForm: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.lg) {
            VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                OrbitAutomationSectionHeader(title: OrbitL10n.tr("Quick Templates"))
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(OrbitAutomationTemplates.all) { tpl in
                            Button {
                                OrbitHaptics.trigger(.selection)
                                schedName = tpl.title
                                schedCron = tpl.cron
                                schedPrompt = tpl.prompt
                            } label: {
                                Text(tpl.title)
                                    .font(OrbitTypography.meta(.medium))
                                    .lineLimit(1)
                                    .foregroundStyle(palette.fgPrimary)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .frame(minHeight: 32)
                                    .background(palette.elevated, in: Capsule())
                                    .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.5))
                                    .frame(minHeight: OrbitSpacing.hitTarget)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                OrbitAutomationSectionHeader(title: OrbitL10n.tr("Schedule Configuration"))
                VStack(spacing: 0) {
                    formField(OrbitL10n.tr("Name")) {
                        TextField(OrbitL10n.tr("e.g. Morning Repo Digest"), text: $schedName)
                            .font(OrbitTypography.subhead(.regular))
                    }
                    OrbitHairline().padding(.leading, OrbitSpacing.lg)
                    formField(OrbitL10n.tr("Cron Expression")) {
                        VStack(alignment: .leading, spacing: 4) {
                            TextField(OrbitL10n.tr("0 9 * * 1-5"), text: $schedCron)
                                .font(OrbitTypography.code())
                                .monospacedDigit()
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    cronPresetChip(OrbitL10n.tr("Every 15m"), expr: "*/15 * * * *")
                                    cronPresetChip(OrbitL10n.tr("Hourly"), expr: "0 * * * *")
                                    cronPresetChip(OrbitL10n.tr("Weekdays 09:00"), expr: "0 9 * * 1-5")
                                    cronPresetChip(OrbitL10n.tr("Daily 09:00"), expr: "0 9 * * *")
                                    cronPresetChip(OrbitL10n.tr("Weekly Mon 09:00"), expr: "0 9 * * 1")
                                }
                            }
                            if let err = OrbitCronLogic.validate(schedCron) {
                                Text(err)
                                    .font(OrbitTypography.meta(.regular))
                                    .foregroundStyle(palette.danger)
                            }
                        }
                    }
                    OrbitHairline().padding(.leading, OrbitSpacing.lg)
                    formField(OrbitL10n.tr("Directory")) {
                        TextField(OrbitL10n.tr("~"), text: $schedCwd)
                            .font(OrbitTypography.code())
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    OrbitHairline().padding(.leading, OrbitSpacing.lg)
                    providerPickerRow(selection: $schedProvider)
                    OrbitHairline().padding(.leading, OrbitSpacing.lg)
                    modePickerRow(selection: $schedMode)
                    OrbitHairline().padding(.leading, OrbitSpacing.lg)
                    Toggle(isOn: $schedWorktree) {
                        Text(OrbitL10n.tr("Isolate in Git worktree"))
                            .font(OrbitTypography.subhead(.medium))
                            .foregroundStyle(palette.fgPrimary)
                    }
                    .tint(palette.direct)
                    .padding(.horizontal, OrbitSpacing.lg)
                    .padding(.vertical, 11)
                    .frame(minHeight: OrbitSpacing.hitTarget)
                    OrbitHairline().padding(.leading, OrbitSpacing.lg)
                    Toggle(isOn: $schedArchiveOnFinish) {
                        Text(OrbitL10n.tr("Archive session after run"))
                            .font(OrbitTypography.subhead(.medium))
                            .foregroundStyle(palette.fgPrimary)
                    }
                    .tint(palette.direct)
                    .padding(.horizontal, OrbitSpacing.lg)
                    .padding(.vertical, 11)
                    .frame(minHeight: OrbitSpacing.hitTarget)
                }
                .orbitGroupedInsetCard()
            }

            VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                OrbitAutomationSectionHeader(title: OrbitL10n.tr("Prompt"))
                TextEditor(text: $schedPrompt)
                    .font(OrbitTypography.subhead(.regular))
                    .foregroundStyle(palette.fgPrimary)
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 110)
                    .padding(OrbitSpacing.md)
                    .orbitGroupedInsetCard()
            }
        }
    }

    private func cronPresetChip(_ title: String, expr: String) -> some View {
        let selected = schedCron.trimmingCharacters(in: .whitespacesAndNewlines) == expr
        return Button {
            OrbitHaptics.trigger(.selection)
            schedCron = expr
        } label: {
            Text(title)
                .font(OrbitTypography.meta(selected ? .semibold : .medium))
                .monospacedDigit()
                .lineLimit(1)
                .foregroundStyle(selected ? palette.onPrimary : palette.fgSecondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .frame(minHeight: 28)
                .background(selected ? palette.primary : palette.subtleFill, in: Capsule())
                .frame(minHeight: OrbitSpacing.hitTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: - 2. Goal Form

    private var goalForm: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.lg) {
            if targetAgentId == nil {
                sessionRequiredNotice
            }

            VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                OrbitAutomationSectionHeader(title: OrbitL10n.tr("Autonomous Goal"))
                VStack(spacing: 0) {
                    formField(OrbitL10n.tr("Objective")) {
                        TextField(OrbitL10n.tr("e.g. Fix all failing unit tests"), text: $goalObjective)
                            .font(OrbitTypography.subhead(.regular))
                    }
                    OrbitHairline().padding(.leading, OrbitSpacing.lg)
                    formField(OrbitL10n.tr("Success Criteria (one per line)")) {
                        TextEditor(text: $goalCriteriaText)
                            .font(OrbitTypography.subhead(.regular))
                            .scrollContentBackground(.hidden)
                            .frame(minHeight: 72)
                    }
                    OrbitHairline().padding(.leading, OrbitSpacing.lg)
                    formField(OrbitL10n.tr("Verification Command (optional)")) {
                        TextField(OrbitL10n.tr("cargo test --workspace"), text: $goalVerifyCmd)
                            .font(OrbitTypography.code())
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    OrbitHairline().padding(.leading, OrbitSpacing.lg)
                    Stepper(value: $goalMaxIterations, in: 1...50) {
                        HStack {
                            Text(OrbitL10n.tr("Max Iterations"))
                                .font(OrbitTypography.subhead(.medium))
                                .foregroundStyle(palette.fgPrimary)
                            Spacer()
                            Text("\(goalMaxIterations)")
                                .font(OrbitTypography.subhead(.semibold))
                                .foregroundStyle(palette.fgSecondary)
                                .monospacedDigit()
                        }
                    }
                    .padding(.horizontal, OrbitSpacing.lg)
                    .padding(.vertical, 11)
                    .frame(minHeight: OrbitSpacing.hitTarget)
                    OrbitHairline().padding(.leading, OrbitSpacing.lg)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(OrbitL10n.tr("Max Duration"))
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.fgMuted)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach([15, 30, 60, 120], id: \.self) { mins in
                                    let selected = goalDurationMins == mins
                                    let label = mins >= 60 ? "\(mins / 60)h" : "\(mins)m"
                                    Button {
                                        OrbitHaptics.trigger(.selection)
                                        goalDurationMins = mins
                                    } label: {
                                        Text(label)
                                            .font(OrbitTypography.meta(selected ? .semibold : .medium))
                                            .monospacedDigit()
                                            .lineLimit(1)
                                            .foregroundStyle(selected ? palette.onPrimary : palette.fgSecondary)
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 5)
                                            .frame(minWidth: 44, minHeight: 28)
                                            .background(selected ? palette.primary : palette.subtleFill, in: Capsule())
                                            .frame(minHeight: OrbitSpacing.hitTarget)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("\(OrbitL10n.tr("Max Duration")), \(label)")
                                    .accessibilityAddTraits(selected ? .isSelected : [])
                                }
                            }
                        }
                    }
                    .padding(.horizontal, OrbitSpacing.lg)
                    .padding(.vertical, 8)
                }
                .orbitGroupedInsetCard()
            }
        }
    }

    // MARK: - 3. Timer Form

    private var timerForm: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.lg) {
            if targetAgentId == nil {
                sessionRequiredNotice
            }

            VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                OrbitAutomationSectionHeader(title: OrbitL10n.tr("Conditional Timer"))
                VStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(OrbitL10n.tr("Duration"))
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.fgMuted)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach([1, 5, 15, 30, 60], id: \.self) { mins in
                                    let selected = timerMinutes == mins
                                    let label = mins >= 60 ? "\(mins / 60)h" : "\(mins)m"
                                    Button {
                                        OrbitHaptics.trigger(.selection)
                                        timerMinutes = mins
                                    } label: {
                                        Text(label)
                                            .font(OrbitTypography.meta(selected ? .semibold : .medium))
                                            .monospacedDigit()
                                            .lineLimit(1)
                                            .foregroundStyle(selected ? palette.onPrimary : palette.fgSecondary)
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 5)
                                            .frame(minWidth: 44, minHeight: 28)
                                            .background(selected ? palette.primary : palette.subtleFill, in: Capsule())
                                            .frame(minHeight: OrbitSpacing.hitTarget)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("\(OrbitL10n.tr("Duration")), \(label)")
                                    .accessibilityAddTraits(selected ? .isSelected : [])
                                }
                            }
                        }
                    }
                    .padding(.horizontal, OrbitSpacing.lg)
                    .padding(.vertical, 8)

                    OrbitHairline().padding(.leading, OrbitSpacing.lg)

                    HStack {
                        Text(OrbitL10n.tr("Cancel Early If"))
                            .font(OrbitTypography.subhead(.medium))
                            .foregroundStyle(palette.fgPrimary)
                        Spacer(minLength: OrbitSpacing.sm)
                        Picker(OrbitL10n.tr("Cancel Early If"), selection: $timerCondition) {
                            ForEach(OrbitTimerConditionChoice.allCases) { choice in
                                Text(choice.label).tag(choice)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .tint(palette.accentSky)
                    }
                    .padding(.horizontal, OrbitSpacing.lg)
                    .padding(.vertical, 6)
                    .frame(minHeight: OrbitSpacing.hitTarget)

                    if timerCondition == .fileChanged {
                        OrbitHairline().padding(.leading, OrbitSpacing.lg)
                        formField(OrbitL10n.tr("File Path")) {
                            TextField(OrbitL10n.tr("/path/to/watched/file"), text: $timerFilePath)
                                .font(OrbitTypography.code())
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                    }
                }
                .orbitGroupedInsetCard()
            }

            VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                OrbitAutomationSectionHeader(title: OrbitL10n.tr("Wakeup Prompt"))
                TextEditor(text: $timerPrompt)
                    .font(OrbitTypography.subhead(.regular))
                    .foregroundStyle(palette.fgPrimary)
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 100)
                    .padding(OrbitSpacing.md)
                    .orbitGroupedInsetCard()
            }
        }
    }

    // MARK: - 4. Monitor Form

    private var monitorForm: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.lg) {
            if targetAgentId == nil {
                sessionRequiredNotice
            }

            VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                OrbitAutomationSectionHeader(title: OrbitL10n.tr("Monitor Watch"))
                VStack(spacing: 0) {
                    formField(OrbitL10n.tr("Name")) {
                        TextField(OrbitL10n.tr("e.g. Production Error Log"), text: $monName)
                            .font(OrbitTypography.subhead(.regular))
                    }
                    OrbitHairline().padding(.leading, OrbitSpacing.lg)
                    VStack(alignment: .leading, spacing: 8) {
                        Text(OrbitL10n.tr("Watch Type"))
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.fgMuted)
                        Picker(OrbitL10n.tr("Watch Type"), selection: $monKind) {
                            ForEach(OrbitMonitorKindChoice.allCases) { kind in
                                Text(kind.label).tag(kind)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .onChange(of: monKind) { _ in
                            OrbitHaptics.trigger(.selection)
                        }
                    }
                    .padding(.horizontal, OrbitSpacing.lg)
                    .padding(.vertical, 11)

                    OrbitHairline().padding(.leading, OrbitSpacing.lg)

                    switch monKind {
                    case .logFile:
                        formField(OrbitL10n.tr("Log File Path")) {
                            TextField(OrbitL10n.tr("/var/log/app.log"), text: $monLogPath)
                                .font(OrbitTypography.code())
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                        OrbitHairline().padding(.leading, OrbitSpacing.lg)
                        formField(OrbitL10n.tr("Match Pattern (Regex)")) {
                            TextField(OrbitL10n.tr("ERROR|FATAL"), text: $monPattern)
                                .font(OrbitTypography.code())
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                    case .command:
                        formField(OrbitL10n.tr("Command")) {
                            TextField(OrbitL10n.tr("kubectl"), text: $monCommand)
                                .font(OrbitTypography.code())
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                        OrbitHairline().padding(.leading, OrbitSpacing.lg)
                        formField(OrbitL10n.tr("Arguments (space-separated)")) {
                            TextField(OrbitL10n.tr("logs -f deploy/api"), text: $monArgs)
                                .font(OrbitTypography.code())
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                        OrbitHairline().padding(.leading, OrbitSpacing.lg)
                        formField(OrbitL10n.tr("Pattern (optional)")) {
                            TextField(OrbitL10n.tr("panic|timeout"), text: $monPattern)
                                .font(OrbitTypography.code())
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                    case .http:
                        formField(OrbitL10n.tr("URL")) {
                            TextField(OrbitL10n.tr("https://example.com/health"), text: $monUrl)
                                .font(OrbitTypography.code())
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                        OrbitHairline().padding(.leading, OrbitSpacing.lg)
                        formField(OrbitL10n.tr("Expected HTTP Status")) {
                            TextField(OrbitL10n.tr("200"), text: $monExpectStatus)
                                .font(OrbitTypography.code())
                                .monospacedDigit()
                                .keyboardType(.numberPad)
                        }
                        OrbitHairline().padding(.leading, OrbitSpacing.lg)
                        formField(OrbitL10n.tr("Poll Interval (seconds)")) {
                            TextField(OrbitL10n.tr("30"), text: $monIntervalSecs)
                                .font(OrbitTypography.code())
                                .monospacedDigit()
                                .keyboardType(.numberPad)
                        }
                    }

                    OrbitHairline().padding(.leading, OrbitSpacing.lg)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(OrbitL10n.tr("Expires After"))
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.fgMuted)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach([0, 1, 6, 24], id: \.self) { hours in
                                    let selected = monExpiryHours == hours
                                    let label = hours == 0 ? OrbitL10n.tr("Never") : "\(hours)h"
                                    Button {
                                        OrbitHaptics.trigger(.selection)
                                        monExpiryHours = hours
                                    } label: {
                                        Text(label)
                                            .font(OrbitTypography.meta(selected ? .semibold : .medium))
                                            .monospacedDigit()
                                            .lineLimit(1)
                                            .foregroundStyle(selected ? palette.onPrimary : palette.fgSecondary)
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 5)
                                            .frame(minWidth: 44, minHeight: 28)
                                            .background(selected ? palette.primary : palette.subtleFill, in: Capsule())
                                            .frame(minHeight: OrbitSpacing.hitTarget)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("\(OrbitL10n.tr("Expires After")), \(label)")
                                    .accessibilityAddTraits(selected ? .isSelected : [])
                                }
                            }
                        }
                    }
                    .padding(.horizontal, OrbitSpacing.lg)
                    .padding(.vertical, 8)
                }
                .orbitGroupedInsetCard()
            }
        }
    }

    // MARK: - 5. Workflow Form

    private func stepBinding<Value>(
        for stepId: UUID,
        _ keyPath: WritableKeyPath<OrbitWorkflowStepDraft, Value>,
        fallback: Value
    ) -> Binding<Value> {
        Binding(
            get: { wfSteps.first(where: { $0.id == stepId })?[keyPath: keyPath] ?? fallback },
            set: { newValue in
                guard let i = wfSteps.firstIndex(where: { $0.id == stepId }) else { return }
                wfSteps[i][keyPath: keyPath] = newValue
            }
        )
    }

    private var workflowForm: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.lg) {
            VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                OrbitAutomationSectionHeader(title: OrbitL10n.tr("DAG Workflow"))
                VStack(spacing: 0) {
                    formField(OrbitL10n.tr("Workflow Name")) {
                        TextField(OrbitL10n.tr("e.g. Refactor & Verify"), text: $wfName)
                            .font(OrbitTypography.subhead(.regular))
                    }
                    OrbitHairline().padding(.leading, OrbitSpacing.lg)
                    formField(OrbitL10n.tr("Workspace Directory")) {
                        TextField(OrbitL10n.tr("~"), text: $wfCwd)
                            .font(OrbitTypography.code())
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    OrbitHairline().padding(.leading, OrbitSpacing.lg)
                    providerPickerRow(selection: $wfProvider)
                    OrbitHairline().padding(.leading, OrbitSpacing.lg)
                    modePickerRow(selection: $wfMode)
                    OrbitHairline().padding(.leading, OrbitSpacing.lg)
                    Stepper(value: $wfConcurrency, in: 1...4) {
                        HStack {
                            Text(OrbitL10n.tr("Max Concurrency"))
                                .font(OrbitTypography.subhead(.medium))
                                .foregroundStyle(palette.fgPrimary)
                            Spacer()
                            Text("\(wfConcurrency)")
                                .font(OrbitTypography.subhead(.semibold))
                                .foregroundStyle(palette.fgSecondary)
                                .monospacedDigit()
                        }
                    }
                    .padding(.horizontal, OrbitSpacing.lg)
                    .padding(.vertical, 11)
                    .frame(minHeight: OrbitSpacing.hitTarget)
                }
                .orbitGroupedInsetCard()
            }

            VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                OrbitAutomationSectionHeader(
                    title: OrbitL10n.tr("Workflow Steps"),
                    trailingTitle: OrbitL10n.tr("Add Step")
                ) {
                    OrbitHaptics.trigger(.selection)
                    wfSteps.append(
                        OrbitWorkflowStepDraft(
                            name: OrbitL10n.fmt("Step %d", wfSteps.count + 1),
                            prompt: "",
                            isolatedWorktree: true,
                            dependsOnPrevious: true
                        )
                    )
                }

                VStack(spacing: OrbitSpacing.md) {
                    ForEach(Array(wfSteps.enumerated()), id: \.element.id) { idx, step in
                        let stepId = step.id
                        VStack(spacing: 0) {
                            HStack {
                                Text(OrbitL10n.fmt("Step %d", idx + 1))
                                    .font(OrbitTypography.meta(.semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(palette.fgMuted)
                                    .accessibilityAddTraits(.isHeader)
                                Spacer()
                                if wfSteps.count > 1 {
                                    Button(role: .destructive) {
                                        OrbitHaptics.trigger(.warning)
                                        wfSteps.removeAll { $0.id == stepId }
                                    } label: {
                                        Image(systemName: "trash")
                                            .font(OrbitTypography.iconSmall)
                                            .foregroundStyle(palette.danger)
                                            .orbitHitTarget()
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel(OrbitL10n.fmt("Delete Step %d", idx + 1))
                                }
                            }
                            .padding(.leading, OrbitSpacing.lg)
                            .padding(.trailing, OrbitSpacing.xs)
                            .padding(.vertical, wfSteps.count > 1 ? 0 : 10)

                            formField(OrbitL10n.tr("Step Name")) {
                                TextField(
                                    OrbitL10n.tr("Step name"),
                                    text: stepBinding(for: stepId, \.name, fallback: step.name)
                                )
                                .font(OrbitTypography.subhead(.regular))
                            }
                            OrbitHairline().padding(.leading, OrbitSpacing.lg)
                            formField(OrbitL10n.tr("Prompt Template")) {
                                TextField(
                                    OrbitL10n.tr("Describe what this step should accomplish"),
                                    text: stepBinding(for: stepId, \.prompt, fallback: step.prompt)
                                )
                                .font(OrbitTypography.subhead(.regular))
                            }
                            OrbitHairline().padding(.leading, OrbitSpacing.lg)
                            Toggle(isOn: stepBinding(for: stepId, \.isolatedWorktree, fallback: step.isolatedWorktree)) {
                                Text(OrbitL10n.tr("Isolated worktree"))
                                    .font(OrbitTypography.meta(.medium))
                                    .foregroundStyle(palette.fgPrimary)
                            }
                            .tint(palette.direct)
                            .padding(.horizontal, OrbitSpacing.lg)
                            .padding(.vertical, 9)
                            .frame(minHeight: OrbitSpacing.hitTarget)

                            if idx > 0 {
                                OrbitHairline().padding(.leading, OrbitSpacing.lg)
                                Toggle(isOn: stepBinding(for: stepId, \.dependsOnPrevious, fallback: step.dependsOnPrevious)) {
                                    Text(OrbitL10n.tr("Wait for previous step"))
                                        .font(OrbitTypography.meta(.medium))
                                        .foregroundStyle(palette.fgPrimary)
                                }
                                .tint(palette.direct)
                                .padding(.horizontal, OrbitSpacing.lg)
                                .padding(.vertical, 9)
                                .frame(minHeight: OrbitSpacing.hitTarget)
                            }
                        }
                        .orbitGroupedInsetCard()
                    }
                }
            }
        }
    }

    // MARK: - Shared Form Helpers

    private var sessionRequiredNotice: some View {
        HStack(alignment: .top, spacing: OrbitSpacing.sm) {
            Image(systemName: "info.circle.fill")
                .font(OrbitTypography.iconSmall)
                .foregroundStyle(palette.warning)
                .padding(.top, 1)
                .accessibilityHidden(true)
            Text(OrbitL10n.tr("Start or select an active session on this host first to bind this automation."))
                .font(OrbitTypography.meta(.regular))
                .foregroundStyle(palette.fgSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(OrbitSpacing.md)
        .orbitGroupedInsetCard(cornerRadius: 12)
        .accessibilityElement(children: .combine)
    }

    private func formField<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(OrbitTypography.meta(.medium))
                .foregroundStyle(palette.fgMuted)
            content()
                .foregroundStyle(palette.fgPrimary)
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.vertical, 10)
    }

    private func providerPickerRow(selection: Binding<FfiProviderKind>) -> some View {
        let base = availableProviders
        let options = base.contains(selection.wrappedValue) ? base : [selection.wrappedValue] + base
        return HStack {
            Text(OrbitL10n.tr("Provider"))
                .font(OrbitTypography.subhead(.medium))
                .foregroundStyle(palette.fgPrimary)
            Spacer(minLength: OrbitSpacing.sm)
            Picker(OrbitL10n.tr("Provider"), selection: selection) {
                ForEach(options, id: \.self) { provider in
                    Text(OrbitFormatters.providerLabel(provider)).tag(provider)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .tint(palette.accentSky)
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.vertical, 6)
        .frame(minHeight: OrbitSpacing.hitTarget)
    }

    private func modePickerRow(selection: Binding<FfiSessionMode>) -> some View {
        HStack {
            Text(OrbitL10n.tr("Mode"))
                .font(OrbitTypography.subhead(.medium))
                .foregroundStyle(palette.fgPrimary)
            Spacer(minLength: OrbitSpacing.sm)
            Picker(OrbitL10n.tr("Mode"), selection: selection) {
                Text(OrbitFormatters.sessionModeLabel(.acceptEdits)).tag(FfiSessionMode.acceptEdits)
                Text(OrbitFormatters.sessionModeLabel(.auto)).tag(FfiSessionMode.auto)
                Text(OrbitFormatters.sessionModeLabel(.default)).tag(FfiSessionMode.default)
                Text(OrbitFormatters.sessionModeLabel(.plan)).tag(FfiSessionMode.plan)
                Text(OrbitFormatters.sessionModeLabel(.fullAccess)).tag(FfiSessionMode.fullAccess)
                if case let .custom(name) = selection.wrappedValue {
                    Text(name).tag(selection.wrappedValue)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .tint(palette.accentSky)
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.vertical, 6)
        .frame(minHeight: OrbitSpacing.hitTarget)
    }

    // MARK: - Submit Dispatch

    private func submit() async {
        guard canSubmit else { return }
        isSubmitting = true
        defer { isSubmitting = false }

        switch selectedKind {
        case .schedules:
            let inheritsActiveModel = hostId == store.selectedHostId && schedProvider == store.selectedProvider
            let cleanCwd = schedCwd.trimmingCharacters(in: .whitespacesAndNewlines)
            let req = FfiCreateScheduleRequest(
                hostId: hostId,
                name: schedName.trimmingCharacters(in: .whitespacesAndNewlines),
                cronExpr: schedCron.trimmingCharacters(in: .whitespacesAndNewlines),
                timezone: TimeZone.current.identifier,
                prompt: schedPrompt.trimmingCharacters(in: .whitespacesAndNewlines),
                cwd: cleanCwd.isEmpty ? "~" : cleanCwd,
                workspaceId: hostId == store.selectedHostId ? store.activeWorkspace?.workspaceId : nil,
                provider: schedProvider,
                acpAgentId: nil,
                model: inheritsActiveModel ? store.selectedModel : nil,
                effort: inheritsActiveModel ? store.selectedEffort : nil,
                fastMode: false,
                mode: schedMode,
                worktree: schedWorktree,
                archiveOnFinish: schedArchiveOnFinish,
                maxRuns: nil
            )
            let outcome = await store.runScopedCoreRpc(hostId: hostId) { core, _ in
                core.createSchedule(req: req)
            }
            switch outcome {
            case .success:
                OrbitHaptics.trigger(.success)
                store.showToast(OrbitL10n.tr("Schedule created"))
                onCreatedSchedule()
            case .stale:
                break
            case .failure(let msg):
                store.showToast(msg)
            }

        case .goals:
            guard let agentId = targetAgentId else { return }
            let criteria = goalCriteriaText
                .split(separator: "\n")
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let cleanVerify = goalVerifyCmd.trimmingCharacters(in: .whitespacesAndNewlines)
            let req = StartGoalRunRequest(
                hostId: hostId,
                agentId: agentId,
                objective: goalObjective.trimmingCharacters(in: .whitespacesAndNewlines),
                criteria: criteria,
                verifyCommand: cleanVerify.isEmpty ? nil : cleanVerify,
                maxIterations: UInt32(max(1, goalMaxIterations)),
                maxDurationSecs: UInt64(max(0, goalDurationMins)) * 60,
                replaceExisting: false,
                dispatchInitialPrompt: nil
            )
            let outcome = await store.runScopedCoreRpc(hostId: hostId) { core, _ in
                try core.startGoal(req: req)
            }
            switch outcome {
            case .success(let record):
                OrbitHaptics.trigger(.success)
                store.showToast(OrbitL10n.tr("Goal started"))
                onCreatedGoal(record)
            case .stale:
                break
            case .failure(let msg):
                store.showToast(msg)
            }

        case .timers:
            guard let agentId = targetAgentId else { return }
            let cond: TimerCondition = {
                switch timerCondition {
                case .never: return .never
                case .anyMessage: return .anyMessage
                case .allSubagentsSettled: return .allSubagentsSettled
                case .allPeersSettled: return .allPeersSettled
                case .fileChanged:
                    return .fileChanged(path: timerFilePath.trimmingCharacters(in: .whitespacesAndNewlines))
                }
            }()
            let cleanPrompt = timerPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
            let secs = UInt64(max(1, timerMinutes) * 60)
            let outcome = await store.runScopedCoreRpc(hostId: hostId) { core, hid in
                try core.createTimer(
                    hostId: hid,
                    agentId: agentId,
                    durationSeconds: secs,
                    prompt: cleanPrompt,
                    condition: cond
                )
            }
            switch outcome {
            case .success(let record):
                OrbitHaptics.trigger(.success)
                store.showToast(OrbitL10n.tr("Timer armed"))
                onCreatedTimer(record)
            case .stale:
                break
            case .failure(let msg):
                store.showToast(msg)
            }

        case .monitors:
            guard let agentId = targetAgentId else { return }
            let kind: MonitorKind = {
                switch monKind {
                case .logFile:
                    return .logFileTail(
                        path: monLogPath.trimmingCharacters(in: .whitespacesAndNewlines),
                        pattern: monPattern.trimmingCharacters(in: .whitespacesAndNewlines)
                    )
                case .command:
                    let cleanPat = monPattern.trimmingCharacters(in: .whitespacesAndNewlines)
                    let argList = monArgs
                        .split(whereSeparator: \.isWhitespace)
                        .map(String.init)
                    return .commandStream(
                        command: monCommand.trimmingCharacters(in: .whitespacesAndNewlines),
                        args: argList,
                        pattern: cleanPat.isEmpty ? nil : cleanPat
                    )
                case .http:
                    return .httpHealth(
                        url: monUrl.trimmingCharacters(in: .whitespacesAndNewlines),
                        expectStatus: UInt16(monExpectStatus) ?? 200,
                        intervalSecs: max(5, UInt64(monIntervalSecs) ?? 30)
                    )
                }
            }()
            let req = StartMonitorWatchRequest(
                hostId: hostId,
                agentId: agentId,
                name: monName.trimmingCharacters(in: .whitespacesAndNewlines),
                kind: kind,
                expiresInSecs: monExpiryHours > 0 ? UInt64(max(0, monExpiryHours)) * 3600 : nil
            )
            let outcome = await store.runScopedCoreRpc(hostId: hostId) { core, _ in
                try core.createMonitor(req: req)
            }
            switch outcome {
            case .success(let record):
                OrbitHaptics.trigger(.success)
                store.showToast(OrbitL10n.tr("Monitor started"))
                onCreatedMonitor(record)
            case .stale:
                break
            case .failure(let msg):
                store.showToast(msg)
            }

        case .workflows:
            var builtSteps: [DagStepSpec] = []
            for (idx, draft) in wfSteps.enumerated() {
                let sName = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
                let sPrompt = draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !sName.isEmpty, !sPrompt.isEmpty else { continue }
                let stepId = "step-\(idx + 1)"
                let deps: [String] = (draft.dependsOnPrevious && !builtSteps.isEmpty)
                    ? [builtSteps[builtSteps.count - 1].stepId]
                    : []
                builtSteps.append(
                    DagStepSpec(
                        stepId: stepId,
                        name: sName,
                        dependsOn: deps,
                        promptTemplate: sPrompt,
                        provider: wfProvider.coreProviderKind,
                        model: nil,
                        isolatedWorktree: draft.isolatedWorktree,
                        retryCount: 0,
                        timeoutSecs: 1800
                    )
                )
            }
            guard !builtSteps.isEmpty else { return }
            let cleanCwd = wfCwd.trimmingCharacters(in: .whitespacesAndNewlines)
            let req = StartDagWorkflowRequest(
                hostId: hostId,
                name: wfName.trimmingCharacters(in: .whitespacesAndNewlines),
                cwd: cleanCwd.isEmpty ? "~" : cleanCwd,
                steps: builtSteps,
                defaultProvider: wfProvider.coreProviderKind,
                defaultMode: wfMode.coreSessionMode,
                maxConcurrency: UInt32(wfConcurrency)
            )
            let outcome = await store.runScopedCoreRpc(hostId: hostId) { core, _ in
                try core.startWorkflow(req: req)
            }
            switch outcome {
            case .success(let record):
                OrbitHaptics.trigger(.success)
                store.showToast(OrbitL10n.tr("Workflow started"))
                onCreatedWorkflow(record)
            case .stale:
                break
            case .failure(let msg):
                store.showToast(msg)
            }
        }
    }
}
