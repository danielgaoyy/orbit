import SwiftUI

// MARK: - In-Page Create Automation (5 Automation Types: Schedule, Goal, Timer, Monitor, Workflow)

struct OrbitWorkflowStepDraft: Identifiable {
    let id = UUID()
    var name: String
    var prompt: String
    var isolatedWorktree: Bool
    var dependsOnPrevious: Bool
}

enum OrbitMonitorKindChoice: String, CaseIterable, Identifiable {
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

enum OrbitTimerConditionChoice: String, CaseIterable, Identifiable {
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

    @Environment(\.orbitPalette) var palette
    @State var selectedKind: OrbitAutomationCreateKind = .schedules
    @State var isSubmitting = false
    @State var hasHydrated = false
    @State var selectedAgentId: String = ""

    // Schedule fields
    @State var schedName = ""
    @State var schedCron = "0 9 * * 1-5"
    @State var schedCwd = ""
    @State var schedPrompt = ""
    @State var schedProvider: FfiProviderKind = .antigravity
    @State var schedMode: FfiSessionMode = .auto
    @State var schedWorktree = false
    @State var schedArchiveOnFinish = false
    @State var schedMaxRunsText = ""

    // Goal fields
    @State var goalObjective = ""
    @State var goalCriteriaText = ""
    @State var goalVerifyCmd = ""
    @State var goalMaxIterations = 10
    @State var goalDurationMins = 30

    // Timer fields
    @State var timerMinutes = 15
    @State var timerPrompt = ""
    @State var timerCondition: OrbitTimerConditionChoice = .anyMessage
    @State var timerFilePath = ""

    // Monitor fields
    @State var monName = ""
    @State var monKind: OrbitMonitorKindChoice = .logFile
    @State var monLogPath = ""
    @State var monPattern = "ERROR|FATAL"
    @State var monCommand = ""
    @State var monArgs = ""
    @State var monUrl = "https://"
    @State var monExpectStatus = "200"
    @State var monIntervalSecs = "30"
    @State var monExpiryHours: Int = 6

    // Workflow fields
    @State var wfName = ""
    @State var wfCwd = ""
    @State var wfProvider: FfiProviderKind = .antigravity
    @State var wfMode: FfiSessionMode = .auto
    @State var wfConcurrency = 2
    @State var wfSteps: [OrbitWorkflowStepDraft] = [
        OrbitWorkflowStepDraft(name: OrbitL10n.tr("Analyze"), prompt: "", isolatedWorktree: false, dependsOnPrevious: false),
        OrbitWorkflowStepDraft(name: OrbitL10n.tr("Implement"), prompt: "", isolatedWorktree: true, dependsOnPrevious: true)
    ]

    var hostCwds: [String] {
        orbitCollectHostProjectCwds(store: store, hostId: hostId)
    }

    var availableProviders: [FfiProviderKind] {
        let live = store.detail(forHostId: hostId)?.host.availableProviders
            ?? store.hosts.first(where: { $0.hostId == hostId })?.availableProviders
            ?? []
        return live.isEmpty ? [.antigravity, .claudeCode, .codex, .pi] : live
    }

    var activeHostAgents: [FfiAgentCard] {
        (store.detail(forHostId: hostId)?.agents ?? []).filter { $0.archivedAtRfc3339 == nil }
    }

    var targetAgentId: String? {
        let agents = activeHostAgents
        let cleanSelected = selectedAgentId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanSelected.isEmpty, agents.contains(where: { $0.agentId == cleanSelected }) {
            return cleanSelected
        }
        if hostId == store.selectedHostId,
           let aid = store.selectedAgentId,
           !aid.isEmpty,
           agents.contains(where: { $0.agentId == aid }) {
            return aid
        }
        return agents.first?.agentId
    }

    // MARK: - Strict Input Validation

    var scheduleMaxRunsValidationError: String? {
        let trimmed = schedMaxRunsText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let value = UInt32(trimmed), value >= 1 else {
            return OrbitL10n.tr("Max runs must be a whole number of at least 1.")
        }
        return nil
    }

    var monitorUrlValidationError: String? {
        guard monKind == .http else { return nil }
        let trimmed = monUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return OrbitL10n.tr("Enter an http:// or https:// URL.") }
        guard trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty else {
            return OrbitL10n.tr("URL must start with http:// or https:// and include a valid host.")
        }
        return nil
    }

    var monitorStatusValidationError: String? {
        guard monKind == .http else { return nil }
        let trimmed = monExpectStatus.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let code = Int(trimmed), (100...599).contains(code) else {
            return OrbitL10n.tr("Expected HTTP status must be between 100 and 599.")
        }
        return nil
    }

    var monitorIntervalValidationError: String? {
        guard monKind == .http else { return nil }
        let trimmed = monIntervalSecs.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let secs = UInt64(trimmed), secs >= 5 else {
            return OrbitL10n.tr("Poll interval must be at least 5 seconds.")
        }
        return nil
    }

    var hasValidWorkflowSteps: Bool {
        !wfSteps.isEmpty && wfSteps.allSatisfy {
            !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !$0.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    var canSubmit: Bool {
        guard !isSubmitting, !hostId.isEmpty else { return false }
        switch selectedKind {
        case .schedules:
            return !schedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !schedPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && OrbitCronLogic.validate(schedCron) == nil
                && scheduleMaxRunsValidationError == nil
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
                return monitorUrlValidationError == nil
                    && monitorStatusValidationError == nil
                    && monitorIntervalValidationError == nil
            }
        case .workflows:
            return !wfName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && hasValidWorkflowSteps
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
            if let initialAgent = targetAgentId {
                selectedAgentId = initialAgent
            }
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

    // MARK: - Submit Dispatch

    private func submit() async {
        guard canSubmit else { return }
        isSubmitting = true
        defer { isSubmitting = false }

        switch selectedKind {
        case .schedules:
            let inheritsActiveModel = hostId == store.selectedHostId && schedProvider == store.selectedProvider
            let cleanCwd = schedCwd.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedMaxRuns = schedMaxRunsText.trimmingCharacters(in: .whitespacesAndNewlines)
            let parsedMaxRuns: UInt32? = trimmedMaxRuns.isEmpty ? nil : UInt32(trimmedMaxRuns)
            if !trimmedMaxRuns.isEmpty, (parsedMaxRuns ?? 0) < 1 {
                OrbitHaptics.trigger(.warning)
                store.showToast(OrbitL10n.tr("Max runs must be a whole number of at least 1."), isWarning: true)
                return
            }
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
                maxRuns: parsedMaxRuns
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
                OrbitHaptics.trigger(.warning)
                store.showToast(msg, isWarning: true)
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
                OrbitHaptics.trigger(.warning)
                store.showToast(msg, isWarning: true)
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
                OrbitHaptics.trigger(.warning)
                store.showToast(msg, isWarning: true)
            }

        case .monitors:
            guard let agentId = targetAgentId else { return }
            let kind: MonitorKind
            switch monKind {
            case .logFile:
                kind = .logFileTail(
                    path: monLogPath.trimmingCharacters(in: .whitespacesAndNewlines),
                    pattern: monPattern.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            case .command:
                let cleanPat = monPattern.trimmingCharacters(in: .whitespacesAndNewlines)
                let argList = monArgs
                    .split(whereSeparator: \.isWhitespace)
                    .map(String.init)
                kind = .commandStream(
                    command: monCommand.trimmingCharacters(in: .whitespacesAndNewlines),
                    args: argList,
                    pattern: cleanPat.isEmpty ? nil : cleanPat
                )
            case .http:
                guard monitorUrlValidationError == nil,
                      let statusInt = Int(monExpectStatus.trimmingCharacters(in: .whitespacesAndNewlines)),
                      (100...599).contains(statusInt),
                      let intervalSecs = UInt64(monIntervalSecs.trimmingCharacters(in: .whitespacesAndNewlines)),
                      intervalSecs >= 5 else {
                    OrbitHaptics.trigger(.warning)
                    store.showToast(
                        monitorUrlValidationError
                            ?? monitorStatusValidationError
                            ?? monitorIntervalValidationError
                            ?? OrbitL10n.tr("Invalid HTTP monitor configuration."),
                        isWarning: true
                    )
                    return
                }
                kind = .httpHealth(
                    url: monUrl.trimmingCharacters(in: .whitespacesAndNewlines),
                    expectStatus: UInt16(statusInt),
                    intervalSecs: intervalSecs
                )
            }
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
                OrbitHaptics.trigger(.warning)
                store.showToast(msg, isWarning: true)
            }

        case .workflows:
            guard hasValidWorkflowSteps else {
                OrbitHaptics.trigger(.warning)
                store.showToast(OrbitL10n.tr("Every workflow step needs both a name and a prompt."), isWarning: true)
                return
            }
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
                OrbitHaptics.trigger(.warning)
                store.showToast(msg, isWarning: true)
            }
        }
    }
}
