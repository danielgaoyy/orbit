import Foundation
import SwiftUI

// MARK: - Path-Scoped Rules Wire DTOs, Token Budget Ledger & Zero-Data-Loss Editor Sheet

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

struct OrbitWirePathRulesSnapshot: Decodable, Equatable, Sendable {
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

struct OrbitPathRulesFormView: View {
    let hostId: String
    let cwd: String
    let rulesSnapshot: OrbitWirePathRulesSnapshot?
    let highlightedSettingId: String?
    let onToggleRule: (OrbitWireUpsertPathRuleRequest) -> Void
    let onEditRule: (OrbitWirePathScopedRule) -> Void
    let onDeleteRule: (OrbitWirePathScopedRule) -> Void

    @Environment(\.orbitPalette) private var palette
    private let l10n = OrbitLocalizationState.shared

    var body: some View {
        let _ = l10n.revision
        let alwaysTokens = Int(rulesSnapshot?.total_always_tokens ?? 0)
        let hardCap = 24_000
        let warnCap = 8_000
        let fraction = min(1.0, Double(alwaysTokens) / Double(hardCap))
        let gaugeColor: Color = alwaysTokens >= hardCap ? palette.danger : (alwaysTokens >= warnCap ? palette.warning : palette.direct)
        let rules = rulesSnapshot?.rules ?? []
        let triggerModes = ["always", "glob_auto_attach", "agent_decided", "manual"]

        Form {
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
                                            onToggleRule(req)
                                        }
                                    ))
                                    .labelsHidden()
                                    .toggleStyle(.switch)
                                    .controlSize(.small)

                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack(spacing: 6) {
                                            Text(rule.name).font(.system(size: 13, weight: .semibold))
                                            OrbitSettingsStatusBadge(text: Self.ruleScopeBadge(rule.scope))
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
                                        onEditRule(rule)
                                    }
                                    .controlSize(.small)
                                    Button(role: .destructive) {
                                        onDeleteRule(rule)
                                    } label: {
                                        Image(systemName: "trash")
                                    }
                                    .controlSize(.small)
                                }
                                .padding(.vertical, 2)
                            }
                        } header: {
                            Text("\(Self.triggerDisplayName(trigger)) (\(group.count))")
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private static func ruleScopeBadge(_ raw: String) -> String {
        switch raw {
        case "project_orbit": return ".orbit"
        case "project_claude": return ".claude"
        case "project_cursor": return ".cursor"
        case "user_global": return "Global"
        default: return raw
        }
    }

    private static func triggerDisplayName(_ raw: String) -> String {
        switch raw {
        case "always": return OrbitL10n.tr("Always Applied")
        case "glob_auto_attach": return OrbitL10n.tr("Glob Auto-Attach")
        case "agent_decided": return OrbitL10n.tr("Agent Decided")
        case "manual": return OrbitL10n.tr("Manual (@mention)")
        default: return raw
        }
    }
}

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
                    .disabled(existing != nil)
                TextField(OrbitL10n.tr("Description"), text: $description)
                Picker(OrbitL10n.tr("Scope"), selection: $scope) {
                    Text(".orbit/rules").tag("project_orbit")
                    Text(".claude/rules").tag("project_claude")
                    Text(".cursor/rules").tag("project_cursor")
                    Text(OrbitL10n.tr("User Global")).tag("user_global")
                }
                .disabled(existing != nil)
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
                        OrbitMacActivitySpinner(.compact)
                    } else {
                        Text(OrbitL10n.tr("Save Rule"))
                    }
                }
                .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                .disabled(!canSubmit || isSaving)
            }
        }
        .padding(20)
        .frame(width: 540, height: 570)
        .orbitSheetBackdropDismissDisabled(isSaving)
    }
}
