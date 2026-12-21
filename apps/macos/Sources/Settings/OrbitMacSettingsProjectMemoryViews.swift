import Foundation
import SwiftUI

// MARK: - Project Memory Wire DTOs & Editable Adapter

private struct WireProjectMemoryItemJson: Decodable, Equatable, Identifiable, Sendable {
    let id: String
    let workspace_root: String
    let title: String
    let content: String
    let category: String
    let status: String
    let confidence: Float?
    let file_paths: [String]?
    let tags: [String]?
}

private struct WireProjectMemoryRecallHit: Decodable, Equatable, Identifiable, Sendable {
    var id: String { item.id }
    let item: WireProjectMemoryItemJson
    let score: Double
}

struct OrbitWireUpsertProjectMemoryRequest: Encodable {
    let host_id: String
    let cwd: String
    let id: String?
    let title: String
    let content: String
    let category: String
    let status: String?
    let file_paths: [String]
    let tags: [String]
}

struct OrbitProjectMemoryEditableItem: Equatable, Identifiable, Sendable {
    let id: String
    let title: String
    let content: String
    let categorySlug: String
    let statusSlug: String
    let filePaths: [String]
    let tags: [String]

    init(fromFfi item: FfiProjectMemoryItem) {
        self.id = item.id
        self.title = item.title
        self.content = item.content
        self.categorySlug = Self.categorySlug(item.category)
        self.statusSlug = Self.statusSlug(item.status)
        self.filePaths = item.filePaths
        self.tags = item.tags
    }

    fileprivate init(fromWire item: WireProjectMemoryItemJson) {
        self.id = item.id
        self.title = item.title
        self.content = item.content
        self.categorySlug = item.category
        self.statusSlug = item.status
        self.filePaths = item.file_paths ?? []
        self.tags = item.tags ?? []
    }

    private static func categorySlug(_ c: FfiMemoryCategory) -> String {
        switch c {
        case .architecture: return "architecture"
        case .convention: return "convention"
        case .debugging: return "debugging"
        case .workflow: return "workflow"
        case .decision: return "decision"
        case .preference: return "preference"
        }
    }

    private static func statusSlug(_ s: FfiMemoryStatus) -> String {
        switch s {
        case .confirmed: return "confirmed"
        case .hypothesis: return "hypothesis"
        case .needsRevalidation: return "needs_revalidation"
        }
    }
}

// MARK: - Context Tab: Project Memory (Debounced Semantic Recall with Edit Action, Confirm & CRUD)

struct OrbitProjectMemoryTab: View {
    private struct MemoryDeleteTarget: Equatable {
        let id: String
        let title: String
    }

    @Bindable var store: OrbitMacAppStore
    let hostId: String
    let cwd: String
    var highlightedSettingId: String? = nil
    var jumpNonce: UInt64 = 0

    @Environment(\.orbitPalette) private var palette
    @Environment(\.orbitSettingsIsVisible) private var isSettingsVisible
    private let l10n = OrbitLocalizationState.shared

    @State private var memories: [FfiProjectMemoryItem] = []
    @State private var recallHits: [WireProjectMemoryRecallHit] = []
    @State private var recallQuery: String = ""
    @State private var categoryFilter: FfiMemoryCategory? = nil
    @State private var statusFilter: FfiMemoryStatus? = nil
    @State private var isLoading: Bool = false
    @State private var errorMessage: String?
    @State private var isEditorOpen: Bool = false
    @State private var editingMemory: OrbitProjectMemoryEditableItem?
    @State private var deleteTarget: MemoryDeleteTarget?
    @State private var liveScopeKey: String = ""

    private var currentScopeKey: String { "\(hostId)::\(cwd)" }

    private func isCurrentScope(hostId capturedHostId: String, cwd capturedCwd: String) -> Bool {
        OrbitSettingsHostScope.isActiveHost(capturedHostId, resolvedHostId: capturedHostId, store: store)
            && liveScopeKey == "\(capturedHostId)::\(capturedCwd)"
    }

    private var isRecallActive: Bool {
        !recallQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        let _ = l10n.revision

        VStack(spacing: 0) {
            if let errorMessage {
                OrbitSettingsFeedbackBanner(
                    message: errorMessage,
                    tone: .danger,
                    onRetry: { Task { @MainActor in await loadMemories() } },
                    onDismiss: { self.errorMessage = nil }
                )
                .padding(.horizontal, 18)
                .padding(.top, 10)
            }

            OrbitSettingsScrollContainer(highlightedSettingId: highlightedSettingId, jumpNonce: jumpNonce) {
                Form {
                    Section {
                        HStack(spacing: 8) {
                            TextField(OrbitL10n.tr("Semantic memory recall search…"), text: $recallQuery)
                                .textFieldStyle(.roundedBorder)
                                .orbitSettingsScrollAnchor("memory.searchPlaceholder", highlightedId: highlightedSettingId)
                            if isLoading { OrbitMacActivitySpinner(.compact) }
                            Button {
                                editingMemory = nil
                                isEditorOpen = true
                            } label: {
                                Label(OrbitL10n.tr("Add Memory"), systemImage: "plus")
                            }
                            .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                        }

                        HStack(spacing: 10) {
                            Picker(OrbitL10n.tr("Category"), selection: $categoryFilter) {
                                Text(OrbitL10n.tr("All Categories")).tag(FfiMemoryCategory?.none)
                                Text(OrbitL10n.tr("memory.catArchitecture", defaultValue: "Architecture")).tag(Optional(FfiMemoryCategory.architecture))
                                Text(OrbitL10n.tr("memory.catConvention", defaultValue: "Convention")).tag(Optional(FfiMemoryCategory.convention))
                                Text(OrbitL10n.tr("memory.catDebugging", defaultValue: "Debugging")).tag(Optional(FfiMemoryCategory.debugging))
                                Text(OrbitL10n.tr("memory.catWorkflow", defaultValue: "Workflow")).tag(Optional(FfiMemoryCategory.workflow))
                                Text(OrbitL10n.tr("memory.catDecision", defaultValue: "Decision")).tag(Optional(FfiMemoryCategory.decision))
                                Text(OrbitL10n.tr("memory.catPreference", defaultValue: "Preference")).tag(Optional(FfiMemoryCategory.preference))
                            }
                            .frame(maxWidth: 220)

                            Picker(OrbitL10n.tr("Status"), selection: $statusFilter) {
                                Text(OrbitL10n.tr("All Statuses")).tag(FfiMemoryStatus?.none)
                                Text(OrbitL10n.tr("Confirmed")).tag(Optional(FfiMemoryStatus.confirmed))
                                Text(OrbitL10n.tr("Hypothesis")).tag(Optional(FfiMemoryStatus.hypothesis))
                                Text(OrbitL10n.tr("Needs Revalidation")).tag(Optional(FfiMemoryStatus.needsRevalidation))
                            }
                            .frame(maxWidth: 220)
                        }
                    } header: {
                        Text(OrbitL10n.tr("Recall & Filters"))
                    }
                    .orbitSettingsScrollAnchor("memory.title", highlightedId: highlightedSettingId)

                    if isRecallActive {
                        Section {
                            if recallHits.isEmpty {
                                Text(OrbitL10n.tr("No semantic recall matches for this query."))
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                            } else {
                                ForEach(recallHits) { hit in
                                    recallHitRow(hit)
                                }
                            }
                        } header: {
                            Text(OrbitL10n.fmt("Semantic Recall Results (%d)", recallHits.count))
                        }
                    } else {
                        Section {
                            if memories.isEmpty {
                                Text(OrbitL10n.tr("No project memories stored for this workspace yet."))
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                            } else {
                                ForEach(memories, id: \.id) { item in
                                    memoryRow(item)
                                }
                            }
                        } header: {
                            Text(OrbitL10n.fmt("Project Memories (%d)", memories.count))
                        }
                    }
                }
                .formStyle(.grouped)
            }
        }
        .onAppear {
            liveScopeKey = currentScopeKey
        }
        .onChange(of: currentScopeKey) { _, next in
            liveScopeKey = next
        }
        .task(id: "\(isSettingsVisible)::\(hostId)::\(cwd)::\(String(describing: categoryFilter))::\(String(describing: statusFilter))") {
            liveScopeKey = currentScopeKey
            guard isSettingsVisible else { return }
            await loadMemories()
        }
        .task(id: "\(isSettingsVisible)::\(hostId)::\(cwd)::\(recallQuery)") {
            guard isSettingsVisible else { return }
            let trimmed = recallQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                recallHits = []
                return
            }
            do {
                try await Task.sleep(nanoseconds: 180_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled, isSettingsVisible else { return }
            await runSemanticRecall(query: trimmed)
        }
        .sheet(isPresented: $isEditorOpen) {
            OrbitProjectMemoryEditorSheet(hostId: hostId, cwd: cwd, existing: editingMemory) { req in
                try await upsertMemory(req)
                isEditorOpen = false
            } onCancel: {
                isEditorOpen = false
            }
        }
        .confirmationDialog(
            OrbitL10n.tr("Delete Project Memory?"),
            isPresented: Binding(
                get: { deleteTarget != nil },
                set: { if !$0 { deleteTarget = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let target = deleteTarget {
                Button(OrbitL10n.tr("Delete"), role: .destructive) {
                    Task { @MainActor in await deleteMemory(target.id) }
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) { deleteTarget = nil }
        } message: {
            if let target = deleteTarget, !target.title.isEmpty {
                Text(target.title)
            }
        }
    }

    private func memoryRow(_ item: FfiProjectMemoryItem) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(item.title)
                    .font(.system(size: 13, weight: .semibold))
                OrbitSettingsStatusBadge(text: categoryLabel(item.category), tone: .info)
                OrbitSettingsStatusBadge(text: statusLabel(item.status), tone: statusTone(item.status))
                Spacer()
                if item.status != .confirmed {
                    Button(OrbitL10n.tr("Confirm")) {
                        Task { @MainActor in await confirmMemory(item.id) }
                    }
                    .controlSize(.small)
                }
                Button(OrbitL10n.tr("Edit")) {
                    editingMemory = OrbitProjectMemoryEditableItem(fromFfi: item)
                    isEditorOpen = true
                }
                .controlSize(.small)
                Button(role: .destructive) {
                    deleteTarget = MemoryDeleteTarget(id: item.id, title: item.title)
                } label: {
                    Image(systemName: "trash")
                }
                .controlSize(.small)
            }
            Text(item.content)
                .font(.system(size: 12))
                .foregroundStyle(palette.fgSecondary)
                .lineLimit(3)
            if !item.filePaths.isEmpty || !item.tags.isEmpty {
                HStack(spacing: 6) {
                    ForEach(item.filePaths.prefix(3), id: \.self) { path in
                        Text(path)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(palette.fgMuted)
                    }
                    ForEach(item.tags.prefix(4), id: \.self) { tag in
                        Text("#\(tag)")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(palette.accentSky)
                    }
                }
            }
        }
        .padding(.vertical, 3)
    }

    private func recallHitRow(_ hit: WireProjectMemoryRecallHit) -> some View {
        let pct = Int(min(100, max(0, (hit.score * 100).rounded())))
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(hit.item.title).font(.system(size: 13, weight: .semibold))
                OrbitSettingsStatusBadge(text: "\(pct)% match", tone: .success)
                OrbitSettingsStatusBadge(text: hit.item.category, tone: .info)
                OrbitSettingsStatusBadge(
                    text: hit.item.status,
                    tone: hit.item.status == "confirmed" ? .success : .warning
                )
                Spacer()
                if hit.item.status != "confirmed" {
                    Button(OrbitL10n.tr("Confirm")) {
                        Task { @MainActor in await confirmMemory(hit.item.id) }
                    }
                    .controlSize(.small)
                }
                Button(OrbitL10n.tr("Edit")) {
                    if let fullItem = memories.first(where: { $0.id == hit.item.id }) {
                        editingMemory = OrbitProjectMemoryEditableItem(fromFfi: fullItem)
                    } else {
                        editingMemory = OrbitProjectMemoryEditableItem(fromWire: hit.item)
                    }
                    isEditorOpen = true
                }
                .controlSize(.small)
                Button(role: .destructive) {
                    deleteTarget = MemoryDeleteTarget(id: hit.item.id, title: hit.item.title)
                } label: {
                    Image(systemName: "trash")
                }
                .controlSize(.small)
            }
            Text(hit.item.content)
                .font(.system(size: 12))
                .foregroundStyle(palette.fgSecondary)
                .lineLimit(3)
        }
        .padding(.vertical, 3)
    }

    private func categoryLabel(_ c: FfiMemoryCategory) -> String {
        switch c {
        case .architecture: return "Architecture"
        case .convention: return "Convention"
        case .debugging: return "Debugging"
        case .workflow: return "Workflow"
        case .decision: return "Decision"
        case .preference: return "Preference"
        }
    }

    private func statusLabel(_ s: FfiMemoryStatus) -> String {
        switch s {
        case .confirmed: return OrbitL10n.tr("Confirmed")
        case .hypothesis: return OrbitL10n.tr("Hypothesis")
        case .needsRevalidation: return OrbitL10n.tr("Needs Revalidation")
        }
    }

    private func statusTone(_ s: FfiMemoryStatus) -> OrbitSettingsBadgeTone {
        switch s {
        case .confirmed: return .success
        case .hypothesis: return .info
        case .needsRevalidation: return .warning
        }
    }

    private func loadMemories() async {
        guard let core = store.session?.core, !cwd.isEmpty else { return }
        let capturedHostId = hostId
        let capturedCwd = cwd
        isLoading = true
        errorMessage = nil
        defer {
            if isCurrentScope(hostId: capturedHostId, cwd: capturedCwd) {
                isLoading = false
            }
        }
        let status = statusFilter
        let category = categoryFilter
        do {
            let loaded = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.listProjectMemories(
                    hostId: capturedHostId,
                    cwd: capturedCwd,
                    status: status,
                    category: category,
                    query: nil,
                    limit: 100
                )
            }
            guard !Task.isCancelled, isCurrentScope(hostId: capturedHostId, cwd: capturedCwd) else { return }
            memories = loaded
        } catch {
            guard isCurrentScope(hostId: capturedHostId, cwd: capturedCwd) else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func runSemanticRecall(query: String) async {
        guard let desktop = store.session?.desktop, !cwd.isEmpty else { return }
        let capturedHostId = hostId
        let capturedCwd = cwd
        isLoading = true
        errorMessage = nil
        defer {
            if isCurrentScope(hostId: capturedHostId, cwd: capturedCwd) {
                isLoading = false
            }
        }
        do {
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.recallProjectMemoryJson(
                    hostId: capturedHostId,
                    cwd: capturedCwd,
                    query: query,
                    limit: 30,
                    includeUnconfirmed: true
                )
            }
            guard !Task.isCancelled, isCurrentScope(hostId: capturedHostId, cwd: capturedCwd) else { return }
            if let data = raw.data(using: .utf8) {
                recallHits = try JSONDecoder().decode([WireProjectMemoryRecallHit].self, from: data)
            }
        } catch {
            guard isCurrentScope(hostId: capturedHostId, cwd: capturedCwd) else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func confirmMemory(_ memoryId: String) async {
        guard let core = store.session?.core else { return }
        let capturedHostId = hostId
        let capturedCwd = cwd
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.confirmProjectMemory(hostId: capturedHostId, cwd: capturedCwd, memoryId: memoryId)
            }
            guard isCurrentScope(hostId: capturedHostId, cwd: capturedCwd) else { return }
            await loadMemories()
            guard isCurrentScope(hostId: capturedHostId, cwd: capturedCwd) else { return }
            if isRecallActive {
                await runSemanticRecall(query: recallQuery.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            guard isCurrentScope(hostId: capturedHostId, cwd: capturedCwd) else { return }
            store.showToast(OrbitL10n.tr("Memory confirmed"), style: .success)
        } catch {
            guard isCurrentScope(hostId: capturedHostId, cwd: capturedCwd) else { return }
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func upsertMemory(_ req: OrbitWireUpsertProjectMemoryRequest) async throws {
        guard let desktop = store.session?.desktop else { return }
        let capturedHostId = hostId
        let capturedCwd = cwd
        let encoded = try JSONEncoder().encode(req)
        guard let json = String(data: encoded, encoding: .utf8) else { return }
        _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
            try desktop.upsertProjectMemoryJson(reqJson: json)
        }
        guard isCurrentScope(hostId: capturedHostId, cwd: capturedCwd) else { return }
        await loadMemories()
        guard isCurrentScope(hostId: capturedHostId, cwd: capturedCwd) else { return }
        if isRecallActive {
            await runSemanticRecall(query: recallQuery.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        guard isCurrentScope(hostId: capturedHostId, cwd: capturedCwd) else { return }
        store.showToast(OrbitL10n.tr("Saved project memory"), style: .success)
    }

    private func deleteMemory(_ memoryId: String) async {
        guard let core = store.session?.core else { return }
        let capturedHostId = hostId
        let capturedCwd = cwd
        defer {
            if isCurrentScope(hostId: capturedHostId, cwd: capturedCwd) {
                deleteTarget = nil
            }
        }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.deleteProjectMemory(hostId: capturedHostId, cwd: capturedCwd, memoryId: memoryId)
            }
            guard isCurrentScope(hostId: capturedHostId, cwd: capturedCwd) else { return }
            memories.removeAll { $0.id == memoryId }
            recallHits.removeAll { $0.item.id == memoryId }
            store.showToast(OrbitL10n.tr("Deleted memory"), style: .info)
        } catch {
            guard isCurrentScope(hostId: capturedHostId, cwd: capturedCwd) else { return }
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }
}

// MARK: - Zero-Data-Loss Project Memory Editor Sheet

private struct OrbitProjectMemoryEditorSheet: View {
    let hostId: String
    let cwd: String
    let existing: OrbitProjectMemoryEditableItem?
    let onSave: @MainActor (OrbitWireUpsertProjectMemoryRequest) async throws -> Void
    let onCancel: () -> Void

    private let l10n = OrbitLocalizationState.shared
    @State private var title: String
    @State private var content: String
    @State private var category: String
    @State private var status: String
    @State private var filePathsText: String
    @State private var tagsText: String
    @State private var isSaving: Bool = false
    @State private var sheetError: String? = nil

    init(
        hostId: String,
        cwd: String,
        existing: OrbitProjectMemoryEditableItem?,
        onSave: @escaping @MainActor (OrbitWireUpsertProjectMemoryRequest) async throws -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.hostId = hostId
        self.cwd = cwd
        self.existing = existing
        self.onSave = onSave
        self.onCancel = onCancel
        _title = State(initialValue: existing?.title ?? "")
        _content = State(initialValue: existing?.content ?? "")
        _category = State(initialValue: existing?.categorySlug ?? "convention")
        _status = State(initialValue: existing?.statusSlug ?? "confirmed")
        _filePathsText = State(initialValue: (existing?.filePaths ?? []).joined(separator: ", "))
        _tagsText = State(initialValue: (existing?.tags ?? []).joined(separator: ", "))
    }

    var body: some View {
        let _ = l10n.revision
        let canSubmit = !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        VStack(alignment: .leading, spacing: 14) {
            Text(existing == nil ? OrbitL10n.tr("Add Project Memory") : OrbitL10n.tr("Edit Project Memory"))
                .font(.headline)

            if let sheetError {
                OrbitSettingsFeedbackBanner(message: sheetError, tone: .danger) {
                    self.sheetError = nil
                }
            }

            Form {
                TextField(OrbitL10n.tr("Title"), text: $title)
                Picker(OrbitL10n.tr("Category"), selection: $category) {
                    Text(OrbitL10n.tr("memory.catArchitecture", defaultValue: "Architecture")).tag("architecture")
                    Text(OrbitL10n.tr("memory.catConvention", defaultValue: "Convention")).tag("convention")
                    Text(OrbitL10n.tr("memory.catDebugging", defaultValue: "Debugging")).tag("debugging")
                    Text(OrbitL10n.tr("memory.catWorkflow", defaultValue: "Workflow")).tag("workflow")
                    Text(OrbitL10n.tr("memory.catDecision", defaultValue: "Decision")).tag("decision")
                    Text(OrbitL10n.tr("memory.catPreference", defaultValue: "Preference")).tag("preference")
                }
                Picker(OrbitL10n.tr("Status"), selection: $status) {
                    Text(OrbitL10n.tr("Confirmed")).tag("confirmed")
                    Text(OrbitL10n.tr("Hypothesis")).tag("hypothesis")
                    Text(OrbitL10n.tr("Needs Revalidation")).tag("needs_revalidation")
                }
                TextField(OrbitL10n.tr("Related File Paths (comma-separated)"), text: $filePathsText)
                TextField(OrbitL10n.tr("Tags (comma-separated)"), text: $tagsText)
                VStack(alignment: .leading, spacing: 4) {
                    Text(OrbitL10n.tr("Memory Content"))
                        .font(.caption).foregroundStyle(.secondary)
                    TextEditor(text: $content)
                        .font(.system(size: 12))
                        .frame(minHeight: 120)
                }
            }
            .formStyle(.grouped)
            .disabled(isSaving)

            HStack {
                Spacer()
                Button(OrbitL10n.tr("Cancel"), action: onCancel)
                    .disabled(isSaving)
                Button {
                    let paths = filePathsText.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                    let tags = tagsText.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                    let req = OrbitWireUpsertProjectMemoryRequest(
                        host_id: hostId,
                        cwd: cwd,
                        id: existing?.id,
                        title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                        content: content.trimmingCharacters(in: .whitespacesAndNewlines),
                        category: category,
                        status: status,
                        file_paths: paths,
                        tags: tags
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
                        OrbitMacActivitySpinner(.compact)
                    } else {
                        Text(OrbitL10n.tr("Save Memory"))
                    }
                }
                .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                .disabled(!canSubmit || isSaving)
            }
        }
        .padding(20)
        .frame(width: 520, height: 510)
        .orbitSheetBackdropDismissDisabled(isSaving)
    }
}
