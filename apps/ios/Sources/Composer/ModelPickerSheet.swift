import SwiftUI
import UIKit

// MARK: - Pure Local Swift Mirrors of `catalog.rs` (Zero Synchronous UniFFI in Body)

private enum OrbitLocalEffortCatalog {
    static func label(for effort: FfiReasoningEffort) -> String {
        switch effort {
        case .off:
            return OrbitL10n.tr("composer.effortOff", defaultValue: "Off")
        case .low:
            return OrbitL10n.tr("composer.effortLow", defaultValue: "Low")
        case .medium:
            return OrbitL10n.tr("composer.effortMedium", defaultValue: "Medium")
        case .high:
            return OrbitL10n.tr("composer.effortHigh", defaultValue: "High")
        case .xhigh:
            return OrbitL10n.tr("composer.effortXhigh", defaultValue: "Extra High")
        case .max:
            return OrbitL10n.tr("composer.effortMax", defaultValue: "Max")
        case .ultra:
            return OrbitL10n.tr("composer.effortUltra", defaultValue: "Ultra")
        }
    }

    static func description(for effort: FfiReasoningEffort) -> String {
        switch effort {
        case .off:
            return OrbitL10n.tr("Thinking disabled")
        case .low:
            return OrbitL10n.tr("Fast & concise")
        case .medium:
            return OrbitL10n.tr("Balanced speed & depth")
        case .high:
            return OrbitL10n.tr("Greater reasoning depth")
        case .xhigh:
            return OrbitL10n.tr("Extra deep reasoning")
        case .max:
            return OrbitL10n.tr("Maximum reasoning budget")
        case .ultra:
            return OrbitL10n.tr("Max reasoning + delegation")
        }
    }

    static func defaultCustomThinkingOptions() -> [FfiThinkingOptionSpec] {
        let efforts: [FfiReasoningEffort] = [.low, .medium, .high, .xhigh, .max]
        return efforts.map { effort in
            FfiThinkingOptionSpec(
                effort: effort,
                label: label(for: effort),
                description: description(for: effort),
                isDefault: effort == .medium
            )
        }
    }

    static func resolveSupportedEffort(
        spec: FfiProviderModelSpec?,
        thinkingOptions: [FfiThinkingOptionSpec],
        defaultEffort: FfiReasoningEffort?,
        desired: FfiReasoningEffort?,
        catalogDefault: FfiReasoningEffort?
    ) -> FfiReasoningEffort? {
        guard !thinkingOptions.isEmpty else { return nil }
        if spec == nil {
            if let desired, thinkingOptions.contains(where: { $0.effort == desired }) {
                return desired
            }
            if let catalogDefault, thinkingOptions.contains(where: { $0.effort == catalogDefault }) {
                return catalogDefault
            }
            if thinkingOptions.contains(where: { $0.effort == .medium }) {
                return .medium
            }
            return defaultEffort ?? thinkingOptions.first?.effort
        }
        if let desired, thinkingOptions.contains(where: { $0.effort == desired }) {
            return desired
        }
        if let defaultEffort, thinkingOptions.contains(where: { $0.effort == defaultEffort }) {
            return defaultEffort
        }
        if let catalogDefault, thinkingOptions.contains(where: { $0.effort == catalogDefault }) {
            return catalogDefault
        }
        return thinkingOptions.first?.effort
    }

    static func cleanDisplayLabel(_ rawLabel: String, provider: FfiProviderKind) -> String {
        if provider == .claudeCode, rawLabel.lowercased().hasPrefix("claude ") {
            return String(rawLabel.dropFirst("claude ".count))
        }
        return rawLabel
    }

    static func formatCustomModelLabel(rawModelId: String, provider: FfiProviderKind) -> String {
        let trimmed = rawModelId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return OrbitL10n.tr("Default") }
        let parts = trimmed
            .replacingOccurrences(of: "_", with: "-")
            .split(separator: "-")
            .map(String.init)
        guard !parts.isEmpty else { return trimmed }
        let formatted = parts.map { token -> String in
            let lower = token.lowercased()
            switch lower {
            case "gpt": return "GPT"
            case "ai": return "AI"
            case "api": return "API"
            case "cli": return "CLI"
            case "o1", "o3", "o4": return lower
            default:
                if token.first?.isNumber == true {
                    return token
                }
                return token.prefix(1).uppercased() + String(token.dropFirst())
            }
        }
        .joined(separator: " ")
        return cleanDisplayLabel(formatted, provider: provider)
    }

    @MainActor
    static func labeledSegmentedUIImage(
        for provider: FfiProviderKind,
        size: CGFloat,
        displayScale: CGFloat
    ) -> UIImage {
        let base = OrbitProviderIcon.uiImage(
            for: provider,
            size: size,
            displayScale: displayScale,
            isDark: nil
        )
        let copy: UIImage
        if let cgImage = base.cgImage {
            copy = UIImage(cgImage: cgImage, scale: base.scale, orientation: base.imageOrientation)
                .withRenderingMode(base.renderingMode)
        } else {
            copy = base
        }
        copy.accessibilityLabel = OrbitFormatters.providerLabel(provider)
        return copy
    }
}

// MARK: - Narrow Equatable Snapshot Projection

private struct ModelPickerRowData: Identifiable, Equatable {
    let id: String
    let label: String
    let defaultEffort: FfiReasoningEffort?
    let thinkingOptions: [FfiThinkingOptionSpec]
    let isModelActive: Bool
    let resolvedEffort: FfiReasoningEffort?

    var effortText: String? {
        resolvedEffort.map(OrbitLocalEffortCatalog.label(for:))
    }
}

private struct ModelPickerSnapshot: Equatable {
    private static let preferredProviderOrder: [FfiProviderKind] = [.claudeCode, .codex, .antigravity]

    let detectedProviders: [FfiProviderKind]
    let canSwitchAgentEngine: Bool
    let selectedProvider: FfiProviderKind
    let effectiveBrowsedProvider: FfiProviderKind
    let rows: [ModelPickerRowData]
    let activeRowForThinking: ModelPickerRowData?
    let browsedModelSupportsFastMode: Bool
    let fastModeEnabled: Bool

    var showAgentSwitcher: Bool {
        canSwitchAgentEngine && detectedProviders.count > 1
    }

    @MainActor
    static func build(
        store: OrbitIosStore,
        browsedProvider: FfiProviderKind,
        fallbackCatalogs: [FfiProviderKind: FfiProviderModelCatalog]
    ) -> ModelPickerSnapshot {
        let hostAvailable = store.activeHost?.availableProviders ?? []
        let hostCatalogs = store.currentHostDetail?.providerCatalogs ?? []
        let catalogProviders = hostCatalogs.map(\.provider)
        let allKnown = Set(hostAvailable).union(catalogProviders)

        var ordered: [FfiProviderKind] = []
        var seen: Set<FfiProviderKind> = []
        for preferred in preferredProviderOrder where allKnown.contains(preferred) {
            if seen.insert(preferred).inserted {
                ordered.append(preferred)
            }
        }
        for provider in hostAvailable where seen.insert(provider).inserted {
            ordered.append(provider)
        }
        for provider in catalogProviders where seen.insert(provider).inserted {
            ordered.append(provider)
        }
        if ordered.isEmpty {
            ordered = [store.selectedProvider]
        } else if !seen.contains(store.selectedProvider) {
            ordered.append(store.selectedProvider)
        }

        let canSwitch = OrbitAgentLogic.canSwitchProvider(
            selectedAgentId: store.selectedAgentId,
            activeAgentExists: store.activeAgent != nil,
            supportsProviderSwitch: false
        )
        let effectiveProvider: FfiProviderKind = {
            guard canSwitch else { return store.selectedProvider }
            if ordered.contains(browsedProvider) {
                return browsedProvider
            }
            return ordered.first ?? store.selectedProvider
        }()

        let catalog: FfiProviderModelCatalog = {
            if effectiveProvider == .acp {
                let acpAgents = store.currentHostDetail?.acpAgents ?? []
                let activeAcpId = store.activeAgent?.acpAgentId
                let acpModels: [FfiProviderModelSpec] = {
                    if let id = activeAcpId, !id.isEmpty,
                       let matched = acpAgents.first(where: { $0.spec.id == id && !$0.availableModels.isEmpty }) {
                        return matched.availableModels
                    }
                    if let firstInstalled = acpAgents.first(where: { $0.installed && !$0.availableModels.isEmpty }) {
                        return firstInstalled.availableModels
                    }
                    return []
                }()
                return FfiProviderModelCatalog(
                    provider: .acp,
                    models: acpModels,
                    configuredDefaultModel: nil,
                    configuredDefaultEffort: nil
                )
            }
            if let live = hostCatalogs.first(where: { $0.provider == effectiveProvider && !$0.models.isEmpty }) {
                return live
            }
            if let cached = fallbackCatalogs[effectiveProvider], !cached.models.isEmpty {
                return cached
            }
            return store.catalog(for: effectiveProvider)
        }()

        let catalogModels = catalog.models
        var specsByLowerId: [String: FfiProviderModelSpec] = Dictionary(minimumCapacity: catalogModels.count)
        for spec in catalogModels {
            let key = spec.id.lowercased()
            if specsByLowerId[key] == nil {
                specsByLowerId[key] = spec
            }
        }

        let isBrowsingSelectedProvider = effectiveProvider == store.selectedProvider
        let rawSelectedModel = store.effectiveResolvedModelId
        let providerKey = "\(effectiveProvider)"

        struct RawRow {
            let id: String
            let label: String
            let defaultEffort: FfiReasoningEffort?
            let thinkingOptions: [FfiThinkingOptionSpec]
            let spec: FfiProviderModelSpec?
        }

        var rawRows: [RawRow] = []
        var seenDedupeKeys: Set<String> = []
        rawRows.reserveCapacity(catalogModels.count + 1)

        if isBrowsingSelectedProvider,
           let rawModel = rawSelectedModel,
           !rawModel.isEmpty,
           specsByLowerId[rawModel.lowercased()] == nil {
            let key = OrbitAgentLogic.modelDedupeKey(providerId: providerKey, rawModelId: rawModel)
            if seenDedupeKeys.insert(key).inserted {
                rawRows.append(
                    RawRow(
                        id: rawModel,
                        label: OrbitLocalEffortCatalog.formatCustomModelLabel(
                            rawModelId: rawModel,
                            provider: effectiveProvider
                        ),
                        defaultEffort: .medium,
                        thinkingOptions: OrbitLocalEffortCatalog.defaultCustomThinkingOptions(),
                        spec: nil
                    )
                )
            }
        }

        for spec in catalogModels {
            let key = OrbitAgentLogic.modelDedupeKey(providerId: providerKey, rawModelId: spec.id)
            guard seenDedupeKeys.insert(key).inserted else { continue }
            rawRows.append(
                RawRow(
                    id: spec.id,
                    label: OrbitLocalEffortCatalog.cleanDisplayLabel(spec.label, provider: effectiveProvider),
                    defaultEffort: spec.defaultEffort,
                    thinkingOptions: spec.thinkingOptions,
                    spec: spec
                )
            )
        }

        let resolvedSelectedId: String? = {
            if isBrowsingSelectedProvider, let selected = rawSelectedModel, !selected.isEmpty {
                if let matched = rawRows.first(where: { $0.id.caseInsensitiveCompare(selected) == .orderedSame }) {
                    return matched.id
                }
                return selected
            }
            if let defId = catalog.configuredDefaultModel,
               let matched = rawRows.first(where: { $0.id.caseInsensitiveCompare(defId) == .orderedSame }) {
                return matched.id
            }
            if let defSpec = catalogModels.first(where: { $0.isDefault }) {
                return defSpec.id
            }
            return rawRows.first?.id
        }()

        let rows: [ModelPickerRowData] = rawRows.map { raw in
            let isActive = isBrowsingSelectedProvider
                && (resolvedSelectedId?.caseInsensitiveCompare(raw.id) == .orderedSame)
            // Preserve the user's chosen effort across model switches when supported by the target model.
            let desired = (isBrowsingSelectedProvider ? store.selectedEffort : nil) ?? raw.defaultEffort
            let effort = OrbitLocalEffortCatalog.resolveSupportedEffort(
                spec: raw.spec,
                thinkingOptions: raw.thinkingOptions,
                defaultEffort: raw.defaultEffort,
                desired: desired,
                catalogDefault: catalog.configuredDefaultEffort
            )
            return ModelPickerRowData(
                id: raw.id,
                label: raw.label,
                defaultEffort: raw.defaultEffort,
                thinkingOptions: raw.thinkingOptions,
                isModelActive: isActive,
                resolvedEffort: effort
            )
        }

        let activeRowForThinking: ModelPickerRowData? = {
            if let targetId = resolvedSelectedId,
               let matched = rows.first(where: { $0.id.caseInsensitiveCompare(targetId) == .orderedSame }) {
                return matched
            }
            return rows.first
        }()

        let activeSpec = activeRowForThinking.flatMap { specsByLowerId[$0.id.lowercased()] }
        let resolvedSelection: FfiResolvedModelSelection? = isBrowsingSelectedProvider
            ? store.cachedResolvedModelSelection
            : nil
        let supportsFastMode = !store.isActiveAgentPersonalAgent
            && OrbitComposerFastModePolicy.supportsFastMode(
                provider: effectiveProvider,
                spec: activeSpec,
                resolved: resolvedSelection
            )

        return ModelPickerSnapshot(
            detectedProviders: ordered,
            canSwitchAgentEngine: canSwitch,
            selectedProvider: store.selectedProvider,
            effectiveBrowsedProvider: effectiveProvider,
            rows: rows,
            activeRowForThinking: activeRowForThinking,
            browsedModelSupportsFastMode: supportsFastMode,
            fastModeEnabled: store.fastModeEnabled
        )
    }
}

private struct ModelPickerRowButtonStyle: ButtonStyle {
    let isActive: Bool
    let activeFill: Color
    let pressedFill: Color

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(
                        configuration.isPressed
                            ? pressedFill
                            : (isActive ? activeFill : Color.clear)
                    )
            )
            .contentShape(Rectangle())
    }
}

/// Compact native iOS 26 Liquid Glass Popover for selecting Agent Engine, Model, and Thinking Effort.
struct ModelPickerPopoverView: View {
    @ObservedObject var store: OrbitIosStore

    @Environment(\.dismiss) private var dismiss
    @Environment(\.orbitPalette) private var palette
    @State private var browsedProvider: FfiProviderKind = .claudeCode
    @State private var fallbackCatalogCache: [FfiProviderKind: FfiProviderModelCatalog] = [:]

    var body: some View {
        let snapshot = ModelPickerSnapshot.build(
            store: store,
            browsedProvider: browsedProvider,
            fallbackCatalogs: fallbackCatalogCache
        )

        ModelPickerContentView(
            snapshot: snapshot,
            palette: palette,
            onSelectProvider: { nextProvider in
                OrbitHaptics.trigger(.selection)
                browsedProvider = nextProvider
                cacheFallbackCatalogIfNeeded(for: nextProvider)
                store.switchDraftProvider(nextProvider)
            },
            onRefreshCatalog: {
                store.hapticLight()
                store.refreshProviderModels(force: true)
            },
            onSelectModel: { row in
                if row.isModelActive {
                    store.hapticLight()
                    dismiss()
                } else {
                    store.applyModelSelection(
                        provider: snapshot.effectiveBrowsedProvider,
                        modelId: row.id,
                        effort: row.resolvedEffort
                    )
                    if row.thinkingOptions.isEmpty {
                        dismiss()
                    }
                }
            },
            onToggleFastMode: { enabled in
                store.setFastMode(enabled)
            },
            onSelectEffort: { rowId, nextEffort in
                store.applyModelSelection(
                    provider: snapshot.effectiveBrowsedProvider,
                    modelId: rowId,
                    effort: nextEffort
                )
            },
            onSubmitCustomModel: { rawId in
                let trimmed = rawId.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return }
                store.applyModelSelection(
                    provider: snapshot.effectiveBrowsedProvider,
                    modelId: trimmed,
                    effort: nil
                )
                dismiss()
            }
        )
        .equatable()
        .onAppear {
            browsedProvider = store.selectedProvider
            cacheFallbackCatalogIfNeeded(for: store.selectedProvider)
            store.refreshProviderModels(force: false)
        }
        .onChange(of: store.selectedProvider) { nextProvider in
            if browsedProvider != nextProvider {
                browsedProvider = nextProvider
                cacheFallbackCatalogIfNeeded(for: nextProvider)
            }
        }
    }

    private func cacheFallbackCatalogIfNeeded(for provider: FfiProviderKind) {
        let hasLive = store.currentHostDetail?.providerCatalogs
            .contains(where: { $0.provider == provider && !$0.models.isEmpty }) ?? false
        if !hasLive && fallbackCatalogCache[provider] == nil {
            fallbackCatalogCache[provider] = store.catalog(for: provider)
        }
    }
}

private struct ModelPickerContentView: View, Equatable {
    private static let outerHorizontalPadding: CGFloat = 12
    private static let innerHorizontalPadding: CGFloat = 10
    private static let contentRailPadding: CGFloat = outerHorizontalPadding + innerHorizontalPadding
    private static let rowSpacing: CGFloat = 2

    let snapshot: ModelPickerSnapshot
    let palette: OrbitPalette
    let onSelectProvider: (FfiProviderKind) -> Void
    let onRefreshCatalog: () -> Void
    let onSelectModel: (ModelPickerRowData) -> Void
    let onToggleFastMode: (Bool) -> Void
    let onSelectEffort: (String, FfiReasoningEffort) -> Void
    let onSubmitCustomModel: (String) -> Void

    @State private var searchQuery: String = ""
    @State private var customModelId: String = ""

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.displayScale) private var displayScale
    @ScaledMetric(relativeTo: .body) private var scaledRowHeight: CGFloat = 44
    @ScaledMetric(relativeTo: .subheadline) private var modelLabelSize: CGFloat = 14
    @ScaledMetric(relativeTo: .footnote) private var effortLabelSize: CGFloat = 12.5
    @ScaledMetric(relativeTo: .caption) private var headerLabelSize: CGFloat = 12
    @ScaledMetric(relativeTo: .caption) private var sectionCaptionSize: CGFloat = 11.5

    static func == (lhs: ModelPickerContentView, rhs: ModelPickerContentView) -> Bool {
        lhs.snapshot == rhs.snapshot && lhs.palette == rhs.palette
    }

    private var rowHeight: CGFloat {
        max(OrbitSpacing.hitTarget, ceil(min(scaledRowHeight, 62)))
    }

    private var providerSelectionBinding: Binding<FfiProviderKind> {
        Binding(
            get: { snapshot.effectiveBrowsedProvider },
            set: { nextProvider in
                guard nextProvider != snapshot.effectiveBrowsedProvider else { return }
                onSelectProvider(nextProvider)
            }
        )
    }

    var body: some View {
        let isCompactWidth = horizontalSizeClass == .compact
        let isCompactHeight = verticalSizeClass == .compact
        let hasThinkingSection = (snapshot.activeRowForThinking?.thinkingOptions.isEmpty == false)
        let hasFastSection = snapshot.browsedModelSupportsFastMode
        let isAcpProvider = snapshot.effectiveBrowsedProvider == .acp
        let extraSectionHeight: CGFloat = (hasFastSection ? 56 : 0) + (hasThinkingSection ? 80 : 0) + (isAcpProvider ? 52 : 0)
        // Keep Fast Mode & Thinking Effort visible inside `.medium` sheet detents on iPhone.
        let compactMaxListHeight = max(132, 268 - extraSectionHeight * 0.65)
        let maxListHeight: CGFloat = isCompactHeight ? 132 : (isCompactWidth ? compactMaxListHeight : 244)
        let filteredRows: [ModelPickerRowData] = {
            let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !q.isEmpty else { return snapshot.rows }
            return snapshot.rows.filter {
                $0.label.lowercased().contains(q) || $0.id.lowercased().contains(q)
            }
        }()
        let rowCount = max(1, filteredRows.count)
        let contentHeight = CGFloat(rowCount) * rowHeight + CGFloat(max(0, rowCount - 1)) * Self.rowSpacing
        let listHeight = min(contentHeight, maxListHeight)

        let bodyContent = VStack(alignment: .leading, spacing: isCompactHeight ? 6 : 8) {
            if snapshot.showAgentSwitcher {
                providerSwitcher
            }

            providerHeaderRow
                .padding(.horizontal, Self.outerHorizontalPadding)

            if snapshot.rows.count > 8 {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                    TextField(OrbitL10n.tr("Filter models…"), text: $searchQuery)
                        .font(.system(size: min(modelLabelSize - 0.5, 17)))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                .padding(.horizontal, 10)
                .frame(minHeight: 34)
                .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .padding(.horizontal, Self.outerHorizontalPadding)
            }

            if !filteredRows.isEmpty {
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(spacing: Self.rowSpacing) {
                        ForEach(filteredRows) { row in
                            Button {
                                onSelectModel(row)
                            } label: {
                                HStack(spacing: 8) {
                                    Text(row.label)
                                        .font(.system(size: min(modelLabelSize, 20), weight: row.isModelActive ? .semibold : .regular))
                                        .foregroundStyle(row.isModelActive ? palette.fgPrimary : palette.fgSecondary)
                                        .lineLimit(1)
                                    Spacer(minLength: 8)
                                    if let effortText = row.effortText, !effortText.isEmpty {
                                        Text(effortText)
                                            .font(.system(size: min(effortLabelSize, 16), weight: .regular))
                                            .foregroundStyle(palette.fgMuted)
                                            .lineLimit(1)
                                            .fixedSize(horizontal: true, vertical: false)
                                    }
                                    if row.isModelActive {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 12, weight: .semibold))
                                            .foregroundStyle(palette.fgPrimary)
                                            .accessibilityHidden(true)
                                    }
                                }
                                .padding(.horizontal, Self.innerHorizontalPadding)
                                .frame(minHeight: rowHeight)
                                .background(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(row.isModelActive ? palette.subtleFill : Color.clear)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(row.isModelActive ? .isSelected : [])
                        }
                    }
                    .padding(.horizontal, Self.outerHorizontalPadding)
                }
                .scrollDisabled(contentHeight <= maxListHeight)
                .orbitSoftScrollEdgeEffect()
                .frame(height: listHeight)
            } else {
                Text(OrbitL10n.tr(isAcpProvider ? "Enter a model ID below or send a message to load models" : "No matching models"))
                    .font(.system(size: min(headerLabelSize, 15)))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.horizontal, Self.contentRailPadding)
                    .padding(.vertical, 8)
            }

            if isAcpProvider {
                HStack(spacing: 6) {
                    TextField(OrbitL10n.tr("Custom model ID (e.g. provider:model)"), text: $customModelId)
                        .font(.system(size: min(effortLabelSize, 15), design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.done)
                        .onSubmit {
                            onSubmitCustomModel(customModelId)
                        }
                    Button(OrbitL10n.tr("Apply")) {
                        onSubmitCustomModel(customModelId)
                    }
                    .font(.system(size: min(effortLabelSize, 15), weight: .semibold))
                    .disabled(customModelId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .padding(.horizontal, 10)
                .frame(minHeight: 36)
                .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .padding(.horizontal, Self.outerHorizontalPadding)
            }

            if snapshot.browsedModelSupportsFastMode {
                OrbitHairline()
                    .padding(.horizontal, Self.outerHorizontalPadding)

                Toggle(isOn: Binding(
                    get: { snapshot.fastModeEnabled },
                    set: onToggleFastMode
                )) {
                    HStack(spacing: 6) {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: min(sectionCaptionSize, 16), weight: .semibold))
                            .foregroundStyle(snapshot.fastModeEnabled ? palette.warning : palette.fgMuted)
                            .accessibilityHidden(true)
                        Text(OrbitL10n.tr("Fast Mode"))
                            .font(.system(size: min(modelLabelSize - 0.5, 19), weight: .medium))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                    }
                }
                .toggleStyle(.switch)
                .tint(palette.warning)
                .frame(minHeight: OrbitSpacing.hitTarget)
                .padding(.horizontal, Self.contentRailPadding)
            }

            if let row = snapshot.activeRowForThinking, !row.thinkingOptions.isEmpty {
                OrbitHairline()
                    .padding(.horizontal, Self.outerHorizontalPadding)
                thinkingSection(for: row)
                    .padding(.horizontal, Self.outerHorizontalPadding)
            }
        }
        .padding(.top, isCompactWidth ? 18 : 12)
        .padding(.bottom, 12)
        .padding(.horizontal, isCompactWidth ? 4 : 0)

        return Group {
            if isCompactWidth {
                ScrollView(.vertical, showsIndicators: false) {
                    bodyContent
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
            } else {
                bodyContent
                    .frame(minWidth: 304, maxWidth: 304, alignment: .topLeading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Provider Switcher

    @ViewBuilder
    private var providerSwitcher: some View {
        if snapshot.detectedProviders.count <= 5 {
            Picker(OrbitL10n.tr("Provider"), selection: providerSelectionBinding) {
                ForEach(snapshot.detectedProviders, id: \.self) { provider in
                    Image(
                        uiImage: OrbitLocalEffortCatalog.labeledSegmentedUIImage(
                            for: provider,
                            size: 17,
                            displayScale: displayScale
                        )
                    )
                    .accessibilityLabel(OrbitFormatters.providerLabel(provider))
                    .tag(provider)
                }
            }
            .pickerStyle(.segmented)
            .accessibilityLabel(OrbitL10n.tr("Provider"))
            .padding(.horizontal, Self.outerHorizontalPadding)
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(snapshot.detectedProviders, id: \.self) { provider in
                        let isSelected = snapshot.effectiveBrowsedProvider == provider
                        Button {
                            onSelectProvider(provider)
                        } label: {
                            HStack(spacing: 5) {
                                Image(
                                    uiImage: OrbitProviderIcon.uiImage(
                                        for: provider,
                                        size: 15,
                                        displayScale: displayScale,
                                        isDark: isSelected ? !palette.isDark : palette.isDark
                                    )
                                )
                                .resizable()
                                .frame(width: 15, height: 15)
                                .accessibilityHidden(true)

                                Text(OrbitFormatters.providerShortLabel(provider))
                                    .font(.system(size: min(headerLabelSize, 16), weight: isSelected ? .semibold : .medium))
                                    .foregroundStyle(isSelected ? palette.onPrimary : palette.fgSecondary)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 10)
                            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: 36)
                            .background(
                                Capsule()
                                    .fill(isSelected ? palette.primary : palette.subtleFill)
                            )
                            .overlay(
                                Capsule()
                                    .strokeBorder(isSelected ? Color.clear : palette.hairline, lineWidth: 0.5)
                            )
                            .frame(minHeight: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel(OrbitFormatters.providerLabel(provider))
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }
                .padding(.horizontal, Self.outerHorizontalPadding)
            }
            .orbitSoftScrollEdgeEffect()
        }
    }

    // MARK: - Provider Header Row (44×44pt refresh hit target without clipping)

    private var providerHeaderRow: some View {
        HStack(spacing: 6) {
            OrbitProviderIcon(provider: snapshot.effectiveBrowsedProvider, size: 14)

            Text(OrbitFormatters.providerLabel(snapshot.effectiveBrowsedProvider))
                .font(.system(size: min(headerLabelSize, 17), weight: .medium))
                .foregroundStyle(palette.fgMuted)
                .lineLimit(1)

            Spacer(minLength: 8)

            Button(action: onRefreshCatalog) {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: min(sectionCaptionSize, 16), weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget, alignment: .trailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(OrbitL10n.tr("Refresh Model Catalog"))
        }
        .padding(.horizontal, Self.innerHorizontalPadding)
        .padding(.vertical, -6)
        .accessibilityElement(children: .contain)
    }

    // MARK: - Compact Desktop-Style Model List (Symmetric 44pt+ Rows)

    private var modelRowsStack: some View {
        VStack(alignment: .leading, spacing: Self.rowSpacing) {
            ForEach(snapshot.rows) { row in
                let effortText = row.resolvedEffort.map(OrbitLocalEffortCatalog.label(for:))
                Button {
                    onSelectModel(row)
                } label: {
                    HStack(spacing: 8) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(row.label)
                                .font(.system(size: min(modelLabelSize, 20), weight: row.isModelActive ? .medium : .regular))
                                .monospacedDigit()
                                .foregroundStyle(row.isModelActive ? palette.fgPrimary : palette.fgPrimary.opacity(0.86))
                                .lineLimit(1)
                                .truncationMode(.tail)

                            if let effortText {
                                Text(effortText)
                                    .font(.system(size: min(effortLabelSize, 18), weight: .regular))
                                    .foregroundStyle(palette.fgMuted)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .layoutPriority(1)
                            }
                        }

                        Spacer(minLength: 6)

                        if row.isModelActive {
                            Image(systemName: "checkmark")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(palette.fgPrimary)
                                .accessibilityHidden(true)
                        }
                    }
                    .padding(.horizontal, Self.innerHorizontalPadding)
                    .padding(.vertical, 10)
                    .frame(minHeight: rowHeight, alignment: .center)
                }
                .buttonStyle(
                    ModelPickerRowButtonStyle(
                        isActive: row.isModelActive,
                        activeFill: palette.activeRowFill.opacity(0.85),
                        pressedFill: palette.subtleFill
                    )
                )
                .accessibilityElement(children: .combine)
                .accessibilityLabel(effortText.map { "\(row.label), \($0)" } ?? row.label)
                .accessibilityAddTraits(row.isModelActive ? .isSelected : [])
            }
        }
        .padding(.horizontal, Self.outerHorizontalPadding)
    }

    // MARK: - Pinned Native Thinking Control

    private func thinkingSection(for row: ModelPickerRowData) -> some View {
        let options = row.thinkingOptions
        let activeEffort = row.resolvedEffort ?? options[0].effort
        let effortDesc = activeEffortDescription(options: options, effort: activeEffort)
        let useCompactSegmentLabel = options.count >= 4
        let useNativeMenu = options.count > 4 || dynamicTypeSize.isAccessibilitySize

        let effortBinding = Binding<FfiReasoningEffort>(
            get: { activeEffort },
            set: { nextEffort in
                onSelectEffort(row.id, nextEffort)
            }
        )

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(OrbitL10n.tr("composer.thinkingHeader", defaultValue: "Thinking"))
                    .font(.system(size: min(sectionCaptionSize, 16), weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(1)

                Spacer(minLength: 6)

                if !effortDesc.isEmpty {
                    Text(effortDesc)
                        .font(.system(size: min(sectionCaptionSize, 16), weight: .regular))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .padding(.horizontal, Self.innerHorizontalPadding)

            if !useNativeMenu {
                Picker(OrbitL10n.tr("composer.thinkingHeader", defaultValue: "Thinking"), selection: effortBinding) {
                    ForEach(options, id: \.effort) { opt in
                        Text(thinkingSegmentTitle(for: opt, compact: useCompactSegmentLabel))
                            .accessibilityLabel(OrbitLocalEffortCatalog.label(for: opt.effort))
                            .tag(opt.effort)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityLabel(OrbitL10n.tr("composer.thinkingHeader", defaultValue: "Thinking"))
            } else {
                Menu {
                    Section(OrbitL10n.tr("composer.thinkingHeader", defaultValue: "Thinking")) {
                        Picker(OrbitL10n.tr("composer.thinkingHeader", defaultValue: "Thinking"), selection: effortBinding) {
                            ForEach(options, id: \.effort) { opt in
                                Text(OrbitLocalEffortCatalog.label(for: opt.effort))
                                    .tag(opt.effort)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 8) {
                        Text(OrbitLocalEffortCatalog.label(for: activeEffort))
                            .font(.system(size: min(modelLabelSize - 0.5, 19), weight: .medium))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                        Spacer(minLength: 6)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                            .accessibilityHidden(true)
                    }
                    .padding(.horizontal, Self.innerHorizontalPadding)
                    .padding(.vertical, 10)
                    .frame(minHeight: OrbitSpacing.hitTarget)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(palette.subtleFill)
                    )
                    .contentShape(Rectangle())
                }
                .menuOrder(.fixed)
                .accessibilityLabel(OrbitL10n.tr("composer.thinkingHeader", defaultValue: "Thinking"))
                .accessibilityValue(OrbitLocalEffortCatalog.label(for: activeEffort))
            }
        }
    }

    private func thinkingSegmentTitle(for option: FfiThinkingOptionSpec, compact: Bool) -> String {
        if compact {
            return OrbitFormatters.compactEffortLabel(option.effort)
        }
        return OrbitLocalEffortCatalog.label(for: option.effort)
    }

    private func activeEffortDescription(
        options: [FfiThinkingOptionSpec],
        effort: FfiReasoningEffort
    ) -> String {
        if let matched = options.first(where: { $0.effort == effort }),
           let desc = matched.description, !desc.isEmpty {
            return OrbitL10n.tr(desc)
        }
        return OrbitLocalEffortCatalog.description(for: effort)
    }
}
