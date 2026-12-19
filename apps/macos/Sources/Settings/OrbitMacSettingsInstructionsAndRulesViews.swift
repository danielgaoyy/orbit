import AppKit
import Foundation
import SwiftUI

// MARK: - Split-Pane AGENTS.md Editor & Path-Scoped Rules Wire DTOs

private struct WireInstructionFileEntry: Decodable, Equatable, Identifiable, Sendable {
    let id: String
    let path: String
    let relative_path: String
    let filename: String
    let scope: String
    let provider_hint: String?
    let precedence_order: UInt32
    let exists: Bool
    let size_bytes: UInt64?
    let approx_tokens: UInt32?
    let etag: String?
    let preview: String?
    let imports: [String]?
}

private struct WireInstructionFilesSnapshot: Decodable, Equatable, Sendable {
    let host_id: String
    let cwd: String
    let files: [WireInstructionFileEntry]
    let total_tokens: UInt32
    let merged_preview: String
}

private struct WireInstructionFileContent: Decodable, Equatable, Sendable {
    let host_id: String
    let cwd: String
    let path: String
    let content: String
    let etag: String?
    let exists: Bool
}

private struct WireInstructionFileSaved: Decodable, Equatable, Sendable {
    let etag: String
    let size_bytes: UInt64
    let approx_tokens: UInt32
}

struct OrbitWirePathScopedRule: Decodable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let description: String?
    let scope: String
    let path: String
    let relative_path: String
    let trigger_mode: String
    let globs: [String]?
    let enabled: Bool?
    let body: String?
    let approx_tokens: UInt32?
    let etag: String?
}

private struct WirePathRulesSnapshot: Decodable, Equatable, Sendable {
    let host_id: String
    let cwd: String
    let rules: [OrbitWirePathScopedRule]
    let total_always_tokens: UInt32
    let token_budget_warning: Bool
}

struct OrbitWireUpsertPathRuleRequest: Encodable {
    let host_id: String
    let cwd: String
    let scope: String
    let name: String
    let description: String
    let trigger_mode: String
    let globs: [String]
    let enabled: Bool
    let body: String
    let expected_etag: String?
}

// MARK: - Context Tab: Split-Pane AGENTS.md Editor & Path-Scoped Rules CRUD

struct OrbitInstructionsAndPathRulesTab: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String
    let cwd: String
    @Binding var mode: OrbitInstructionsSubMode
    var highlightedSettingId: String? = nil
    var jumpNonce: UInt64 = 0

    @Environment(\.orbitPalette) private var palette
    @Environment(\.orbitSettingsIsVisible) private var isSettingsVisible
    private let l10n = OrbitLocalizationState.shared

    @State private var isLoading: Bool = false
    @State private var errorMessage: String?

    // Instructions Editor State
    @State private var instructionsSnapshot: WireInstructionFilesSnapshot?
    @State private var selectedFilePath: String?
    @State private var loadedContent: String = ""
    @State private var draftContent: String = ""
    @State private var currentEtag: String?
    @State private var fileExistsOnDisk: Bool = false
    @State private var isSavingFile: Bool = false
    @State private var etagConflictDetected: Bool = false

    // Path Rules State
    @State private var rulesSnapshot: WirePathRulesSnapshot?
    @State private var isRuleEditorOpen: Bool = false
    @State private var editingRule: OrbitWirePathScopedRule?
    @State private var deleteRuleTarget: OrbitWirePathScopedRule?

    private var isDirty: Bool { draftContent != loadedContent }

    var body: some View {
        let _ = l10n.revision

        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Picker("", selection: $mode) {
                    ForEach(OrbitInstructionsSubMode.allCases) { item in
                        Text(item.title).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 360)
                .orbitSettingsHighlight(
                    active: highlightedSettingId == "settings.subTabInstructions"
                        || highlightedSettingId == "settings.subTabRules",
                    accent: nil
                )

                Spacer()

                if isLoading || isSavingFile {
                    ProgressView().controlSize(.small)
                }

                if mode == .instructions, let snap = instructionsSnapshot {
                    OrbitSettingsStatusBadge(text: "~\(snap.total_tokens) tok total", tone: .info)
                    Button(OrbitL10n.tr("Copy Merged")) {
                        OrbitSettingsPasteboard.copy(snap.merged_preview)
                        store.showToast(OrbitL10n.tr("Copied merged instructions"), style: .success)
                    }
                    .controlSize(.small)
                    .orbitSettingsHighlight(active: highlightedSettingId == "context.copyMerged", accent: nil)
                } else if mode == .pathRules {
                    Button {
                        editingRule = nil
                        isRuleEditorOpen = true
                    } label: {
                        Label(OrbitL10n.tr("New Rule"), systemImage: "plus")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 8)

            if let errorMessage {
                OrbitSettingsFeedbackBanner(
                    message: errorMessage,
                    tone: .danger,
                    onRetry: { Task { @MainActor in await reload() } },
                    onDismiss: { self.errorMessage = nil }
                )
                .padding(.horizontal, 18)
                .padding(.bottom, 8)
            }

            if mode == .instructions {
                instructionsSplitPane
            } else {
                OrbitSettingsScrollContainer(highlightedSettingId: highlightedSettingId, jumpNonce: jumpNonce) {
                    pathRulesForm
                }
            }
        }
        .task(id: "\(isSettingsVisible)::\(hostId)::\(cwd)::\(mode.rawValue)") {
            guard isSettingsVisible else { return }
            await reload()
        }
        .sheet(isPresented: $isRuleEditorOpen) {
            OrbitPathRuleEditorSheet(hostId: hostId, cwd: cwd, existing: editingRule) { req in
                try await savePathRule(req)
                isRuleEditorOpen = false
            } onCancel: {
                isRuleEditorOpen = false
            }
        }
        .confirmationDialog(
            OrbitL10n.tr("Delete Path-Scoped Rule?"),
            isPresented: Binding(
                get: { deleteRuleTarget != nil },
                set: { if !$0 { deleteRuleTarget = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let rule = deleteRuleTarget {
                Button(OrbitL10n.tr("Delete"), role: .destructive) {
                    Task { @MainActor in await deletePathRule(rule) }
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) { deleteRuleTarget = nil }
        }
    }

    private var instructionsSplitPane: some View {
        HSplitView {
            List(selection: $selectedFilePath) {
                let files = instructionsSnapshot?.files ?? []
                if files.isEmpty {
                    Text(OrbitL10n.tr("No instruction files found for this workspace."))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(files) { file in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(file.filename)
                                    .font(.system(size: 12, weight: .semibold))
                                    .lineLimit(1)
                                Spacer()
                                OrbitSettingsStatusBadge(text: scopeDisplay(file.scope))
                            }
                            Text(file.relative_path)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            HStack(spacing: 6) {
                                if !file.exists {
                                    OrbitSettingsStatusBadge(text: OrbitL10n.tr("Not created"), tone: .warning)
                                } else {
                                    Text("~\(file.approx_tokens ?? 0) tok")
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                                if let imports = file.imports, !imports.isEmpty {
                                    Text("@\(imports.count)")
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(palette.accentSky)
                                }
                            }
                        }
                        .padding(.vertical, 3)
                        .tag(file.path)
                    }
                }
            }
            .listStyle(.inset)
            .frame(minWidth: 210, idealWidth: 240, maxWidth: 290)
            .onChange(of: selectedFilePath) { _, nextPath in
                if let nextPath {
                    Task { @MainActor in await readInstructionFile(path: nextPath) }
                }
            }

            VStack(spacing: 0) {
                if let path = selectedFilePath {
                    let meta = instructionsSnapshot?.files.first(where: { $0.path == path })
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 6) {
                                Text(meta?.filename ?? OrbitPathLogic.basename(path))
                                    .font(.system(size: 13, weight: .semibold))
                                if isDirty {
                                    Circle().fill(palette.warning).frame(width: 6, height: 6)
                                }
                                if let scope = meta?.scope {
                                    OrbitSettingsStatusBadge(text: scopeDisplay(scope))
                                }
                            }
                            Text(path)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer()
                        if !fileExistsOnDisk && draftContent.isEmpty {
                            Button(OrbitL10n.tr("Insert Template")) {
                                draftContent = "# AGENTS.md\n\n## Project Guidelines\n- Keep changes minimal and verified.\n- Run tests before reporting completion.\n"
                            }
                            .controlSize(.small)
                        }
                        Button(OrbitL10n.tr("Save")) {
                            Task { @MainActor in await saveInstructionFile(path: path, forceOverwrite: false) }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .keyboardShortcut("s", modifiers: .command)
                        .disabled(isSavingFile || (!isDirty && fileExistsOnDisk))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)

                    if etagConflictDetected {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(palette.warning)
                            Text(OrbitL10n.tr("This file changed on disk since you opened it (ETag mismatch)."))
                                .font(.system(size: 12))
                            Spacer()
                            Button(OrbitL10n.tr("Reload Disk")) {
                                etagConflictDetected = false
                                Task { @MainActor in await readInstructionFile(path: path) }
                            }
                            .controlSize(.small)
                            Button(OrbitL10n.tr("Overwrite Disk"), role: .destructive) {
                                etagConflictDetected = false
                                Task { @MainActor in await saveInstructionFile(path: path, forceOverwrite: true) }
                            }
                            .controlSize(.small)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(palette.warning.opacity(0.14))
                    }

                    OrbitMacHairline()

                    TextEditor(text: $draftContent)
                        .font(.system(size: 12.5, design: .monospaced))
                        .padding(6)

                    OrbitMacHairline()

                    HStack(spacing: 12) {
                        let lineCount = max(1, draftContent.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count)
                        let kb = Double(draftContent.utf8.count) / 1024.0
                        let tokens = OrbitSettingsFormatters.estimateTokens(draftContent)
                        Text(OrbitL10n.fmt("%d lines · %.1f KB · ~%d tokens", lineCount, kb, tokens))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if let imports = meta?.imports, !imports.isEmpty {
                            Text("Imports: \(imports.joined(separator: ", "))")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(palette.accentSky)
                                .lineLimit(1)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                } else {
                    VStack(spacing: 6) {
                        Text(OrbitL10n.tr("Select an instruction file to view or edit"))
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var pathRulesForm: some View {
        let alwaysTokens = Int(rulesSnapshot?.total_always_tokens ?? 0)
        let hardCap = 24_000
        let warnCap = 8_000
        let fraction = min(1.0, Double(alwaysTokens) / Double(hardCap))
        let gaugeColor: Color = alwaysTokens >= hardCap ? palette.danger : (alwaysTokens >= warnCap ? palette.warning : palette.direct)
        let rules = rulesSnapshot?.rules ?? []
        let triggerModes = ["always", "glob_auto_attach", "agent_decided", "manual"]

        return Form {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(OrbitL10n.tr("Always-Applied Rules Token Budget"))
                            .font(.system(size: 12, weight: .semibold))
                        Spacer()
                        Text("\(alwaysTokens) / \(hardCap) tokens")
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundStyle(gaugeColor)
                    }
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(palette.subtleFill)
                            Capsule()
                                .fill(gaugeColor)
                                .frame(width: max(4, geo.size.width * CGFloat(fraction)))
                        }
                    }
                    .frame(height: 6)
                    if alwaysTokens >= warnCap {
                        Text(OrbitL10n.tr("Consider converting large always-applied rules to Glob Auto-Attach to preserve context window."))
                            .font(.system(size: 11))
                            .foregroundStyle(palette.warning)
                    }
                }
                .padding(.vertical, 3)
            } header: {
                Text(OrbitL10n.tr("Token Budget"))
            }
            .orbitSettingsScrollAnchor("context.ruleBudget", highlightedId: highlightedSettingId)

            if rules.isEmpty {
                Section {
                    Text(OrbitL10n.tr("No path-scoped rules discovered (.orbit/rules, .claude/rules, .cursor/rules)."))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(triggerModes, id: \.self) { trigger in
                    let group = rules.filter { $0.trigger_mode == trigger }
                    if !group.isEmpty {
                        Section {
                            ForEach(group) { rule in
                                HStack(spacing: 10) {
                                    Toggle("", isOn: Binding(
                                        get: { rule.enabled ?? true },
                                        set: { nextEnabled in
                                            let req = OrbitWireUpsertPathRuleRequest(
                                                host_id: hostId,
                                                cwd: cwd,
                                                scope: rule.scope,
                                                name: rule.name,
                                                description: rule.description ?? "",
                                                trigger_mode: rule.trigger_mode,
                                                globs: rule.globs ?? [],
                                                enabled: nextEnabled,
                                                body: rule.body ?? "",
                                                expected_etag: rule.etag
                                            )
                                            Task { @MainActor in await togglePathRuleInline(req) }
                                        }
                                    ))
                                    .labelsHidden()
                                    .toggleStyle(.switch)
                                    .controlSize(.small)

                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack(spacing: 6) {
                                            Text(rule.name).font(.system(size: 13, weight: .semibold))
                                            OrbitSettingsStatusBadge(text: ruleScopeBadge(rule.scope))
                                            OrbitSettingsStatusBadge(text: "~\(rule.approx_tokens ?? 0) tok", tone: .info)
                                        }
                                        if let globs = rule.globs, !globs.isEmpty {
                                            Text(globs.joined(separator: ", "))
                                                .font(.system(size: 11, design: .monospaced))
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        } else if let desc = rule.description, !desc.isEmpty {
                                            Text(desc)
                                                .font(.system(size: 11))
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                    Spacer()
                                    Button(OrbitL10n.tr("Edit")) {
                                        editingRule = rule
                                        isRuleEditorOpen = true
                                    }
                                    .controlSize(.small)
                                    Button(role: .destructive) {
                                        deleteRuleTarget = rule
                                    } label: {
                                        Image(systemName: "trash")
                                    }
                                    .controlSize(.small)
                                }
                                .padding(.vertical, 2)
                            }
                        } header: {
                            Text("\(triggerDisplayName(trigger)) (\(group.count))")
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: Formatting & RPCs

    private func scopeDisplay(_ raw: String) -> String {
        switch raw {
        case "global_user": return "Global"
        case "repo_root": return "Repo"
        case "ancestor_dir": return "Ancestor"
        case "workspace_dir": return "Local"
        case "local_override": return "Override"
        default: return raw
        }
    }

    private func ruleScopeBadge(_ raw: String) -> String {
        switch raw {
        case "project_orbit": return ".orbit"
        case "project_claude": return ".claude"
        case "project_cursor": return ".cursor"
        case "user_global": return "Global"
        default: return raw
        }
    }

    private func triggerDisplayName(_ raw: String) -> String {
        switch raw {
        case "always": return OrbitL10n.tr("Always Applied")
        case "glob_auto_attach": return OrbitL10n.tr("Glob Auto-Attach")
        case "agent_decided": return OrbitL10n.tr("Agent Decided")
        case "manual": return OrbitL10n.tr("Manual (@mention)")
        default: return raw
        }
    }

    private func reload() async {
        guard !cwd.isEmpty else { return }
        if mode == .instructions {
            await loadInstructionsList()
        } else {
            await loadPathRules()
        }
    }

    private func loadInstructionsList() async {
        guard let desktop = store.session?.desktop else { return }
        isLoading = true
        errorMessage = nil
        let payload = ["host_id": hostId, "cwd": cwd]
        do {
            let reqData = try JSONSerialization.data(withJSONObject: payload)
            guard let reqJson = String(data: reqData, encoding: .utf8) else {
                isLoading = false
                return
            }
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.listInstructionFilesJson(reqJson: reqJson)
            }
            if let data = raw.data(using: .utf8) {
                let snap = try JSONDecoder().decode(WireInstructionFilesSnapshot.self, from: data)
                instructionsSnapshot = snap
                if selectedFilePath == nil || !snap.files.contains(where: { $0.path == selectedFilePath }) {
                    selectedFilePath = snap.files.first(where: \.exists)?.path ?? snap.files.first?.path
                }
                if let path = selectedFilePath {
                    await readInstructionFile(path: path)
                }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    private func readInstructionFile(path: String) async {
        guard let desktop = store.session?.desktop else { return }
        etagConflictDetected = false
        let payload = ["host_id": hostId, "cwd": cwd, "path": path]
        do {
            let reqData = try JSONSerialization.data(withJSONObject: payload)
            guard let reqJson = String(data: reqData, encoding: .utf8) else { return }
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.readInstructionFileJson(reqJson: reqJson)
            }
            if let data = raw.data(using: .utf8) {
                let contentView = try JSONDecoder().decode(WireInstructionFileContent.self, from: data)
                loadedContent = contentView.content
                draftContent = contentView.content
                currentEtag = contentView.etag
                fileExistsOnDisk = contentView.exists
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func saveInstructionFile(path: String, forceOverwrite: Bool) async {
        guard let desktop = store.session?.desktop else { return }
        isSavingFile = true
        errorMessage = nil
        defer { isSavingFile = false }
        var payload: [String: Any] = [
            "host_id": hostId,
            "cwd": cwd,
            "path": path,
            "content": draftContent,
        ]
        if !forceOverwrite, let etag = currentEtag {
            payload["expected_etag"] = etag
        }
        do {
            let reqData = try JSONSerialization.data(withJSONObject: payload)
            guard let reqJson = String(data: reqData, encoding: .utf8) else { return }
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.saveInstructionFileJson(reqJson: reqJson)
            }
            if let data = raw.data(using: .utf8) {
                let saved = try JSONDecoder().decode(WireInstructionFileSaved.self, from: data)
                currentEtag = saved.etag
                loadedContent = draftContent
                fileExistsOnDisk = true
                etagConflictDetected = false
            }
            store.showToast(OrbitL10n.tr("Saved instruction file"), style: .success)
            await loadInstructionsList()
        } catch {
            let msg = error.localizedDescription
            if msg.lowercased().contains("etag") || msg.lowercased().contains("conflict") || msg.lowercased().contains("modified") {
                etagConflictDetected = true
            } else {
                errorMessage = msg
                store.showToast(msg, style: .error)
            }
        }
    }

    private func loadPathRules() async {
        guard let desktop = store.session?.desktop else { return }
        isLoading = true
        errorMessage = nil
        let hid = hostId
        let targetCwd = cwd
        do {
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.listPathRulesJson(hostId: hid, cwd: targetCwd)
            }
            if let data = raw.data(using: .utf8) {
                rulesSnapshot = try JSONDecoder().decode(WirePathRulesSnapshot.self, from: data)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    private func togglePathRuleInline(_ req: OrbitWireUpsertPathRuleRequest) async {
        do {
            try await savePathRule(req)
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func savePathRule(_ req: OrbitWireUpsertPathRuleRequest) async throws {
        guard let desktop = store.session?.desktop else { return }
        let data = try JSONEncoder().encode(req)
        guard let json = String(data: data, encoding: .utf8) else { return }
        let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
            try desktop.upsertPathRuleJson(reqJson: json)
        }
        if let rData = raw.data(using: .utf8),
           let snap = try? JSONDecoder().decode(WirePathRulesSnapshot.self, from: rData) {
            rulesSnapshot = snap
        } else {
            await loadPathRules()
        }
        store.showToast(OrbitL10n.tr("Saved path-scoped rule"), style: .success)
    }

    private func deletePathRule(_ rule: OrbitWirePathScopedRule) async {
        guard let desktop = store.session?.desktop else { return }
        defer { deleteRuleTarget = nil }
        let payload = ["host_id": hostId, "cwd": cwd, "path": rule.path]
        do {
            let reqData = try JSONSerialization.data(withJSONObject: payload)
            guard let reqJson = String(data: reqData, encoding: .utf8) else { return }
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.deletePathRuleJson(reqJson: reqJson)
            }
            await loadPathRules()
            store.showToast(OrbitL10n.tr("Deleted path-scoped rule"), style: .info)
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }
}
