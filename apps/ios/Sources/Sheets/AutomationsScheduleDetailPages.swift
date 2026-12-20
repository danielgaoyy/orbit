import SwiftUI

// MARK: - In-Page Detail: Schedule Detail + Run History + Edit + Delete

struct OrbitScheduleDetailPage: View {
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
                                .onChange(of: sched.status) { _, confirmed in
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
                                detailRow(OrbitL10n.tr("Next Run"), value: Self.formatTimestamp(nextRun))
                            }
                            if let lastRun = sched.lastRunAtRfc3339, !lastRun.isEmpty {
                                OrbitHairline().padding(.leading, OrbitSpacing.lg)
                                detailRow(OrbitL10n.tr("Last Run"), value: Self.formatTimestamp(lastRun))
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
        .onChange(of: schedule?.runCount) {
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
                Text(Self.formatTimestamp(run.startedAtRfc3339))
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

    private static func formatTimestamp(_ raw: String) -> String {
        if let date = OrbitFormatters.parseRfc3339(raw) {
            return date.formatted(date: .abbreviated, time: .shortened)
        }
        let rel = OrbitFormatters.relativeTimeFromRfc3339(raw)
        return rel.isEmpty ? raw : rel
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
                OrbitHaptics.trigger(.warning)
                store.showToast(msg, isWarning: true)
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
                OrbitHaptics.trigger(.warning)
                store.showToast(msg, isWarning: true)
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
                OrbitHaptics.trigger(.warning)
                store.showToast(msg, isWarning: true)
            }
        }
    }
}

// MARK: - In-Page Edit Schedule (Backed by Wave 0 store.updateSchedule)

struct OrbitEditSchedulePage: View {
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

    private var maxRunsValidationError: String? {
        let trimmed = maxRunsText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let value = UInt32(trimmed), value >= 1 else {
            return OrbitL10n.tr("Max runs must be a whole number of at least 1.")
        }
        return nil
    }

    private var canSubmit: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && cronValidationError == nil
            && maxRunsValidationError == nil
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
                        if let err = maxRunsValidationError {
                            Text(err)
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.danger)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, OrbitSpacing.lg)
                                .padding(.bottom, 10)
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
        let trimmedMax = maxRunsText.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanMaxRuns: UInt32? = trimmedMax.isEmpty ? nil : UInt32(trimmedMax)
        if !trimmedMax.isEmpty, (cleanMaxRuns ?? 0) < 1 {
            OrbitHaptics.trigger(.warning)
            store.showToast(OrbitL10n.tr("Max runs must be a whole number of at least 1."), isWarning: true)
            return
        }
        isSubmitting = true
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
            OrbitHaptics.trigger(.warning)
            store.showToast(msg, isWarning: true)
        }
    }
}
