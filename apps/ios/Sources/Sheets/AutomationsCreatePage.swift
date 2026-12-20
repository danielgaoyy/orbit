import SwiftUI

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

struct OrbitCreateAutomationPage: View {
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
                        .onChange(of: monKind) {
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
