import SwiftUI

// MARK: - Create Automation Form Sections (Schedule, Goal, Timer, Monitor, Workflow)

extension OrbitCreateAutomationPage {
    // MARK: - 1. Schedule Form

    var scheduleForm: some View {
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
                    formField(OrbitL10n.tr("Max Runs (optional)")) {
                        VStack(alignment: .leading, spacing: 4) {
                            TextField(OrbitL10n.tr("Unlimited"), text: $schedMaxRunsText)
                                .font(OrbitTypography.subhead(.regular))
                                .monospacedDigit()
                                .keyboardType(.numberPad)
                            if let err = scheduleMaxRunsValidationError {
                                Text(err)
                                    .font(OrbitTypography.meta(.regular))
                                    .foregroundStyle(palette.danger)
                            }
                        }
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

    var goalForm: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.lg) {
            targetSessionSection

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

    var timerForm: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.lg) {
            targetSessionSection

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

    var monitorForm: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.lg) {
            targetSessionSection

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
                            VStack(alignment: .leading, spacing: 4) {
                                TextField(OrbitL10n.tr("https://example.com/health"), text: $monUrl)
                                    .font(OrbitTypography.code())
                                    .keyboardType(.URL)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                if let err = monitorUrlValidationError, monUrl.trimmingCharacters(in: .whitespacesAndNewlines) != "https://" {
                                    Text(err)
                                        .font(OrbitTypography.meta(.regular))
                                        .foregroundStyle(palette.danger)
                                }
                            }
                        }
                        OrbitHairline().padding(.leading, OrbitSpacing.lg)
                        formField(OrbitL10n.tr("Expected HTTP Status")) {
                            VStack(alignment: .leading, spacing: 4) {
                                TextField(OrbitL10n.tr("200"), text: $monExpectStatus)
                                    .font(OrbitTypography.code())
                                    .monospacedDigit()
                                    .keyboardType(.numberPad)
                                if let err = monitorStatusValidationError {
                                    Text(err)
                                        .font(OrbitTypography.meta(.regular))
                                        .foregroundStyle(palette.danger)
                                }
                            }
                        }
                        OrbitHairline().padding(.leading, OrbitSpacing.lg)
                        formField(OrbitL10n.tr("Poll Interval (seconds)")) {
                            VStack(alignment: .leading, spacing: 4) {
                                TextField(OrbitL10n.tr("30"), text: $monIntervalSecs)
                                    .font(OrbitTypography.code())
                                    .monospacedDigit()
                                    .keyboardType(.numberPad)
                                if let err = monitorIntervalValidationError {
                                    Text(err)
                                        .font(OrbitTypography.meta(.regular))
                                        .foregroundStyle(palette.danger)
                                }
                            }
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

    var workflowForm: some View {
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

    // MARK: - Shared Form Helpers & Explicit Target Session Picker

    @ViewBuilder
    private var targetSessionSection: some View {
        let agents = activeHostAgents
        if let resolvedId = targetAgentId, !agents.isEmpty {
            VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                OrbitAutomationSectionHeader(title: OrbitL10n.tr("Target Session"))
                HStack(spacing: OrbitSpacing.sm) {
                    Text(OrbitL10n.tr("Session"))
                        .font(OrbitTypography.subhead(.medium))
                        .foregroundStyle(palette.fgPrimary)
                    Spacer(minLength: OrbitSpacing.sm)
                    if agents.count > 1 {
                        Picker(OrbitL10n.tr("Target Session"), selection: Binding(
                            get: { resolvedId },
                            set: { nextId in
                                OrbitHaptics.trigger(.selection)
                                selectedAgentId = nextId
                            }
                        )) {
                            ForEach(agents, id: \.agentId) { agent in
                                Text(sessionPickerLabel(for: agent)).tag(agent.agentId)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .tint(palette.accentSky)
                    } else if let onlyAgent = agents.first {
                        Text(sessionPickerLabel(for: onlyAgent))
                            .font(OrbitTypography.subhead(.medium))
                            .foregroundStyle(palette.fgSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .padding(.horizontal, OrbitSpacing.lg)
                .padding(.vertical, 6)
                .frame(minHeight: OrbitSpacing.hitTarget)
                .orbitGroupedInsetCard()
            }
        } else {
            sessionRequiredNotice
        }
    }

    private func sessionPickerLabel(for agent: FfiAgentCard) -> String {
        let cleanTitle = agent.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = cleanTitle.isEmpty ? OrbitFormatters.shortPath(agent.cwd) : cleanTitle
        return "\(label) (\(OrbitFormatters.providerLabel(agent.provider)))"
    }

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
}
