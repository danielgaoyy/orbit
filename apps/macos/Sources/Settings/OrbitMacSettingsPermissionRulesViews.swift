import Foundation
import SwiftUI

struct WireSandboxPolicy: Codable, Equatable, Sendable {
    var mode: String
    var writable_roots: [String]
    var denied_read_paths: [String]
    var allow_network: Bool
    var allowed_domains: [String]
    var denied_domains: [String]
}

enum OrbitGuardianFormatting {
    static func decisionLabel(_ d: GuardianDecision) -> String {
        switch d {
        case .autoAllow: return OrbitL10n.tr("Auto-Allow")
        case .requireHuman: return OrbitL10n.tr("Human")
        case .autoDeny: return OrbitL10n.tr("Auto-Deny")
        }
    }

    static func decisionTone(_ d: GuardianDecision) -> OrbitSettingsBadgeTone {
        switch d {
        case .autoAllow: return .success
        case .requireHuman: return .warning
        case .autoDeny: return .danger
        }
    }

    static func riskLabel(_ r: GuardianRiskLevel) -> String {
        switch r {
        case .low: return "Low"
        case .medium: return "Medium"
        case .high: return "High"
        case .critical: return "Critical"
        }
    }

    static func riskTone(_ r: GuardianRiskLevel) -> OrbitSettingsBadgeTone {
        switch r {
        case .low: return .success
        case .medium: return .warning
        case .high, .critical: return .danger
        }
    }
}

// MARK: - Permission Rules Ledger Sub-Tab & Zero-Data-Loss Add Permission Rule Sheet

struct OrbitPermissionRulesSections: View {
    let rawPermissionRules: [PermissionRuleRecord]
    @Binding var ruleSearchQuery: String
    @Binding var ruleFilterTab: OrbitPermissionRuleFilterTab
    let highlightedSettingId: String?
    let onAddRule: () -> Void
    let onRevokeAllAlwaysAllow: () -> Void
    let onDeleteRule: (String) -> Void

    private let l10n = OrbitLocalizationState.shared
    @State private var pendingDeleteRule: OrbitPermissionRuleRecord? = nil

    private var domainPermissionRules: [OrbitPermissionRuleRecord] {
        rawPermissionRules.map { rec in
            OrbitPermissionRuleRecord(
                id: rec.id,
                decision: rec.decision == .deny ? .deny : .allow,
                scopeKind: rec.scopeKind == .project ? .project : .host,
                projectCwd: rec.projectCwd,
                toolKind: Self.mapToolKind(rec.toolKind),
                patternKind: Self.mapPatternKind(rec.patternKind),
                provider: rec.provider.map(OrbitSettingsProviderCatalog.providerSlug),
                pattern: rec.pattern,
                source: rec.source == .alwaysAllowGrant ? .alwaysAllowGrant : .manual,
                note: rec.note
            )
        }
    }

    var body: some View {
        let _ = l10n.revision
        let filtered = OrbitPermissionRulesModel.filterRules(
            domainPermissionRules,
            query: ruleSearchQuery,
            filter: ruleFilterTab
        )
        let groups = OrbitPermissionRulesModel.groupRulesByScope(
            filtered,
            hostScopeLabel: OrbitL10n.tr("Host-wide Rules")
        )
        let alwaysAllowCount = OrbitPermissionRulesModel.countAlwaysAllowRules(domainPermissionRules)
        let rawById = Dictionary(uniqueKeysWithValues: rawPermissionRules.map { ($0.id, $0) })

        Section {
            HStack(spacing: 8) {
                TextField(OrbitL10n.tr("Search rules, tools, paths, notes…"), text: $ruleSearchQuery)
                    .textFieldStyle(.roundedBorder)
                Button(action: onAddRule) {
                    Label(OrbitL10n.tr("Add Rule"), systemImage: "plus")
                }
                .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
            }

            HStack(spacing: 8) {
                Picker("", selection: $ruleFilterTab) {
                    Text(OrbitL10n.tr("All")).tag(OrbitPermissionRuleFilterTab.all)
                    Text(OrbitL10n.tr("Always Allow")).tag(OrbitPermissionRuleFilterTab.alwaysAllow)
                    Text(OrbitL10n.tr("Manual")).tag(OrbitPermissionRuleFilterTab.manual)
                    Text(OrbitL10n.tr("Deny")).tag(OrbitPermissionRuleFilterTab.deny)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 340)

                Spacer()

                if alwaysAllowCount > 0 {
                    Button(role: .destructive, action: onRevokeAllAlwaysAllow) {
                        Text(OrbitL10n.fmt("Revoke Always-Allow (%d)", alwaysAllowCount))
                    }
                    .controlSize(.small)
                }
            }
        } header: {
            Text(OrbitL10n.tr("Filter & Manage Rules"))
        }
        .orbitSettingsScrollAnchor("permissionRules.sectionTitle", highlightedId: highlightedSettingId)

        Group {
            if groups.isEmpty {
                Section {
                    Text(
                        rawPermissionRules.isEmpty
                            ? OrbitL10n.tr("No persistent permission rules configured on this host.")
                            : OrbitL10n.tr("No permission rules match your current filter.")
                    )
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                }
            } else {
                ForEach(groups) { group in
                Section {
                    ForEach(group.rules) { rule in
                        let raw = rawById[rule.id]
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    OrbitSettingsStatusBadge(
                                        text: rule.decision == .allow ? OrbitL10n.tr("Allow") : OrbitL10n.tr("Deny"),
                                        tone: rule.decision == .allow ? .success : .danger
                                    )
                                    OrbitSettingsStatusBadge(
                                        text: rule.source == .alwaysAllowGrant ? OrbitL10n.tr("Always Allow") : OrbitL10n.tr("Manual"),
                                        tone: rule.source == .alwaysAllowGrant ? .info : .neutral
                                    )
                                    OrbitSettingsStatusBadge(text: Self.toolBadgeLabel(rule.toolKind))
                                    OrbitSettingsStatusBadge(
                                        text: Self.patternBadgeLabel(rawKind: raw?.patternKind, fallback: rule.patternKind)
                                    )
                                    if let prov = rule.provider, !prov.isEmpty {
                                        OrbitSettingsStatusBadge(text: OrbitSettingsProviderCatalog.providerLabel(prov))
                                    }
                                }
                                Text(rule.pattern)
                                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                                    .textSelection(.enabled)
                                HStack(spacing: 8) {
                                    if let raw, raw.matchCount > 0 {
                                        Text(OrbitL10n.fmt("Matched %llu×", raw.matchCount))
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                    if let note = rule.note, !note.isEmpty {
                                        Text(note)
                                            .font(.system(size: 11))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                            }
                            Spacer()
                            Button(role: .destructive) {
                                pendingDeleteRule = rule
                            } label: {
                                Image(systemName: "trash")
                            }
                            .controlSize(.small)
                            .help(OrbitL10n.tr("Delete Rule"))
                        }
                        .padding(.vertical, 2)
                    }
                } header: {
                    Text("\(group.scopeLabel) (\(group.rules.count))")
                }
            }
            }
        }
        .confirmationDialog(
            OrbitL10n.tr("Delete Permission Rule?"),
            isPresented: Binding(
                get: { pendingDeleteRule != nil },
                set: { if !$0 { pendingDeleteRule = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let rule = pendingDeleteRule {
                Button(OrbitL10n.tr("Delete Rule"), role: .destructive) {
                    let ruleId = rule.id
                    pendingDeleteRule = nil
                    onDeleteRule(ruleId)
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {
                pendingDeleteRule = nil
            }
        } message: {
            if let rule = pendingDeleteRule {
                Text(
                    OrbitL10n.fmt(
                        "Delete rule \"%@\"? Future matching operations will prompt for approval again.",
                        rule.pattern
                    )
                )
            }
        }
    }

    private static func mapToolKind(_ k: PermissionRuleToolKind) -> OrbitPermissionRuleToolKind {
        switch k {
        case .shell: return .shell
        case .fileWrite: return .fileWrite
        case .fileRead: return .fileRead
        case .mcpTool: return .mcpTool
        case .network: return .network
        case .any: return .any
        }
    }

    private static func mapPatternKind(_ k: PermissionRulePatternKind) -> OrbitPermissionRulePatternKind {
        switch k {
        case .commandPrefix, .exactCommand: return .commandPrefix
        case .pathGlob: return .pathGlob
        case .toolName: return .toolName
        }
    }

    private static func toolBadgeLabel(_ kind: OrbitPermissionRuleToolKind) -> String {
        switch kind {
        case .shell: return OrbitL10n.tr("Shell")
        case .fileWrite: return OrbitL10n.tr("File Write")
        case .fileRead: return OrbitL10n.tr("File Read")
        case .mcpTool: return OrbitL10n.tr("MCP Tool")
        case .network: return OrbitL10n.tr("Network")
        case .any: return OrbitL10n.tr("Any Tool")
        }
    }

    private static func patternBadgeLabel(
        rawKind: PermissionRulePatternKind?,
        fallback: OrbitPermissionRulePatternKind
    ) -> String {
        if let rawKind {
            switch rawKind {
            case .exactCommand: return OrbitL10n.tr("Exact")
            case .commandPrefix: return OrbitL10n.tr("Command Prefix")
            case .pathGlob: return OrbitL10n.tr("Path Glob")
            case .toolName: return OrbitL10n.tr("Tool Name")
            }
        }
        switch fallback {
        case .commandPrefix: return OrbitL10n.tr("Command Prefix")
        case .pathGlob: return OrbitL10n.tr("Path Glob")
        case .toolName: return OrbitL10n.tr("Tool Name")
        }
    }
}

// MARK: - Zero-Data-Loss Add Permission Rule Sheet (All Providers Included)

struct AddPermissionRuleSheet: View {
    let workspaceOptions: [String]
    let onSave: @MainActor (UpsertPermissionRuleInput) async throws -> Void
    let onCancel: () -> Void

    private let l10n = OrbitLocalizationState.shared
    @State private var pendingDeleteRule: OrbitPermissionRuleRecord? = nil
    @State private var draft = OrbitPermissionRulesModel.createInitialDraft()
    @State private var exactCommandMode: Bool = false
    @State private var isSaving: Bool = false
    @State private var sheetError: String? = nil

    var body: some View {
        let _ = l10n.revision

        VStack(alignment: .leading, spacing: 14) {
            Text(OrbitL10n.tr("Add Permission Rule"))
                .font(.headline)

            if let sheetError {
                OrbitSettingsFeedbackBanner(message: sheetError, tone: .danger) {
                    self.sheetError = nil
                }
            }

            Form {
                Picker(OrbitL10n.tr("Decision"), selection: $draft.decision) {
                    Text(OrbitL10n.tr("Allow")).tag(OrbitPermissionRuleDecision.allow)
                    Text(OrbitL10n.tr("Deny")).tag(OrbitPermissionRuleDecision.deny)
                }
                .pickerStyle(.segmented)

                Picker(OrbitL10n.tr("Scope"), selection: $draft.scopeKind) {
                    Text(OrbitL10n.tr("Host-wide")).tag(OrbitPermissionRuleScopeKind.host)
                    Text(OrbitL10n.tr("Project Directory")).tag(OrbitPermissionRuleScopeKind.project)
                }

                if draft.scopeKind == .project {
                    TextField(OrbitL10n.tr("Project path"), text: $draft.projectCwd)
                    if !workspaceOptions.isEmpty {
                        Picker(OrbitL10n.tr("Quick Pick"), selection: $draft.projectCwd) {
                            Text(OrbitL10n.tr("Choose workspace…")).tag("")
                            ForEach(workspaceOptions, id: \.self) { path in
                                Text(OrbitPathLogic.compactPath(path)).tag(path)
                            }
                        }
                    }
                }

                Picker(OrbitL10n.tr("Provider"), selection: $draft.provider) {
                    Text(OrbitL10n.tr("All Providers")).tag("all")
                    ForEach(OrbitSettingsProviderCatalog.allSelectableProviders) { opt in
                        Text(opt.label).tag(opt.slug)
                    }
                }

                Picker(OrbitL10n.tr("Tool Kind"), selection: $draft.toolKind) {
                    Text(OrbitL10n.tr("permissionRules.toolShell", defaultValue: "Shell")).tag(OrbitPermissionRuleToolKind.shell)
                    Text(OrbitL10n.tr("permissionRules.toolFileWrite", defaultValue: "File write")).tag(OrbitPermissionRuleToolKind.fileWrite)
                    Text(OrbitL10n.tr("permissionRules.toolFileRead", defaultValue: "File read")).tag(OrbitPermissionRuleToolKind.fileRead)
                    Text(OrbitL10n.tr("permissionRules.toolMcpTool", defaultValue: "MCP tool")).tag(OrbitPermissionRuleToolKind.mcpTool)
                    Text(OrbitL10n.tr("permissionRules.toolNetwork", defaultValue: "Network")).tag(OrbitPermissionRuleToolKind.network)
                    Text(OrbitL10n.tr("permissionRules.toolAny", defaultValue: "Any tool")).tag(OrbitPermissionRuleToolKind.any)
                }
                .onChange(of: draft.toolKind) { _, next in
                    draft.patternKind = OrbitPermissionRulesModel.defaultPatternKind(for: next)
                    if next != .shell { exactCommandMode = false }
                }

                Picker(OrbitL10n.tr("Pattern Kind"), selection: $draft.patternKind) {
                    Text(OrbitL10n.tr("permissionRules.patternCommandPrefix", defaultValue: "Command prefix")).tag(OrbitPermissionRulePatternKind.commandPrefix)
                    Text(OrbitL10n.tr("permissionRules.patternPathGlob", defaultValue: "Path glob")).tag(OrbitPermissionRulePatternKind.pathGlob)
                    Text(OrbitL10n.tr("permissionRules.patternToolName", defaultValue: "Tool name")).tag(OrbitPermissionRulePatternKind.toolName)
                }

                if draft.patternKind == .commandPrefix {
                    Toggle(OrbitL10n.tr("Match exact command only"), isOn: $exactCommandMode)
                }

                TextField(OrbitL10n.tr("Pattern (e.g. git status, src/**/*.ts)"), text: $draft.pattern)
                TextField(OrbitL10n.tr("Note (optional)"), text: $draft.note)
            }
            .formStyle(.grouped)
            .disabled(isSaving)

            HStack {
                Spacer()
                Button(OrbitL10n.tr("Cancel"), action: onCancel)
                    .disabled(isSaving)
                Button {
                    let input = buildInput()
                    Task { @MainActor in
                        isSaving = true
                        sheetError = nil
                        defer { isSaving = false }
                        do {
                            try await onSave(input)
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
                .disabled(
                    isSaving
                        || draft.pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || (draft.scopeKind == .project && draft.projectCwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                )
            }
        }
        .padding(20)
        .frame(width: 490, height: 520)
        .orbitSheetBackdropDismissDisabled(isSaving)
    }

    private func buildInput() -> UpsertPermissionRuleInput {
        let cleanPattern = draft.pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCwdCheck = draft.projectCwd.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCwd = draft.projectCwd.trimmingCharacters(in: .newlines)
        let cleanNote = draft.note.trimmingCharacters(in: .whitespacesAndNewlines)
        let protoPattern: PermissionRulePatternKind = {
            switch draft.patternKind {
            case .commandPrefix: return exactCommandMode ? .exactCommand : .commandPrefix
            case .pathGlob: return .pathGlob
            case .toolName: return .toolName
            }
        }()
        let protoTool: PermissionRuleToolKind = {
            switch draft.toolKind {
            case .shell: return .shell
            case .fileWrite: return .fileWrite
            case .fileRead: return .fileRead
            case .mcpTool: return .mcpTool
            case .network: return .network
            case .any: return .any
            }
        }()
        return UpsertPermissionRuleInput(
            id: nil,
            scopeKind: draft.scopeKind == .project ? .project : .host,
            projectCwd: draft.scopeKind == .project && !cleanCwdCheck.isEmpty ? cleanCwd : nil,
            provider: draft.provider == "all" ? nil : OrbitSettingsProviderCatalog.protocolProvider(fromSlug: draft.provider),
            toolKind: protoTool,
            patternKind: protoPattern,
            pattern: cleanPattern,
            decision: draft.decision == .deny ? .deny : .allow,
            source: .manual,
            note: cleanNote.isEmpty ? nil : cleanNote
        )
    }
}
