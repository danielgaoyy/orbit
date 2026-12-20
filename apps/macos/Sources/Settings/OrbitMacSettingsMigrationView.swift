import AppKit
import Foundation
import SwiftUI

// MARK: - 5. External IDE Migration Wizard & Legacy macOS Cleanup

private struct OrbitWireIdeMigrationItem: Decodable, Equatable, Sendable {
    let source: String
    let kind: String
    let name: String
    let destination: String
    let decision: String

    func toDomainItem() -> OrbitIdeMigrationItem {
        let mappedDecision: OrbitMigrationItemDecision = {
            switch decision.lowercased() {
            case "create": return .create
            case "overwrite": return .overwrite
            case "skip": return .skip
            case "unchanged": return .unchanged
            case "error": return .error
            default: return .create
            }
        }()
        return OrbitIdeMigrationItem(
            source: source,
            destination: destination,
            decision: mappedDecision,
            category: kind,
            detail: name
        )
    }
}

struct OrbitMacSettingsMigrationView: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String?
    var highlightedSettingId: String? = nil
    var jumpNonce: UInt64 = 0

    @Environment(\.orbitPalette) private var palette
    private let l10n = OrbitLocalizationState.shared

    @State private var selectedSource: String = "all"
    @State private var conflictStrategy: String = "skip"
    @State private var includeWorkspace: Bool = true
    @State private var selectedWorkspaceCwd: String = ""

    @State private var isInspecting: Bool = false
    @State private var isExecuting: Bool = false
    @State private var previewKey: String = ""
    @State private var previewWireItems: [OrbitWireIdeMigrationItem]? = nil
    @State private var didExecuteCurrentPreview: Bool = false
    @State private var unexpectedOverwrites: [String] = []
    @State private var errorMessage: String? = nil
    @State private var showOverwriteConfirmation: Bool = false

    private static let ideSources: [(id: String, label: String)] = [
        ("all", "All Detected IDEs"),
        ("claude", "Claude Code / Claude Desktop"),
        ("codex", "Codex"),
        ("antigravity", "Antigravity"),
        ("cursor", "Cursor"),
        ("vscode", "VS Code"),
    ]

    private var effectiveHostId: String? {
        OrbitSettingsHostScope.resolveHostId(explicit: hostId, store: store)
    }

    private func isCurrentHost(_ capturedHostId: String?) -> Bool {
        OrbitSettingsHostScope.isActiveHost(capturedHostId, resolvedHostId: effectiveHostId, store: store)
    }

    private var isHostOnline: Bool {
        OrbitSettingsHostScope.isHostOnline(effectiveHostId, store: store)
    }

    private var workspaceChoices: [String] {
        OrbitSettingsHostScope.workspaceOptions(for: effectiveHostId, store: store)
    }

    private var targetWorkspaceCwd: String? {
        guard includeWorkspace, !selectedWorkspaceCwd.isEmpty else { return nil }
        return selectedWorkspaceCwd
    }

    private var currentPreviewKey: String {
        let modelConflict: OrbitMigrationConflictStrategy = {
            switch conflictStrategy {
            case "overwrite": return .overwrite
            case "rename": return .backup
            default: return .skip
            }
        }()
        return OrbitIdeMigrationModel.previewKey(
            source: selectedSource,
            cwd: targetWorkspaceCwd,
            conflict: modelConflict
        )
    }

    private var activePreviewItems: [OrbitWireIdeMigrationItem]? {
        previewKey == currentPreviewKey ? previewWireItems : nil
    }

    private var activeDomainItems: [OrbitIdeMigrationItem] {
        (activePreviewItems ?? []).map { $0.toDomainItem() }
    }

    private var overwriteCount: Int {
        OrbitIdeMigrationModel.countOverwrites(activeDomainItems)
    }

    var body: some View {
        let _ = l10n.revision

        OrbitSettingsScrollContainer(highlightedSettingId: highlightedSettingId, jumpNonce: jumpNonce) {
            Form {
                Section(OrbitL10n.tr("External IDE & CLI Migration Wizard")) {
                    if !isHostOnline {
                        Text(OrbitL10n.tr("Connect a host to inspect and import rules, skills, slash commands, and MCP servers from external IDEs."))
                            .font(.caption)
                            .foregroundStyle(palette.fgMuted)
                    }

                    Picker(OrbitL10n.tr("External Source"), selection: $selectedSource) {
                        ForEach(Self.ideSources, id: \.id) { src in
                            Text(src.id == "all" ? OrbitL10n.tr(src.label) : src.label).tag(src.id)
                        }
                    }
                    .disabled(!isHostOnline || isInspecting || isExecuting)
                    .orbitSettingsScrollAnchor("securityOps.migrationSourceTitle", highlightedId: highlightedSettingId)

                    Picker(OrbitL10n.tr("Conflict Strategy"), selection: $conflictStrategy) {
                        Text(OrbitL10n.tr("Skip Existing")).tag("skip")
                        Text(OrbitL10n.tr("Rename New Copy")).tag("rename")
                        Text(OrbitL10n.tr("Overwrite Existing")).tag("overwrite")
                    }
                    .disabled(!isHostOnline || isInspecting || isExecuting)
                    .orbitSettingsScrollAnchor("securityOps.migrationConflictTitle", highlightedId: highlightedSettingId)

                    if !workspaceChoices.isEmpty {
                        Toggle(OrbitL10n.tr("Include Project Workspace Rules & MCP"), isOn: $includeWorkspace)
                            .disabled(!isHostOnline || isInspecting || isExecuting)
                        if includeWorkspace {
                            Picker(OrbitL10n.tr("Target Workspace"), selection: $selectedWorkspaceCwd) {
                                ForEach(workspaceChoices, id: \.self) { cwd in
                                    Text("\(OrbitPathLogic.basename(cwd)) — \(OrbitPathLogic.shortPath(cwd))").tag(cwd)
                                }
                            }
                            .disabled(!isHostOnline || isInspecting || isExecuting)
                        }
                    }

                    HStack(spacing: 10) {
                        Button {
                            Task { @MainActor in await runDryRunPreview() }
                        } label: {
                            if isInspecting {
                                ProgressView().controlSize(.small)
                            } else {
                                Label(OrbitL10n.tr("Run Dry-Run Preview"), systemImage: "magnifyingglass.circle")
                            }
                        }
                        .disabled(!isHostOnline || isInspecting || isExecuting)

                        Button {
                            if overwriteCount > 0 {
                                showOverwriteConfirmation = true
                            } else {
                                Task { @MainActor in await executeMigration() }
                            }
                        } label: {
                            if isExecuting {
                                ProgressView().controlSize(.small)
                            } else {
                                Label(OrbitL10n.tr("Apply Migration"), systemImage: "arrow.down.doc")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!isHostOnline || isInspecting || isExecuting || didExecuteCurrentPreview || (activePreviewItems?.isEmpty ?? true))

                        if !didExecuteCurrentPreview && overwriteCount > 0 {
                            OrbitSettingsStatusBadge(
                                text: OrbitL10n.fmt("%d overwrite(s)", overwriteCount),
                                tone: .warning
                            )
                        }
                    }

                    if let errorMessage {
                        OrbitSettingsFeedbackBanner(message: errorMessage, tone: .danger) {
                            self.errorMessage = nil
                        }
                    }

                    if !unexpectedOverwrites.isEmpty {
                        OrbitSettingsFeedbackBanner(
                            message: "\(OrbitL10n.tr("Unexpected overwrites detected during apply")): \(unexpectedOverwrites.joined(separator: " · "))",
                            tone: .warning
                        )
                    }
                }
                .orbitSettingsScrollAnchor("securityOps.migrationGroup", highlightedId: highlightedSettingId)

                if let items = activePreviewItems {
                    let summary = OrbitIdeMigrationModel.summarize(activeDomainItems)
                    Section {
                        if items.isEmpty {
                            Text(OrbitL10n.tr("No migratable rules, skills, or MCP configurations found for the selected source."))
                                .font(.caption)
                                .foregroundStyle(palette.fgMuted)
                        } else {
                            HStack(spacing: 6) {
                                OrbitSettingsStatusBadge(text: "\(summary.createCount) \(OrbitL10n.tr("Create"))", tone: .success)
                                if summary.overwriteCount > 0 {
                                    OrbitSettingsStatusBadge(text: "\(summary.overwriteCount) \(OrbitL10n.tr("Overwrite"))", tone: .warning)
                                }
                                if summary.skipCount > 0 {
                                    OrbitSettingsStatusBadge(text: "\(summary.skipCount) \(OrbitL10n.tr("Skip"))", tone: .neutral)
                                }
                                if summary.errorCount > 0 {
                                    OrbitSettingsStatusBadge(text: "\(summary.errorCount) \(OrbitL10n.tr("Error"))", tone: .danger)
                                }
                                Spacer()
                                Text(didExecuteCurrentPreview ? OrbitL10n.tr("Applied") : OrbitL10n.tr("Dry-Run Preview"))
                                    .font(.caption)
                                    .foregroundStyle(palette.fgMuted)
                            }

                            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                                HStack(spacing: 8) {
                                    OrbitSettingsStatusBadge(text: item.source.uppercased(), tone: .info)
                                    OrbitSettingsStatusBadge(text: item.kind, tone: .neutral)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(item.name)
                                            .font(.system(size: 12, weight: .medium))
                                            .lineLimit(1)
                                        Text(item.destination)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(palette.fgMuted)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                    Spacer()
                                    OrbitSettingsStatusBadge(
                                        text: item.decision,
                                        tone: migrationDecisionTone(item.decision)
                                    )
                                }
                            }
                        }
                    } header: {
                        Text(
                            didExecuteCurrentPreview
                                ? OrbitL10n.fmt("Migration Result (%d items)", items.count)
                                : OrbitL10n.fmt("Dry-Run Preview (%d items)", items.count)
                        )
                    }
                }

                Section(OrbitL10n.tr("macOS Legacy Tauri Cleanup")) {
                    LabeledContent(OrbitL10n.tr("Legacy DB Seeding"), value: OrbitL10n.tr("Automatic online backup copy from desktop-client.sqlite"))
                    LabeledContent(OrbitL10n.tr("Autostart Migration"), value: OrbitL10n.tr("Replaces legacy LaunchAgent plist with SMAppService.mainApp"))
                    Button(OrbitL10n.tr("Run Legacy LaunchAgent Cleanup Check")) {
                        Task { @MainActor in
                            let removed = await Task.detached(priority: .utility) {
                                OrbitMacLaunchAtLoginService.migrateLegacyTauriAutostartIfNeeded()
                            }.value
                            store.showToast(
                                removed.isEmpty
                                    ? OrbitL10n.tr("No legacy Tauri LaunchAgent plists found")
                                    : "\(OrbitL10n.tr("Migrated")) \(removed.count) \(OrbitL10n.tr("legacy plist(s)"))",
                                style: .info
                            )
                        }
                    }
                }
            }
            .formStyle(.grouped)
        }
        .onAppear {
            resolveWorkspaceCwdForCurrentHost()
        }
        .onChange(of: effectiveHostId) { _, _ in
            resolveWorkspaceCwdForCurrentHost()
            previewKey = ""
            previewWireItems = nil
            didExecuteCurrentPreview = false
            unexpectedOverwrites = []
            errorMessage = nil
        }
        .onChange(of: workspaceChoices) { _, _ in
            resolveWorkspaceCwdForCurrentHost()
        }
        .confirmationDialog(
            OrbitL10n.fmt("Overwrite %d existing configuration file(s)?", overwriteCount),
            isPresented: $showOverwriteConfirmation,
            titleVisibility: .visible
        ) {
            Button(OrbitL10n.tr("Overwrite & Apply"), role: .destructive) {
                Task { @MainActor in await executeMigration() }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {}
        } message: {
            Text(OrbitL10n.tr("Existing files marked for overwrite in the dry-run preview will be replaced."))
        }
    }

    private func resolveWorkspaceCwdForCurrentHost() {
        let options = workspaceChoices
        if options.contains(selectedWorkspaceCwd) {
            return
        }
        selectedWorkspaceCwd = options.first ?? ""
    }

    private func runDryRunPreview() async {
        guard let capturedHostId = effectiveHostId,
              let desktop = store.session?.desktop else { return }
        isInspecting = true
        errorMessage = nil
        unexpectedOverwrites = []
        let sourceArg: String? = (selectedSource == "all") ? nil : selectedSource
        let cwdArg = targetWorkspaceCwd
        let conflictJson = "\"\(conflictStrategy)\""
        let keySnapshot = currentPreviewKey
        defer {
            if isCurrentHost(capturedHostId) {
                isInspecting = false
            }
        }

        do {
            let rawJson = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.inspectExternalIdeMigrationJson(
                    hostId: capturedHostId,
                    source: sourceArg,
                    cwd: cwdArg,
                    conflictJson: conflictJson
                )
            }
            guard isCurrentHost(capturedHostId) else { return }
            let decoded = Self.decodeMigrationItems(from: rawJson)
            previewKey = keySnapshot
            previewWireItems = decoded
            didExecuteCurrentPreview = false
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func executeMigration() async {
        guard let capturedHostId = effectiveHostId,
              let desktop = store.session?.desktop,
              let confirmedPreview = activePreviewItems else { return }
        isExecuting = true
        errorMessage = nil
        let sourceArg: String? = (selectedSource == "all") ? nil : selectedSource
        let cwdArg = targetWorkspaceCwd
        let conflictJson = "\"\(conflictStrategy)\""
        let keySnapshot = currentPreviewKey
        let previewDomain = confirmedPreview.map { $0.toDomainItem() }
        defer {
            if isCurrentHost(capturedHostId) {
                isExecuting = false
            }
        }

        do {
            let rawJson = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.executeExternalIdeMigrationJson(
                    hostId: capturedHostId,
                    source: sourceArg,
                    cwd: cwdArg,
                    conflictJson: conflictJson
                )
            }
            guard isCurrentHost(capturedHostId) else { return }
            let resultWire = Self.decodeMigrationItems(from: rawJson)
            let resultDomain = resultWire.map { $0.toDomainItem() }
            previewKey = keySnapshot
            previewWireItems = resultWire
            didExecuteCurrentPreview = true
            unexpectedOverwrites = OrbitIdeMigrationModel.unexpectedOverwrites(
                preview: previewDomain,
                result: resultDomain
            )
            store.showToast(
                OrbitL10n.fmt("Migrated %d item(s)", resultWire.count),
                style: unexpectedOverwrites.isEmpty ? .success : .warning
            )
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private static func decodeMigrationItems(from rawJson: String) -> [OrbitWireIdeMigrationItem] {
        guard let data = rawJson.data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([OrbitWireIdeMigrationItem].self, from: data)) ?? []
    }

    private func migrationDecisionTone(_ decision: String) -> OrbitSettingsBadgeTone {
        switch decision.lowercased() {
        case "create": return .success
        case "overwrite": return .warning
        case "error": return .danger
        default: return .neutral
        }
    }
}
