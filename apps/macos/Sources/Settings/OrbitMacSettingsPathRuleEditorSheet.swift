import Foundation
import SwiftUI

// MARK: - Zero-Data-Loss Path-Scoped Rule Editor Sheet

struct OrbitPathRuleEditorSheet: View {
    let hostId: String
    let cwd: String
    let existing: OrbitWirePathScopedRule?
    let onSave: @MainActor (OrbitWireUpsertPathRuleRequest) async throws -> Void
    let onCancel: () -> Void

    private let l10n = OrbitLocalizationState.shared
    @State private var scope: String
    @State private var name: String
    @State private var description: String
    @State private var triggerMode: String
    @State private var globsText: String
    @State private var enabled: Bool
    @State private var bodyText: String
    @State private var isSaving: Bool = false
    @State private var sheetError: String? = nil

    init(
        hostId: String,
        cwd: String,
        existing: OrbitWirePathScopedRule?,
        onSave: @escaping @MainActor (OrbitWireUpsertPathRuleRequest) async throws -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.hostId = hostId
        self.cwd = cwd
        self.existing = existing
        self.onSave = onSave
        self.onCancel = onCancel
        _scope = State(initialValue: existing?.scope ?? "project_orbit")
        _name = State(initialValue: existing?.name ?? "")
        _description = State(initialValue: existing?.description ?? "")
        _triggerMode = State(initialValue: existing?.trigger_mode ?? "glob_auto_attach")
        _globsText = State(initialValue: (existing?.globs ?? []).joined(separator: "\n"))
        _enabled = State(initialValue: existing?.enabled ?? true)
        _bodyText = State(initialValue: existing?.body ?? "")
    }

    var body: some View {
        let _ = l10n.revision
        let canSubmit = !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        VStack(alignment: .leading, spacing: 14) {
            Text(existing == nil ? OrbitL10n.tr("New Path-Scoped Rule") : OrbitL10n.tr("Edit Path-Scoped Rule"))
                .font(.headline)

            if let sheetError {
                OrbitSettingsFeedbackBanner(message: sheetError, tone: .danger) {
                    self.sheetError = nil
                }
            }

            Form {
                TextField(OrbitL10n.tr("Rule Name (slug)"), text: $name)
                TextField(OrbitL10n.tr("Description"), text: $description)
                Picker(OrbitL10n.tr("Scope"), selection: $scope) {
                    Text(".orbit/rules").tag("project_orbit")
                    Text(".claude/rules").tag("project_claude")
                    Text(".cursor/rules").tag("project_cursor")
                    Text(OrbitL10n.tr("User Global")).tag("user_global")
                }
                Picker(OrbitL10n.tr("Trigger Mode"), selection: $triggerMode) {
                    Text(OrbitL10n.tr("Always Applied")).tag("always")
                    Text(OrbitL10n.tr("Glob Auto-Attach")).tag("glob_auto_attach")
                    Text(OrbitL10n.tr("Agent Decided")).tag("agent_decided")
                    Text(OrbitL10n.tr("Manual")).tag("manual")
                }
                if triggerMode == "glob_auto_attach" {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(OrbitL10n.tr("File Globs (one per line, e.g. src/**/*.swift)"))
                            .font(.caption).foregroundStyle(.secondary)
                        TextEditor(text: $globsText)
                            .font(.system(size: 12, design: .monospaced))
                            .frame(minHeight: 56)
                    }
                }
                Toggle(OrbitL10n.tr("Enabled"), isOn: $enabled)
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(OrbitL10n.tr("Rule Instructions (Markdown)"))
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Text("~\(OrbitSettingsFormatters.estimateTokens(bodyText)) tokens")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    TextEditor(text: $bodyText)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(minHeight: 140)
                }
            }
            .formStyle(.grouped)
            .disabled(isSaving)

            HStack {
                Spacer()
                Button(OrbitL10n.tr("Cancel"), action: onCancel)
                    .disabled(isSaving)
                Button {
                    let globs = globsText.split(whereSeparator: \.isNewline)
                        .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    let req = OrbitWireUpsertPathRuleRequest(
                        host_id: hostId,
                        cwd: cwd,
                        scope: scope,
                        name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                        description: description.trimmingCharacters(in: .whitespacesAndNewlines),
                        trigger_mode: triggerMode,
                        globs: globs,
                        enabled: enabled,
                        body: bodyText,
                        expected_etag: existing?.etag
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
                        Text(OrbitL10n.tr("Save Rule"))
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canSubmit || isSaving)
            }
        }
        .padding(20)
        .frame(width: 540, height: 570)
    }
}
