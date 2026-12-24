import AppKit
import OrbitAppleCore
import OrbitAppleDesign
import OrbitCoreFFI
import SwiftUI

// MARK: - Unified Option-A Native macOS Popover (Single-Line Models + Inline Effort Bar + Equal-Standing Draft Providers)

struct OrbitMacModelEffortPopoverView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let profiles: [OrbitMacAgentProfileOption]
    let selectedProfileId: String?
    let onSelectProfile: ((OrbitMacAgentProfileOption) -> Void)?
    let onDismiss: () -> Void
    var explicitScope: OrbitSessionScopeKey? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State var browsedProvider: FfiProviderKind = .claudeCode
    @State var browsedAcpAgentId: String? = nil
    @State var isRefreshingModels: Bool = false
    @State var modelSearchQuery: String = ""
    @State var hermesSourceFilter: String = ""
    @State var acpModelQuery: String = ""

    var activeAgent: FfiAgentCard? {
        if let explicitScope {
            if let stageCard = store.stagePool.existingStore(for: explicitScope)?.agentCard,
               stageCard.agentId == explicitScope.agentId {
                return stageCard
            }
            return store.fleet.hostDetailsById[explicitScope.hostId]?.agents
                .first(where: { $0.agentId == explicitScope.agentId })
        }
        return store.activeAgent
    }
    var effectiveHostId: String? { explicitScope?.hostId ?? store.activeComposerHostId }
    var canSwitchProvider: Bool { explicitScope == nil && activeAgent == nil }
    var activeProvider: FfiProviderKind { activeAgent?.provider ?? store.draftProvider }

    var hostProviderCatalogs: [FfiProviderModelCatalog] {
        store.providerCatalogs(forHostId: effectiveHostId)
    }

    var hostAcpAgents: [FfiAcpAgentAvailability] {
        OrbitMacModelEffortMenuController.resolvedHostAcpAgents(for: store, hostId: effectiveHostId)
    }

    var installedAcpAgents: [FfiAcpAgentAvailability] {
        OrbitMacComposerLogic.installedAcpAgents(from: hostAcpAgents)
    }

    var selectableProviders: [FfiProviderKind] {
        let hostInstalled = store.availableProviders(forHostId: effectiveHostId)
        return OrbitMacComposerLogic.selectableProviders(
            from: hostProviderCatalogs,
            availableProviders: hostInstalled.isEmpty && installedAcpAgents.isEmpty ? nil : hostInstalled,
            currentProvider: activeProvider,
            acpAgents: hostAcpAgents
        )
    }

    var activeCatalog: FfiProviderModelCatalog? {
        hostProviderCatalogs.first(where: { $0.provider == activeProvider })
    }

    var activePresentation: OrbitMacComposerLogic.ComposerModelPresentation {
        OrbitMacComposerLogic.resolveModelPresentation(
            provider: activeProvider,
            rawModel: activeAgent?.model ?? store.draftModel,
            providerLabel: activeAgent?.providerLabel,
            activeEffort: activeAgent?.effort ?? store.draftEffort,
            activeFastMode: activeAgent?.fastMode ?? store.draftFastMode,
            catalog: activeCatalog,
            acpAgentId: activeAgent?.acpAgentId ?? store.draftAcpAgentId,
            acpAgents: hostAcpAgents
        )
    }

    var effectiveBrowsedProvider: FfiProviderKind {
        canSwitchProvider ? browsedProvider : activeProvider
    }

    var effectiveBrowsedAcpId: String? {
        if !canSwitchProvider {
            return activeAgent?.acpAgentId ?? activePresentation.acpAgentId
        }
        if let browsedAcpAgentId,
           installedAcpAgents.contains(where: { $0.spec.id == browsedAcpAgentId }) {
            return browsedAcpAgentId
        }
        if let draftId = store.draftAcpAgentId,
           installedAcpAgents.contains(where: { $0.spec.id == draftId }) {
            return draftId
        }
        return installedAcpAgents.first?.spec.id
    }

    var browsedAcpAvailability: FfiAcpAgentAvailability? {
        guard let targetId = effectiveBrowsedAcpId else { return nil }
        return hostAcpAgents.first(where: { $0.spec.id == targetId })
    }

    var isHermesBusy: Bool {
        guard let agent = activeAgent else { return false }
        return agent.acpAgentId == "hermes" && (agent.isForegroundRunning || agent.isAwaitingPermission)
    }

    static func hasLongModelLabels(_ labels: [String]) -> Bool {
        labels.contains { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            var units: Double = 0
            for scalar in trimmed.unicodeScalars {
                units += scalar.value > 0x2E7F ? 1.8 : 1.0
            }
            return units > 22
        }
    }

    static func resolvedPopoverWidth(
        canSwitchProvider: Bool,
        providerCount: Int,
        isAcp: Bool,
        hasLongModelLabels: Bool = false
    ) -> CGFloat {
        if isAcp || hasLongModelLabels { return 296 }
        if canSwitchProvider && providerCount > 1 { return 276 }
        return 248
    }

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let showProviderBar = canSwitchProvider && selectableProviders.count > 1
        let showProfiles = canSwitchProvider
            && !profiles.isEmpty
            && (effectiveBrowsedProvider != .acp || selectedProfileId != nil)
        let browsedCatalogLabels = hostProviderCatalogs
            .first(where: { $0.provider == effectiveBrowsedProvider })?
            .models
            .map(\.label) ?? []
        let popoverWidth = Self.resolvedPopoverWidth(
            canSwitchProvider: canSwitchProvider,
            providerCount: selectableProviders.count,
            isAcp: effectiveBrowsedProvider == .acp,
            hasLongModelLabels: Self.hasLongModelLabels(browsedCatalogLabels)
        )

        VStack(alignment: .leading, spacing: 4) {
            if showProviderBar {
                providerSelectorBar(palette: palette)
            }

            if showProfiles {
                profilesSection(palette: palette)
                OrbitHeroPopoverDivider()
            }

            if effectiveBrowsedProvider == .acp {
                acpAndHermesSection(palette: palette)
            } else {
                standardModelsSection(palette: palette)
            }
        }
        .padding(6)
        .frame(width: popoverWidth)
        .environment(\.orbitPalette, palette)
        .onAppear {
            if canSwitchProvider && !selectableProviders.contains(activeProvider),
               let firstInstalled = selectableProviders.first {
                browsedProvider = firstInstalled
            } else {
                browsedProvider = activeProvider
            }
            browsedAcpAgentId = activeAgent?.acpAgentId ?? store.draftAcpAgentId ?? installedAcpAgents.first?.spec.id
            modelSearchQuery = ""
            if hostProviderCatalogs.isEmpty || (activeProvider == .acp && hostAcpAgents.isEmpty) {
                triggerSilentRefreshIfEmpty()
            }
        }
    }

    // MARK: - Equal-Standing Draft Provider Segmented Bar (Zero Nested Submenus!)

    private func providerSelectorBar(palette: OrbitPalette) -> some View {
        let providers = selectableProviders
        let content = HStack(spacing: 2) {
            ForEach(providers, id: \.self) { provider in
                let isSelected = effectiveBrowsedProvider == provider
                let chipLabel: String = {
                    if provider == .acp && installedAcpAgents.count == 1 && installedAcpAgents[0].spec.id == "hermes" {
                        return "Hermes"
                    }
                    return OrbitMacComposerLogic.providerShortAlias(provider)
                }()

                OrbitModelPickerProviderTab(
                    provider: provider,
                    label: chipLabel,
                    isSelected: isSelected,
                    expandEqually: providers.count <= 4
                ) {
                    withAnimation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion)) {
                        browsedProvider = provider
                        modelSearchQuery = ""
                        acpModelQuery = ""
                        hermesSourceFilter = ""
                    }
                }
            }
        }
        .padding(2)

        return Group {
            if providers.count <= 4 {
                content
                    .frame(maxWidth: .infinity)
                    .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    content
                }
                .orbitGlassScrollEdgeEffect(.horizontal)
                .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
        }
    }

    // MARK: - Agent Profiles (Compact Single-Line Draft Presets)

    private func profilesSection(palette: OrbitPalette) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(profiles) { profile in
                let isSelected = selectedProfileId == profile.id
                let modelHint = profile.model.map {
                    OrbitMacComposerLogic.prettifyModelSlug($0, provider: profile.provider)
                }

                OrbitModelPickerHoverRow(isSelected: isSelected, cornerRadius: 8) {
                    OrbitMacModelEffortMenuController.commitProfileSelection(
                        store: store,
                        profile: profile,
                        callback: onSelectProfile
                    )
                    onDismiss()
                } content: { _ in
                    HStack(spacing: 7) {
                        OrbitProviderIcon(provider: profile.provider, size: 12)
                        Text(profile.name)
                            .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                        Spacer(minLength: 6)
                        if let modelHint, !modelHint.isEmpty {
                            Text(modelHint)
                                .font(.system(size: 11))
                                .foregroundStyle(palette.fgFaint)
                                .lineLimit(1)
                        }
                        if isSelected {
                            Image(systemName: "checkmark")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.fgPrimary)
                        }
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                }
            }
        }
    }

    // MARK: - Standard Provider Models (Single-Line Direct Click + Bottom Inline Effort Segmented Control)

    private func standardModelsSection(palette: OrbitPalette) -> some View {
        let provider = effectiveBrowsedProvider
        let catalog = hostProviderCatalogs.first(where: { $0.provider == provider })
        let flatRows = OrbitMacComposerLogic.buildModelPickerRows(
            for: provider,
            catalog: catalog,
            activeProvider: activeProvider,
            activeModelId: activePresentation.modelId
        )
        let showSearch = flatRows.count > 8
        let trimmedQuery = modelSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isSearching = showSearch && !trimmedQuery.isEmpty
        let displayedRows: [OrbitMacComposerLogic.ModelPickerRow] = isSearching
            ? flatRows.filter {
                $0.label.lowercased().contains(trimmedQuery)
                    || $0.id.lowercased().contains(trimmedQuery)
                    || $0.description.lowercased().contains(trimmedQuery)
            }
            : flatRows

        // Resolve the model whose Thinking Effort / Fast Mode controls appear in the bottom bar:
        // - Active provider -> active model
        // - Browsed draft provider -> remembered draft model for that provider or first/default model
        let effortTargetRow: OrbitMacComposerLogic.ModelPickerRow? = {
            if provider == activeProvider,
               let activeId = activePresentation.modelId,
               let match = flatRows.first(where: { $0.id.caseInsensitiveCompare(activeId) == .orderedSame }) {
                return match
            }
            if let remembered = store.draftModelsByProvider[provider],
               let match = flatRows.first(where: { $0.id.caseInsensitiveCompare(remembered) == .orderedSame }) {
                return match
            }
            if let catalogDefault = catalog?.configuredDefaultModel,
               let match = flatRows.first(where: { $0.id.caseInsensitiveCompare(catalogDefault) == .orderedSame }) {
                return match
            }
            return flatRows.first
        }()

        let effortTargetIsActive = effortTargetRow.map { row in
            provider == activeProvider
                && activePresentation.modelId?.caseInsensitiveCompare(row.id) == .orderedSame
        } ?? false

        let effortDisplayValue: FfiReasoningEffort? = {
            guard let row = effortTargetRow else { return nil }
            let rawEffort = effortTargetIsActive
                ? activePresentation.effort
                : store.draftEffortsByProvider[provider]
            return OrbitMacComposerLogic.resolveRowTargetEffort(
                row: row,
                isModelActive: effortTargetIsActive,
                activeEffort: rawEffort,
                catalogDefault: catalog?.configuredDefaultEffort
            )
        }()

        let fastDisplayValue: Bool = effortTargetIsActive
            ? activePresentation.isFastActive
            : (store.draftFastModeByProvider[provider] ?? false)

        return VStack(alignment: .leading, spacing: 4) {
            if showSearch {
                OrbitHeroPopoverSearchField(
                    placeholder: OrbitL10n.tr("composer.searchModels", defaultValue: "Filter models…"),
                    text: $modelSearchQuery,
                    onSubmit: {
                        if let first = displayedRows.first {
                            commitStandardModel(
                                provider: provider,
                                row: first,
                                catalog: catalog,
                                effortOverride: nil,
                                dismissAfter: true
                            )
                        }
                    }
                )
            }

            OrbitPopoverAdaptiveList(
                itemCount: max(1, displayedRows.count),
                maxVisibleItems: 8,
                maxHeight: 264
            ) {
                if displayedRows.isEmpty {
                    Text(OrbitL10n.tr("composer.noMatchingModels", defaultValue: "No matching models"))
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgMuted)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                } else {
                    ForEach(displayedRows) { row in
                        singleLineModelRow(
                            provider: provider,
                            row: row,
                            catalog: catalog,
                            palette: palette
                        )
                    }
                }
            }

            if let effortTargetRow, effortTargetRow.hasFlyout {
                OrbitHeroPopoverDivider()

                OrbitModelPickerBottomEffortFooter(
                    row: effortTargetRow,
                    selectedEffort: effortDisplayValue,
                    isFastActive: fastDisplayValue,
                    onSelectEffort: { chosenEffort in
                        commitStandardModel(
                            provider: provider,
                            row: effortTargetRow,
                            catalog: catalog,
                            effortOverride: chosenEffort,
                            dismissAfter: false
                        )
                    },
                    onToggleFastMode: {
                        toggleFastMode(
                            provider: provider,
                            row: effortTargetRow,
                            catalog: catalog,
                            isModelActive: effortTargetIsActive,
                            nextEnabled: !fastDisplayValue
                        )
                    }
                )
            }

            if let composerHostId = effectiveHostId, !composerHostId.isEmpty {
                OrbitMacModelPickerAccountSection(
                    store: store,
                    hostId: composerHostId,
                    agentId: activeAgent?.agentId,
                    agentLabels: activeAgent?.labels ?? [:],
                    cwd: activeAgent?.cwd ?? (store.draftCwd.isEmpty ? "~" : store.draftCwd),
                    provider: provider,
                    model: effortTargetRow?.id ?? activePresentation.modelId ?? store.draftModel,
                    palette: palette,
                    onDismiss: onDismiss
                )
            }
        }
    }

    private func singleLineModelRow(
        provider: FfiProviderKind,
        row: OrbitMacComposerLogic.ModelPickerRow,
        catalog: FfiProviderModelCatalog?,
        palette: OrbitPalette
    ) -> some View {
        let isModelActive = provider == activeProvider
            && activePresentation.modelId?.caseInsensitiveCompare(row.id) == .orderedSame

        return OrbitModelPickerHoverRow(
            isSelected: isModelActive,
            cornerRadius: 8,
            tooltip: row.description.isEmpty ? nil : row.description
        ) {
            commitStandardModel(
                provider: provider,
                row: row,
                catalog: catalog,
                effortOverride: nil,
                dismissAfter: true
            )
        } content: { _ in
            HStack(spacing: 6) {
                Text(row.label)
                    .font(.system(size: 12.5, weight: isModelActive ? .semibold : .regular))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                Spacer(minLength: 6)
                if isModelActive {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
        }
    }

    private func commitStandardModel(
        provider: FfiProviderKind,
        row: OrbitMacComposerLogic.ModelPickerRow,
        catalog: FfiProviderModelCatalog?,
        effortOverride: FfiReasoningEffort?,
        dismissAfter: Bool
    ) {
        let isModelActive = provider == activeProvider
            && activePresentation.modelId?.caseInsensitiveCompare(row.id) == .orderedSame
        let targetEffort = effortOverride ?? OrbitMacComposerLogic.resolveRowTargetEffort(
            row: row,
            isModelActive: isModelActive,
            activeEffort: isModelActive ? activePresentation.effort : store.draftEffortsByProvider[provider],
            catalogDefault: catalog?.configuredDefaultEffort
        )
        if explicitScope == nil && store.activeAgent == nil {
            if provider != .acp {
                store.draftAcpAgentId = nil
            }
            store.composerParity.draftProfileId = nil
        }
        store.selectComposerModelAndEffort(
            provider: provider,
            modelId: row.id,
            effort: targetEffort,
            fastMode: row.supportsFastMode ? nil : false,
            targetScope: explicitScope
        )
        if dismissAfter {
            onDismiss()
        }
    }

    private func toggleFastMode(
        provider: FfiProviderKind,
        row: OrbitMacComposerLogic.ModelPickerRow,
        catalog: FfiProviderModelCatalog?,
        isModelActive: Bool,
        nextEnabled: Bool
    ) {
        if isModelActive {
            store.setComposerFastMode(nextEnabled, targetScope: explicitScope)
        } else {
            let targetEffort = OrbitMacComposerLogic.resolveRowTargetEffort(
                row: row,
                isModelActive: false,
                activeEffort: store.draftEffortsByProvider[provider],
                catalogDefault: catalog?.configuredDefaultEffort
            )
            if explicitScope == nil && store.activeAgent == nil {
                if provider != .acp {
                    store.draftAcpAgentId = nil
                }
                store.composerParity.draftProfileId = nil
            }
            store.selectComposerModelAndEffort(
                provider: provider,
                modelId: row.id,
                effort: targetEffort,
                fastMode: nextEnabled,
                targetScope: explicitScope
            )
        }
    }

    private func triggerSilentRefreshIfEmpty() {
        guard !isRefreshingModels else { return }
        guard let hostId = effectiveHostId,
              !hostId.isEmpty,
              let core = store.session?.core else {
            return
        }
        isRefreshingModels = true
        Task { @MainActor in
            defer { isRefreshingModels = false }
            async let providerModelsRefresh: Void = OrbitCoreExecutor.shared.run(lane: .utility) {
                core.refreshProviderModels(hostId: hostId, forceRefresh: false)
            }
            async let acpAgentsRefresh: Void = store.refreshHostAcpAgents(hostId: hostId)
            _ = await (providerModelsRefresh, acpAgentsRefresh)
            guard store.session != nil else { return }
            await store.fleet.refreshHostDetail(hostId: hostId, core: core)
        }
    }
}

// MARK: - Unified Borderless Model & Effort Trigger Opening Option-A Native Popover (No Hover Fill!)

struct OrbitMacUnifiedModelEffortButton: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    var profiles: [OrbitMacAgentProfileOption] = []
    var selectedProfileId: String? = nil
    var onSelectProfile: ((OrbitMacAgentProfileOption) -> Void)? = nil
    var explicitScope: OrbitSessionScopeKey? = nil

    @Environment(\.orbitPalette) private var palette
    @State private var isPopoverPresented: Bool = false

    var body: some View {
        // Prefer `stageStore.agentCard` so 30Hz streaming or sibling-session updates in
        // `store.fleet.hostDetailsById` never invalidate the model/effort pill.
        let activeAgent: FfiAgentCard? = {
            if let explicitScope {
                if let stageCard = store.stagePool.existingStore(for: explicitScope)?.agentCard,
                   stageCard.agentId == explicitScope.agentId {
                    return stageCard
                }
                return store.fleet.hostDetailsById[explicitScope.hostId]?.agents
                    .first(where: { $0.agentId == explicitScope.agentId })
            }
            guard !store.isDraftNewSession else { return nil }
            if let stageCard = store.activeStageStore?.agentCard,
               stageCard.agentId == store.activeScope?.agentId {
                return stageCard
            }
            return store.activeAgent
        }()
        let hostId = explicitScope?.hostId ?? store.activeComposerHostId
        let provider = activeAgent?.provider ?? store.draftProvider
        let hostAcpAgents = OrbitMacModelEffortMenuController.resolvedHostAcpAgents(for: store, hostId: hostId)
        let catalog = store.providerCatalogs(forHostId: hostId)
            .first(where: { $0.provider == provider })
        let presentation = OrbitMacComposerLogic.resolveModelPresentation(
            provider: provider,
            rawModel: activeAgent?.model ?? store.draftModel,
            providerLabel: activeAgent?.providerLabel,
            activeEffort: activeAgent?.effort ?? store.draftEffort,
            activeFastMode: activeAgent?.fastMode ?? store.draftFastMode,
            catalog: catalog,
            acpAgentId: activeAgent?.acpAgentId ?? store.draftAcpAgentId,
            acpAgents: hostAcpAgents
        )

        Button {
            isPopoverPresented.toggle()
        } label: {
            HStack(spacing: 5) {
                OrbitProviderIcon(provider: presentation.provider, size: 14)

                Text(presentation.modelLabel)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)

                if let activeEffort = presentation.effort {
                    Text(OrbitMacComposerLogic.effortLabel(activeEffort, compact: true))
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(1)
                        .fixedSize()
                }

                if presentation.isFastActive {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                }
            }
            .padding(.horizontal, 6)
            .frame(height: 26)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(presentation.tooltip)
        .popover(isPresented: $isPopoverPresented, arrowEdge: .top) {
            OrbitMacModelEffortPopoverView(
                store: store,
                preferences: preferences,
                profiles: profiles,
                selectedProfileId: selectedProfileId,
                onSelectProfile: onSelectProfile,
                onDismiss: { isPopoverPresented = false },
                explicitScope: explicitScope
            )
            .environment(\.orbitPalette, palette)
        }
    }
}
