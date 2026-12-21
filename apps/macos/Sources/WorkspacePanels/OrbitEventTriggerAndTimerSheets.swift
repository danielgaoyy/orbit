import AppKit
import OrbitAppleDesign
import SwiftUI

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
                    Text(OrbitL10n.fmt("Variables: %@", "{{event}}, {{repo}}, {{actor}}, {{title}}, {{url}}, {{body}}"))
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
        .orbitSheetBackdropDismissDisabled(isSaving)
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
        .orbitSheetBackdropDismissDisabled(isCreating)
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
