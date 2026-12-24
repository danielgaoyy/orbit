import CoreGraphics
import Foundation

// MARK: - Provider, ACP/Hermes, Model Metadata, 3-Level Orchestrator Grouping & Thinking Effort

extension OrbitMacComposerLogic {
    static func providerKey(_ provider: FfiProviderKind) -> String {
        switch provider {
        case .claudeCode: return "claude_code"
        case .codex: return "codex"
        case .antigravity: return "antigravity"
        case .openCode: return "opencode"
        case .geminiCli: return "gemini_cli"
        case .cursorAgent: return "cursor_agent"
        case .copilot: return "copilot"
        case .goose: return "goose"
        case .pi: return "pi"
        case .kimi: return "kimi"
        case .cline: return "cline"
        case .mistralVibe: return "mistral_vibe"
        case .augment: return "augment"
        case .dsh: return "dsh"
        case .acp: return "acp"
        }
    }

    static func providerDisplayName(_ provider: FfiProviderKind) -> String {
        switch provider {
        case .claudeCode: return "Claude Code"
        case .codex: return "Codex"
        case .antigravity: return "Antigravity"
        case .openCode: return "OpenCode"
        case .geminiCli: return "Gemini CLI"
        case .cursorAgent: return "Cursor Agent"
        case .copilot: return "GitHub Copilot"
        case .goose: return "Goose"
        case .pi: return "Pi"
        case .kimi: return "Kimi"
        case .cline: return "Cline"
        case .mistralVibe: return "Mistral Vibe"
        case .augment: return "Augment"
        case .dsh: return "DeepSeek Harness"
        case .acp: return "Custom Agents"
        }
    }

    static func providerShortAlias(_ provider: FfiProviderKind) -> String {
        switch provider {
        case .claudeCode: return "Claude"
        case .codex: return "Codex"
        case .antigravity: return "AGY"
        case .openCode: return "OpenCode"
        case .geminiCli: return "Gemini"
        case .cursorAgent: return "Cursor"
        case .copilot: return "Copilot"
        case .goose: return "Goose"
        case .pi: return "Pi"
        case .kimi: return "Kimi"
        case .cline: return "Cline"
        case .mistralVibe: return "Vibe"
        case .augment: return "Augment"
        case .dsh: return "DSH"
        case .acp: return "Custom"
        }
    }

    static func installedAcpAgents(
        from acpAgents: [FfiAcpAgentAvailability]
    ) -> [FfiAcpAgentAvailability] {
        acpAgents.filter { $0.installed && $0.spec.enabled }
    }

    static func selectableProviders(
        from catalogs: [FfiProviderModelCatalog],
        availableProviders: [FfiProviderKind]? = nil,
        currentProvider: FfiProviderKind,
        acpAgents: [FfiAcpAgentAvailability] = []
    ) -> [FfiProviderKind] {
        let hasInstalledAcp = !installedAcpAgents(from: acpAgents).isEmpty
        var result: [FfiProviderKind] = []
        var seen: Set<FfiProviderKind> = []

        if let installed = availableProviders, !installed.isEmpty || hasInstalledAcp {
            let installedSet = Set(installed)
            // Prefer catalog order for consistent UX while strictly restricting to installed host CLIs.
            for catalog in catalogs where installedSet.contains(catalog.provider) {
                if catalog.provider == .acp && !hasInstalledAcp {
                    continue
                }
                if seen.insert(catalog.provider).inserted {
                    result.append(catalog.provider)
                }
            }
            for provider in installed {
                if provider == .acp && !hasInstalledAcp {
                    continue
                }
                if seen.insert(provider).inserted {
                    result.append(provider)
                }
            }
            if hasInstalledAcp && seen.insert(.acp).inserted {
                result.append(.acp)
            }
            if result.isEmpty, seen.insert(currentProvider).inserted {
                result.append(currentProvider)
            }
            return result
        }

        for catalog in catalogs where !catalog.models.isEmpty {
            if catalog.provider == .acp && !hasInstalledAcp {
                continue
            }
            if seen.insert(catalog.provider).inserted {
                result.append(catalog.provider)
            }
        }
        if hasInstalledAcp && seen.insert(.acp).inserted {
            result.append(.acp)
        }
        if result.isEmpty {
            for provider in defaultFallbackProviders where seen.insert(provider).inserted {
                result.append(provider)
            }
        }
        if seen.insert(currentProvider).inserted {
            result.insert(currentProvider, at: 0)
        }
        return result
    }

    static func convertEffort(_ effort: OrbitReasoningEffort) -> FfiReasoningEffort {
        switch effort {
        case .off: return .off
        case .low: return .low
        case .medium: return .medium
        case .high: return .high
        case .xhigh: return .xhigh
        case .max: return .max
        case .ultra: return .ultra
        }
    }

    static func convertEffort(_ effort: FfiReasoningEffort) -> OrbitReasoningEffort {
        switch effort {
        case .off: return .off
        case .low: return .low
        case .medium: return .medium
        case .high: return .high
        case .xhigh: return .xhigh
        case .max: return .max
        case .ultra: return .ultra
        }
    }

    static func stripAgyEffortSuffix(_ modelId: String) -> String {
        OrbitModelMetadataLogic.stripAgyEffortSuffix(modelId).baseId
    }

    static func stripAgyEffortSuffixWithEffort(
        _ modelId: String
    ) -> (baseId: String, inferredEffort: FfiReasoningEffort?) {
        let stripped = OrbitModelMetadataLogic.stripAgyEffortSuffix(modelId)
        return (stripped.baseId, stripped.inferredEffort.map(convertEffort))
    }

    static func prettifyModelSlug(_ rawId: String, provider: FfiProviderKind) -> String {
        OrbitModelMetadataLogic.prettifyModelSlug(rawId, provider: providerKey(provider))
    }

    static func estimateContextWindowLabel(
        provider: FfiProviderKind,
        modelId: String?
    ) -> String? {
        OrbitModelMetadataLogic.estimateContextWindowLabel(
            provider: providerKey(provider),
            modelId: modelId
        )
    }

    static func resolveActiveModelSpec(
        modelId: String?,
        catalog: FfiProviderModelCatalog?
    ) -> FfiProviderModelSpec? {
        guard let catalog, !catalog.models.isEmpty else { return nil }
        if let raw = modelId?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            if let exact = catalog.models.first(where: { $0.id.caseInsensitiveCompare(raw) == .orderedSame }) {
                return exact
            }
            if catalog.provider == .antigravity {
                let stripped = stripAgyEffortSuffix(raw)
                if let matched = catalog.models.first(where: { $0.id.caseInsensitiveCompare(stripped) == .orderedSame }) {
                    return matched
                }
            }
            if catalog.provider == .dsh {
                let lowered = raw.lowercased()
                if let byTuple = catalog.models.first(where: { spec in
                    let trimmed = spec.id.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard trimmed.hasPrefix("["),
                          let data = trimmed.data(using: .utf8),
                          let parsed = try? JSONSerialization.jsonObject(with: data) as? [String],
                          parsed.count == 2
                    else {
                        return false
                    }
                    let prov = parsed[0].lowercased()
                    let mod = parsed[1].lowercased()
                    return mod == lowered || "\(prov)/\(mod)" == lowered || "\(prov):\(mod)" == lowered
                }) {
                    return byTuple
                }
            }
            if catalog.provider == .claudeCode {
                let lowered = raw.lowercased()
                if let byFamily = catalog.models.first(where: { $0.id.lowercased().contains("-\(lowered)-") }) {
                    return byFamily
                }
            }
        }
        if let configured = catalog.configuredDefaultModel?.trimmingCharacters(in: .whitespacesAndNewlines),
           !configured.isEmpty,
           let matched = catalog.models.first(where: { $0.id.caseInsensitiveCompare(configured) == .orderedSame }) {
            return matched
        }
        return catalog.models.first(where: \.isDefault) ?? catalog.models.first
    }

    static func displayModelLabel(
        modelId: String?,
        spec: FfiProviderModelSpec?,
        provider: FfiProviderKind,
        providerLabel: String? = nil
    ) -> String {
        if let label = spec?.label.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            return formatModelLabel(label, provider: provider)
        }
        if let raw = modelId?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            return formatModelLabel(prettifyModelSlug(raw, provider: provider), provider: provider)
        }
        if let providerLabel = providerLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !providerLabel.isEmpty {
            return providerLabel
        }
        return providerDisplayName(provider)
    }

    static func formatModelLabel(_ rawLabel: String, provider: FfiProviderKind) -> String {
        let trimmed = OrbitModelMetadataLogic.unwrapModelSlugTuple(rawLabel)
        if provider == .claudeCode,
           trimmed.lowercased().hasPrefix("claude "),
           trimmed.count > 7 {
            return String(trimmed.dropFirst(7)).trimmingCharacters(in: .whitespaces)
        }
        return trimmed
    }

    struct ComposerModelPresentation: Equatable, Sendable {
        let provider: FfiProviderKind
        let modelId: String?
        let modelLabel: String
        let effort: FfiReasoningEffort?
        let isFastActive: Bool
        let tooltip: String
        let acpAgentId: String?
        let contextWindowLabel: String?

        init(
            provider: FfiProviderKind,
            modelId: String?,
            modelLabel: String,
            effort: FfiReasoningEffort?,
            isFastActive: Bool,
            tooltip: String,
            acpAgentId: String? = nil,
            contextWindowLabel: String? = nil
        ) {
            self.provider = provider
            self.modelId = modelId
            self.modelLabel = modelLabel
            self.effort = effort
            self.isFastActive = isFastActive
            self.tooltip = tooltip
            self.acpAgentId = acpAgentId
            self.contextWindowLabel = contextWindowLabel
        }
    }

    /// Single source of truth for resolving active thinking effort across the Composer pill,
    /// `OrbitMacAppStore.effectiveComposerEffort`, `NSMenu` checkmarks, and `createSession`.
    /// Precedence matches Tauri/Rust catalog defaults:
    /// desired -> model.defaultEffort -> catalog.configuredDefaultEffort -> option.isDefault -> first.
    static func resolveEffectiveEffort(
        spec: FfiProviderModelSpec?,
        provider: FfiProviderKind,
        desired: FfiReasoningEffort?,
        catalogDefault: FfiReasoningEffort?
    ) -> FfiReasoningEffort? {
        if provider == .acp { return nil }
        let options = thinkingOptions(for: spec, provider: provider)
        guard !options.isEmpty else { return nil }
        if let desired, options.contains(where: { $0.effort == desired }) {
            return desired
        }
        if let modelDefault = spec?.defaultEffort, options.contains(where: { $0.effort == modelDefault }) {
            return modelDefault
        }
        if let catalogDefault, options.contains(where: { $0.effort == catalogDefault }) {
            return catalogDefault
        }
        if let optionDefault = options.first(where: \.isDefault)?.effort {
            return optionDefault
        }
        return options.first?.effort
    }

    /// Resolves provider, model ID, display label, active thinking effort, Fast Mode badge, ACP/Hermes
    /// label, context window hint, and tooltip in a single linear pass over the provider catalog.
    static func resolveModelPresentation(
        provider: FfiProviderKind,
        rawModel: String?,
        providerLabel: String?,
        activeEffort: FfiReasoningEffort?,
        activeFastMode: Bool?,
        catalog: FfiProviderModelCatalog?,
        acpAgentId: String? = nil,
        acpAgents: [FfiAcpAgentAvailability] = []
    ) -> ComposerModelPresentation {
        if provider == .acp {
            let installed = installedAcpAgents(from: acpAgents)
            let resolvedAcpId: String? = {
                if let explicit = acpAgentId?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
                    return explicit
                }
                return installed.first?.spec.id
            }()
            let acpMatch = resolvedAcpId.flatMap { targetId in
                acpAgents.first(where: { $0.spec.id == targetId })
            }
            let acpName: String = {
                if resolvedAcpId == "hermes" { return "Hermes" }
                if let specName = acpMatch?.spec.name.trimmingCharacters(in: .whitespacesAndNewlines),
                   !specName.isEmpty {
                    return specName
                }
                if let label = providerLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !label.isEmpty {
                    return label
                }
                return resolvedAcpId ?? OrbitL10n.tr("composer.acpAgentFallback", defaultValue: "Custom Agent")
            }()
            let cleanRawModel = rawModel?.trimmingCharacters(in: .whitespacesAndNewlines)
            let matchedSpec = cleanRawModel.flatMap { target in
                acpMatch?.availableModels.first(where: { $0.id.caseInsensitiveCompare(target) == .orderedSame })
            }
            let modelDisplay: String? = {
                guard let cleanRawModel, !cleanRawModel.isEmpty else { return nil }
                if resolvedAcpId == "hermes" {
                    let formatted = OrbitHermesAccountModels.formatModelDisplay(
                        id: matchedSpec?.id ?? cleanRawModel,
                        label: matchedSpec?.label
                    )
                    return formatted.name.isEmpty ? cleanRawModel : formatted.name
                }
                if let specLabel = matchedSpec?.label.trimmingCharacters(in: .whitespacesAndNewlines),
                   !specLabel.isEmpty {
                    return specLabel
                }
                return cleanRawModel
            }()
            let triggerLabel = modelDisplay.map { "\(acpName) · \($0)" } ?? acpName
            let tooltip = modelDisplay.map { "\(acpName) · \($0)" } ?? acpName
            return ComposerModelPresentation(
                provider: .acp,
                modelId: matchedSpec?.id ?? cleanRawModel,
                modelLabel: triggerLabel,
                effort: nil,
                isFastActive: false,
                tooltip: tooltip,
                acpAgentId: resolvedAcpId,
                contextWindowLabel: nil
            )
        }

        let spec = resolveActiveModelSpec(modelId: rawModel, catalog: catalog)
        let modelId = spec?.id ?? rawModel ?? catalog?.configuredDefaultModel
        let modelLabel = displayModelLabel(
            modelId: rawModel,
            spec: spec,
            provider: provider,
            providerLabel: providerLabel
        )
        let inferredEffort: FfiReasoningEffort? = {
            if activeEffort != nil { return activeEffort }
            if provider == .antigravity, let rawModel, !rawModel.isEmpty {
                return stripAgyEffortSuffixWithEffort(rawModel).inferredEffort
            }
            return nil
        }()
        let resolvedEffort = resolveEffectiveEffort(
            spec: spec,
            provider: provider,
            desired: inferredEffort,
            catalogDefault: catalog?.configuredDefaultEffort
        )
        let supportsFast = modelSupportsFastMode(provider: provider, spec: spec)
        let isFastActive = supportsFast && (activeFastMode ?? false)
        let contextLabel = estimateContextWindowLabel(provider: provider, modelId: modelId)
        let tooltip: String = {
            if let resolvedEffort {
                return "\(modelLabel) · \(effortLabel(resolvedEffort))"
            }
            return modelLabel
        }()
        return ComposerModelPresentation(
            provider: provider,
            modelId: modelId,
            modelLabel: modelLabel,
            effort: resolvedEffort,
            isFastActive: isFastActive,
            tooltip: tooltip,
            acpAgentId: nil,
            contextWindowLabel: contextLabel
        )
    }

    struct ModelPickerRow: Identifiable, Equatable, Sendable {
        let id: String
        let label: String
        let description: String
        let defaultEffort: FfiReasoningEffort?
        let thinkingOptions: [FfiThinkingOptionSpec]
        let supportsFastMode: Bool

        var hasFlyout: Bool {
            !thinkingOptions.isEmpty || supportsFastMode
        }
    }

    enum ModelPickerEntry: Identifiable, Equatable, Sendable {
        case model(ModelPickerRow)
        case orchestratorGroup(id: String, label: String, children: [ModelPickerRow])

        var id: String {
            switch self {
            case let .model(row):
                return "model:\(row.id)"
            case let .orchestratorGroup(id, _, _):
                return id
            }
        }
    }

    static func buildModelPickerRows(
        for provider: FfiProviderKind,
        catalog: FfiProviderModelCatalog?,
        activeProvider: FfiProviderKind,
        activeModelId: String?
    ) -> [ModelPickerRow] {
        let baseModels: [FfiProviderModelSpec] = {
            if let models = catalog?.models, !models.isEmpty {
                return models
            }
            return [
                FfiProviderModelSpec(
                    id: "default",
                    label: OrbitL10n.tr("Default"),
                    description: "",
                    isDefault: true,
                    defaultEffort: catalog?.configuredDefaultEffort,
                    thinkingOptions: thinkingOptions(for: nil, provider: provider),
                    supportsFastMode: false
                ),
            ]
        }()

        var rows: [ModelPickerRow] = []
        if provider == activeProvider,
           let rawActive = activeModelId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawActive.isEmpty,
           resolveActiveModelSpec(modelId: rawActive, catalog: catalog) == nil,
           !baseModels.contains(where: { $0.id.caseInsensitiveCompare(rawActive) == .orderedSame }) {
            rows.append(
                ModelPickerRow(
                    id: rawActive,
                    label: formatModelLabel(rawActive, provider: provider),
                    description: rawActive,
                    defaultEffort: .medium,
                    thinkingOptions: thinkingOptions(for: nil, provider: provider),
                    supportsFastMode: false
                )
            )
        }

        for model in baseModels {
            rows.append(
                ModelPickerRow(
                    id: model.id,
                    label: formatModelLabel(model.label, provider: provider),
                    description: model.description,
                    defaultEffort: model.defaultEffort,
                    thinkingOptions: model.thinkingOptions,
                    supportsFastMode: modelSupportsFastMode(provider: provider, spec: model)
                )
            )
        }
        return rows
    }

    /// Groups Antigravity `Orchestrator (Neon/Carbon/Argon)` models into a 3-level cascading group
    /// (`Orchestrator` -> resolved sibling model -> thinking effort) via `OrbitModelMetadataLogic`.
    static func buildGroupedModelPickerEntries(
        for provider: FfiProviderKind,
        catalog: FfiProviderModelCatalog?,
        activeProvider: FfiProviderKind,
        activeModelId: String?
    ) -> [ModelPickerEntry] {
        let rows = buildModelPickerRows(
            for: provider,
            catalog: catalog,
            activeProvider: activeProvider,
            activeModelId: activeModelId
        )
        guard provider == .antigravity else {
            return rows.map { .model($0) }
        }

        let rowsByKey = Dictionary(
            uniqueKeysWithValues: rows.enumerated().map { idx, row in ("\(idx):\(row.id)", row) }
        )
        let leaves: [OrbitBrowsedModelLeaf] = rows.enumerated().map { idx, row in
            OrbitBrowsedModelLeaf(
                key: "\(idx):\(row.id)",
                id: row.id,
                label: row.label,
                description: row.description,
                defaultEffort: row.defaultEffort.map(convertEffort),
                thinkingOptions: row.thinkingOptions.map {
                    OrbitThinkingOptionItem(
                        effort: convertEffort($0.effort),
                        label: $0.label,
                        description: $0.description ?? ""
                    )
                },
                supportsFastMode: row.supportsFastMode
            )
        }

        let grouped = OrbitModelMetadataLogic.groupAntigravityOrchestratorModels(
            provider: providerKey(provider),
            leaves: leaves
        )

        return grouped.compactMap { entry -> ModelPickerEntry? in
            switch entry {
            case let .model(leaf):
                guard let original = rowsByKey[leaf.key] else { return nil }
                return .model(original)
            case let .group(key, label, children):
                let childRows: [ModelPickerRow] = children.compactMap { child in
                    guard let original = rowsByKey[child.key] else { return nil }
                    return ModelPickerRow(
                        id: original.id,
                        label: child.label,
                        description: original.description,
                        defaultEffort: original.defaultEffort,
                        thinkingOptions: original.thinkingOptions,
                        supportsFastMode: original.supportsFastMode
                    )
                }
                guard !childRows.isEmpty else { return nil }
                return .orchestratorGroup(id: key, label: label, children: childRows)
            }
        }
    }

    /// Resolves the thinking effort shown beside a Level-1 model row and committed on direct click.
    /// Matches Tauri (`resolveLeafEffort`): active model displays its active effort; any other model
    /// displays and directly commits its own default thinking effort.
    static func resolveRowTargetEffort(
        row: ModelPickerRow,
        isModelActive: Bool,
        activeEffort: FfiReasoningEffort?,
        catalogDefault: FfiReasoningEffort?
    ) -> FfiReasoningEffort? {
        guard !row.thinkingOptions.isEmpty else { return nil }
        if isModelActive,
           let activeEffort,
           row.thinkingOptions.contains(where: { $0.effort == activeEffort }) {
            return activeEffort
        }
        if let modelDefault = row.defaultEffort,
           row.thinkingOptions.contains(where: { $0.effort == modelDefault }) {
            return modelDefault
        }
        if let optionDefault = row.thinkingOptions.first(where: \.isDefault)?.effort {
            return optionDefault
        }
        if let catalogDefault,
           row.thinkingOptions.contains(where: { $0.effort == catalogDefault }) {
            return catalogDefault
        }
        return row.thinkingOptions.first?.effort
    }

    static func rowSecondaryLabel(
        row: ModelPickerRow,
        isModelActive: Bool,
        activeEffort: FfiReasoningEffort?,
        isFastActive: Bool,
        catalogDefault: FfiReasoningEffort?
    ) -> String? {
        var parts: [String] = []
        if let effort = resolveRowTargetEffort(
            row: row,
            isModelActive: isModelActive,
            activeEffort: activeEffort,
            catalogDefault: catalogDefault
        ) {
            parts.append(effortLabel(effort, compact: true))
        }
        if isModelActive && isFastActive && row.supportsFastMode {
            parts.append(OrbitL10n.tr("Fast Mode"))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Computes whether the Level-2 thinking flyout should flip left to stay within visible screen bounds.
    static func shouldFlipFlyoutLeft(
        level1MaxX: CGFloat,
        level1MinX: CGFloat,
        leftRailWidth: CGFloat,
        flyoutWidth: CGFloat,
        visibleScreenFrame: CGRect,
        edgeMargin: CGFloat = 12
    ) -> Bool {
        let fitsRight = level1MaxX + 6 + flyoutWidth <= visibleScreenFrame.maxX - edgeMargin
        if fitsRight { return false }
        let leftAnchorMinX = level1MinX - leftRailWidth
        return leftAnchorMinX - 6 - flyoutWidth >= visibleScreenFrame.minX + edgeMargin
    }

    static func modelSupportsFastMode(
        provider: FfiProviderKind,
        spec: FfiProviderModelSpec?
    ) -> Bool {
        if provider == .antigravity || provider == .acp {
            return false
        }
        return spec?.supportsFastMode ?? false
    }

    static func resolveSupportedEffort(
        spec: FfiProviderModelSpec?,
        desired: FfiReasoningEffort?,
        catalogDefault: FfiReasoningEffort?
    ) -> FfiReasoningEffort? {
        if let spec, spec.thinkingOptions.isEmpty {
            return nil
        }
        guard let spec else {
            return desired ?? catalogDefault
        }
        if let desired, spec.thinkingOptions.contains(where: { $0.effort == desired }) {
            return desired
        }
        if let modelDef = spec.defaultEffort, spec.thinkingOptions.contains(where: { $0.effort == modelDef }) {
            return modelDef
        }
        if let catalogDefault, spec.thinkingOptions.contains(where: { $0.effort == catalogDefault }) {
            return catalogDefault
        }
        return spec.thinkingOptions.first?.effort
    }

    static func thinkingOptions(
        for spec: FfiProviderModelSpec?,
        provider: FfiProviderKind
    ) -> [FfiThinkingOptionSpec] {
        if let spec {
            return spec.thinkingOptions
        }
        switch provider {
        case .claudeCode, .codex, .antigravity:
            return [
                FfiThinkingOptionSpec(effort: .low, label: "Low", description: nil, isDefault: false),
                FfiThinkingOptionSpec(effort: .medium, label: "Medium", description: nil, isDefault: true),
                FfiThinkingOptionSpec(effort: .high, label: "High", description: nil, isDefault: false),
                FfiThinkingOptionSpec(effort: .max, label: "Max", description: nil, isDefault: false),
            ]
        default:
            return []
        }
    }

    static func effortLabel(_ effort: FfiReasoningEffort, compact: Bool = false) -> String {
        switch effort {
        case .off:
            return OrbitL10n.tr("composer.effortOff")
        case .low:
            return OrbitL10n.tr("composer.effortLow")
        case .medium:
            return OrbitL10n.tr(compact ? "composer.effortMediumCompact" : "composer.effortMedium")
        case .high:
            return OrbitL10n.tr("composer.effortHigh")
        case .xhigh:
            return OrbitL10n.tr(compact ? "composer.effortXhighCompact" : "composer.effortXhigh")
        case .max:
            return OrbitL10n.tr("composer.effortMax")
        case .ultra:
            return OrbitL10n.tr("composer.effortUltra")
        }
    }

    static func effortDescription(_ effort: FfiReasoningEffort) -> String {
        switch effort {
        case .off:
            return OrbitL10n.tr("composer.effortOffDesc", defaultValue: "Thinking disabled")
        case .low:
            return OrbitL10n.tr("composer.effortLowDesc", defaultValue: "Fast & concise")
        case .medium:
            return OrbitL10n.tr("composer.effortMediumDesc", defaultValue: "Balanced speed & depth")
        case .high:
            return OrbitL10n.tr("composer.effortHighDesc", defaultValue: "Greater reasoning depth")
        case .xhigh:
            return OrbitL10n.tr("composer.effortXhighDesc", defaultValue: "Extra deep reasoning")
        case .max:
            return OrbitL10n.tr("composer.effortMaxDesc", defaultValue: "Maximum reasoning budget")
        case .ultra:
            return OrbitL10n.tr("composer.effortUltraDesc", defaultValue: "Max reasoning + delegation")
        }
    }
}
