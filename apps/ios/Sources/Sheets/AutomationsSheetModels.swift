import SwiftUI
import UIKit

// MARK: - Automations Filter, Route & Quick-Start Models (H-48, H-49, H-50)

enum OrbitAutomationFilter: String, CaseIterable, Identifiable {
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

enum OrbitAutomationCreateKind: String, CaseIterable, Identifiable, Hashable {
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

enum OrbitAutomationRoute: Hashable {
    case scheduleDetail(String)
    case editSchedule(String)
    case goalDetail(String)
    case timerDetail(String)
    case monitorDetail(String)
    case workflowDetail(String)
    case create(kind: OrbitAutomationCreateKind, presetName: String?, presetCron: String?, presetPrompt: String?)
}

struct OrbitAutomationTemplate: Identifiable {
    let id: String
    let icon: String
    let cron: String
    let cadenceLabel: String
    let title: String
    let description: String
    let prompt: String
}

enum OrbitAutomationTemplates {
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

enum OrbitAutomationActiveItem: Identifiable {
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

enum OrbitAutomationFormatters {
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
func dismissAutomationsKeyboard() {
    UIApplication.shared.sendAction(
        #selector(UIResponder.resignFirstResponder),
        to: nil,
        from: nil,
        for: nil
    )
}

@MainActor
func automationsCompactHostLabel(for hostId: String, in store: OrbitIosStore) -> String? {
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
struct OrbitAutomationSectionHeader: View {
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
struct OrbitAutomationsHostScopeBar: View {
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
struct OrbitTimerCountdownText: View {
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
