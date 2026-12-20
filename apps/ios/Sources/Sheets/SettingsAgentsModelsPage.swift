import SwiftUI

// MARK: - Cached Fallback Provider Catalogs (Loaded Once Off Main Actor)

@MainActor
private enum OrbitFallbackCatalogCache {
    static var cached: [FfiProviderModelCatalog]? = nil
}

// MARK: - Group 3: Agents & Safety Subpages (Agents & Models, Permissions & Guardian, Usage & Quotas)

struct OrbitSettingsAgentsModelsPage: View {
    @ObservedObject var store: OrbitIosStore
    let hostId: String
    let rootEpoch: UInt64
    let focusKey: String?

    @Environment(\.orbitPalette) private var palette

    private struct Scope: Equatable {
        let hostId: String
        let rootEpoch: UInt64
        let hostEpoch: UInt64
    }

    private struct CatalogSnapshot {
        let selectableProviders: [FfiProviderModelCatalog]
        let displayedCatalogs: [FfiProviderModelCatalog]
        let hasHiddenUninstalled: Bool
        let activeModels: [FfiProviderModelSpec]
        let activeModelLabel: String
        let availableEfforts: [FfiReasoningEffort]

        static func build(
            hostDetail: FfiHostDetail?,
            hostCard: FfiHostCard?,
            fallbackCatalogs: [FfiProviderModelCatalog],
            selectedProvider: FfiProviderKind,
            selectedModel: String?,
            showAllProviders: Bool
        ) -> CatalogSnapshot {
            let liveRaw = hostDetail?.providerCatalogs ?? []
            let sourceRaw = liveRaw.isEmpty ? fallbackCatalogs : liveRaw
            var seenProviders: Set<FfiProviderKind> = []
            var allCatalogs: [FfiProviderModelCatalog] = []
            allCatalogs.reserveCapacity(sourceRaw.count)
            for cat in sourceRaw where seenProviders.insert(cat.provider).inserted {
                allCatalogs.append(cat)
            }

            let rawInstalled = hostDetail?.host.availableProviders ?? hostCard?.availableProviders ?? []
            var seenInstalled: Set<FfiProviderKind> = []
            let installedKinds = rawInstalled.filter { seenInstalled.insert($0).inserted }

            let byProvider = Dictionary(allCatalogs.map { ($0.provider, $0) }, uniquingKeysWith: { first, _ in first })
            let installedCatalogs: [FfiProviderModelCatalog] = installedKinds.isEmpty
                ? allCatalogs
                : installedKinds.map { prov in
                    byProvider[prov] ?? FfiProviderModelCatalog(
                        provider: prov,
                        models: [],
                        configuredDefaultModel: nil,
                        configuredDefaultEffort: nil
                    )
                }

            let selectableProviders = installedCatalogs.isEmpty ? allCatalogs : installedCatalogs
            let displayedCatalogs = showAllProviders ? allCatalogs : installedCatalogs
            let hasHiddenUninstalled = !installedKinds.isEmpty && allCatalogs.count > installedCatalogs.count

            let activeModels = byProvider[selectedProvider]?.models ?? []
            let activeModelLabel: String = {
                if let raw = selectedModel, !raw.isEmpty {
                    if let spec = activeModels.first(where: { $0.id == raw }), !spec.label.isEmpty {
                        return spec.label
                    }
                    return raw
                }
                return OrbitL10n.tr("Default")
            }()

            let availableEfforts: [FfiReasoningEffort] = {
                let spec: FfiProviderModelSpec? = {
                    if let raw = selectedModel, let match = activeModels.first(where: { $0.id == raw }) {
                        return match
                    }
                    return activeModels.first(where: { $0.isDefault }) ?? activeModels.first
                }()
                if let spec, !spec.thinkingOptions.isEmpty {
                    var seenEfforts: Set<FfiReasoningEffort> = []
                    return spec.thinkingOptions.map(\.effort).filter { seenEfforts.insert($0).inserted }
                }
                return [.low, .medium, .high, .xhigh]
            }()

            return CatalogSnapshot(
                selectableProviders: selectableProviders,
                displayedCatalogs: displayedCatalogs,
                hasHiddenUninstalled: hasHiddenUninstalled,
                activeModels: activeModels,
                activeModelLabel: activeModelLabel,
                availableEfforts: availableEfforts
            )
        }
    }

    @State private var showAllProviders: Bool = false
    @State private var fallbackCatalogs: [FfiProviderModelCatalog] = []
    @State private var acpAgents: [FfiAcpAgentAvailability] = []
    @State private var cliHarnesses: [OrbitIosStore.OrbitCliHarnessStatus] = []
    @State private var routingSnapshot: OrbitIosStore.OrbitTaskRoutingSnapshot? = nil
    @State private var loadingRegistry: Bool = false
    @State private var refreshingModelsNow: Bool = false
    @State private var updatingAllClis: Bool = false
    @State private var updatingHarnessId: String? = nil
    @State private var pullingRecommended: Bool = false
    @State private var testingAgentId: String? = nil
    @State private var testAcpTask: Task<Void, Never>? = nil
    @State private var deleteAcpTask: Task<Void, Never>? = nil
    @State private var harnessMutationTask: Task<Void, Never>? = nil
    @State private var routingMutationTask: Task<Void, Never>? = nil
    @State private var isAddCustomAcpPresented: Bool = false
    @State private var confirmDeleteAcp: FfiAcpAgentAvailability? = nil
    @State private var scopeNonce: UInt64 = 0

    private static let rowInsets = EdgeInsets(top: 10, leading: OrbitSpacing.lg, bottom: 10, trailing: OrbitSpacing.lg)

    private var currentScope: Scope {
        Scope(hostId: hostId, rootEpoch: rootEpoch, hostEpoch: store.hostSelectionEpoch)
    }

    private var targetHostId: String {
        let clean = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty ? (store.selectedHostId ?? "") : clean
    }

    private var hostDetail: FfiHostDetail? {
        let hid = targetHostId
        guard !hid.isEmpty else { return store.currentHostDetail }
        return store.hostDetailsByHostId[hid] ?? (hid == store.selectedHostId ? store.currentHostDetail : nil)
    }

    private var hostCard: FfiHostCard? {
        let hid = targetHostId
        return store.hosts.first(where: { $0.hostId == hid }) ?? store.activeHost
    }

    var body: some View {
        let effectiveFallback = fallbackCatalogs.isEmpty ? (OrbitFallbackCatalogCache.cached ?? []) : fallbackCatalogs
        let hostDefault = store.hostDefaultComposerSelection(
            forHostId: targetHostId,
            fallbackCatalogs: effectiveFallback
        )
        let snapshot = CatalogSnapshot.build(
            hostDetail: hostDetail,
            hostCard: hostCard,
            fallbackCatalogs: effectiveFallback,
            selectedProvider: hostDefault.provider,
            selectedModel: hostDefault.modelId,
            showAllProviders: showAllProviders
        )
        let scope = currentScope

        List {
            // 1. Default Composer Provider / Model / Effort (ALL 3 interactive — H-56)
            defaultsSection(snapshot, hostDefault: hostDefault)

            // 2. Installed Providers Catalog (version + one-click update + model refresh)
            providersCatalogSection(snapshot, hostDefault: hostDefault)

            // 3. Recommended Sub-Agent Routing (one-click pull latest recommended config)
            taskRoutingSection

            // 4. ACP Registry (refresh via pull-to-refresh; Add via modal sheet; Test/Update via Toast)
            acpRegistrySection
        }
        .orbitSubpageListStyle(palette)
        .refreshable {
            OrbitHaptics.trigger(.selection)
            await OrbitSettingsRefreshHelper.settle {
                await refreshAll(force: true)
            }
        }
        .navigationTitle(OrbitL10n.tr("Agents & Models"))
        .navigationBarTitleDisplayMode(.inline)
        .task(id: scope) {
            cancelMutationTasks()
            scopeNonce &+= 1
            showAllProviders = false
            acpAgents = hostDetail?.acpAgents ?? []
            cliHarnesses = []
            routingSnapshot = nil
            testingAgentId = nil
            updatingAllClis = false
            updatingHarnessId = nil
            refreshingModelsNow = false
            pullingRecommended = false
            loadingRegistry = false
            await loadFallbackCatalogsIfNeeded()
            await refreshAll(force: false)
        }
        .onDisappear {
            cancelMutationTasks()
            scopeNonce &+= 1
            testingAgentId = nil
            updatingAllClis = false
            updatingHarnessId = nil
            refreshingModelsNow = false
            pullingRecommended = false
            loadingRegistry = false
        }
        .sheet(isPresented: $isAddCustomAcpPresented) {
            OrbitAddCustomAcpSheet(store: store, hostId: hostId) { updated in
                acpAgents = updated
            }
            .environment(\.orbitPalette, palette)
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
        .confirmationDialog(
            OrbitL10n.tr("Delete custom ACP agent?"),
            isPresented: Binding(
                get: { confirmDeleteAcp != nil },
                set: { if !$0 { confirmDeleteAcp = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let item = confirmDeleteAcp {
                Button(OrbitL10n.fmt("Delete %@", item.spec.name), role: .destructive) {
                    confirmDeleteAcp = nil
                    deleteCustomAcp(agentId: item.spec.id)
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) { confirmDeleteAcp = nil }
        }
    }

    @MainActor
    private func cancelMutationTasks() {
        testAcpTask?.cancel()
        testAcpTask = nil
        deleteAcpTask?.cancel()
        deleteAcpTask = nil
        harnessMutationTask?.cancel()
        harnessMutationTask = nil
        routingMutationTask?.cancel()
        routingMutationTask = nil
    }

    private func defaultsSection(
        _ snapshot: CatalogSnapshot,
        hostDefault: (provider: FfiProviderKind, modelId: String?, effort: FfiReasoningEffort?)
    ) -> some View {
        let effortLabel = hostDefault.effort.map { OrbitFormatters.compactEffortLabel($0) } ?? OrbitL10n.tr("Default")
        return Section {
            // Row 1: Provider (native Menu)
            Menu {
                ForEach(snapshot.selectableProviders, id: \.provider) { cat in
                    Button {
                        selectDefaultProvider(cat)
                    } label: {
                        if cat.provider == hostDefault.provider {
                            Label(OrbitFormatters.providerLabel(cat.provider), systemImage: "checkmark")
                        } else {
                            Text(OrbitFormatters.providerLabel(cat.provider))
                        }
                    }
                }
            } label: {
                HStack(spacing: OrbitSpacing.sm) {
                    Text(OrbitL10n.tr("Provider"))
                        .font(OrbitTypography.subhead(.regular))
                        .foregroundStyle(palette.fgPrimary)
                    Spacer(minLength: OrbitSpacing.sm)
                    OrbitProviderIcon(provider: hostDefault.provider, size: 15)
                        .accessibilityHidden(true)
                    Text(OrbitFormatters.providerLabel(hostDefault.provider))
                        .font(OrbitTypography.code(.medium))
                        .foregroundStyle(palette.primary)
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(OrbitTypography.iconMicro)
                        .foregroundStyle(palette.fgMuted)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: OrbitSpacing.hitTarget - 20)
                .contentShape(Rectangle())
            }
            .disabled(snapshot.selectableProviders.isEmpty)
            .accessibilityElement(children: .combine)
            .orbitSubpageRowSurface(palette, focusKey: "agents_models", activeFocusKey: focusKey, insets: Self.rowInsets)

            // Row 2: Model (native Menu)
            Menu {
                if snapshot.activeModels.isEmpty {
                    Text(OrbitL10n.tr("No models reported for this provider yet."))
                } else {
                    ForEach(snapshot.activeModels, id: \.id) { spec in
                        let title = spec.label.isEmpty ? spec.id : spec.label
                        Button {
                            selectDefaultModel(spec.id, currentDefault: hostDefault)
                        } label: {
                            if hostDefault.modelId?.caseInsensitiveCompare(spec.id) == .orderedSame {
                                Label(title, systemImage: "checkmark")
                            } else {
                                Text(title)
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: OrbitSpacing.sm) {
                    Text(OrbitL10n.tr("Model"))
                        .font(OrbitTypography.subhead(.regular))
                        .foregroundStyle(palette.fgPrimary)
                    Spacer(minLength: OrbitSpacing.sm)
                    Text(snapshot.activeModelLabel)
                        .font(OrbitTypography.code(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(OrbitTypography.iconMicro)
                        .foregroundStyle(palette.fgMuted)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: OrbitSpacing.hitTarget - 20)
                .contentShape(Rectangle())
            }
            .accessibilityElement(children: .combine)
            .orbitSubpageRowSurface(palette, insets: Self.rowInsets)

            // Row 3: Effort (native Menu)
            Menu {
                ForEach(snapshot.availableEfforts, id: \.self) { effort in
                    Button {
                        selectDefaultEffort(effort, currentDefault: hostDefault)
                    } label: {
                        if hostDefault.effort == effort {
                            Label(OrbitFormatters.compactEffortLabel(effort), systemImage: "checkmark")
                        } else {
                            Text(OrbitFormatters.compactEffortLabel(effort))
                        }
                    }
                }
            } label: {
                HStack(spacing: OrbitSpacing.sm) {
                    Text(OrbitL10n.tr("Effort"))
                        .font(OrbitTypography.subhead(.regular))
                        .foregroundStyle(palette.fgPrimary)
                    Spacer(minLength: OrbitSpacing.sm)
                    Text(effortLabel)
                        .font(OrbitTypography.code(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(OrbitTypography.iconMicro)
                        .foregroundStyle(palette.fgMuted)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: OrbitSpacing.hitTarget - 20)
                .contentShape(Rectangle())
            }
            .accessibilityElement(children: .combine)
            .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
        } header: {
            OrbitSubpageSectionHeader(title: OrbitL10n.tr("Default Composer"))
        }
    }

    private func providersCatalogSection(
        _ snapshot: CatalogSnapshot,
        hostDefault: (provider: FfiProviderKind, modelId: String?, effort: FfiReasoningEffort?)
    ) -> some View {
        let harnessByProvider = Dictionary(
            uniqueKeysWithValues: cliHarnesses.compactMap { h -> (String, OrbitIosStore.OrbitCliHarnessStatus)? in
                guard let prov = h.provider else { return nil }
                return (prov, h)
            }
        )
        let hasUpdatable = cliHarnesses.contains { $0.installed && $0.canUpdate }
        let busy = refreshingModelsNow || updatingAllClis || updatingHarnessId != nil

        return Section {
            if !hostId.isEmpty {
                HStack(spacing: OrbitSpacing.sm) {
                    Button {
                        runRefreshModelsNow()
                    } label: {
                        HStack(spacing: 6) {
                            if refreshingModelsNow {
                                OrbitSpinnerRingView(color: palette.primary, size: 12)
                            } else {
                                Image(systemName: "arrow.clockwise")
                                    .font(OrbitTypography.iconMicro)
                            }
                            Text(OrbitL10n.tr(refreshingModelsNow ? "Refreshing…" : "Refresh Models"))
                                .font(OrbitTypography.meta(.semibold))
                        }
                        .foregroundStyle(palette.primary)
                        .padding(.horizontal, OrbitSpacing.md)
                        .padding(.vertical, 7)
                        .background(palette.subtleFill, in: Capsule())
                    }
                    .buttonStyle(.borderless)
                    .disabled(busy)

                    if hasUpdatable {
                        Button {
                            runUpdateHarnesses(harnessIds: [], includeAcp: true)
                        } label: {
                            HStack(spacing: 6) {
                                if updatingAllClis {
                                    OrbitSpinnerRingView(color: palette.primary, size: 12)
                                } else {
                                    Image(systemName: "arrow.up.circle")
                                        .font(OrbitTypography.iconMicro)
                                }
                                Text(OrbitL10n.tr(updatingAllClis ? "Updating…" : "Update All CLIs"))
                                    .font(OrbitTypography.meta(.semibold))
                            }
                            .foregroundStyle(palette.primary)
                            .padding(.horizontal, OrbitSpacing.md)
                            .padding(.vertical, 7)
                            .background(palette.subtleFill, in: Capsule())
                        }
                        .buttonStyle(.borderless)
                        .disabled(busy)
                    }
                    Spacer(minLength: 0)
                }
                .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
            }

            if snapshot.displayedCatalogs.isEmpty {
                OrbitSubpageEmptyRow(
                    icon: "cpu",
                    title: OrbitL10n.tr("No Provider Catalogs"),
                    subtitle: OrbitL10n.tr("Pull down to refresh installed providers from your host.")
                )
                .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
            } else {
                ForEach(snapshot.displayedCatalogs, id: \.provider) { cat in
                    let selected = cat.provider == hostDefault.provider
                    let slug = OrbitIosStore.wireProviderSlug(cat.provider)
                    let harness = harnessByProvider[slug]
                    let modelText = cat.models.count == 1
                        ? OrbitL10n.tr("1 model")
                        : OrbitL10n.fmt("%d models", cat.models.count)
                    let subtitleText = if let ver = harness?.installedVersion, !ver.isEmpty {
                        "v\(ver) · \(modelText)"
                    } else {
                        modelText
                    }
                    let rowUpdating = updatingAllClis || updatingHarnessId == slug

                    HStack(spacing: OrbitSpacing.md) {
                        Button {
                            selectDefaultProvider(cat)
                        } label: {
                            HStack(spacing: OrbitSpacing.md) {
                                OrbitProviderIcon(provider: cat.provider, size: 18)
                                    .frame(width: 22, alignment: .center)
                                    .accessibilityHidden(true)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(OrbitFormatters.providerLabel(cat.provider))
                                        .font(OrbitTypography.subhead(.medium))
                                        .foregroundStyle(palette.fgPrimary)
                                    Text(subtitleText)
                                        .font(OrbitTypography.meta(.regular))
                                        .foregroundStyle(palette.fgMuted)
                                        .monospacedDigit()
                                        .lineLimit(1)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)

                                if selected {
                                    Image(systemName: "checkmark")
                                        .font(OrbitTypography.iconSmall)
                                        .foregroundStyle(palette.primary)
                                        .accessibilityHidden(true)
                                }
                            }
                            .frame(minHeight: 34)
                            .contentShape(Rectangle())
                        }
                        .tint(palette.fgPrimary)

                        if let h = harness, h.installed, h.canUpdate {
                            Button {
                                runUpdateHarnesses(harnessIds: [h.harnessId], includeAcp: false)
                            } label: {
                                Group {
                                    if rowUpdating {
                                        OrbitSpinnerRingView(color: palette.primary, size: 12)
                                            .frame(minWidth: 52, minHeight: 28)
                                    } else {
                                        Text(OrbitL10n.tr("Update"))
                                            .font(OrbitTypography.meta(.semibold))
                                            .foregroundStyle(palette.primary)
                                            .padding(.horizontal, OrbitSpacing.sm)
                                            .padding(.vertical, 5)
                                            .background(palette.subtleFill, in: Capsule())
                                    }
                                }
                            }
                            .buttonStyle(.borderless)
                            .disabled(busy)
                        }
                    }
                    .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                }

                if snapshot.hasHiddenUninstalled {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        showAllProviders.toggle()
                    } label: {
                        Text(showAllProviders
                            ? OrbitL10n.tr("Show Installed Only")
                            : OrbitL10n.tr("Show All Providers"))
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.fgSecondary)
                            .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .tint(palette.fgSecondary)
                    .orbitSubpageRowSurface(
                        palette,
                        insets: EdgeInsets(top: 0, leading: OrbitSpacing.lg, bottom: 0, trailing: OrbitSpacing.lg)
                    )
                }
            }
        } header: {
            OrbitSubpageSectionHeader(title: OrbitL10n.tr("Installed Providers"))
        }
    }

    @ViewBuilder
    private var taskRoutingSection: some View {
        if !hostId.isEmpty {
            let src = routingSnapshot?.recommendedSource
            let revLine: String = {
                guard let src else { return OrbitL10n.tr("Recommended sub-agent model routing") }
                return src.source == "remote"
                    ? OrbitL10n.fmt("Remote · rev %@", src.revision)
                    : OrbitL10n.fmt("Built-in · rev %@", src.revision)
            }()
            Section {
                HStack(spacing: OrbitSpacing.sm) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(OrbitL10n.tr("Recommended Routing"))
                            .font(OrbitTypography.subhead(.medium))
                            .foregroundStyle(palette.fgPrimary)
                        Text(revLine)
                            .font(OrbitTypography.code(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Button {
                        runPullRecommendedRouting(resetCustomOverrides: false)
                    } label: {
                        HStack(spacing: 5) {
                            if pullingRecommended {
                                OrbitSpinnerRingView(color: palette.primary, size: 12)
                            } else {
                                Image(systemName: "icloud.and.arrow.down")
                                    .font(OrbitTypography.iconMicro)
                            }
                            Text(OrbitL10n.tr(pullingRecommended ? "Pulling…" : "Pull Latest"))
                                .font(OrbitTypography.meta(.semibold))
                        }
                        .foregroundStyle(palette.primary)
                        .padding(.horizontal, OrbitSpacing.md)
                        .padding(.vertical, 6)
                        .background(palette.subtleFill, in: Capsule())
                    }
                    .buttonStyle(.borderless)
                    .disabled(pullingRecommended)
                }
                .orbitSubpageRowSurface(palette, insets: Self.rowInsets)

                if let routes = routingSnapshot?.effectiveRoutes, !routes.isEmpty {
                    ForEach(routes.prefix(4)) { route in
                        HStack(spacing: OrbitSpacing.sm) {
                            Text(route.roleLabel)
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)
                            Spacer(minLength: OrbitSpacing.sm)
                            Text([route.resolvedProvider, route.resolvedModel, route.effort].compactMap { $0 }.joined(separator: " · "))
                                .font(OrbitTypography.code(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                    }
                }
            } header: {
                OrbitSubpageSectionHeader(title: OrbitL10n.tr("Sub-Agent Routing"))
            }
        }
    }

    private var acpRegistrySection: some View {
        Section {
            if hostId.isEmpty {
                OrbitSubpageEmptyRow(
                    icon: "cpu",
                    title: OrbitL10n.tr("No Host Selected"),
                    subtitle: OrbitL10n.tr("Pair or select a host to manage ACP agents.")
                )
                .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
            } else if loadingRegistry && acpAgents.isEmpty {
                OrbitSubpageLoadingRow()
                    .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
            } else if acpAgents.isEmpty {
                OrbitSubpageEmptyRow(
                    icon: "terminal",
                    title: OrbitL10n.tr("No ACP Agents"),
                    subtitle: OrbitL10n.tr("Pull down to refresh the registry or add a custom ACP agent.")
                )
                .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
            } else {
                ForEach(acpAgents, id: \.spec.id) { item in
                    acpAgentRow(item)
                        .orbitSubpageRowSurface(
                            palette,
                            insets: EdgeInsets(top: 8, leading: OrbitSpacing.lg, bottom: 8, trailing: OrbitSpacing.lg)
                        )
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            if item.spec.source == .custom {
                                Button(role: .destructive) {
                                    OrbitHaptics.trigger(.warning)
                                    confirmDeleteAcp = item
                                } label: {
                                    Label(OrbitL10n.tr("Delete"), systemImage: "trash")
                                }
                            }
                        }
                }
            }
        } header: {
            OrbitSubpageSectionHeader(
                title: OrbitL10n.tr("ACP Registry"),
                trailingTitle: hostId.isEmpty ? nil : OrbitL10n.tr("Add"),
                trailingSystemImage: hostId.isEmpty ? nil : "plus",
                trailingIsCapsule: true,
                trailingAccessibilityLabel: hostId.isEmpty ? nil : OrbitL10n.tr("Add Custom ACP Agent"),
                trailingAction: hostId.isEmpty ? nil : {
                    OrbitHaptics.trigger(.selection)
                    isAddCustomAcpPresented = true
                }
            )
        }
    }

    private func acpAgentRow(_ item: FfiAcpAgentAvailability) -> some View {
        let cmdLine = ([item.spec.command] + item.spec.args).joined(separator: " ")
        let acpHarnessId = "acp:\(item.spec.id)"
        let acpHarness = cliHarnesses.first(where: { $0.harnessId == acpHarnessId })
        let rowUpdating = updatingAllClis || updatingHarnessId == acpHarnessId
        return HStack(spacing: OrbitSpacing.sm) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.spec.name)
                        .font(OrbitTypography.subhead(.medium))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                    Text(item.installed ? OrbitL10n.tr("Installed") : OrbitL10n.tr("Not Installed"))
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(item.installed ? palette.direct : palette.fgMuted)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            (item.installed ? palette.direct : palette.fgMuted).opacity(0.12),
                            in: Capsule()
                        )
                        .fixedSize()
                }
                Text(cmdLine)
                    .font(OrbitTypography.code(.regular))
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: OrbitSpacing.sm) {
                if let h = acpHarness, h.installed, h.canUpdate {
                    Button {
                        runUpdateHarnesses(harnessIds: [h.harnessId], includeAcp: true)
                    } label: {
                        Group {
                            if rowUpdating {
                                OrbitSpinnerRingView(color: palette.primary, size: 12)
                                    .frame(minWidth: 48, minHeight: 32)
                            } else {
                                Text(OrbitL10n.tr("Update"))
                                    .font(OrbitTypography.meta(.semibold))
                                    .foregroundStyle(palette.primary)
                                    .padding(.horizontal, OrbitSpacing.sm)
                                    .padding(.vertical, 6)
                                    .frame(minHeight: 32)
                                    .background(palette.subtleFill, in: Capsule())
                            }
                        }
                        .frame(minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .disabled(updatingAllClis || updatingHarnessId != nil)
                    .accessibilityLabel(OrbitL10n.fmt("Update %@", item.spec.name))
                }

                Button {
                    testAcpAgent(agentId: item.spec.id)
                } label: {
                    Group {
                        if testingAgentId == item.spec.id {
                            OrbitSpinnerRingView(color: palette.primary, size: 12)
                                .frame(minWidth: OrbitSpacing.hitTarget, minHeight: 32)
                        } else {
                            Text(OrbitL10n.tr("Test"))
                                .font(OrbitTypography.meta(.semibold))
                                .foregroundStyle(palette.primary)
                                .padding(.horizontal, OrbitSpacing.md)
                                .padding(.vertical, 6)
                                .frame(minHeight: 32)
                                .background(palette.subtleFill, in: Capsule())
                        }
                    }
                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(testingAgentId != nil)
                .accessibilityLabel(OrbitL10n.fmt("Test %@", item.spec.name))

                if item.spec.source == .custom {
                    Button {
                        OrbitHaptics.trigger(.warning)
                        confirmDeleteAcp = item
                    } label: {
                        Image(systemName: "trash")
                            .font(OrbitTypography.iconSmall)
                            .foregroundStyle(palette.danger)
                            .frame(width: 32, height: 32)
                            .background(palette.subtleFill, in: Circle())
                            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(OrbitL10n.fmt("Delete %@", item.spec.name))
                }
            }
        }
    }

    private func selectDefaultProvider(_ catalog: FfiProviderModelCatalog) {
        OrbitHaptics.trigger(.selection)
        let effectiveFallback = fallbackCatalogs.isEmpty ? (OrbitFallbackCatalogCache.cached ?? []) : fallbackCatalogs
        let resolved: FfiProviderModelCatalog = {
            if !catalog.models.isEmpty { return catalog }
            if let live = hostDetail?.providerCatalogs.first(where: { $0.provider == catalog.provider && !$0.models.isEmpty }) {
                return live
            }
            if let fb = effectiveFallback.first(where: { $0.provider == catalog.provider && !$0.models.isEmpty }) {
                return fb
            }
            if targetHostId == store.selectedHostId {
                return store.catalog(for: catalog.provider)
            }
            return fallbackProviderCatalog(provider: catalog.provider)
        }()
        let defaultModel = resolved.configuredDefaultModel
            ?? resolved.models.first(where: { $0.isDefault })?.id
            ?? resolved.models.first?.id
        let defaultEffort = resolved.configuredDefaultEffort
        store.setHostDefaultComposerSelection(
            hostId: targetHostId,
            provider: catalog.provider,
            modelId: defaultModel,
            effort: defaultEffort
        )
    }

    private func selectDefaultModel(
        _ modelId: String,
        currentDefault: (provider: FfiProviderKind, modelId: String?, effort: FfiReasoningEffort?)
    ) {
        OrbitHaptics.trigger(.selection)
        store.setHostDefaultComposerSelection(
            hostId: targetHostId,
            provider: currentDefault.provider,
            modelId: modelId,
            effort: currentDefault.effort
        )
    }

    private func selectDefaultEffort(
        _ effort: FfiReasoningEffort,
        currentDefault: (provider: FfiProviderKind, modelId: String?, effort: FfiReasoningEffort?)
    ) {
        OrbitHaptics.trigger(.selection)
        store.setHostDefaultComposerSelection(
            hostId: targetHostId,
            provider: currentDefault.provider,
            modelId: currentDefault.modelId,
            effort: effort
        )
    }

    @MainActor
    private func loadFallbackCatalogsIfNeeded() async {
        guard fallbackCatalogs.isEmpty else { return }
        if let cached = OrbitFallbackCatalogCache.cached, !cached.isEmpty {
            fallbackCatalogs = cached
            return
        }
        guard let core = store.core else { return }
        let capturedNonce = scopeNonce
        let detached = Task.detached(priority: .userInitiated) { () -> [FfiProviderModelCatalog] in
            guard !Task.isCancelled else { return [] }
            return core.fallbackProviderCatalogs()
        }
        let loaded = await withTaskCancellationHandler {
            await detached.value
        } onCancel: {
            detached.cancel()
        }
        guard !Task.isCancelled, scopeNonce == capturedNonce, !loaded.isEmpty else { return }
        OrbitFallbackCatalogCache.cached = loaded
        fallbackCatalogs = loaded
    }

    @MainActor
    private func refreshAll(force: Bool) async {
        let target = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return }
        let capturedNonce = scopeNonce
        loadingRegistry = true
        defer {
            if scopeNonce == capturedNonce {
                loadingRegistry = false
            }
        }

        _ = await store.runScopedCoreRpc(hostId: target) { core, hid in
            core.refreshProviderModels(hostId: hid, forceRefresh: force)
        }
        guard !Task.isCancelled, scopeNonce == capturedNonce else { return }
        store.reloadHostDetail(target)

        let outcome = await store.runScopedCoreRpc(hostId: target) { core, hid -> [FfiAcpAgentAvailability] in
            if force {
                return try core.refreshAcpRegistry(hostId: hid, registryUrl: nil).agents
            }
            let local = core.listAcpAgents(hostId: hid)
            if !local.isEmpty {
                return local
            }
            return try core.refreshAcpRegistry(hostId: hid, registryUrl: nil).agents
        }
        guard !Task.isCancelled, scopeNonce == capturedNonce else { return }
        switch outcome {
        case let .success(list):
            acpAgents = list
        case .stale:
            break
        case let .failure(msg):
            if force {
                store.showToast(msg, isWarning: true)
            }
        }

        async let harnessesOutcome = store.listCliHarnesses(hostId: target, includeAcp: true)
        async let routingOutcome = store.getTaskRoutingSnapshot(hostId: target)
        let (hRes, rRes) = await (harnessesOutcome, routingOutcome)
        guard !Task.isCancelled, scopeNonce == capturedNonce else { return }
        if case let .success(harnesses) = hRes {
            cliHarnesses = harnesses
        }
        if case let .success(routing) = rRes {
            routingSnapshot = routing
        }
    }

    @MainActor
    private func runRefreshModelsNow() {
        let target = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty, !refreshingModelsNow, !updatingAllClis else { return }
        let capturedNonce = scopeNonce
        refreshingModelsNow = true
        OrbitHaptics.trigger(.action)
        harnessMutationTask?.cancel()
        harnessMutationTask = Task { @MainActor in
            defer {
                if scopeNonce == capturedNonce {
                    refreshingModelsNow = false
                    harnessMutationTask = nil
                }
            }
            let outcome = await store.refreshProviderModelsNow(hostId: target, forceRefresh: true)
            guard !Task.isCancelled, scopeNonce == capturedNonce else { return }
            switch outcome {
            case let .success(summary):
                OrbitHaptics.trigger(.success)
                store.showToast(OrbitL10n.fmt("Refreshed %d models across %d CLIs", summary.models, summary.providers))
                if case let .success(h) = await store.listCliHarnesses(hostId: target, includeAcp: true), scopeNonce == capturedNonce {
                    cliHarnesses = h
                }
                if case let .success(r) = await store.getTaskRoutingSnapshot(hostId: target), scopeNonce == capturedNonce {
                    routingSnapshot = r
                }
            case .stale:
                break
            case let .failure(msg):
                OrbitHaptics.trigger(.warning)
                store.showToast(msg, isWarning: true)
            }
        }
    }

    @MainActor
    private func runUpdateHarnesses(harnessIds: [String], includeAcp: Bool) {
        let target = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty, !updatingAllClis, updatingHarnessId == nil else { return }
        let capturedNonce = scopeNonce
        let isAll = harnessIds.isEmpty
        if isAll {
            updatingAllClis = true
        } else {
            updatingHarnessId = harnessIds.first
        }
        OrbitHaptics.trigger(.action)
        harnessMutationTask?.cancel()
        harnessMutationTask = Task { @MainActor in
            defer {
                if scopeNonce == capturedNonce {
                    updatingAllClis = false
                    updatingHarnessId = nil
                    harnessMutationTask = nil
                }
            }
            let outcome = await store.updateCliHarnesses(
                hostId: target,
                harnessIds: harnessIds,
                includeAcp: includeAcp,
                refreshModels: true
            )
            guard !Task.isCancelled, scopeNonce == capturedNonce else { return }
            switch outcome {
            case let .success(report):
                OrbitHaptics.trigger(report.failedCount > 0 ? .warning : .success)
                if report.failedCount > 0 {
                    store.showToast(
                        OrbitL10n.fmt("Updated %d, %d up to date, %d failed", report.upgradedCount, report.upToDateCount, report.failedCount),
                        isWarning: true
                    )
                } else {
                    store.showToast(
                        OrbitL10n.fmt("Updated %d, %d up to date · models refreshed", report.upgradedCount, report.upToDateCount)
                    )
                }
                if case let .success(h) = await store.listCliHarnesses(hostId: target, includeAcp: true), scopeNonce == capturedNonce {
                    cliHarnesses = h
                }
                if case let .success(r) = await store.getTaskRoutingSnapshot(hostId: target), scopeNonce == capturedNonce {
                    routingSnapshot = r
                }
            case .stale:
                break
            case let .failure(msg):
                OrbitHaptics.trigger(.warning)
                store.showToast(msg, isWarning: true)
            }
        }
    }

    @MainActor
    private func runPullRecommendedRouting(resetCustomOverrides: Bool) {
        let target = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty, !pullingRecommended else { return }
        let capturedNonce = scopeNonce
        pullingRecommended = true
        OrbitHaptics.trigger(.action)
        routingMutationTask?.cancel()
        routingMutationTask = Task { @MainActor in
            defer {
                if scopeNonce == capturedNonce {
                    pullingRecommended = false
                    routingMutationTask = nil
                }
            }
            let outcome = await store.refreshRecommendedTaskRouting(
                hostId: target,
                sourceUrl: nil,
                resetCustomOverrides: resetCustomOverrides
            )
            guard !Task.isCancelled, scopeNonce == capturedNonce else { return }
            switch outcome {
            case let .success(snap):
                routingSnapshot = snap
                OrbitHaptics.trigger(.success)
                store.showToast(
                    OrbitL10n.fmt("Pulled recommended config (rev %@)", snap.recommendedSource?.revision ?? "latest")
                )
            case .stale:
                break
            case let .failure(msg):
                OrbitHaptics.trigger(.warning)
                store.showToast(msg, isWarning: true)
            }
        }
    }

    @MainActor
    private func testAcpAgent(agentId: String) {
        let target = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty, testingAgentId == nil else { return }
        let capturedNonce = scopeNonce
        testingAgentId = agentId
        OrbitHaptics.trigger(.action)
        testAcpTask?.cancel()
        testAcpTask = Task { @MainActor in
            defer {
                if scopeNonce == capturedNonce {
                    testingAgentId = nil
                    testAcpTask = nil
                }
            }
            let outcome = await store.runScopedCoreRpc(hostId: target) { core, hid in
                try core.testAcpAgent(hostId: hid, agentId: agentId, cwd: nil)
            }
            guard !Task.isCancelled, scopeNonce == capturedNonce else { return }
            switch outcome {
            case let .success(probe):
                if probe.ok {
                    OrbitHaptics.trigger(.success)
                    store.showToast(OrbitL10n.fmt("%@ ready · %dms", probe.agentId, Int(clamping: probe.latencyMs)))
                } else {
                    OrbitHaptics.trigger(.warning)
                    let detail = probe.error?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let msg = detail.isEmpty
                        ? OrbitL10n.fmt("%@ test failed", probe.agentId)
                        : OrbitL10n.fmt("%@ failed: %@", probe.agentId, detail)
                    store.showToast(msg, isWarning: true)
                }
            case .stale:
                break
            case let .failure(msg):
                OrbitHaptics.trigger(.warning)
                store.showToast(msg, isWarning: true)
            }
        }
    }

    @MainActor
    private func deleteCustomAcp(agentId: String) {
        let target = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return }
        let capturedNonce = scopeNonce
        deleteAcpTask?.cancel()
        deleteAcpTask = Task { @MainActor in
            defer {
                if scopeNonce == capturedNonce {
                    deleteAcpTask = nil
                }
            }
            let outcome = await store.runScopedCoreRpc(hostId: target) { core, hid in
                try core.deleteCustomAcpAgent(hostId: hid, agentId: agentId)
            }
            guard !Task.isCancelled, scopeNonce == capturedNonce else { return }
            switch outcome {
            case let .success(updated):
                acpAgents = updated
                OrbitHaptics.trigger(.warning)
                store.showToast(OrbitL10n.tr("ACP agent removed"))
            case .stale:
                break
            case let .failure(msg):
                OrbitHaptics.trigger(.warning)
                store.showToast(msg, isWarning: true)
            }
        }
    }
}

private struct OrbitAddCustomAcpSheet: View {
    @ObservedObject var store: OrbitIosStore
    let hostId: String
    let onSaved: ([FfiAcpAgentAvailability]) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.orbitPalette) private var palette

    @State private var agentId = ""
    @State private var name = ""
    @State private var command = ""
    @State private var argsText = ""
    @State private var saving = false
    @State private var formError: String? = nil
    @State private var saveTask: Task<Void, Never>? = nil

    private static let rowInsets = EdgeInsets(top: 10, leading: OrbitSpacing.lg, bottom: 10, trailing: OrbitSpacing.lg)

    private var canSave: Bool {
        !saving
            && !agentId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            List {
                if let err = formError, !err.isEmpty {
                    Section {
                        OrbitSubpageErrorRow(message: err)
                            .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                    }
                }

                Section {
                    fieldRow(label: OrbitL10n.tr("Agent ID"), placeholder: "my-acp-agent", text: $agentId, isMono: true)
                        .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                    fieldRow(label: OrbitL10n.tr("Display Name"), placeholder: OrbitL10n.tr("My ACP Agent"), text: $name, isMono: false)
                        .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                    fieldRow(label: OrbitL10n.tr("Command"), placeholder: "npx", text: $command, isMono: true)
                        .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                    fieldRow(label: OrbitL10n.tr("Arguments"), placeholder: "-y @example/acp-agent", text: $argsText, isMono: true)
                        .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                }
            }
            .orbitSubpageListStyle(palette)
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(OrbitL10n.tr("Add Custom ACP Agent"))
            .navigationBarTitleDisplayMode(.inline)
            .onDisappear {
                saveTask?.cancel()
                saveTask = nil
                saving = false
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(OrbitL10n.tr("Cancel")) { dismiss() }
                        .foregroundStyle(palette.fgSecondary)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(OrbitL10n.tr("Save")) { saveAgent() }
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.primary)
                        .disabled(!canSave)
                }
            }
        }
    }

    private func fieldRow(label: String, placeholder: String, text: Binding<String>, isMono: Bool) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            Text(label)
                .font(OrbitTypography.meta(.medium))
                .foregroundStyle(palette.fgSecondary)
            TextField(placeholder, text: text)
                .font(isMono ? OrbitTypography.code(.regular) : OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgPrimary)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .frame(minHeight: 30)
        }
    }

    @MainActor
    private func saveAgent() {
        guard canSave else { return }
        saving = true
        formError = nil
        let args = argsText.split(whereSeparator: \.isWhitespace).map(String.init)
        let spec = FfiAcpAgentSpec(
            id: agentId.trimmingCharacters(in: .whitespacesAndNewlines),
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            description: "",
            command: command.trimmingCharacters(in: .whitespacesAndNewlines),
            args: args,
            env: [:],
            installHint: nil,
            homepage: nil,
            version: nil,
            source: .custom,
            enabled: true
        )
        saveTask?.cancel()
        saveTask = Task { @MainActor in
            let outcome = await store.runScopedCoreRpc(hostId: hostId) { core, hid in
                try core.upsertCustomAcpAgent(hostId: hid, spec: spec)
            }
            guard !Task.isCancelled else { return }
            saving = false
            saveTask = nil
            switch outcome {
            case let .success(updated):
                OrbitHaptics.trigger(.success)
                onSaved(updated)
                store.showToast(OrbitL10n.tr("Custom ACP agent saved"))
                dismiss()
            case .stale:
                formError = OrbitL10n.tr("Host unavailable before saving. Please verify and try again.")
                OrbitHaptics.trigger(.warning)
            case let .failure(msg):
                formError = msg
                OrbitHaptics.trigger(.warning)
            }
        }
    }
}
