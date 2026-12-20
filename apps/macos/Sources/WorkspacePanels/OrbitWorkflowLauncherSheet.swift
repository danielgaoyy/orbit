import AppKit
import OrbitAppleDesign
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Sheet 4: 3-Mode Workflow Launcher (`OrbitMacWorkflowLauncherSheet`)

struct OrbitMacWorkflowLauncherSheet: View {
    private static let maxCsvFileBytes: Int = 2 * 1024 * 1024

    private enum CsvReadError: LocalizedError {
        case fileTooLarge(limitBytes: Int)
        case invalidUtf8

        var errorDescription: String? {
            switch self {
            case .fileTooLarge(let limitBytes):
                let megabytes = max(1, limitBytes / (1024 * 1024))
                return OrbitL10n.fmt("CSV file exceeds the %d MB limit.", megabytes)
            case .invalidUtf8:
                return OrbitL10n.tr("CSV file must be valid UTF-8 text.")
            }
        }
    }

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

    private struct PriorDagStepChoice: Identifiable {
        let id: UUID
        let stepId: String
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
    @State private var isLoadingCsvFile: Bool = false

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

    private static func readBoundedCsvFile(at url: URL, maxBytes: Int) throws -> String {
        if let fileSize = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
           fileSize > maxBytes
        {
            throw CsvReadError.fileTooLarge(limitBytes: maxBytes)
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maxBytes + 1) ?? Data()
        if data.count > maxBytes {
            throw CsvReadError.fileTooLarge(limitBytes: maxBytes)
        }
        guard let decoded = String(data: data, encoding: .utf8) else {
            throw CsvReadError.invalidUtf8
        }
        return decoded
    }

    private func loadCsvFile(from url: URL) {
        let limit = Self.maxCsvFileBytes
        isLoadingCsvFile = true
        errorMessage = nil
        Task { @MainActor in
            defer { isLoadingCsvFile = false }
            do {
                let text = try await Task.detached(priority: .userInitiated) {
                    try Self.readBoundedCsvFile(at: url, maxBytes: limit)
                }.value
                csvContent = text
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func stepIdBinding(for stepUuid: UUID) -> Binding<String> {
        Binding(
            get: {
                dagSteps.first(where: { $0.id == stepUuid })?.stepId ?? ""
            },
            set: { newValue in
                guard let idx = dagSteps.firstIndex(where: { $0.id == stepUuid }) else { return }
                let oldRaw = dagSteps[idx].stepId
                let oldTrimmed = oldRaw.trimmingCharacters(in: .whitespacesAndNewlines)
                let newTrimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                dagSteps[idx].stepId = newValue

                guard oldTrimmed != newTrimmed, !oldTrimmed.isEmpty else { return }
                // Propagate step_id renames to downstream steps so dependencies never go stale.
                if idx + 1 < dagSteps.count {
                    for downstreamIndex in (idx + 1)..<dagSteps.count {
                        let hadRaw = dagSteps[downstreamIndex].dependsOn.remove(oldRaw) != nil
                        let hadTrimmed = dagSteps[downstreamIndex].dependsOn.remove(oldTrimmed) != nil
                        if (hadRaw || hadTrimmed) && !newTrimmed.isEmpty {
                            dagSteps[downstreamIndex].dependsOn.insert(newTrimmed)
                        }
                    }
                }
            }
        )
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
                .disabled(isLaunching || isLoadingCsvFile)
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
                        ? OrbitL10n.tr("Paste CSV with a header row (up to 200 rows, max 2 MB)")
                        : OrbitL10n.fmt("%d columns · %d rows detected", summary.columns.count, summary.rowCount)
                )
                .font(.system(size: 12))
                .foregroundStyle(summary.rowCount > 200 ? palette.danger : palette.fgMuted)
                Spacer()
                Button(isLoadingCsvFile ? OrbitL10n.tr("Loading…") : OrbitL10n.tr("Load CSV File…")) {
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [.commaSeparatedText, .plainText]
                    panel.allowsMultipleSelection = false
                    orbitPresentSheetAnchoredOpenPanel(panel) { url in
                        loadCsvFile(from: url)
                    }
                }
                .disabled(isLoadingCsvFile)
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
                let earlierSteps: [PriorDagStepChoice] = dagSteps.prefix(stepPosition).compactMap { prior in
                    let trimmed = prior.stepId.trimmingCharacters(in: .whitespacesAndNewlines)
                    return trimmed.isEmpty ? nil : PriorDagStepChoice(id: prior.id, stepId: trimmed)
                }

                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        TextField("step_id", text: stepIdBinding(for: step.id))
                            .font(.system(size: 12, design: .monospaced))
                            .frame(width: 120)
                        TextField(OrbitL10n.tr("Step Name"), text: $step.name)
                        if dagSteps.count > 1 {
                            Button {
                                let removedRaw = step.stepId
                                let removedTrimmed = removedRaw.trimmingCharacters(in: .whitespacesAndNewlines)
                                let targetUuid = step.id
                                dagSteps.removeAll { $0.id == targetUuid }
                                for i in dagSteps.indices {
                                    dagSteps[i].dependsOn.remove(removedRaw)
                                    dagSteps[i].dependsOn.remove(removedTrimmed)
                                }
                            } label: {
                                Image(systemName: "minus.circle")
                                    .foregroundStyle(palette.danger)
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    if !earlierSteps.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                Text(OrbitL10n.tr("Depends on:"))
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.fgMuted)
                                ForEach(earlierSteps) { dep in
                                    let depId = dep.stepId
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
                for step in dagSteps {
                    let sid = step.stepId.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !sid.isEmpty else {
                        errorMessage = OrbitL10n.tr("Every DAG step requires a non-empty step_id.")
                        return
                    }
                    guard seenIds.insert(sid).inserted else {
                        errorMessage = OrbitL10n.fmt("Duplicate DAG step_id: %@", sid)
                        return
                    }
                }

                let validStepIds = seenIds
                var steps: [OrbitStartDagWorkflowPayload.Step] = []
                for step in dagSteps {
                    let sid = step.stepId.trimmingCharacters(in: .whitespacesAndNewlines)
                    let sname = step.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    let sprompt = step.promptTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !sprompt.isEmpty else {
                        errorMessage = OrbitL10n.fmt("Step \"%@\" requires a prompt template.", sid)
                        return
                    }
                    // Prune self-references and any stale/nonexistent dependency step IDs.
                    let deps = Array(
                        Set(
                            step.dependsOn
                                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                                .filter { $0 != sid && validStepIds.contains($0) }
                        )
                    ).sorted()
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
