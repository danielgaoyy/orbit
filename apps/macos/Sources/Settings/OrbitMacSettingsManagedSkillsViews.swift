import Foundation
import SwiftUI

// MARK: - Managed Skills Wire DTOs

private struct WireManagedSkillContent: Decodable, Equatable, Sendable {
    let skill_id: String
    let content: String
    let etag: String
}

struct OrbitWireUpsertManagedSkillRequest: Encodable {
    let host_id: String
    let scope: String
    let cwd: String?
    let slug: String
    let name: String
    let description: String
    let content: String
    let enabled: Bool
    let expected_etag: String?
    let create_only: Bool
}

struct OrbitWireImportManagedSkillRequest: Encodable {
    let host_id: String
    let scope: String
    let cwd: String?
    let source_markdown_or_path: String
    let slug_override: String?
    let expected_etag: String?
    let create_only: Bool
}

// MARK: - Context Tab: Orchestration Skills & Managed Skills CRUD / Import / Fork

struct OrbitSkillsManagementTab: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String
    let cwd: String
    var highlightedSettingId: String? = nil
    var jumpNonce: UInt64 = 0

    @Environment(\.orbitPalette) private var palette
    @Environment(\.orbitSettingsIsVisible) private var isSettingsVisible
    private let l10n = OrbitLocalizationState.shared

    @State private var skills: [FfiManagedSkillRecord] = []
    @State private var searchQuery: String = ""
    @State private var sourceFilter: String = "all"
    @State private var isLoading: Bool = false
    @State private var isSyncingOrchestration: Bool = false
    @State private var errorMessage: String?

    @State private var isCreateOrEditSheetOpen: Bool = false
    @State private var editorInitialSkill: FfiManagedSkillRecord?
    @State private var editorInitialContent: String = ""
    @State private var editorInitialEtag: String?
    @State private var editorIsFork: Bool = false
    @State private var isImportSheetOpen: Bool = false
    @State private var deleteTarget: FfiManagedSkillRecord?

    private static let bundledOrchestrationSkills: [(id: String, name: String, slash: String, desc: String)] = [
        ("orbit-orchestrate", "Orbit Orchestrate", "/orbit", "Decompose complex work across specialist subagents."),
        ("orbit-handoff", "Orbit Handoff", "/orbit-handoff", "Summarize session context cleanly for seamless handoff."),
        ("orbit-committee", "Orbit Committee", "/orbit-committee", "Multi-model committee review and consensus synthesis."),
        ("orbit-advisor", "Orbit Advisor", "/orbit-advisor", "High-rigor second opinion on architecture & safety."),
    ]

    private var filteredSkills: [FfiManagedSkillRecord] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return skills.filter { skill in
            if sourceFilter != "all" && skillSourceSlug(skill.source) != sourceFilter {
                return false
            }
            guard !q.isEmpty else { return true }
            return skill.name.lowercased().contains(q)
                || skill.slug.lowercased().contains(q)
                || skill.description.lowercased().contains(q)
        }
    }

    var body: some View {
        let _ = l10n.revision

        VStack(spacing: 0) {
            if let errorMessage {
                OrbitSettingsFeedbackBanner(
                    message: errorMessage,
                    tone: .danger,
                    onRetry: { Task { @MainActor in await loadSkills() } },
                    onDismiss: { self.errorMessage = nil }
                )
                .padding(.horizontal, 18)
                .padding(.top, 10)
            }

            OrbitSettingsScrollContainer(highlightedSettingId: highlightedSettingId, jumpNonce: jumpNonce) {
                Form {
                    Section {
                        HStack {
                            Text(OrbitL10n.tr("Sync Orbit's built-in orchestration skills to Claude Code, Codex, and Antigravity skill folders on this host."))
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button {
                                Task { @MainActor in await syncAllBundledOrchestrationSkills() }
                            } label: {
                                if isSyncingOrchestration {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Label(OrbitL10n.tr("Sync All Bundled"), systemImage: "arrow.triangle.2.circlepath")
                                }
                            }
                            .controlSize(.small)
                            .disabled(isSyncingOrchestration)
                        }
                        ForEach(Self.bundledOrchestrationSkills, id: \.id) { bundled in
                            HStack(spacing: 10) {
                                Image(systemName: "sparkles")
                                    .font(.system(size: 12))
                                    .foregroundStyle(palette.accentSky)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(bundled.name).font(.system(size: 13, weight: .medium))
                                        OrbitSettingsStatusBadge(text: bundled.slash, tone: .info)
                                    }
                                    Text(bundled.desc).font(.system(size: 11)).foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                            .padding(.vertical, 2)
                        }
                    } header: {
                        Text(OrbitL10n.tr("Bundled Orchestration Skills"))
                    }
                    .orbitSettingsScrollAnchor("settings.agentBundledSkills", highlightedId: highlightedSettingId)

                    Section {
                        HStack(spacing: 8) {
                            TextField(OrbitL10n.tr("Search skills…"), text: $searchQuery)
                                .textFieldStyle(.roundedBorder)
                            Picker(OrbitL10n.tr("Source"), selection: $sourceFilter) {
                                Text(OrbitL10n.tr("All Sources")).tag("all")
                                Text("Orbit User").tag("orbit_user")
                                Text("Orbit Project").tag("orbit_project")
                                Text("Claude").tag("claude_user")
                                Text("Codex").tag("codex_user")
                                Text("Antigravity").tag("antigravity_user")
                                Text("Built-in").tag("builtin")
                            }
                            .labelsHidden()
                            .frame(width: 145)

                            Button(OrbitL10n.tr("Import…")) {
                                isImportSheetOpen = true
                            }
                            .controlSize(.small)
                            .orbitSettingsScrollAnchor("managedSkills.import", highlightedId: highlightedSettingId)

                            Button {
                                editorInitialSkill = nil
                                editorInitialContent = "# Skill Title\n\nDescribe when and how the agent should apply this skill.\n"
                                editorInitialEtag = nil
                                editorIsFork = false
                                isCreateOrEditSheetOpen = true
                            } label: {
                                Label(OrbitL10n.tr("New Skill"), systemImage: "plus")
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .orbitSettingsScrollAnchor("managedSkills.create", highlightedId: highlightedSettingId)
                        }

                        if filteredSkills.isEmpty {
                            Text(
                                isLoading
                                    ? OrbitL10n.tr("Loading managed skills…")
                                    : OrbitL10n.tr("No managed skills match your filter.")
                            )
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        } else {
                            ForEach(filteredSkills, id: \.id) { skill in
                                HStack(spacing: 10) {
                                    Toggle("", isOn: Binding(
                                        get: { skill.enabled },
                                        set: { next in
                                            Task { @MainActor in await toggleSkill(skill, enabled: next) }
                                        }
                                    ))
                                    .labelsHidden()
                                    .toggleStyle(.switch)
                                    .controlSize(.small)

                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack(spacing: 6) {
                                            Text(skill.name).font(.system(size: 13, weight: .semibold))
                                            OrbitSettingsStatusBadge(text: skillSourceLabel(skill.source))
                                            OrbitSettingsStatusBadge(text: "~\(skill.approxTokens) tok", tone: .info)
                                            if skill.isCommand {
                                                OrbitSettingsStatusBadge(text: "/\(skill.slug)", tone: .success)
                                            }
                                        }
                                        if !skill.description.isEmpty {
                                            Text(skill.description)
                                                .font(.system(size: 11))
                                                .foregroundStyle(.secondary)
                                                .lineLimit(2)
                                        }
                                    }
                                    Spacer()
                                    if skill.editable {
                                        Button(OrbitL10n.tr("Edit")) {
                                            Task { @MainActor in await openSkillEditor(skill, isFork: false) }
                                        }
                                        .controlSize(.small)
                                        Button(role: .destructive) {
                                            deleteTarget = skill
                                        } label: {
                                            Image(systemName: "trash")
                                        }
                                        .controlSize(.small)
                                    } else {
                                        Button(OrbitL10n.tr("Fork to Orbit")) {
                                            Task { @MainActor in await openSkillEditor(skill, isFork: true) }
                                        }
                                        .controlSize(.small)
                                    }
                                }
                                .padding(.vertical, 3)
                            }
                        }
                    } header: {
                        Text(OrbitL10n.fmt("Managed Skills (%d)", filteredSkills.count))
                    }
                    .orbitSettingsScrollAnchor("managedSkills.title", highlightedId: highlightedSettingId)
                }
                .formStyle(.grouped)
            }
        }
        .task(id: "\(isSettingsVisible)::\(hostId)::\(cwd)") {
            guard isSettingsVisible else { return }
            await loadSkills()
        }
        .sheet(isPresented: $isCreateOrEditSheetOpen) {
            OrbitManagedSkillEditorSheet(
                hostId: hostId,
                cwd: cwd,
                existing: editorInitialSkill,
                initialContent: editorInitialContent,
                initialEtag: editorInitialEtag,
                isFork: editorIsFork
            ) { req in
                try await upsertSkill(req)
                isCreateOrEditSheetOpen = false
            } onCancel: {
                isCreateOrEditSheetOpen = false
            }
        }
        .sheet(isPresented: $isImportSheetOpen) {
            OrbitImportManagedSkillSheet(hostId: hostId, cwd: cwd) { req in
                try await importSkill(req)
                isImportSheetOpen = false
            } onCancel: {
                isImportSheetOpen = false
            }
        }
        .confirmationDialog(
            OrbitL10n.tr("Delete Managed Skill?"),
            isPresented: Binding(
                get: { deleteTarget != nil },
                set: { if !$0 { deleteTarget = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let target = deleteTarget {
                Button(OrbitL10n.tr("Delete"), role: .destructive) {
                    Task { @MainActor in await deleteSkill(target) }
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) { deleteTarget = nil }
        }
    }

    private func skillSourceSlug(_ s: FfiSkillSource) -> String {
        switch s {
        case .orbitUser: return "orbit_user"
        case .orbitProject: return "orbit_project"
        case .claudeUser: return "claude_user"
        case .claudeProject: return "claude_project"
        case .codexUser: return "codex_user"
        case .antigravityUser: return "antigravity_user"
        case .builtin: return "builtin"
        }
    }

    private func skillSourceLabel(_ s: FfiSkillSource) -> String {
        switch s {
        case .orbitUser: return "Orbit User"
        case .orbitProject: return "Orbit Project"
        case .claudeUser: return "Claude User"
        case .claudeProject: return "Claude Project"
        case .codexUser: return "Codex"
        case .antigravityUser: return "Antigravity"
        case .builtin: return "Built-in"
        }
    }

    private func loadSkills() async {
        guard let core = store.session?.core else { return }
        isLoading = true
        errorMessage = nil
        let hid = hostId
        let targetCwd: String? = (cwd.isEmpty || cwd == "~") ? nil : cwd
        do {
            skills = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.listManagedSkills(hostId: hid, cwd: targetCwd)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    private func syncAllBundledOrchestrationSkills() async {
        guard let desktop = store.session?.desktop else { return }
        isSyncingOrchestration = true
        defer { isSyncingOrchestration = false }
        let hid = hostId
        let ids = Self.bundledOrchestrationSkills.map(\.id)
        do {
            try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.syncOrchestrationSkills(hostId: hid, skillIds: ids)
            }
            await loadSkills()
            store.showToast(OrbitL10n.tr("Synced bundled orchestration skills"), style: .success)
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func toggleSkill(_ skill: FfiManagedSkillRecord, enabled: Bool) async {
        guard let desktop = store.session?.desktop else { return }
        let hid = hostId
        let targetCwd: String? = (cwd.isEmpty || cwd == "~") ? nil : cwd
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.toggleManagedSkillJson(hostId: hid, skillId: skill.id, enabled: enabled, cwd: targetCwd)
            }
            await loadSkills()
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func openSkillEditor(_ skill: FfiManagedSkillRecord, isFork: Bool) async {
        guard let desktop = store.session?.desktop else { return }
        let hid = hostId
        let targetCwd: String? = (cwd.isEmpty || cwd == "~") ? nil : cwd
        do {
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.readManagedSkillJson(hostId: hid, skillId: skill.id, cwd: targetCwd)
            }
            if let data = raw.data(using: .utf8) {
                let view = try JSONDecoder().decode(WireManagedSkillContent.self, from: data)
                editorInitialSkill = skill
                editorInitialContent = view.content
                editorInitialEtag = isFork ? nil : view.etag
                editorIsFork = isFork
                isCreateOrEditSheetOpen = true
            }
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func upsertSkill(_ req: OrbitWireUpsertManagedSkillRequest) async throws {
        guard let desktop = store.session?.desktop else { return }
        let data = try JSONEncoder().encode(req)
        guard let json = String(data: data, encoding: .utf8) else { return }
        _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
            try desktop.upsertManagedSkillJson(reqJson: json)
        }
        await loadSkills()
        store.showToast(OrbitL10n.tr("Saved managed skill"), style: .success)
    }

    private func importSkill(_ req: OrbitWireImportManagedSkillRequest) async throws {
        guard let desktop = store.session?.desktop else { return }
        let data = try JSONEncoder().encode(req)
        guard let json = String(data: data, encoding: .utf8) else { return }
        _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
            try desktop.importManagedSkillJson(reqJson: json)
        }
        await loadSkills()
        store.showToast(OrbitL10n.tr("Imported skill"), style: .success)
    }

    private func deleteSkill(_ skill: FfiManagedSkillRecord) async {
        guard let desktop = store.session?.desktop else { return }
        defer { deleteTarget = nil }
        let hid = hostId
        let targetCwd: String? = (cwd.isEmpty || cwd == "~") ? nil : cwd
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.deleteManagedSkillJson(hostId: hid, skillId: skill.id, cwd: targetCwd)
            }
            await loadSkills()
            store.showToast(OrbitL10n.tr("Deleted skill"), style: .info)
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }
}

// MARK: - Zero-Data-Loss Managed Skill Editor & Import Sheets

private struct OrbitManagedSkillEditorSheet: View {
    let hostId: String
    let cwd: String
    let existing: FfiManagedSkillRecord?
    let initialEtag: String?
    let isFork: Bool
    let onSave: @MainActor (OrbitWireUpsertManagedSkillRequest) async throws -> Void
    let onCancel: () -> Void

    private let l10n = OrbitLocalizationState.shared
    @State private var scope: String
    @State private var name: String
    @State private var slug: String
    @State private var description: String
    @State private var enabled: Bool
    @State private var content: String
    @State private var isSaving: Bool = false
    @State private var sheetError: String? = nil

    init(
        hostId: String,
        cwd: String,
        existing: FfiManagedSkillRecord?,
        initialContent: String,
        initialEtag: String?,
        isFork: Bool,
        onSave: @escaping @MainActor (OrbitWireUpsertManagedSkillRequest) async throws -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.hostId = hostId
        self.cwd = cwd
        self.existing = existing
        self.initialEtag = initialEtag
        self.isFork = isFork
        self.onSave = onSave
        self.onCancel = onCancel
        _scope = State(initialValue: existing?.source == .orbitProject ? "project" : "user")
        _name = State(initialValue: isFork ? "\(existing?.name ?? "Skill") (Custom)" : (existing?.name ?? ""))
        _slug = State(initialValue: isFork ? "\(existing?.slug ?? "skill")-custom" : (existing?.slug ?? ""))
        _description = State(initialValue: existing?.description ?? "")
        _enabled = State(initialValue: existing?.enabled ?? true)
        _content = State(initialValue: initialContent)
    }

    var body: some View {
        let _ = l10n.revision
        let canSubmit = !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !slug.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        VStack(alignment: .leading, spacing: 14) {
            Text(
                isFork
                    ? OrbitL10n.tr("Fork Skill to Orbit")
                    : (existing == nil ? OrbitL10n.tr("New Managed Skill") : OrbitL10n.tr("Edit Managed Skill"))
            )
            .font(.headline)

            if let sheetError {
                OrbitSettingsFeedbackBanner(message: sheetError, tone: .danger) {
                    self.sheetError = nil
                }
            }

            Form {
                Picker(OrbitL10n.tr("Target Scope"), selection: $scope) {
                    Text(OrbitL10n.tr("User (~/.orbit/skills)")).tag("user")
                    Text(OrbitL10n.tr("Project (.orbit/skills)")).tag("project")
                }
                TextField(OrbitL10n.tr("Name"), text: $name)
                    .onChange(of: name) { _, next in
                        if existing == nil {
                            slug = OrbitSettingsFormatters.slugify(next)
                        }
                    }
                TextField(OrbitL10n.tr("Slug"), text: $slug)
                TextField(OrbitL10n.tr("Description"), text: $description)
                Toggle(OrbitL10n.tr("Enabled"), isOn: $enabled)
                VStack(alignment: .leading, spacing: 4) {
                    Text("SKILL.md").font(.caption).foregroundStyle(.secondary)
                    TextEditor(text: $content)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(minHeight: 170)
                }
            }
            .formStyle(.grouped)
            .disabled(isSaving)

            HStack {
                Spacer()
                Button(OrbitL10n.tr("Cancel"), action: onCancel)
                    .disabled(isSaving)
                Button {
                    let cleanSlug = slug.trimmingCharacters(in: .whitespacesAndNewlines)
                    let resolvedCwd: String? = (scope == "project" && !cwd.isEmpty && cwd != "~") ? cwd : nil
                    let req = OrbitWireUpsertManagedSkillRequest(
                        host_id: hostId,
                        scope: scope,
                        cwd: resolvedCwd,
                        slug: cleanSlug,
                        name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                        description: description.trimmingCharacters(in: .whitespacesAndNewlines),
                        content: content,
                        enabled: enabled,
                        expected_etag: initialEtag,
                        create_only: existing == nil || isFork
                    )
                    Task { @MainActor in
                        isSaving = true
                        sheetError = nil
                        defer { isSaving = false }
                        do {
                            try await onSave(req)
                        } catch {
                            sheetError = error.localizedDescription
                        }
                    }
                } label: {
                    if isSaving {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(OrbitL10n.tr("Save Skill"))
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canSubmit || isSaving)
            }
        }
        .padding(20)
        .frame(width: 560, height: 570)
    }
}

private struct OrbitImportManagedSkillSheet: View {
    let hostId: String
    let cwd: String
    let onImport: @MainActor (OrbitWireImportManagedSkillRequest) async throws -> Void
    let onCancel: () -> Void

    private let l10n = OrbitLocalizationState.shared
    @State private var scope: String = "user"
    @State private var slugOverride: String = ""
    @State private var sourceMarkdownOrPath: String = ""
    @State private var isSaving: Bool = false
    @State private var sheetError: String? = nil

    var body: some View {
        let _ = l10n.revision
        let trimmedSource = sourceMarkdownOrPath.trimmingCharacters(in: .whitespacesAndNewlines)

        VStack(alignment: .leading, spacing: 14) {
            Text(OrbitL10n.tr("Import Managed Skill"))
                .font(.headline)

            if let sheetError {
                OrbitSettingsFeedbackBanner(message: sheetError, tone: .danger) {
                    self.sheetError = nil
                }
            }

            Form {
                Picker(OrbitL10n.tr("Target Scope"), selection: $scope) {
                    Text(OrbitL10n.tr("User (~/.orbit/skills)")).tag("user")
                    Text(OrbitL10n.tr("Project (.orbit/skills)")).tag("project")
                }
                TextField(OrbitL10n.tr("Slug Override (optional)"), text: $slugOverride)
                VStack(alignment: .leading, spacing: 4) {
                    Text(OrbitL10n.tr("Paste SKILL.md Markdown or Host File Path"))
                        .font(.caption).foregroundStyle(.secondary)
                    TextEditor(text: $sourceMarkdownOrPath)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(minHeight: 160)
                }
            }
            .formStyle(.grouped)
            .disabled(isSaving)

            HStack {
                Spacer()
                Button(OrbitL10n.tr("Cancel"), action: onCancel)
                    .disabled(isSaving)
                Button {
                    let cleanSlug = slugOverride.trimmingCharacters(in: .whitespacesAndNewlines)
                    let resolvedCwd: String? = (scope == "project" && !cwd.isEmpty && cwd != "~") ? cwd : nil
                    let req = OrbitWireImportManagedSkillRequest(
                        host_id: hostId,
                        scope: scope,
                        cwd: resolvedCwd,
                        source_markdown_or_path: trimmedSource,
                        slug_override: cleanSlug.isEmpty ? nil : cleanSlug,
                        expected_etag: nil,
                        create_only: false
                    )
                    Task { @MainActor in
                        isSaving = true
                        sheetError = nil
                        defer { isSaving = false }
                        do {
                            try await onImport(req)
                        } catch {
                            sheetError = error.localizedDescription
                        }
                    }
                } label: {
                    if isSaving {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(OrbitL10n.tr("Import"))
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(trimmedSource.isEmpty || isSaving)
            }
        }
        .padding(20)
        .frame(width: 520, height: 470)
    }
}
