import AppKit
import OrbitAppleDesign
import OrbitCoreFFI
import SwiftUI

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
    @State private var cronPreviewText: String
    @State private var cronPreviewIsError: Bool = false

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
        let initialCron = editingSchedule?.cronExpr ?? prefillTemplate?.cronExpr ?? "0 9 * * 1-5"
        _cronExpr = State(initialValue: initialCron)
        _cronPreviewText = State(initialValue: OrbitAutomationsProviderCatalog.describeCronExpression(initialCron))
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
                        Text(cronPreviewText)
                            .font(.system(size: 11))
                            .foregroundStyle(cronPreviewIsError ? palette.danger : palette.fgMuted)
                            .task(id: cronExpr) {
                                let raw = cronExpr.trimmingCharacters(in: .whitespacesAndNewlines)
                                let validation = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                                    OrbitCoreFFI.validateCronExpr(expr: raw)
                                }
                                guard !Task.isCancelled else { return }
                                if validation.valid {
                                    cronPreviewIsError = false
                                    cronPreviewText = validation.description
                                        ?? OrbitAutomationsProviderCatalog.describeCronExpression(validation.normalized ?? raw)
                                } else {
                                    cronPreviewIsError = true
                                    cronPreviewText = validation.error
                                        ?? OrbitL10n.tr("Expected 5-field cron (min hour dom month dow)")
                                }
                            }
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
        .orbitSheetBackdropDismissDisabled(isSaving)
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

    /// Waits with bounded polling for a newly dispatched `create_schedule` RPC to appear in the
    /// host detail snapshot so a disabled-on-create schedule can be paused deterministically.
    private func awaitCreatedSchedule(
        hostId targetHostId: String,
        existingIds: Set<String>,
        name cleanName: String,
        cronExpr cleanCron: String,
        core: OrbitMobileCore
    ) async -> FfiScheduleSpec? {
        for attempt in 0..<20 {
            guard !Task.isCancelled else { return nil }
            await store.fleet.refreshHostDetail(hostId: targetHostId, core: core)
            let schedules = store.fleet.detail(forHostId: targetHostId)?.schedules ?? []
            let newlyAdded = schedules.filter { !existingIds.contains($0.scheduleId) }
            if let exact = newlyAdded.first(where: { $0.name == cleanName && $0.cronExpr == cleanCron }) {
                return exact
            }
            if newlyAdded.count == 1, let only = newlyAdded.first, only.name == cleanName {
                return only
            }
            if attempt < 19 {
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        return nil
    }

    private func submit() async {
        guard !isSaving else { return }
        isSaving = true
        errorMessage = nil
        defer { isSaving = false }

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
        let cronValidation = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            OrbitCoreFFI.validateCronExpr(expr: cleanCron)
        }
        guard cronValidation.valid else {
            errorMessage = cronValidation.error ?? OrbitL10n.tr("Enter a valid 5-field cron expression.")
            return
        }
        let normalizedCron = cronValidation.normalized ?? cleanCron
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

        do {
            if let existing = editingSchedule {
                let req = FfiUpdateScheduleRequest(
                    hostId: hostId,
                    scheduleId: existing.scheduleId,
                    name: cleanName,
                    cronExpr: normalizedCron,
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

                let targetHostId = hostId
                if !enabled {
                    // Snapshot current schedule IDs freshly before dispatching create so we can
                    // unambiguously identify and pause the newly created schedule.
                    await store.fleet.refreshHostDetail(hostId: targetHostId, core: core)
                }
                let existingIds = Set((store.fleet.detail(forHostId: targetHostId)?.schedules ?? []).map(\.scheduleId))
                let req = OrbitCreateScheduleJsonRequest(
                    hostId: targetHostId,
                    name: cleanName,
                    cronExpr: normalizedCron,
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

                if !enabled {
                    if let created = await awaitCreatedSchedule(
                        hostId: targetHostId,
                        existingIds: existingIds,
                        name: cleanName,
                        cronExpr: normalizedCron,
                        core: core
                    ) {
                        let createdScheduleId = created.scheduleId
                        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                            core.pauseSchedule(hostId: targetHostId, scheduleId: createdScheduleId)
                        }
                        // Confirm paused state in host detail after async wire dispatch.
                        for pauseAttempt in 0..<8 {
                            await store.fleet.refreshHostDetail(hostId: targetHostId, core: core)
                            if store.fleet.detail(forHostId: targetHostId)?.schedules.first(where: {
                                $0.scheduleId == createdScheduleId
                            })?.status == .paused {
                                break
                            }
                            if pauseAttempt < 7 {
                                try? await Task.sleep(for: .milliseconds(80))
                            }
                        }
                        store.showToast(OrbitL10n.fmt("Created paused schedule %@", cleanName), style: .success)
                    } else {
                        await store.fleet.refreshHostDetail(hostId: targetHostId, core: core)
                        store.showToast(
                            OrbitL10n.fmt("Created schedule %@ — pause it manually if it started active", cleanName),
                            style: .warning
                        )
                    }
                } else {
                    await store.fleet.refreshHostDetail(hostId: targetHostId, core: core)
                    store.showToast(OrbitL10n.fmt("Created schedule %@", cleanName), style: .success)
                }
                onDismiss()
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
