import Foundation
import SwiftUI

// MARK: - Agent Profile Wire DTOs & Zero-Data-Loss Editor Sheet

struct OrbitWireMcpToolPolicy: Codable, Equatable, Sendable {
    var enabled: Bool = true
    var disabled_tools: [String] = []
    var enabled_packs: [String]? = nil
    var disabled_packs: [String] = []

    init(
        enabled: Bool = true,
        disabled_tools: [String] = [],
        enabled_packs: [String]? = nil,
        disabled_packs: [String] = []
    ) {
        self.enabled = enabled
        self.disabled_tools = disabled_tools
        self.enabled_packs = enabled_packs
        self.disabled_packs = disabled_packs
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        disabled_tools = try c.decodeIfPresent([String].self, forKey: .disabled_tools) ?? []
        enabled_packs = try c.decodeIfPresent([String].self, forKey: .enabled_packs)
        disabled_packs = try c.decodeIfPresent([String].self, forKey: .disabled_packs) ?? []
    }
}

struct OrbitWireAgentProfile: Codable, Equatable, Sendable {
    var profile_id: String
    var name: String
    var provider: String
    var acp_agent_id: String?
    var model: String?
    var effort: String?
    var fast_mode: Bool
    var mode: String
    var when_to_use: String
    var system_prompt_append: String?
    var mcp_policy: OrbitWireMcpToolPolicy
    var created_at: String
    var updated_at: String

    init(
        profile_id: String,
        name: String,
        provider: String,
        acp_agent_id: String? = nil,
        model: String? = nil,
        effort: String? = nil,
        fast_mode: Bool = false,
        mode: String = "accept_edits",
        when_to_use: String = "",
        system_prompt_append: String? = nil,
        mcp_policy: OrbitWireMcpToolPolicy = OrbitWireMcpToolPolicy(),
        created_at: String,
        updated_at: String
    ) {
        self.profile_id = profile_id
        self.name = name
        self.provider = provider
        self.acp_agent_id = acp_agent_id
        self.model = model
        self.effort = effort
        self.fast_mode = fast_mode
        self.mode = mode
        self.when_to_use = when_to_use
        self.system_prompt_append = system_prompt_append
        self.mcp_policy = mcp_policy
        self.created_at = created_at
        self.updated_at = updated_at
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let fallbackNow = OrbitSettingsFormatters.currentIso8601Timestamp()
        profile_id = try c.decode(String.self, forKey: .profile_id)
        name = try c.decode(String.self, forKey: .name)
        provider = try c.decode(String.self, forKey: .provider)
        acp_agent_id = try c.decodeIfPresent(String.self, forKey: .acp_agent_id)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        effort = try c.decodeIfPresent(String.self, forKey: .effort)
        fast_mode = try c.decodeIfPresent(Bool.self, forKey: .fast_mode) ?? false
        mode = try c.decodeIfPresent(String.self, forKey: .mode) ?? "accept_edits"
        when_to_use = try c.decodeIfPresent(String.self, forKey: .when_to_use) ?? ""
        system_prompt_append = try c.decodeIfPresent(String.self, forKey: .system_prompt_append)
        mcp_policy = try c.decodeIfPresent(OrbitWireMcpToolPolicy.self, forKey: .mcp_policy) ?? OrbitWireMcpToolPolicy()
        created_at = try c.decodeIfPresent(String.self, forKey: .created_at) ?? fallbackNow
        updated_at = try c.decodeIfPresent(String.self, forKey: .updated_at) ?? fallbackNow
    }
}

struct OrbitAgentProfileEditorSheet: View {
    let existing: OrbitMacAgentProfileSummary?
    let existingFull: OrbitWireAgentProfile?
    let catalogs: [FfiProviderModelCatalog]
    var isHydratingFull: Bool = false
    var onRetryHydrate: (() -> Void)? = nil
    let onSave: @MainActor (OrbitWireAgentProfile) async throws -> Void
    let onCancel: () -> Void

    @Environment(\.orbitPalette) private var palette
    private let l10n = OrbitLocalizationState.shared

    @State private var name: String
    @State private var provider: String
    @State private var model: String
    @State private var mode: String
    @State private var whenToUse: String
    @State private var systemPromptAppend: String
    @State private var disabledToolsText: String
    @State private var mcpEnabled: Bool
    @State private var fastMode: Bool
    @State private var isSaving: Bool = false
    @State private var sheetError: String? = nil

    private var isUnhydratedExistingEdit: Bool {
        existing != nil && existingFull == nil
    }

    init(
        existing: OrbitMacAgentProfileSummary?,
        existingFull: OrbitWireAgentProfile?,
        catalogs: [FfiProviderModelCatalog],
        isHydratingFull: Bool = false,
        onRetryHydrate: (() -> Void)? = nil,
        onSave: @escaping @MainActor (OrbitWireAgentProfile) async throws -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.existing = existing
        self.existingFull = existingFull
        self.catalogs = catalogs
        self.isHydratingFull = isHydratingFull
        self.onRetryHydrate = onRetryHydrate
        self.onSave = onSave
        self.onCancel = onCancel
        _name = State(initialValue: existingFull?.name ?? existing?.name ?? "")
        _provider = State(initialValue: existingFull?.provider ?? existing?.provider ?? "claude_code")
        _model = State(initialValue: existingFull?.model ?? existing?.model ?? "")
        _mode = State(initialValue: existingFull?.mode ?? existing?.mode ?? "accept_edits")
        _whenToUse = State(initialValue: existingFull?.when_to_use ?? existing?.whenToUse ?? "")
        _systemPromptAppend = State(initialValue: existingFull?.system_prompt_append ?? "")
        _disabledToolsText = State(initialValue: (existingFull?.mcp_policy.disabled_tools ?? []).joined(separator: ", "))
        _mcpEnabled = State(initialValue: existingFull?.mcp_policy.enabled ?? true)
        _fastMode = State(initialValue: existingFull?.fast_mode ?? existing?.fastMode ?? false)
    }

    var body: some View {
        let _ = l10n.revision

        VStack(alignment: .leading, spacing: 14) {
            Text(existing == nil ? OrbitL10n.tr("New Agent Profile") : OrbitL10n.tr("Edit Agent Profile"))
                .font(.headline)

            if let sheetError {
                OrbitSettingsFeedbackBanner(message: sheetError, tone: .danger) {
                    self.sheetError = nil
                }
            }

            if isUnhydratedExistingEdit {
                if isHydratingFull {
                    HStack(spacing: 10) {
                        OrbitMacActivitySpinner(.compact)
                        Text(OrbitL10n.tr("Loading full profile settings from host…"))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                } else if let onRetryHydrate {
                    OrbitSettingsFeedbackBanner(
                        message: OrbitL10n.tr(
                            "Full profile settings (system prompt append, MCP tool/pack policy, and creation metadata) were not hydrated from the host for this summary. Retry loading before saving to prevent overwriting unhydrated fields."
                        ),
                        tone: .warning,
                        onRetry: onRetryHydrate
                    )
                } else {
                    OrbitSettingsFeedbackBanner(
                        message: OrbitL10n.tr(
                            "Full profile settings (system prompt append, MCP tool/pack policy, and creation metadata) were not hydrated from the host for this summary. Retry loading before saving to prevent overwriting unhydrated fields."
                        ),
                        tone: .warning
                    )
                }
            }

            Form {
                TextField(OrbitL10n.tr("Profile Name"), text: $name)
                Picker(OrbitL10n.tr("Provider"), selection: $provider) {
                    ForEach(OrbitSettingsProviderCatalog.allSelectableProviders) { opt in
                        Text(opt.label).tag(opt.slug)
                    }
                }
                TextField(OrbitL10n.tr("Model (optional)"), text: $model)
                Picker(OrbitL10n.tr("Permission Mode"), selection: $mode) {
                    Text(OrbitL10n.tr("Always Ask")).tag("default")
                    Text(OrbitL10n.tr("Accept Edits")).tag("accept_edits")
                    Text(OrbitL10n.tr("Auto")).tag("auto")
                    Text(OrbitL10n.tr("Plan Only")).tag("plan")
                    Text(OrbitL10n.tr("Full Access")).tag("full_access")
                }
                TextField(OrbitL10n.tr("When to Use (Routing Guidance)"), text: $whenToUse)
                TextField(OrbitL10n.tr("Disabled Tools (comma-separated)"), text: $disabledToolsText)
                Toggle(OrbitL10n.tr("Inject Built-In MCP Tools"), isOn: $mcpEnabled)
                Toggle(OrbitL10n.tr("Fast Mode"), isOn: $fastMode)
                VStack(alignment: .leading, spacing: 4) {
                    Text(OrbitL10n.tr("System Prompt Append"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextEditor(text: $systemPromptAppend)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(minHeight: 72)
                }
            }
            .formStyle(.grouped)
            .disabled(isUnhydratedExistingEdit || isSaving)

            HStack {
                Spacer()
                Button(OrbitL10n.tr("Cancel"), action: onCancel)
                    .disabled(isSaving)
                Button {
                    let wire = buildWireProfile()
                    Task { @MainActor in
                        isSaving = true
                        sheetError = nil
                        defer { isSaving = false }
                        do {
                            try await onSave(wire)
                        } catch {
                            sheetError = error.localizedDescription
                        }
                    }
                } label: {
                    if isSaving {
                        OrbitMacActivitySpinner(.compact)
                    } else {
                        Text(OrbitL10n.tr("Save"))
                    }
                }
                .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                .disabled(
                    isSaving
                        || isUnhydratedExistingEdit
                        || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )
            }
        }
        .padding(20)
        .frame(width: 520, height: 570)
        .orbitSheetBackdropDismissDisabled(isSaving)
        .onChange(of: existingFull) { _, hydrated in
            guard let hydrated else { return }
            name = hydrated.name
            provider = hydrated.provider
            model = hydrated.model ?? ""
            mode = hydrated.mode
            whenToUse = hydrated.when_to_use
            systemPromptAppend = hydrated.system_prompt_append ?? ""
            disabledToolsText = hydrated.mcp_policy.disabled_tools.joined(separator: ", ")
            mcpEnabled = hydrated.mcp_policy.enabled
            fastMode = hydrated.fast_mode
        }
    }

    private func buildWireProfile() -> OrbitWireAgentProfile {
        let now = OrbitSettingsFormatters.currentIso8601Timestamp()
        let disabled = disabledToolsText
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPrompt = systemPromptAppend.trimmingCharacters(in: .whitespacesAndNewlines)
        return OrbitWireAgentProfile(
            profile_id: existingFull?.profile_id ?? existing?.profileId ?? "",
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            provider: provider,
            acp_agent_id: provider == "acp" ? (existingFull?.acp_agent_id ?? existing?.acpAgentId ?? "hermes") : nil,
            model: cleanModel.isEmpty ? nil : cleanModel,
            effort: existingFull?.effort ?? existing?.effort,
            fast_mode: fastMode,
            mode: mode,
            when_to_use: whenToUse.trimmingCharacters(in: .whitespacesAndNewlines),
            system_prompt_append: cleanPrompt.isEmpty ? nil : cleanPrompt,
            mcp_policy: OrbitWireMcpToolPolicy(
                enabled: mcpEnabled,
                disabled_tools: disabled,
                enabled_packs: existingFull?.mcp_policy.enabled_packs,
                disabled_packs: existingFull?.mcp_policy.disabled_packs ?? []
            ),
            created_at: existingFull?.created_at ?? now,
            updated_at: now
        )
    }
}
