import AppKit
import OrbitAppleDesign
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Sheet 1: Create / Edit Schedule (`OrbitMacScheduleEditorSheet`)

struct OrbitMacScheduleEditorSheet: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let defaultHostId: String
    let editingSchedule: FfiScheduleSpec?
    let prefillTemplate: OrbitScheduleTemplate?
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    @State private var hostId: String
    @State private var name: String
    @State private var cronExpr: String
    @State private var timezone: String
    @State private var prompt: String
    @State private var targetIsExistingAgent: Bool
    @State private var targetAgentId: String
    @State private var targetCwd: String
    @State private var providerSlug: String
    @State private var model: String
    @State private var modeSlug: String
    @State private var worktree: Bool
    @State private var archiveOnFinish: Bool
    @State private var maxRunsText: String
    @State private var enabled: Bool
    @State private var isSaving: Bool = false
    @State private var errorMessage: String? = nil

    init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        defaultHostId: String,
        editingSchedule: FfiScheduleSpec?,
        prefillTemplate: OrbitScheduleTemplate?,
        onDismiss: @escaping () -> Void
    ) {
        self.store = store
        self.preferences = preferences
        self.defaultHostId = defaultHostId
        self.editingSchedule = editingSchedule
        self.prefillTemplate = prefillTemplate
        self.onDismiss = onDismiss

        _hostId = State(initialValue: defaultHostId)
        _name = State(initialValue: editingSchedule?.name ?? prefillTemplate?.name ?? "")
        _cronExpr = State(initialValue: editingSchedule?.cronExpr ?? prefillTemplate?.cronExpr ?? "0 9 * * 1-5")
        _timezone = State(initialValue: editingSchedule?.timezone ?? TimeZone.current.identifier)
        _prompt = State(initialValue: editingSchedule?.prompt ?? prefillTemplate?.prompt ?? "")
        _targetIsExistingAgent = State(initialValue: (editingSchedule?.targetAgentId?.isEmpty == false))
        _targetAgentId = State(initialValue: editingSchedule?.targetAgentId ?? "")
        let fallbackCwd = OrbitAutomationsProviderCatalog.defaultWorkspaceCwd(forHostId: defaultHostId, in: store)
        _targetCwd = State(initialValue: editingSchedule?.cwd ?? fallbackCwd)
        let resolvedProvider = editingSchedule?.provider ?? store.draftProvider
        _providerSlug = State(initialValue: OrbitAutomationsProviderCatalog.slug(for: resolvedProvider))
        let initialModel = store.draftModelsByProvider[resolvedProvider]
            ?? (resolvedProvider == store.draftProvider ? (store.draftModel ?? "") : "")
        _model = State(initialValue: initialModel)
        _modeSlug = State(initialValue: prefillTemplate?.recommendedMode ?? OrbitAutomationsProviderCatalog.modeSlug(for: editingSchedule?.mode))
        _worktree = State(initialValue: editingSchedule?.worktree ?? false)
        _archiveOnFinish = State(initialValue: editingSchedule?.archiveOnFinish ?? true)
        _maxRunsText = State(initialValue: editingSchedule?.maxRuns.map(String.init) ?? "")
        _enabled = State(initialValue: editingSchedule.map { $0.status == .active } ?? true)
    }

    private var hostDetail: FfiHostDetail? {
        store.fleet.detail(forHostId: hostId)
    }

    private var hostProjects: [String] {
        var paths: [String] = []
        var seen: Set<String> = []
        for proj in store.fleet.sidebar?.projects ?? [] where proj.hostId == hostId {
            if seen.insert(proj.primaryCwd).inserted {
                paths.append(proj.primaryCwd)
            }
        }
        for disc in hostDetail?.discoveredProjects ?? [] {
            if seen.insert(disc.path).inserted {
                paths.append(disc.path)
            }
        }
        return paths
    }

    private var catalogModels: [FfiProviderModelSpec] {
        let targetProvider = OrbitAutomationsProviderCatalog.ffiProvider(for: providerSlug)
        return hostDetail?.providerCatalogs.first(where: { $0.provider == targetProvider })?.models ?? []
    }

    private var activeAgentsForHost: [FfiAgentCard] {
        (hostDetail?.agents ?? []).filter { $0.archivedAtRfc3339 == nil }
    }

    private var isLocalHost: Bool {
        store.fleet.hosts.first(where: { $0.hostId == hostId })?.isLocal ?? false
    }

    var body: some View {
        let _ = OrbitLocalizationState.shared.revision
        let palette = preferences.resolvedPalette(for: colorScheme)
        let isEditing = editingSchedule != nil

        VStack(spacing: 0) {
            // Sheet Header
            HStack {
                Text(isEditing ? OrbitL10n.tr("Edit Schedule") : OrbitL10n.tr("New Schedule"))
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            OrbitMacHairline()

            Form {
                Section(OrbitL10n.tr("Schedule")) {
                    if !isEditing && store.fleet.hosts.count > 1 {
                        Picker(OrbitL10n.tr("Host"), selection: $hostId) {
                            ForEach(store.fleet.hosts, id: \.hostId) { host in
                                Text(host.displayName).tag(host.hostId)
                            }
                        }
                        .onChange(of: hostId) { _, nextHostId in
                            targetCwd = OrbitAutomationsProviderCatalog.defaultWorkspaceCwd(
                                forHostId: nextHostId,
                                in: store
                            )
                            targetAgentId = ""
                            model = ""
                        }
                    }

                    TextField(OrbitL10n.tr("Name"), text: $name)

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            TextField(OrbitL10n.tr("Cron Expression"), text: $cronExpr)
                                .font(.system(size: 13, design: .monospaced))
                            Menu(OrbitL10n.tr("Presets")) {
                                ForEach(OrbitAutomationsProviderCatalog.cronPresets) { preset in
                                    Button("\(preset.label)  (\(preset.cronExpr))") {
                                        cronExpr = preset.cronExpr
                                    }
                                }
                            }
                            .frame(width: 96)
                        }
                        Text(OrbitAutomationsProviderCatalog.describeCronExpression(cronExpr))
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgMuted)
                    }

                    TextField(OrbitL10n.tr("Timezone"), text: $timezone)

                    Toggle(OrbitL10n.tr("Enabled"), isOn: $enabled)

                    HStack {
                        Text(OrbitL10n.tr("Max Runs (optional)"))
                        Spacer()
                        TextField(OrbitL10n.tr("Unlimited"), text: $maxRunsText)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 110)
                    }
                }

                Section(OrbitL10n.tr("Prompt")) {
                    TextEditor(text: $prompt)
                        .font(.system(size: 13))
                        .frame(minHeight: 88, maxHeight: 140)
                }

                if !isEditing {
                    Section(OrbitL10n.tr("Target & Runtime")) {
                        Picker(OrbitL10n.tr("Dispatch Target"), selection: $targetIsExistingAgent) {
                            Text(OrbitL10n.tr("Spawn New Agent")).tag(false)
                            Text(OrbitL10n.tr("Existing Session")).tag(true)
                        }
                        .pickerStyle(.segmented)

                        if targetIsExistingAgent {
                            Picker(OrbitL10n.tr("Target Session"), selection: $targetAgentId) {
                                Text(OrbitL10n.tr("Select session…")).tag("")
                                ForEach(activeAgentsForHost, id: \.agentId) { ag in
                                    Text(ag.title.isEmpty ? ag.agentId : ag.title).tag(ag.agentId)
                                }
                            }
                        } else {
                            HStack(spacing: 6) {
                                TextField(OrbitL10n.tr("Working Directory"), text: $targetCwd)
                                    .font(.system(size: 12, design: .monospaced))
                                if !hostProjects.isEmpty {
                                    Menu(OrbitL10n.tr("Projects")) {
                                        ForEach(hostProjects, id: \.self) { path in
                                            Button(OrbitPathLogic.basename(path)) {
                                                targetCwd = path
                                            }
                                        }
                                    }
                                    .frame(width: 92)
                                }
                                if isLocalHost {
                                    Button(OrbitL10n.tr("Browse…")) {
                                        browseLocalFolder { targetCwd = $0 }
                                    }
                                }
                            }

                            Picker(OrbitL10n.tr("Provider"), selection: $providerSlug) {
                                ForEach(OrbitAutomationsProviderCatalog.selectableSlugs, id: \.slug) { item in
                                    Text(item.label).tag(item.slug)
                                }
                            }
                            .onChange(of: providerSlug) { _, nextSlug in
                                let nextProvider = OrbitAutomationsProviderCatalog.ffiProvider(for: nextSlug)
                                model = store.draftModelsByProvider[nextProvider] ?? ""
                            }

                            if !catalogModels.isEmpty {
                                Picker(OrbitL10n.tr("Model"), selection: $model) {
                                    Text(OrbitL10n.tr("Provider Default")).tag("")
                                    ForEach(catalogModels, id: \.id) { spec in
                                        Text(spec.label.isEmpty ? spec.id : spec.label).tag(spec.id)
                                    }
                                }
                            } else {
                                TextField(OrbitL10n.tr("Model (optional)"), text: $model)
                            }

                            Picker(OrbitL10n.tr("Permission Mode"), selection: $modeSlug) {
                                ForEach(OrbitAutomationsProviderCatalog.sessionModes, id: \.slug) { item in
                                    Text(item.label).tag(item.slug)
                                }
                            }

                            Toggle(OrbitL10n.tr("Isolate in Git Worktree"), isOn: $worktree)
                        }
                    }
                }

                Section(OrbitL10n.tr("Completion")) {
                    Toggle(OrbitL10n.tr("Auto-Archive Session When Finished"), isOn: $archiveOnFinish)
                }

                if let errorMessage, !errorMessage.isEmpty {
                    Section {
                        Text(errorMessage)
                            .font(.system(size: 12))
                            .foregroundStyle(palette.danger)
                    }
                }
            }
            .formStyle(.grouped)

            OrbitMacHairline()

            HStack {
                Spacer()
                OrbitMacPillButton(title: OrbitL10n.tr("Cancel"), action: onDismiss)
                OrbitMacPillButton(
                    title: isSaving
                        ? OrbitL10n.tr("Saving…")
                        : (isEditing ? OrbitL10n.tr("Save Changes") : OrbitL10n.tr("Create Schedule")),
                    isProminent: true
                ) {
                    Task { @MainActor in
                        await submit()
                    }
                }
                .disabled(isSaving)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 560, height: 610)
        .background(palette.canvas)
    }

    private func browseLocalFolder(_ onPick: @escaping @MainActor (String) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        orbitPresentSheetAnchoredOpenPanel(panel) { url in
            onPick(url.path)
        }
    }

    private func submit() async {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCron = cronExpr.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTz = timezone.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !hostId.isEmpty else {
            errorMessage = OrbitL10n.tr("Select a target host.")
            return
        }
        guard !cleanName.isEmpty else {
            errorMessage = OrbitL10n.tr("Enter a schedule name.")
            return
        }
        guard cleanCron.split(whereSeparator: { $0.isWhitespace }).count == 5 else {
            errorMessage = OrbitL10n.tr("Enter a valid 5-field cron expression.")
            return
        }
        guard !cleanPrompt.isEmpty else {
            errorMessage = OrbitL10n.tr("Enter the prompt to run on each trigger.")
            return
        }

        let trimmedMaxRuns = maxRunsText.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedMaxRuns: UInt32? = {
            guard !trimmedMaxRuns.isEmpty else { return nil }
            guard let val = UInt32(trimmedMaxRuns), val > 0 else { return nil }
            return val
        }()
        if !trimmedMaxRuns.isEmpty && parsedMaxRuns == nil {
            errorMessage = OrbitL10n.tr("Max runs must be a positive integer.")
            return
        }

        guard let core = store.session?.core, let desktop = store.session?.desktop else { return }
        isSaving = true
        errorMessage = nil
        defer { isSaving = false }

        do {
            if let existing = editingSchedule {
                let req = FfiUpdateScheduleRequest(
                    hostId: hostId,
                    scheduleId: existing.scheduleId,
                    name: cleanName,
                    cronExpr: cleanCron,
                    timezone: cleanTz.isEmpty ? nil : cleanTz,
                    prompt: cleanPrompt,
                    maxRuns: parsedMaxRuns,
                    archiveOnFinish: archiveOnFinish
                )
                try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.updateSchedule(req: req)
                }
                let currentlyActive = existing.status == .active
                if enabled != currentlyActive {
                    let targetHostId = hostId
                    let targetScheduleId = existing.scheduleId
                    let shouldEnable = enabled
                    await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                        if shouldEnable {
                            core.resumeSchedule(hostId: targetHostId, scheduleId: targetScheduleId)
                        } else {
                            core.pauseSchedule(hostId: targetHostId, scheduleId: targetScheduleId)
                        }
                    }
                }
                await store.fleet.refreshHostDetail(hostId: hostId, core: core)
                store.showToast(OrbitL10n.fmt("Updated schedule %@", cleanName), style: .success)
                onDismiss()
            } else {
                let target: OrbitCreateScheduleJsonRequest.Target
                if targetIsExistingAgent {
                    let cleanAgent = targetAgentId.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !cleanAgent.isEmpty else {
                        errorMessage = OrbitL10n.tr("Select a target session.")
                        return
                    }
                    target = OrbitCreateScheduleJsonRequest.Target(
                        type: "existing_agent",
                        cwd: nil,
                        provider: nil,
                        model: nil,
                        mode: nil,
                        modeExact: nil,
                        worktree: nil,
                        archiveOnFinish: nil,
                        background: nil,
                        agentId: cleanAgent
                    )
                } else {
                    let cleanCwd = targetCwd.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !cleanCwd.isEmpty else {
                        errorMessage = OrbitL10n.tr("Enter a working directory.")
                        return
                    }
                    // Preserve any valid trailing spaces in non-blank POSIX paths.
                    let preservedCwd = targetCwd.trimmingCharacters(in: .newlines)
                    let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
                    target = OrbitCreateScheduleJsonRequest.Target(
                        type: "new_agent",
                        cwd: preservedCwd,
                        provider: providerSlug,
                        model: cleanModel.isEmpty ? nil : cleanModel,
                        mode: modeSlug,
                        modeExact: true,
                        worktree: worktree,
                        archiveOnFinish: archiveOnFinish,
                        background: false,
                        agentId: nil
                    )
                }

                let existingIds = Set((store.fleet.detail(forHostId: hostId)?.schedules ?? []).map(\.scheduleId))
                let req = OrbitCreateScheduleJsonRequest(
                    hostId: hostId,
                    name: cleanName,
                    cronExpr: cleanCron,
                    timezone: cleanTz.isEmpty ? nil : cleanTz,
                    prompt: cleanPrompt,
                    target: target,
                    maxRuns: parsedMaxRuns
                )
                let data = try JSONEncoder().encode(req)
                guard let reqJson = String(data: data, encoding: .utf8) else {
                    errorMessage = OrbitL10n.tr("Failed to encode schedule request.")
                    return
                }

                try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try desktop.createScheduleJson(reqJson: reqJson)
                }
                await store.fleet.refreshHostDetail(hostId: hostId, core: core)

                if !enabled,
                   let created = store.fleet.detail(forHostId: hostId)?.schedules.first(where: {
                       !existingIds.contains($0.scheduleId) && $0.name == cleanName && $0.cronExpr == cleanCron
                   })
                {
                    let targetHostId = hostId
                    let createdScheduleId = created.scheduleId
                    await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                        core.pauseSchedule(hostId: targetHostId, scheduleId: createdScheduleId)
                    }
                    await store.fleet.refreshHostDetail(hostId: targetHostId, core: core)
                }

                store.showToast(OrbitL10n.fmt("Created schedule %@", cleanName), style: .success)
                onDismiss()
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Sheet 2: Create / Edit Event Trigger (`OrbitMacEventTriggerEditorSheet`)

struct OrbitMacEventTriggerEditorSheet: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let defaultHostId: String
    let editingTrigger: OrbitEventTriggerRecord?
    let onSaved: (String, OrbitEventTriggersSnapshot) -> Void
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    @State private var hostId: String
    @State private var name: String
    @State private var source: OrbitTriggerSourceKind
    @State private var filtersText: String
    @State private var promptTemplate: String
    @State private var secret: String = ""
    @State private var keepExistingSecret: Bool
    @State private var targetIsExistingAgent: Bool
    @State private var targetAgentId: String
    @State private var targetCwd: String
    @State private var providerSlug: String
    @State private var model: String
    @State private var modeSlug: String
    @State private var pollEnabled: Bool
    @State private var pollRepo: String
    @State private var pollIntervalSecs: Int
    @State private var watchPrs: Bool
    @State private var watchIssues: Bool
    @State private var watchCiFailures: Bool
    @State private var githubToken: String = ""
    @State private var keepExistingToken: Bool
    @State private var enabled: Bool
    @State private var isSaving: Bool = false
    @State private var errorMessage: String? = nil

    init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        defaultHostId: String,
        editingTrigger: OrbitEventTriggerRecord?,
        onSaved: @escaping (String, OrbitEventTriggersSnapshot) -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.store = store
        self.preferences = preferences
        self.defaultHostId = defaultHostId
        self.editingTrigger = editingTrigger
        self.onSaved = onSaved
        self.onDismiss = onDismiss

        let initialSource = editingTrigger?.source ?? .github
        let fallbackCwd = OrbitAutomationsProviderCatalog.defaultWorkspaceCwd(forHostId: defaultHostId, in: store)

        _hostId = State(initialValue: defaultHostId)
        _name = State(initialValue: editingTrigger?.name ?? "")
        _source = State(initialValue: initialSource)
        _filtersText = State(initialValue: editingTrigger?.eventFilters.joined(separator: ", ") ?? initialSource.defaultFilter)
        _promptTemplate = State(initialValue: editingTrigger?.promptTemplate ?? initialSource.defaultPrompt)
        _keepExistingSecret = State(initialValue: editingTrigger?.hasSecret ?? false)
        _targetIsExistingAgent = State(initialValue: editingTrigger?.target.type == "existing_agent")
        _targetAgentId = State(initialValue: editingTrigger?.target.agentId ?? "")
        _targetCwd = State(initialValue: editingTrigger?.target.cwd ?? fallbackCwd)
        _providerSlug = State(initialValue: editingTrigger?.target.provider ?? OrbitAutomationsProviderCatalog.slug(for: store.draftProvider))
        _model = State(initialValue: editingTrigger?.target.model ?? "")
        _modeSlug = State(initialValue: editingTrigger?.target.mode ?? "accept_edits")
        _pollEnabled = State(initialValue: editingTrigger?.githubPoll != nil)
        _pollRepo = State(initialValue: editingTrigger?.githubPoll?.repo ?? "")
        _pollIntervalSecs = State(initialValue: Int(editingTrigger?.githubPoll?.pollIntervalSecs ?? 120))
        _watchPrs = State(initialValue: editingTrigger?.githubPoll?.watchPrs ?? true)
        _watchIssues = State(initialValue: editingTrigger?.githubPoll?.watchIssues ?? true)
        _watchCiFailures = State(initialValue: editingTrigger?.githubPoll?.watchCiFailures ?? true)
        _keepExistingToken = State(initialValue: editingTrigger?.githubPoll?.hasToken ?? false)
        _enabled = State(initialValue: editingTrigger?.enabled ?? true)
    }

    private var hostDetail: FfiHostDetail? {
        store.fleet.detail(forHostId: hostId)
    }

    private var activeAgentsForHost: [FfiAgentCard] {
        (hostDetail?.agents ?? []).filter { $0.archivedAtRfc3339 == nil }
    }

    private var hostProjects: [String] {
        var seen: Set<String> = []
        var list: [String] = []
        for proj in store.fleet.sidebar?.projects ?? [] where proj.hostId == hostId {
            if seen.insert(proj.primaryCwd).inserted { list.append(proj.primaryCwd) }
        }
        for disc in hostDetail?.discoveredProjects ?? [] {
            if seen.insert(disc.path).inserted { list.append(disc.path) }
        }
        return list
    }

    private var isLocalHost: Bool {
        store.fleet.hosts.first(where: { $0.hostId == hostId })?.isLocal ?? false
    }

    var body: some View {
        let _ = OrbitLocalizationState.shared.revision
        let palette = preferences.resolvedPalette(for: colorScheme)
        let isEditing = editingTrigger != nil

        VStack(spacing: 0) {
            HStack {
                Text(isEditing ? OrbitL10n.tr("Edit Event Trigger") : OrbitL10n.tr("New Event Trigger"))
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            OrbitMacHairline()

            Form {
                Section(OrbitL10n.tr("Trigger Source")) {
                    if !isEditing && store.fleet.hosts.count > 1 {
                        Picker(OrbitL10n.tr("Host"), selection: $hostId) {
                            ForEach(store.fleet.hosts, id: \.hostId) { host in
                                Text(host.displayName).tag(host.hostId)
                            }
                        }
                        .onChange(of: hostId) { _, nextHostId in
                            targetCwd = OrbitAutomationsProviderCatalog.defaultWorkspaceCwd(
                                forHostId: nextHostId,
                                in: store
                            )
                            targetAgentId = ""
                            model = ""
                        }
                    }

                    TextField(OrbitL10n.tr("Name"), text: $name)

                    Picker(OrbitL10n.tr("Source"), selection: $source) {
                        ForEach(OrbitTriggerSourceKind.allCases) { kind in
                            Text(kind.displayName).tag(kind)
                        }
                    }
                    .onChange(of: source) { _, nextSource in
                        if editingTrigger == nil {
                            filtersText = nextSource.defaultFilter
                            promptTemplate = nextSource.defaultPrompt
                        }
                    }

                    TextField(OrbitL10n.tr("Event Filters (comma-separated)"), text: $filtersText)
                    Toggle(OrbitL10n.tr("Enabled"), isOn: $enabled)
                }

                Section(OrbitL10n.tr("Authentication")) {
                    if isEditing && (editingTrigger?.hasSecret == true) {
                        Toggle(OrbitL10n.tr("Keep Existing Signing Secret"), isOn: $keepExistingSecret)
                    }
                    if !keepExistingSecret {
                        SecureField(OrbitL10n.tr("Webhook Signing Secret / Bearer Token"), text: $secret)
                    }
                }

                if source == .github {
                    Section(OrbitL10n.tr("GitHub Polling Fallback")) {
                        Toggle(OrbitL10n.tr("Enable GitHub API Polling"), isOn: $pollEnabled)
                        if pollEnabled {
                            TextField("owner/repo", text: $pollRepo)
                            Stepper(
                                value: $pollIntervalSecs,
                                in: 30...3600,
                                step: 30
                            ) {
                                Text("\(OrbitL10n.tr("Poll Interval")): \(pollIntervalSecs)s")
                            }
                            Toggle(OrbitL10n.tr("Watch Pull Requests"), isOn: $watchPrs)
                            Toggle(OrbitL10n.tr("Watch Issues"), isOn: $watchIssues)
                            Toggle(OrbitL10n.tr("Watch CI Failures"), isOn: $watchCiFailures)
                            if isEditing && (editingTrigger?.githubPoll?.hasToken == true) {
                                Toggle(OrbitL10n.tr("Keep Existing GitHub Token"), isOn: $keepExistingToken)
                            }
                            if !keepExistingToken {
                                SecureField(OrbitL10n.tr("GitHub Personal Access Token (optional)"), text: $githubToken)
                            }
                        }
                    }
                }

                Section(OrbitL10n.tr("Dispatch Target")) {
                    Picker(OrbitL10n.tr("Target Mode"), selection: $targetIsExistingAgent) {
                        Text(OrbitL10n.tr("Spawn Workspace Agent")).tag(false)
                        Text(OrbitL10n.tr("Existing Session")).tag(true)
                    }
                    .pickerStyle(.segmented)

                    if targetIsExistingAgent {
                        Picker(OrbitL10n.tr("Session"), selection: $targetAgentId) {
                            Text(OrbitL10n.tr("Select session…")).tag("")
                            ForEach(activeAgentsForHost, id: \.agentId) { ag in
                                Text(ag.title.isEmpty ? ag.agentId : ag.title).tag(ag.agentId)
                            }
                        }
                    } else {
                        HStack(spacing: 6) {
                            TextField(OrbitL10n.tr("Workspace Directory"), text: $targetCwd)
                                .font(.system(size: 12, design: .monospaced))
                            if !hostProjects.isEmpty {
                                Menu(OrbitL10n.tr("Projects")) {
                                    ForEach(hostProjects, id: \.self) { path in
                                        Button(OrbitPathLogic.basename(path)) {
                                            targetCwd = path
                                        }
                                    }
                                }
                                .frame(width: 92)
                            }
                            if isLocalHost {
                                Button(OrbitL10n.tr("Browse…")) {
                                    let panel = NSOpenPanel()
                                    panel.canChooseDirectories = true
                                    panel.canChooseFiles = false
                                    panel.allowsMultipleSelection = false
                                    orbitPresentSheetAnchoredOpenPanel(panel) { url in
                                        targetCwd = url.path
                                    }
                                }
                            }
                        }
                        Picker(OrbitL10n.tr("Provider"), selection: $providerSlug) {
                            ForEach(OrbitAutomationsProviderCatalog.selectableSlugs, id: \.slug) { item in
                                Text(item.label).tag(item.slug)
                            }
                        }
                        TextField(OrbitL10n.tr("Model (optional)"), text: $model)
                        Picker(OrbitL10n.tr("Permission Mode"), selection: $modeSlug) {
                            ForEach(OrbitAutomationsProviderCatalog.sessionModes, id: \.slug) { item in
                                Text(item.label).tag(item.slug)
                            }
                        }
                    }
                }

                Section(OrbitL10n.tr("Prompt Template")) {
                    TextEditor(text: $promptTemplate)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(minHeight: 84, maxHeight: 130)
                    Text("Variables: {{event}}, {{repo}}, {{actor}}, {{title}}, {{url}}, {{body}}")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgMuted)
                }

                if let errorMessage, !errorMessage.isEmpty {
                    Section {
                        Text(errorMessage)
                            .font(.system(size: 12))
                            .foregroundStyle(palette.danger)
                    }
                }
            }
            .formStyle(.grouped)

            OrbitMacHairline()

            HStack {
                Spacer()
                OrbitMacPillButton(title: OrbitL10n.tr("Cancel"), action: onDismiss)
                OrbitMacPillButton(
                    title: isSaving ? OrbitL10n.tr("Saving…") : OrbitL10n.tr("Save Trigger"),
                    isProminent: true
                ) {
                    Task { @MainActor in
                        await submit()
                    }
                }
                .disabled(isSaving)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 580, height: 640)
        .background(palette.canvas)
    }

    private func submit() async {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPrompt = promptTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSecret = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        let isGithubPolling = source == .github && pollEnabled

        guard !hostId.isEmpty else {
            errorMessage = OrbitL10n.tr("Select a host.")
            return
        }
        guard !cleanName.isEmpty else {
            errorMessage = OrbitL10n.tr("Enter a trigger name.")
            return
        }
        guard !cleanPrompt.isEmpty else {
            errorMessage = OrbitL10n.tr("Enter a prompt template.")
            return
        }
        if !isGithubPolling && !keepExistingSecret && cleanSecret.isEmpty {
            errorMessage = OrbitL10n.tr("Enter a signing secret to authenticate inbound webhooks.")
            return
        }

        let target: OrbitTriggerTargetPayload
        if targetIsExistingAgent {
            let cleanAgent = targetAgentId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanAgent.isEmpty else {
                errorMessage = OrbitL10n.tr("Select a target session.")
                return
            }
            target = OrbitTriggerTargetPayload(
                type: "existing_agent",
                agentId: cleanAgent,
                cwd: nil,
                provider: nil,
                model: nil,
                mode: nil
            )
        } else {
            let cleanCwd = targetCwd.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanCwd.isEmpty else {
                errorMessage = OrbitL10n.tr("Enter a workspace directory.")
                return
            }
            let preservedCwd = targetCwd.trimmingCharacters(in: .newlines)
            let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
            target = OrbitTriggerTargetPayload(
                type: "spawn_workspace_agent",
                agentId: nil,
                cwd: preservedCwd,
                provider: providerSlug,
                model: cleanModel.isEmpty ? nil : cleanModel,
                mode: modeSlug
            )
        }

        let pollConfig: OrbitGitHubPollConfigPayload?
        if isGithubPolling {
            let cleanRepo = pollRepo.trimmingCharacters(in: .whitespacesAndNewlines)
            guard cleanRepo.contains("/") else {
                errorMessage = OrbitL10n.tr("Enter GitHub repository as owner/repo.")
                return
            }
            pollConfig = OrbitGitHubPollConfigPayload(
                repo: cleanRepo,
                pollIntervalSecs: UInt64(max(30, min(3600, pollIntervalSecs))),
                watchPrs: watchPrs,
                watchIssues: watchIssues,
                watchCiFailures: watchCiFailures,
                hasToken: keepExistingToken || !githubToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            )
        } else {
            pollConfig = nil
        }

        let filters = filtersText
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        guard let desktop = store.session?.desktop else { return }
        isSaving = true
        errorMessage = nil
        defer { isSaving = false }

        let req = OrbitUpsertEventTriggerRequestPayload(
            hostId: hostId,
            triggerId: editingTrigger?.triggerId,
            name: cleanName,
            source: source,
            eventFilters: filters,
            promptTemplate: cleanPrompt,
            target: target,
            secret: keepExistingSecret ? nil : (cleanSecret.isEmpty ? nil : cleanSecret),
            keepExistingSecret: keepExistingSecret,
            githubPoll: pollConfig,
            githubToken: (isGithubPolling && !keepExistingToken)
                ? {
                    let t = githubToken.trimmingCharacters(in: .whitespacesAndNewlines)
                    return t.isEmpty ? nil : t
                }()
                : nil,
            keepExistingToken: isGithubPolling && keepExistingToken,
            enabled: enabled
        )

        do {
            let encoded = try JSONEncoder().encode(req)
            guard let reqJson = String(data: encoded, encoding: .utf8) else { return }
            let rawJson = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.upsertEventTriggerJson(reqJson: reqJson)
            }
            if let data = rawJson.data(using: .utf8) {
                let decoded = try JSONDecoder().decode(OrbitEventTriggersSnapshot.self, from: data)
                onSaved(hostId, decoded)
            }
            store.showToast(OrbitL10n.fmt("Saved trigger %@", cleanName), style: .success)
            onDismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Sheet 3: Create Conditional Timer (`OrbitMacCreateTimerSheet`)

struct OrbitMacCreateTimerSheet: View {
    private enum ConditionKind: String, CaseIterable, Identifiable {
        case never
        case anyMessage = "any_message"
        case allSubagentsSettled = "all_subagents_settled"
        case allPeersSettled = "all_peers_settled"
        case sender
        case fileChanged = "file_changed"

        var id: String { rawValue }

        var label: String {
            switch self {
            case .never: return OrbitL10n.tr("Fixed Countdown (Never Cancel Early)")
            case .anyMessage: return OrbitL10n.tr("Cancel Early on Any Message")
            case .allSubagentsSettled: return OrbitL10n.tr("Cancel Early When All Subagents Settle")
            case .allPeersSettled: return OrbitL10n.tr("Cancel Early When All Peers Settle")
            case .sender: return OrbitL10n.tr("Cancel Early on Message from Sender")
            case .fileChanged: return OrbitL10n.tr("Wake Early on File Change")
            }
        }
    }

    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let defaultHostId: String
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    @State private var hostId: String
    @State private var agentId: String = ""
    @State private var durationSeconds: Int = 300
    @State private var conditionKind: ConditionKind = .never
    @State private var senderId: String = ""
    @State private var watchFilePath: String = ""
    @State private var prompt: String = ""
    @State private var isCreating: Bool = false
    @State private var errorMessage: String? = nil

    private let durationPresets: [(label: String, seconds: Int)] = [
        ("1m", 60),
        ("5m", 300),
        ("15m", 900),
        ("30m", 1800),
        ("1h", 3600),
    ]

    init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        defaultHostId: String,
        onDismiss: @escaping () -> Void
    ) {
        self.store = store
        self.preferences = preferences
        self.defaultHostId = defaultHostId
        self.onDismiss = onDismiss
        _hostId = State(initialValue: defaultHostId)
    }

    private var activeAgents: [FfiAgentCard] {
        (store.fleet.detail(forHostId: hostId)?.agents ?? []).filter { $0.archivedAtRfc3339 == nil }
    }

    var body: some View {
        let _ = OrbitLocalizationState.shared.revision
        let palette = preferences.resolvedPalette(for: colorScheme)

        VStack(spacing: 0) {
            HStack {
                Text(OrbitL10n.tr("New Conditional Timer"))
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            OrbitMacHairline()

            Form {
                Section(OrbitL10n.tr("Target Session")) {
                    if store.fleet.hosts.count > 1 {
                        Picker(OrbitL10n.tr("Host"), selection: $hostId) {
                            ForEach(store.fleet.hosts, id: \.hostId) { host in
                                Text(host.displayName).tag(host.hostId)
                            }
                        }
                        .onChange(of: hostId) { _, _ in
                            agentId = activeAgents.first?.agentId ?? ""
                        }
                    }

                    Picker(OrbitL10n.tr("Session"), selection: $agentId) {
                        Text(OrbitL10n.tr("Select session…")).tag("")
                        ForEach(activeAgents, id: \.agentId) { ag in
                            Text(ag.title.isEmpty ? ag.agentId : ag.title).tag(ag.agentId)
                        }
                    }
                }

                Section(OrbitL10n.tr("Delay & Condition")) {
                    HStack(spacing: 6) {
                        ForEach(durationPresets, id: \.seconds) { preset in
                            OrbitMacPillButton(
                                title: preset.label,
                                isProminent: durationSeconds == preset.seconds
                            ) {
                                durationSeconds = preset.seconds
                            }
                        }
                    }

                    Stepper(value: $durationSeconds, in: 1...86400, step: 30) {
                        Text("\(OrbitL10n.tr("Delay")): \(OrbitMacStageOverviewLogic.formatGoalDuration(seconds: UInt64(max(1, durationSeconds)))) (\(durationSeconds)s)")
                            .font(.system(size: 12, design: .monospaced))
                    }

                    Picker(OrbitL10n.tr("Early Condition"), selection: $conditionKind) {
                        ForEach(ConditionKind.allCases) { kind in
                            Text(kind.label).tag(kind)
                        }
                    }

                    if conditionKind == .sender {
                        TextField(OrbitL10n.tr("Sender Agent ID"), text: $senderId)
                            .font(.system(size: 12, design: .monospaced))
                    } else if conditionKind == .fileChanged {
                        TextField(OrbitL10n.tr("Workspace File Path"), text: $watchFilePath)
                            .font(.system(size: 12, design: .monospaced))
                    }
                }

                Section(OrbitL10n.tr("Wakeup Prompt")) {
                    TextEditor(text: $prompt)
                        .font(.system(size: 13))
                        .frame(minHeight: 84, maxHeight: 130)
                }

                if let errorMessage, !errorMessage.isEmpty {
                    Section {
                        Text(errorMessage)
                            .font(.system(size: 12))
                            .foregroundStyle(palette.danger)
                    }
                }
            }
            .formStyle(.grouped)

            OrbitMacHairline()

            HStack {
                Spacer()
                OrbitMacPillButton(title: OrbitL10n.tr("Cancel"), action: onDismiss)
                OrbitMacPillButton(
                    title: isCreating ? OrbitL10n.tr("Arming…") : OrbitL10n.tr("Arm Timer"),
                    isProminent: true
                ) {
                    Task { @MainActor in
                        await submit()
                    }
                }
                .disabled(isCreating)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 520, height: 540)
        .background(palette.canvas)
        .onAppear {
            if agentId.isEmpty {
                let selectedOnHost: String? = {
                    guard store.fleet.selectedHostId == hostId,
                          let sel = store.fleet.selectedAgentId,
                          activeAgents.contains(where: { $0.agentId == sel }) else {
                        return nil
                    }
                    return sel
                }()
                agentId = selectedOnHost ?? activeAgents.first?.agentId ?? ""
            }
        }
    }

    private func submit() async {
        let cleanAgent = agentId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !hostId.isEmpty else {
            errorMessage = OrbitL10n.tr("Select a host.")
            return
        }
        guard !cleanAgent.isEmpty else {
            errorMessage = OrbitL10n.tr("Select a target session.")
            return
        }
        guard !cleanPrompt.isEmpty else {
            errorMessage = OrbitL10n.tr("Enter a wakeup prompt.")
            return
        }

        var conditionPayload: [String: String] = ["kind": conditionKind.rawValue]
        if conditionKind == .sender {
            let sid = senderId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !sid.isEmpty else {
                errorMessage = OrbitL10n.tr("Enter a sender ID.")
                return
            }
            conditionPayload["sender_id"] = sid
        } else if conditionKind == .fileChanged {
            let path = watchFilePath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !path.isEmpty else {
                errorMessage = OrbitL10n.tr("Enter a file path to watch.")
                return
            }
            conditionPayload["path"] = watchFilePath.trimmingCharacters(in: .newlines)
        }

        guard let desktop = store.session?.desktop, let core = store.session?.core else { return }
        isCreating = true
        errorMessage = nil
        defer { isCreating = false }

        do {
            let condData = try JSONEncoder().encode(conditionPayload)
            guard let condJson = String(data: condData, encoding: .utf8) else { return }
            let targetHostId = hostId
            let clampedSecs = UInt64(max(1, min(86_400, durationSeconds)))

            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.createConditionalTimerJson(
                    hostId: targetHostId,
                    agentId: cleanAgent,
                    durationSeconds: clampedSecs,
                    prompt: cleanPrompt,
                    conditionJson: condJson
                )
            }
            await store.fleet.refreshHostDetail(hostId: targetHostId, core: core)
            store.showToast(OrbitL10n.tr("Armed conditional timer"), style: .success)
            onDismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Sheet 4: 3-Mode Workflow Launcher (`OrbitMacWorkflowLauncherSheet`)

struct OrbitMacWorkflowLauncherSheet: View {
    private enum LauncherMode: String, CaseIterable, Identifiable {
        case arena
        case batchCsv
        case dag

        var id: String { rawValue }

        var title: String {
            switch self {
            case .arena: return OrbitL10n.tr("Arena (Best-of-N)")
            case .batchCsv: return OrbitL10n.tr("CSV Batch Fan-Out")
            case .dag: return OrbitL10n.tr("Multi-Step DAG")
            }
        }
    }

    private struct ArenaCandidateDraft: Identifiable {
        let id = UUID()
        var label: String
        var providerSlug: String
        var model: String
        var effort: String
    }

    private struct DagStepDraft: Identifiable {
        let id = UUID()
        var stepId: String
        var name: String
        var dependsOn: Set<String>
        var promptTemplate: String
        var providerSlug: String
        var model: String
        var isolatedWorktree: Bool
        var retryCount: Int
        var timeoutSecs: Int
    }

    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let defaultHostId: String
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    @State private var mode: LauncherMode = .arena
    @State private var hostId: String
    @State private var runName: String = ""
    @State private var cwd: String
    @State private var sessionModeSlug: String = "accept_edits"

    // Mode 1: Arena (Best-of-N)
    @State private var arenaPrompt: String = ""
    @State private var arenaVerifyCommand: String = ""
    @State private var arenaCandidates: [ArenaCandidateDraft] = [
        ArenaCandidateDraft(label: "Candidate A (Claude)", providerSlug: "claude_code", model: "", effort: ""),
        ArenaCandidateDraft(label: "Candidate B (Codex)", providerSlug: "codex", model: "", effort: ""),
    ]

    // Mode 2: CSV Batch Fan-Out
    @State private var csvContent: String = "target,goal\nauth,Add unit tests for token refresh\nbilling,Validate idempotency keys"
    @State private var batchPromptTemplate: String = "Work on {{target}}: {{goal}}"
    @State private var batchProviderSlug: String = "claude_code"
    @State private var batchModel: String = ""
    @State private var batchMaxConcurrency: Int = 4
    @State private var batchIsolatedWorktree: Bool = true

    // Mode 3: Multi-Step DAG
    @State private var dagDefaultProviderSlug: String = "claude_code"
    @State private var dagMaxConcurrency: Int = 4
    @State private var dagSteps: [DagStepDraft] = [
        DagStepDraft(
            stepId: "plan",
            name: "Design & Plan",
            dependsOn: [],
            promptTemplate: "Analyze the codebase and produce a concise implementation plan.",
            providerSlug: "",
            model: "",
            isolatedWorktree: false,
            retryCount: 0,
            timeoutSecs: 600
        ),
        DagStepDraft(
            stepId: "implement",
            name: "Implement & Verify",
            dependsOn: ["plan"],
            promptTemplate: "Implement the approved plan below and run tests:\n\n{{step.plan.output}}",
            providerSlug: "",
            model: "",
            isolatedWorktree: true,
            retryCount: 1,
            timeoutSecs: 1200
        ),
    ]

    @State private var isLaunching: Bool = false
    @State private var errorMessage: String? = nil

    private var effortOptions: [(slug: String, label: String)] {
        _ = OrbitLocalizationState.shared.revision
        return [
            ("", OrbitL10n.tr("Auto")),
            ("low", "Low"),
            ("medium", "Medium"),
            ("high", "High"),
            ("xhigh", "Extra High"),
            ("max", "Max"),
        ]
    }

    init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        defaultHostId: String,
        onDismiss: @escaping () -> Void
    ) {
        self.store = store
        self.preferences = preferences
        self.defaultHostId = defaultHostId
        self.onDismiss = onDismiss
        _hostId = State(initialValue: defaultHostId)
        let fallbackCwd = OrbitAutomationsProviderCatalog.defaultWorkspaceCwd(forHostId: defaultHostId, in: store)
        _cwd = State(initialValue: fallbackCwd)
    }

    private var hostDetail: FfiHostDetail? {
        store.fleet.detail(forHostId: hostId)
    }

    private var hostProjects: [String] {
        var seen: Set<String> = []
        var list: [String] = []
        for proj in store.fleet.sidebar?.projects ?? [] where proj.hostId == hostId {
            if seen.insert(proj.primaryCwd).inserted { list.append(proj.primaryCwd) }
        }
        for disc in hostDetail?.discoveredProjects ?? [] {
            if seen.insert(disc.path).inserted { list.append(disc.path) }
        }
        return list
    }

    private var isLocalHost: Bool {
        store.fleet.hosts.first(where: { $0.hostId == hostId })?.isLocal ?? false
    }

    private static func parseRfc4180CsvRecords(_ text: String) -> [[String]] {
        var records: [[String]] = []
        var currentRecord: [String] = []
        var currentField = ""
        var inQuotes = false
        var fieldHadQuotes = false

        let scalars = Array(text.unicodeScalars)
        var i = 0
        while i < scalars.count {
            let ch = scalars[i]
            if inQuotes {
                if ch == "\"" {
                    if i + 1 < scalars.count && scalars[i + 1] == "\"" {
                        currentField.unicodeScalars.append("\"")
                        i += 2
                        continue
                    } else {
                        inQuotes = false
                        i += 1
                        continue
                    }
                } else {
                    currentField.unicodeScalars.append(ch)
                    i += 1
                    continue
                }
            } else {
                if ch == "\"" && currentField.trimmingCharacters(in: .whitespaces).isEmpty && !fieldHadQuotes {
                    currentField = ""
                    inQuotes = true
                    fieldHadQuotes = true
                    i += 1
                    continue
                } else if ch == "," {
                    let clean = fieldHadQuotes ? currentField : currentField.trimmingCharacters(in: .whitespaces)
                    currentRecord.append(clean)
                    currentField = ""
                    fieldHadQuotes = false
                    i += 1
                    continue
                } else if ch == "\r" || ch == "\n" {
                    if ch == "\r" && i + 1 < scalars.count && scalars[i + 1] == "\n" {
                        i += 1
                    }
                    let clean = fieldHadQuotes ? currentField : currentField.trimmingCharacters(in: .whitespaces)
                    currentRecord.append(clean)
                    if currentRecord.contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                        records.append(currentRecord)
                    }
                    currentRecord = []
                    currentField = ""
                    fieldHadQuotes = false
                    i += 1
                    continue
                } else {
                    currentField.unicodeScalars.append(ch)
                    i += 1
                    continue
                }
            }
        }

        let cleanLast = fieldHadQuotes ? currentField : currentField.trimmingCharacters(in: .whitespaces)
        if !currentRecord.isEmpty || !cleanLast.isEmpty || fieldHadQuotes {
            currentRecord.append(cleanLast)
            if currentRecord.contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                records.append(currentRecord)
            }
        }
        return records
    }

    private var parsedCsvSummary: (columns: [String], rowCount: Int) {
        let records = Self.parseRfc4180CsvRecords(csvContent)
        guard let header = records.first else { return ([], 0) }
        let columns = header
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !columns.isEmpty else { return ([], 0) }
        return (columns, max(0, records.count - 1))
    }

    var body: some View {
        let _ = OrbitLocalizationState.shared.revision
        let palette = preferences.resolvedPalette(for: colorScheme)

        VStack(spacing: 0) {
            HStack {
                Text(OrbitL10n.tr("Launch Workflow"))
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Picker("", selection: $mode) {
                ForEach(LauncherMode.allCases) { m in
                    Text(m.title).tag(m)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .padding(.horizontal, 20)
            .padding(.bottom, 12)

            OrbitMacHairline()

            Form {
                Section(OrbitL10n.tr("Workspace & Execution")) {
                    if store.fleet.hosts.count > 1 {
                        Picker(OrbitL10n.tr("Host"), selection: $hostId) {
                            ForEach(store.fleet.hosts, id: \.hostId) { host in
                                Text(host.displayName).tag(host.hostId)
                            }
                        }
                        .onChange(of: hostId) { _, nextHostId in
                            cwd = OrbitAutomationsProviderCatalog.defaultWorkspaceCwd(
                                forHostId: nextHostId,
                                in: store
                            )
                        }
                    }

                    TextField(OrbitL10n.tr("Workflow Name"), text: $runName)

                    HStack(spacing: 6) {
                        TextField(OrbitL10n.tr("Workspace Directory"), text: $cwd)
                            .font(.system(size: 12, design: .monospaced))
                        if !hostProjects.isEmpty {
                            Menu(OrbitL10n.tr("Projects")) {
                                ForEach(hostProjects, id: \.self) { path in
                                    Button(OrbitPathLogic.basename(path)) { cwd = path }
                                }
                            }
                            .frame(width: 92)
                        }
                        if isLocalHost {
                            Button(OrbitL10n.tr("Browse…")) {
                                let panel = NSOpenPanel()
                                panel.canChooseDirectories = true
                                panel.canChooseFiles = false
                                panel.allowsMultipleSelection = false
                                orbitPresentSheetAnchoredOpenPanel(panel) { url in
                                    cwd = url.path
                                }
                            }
                        }
                    }

                    Picker(OrbitL10n.tr("Permission Mode"), selection: $sessionModeSlug) {
                        ForEach(OrbitAutomationsProviderCatalog.sessionModes, id: \.slug) { item in
                            Text(item.label).tag(item.slug)
                        }
                    }
                }

                switch mode {
                case .arena:
                    arenaFormSections(palette: palette)
                case .batchCsv:
                    batchCsvFormSections(palette: palette)
                case .dag:
                    dagFormSections(palette: palette)
                }

                if let errorMessage, !errorMessage.isEmpty {
                    Section {
                        Text(errorMessage)
                            .font(.system(size: 12))
                            .foregroundStyle(palette.danger)
                    }
                }
            }
            .formStyle(.grouped)

            OrbitMacHairline()

            HStack {
                Spacer()
                OrbitMacPillButton(title: OrbitL10n.tr("Cancel"), action: onDismiss)
                OrbitMacPillButton(
                    title: isLaunching ? OrbitL10n.tr("Launching…") : OrbitL10n.tr("Launch Workflow"),
                    systemImage: "play.fill",
                    isProminent: true
                ) {
                    Task { @MainActor in
                        await launch()
                    }
                }
                .disabled(isLaunching)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 660, height: 680)
        .background(palette.canvas)
    }

    @ViewBuilder
    private func arenaFormSections(palette: OrbitPalette) -> some View {
        Section(OrbitL10n.tr("Shared Prompt & Verification")) {
            TextEditor(text: $arenaPrompt)
                .font(.system(size: 13))
                .frame(minHeight: 84, maxHeight: 130)
            TextField(OrbitL10n.tr("Verify Command (optional, e.g. cargo test)"), text: $arenaVerifyCommand)
                .font(.system(size: 12, design: .monospaced))
        }

        Section {
            ForEach($arenaCandidates) { $cand in
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        TextField(OrbitL10n.tr("Candidate Label"), text: $cand.label)
                            .font(.system(size: 13, weight: .medium))
                        if arenaCandidates.count > 2 {
                            Button {
                                arenaCandidates.removeAll { $0.id == cand.id }
                            } label: {
                                Image(systemName: "minus.circle")
                                    .foregroundStyle(palette.danger)
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    HStack(spacing: 8) {
                        Picker(OrbitL10n.tr("Provider"), selection: $cand.providerSlug) {
                            ForEach(OrbitAutomationsProviderCatalog.selectableSlugs, id: \.slug) { item in
                                Text(item.label).tag(item.slug)
                            }
                        }
                        .labelsHidden()

                        TextField(OrbitL10n.tr("Model (optional)"), text: $cand.model)
                            .font(.system(size: 12, design: .monospaced))

                        Picker(OrbitL10n.tr("Effort"), selection: $cand.effort) {
                            ForEach(effortOptions, id: \.slug) { opt in
                                Text(opt.label).tag(opt.slug)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 105)
                    }
                }
                .padding(.vertical, 4)
            }

            if arenaCandidates.count < 5 {
                Button {
                    let index = arenaCandidates.count + 1
                    arenaCandidates.append(
                        ArenaCandidateDraft(
                            label: "Candidate \(index)",
                            providerSlug: "antigravity",
                            model: "",
                            effort: ""
                        )
                    )
                } label: {
                    Label(OrbitL10n.tr("Add Candidate"), systemImage: "plus.circle")
                }
            }
        } header: {
            Text("\(OrbitL10n.tr("Arena Candidates")) (\(arenaCandidates.count)/5)")
        }
    }

    @ViewBuilder
    private func batchCsvFormSections(palette: OrbitPalette) -> some View {
        let summary = parsedCsvSummary

        Section {
            HStack {
                Text(
                    summary.columns.isEmpty
                        ? OrbitL10n.tr("Paste CSV with a header row (up to 200 rows)")
                        : OrbitL10n.fmt("%d columns · %d rows detected", summary.columns.count, summary.rowCount)
                )
                .font(.system(size: 12))
                .foregroundStyle(summary.rowCount > 200 ? palette.danger : palette.fgMuted)
                Spacer()
                Button(OrbitL10n.tr("Load CSV File…")) {
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [.commaSeparatedText, .plainText]
                    panel.allowsMultipleSelection = false
                    orbitPresentSheetAnchoredOpenPanel(panel) { url in
                        do {
                            csvContent = try String(contentsOf: url, encoding: .utf8)
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                    }
                }
            }

            TextEditor(text: $csvContent)
                .font(.system(size: 12, design: .monospaced))
                .frame(minHeight: 96, maxHeight: 150)

            if !summary.columns.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(summary.columns, id: \.self) { col in
                            Button("{{\(col)}}") {
                                batchPromptTemplate += " {{\(col)}}"
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }
            }
        } header: {
            Text(OrbitL10n.tr("CSV Dataset"))
        }

        Section(OrbitL10n.tr("Prompt Template & Fan-Out")) {
            TextEditor(text: $batchPromptTemplate)
                .font(.system(size: 12, design: .monospaced))
                .frame(minHeight: 74, maxHeight: 110)

            Picker(OrbitL10n.tr("Provider"), selection: $batchProviderSlug) {
                ForEach(OrbitAutomationsProviderCatalog.selectableSlugs, id: \.slug) { item in
                    Text(item.label).tag(item.slug)
                }
            }

            TextField(OrbitL10n.tr("Model (optional)"), text: $batchModel)

            Stepper(value: $batchMaxConcurrency, in: 1...16) {
                Text("\(OrbitL10n.tr("Max Concurrency")): \(batchMaxConcurrency)")
            }

            Toggle(OrbitL10n.tr("Isolate Each Row in Git Worktree"), isOn: $batchIsolatedWorktree)
        }
    }

    @ViewBuilder
    private func dagFormSections(palette: OrbitPalette) -> some View {
        Section(OrbitL10n.tr("DAG Defaults")) {
            Picker(OrbitL10n.tr("Default Provider"), selection: $dagDefaultProviderSlug) {
                ForEach(OrbitAutomationsProviderCatalog.selectableSlugs, id: \.slug) { item in
                    Text(item.label).tag(item.slug)
                }
            }
            Stepper(value: $dagMaxConcurrency, in: 1...16) {
                Text("\(OrbitL10n.tr("Max Concurrency")): \(dagMaxConcurrency)")
            }
        }

        Section {
            ForEach($dagSteps) { $step in
                let stepPosition = dagSteps.firstIndex(where: { $0.id == step.id }) ?? 0
                let earlierStepIds = dagSteps.prefix(stepPosition)
                    .map { $0.stepId.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }

                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        TextField("step_id", text: $step.stepId)
                            .font(.system(size: 12, design: .monospaced))
                            .frame(width: 120)
                        TextField(OrbitL10n.tr("Step Name"), text: $step.name)
                        if dagSteps.count > 1 {
                            Button {
                                let removedId = step.stepId
                                let targetUuid = step.id
                                dagSteps.removeAll { $0.id == targetUuid }
                                for i in dagSteps.indices {
                                    dagSteps[i].dependsOn.remove(removedId)
                                }
                            } label: {
                                Image(systemName: "minus.circle")
                                    .foregroundStyle(palette.danger)
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    if !earlierStepIds.isEmpty {
                        HStack(spacing: 6) {
                            Text(OrbitL10n.tr("Depends on:"))
                                .font(.system(size: 11))
                                .foregroundStyle(palette.fgMuted)
                            ForEach(earlierStepIds, id: \.self) { depId in
                                let isDep = step.dependsOn.contains(depId)
                                Button {
                                    if isDep {
                                        step.dependsOn.remove(depId)
                                    } else {
                                        step.dependsOn.insert(depId)
                                    }
                                } label: {
                                    Text(depId)
                                        .font(.system(size: 11, weight: isDep ? .semibold : .regular, design: .monospaced))
                                        .foregroundStyle(isDep ? palette.onPrimary : palette.fgSecondary)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2.5)
                                        .background(
                                            isDep ? palette.primary : palette.subtleFill,
                                            in: Capsule()
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    TextEditor(text: $step.promptTemplate)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(minHeight: 62, maxHeight: 96)

                    HStack(spacing: 8) {
                        Picker(OrbitL10n.tr("Provider"), selection: $step.providerSlug) {
                            Text(OrbitL10n.tr("Use Default")).tag("")
                            ForEach(OrbitAutomationsProviderCatalog.selectableSlugs, id: \.slug) { item in
                                Text(item.label).tag(item.slug)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 145)

                        TextField(OrbitL10n.tr("Model"), text: $step.model)
                            .font(.system(size: 12, design: .monospaced))

                        Toggle(OrbitL10n.tr("Worktree"), isOn: $step.isolatedWorktree)
                            .toggleStyle(.checkbox)
                    }
                }
                .padding(.vertical, 6)
            }

            if dagSteps.count < 64 {
                Button {
                    let nextNum = dagSteps.count + 1
                    let prevId = dagSteps.last?.stepId.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    dagSteps.append(
                        DagStepDraft(
                            stepId: "step_\(nextNum)",
                            name: "Step \(nextNum)",
                            dependsOn: prevId.isEmpty ? [] : [prevId],
                            promptTemplate: prevId.isEmpty
                                ? "Describe work for step \(nextNum)."
                                : "Continue using output from {{step.\(prevId).output}}",
                            providerSlug: "",
                            model: "",
                            isolatedWorktree: false,
                            retryCount: 0,
                            timeoutSecs: 600
                        )
                    )
                } label: {
                    Label(OrbitL10n.tr("Add DAG Step"), systemImage: "plus.circle")
                }
            }
        } header: {
            Text("\(OrbitL10n.tr("Pipeline Steps")) (\(dagSteps.count)/64)")
        }
    }

    private func launch() async {
        let cleanCwdCheck = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        let preservedCwd = cwd.trimmingCharacters(in: .newlines)
        let cleanName = runName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !hostId.isEmpty else {
            errorMessage = OrbitL10n.tr("Select a host.")
            return
        }
        guard !cleanCwdCheck.isEmpty else {
            errorMessage = OrbitL10n.tr("Enter a workspace directory.")
            return
        }
        guard let desktop = store.session?.desktop, let core = store.session?.core else { return }

        isLaunching = true
        errorMessage = nil
        defer { isLaunching = false }

        do {
            switch mode {
            case .arena:
                let cleanPrompt = arenaPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleanPrompt.isEmpty else {
                    errorMessage = OrbitL10n.tr("Enter a shared prompt for the Arena candidates.")
                    return
                }
                guard arenaCandidates.count >= 2 else {
                    errorMessage = OrbitL10n.tr("Configure at least 2 Arena candidates.")
                    return
                }
                let candidates = arenaCandidates.enumerated().map { idx, cand in
                    let lbl = cand.label.trimmingCharacters(in: .whitespacesAndNewlines)
                    let m = cand.model.trimmingCharacters(in: .whitespacesAndNewlines)
                    let eff = cand.effort.trimmingCharacters(in: .whitespacesAndNewlines)
                    return OrbitStartBestOfNPayload.Candidate(
                        label: lbl.isEmpty ? "Candidate \(idx + 1)" : lbl,
                        provider: cand.providerSlug,
                        model: m.isEmpty ? nil : m,
                        effort: eff.isEmpty ? nil : eff
                    )
                }
                let verify = arenaVerifyCommand.trimmingCharacters(in: .whitespacesAndNewlines)
                let req = OrbitStartBestOfNPayload(
                    hostId: hostId,
                    name: cleanName.isEmpty ? OrbitL10n.tr("Arena Bakeoff") : cleanName,
                    cwd: preservedCwd,
                    prompt: cleanPrompt,
                    candidates: candidates,
                    mode: sessionModeSlug,
                    verifyCommand: verify.isEmpty ? nil : verify
                )
                let data = try JSONEncoder().encode(req)
                guard let reqJson = String(data: data, encoding: .utf8) else { return }
                _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try desktop.startBestOfNJson(reqJson: reqJson)
                }
                await store.fleet.refreshHostDetail(hostId: hostId, core: core)
                store.showToast(OrbitL10n.fmt("Started Arena: %@", req.name), style: .success)
                onDismiss()

            case .batchCsv:
                let cleanCsv = csvContent.trimmingCharacters(in: .whitespacesAndNewlines)
                let cleanTemplate = batchPromptTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleanCsv.isEmpty, parsedCsvSummary.rowCount > 0 else {
                    errorMessage = OrbitL10n.tr("Provide CSV content with a header row and at least 1 data row.")
                    return
                }
                guard parsedCsvSummary.rowCount <= 200 else {
                    errorMessage = OrbitL10n.tr("CSV Batch Fan-Out supports up to 200 rows per run.")
                    return
                }
                guard !cleanTemplate.isEmpty else {
                    errorMessage = OrbitL10n.tr("Enter a prompt template.")
                    return
                }
                let m = batchModel.trimmingCharacters(in: .whitespacesAndNewlines)
                let req = OrbitStartBatchFanoutPayload(
                    hostId: hostId,
                    name: cleanName.isEmpty ? OrbitL10n.tr("CSV Batch Run") : cleanName,
                    cwd: preservedCwd,
                    csvContent: cleanCsv,
                    promptTemplate: cleanTemplate,
                    provider: batchProviderSlug,
                    model: m.isEmpty ? nil : m,
                    mode: sessionModeSlug,
                    maxConcurrency: UInt32(max(1, min(16, batchMaxConcurrency))),
                    isolatedWorktree: batchIsolatedWorktree
                )
                let data = try JSONEncoder().encode(req)
                guard let reqJson = String(data: data, encoding: .utf8) else { return }
                _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try desktop.startBatchFanoutJson(reqJson: reqJson)
                }
                await store.fleet.refreshHostDetail(hostId: hostId, core: core)
                store.showToast(OrbitL10n.fmt("Started Batch Fan-Out: %@", req.name), style: .success)
                onDismiss()

            case .dag:
                var seenIds: Set<String> = []
                var steps: [OrbitStartDagWorkflowPayload.Step] = []
                for step in dagSteps {
                    let sid = step.stepId.trimmingCharacters(in: .whitespacesAndNewlines)
                    let sname = step.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    let sprompt = step.promptTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !sid.isEmpty else {
                        errorMessage = OrbitL10n.tr("Every DAG step requires a non-empty step_id.")
                        return
                    }
                    guard seenIds.insert(sid).inserted else {
                        errorMessage = OrbitL10n.fmt("Duplicate DAG step_id: %@", sid)
                        return
                    }
                    guard !sprompt.isEmpty else {
                        errorMessage = OrbitL10n.fmt("Step \"%@\" requires a prompt template.", sid)
                        return
                    }
                    let deps = Array(step.dependsOn.filter { $0 != sid }).sorted()
                    let prov = step.providerSlug.trimmingCharacters(in: .whitespacesAndNewlines)
                    let mod = step.model.trimmingCharacters(in: .whitespacesAndNewlines)
                    steps.append(
                        OrbitStartDagWorkflowPayload.Step(
                            stepId: sid,
                            name: sname.isEmpty ? sid : sname,
                            dependsOn: deps,
                            promptTemplate: sprompt,
                            provider: prov.isEmpty ? nil : prov,
                            model: mod.isEmpty ? nil : mod,
                            isolatedWorktree: step.isolatedWorktree,
                            retryCount: UInt32(max(0, step.retryCount)),
                            timeoutSecs: UInt64(max(60, step.timeoutSecs))
                        )
                    )
                }

                let req = OrbitStartDagWorkflowPayload(
                    hostId: hostId,
                    name: cleanName.isEmpty ? OrbitL10n.tr("DAG Pipeline") : cleanName,
                    cwd: preservedCwd,
                    steps: steps,
                    defaultProvider: dagDefaultProviderSlug,
                    defaultMode: sessionModeSlug,
                    maxConcurrency: UInt32(max(1, min(16, dagMaxConcurrency)))
                )
                let data = try JSONEncoder().encode(req)
                guard let reqJson = String(data: data, encoding: .utf8) else { return }
                _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try desktop.startDagWorkflowJson(reqJson: reqJson)
                }
                await store.fleet.refreshHostDetail(hostId: hostId, core: core)
                store.showToast(OrbitL10n.fmt("Started DAG Workflow: %@", req.name), style: .success)
                onDismiss()
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
