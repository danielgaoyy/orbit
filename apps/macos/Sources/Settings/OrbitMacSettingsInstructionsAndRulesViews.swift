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

    private enum PendingDirtyNavigation: Equatable {
        case selectFile(String?)
        case switchWorkspace(hostId: String, cwd: String)
    }

    @State private var isLoading: Bool = false
    @State private var errorMessage: String?

    // Instructions Editor State
    @State private var activeEditorHostId: String = ""
    @State private var activeEditorCwd: String = ""
    @State private var liveHostId: String = ""
    @State private var liveCwd: String = ""
    @State private var pendingDirtyNavigation: PendingDirtyNavigation? = nil
    @State private var instructionsSnapshot: WireInstructionFilesSnapshot?
    @State private var selectedFilePath: String?
    @State private var loadedContent: String = ""
    @State private var draftContent: String = ""
    @State private var currentEtag: String?
    @State private var fileExistsOnDisk: Bool = false
    @State private var isSavingFile: Bool = false
    @State private var etagConflictDetected: Bool = false

    // Path Rules State
    @State private var rulesSnapshot: OrbitWirePathRulesSnapshot?
    @State private var isRuleEditorOpen: Bool = false
    @State private var editingRule: OrbitWirePathScopedRule?
    @State private var deleteRuleTarget: OrbitWirePathScopedRule?

    private var isDirty: Bool { draftContent != loadedContent }

    private var effectiveEditorHostId: String {
        activeEditorHostId.isEmpty ? hostId : activeEditorHostId
    }

    private var effectiveEditorCwd: String {
        activeEditorCwd.isEmpty ? cwd : activeEditorCwd
    }

    private func matchesEditorScope(
        hostId capturedHostId: String,
        cwd capturedCwd: String,
        path capturedPath: String? = nil
    ) -> Bool {
        guard OrbitSettingsHostScope.isActiveHost(capturedHostId, resolvedHostId: liveHostId, store: store),
              effectiveEditorHostId == capturedHostId,
              effectiveEditorCwd == capturedCwd else {
            return false
        }
        if let capturedPath {
            return selectedFilePath == capturedPath
        }
        return true
    }

    private func matchesRulesScope(hostId capturedHostId: String, cwd capturedCwd: String) -> Bool {
        OrbitSettingsHostScope.isActiveHost(capturedHostId, resolvedHostId: liveHostId, store: store)
            && liveCwd == capturedCwd
    }

    private var fileSelectionBinding: Binding<String?> {
        Binding(
            get: { selectedFilePath },
            set: { nextPath in
                guard nextPath != selectedFilePath else { return }
                if isDirty {
                    pendingDirtyNavigation = .selectFile(nextPath)
                } else {
                    pendingDirtyNavigation = nil
                    selectedFilePath = nextPath
                    if let nextPath {
                        let h = effectiveEditorHostId
                        let c = effectiveEditorCwd
                        Task { @MainActor in
                            await readInstructionFile(hostId: h, cwd: c, path: nextPath)
                        }
                    }
                }
            }
        )
    }

    var body: some View {
        let _ = l10n.revision

        OrbitSettingsScrollContainer(highlightedSettingId: highlightedSettingId, jumpNonce: jumpNonce) {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    HStack(spacing: 2) {
                        modeSegmentButton(
                            item: .instructions,
                            anchorId: "settings.subTabInstructions"
                        )
                        modeSegmentButton(
                            item: .pathRules,
                            anchorId: "settings.subTabRules"
                        )
                    }
                    .padding(2)
                    .background(palette.recessed, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(palette.borderDefault, lineWidth: 0.5)
                    )

                    Spacer()

                    if isLoading || isSavingFile {
                        ProgressView().controlSize(.small)
                    }

                    if mode == .instructions {
                        if let snap = instructionsSnapshot {
                            OrbitSettingsStatusBadge(text: "~\(snap.total_tokens) tok total", tone: .info)
                        }
                        Button(OrbitL10n.tr("Copy Merged")) {
                            if let merged = instructionsSnapshot?.merged_preview {
                                OrbitSettingsPasteboard.copy(merged)
                                store.showToast(OrbitL10n.tr("Copied merged instructions"), style: .success)
                            }
                        }
                        .controlSize(.small)
                        .disabled(instructionsSnapshot == nil)
                        .orbitSettingsScrollAnchor("context.copyMerged", highlightedId: highlightedSettingId)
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
                    OrbitPathRulesFormView(
                        hostId: hostId,
                        cwd: cwd,
                        rulesSnapshot: rulesSnapshot,
                        highlightedSettingId: highlightedSettingId,
                        onToggleRule: { req in
                            Task { @MainActor in await togglePathRuleInline(req) }
                        },
                        onEditRule: { rule in
                            editingRule = rule
                            isRuleEditorOpen = true
                        },
                        onDeleteRule: { rule in
                            deleteRuleTarget = rule
                        }
                    )
                }
            }
        }
        .onAppear {
            liveHostId = hostId
            liveCwd = cwd
            if activeEditorHostId.isEmpty {
                activeEditorHostId = hostId
                activeEditorCwd = cwd
            }
        }
        .onChange(of: hostId) { _, nextHost in
            liveHostId = nextHost
        }
        .onChange(of: "\(hostId)::\(cwd)") { _, _ in
            liveHostId = hostId
            liveCwd = cwd
            if mode == .instructions
                && isDirty
                && activeEditorHostId == hostId
                && !activeEditorCwd.isEmpty
                && activeEditorCwd != cwd {
                pendingDirtyNavigation = .switchWorkspace(hostId: hostId, cwd: cwd)
                return
            }
            pendingDirtyNavigation = nil
            activeEditorHostId = hostId
            activeEditorCwd = cwd
            selectedFilePath = nil
            loadedContent = ""
            draftContent = ""
            currentEtag = nil
            if isSettingsVisible {
                Task { @MainActor in await reload() }
            }
        }
        .onChange(of: mode) { _, nextMode in
            if nextMode == .pathRules && !isDirty {
                activeEditorHostId = hostId
                activeEditorCwd = cwd
                pendingDirtyNavigation = nil
            }
            if isSettingsVisible {
                Task { @MainActor in await reload() }
            }
        }
        .task(id: isSettingsVisible) {
            liveHostId = hostId
            liveCwd = cwd
            if activeEditorHostId.isEmpty {
                activeEditorHostId = hostId
                activeEditorCwd = cwd
            }
            guard isSettingsVisible, pendingDirtyNavigation == nil else { return }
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

    private func modeSegmentButton(item: OrbitInstructionsSubMode, anchorId: String) -> some View {
        let isSelected = mode == item
        return Button {
            mode = item
        } label: {
            Text(item.title)
                .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgSecondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(isSelected ? palette.elevated : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .orbitSettingsScrollAnchor(anchorId, highlightedId: highlightedSettingId)
    }

    private var instructionsSplitPane: some View {
        HSplitView {
            List(selection: fileSelectionBinding) {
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
                            let h = effectiveEditorHostId
                            let c = effectiveEditorCwd
                            Task { @MainActor in
                                _ = await saveInstructionFile(hostId: h, cwd: c, path: path, forceOverwrite: false)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .keyboardShortcut("s", modifiers: .command)
                        .disabled(isSavingFile || (!isDirty && fileExistsOnDisk))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)

                    if let pending = pendingDirtyNavigation, isDirty {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.circle.fill")
                                .foregroundStyle(palette.warning)
                            Text(OrbitL10n.tr("You have unsaved edits. Save or discard before switching?"))
                                .font(.system(size: 12))
                            Spacer()
                            Button(OrbitL10n.tr("Stay")) {
                                pendingDirtyNavigation = nil
                            }
                            .controlSize(.small)
                            Button(OrbitL10n.tr("Discard"), role: .destructive) {
                                Task { @MainActor in
                                    await resolvePendingDirtyNavigation(pending, saveFirst: false)
                                }
                            }
                            .controlSize(.small)
                            Button(OrbitL10n.tr("Save & Switch")) {
                                Task { @MainActor in
                                    await resolvePendingDirtyNavigation(pending, saveFirst: true)
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(isSavingFile)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(palette.warning.opacity(0.14))
                    }

                    if etagConflictDetected {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(palette.warning)
                            Text(OrbitL10n.tr("This file changed on disk since you opened it (ETag mismatch)."))
                                .font(.system(size: 12))
                            Spacer()
                            Button(OrbitL10n.tr("Reload Disk")) {
                                etagConflictDetected = false
                                let h = effectiveEditorHostId
                                let c = effectiveEditorCwd
                                Task { @MainActor in await readInstructionFile(hostId: h, cwd: c, path: path) }
                            }
                            .controlSize(.small)
                            Button(OrbitL10n.tr("Overwrite Disk"), role: .destructive) {
                                etagConflictDetected = false
                                let h = effectiveEditorHostId
                                let c = effectiveEditorCwd
                                Task { @MainActor in
                                    _ = await saveInstructionFile(hostId: h, cwd: c, path: path, forceOverwrite: true)
                                }
                            }
                            .controlSize(.small)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(palette.warning.opacity(0.14))
                    }

                    OrbitMacHairline()

                    TextEditor(text: $draftContent)
                        .font(.system(size: 13, design: .monospaced))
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

    private func reload() async {
        if mode == .instructions {
            let targetHost = effectiveEditorHostId
            let targetCwd = effectiveEditorCwd
            guard !targetCwd.isEmpty else { return }
            await loadInstructionsList(hostId: targetHost, cwd: targetCwd, readSelectedFile: true)
        } else {
            guard !cwd.isEmpty else { return }
            await loadPathRules(hostId: hostId, cwd: cwd)
        }
    }

    private func resolvePendingDirtyNavigation(
        _ pending: PendingDirtyNavigation,
        saveFirst: Bool
    ) async {
        if saveFirst, let currentPath = selectedFilePath {
            let ok = await saveInstructionFile(
                hostId: effectiveEditorHostId,
                cwd: effectiveEditorCwd,
                path: currentPath,
                forceOverwrite: false
            )
            guard ok else { return }
        } else {
            draftContent = loadedContent
            etagConflictDetected = false
        }
        pendingDirtyNavigation = nil
        switch pending {
        case let .selectFile(nextPath):
            selectedFilePath = nextPath
            if let nextPath {
                await readInstructionFile(
                    hostId: effectiveEditorHostId,
                    cwd: effectiveEditorCwd,
                    path: nextPath
                )
            }
        case let .switchWorkspace(nextHost, nextCwd):
            let resolvedHost = liveHostId.isEmpty ? nextHost : liveHostId
            let resolvedCwd = liveCwd.isEmpty ? nextCwd : liveCwd
            activeEditorHostId = resolvedHost
            activeEditorCwd = resolvedCwd
            selectedFilePath = nil
            loadedContent = ""
            draftContent = ""
            currentEtag = nil
            if !resolvedCwd.isEmpty {
                await loadInstructionsList(hostId: resolvedHost, cwd: resolvedCwd, readSelectedFile: true)
            }
        }
    }

    private func loadInstructionsList(
        hostId capturedHostId: String,
        cwd capturedCwd: String,
        readSelectedFile: Bool
    ) async {
        guard let desktop = store.session?.desktop else { return }
        isLoading = true
        errorMessage = nil
        defer {
            if matchesEditorScope(hostId: capturedHostId, cwd: capturedCwd) {
                isLoading = false
            }
        }
        let payload = ["host_id": capturedHostId, "cwd": capturedCwd]
        do {
            let reqData = try JSONSerialization.data(withJSONObject: payload)
            guard let reqJson = String(data: reqData, encoding: .utf8) else { return }
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.listInstructionFilesJson(reqJson: reqJson)
            }
            guard !Task.isCancelled, matchesEditorScope(hostId: capturedHostId, cwd: capturedCwd) else { return }
            if let data = raw.data(using: .utf8) {
                let snap = try JSONDecoder().decode(WireInstructionFilesSnapshot.self, from: data)
                instructionsSnapshot = snap
                if selectedFilePath == nil || !snap.files.contains(where: { $0.path == selectedFilePath }) {
                    selectedFilePath = snap.files.first(where: \.exists)?.path ?? snap.files.first?.path
                }
                if readSelectedFile, let path = selectedFilePath {
                    await readInstructionFile(hostId: capturedHostId, cwd: capturedCwd, path: path)
                }
            }
        } catch {
            guard matchesEditorScope(hostId: capturedHostId, cwd: capturedCwd) else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func readInstructionFile(
        hostId capturedHostId: String,
        cwd capturedCwd: String,
        path capturedPath: String
    ) async {
        guard let desktop = store.session?.desktop else { return }
        etagConflictDetected = false
        let payload = ["host_id": capturedHostId, "cwd": capturedCwd, "path": capturedPath]
        do {
            let reqData = try JSONSerialization.data(withJSONObject: payload)
            guard let reqJson = String(data: reqData, encoding: .utf8) else { return }
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.readInstructionFileJson(reqJson: reqJson)
            }
            guard !Task.isCancelled,
                  matchesEditorScope(hostId: capturedHostId, cwd: capturedCwd, path: capturedPath) else {
                return
            }
            if let data = raw.data(using: .utf8) {
                let contentView = try JSONDecoder().decode(WireInstructionFileContent.self, from: data)
                loadedContent = contentView.content
                draftContent = contentView.content
                currentEtag = contentView.etag
                fileExistsOnDisk = contentView.exists
            }
        } catch {
            guard matchesEditorScope(hostId: capturedHostId, cwd: capturedCwd, path: capturedPath) else { return }
            errorMessage = error.localizedDescription
        }
    }

    @discardableResult
    private func saveInstructionFile(
        hostId capturedHostId: String,
        cwd capturedCwd: String,
        path capturedPath: String,
        forceOverwrite: Bool
    ) async -> Bool {
        guard let desktop = store.session?.desktop else { return false }
        let submittedContent = draftContent
        isSavingFile = true
        errorMessage = nil
        defer {
            if matchesEditorScope(hostId: capturedHostId, cwd: capturedCwd) {
                isSavingFile = false
            }
        }
        var payload: [String: Any] = [
            "host_id": capturedHostId,
            "cwd": capturedCwd,
            "path": capturedPath,
            "content": submittedContent,
        ]
        if !forceOverwrite, let etag = currentEtag {
            payload["expected_etag"] = etag
        }
        do {
            let reqData = try JSONSerialization.data(withJSONObject: payload)
            guard let reqJson = String(data: reqData, encoding: .utf8) else { return false }
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.saveInstructionFileJson(reqJson: reqJson)
            }
            guard matchesEditorScope(hostId: capturedHostId, cwd: capturedCwd, path: capturedPath) else {
                return false
            }
            if let data = raw.data(using: .utf8) {
                let saved = try JSONDecoder().decode(WireInstructionFileSaved.self, from: data)
                currentEtag = saved.etag
                loadedContent = submittedContent
                fileExistsOnDisk = true
                etagConflictDetected = false
            }
            store.showToast(OrbitL10n.tr("Saved instruction file"), style: .success)
            await loadInstructionsList(hostId: capturedHostId, cwd: capturedCwd, readSelectedFile: false)
            return true
        } catch {
            guard matchesEditorScope(hostId: capturedHostId, cwd: capturedCwd, path: capturedPath) else {
                return false
            }
            let msg = error.localizedDescription
            if msg.lowercased().contains("etag") || msg.lowercased().contains("conflict") || msg.lowercased().contains("modified") {
                etagConflictDetected = true
            } else {
                errorMessage = msg
                store.showToast(msg, style: .error)
            }
            return false
        }
    }

    private func loadPathRules(hostId capturedHostId: String, cwd capturedCwd: String) async {
        guard let desktop = store.session?.desktop else { return }
        isLoading = true
        errorMessage = nil
        defer {
            if matchesRulesScope(hostId: capturedHostId, cwd: capturedCwd) {
                isLoading = false
            }
        }
        do {
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.listPathRulesJson(hostId: capturedHostId, cwd: capturedCwd)
            }
            guard !Task.isCancelled, matchesRulesScope(hostId: capturedHostId, cwd: capturedCwd) else { return }
            if let data = raw.data(using: .utf8) {
                rulesSnapshot = try JSONDecoder().decode(OrbitWirePathRulesSnapshot.self, from: data)
            }
        } catch {
            guard matchesRulesScope(hostId: capturedHostId, cwd: capturedCwd) else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func togglePathRuleInline(_ req: OrbitWireUpsertPathRuleRequest) async {
        let capturedHostId = req.host_id
        let capturedCwd = req.cwd
        do {
            try await savePathRule(req)
        } catch {
            guard matchesRulesScope(hostId: capturedHostId, cwd: capturedCwd) else { return }
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func savePathRule(_ req: OrbitWireUpsertPathRuleRequest) async throws {
        guard let desktop = store.session?.desktop else { return }
        let capturedHostId = req.host_id
        let capturedCwd = req.cwd
        let data = try JSONEncoder().encode(req)
        guard let json = String(data: data, encoding: .utf8) else { return }
        let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
            try desktop.upsertPathRuleJson(reqJson: json)
        }
        guard matchesRulesScope(hostId: capturedHostId, cwd: capturedCwd) else { return }
        if let rData = raw.data(using: .utf8),
           let snap = try? JSONDecoder().decode(OrbitWirePathRulesSnapshot.self, from: rData) {
            rulesSnapshot = snap
        } else {
            await loadPathRules(hostId: capturedHostId, cwd: capturedCwd)
        }
        guard matchesRulesScope(hostId: capturedHostId, cwd: capturedCwd) else { return }
        store.showToast(OrbitL10n.tr("Saved path-scoped rule"), style: .success)
    }

    private func deletePathRule(_ rule: OrbitWirePathScopedRule) async {
        guard let desktop = store.session?.desktop else { return }
        let capturedHostId = hostId
        let capturedCwd = cwd
        defer {
            if matchesRulesScope(hostId: capturedHostId, cwd: capturedCwd) {
                deleteRuleTarget = nil
            }
        }
        let payload = ["host_id": capturedHostId, "cwd": capturedCwd, "path": rule.path]
        do {
            let reqData = try JSONSerialization.data(withJSONObject: payload)
            guard let reqJson = String(data: reqData, encoding: .utf8) else { return }
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.deletePathRuleJson(reqJson: reqJson)
            }
            guard matchesRulesScope(hostId: capturedHostId, cwd: capturedCwd) else { return }
            await loadPathRules(hostId: capturedHostId, cwd: capturedCwd)
            guard matchesRulesScope(hostId: capturedHostId, cwd: capturedCwd) else { return }
            store.showToast(OrbitL10n.tr("Deleted path-scoped rule"), style: .info)
        } catch {
            guard matchesRulesScope(hostId: capturedHostId, cwd: capturedCwd) else { return }
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }
}
