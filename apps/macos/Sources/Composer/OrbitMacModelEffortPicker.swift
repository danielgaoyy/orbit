import AppKit
import OrbitAppleCore
import OrbitAppleDesign
import OrbitCoreFFI
import SwiftUI

// MARK: - Rich Native macOS Liquid Glass Model / Orchestrator / Custom Agents / Hermes / Profiles Popover

struct OrbitMacModelEffortPopoverView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let profiles: [OrbitMacAgentProfileOption]
    let selectedProfileId: String?
    let onSelectProfile: ((OrbitMacAgentProfileOption) -> Void)?
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State var browsedProvider: FfiProviderKind = .claudeCode
    @State var browsedAcpAgentId: String? = nil
    @State var expandedModelId: String? = nil
    @State var manualOrchestratorOpen: Bool? = nil
    @State var isRefreshingModels: Bool = false
    @State var isRefreshHovered: Bool = false
    @State var hermesSourceFilter: String = ""
    @State var acpModelQuery: String = ""

    var activeAgent: FfiAgentCard? { store.activeAgent }
    var canSwitchProvider: Bool { activeAgent == nil }
    var activeProvider: FfiProviderKind { activeAgent?.provider ?? store.draftProvider }

    var hostProviderCatalogs: [FfiProviderModelCatalog] {
        store.providerCatalogs(forHostId: store.activeComposerHostId)
    }

    var hostAcpAgents: [FfiAcpAgentAvailability] {
        OrbitMacModelEffortMenuController.resolvedHostAcpAgents(for: store)
    }

    var installedAcpAgents: [FfiAcpAgentAvailability] {
        OrbitMacComposerLogic.installedAcpAgents(from: hostAcpAgents)
    }

    var selectableProviders: [FfiProviderKind] {
        OrbitMacComposerLogic.selectableProviders(
            from: hostProviderCatalogs,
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

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let showProfiles = canSwitchProvider
            && !profiles.isEmpty
            && (effectiveBrowsedProvider != .acp || selectedProfileId != nil)

        VStack(alignment: .leading, spacing: 0) {
            popoverHeader(palette: palette)

            if canSwitchProvider && selectableProviders.count > 1 {
                providerSelectorStrip(palette: palette)
                OrbitMacHairline()
            }

            if showProfiles {
                profilesSection(palette: palette)
                OrbitMacHairline()
            }

            if effectiveBrowsedProvider == .acp {
                acpAndHermesSection(palette: palette)
            } else {
                standardModelsSection(palette: palette)
            }
        }
        .frame(width: effectiveBrowsedProvider == .acp ? 340 : 308)
        .padding(.vertical, 6)
        .environment(\.orbitPalette, palette)
        .onAppear {
            browsedProvider = activeProvider
            browsedAcpAgentId = activeAgent?.acpAgentId ?? store.draftAcpAgentId ?? installedAcpAgents.first?.spec.id
            expandedModelId = activePresentation.modelId
            manualOrchestratorOpen = nil
            if hostProviderCatalogs.isEmpty || (activeProvider == .acp && hostAcpAgents.isEmpty) {
                triggerManualRefresh(forceRefresh: false)
            }
        }
    }

    // MARK: - Header with Manual Refresh Models (`arrow.clockwise`) Button

    private func popoverHeader(palette: OrbitPalette) -> some View {
        let headerTitle: String = {
            if effectiveBrowsedProvider == .acp {
                if effectiveBrowsedAcpId == "hermes" { return "Hermes" }
                return browsedAcpAvailability?.spec.name
                    ?? OrbitL10n.tr("composer.acpAgents", defaultValue: "Custom Agents")
            }
            return OrbitMacComposerLogic.providerDisplayName(effectiveBrowsedProvider)
        }()
        let contextHint = OrbitMacComposerLogic.estimateContextWindowLabel(
            provider: effectiveBrowsedProvider,
            modelId: effectiveBrowsedProvider == activeProvider ? activePresentation.modelId : nil
        )

        return HStack(spacing: 7) {
            OrbitProviderIcon(provider: effectiveBrowsedProvider, size: 14)

            Text(headerTitle)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(1)

            if let contextHint {
                Text(contextHint)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(palette.subtleFill, in: Capsule())
            }

            Spacer(minLength: 6)

            Button {
                triggerManualRefresh(forceRefresh: true)
            } label: {
                Group {
                    if isRefreshingModels {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.68)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(isRefreshHovered ? palette.fgPrimary : palette.fgMuted)
                    }
                }
                .frame(width: 22, height: 22)
                .background(
                    Circle().fill(isRefreshHovered && !isRefreshingModels ? palette.subtleFill : Color.clear)
                )
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(isRefreshingModels)
            .orbitPointingHandCursor(!isRefreshingModels)
            .onHover { isRefreshHovered = $0 }
            .help(OrbitL10n.tr("composer.refreshModels", defaultValue: "Refresh Models"))
        }
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .padding(.bottom, 6)
    }

    // MARK: - Provider Strip (Draft Sessions)

    private func providerSelectorStrip(palette: OrbitPalette) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(selectableProviders, id: \.self) { provider in
                    let isSelected = effectiveBrowsedProvider == provider
                    let chipLabel: String = {
                        if provider == .acp && installedAcpAgents.count == 1 && installedAcpAgents[0].spec.id == "hermes" {
                            return "Hermes"
                        }
                        return OrbitMacComposerLogic.providerShortAlias(provider)
                    }()

                    OrbitModelPickerHoverCapsule(
                        isSelected: isSelected,
                        height: 24,
                        horizontalPadding: 8,
                        showSelectedBorder: true
                    ) {
                        withAnimation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion)) {
                            browsedProvider = provider
                            manualOrchestratorOpen = nil
                            acpModelQuery = ""
                            hermesSourceFilter = ""
                        }
                    } content: { isHovered in
                        HStack(spacing: 4) {
                            OrbitProviderIcon(provider: provider, size: 12)
                            Text(chipLabel)
                                .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                                .foregroundStyle(
                                    (isSelected || isHovered) ? palette.fgPrimary : palette.fgSecondary
                                )
                                .lineLimit(1)
                        }
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 6)
        }
    }

    // MARK: - Agent Profiles Sub-Row (Canonical Draft Profile Surface)

    private func profilesSection(palette: OrbitPalette) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Image(systemName: "sparkles")
                    .font(.system(size: 10, weight: .semibold))
                Text(OrbitL10n.tr("composer.profiles", defaultValue: "Profiles").uppercased())
                    .font(.system(size: 10, weight: .semibold))
                    .tracking(0.5)
            }
            .foregroundStyle(palette.fgFaint)
            .padding(.horizontal, 12)
            .padding(.top, 6)
            .padding(.bottom, 2)

            ForEach(profiles) { profile in
                let isSelected = selectedProfileId == profile.id
                let metaParts = [
                    profile.model.map { OrbitMacComposerLogic.prettifyModelSlug($0, provider: profile.provider) },
                    OrbitMacComposerLogic.permissionModeLabel(profile.mode),
                ].compactMap { $0 }.filter { !$0.isEmpty }
                let meta = metaParts.joined(separator: " · ")

                OrbitModelPickerHoverRow(isSelected: isSelected, cornerRadius: 7) {
                    OrbitMacModelEffortMenuController.commitProfileSelection(
                        store: store,
                        profile: profile,
                        callback: onSelectProfile
                    )
                    onDismiss()
                } content: { _ in
                    HStack(spacing: 8) {
                        OrbitProviderIcon(provider: profile.provider, size: 13)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(profile.name)
                                .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)
                            if !meta.isEmpty {
                                Text(meta)
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.fgSecondary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 6)
                        if isSelected {
                            Image(systemName: "checkmark")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.fgPrimary)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                }
                .padding(.horizontal, 6)
            }
        }
        .padding(.bottom, 6)
    }

    // MARK: - Standard Provider Models + Antigravity 3-Level Orchestrator + Thinking Effort / Fast Mode

    private func standardModelsSection(palette: OrbitPalette) -> some View {
        let provider = effectiveBrowsedProvider
        let catalog = hostProviderCatalogs.first(where: { $0.provider == provider })
        let entries = OrbitMacComposerLogic.buildGroupedModelPickerEntries(
            for: provider,
            catalog: catalog,
            activeProvider: activeProvider,
            activeModelId: activePresentation.modelId
        )

        return ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(entries) { entry in
                    switch entry {
                    case let .model(row):
                        standardModelRowView(provider: provider, row: row, catalog: catalog, indentLevel: 0, palette: palette)

                    case let .orchestratorGroup(_, label, children):
                        let anyChildActive = provider == activeProvider && children.contains(where: {
                            activePresentation.modelId?.caseInsensitiveCompare($0.id) == .orderedSame
                        })
                        let expanded = manualOrchestratorOpen ?? anyChildActive

                        VStack(alignment: .leading, spacing: 2) {
                            OrbitModelPickerHoverRow(isSelected: anyChildActive, cornerRadius: 7) {
                                withAnimation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion)) {
                                    manualOrchestratorOpen = !expanded
                                }
                            } content: { _ in
                                HStack(spacing: 7) {
                                    Image(systemName: "square.3.layers.3d")
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(anyChildActive ? palette.fgPrimary : palette.fgSecondary)
                                        .frame(width: 15)
                                    Text(label)
                                        .font(.system(size: 13, weight: anyChildActive ? .semibold : .medium))
                                        .foregroundStyle(palette.fgPrimary)
                                    Spacer(minLength: 6)
                                    Text("\(children.count)")
                                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                                        .foregroundStyle(palette.fgMuted)
                                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(palette.fgFaint)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                            }

                            if expanded {
                                ForEach(children) { child in
                                    standardModelRowView(
                                        provider: provider,
                                        row: child,
                                        catalog: catalog,
                                        indentLevel: 1,
                                        palette: palette
                                    )
                                }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
        }
        .frame(maxHeight: 340)
    }

    @ViewBuilder
    private func standardModelRowView(
        provider: FfiProviderKind,
        row: OrbitMacComposerLogic.ModelPickerRow,
        catalog: FfiProviderModelCatalog?,
        indentLevel: Int,
        palette: OrbitPalette
    ) -> some View {
        let isModelActive = provider == activeProvider
            && activePresentation.modelId?.caseInsensitiveCompare(row.id) == .orderedSame
        let targetEffort = OrbitMacComposerLogic.resolveRowTargetEffort(
            row: row,
            isModelActive: isModelActive,
            activeEffort: activePresentation.effort,
            catalogDefault: catalog?.configuredDefaultEffort
        )
        let secondaryLabel = OrbitMacComposerLogic.rowSecondaryLabel(
            row: row,
            isModelActive: isModelActive,
            activeEffort: activePresentation.effort,
            isFastActive: activePresentation.isFastActive,
            catalogDefault: catalog?.configuredDefaultEffort
        )
        let isExpanded = expandedModelId?.caseInsensitiveCompare(row.id) == .orderedSame

        OrbitModelPickerStandardRowView(
            row: row,
            indentLevel: indentLevel,
            isModelActive: isModelActive,
            isExpanded: isExpanded,
            activeEffort: activePresentation.effort,
            isFastActive: activePresentation.isFastActive,
            secondaryLabel: secondaryLabel,
            palette: palette,
            onCommitModel: { effort in
                if store.activeAgent == nil {
                    if provider != .acp {
                        store.draftAcpAgentId = nil
                    }
                    store.composerParity.draftProfileId = nil
                }
                store.selectComposerModelAndEffort(
                    provider: provider,
                    modelId: row.id,
                    effort: effort ?? targetEffort,
                    fastMode: row.supportsFastMode ? nil : false
                )
                onDismiss()
            },
            onToggleExpand: {
                withAnimation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion)) {
                    expandedModelId = isExpanded ? nil : row.id
                }
            },
            onToggleFastMode: {
                let fastChecked = isModelActive && activePresentation.isFastActive
                if isModelActive {
                    store.setComposerFastMode(!fastChecked)
                } else {
                    if store.activeAgent == nil {
                        if provider != .acp {
                            store.draftAcpAgentId = nil
                        }
                        store.composerParity.draftProfileId = nil
                    }
                    store.selectComposerModelAndEffort(
                        provider: provider,
                        modelId: row.id,
                        effort: targetEffort,
                        fastMode: !fastChecked
                    )
                }
                onDismiss()
            }
        )
    }

    private func triggerManualRefresh(forceRefresh: Bool) {
        guard !isRefreshingModels else { return }
        guard let hostId = store.activeComposerHostId,
              !hostId.isEmpty,
              let core = store.session?.core else {
            return
        }
        isRefreshingModels = true
        Task { @MainActor in
            defer { isRefreshingModels = false }
            async let providerModelsRefresh: Void = OrbitCoreExecutor.shared.run(lane: .utility) {
                core.refreshProviderModels(hostId: hostId, forceRefresh: forceRefresh)
            }
            async let acpAgentsRefresh: Void = store.refreshHostAcpAgents(hostId: hostId)
            _ = await (providerModelsRefresh, acpAgentsRefresh)
            guard store.session != nil else { return }
            await store.fleet.refreshHostDetail(hostId: hostId, core: core)
        }
    }
}

// MARK: - Pure Native macOS Borderless Trigger in Composer (STRICTLY NO Trailing Chevron Icon!)

struct OrbitMacUnifiedModelEffortButton: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    var profiles: [OrbitMacAgentProfileOption] = []
    var selectedProfileId: String? = nil
    var onSelectProfile: ((OrbitMacAgentProfileOption) -> Void)? = nil

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isPopoverPresented: Bool = false
    @State private var isHovered: Bool = false

    var body: some View {
        let activeAgent = store.activeAgent
        let provider = activeAgent?.provider ?? store.draftProvider
        let hostAcpAgents = OrbitMacModelEffortMenuController.resolvedHostAcpAgents(for: store)
        let catalog = store.providerCatalogs(forHostId: store.activeComposerHostId)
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

                if let activeEffort = presentation.effort {
                    Text(OrbitMacComposerLogic.effortLabel(activeEffort, compact: true))
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(1)
                }

                if presentation.isFastActive {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                }
            }
            .padding(.horizontal, 7)
            .frame(height: 26)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill((isHovered || isPopoverPresented) ? palette.subtleFill : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isHovered)
        }
        .buttonStyle(.plain)
        .orbitPointingHandCursor()
        .onHover { isHovered = $0 }
        .help(presentation.tooltip)
        .popover(isPresented: $isPopoverPresented, arrowEdge: .top) {
            OrbitMacModelEffortPopoverView(
                store: store,
                preferences: preferences,
                profiles: profiles,
                selectedProfileId: selectedProfileId,
                onSelectProfile: onSelectProfile,
                onDismiss: { isPopoverPresented = false }
            )
        }
    }
}
