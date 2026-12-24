import AppKit
import OrbitAppleDesign
import SwiftUI

// MARK: - Automations Tab 1: Schedules & Heartbeats

extension OrbitMacAutomationsView {
    @ViewBuilder
    func schedulesTabContent(palette: OrbitPalette, multiHost: Bool) -> some View {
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
                            .font(.system(size: 10, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(palette.fgMuted)
                    }
                    .font(.system(size: 12, weight: selected ? .semibold : .medium))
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
                OrbitMacAdaptiveGridLayout(
                    minItemWidth: 260,
                    horizontalSpacing: 10,
                    verticalSpacing: 10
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
                                    .font(.system(size: 12))
                                    .foregroundStyle(palette.fgSecondary)
                                    .lineLimit(2)

                                HStack {
                                    Text(template.cronExpr)
                                        .font(.system(size: 11, design: .monospaced))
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
                    ForEach(filteredSchedules, id: \.key) { entry in
                        scheduleCard(entry: entry, multiHost: multiHost, palette: palette)
                    }
                }
            }
        }

        // Heartbeats Indicator Section
        if !allHeartbeats.isEmpty {
            sectionBlock(title: OrbitL10n.tr("Agent Heartbeats"), count: allHeartbeats.count, palette: palette) {
                VStack(spacing: 8) {
                    ForEach(allHeartbeats, id: \.key) { entry in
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
        entry: (key: String, hostId: String, hostName: String, schedule: FfiScheduleSpec),
        multiHost: Bool,
        palette: OrbitPalette
    ) -> some View {
        let key = entry.key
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
                                .font(.system(size: 13, weight: .semibold))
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
                                .font(.system(size: 12))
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
                                    if expandedScheduleHistoryKeys.contains(key) {
                                        await loadScheduleRuns(hostId: entry.hostId, scheduleId: entry.schedule.scheduleId)
                                    }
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
                                    .font(.system(size: 12, weight: .medium))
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
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(palette.fgFaint)
                        Text(OrbitL10n.tr("Run History"))
                            .font(.system(size: 12, weight: .medium))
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
                            OrbitMacActivitySpinner(.inline)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if isExpanded {
                    if let runsError, !runsError.isEmpty {
                        HStack(spacing: 8) {
                            Text(runsError)
                                .font(.system(size: 12))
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
                            .font(.system(size: 12))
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

    // MARK: - Schedule Status Helpers & Operations

    func scheduleStatusLabel(_ status: FfiScheduleStatus) -> String {
        switch status {
        case .active: return OrbitL10n.tr("Active")
        case .paused: return OrbitL10n.tr("Paused")
        case .completed: return OrbitL10n.tr("Completed")
        }
    }

    func scheduleStatusColor(_ status: FfiScheduleStatus, palette: OrbitPalette) -> Color {
        switch status {
        case .active: return palette.direct
        case .paused: return palette.warning
        case .completed: return palette.fgMuted
        }
    }

    func scheduleRunStatusLabel(_ status: FfiScheduleRunStatus) -> String {
        switch status {
        case .running: return OrbitL10n.tr("Running")
        case .succeeded: return OrbitL10n.tr("Succeeded")
        case .failed: return OrbitL10n.tr("Failed")
        case .skipped: return OrbitL10n.tr("Skipped")
        }
    }

    func scheduleRunStatusColor(_ status: FfiScheduleRunStatus, palette: OrbitPalette) -> Color {
        switch status {
        case .running: return palette.accentSky
        case .succeeded: return palette.direct
        case .failed: return palette.danger
        case .skipped: return palette.fgMuted
        }
    }

    func loadScheduleRuns(hostId: String, scheduleId: String) async {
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

    func deleteSchedule(hostId: String, schedule: FfiScheduleSpec) async {
        guard let core = store.session?.core else { return }
        let key = "\(hostId)::\(schedule.scheduleId)"
        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.deleteSchedule(hostId: hostId, scheduleId: schedule.scheduleId)
        }
        scheduleRunsByKey.removeValue(forKey: key)
        scheduleRunsLoadingKeys.remove(key)
        scheduleRunsErrorByKey.removeValue(forKey: key)
        expandedScheduleHistoryKeys.remove(key)
        await store.fleet.refreshHostDetail(hostId: hostId, core: core)
        store.showToast(OrbitL10n.fmt("Deleted schedule %@", schedule.name), style: .info)
    }
}
