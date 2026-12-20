import AppKit
import Foundation
import SwiftUI

// MARK: - 3. OrbitMacSettingsProvidersAndRuntimesView

public struct OrbitMacSettingsProvidersAndRuntimesView: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String?
    var highlightedSettingId: String? = nil
    var jumpNonce: UInt64 = 0
    var requestedSubTab: OrbitSettingsSubTabTarget? = nil

    private enum SubTab: String, CaseIterable, Identifiable {
        case cliHarnesses
        case acpAndProfiles
        case runtimeConfig
        case personalRouter

        var id: String { rawValue }
        var title: String {
            switch self {
            case .cliHarnesses: return OrbitL10n.tr("CLI Harnesses")
            case .acpAndProfiles: return OrbitL10n.tr("Agent Harnesses & Profiles")
            case .runtimeConfig: return OrbitL10n.tr("Runtime")
            case .personalRouter: return OrbitL10n.tr("Personal Router")
            }
        }
    }

    @Environment(\.orbitPalette) private var palette
    @Environment(\.orbitSettingsIsVisible) private var isSettingsVisible
    private let l10n = OrbitLocalizationState.shared

    @State private var activeTab: SubTab = .cliHarnesses
    @State private var harnesses: [WireCliHarnessStatus] = []
    @State private var showUninstalledHarnesses: Bool = false
    @State private var showUninstalledAcp: Bool = false
    @State private var isLoadingRouter: Bool = false
    @State private var isUpdatingHarnesses: Bool = false
    @State private var updatingHarnessId: String?
    @State private var isRefreshingModels: Bool = false
    @State private var updateReport: WireCliHarnessUpdateReport?
    @State private var acpProbeResultById: [String: FfiAcpProbeResult] = [:]
    @State private var probingAcpId: String?

    // Profiles CRUD
    @State private var isProfileSheetPresented: Bool = false
    @State private var editingProfile: OrbitMacAgentProfileSummary?
    @State private var deleteTargetProfile: OrbitMacAgentProfileSummary?
    @State private var fullProfilesById: [String: OrbitWireAgentProfile] = [:]
    @State private var isHydratingProfiles: Bool = false

    // Runtime / Orchestration Config
    @State private var runtimeConfig = WireOrchestrationConfig()
    @State private var hasHydratedRuntimeConfig: Bool = false
    @State private var isHydratingRuntime: Bool = false
    @State private var runtimeHydrationError: String? = nil
    @State private var isSavingRuntime: Bool = false

    // Personal Router
    @State private var fleetRouterHosts: [RouterHostCapabilities] = []
    @State private var primarySelection: FfiPrimaryRouterSelection?
    @State private var routerSnapshot: RouterStatusSnapshot?
    @State private var routerDraftEnabled: Bool = false
    @State private var routerDraftProvider: ProviderKind = .acp
    @State private var routerDraftAcpId: String = "hermes"
    @State private var routerDraftModel: String = ""
    @State private var routerDraftEffort: ReasoningEffort? = nil
    @State private var routerDraftScope: RouterScope = .globalFleet
    @State private var routerDraftPreReview: RouterPreReviewMode = .mediumRiskOnly
    @State private var routerDraftShareHermesMemory: Bool = true
    @State private var routerDraftSoulPrompt: String = ""
    @State private var routerDraftWebhookUrl: String = ""
    @State private var routerDraftWebhookSecret: String = ""
    @State private var routerClearWebhookSecret: Bool = false
    @State private var isSavingRouter: Bool = false
    @State private var bridgeBundle: OrbitWireHermesBridgeBundle?

    @State private var errorMessage: String?

    public init(
        store: OrbitMacAppStore,
        hostId: String?,
        highlightedSettingId: String? = nil,
        jumpNonce: UInt64 = 0,
        requestedSubTab: OrbitSettingsSubTabTarget? = nil
    ) {
        self.store = store
        self.hostId = hostId
        self.highlightedSettingId = highlightedSettingId
        self.jumpNonce = jumpNonce
        self.requestedSubTab = requestedSubTab
    }

    private var resolvedHostId: String? {
        OrbitSettingsHostScope.resolveHostId(explicit: hostId, store: store)
    }

    private func isCurrentHost(_ capturedHostId: String?) -> Bool {
        OrbitSettingsHostScope.isActiveHost(capturedHostId, resolvedHostId: resolvedHostId, store: store)
    }

    private var hostDetail: FfiHostDetail? {
        guard let hid = resolvedHostId else { return nil }
        return store.fleet.detail(forHostId: hid)
    }

    private var cachedHarnessesJson: String {
        store.cliHarnessesJson(forHostId: resolvedHostId)
    }

    public var body: some View {
        let _ = l10n.revision

        Group {
            if let hid = resolvedHostId {
                VStack(spacing: 0) {
                    HStack(spacing: 12) {
                        Picker("", selection: $activeTab) {
                            ForEach(SubTab.allCases) { tab in
                                Text(tab.title).tag(tab)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(maxWidth: 480)
                        Spacer()
                        if isLoadingRouter || isHydratingRuntime || isHydratingProfiles || isUpdatingHarnesses || isRefreshingModels || isSavingRouter || isSavingRuntime {
                            ProgressView().controlSize(.small)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .background(.bar)

                    OrbitMacHairline()

                    if let errorMessage {
                        OrbitSettingsFeedbackBanner(
                            message: errorMessage,
                            tone: .danger,
                            onRetry: { Task { @MainActor in await reloadAllFromHost(hostId: hid) } },
                            onDismiss: { self.errorMessage = nil }
                        )
                        .padding(.horizontal, 20)
                        .padding(.top, 12)
                    }

                    OrbitSettingsScrollContainer(highlightedSettingId: highlightedSettingId, jumpNonce: jumpNonce) {
                        Form {
                            switch activeTab {
                            case .cliHarnesses:
                                OrbitCliHarnessesSectionContent(
                                    harnesses: harnesses,
                                    cachedHarnessesJson: cachedHarnessesJson,
                                    hostDetail: hostDetail,
                                    isUpdatingHarnesses: isUpdatingHarnesses,
                                    updatingHarnessId: updatingHarnessId,
                                    isRefreshingModels: isRefreshingModels,
                                    showUninstalledHarnesses: $showUninstalledHarnesses,
                                    updateReport: $updateReport,
                                    highlightedSettingId: highlightedSettingId,
                                    onUpdateHarnesses: { ids in
                                        Task { @MainActor in await updateHarnesses(hostId: hid, harnessIds: ids) }
                                    },
                                    onRefreshModels: {
                                        Task { @MainActor in await refreshModelsNow(hostId: hid) }
                                    },
                                    onCopyInstallHint: { hint in
                                        OrbitSettingsPasteboard.copy(hint)
                                        store.showToast(OrbitL10n.tr("Copied install command"), style: .info)
                                    }
                                )
                            case .acpAndProfiles:
                                acpAndProfilesSections(hostId: hid)
                            case .runtimeConfig:
                                OrbitRuntimeConfigSectionContent(
                                    hasHydratedRuntimeConfig: hasHydratedRuntimeConfig,
                                    isHydratingRuntime: isHydratingRuntime,
                                    runtimeHydrationError: runtimeHydrationError,
                                    runtimeConfig: $runtimeConfig,
                                    isSavingRuntime: isSavingRuntime,
                                    highlightedSettingId: highlightedSettingId,
                                    onRetryHydrateRuntime: {
                                        Task { @MainActor in await hydrateRuntimeAndProfiles(hostId: hid) }
                                    },
                                    onSaveRuntimeConfig: {
                                        Task { @MainActor in await saveRuntimeConfig(hostId: hid) }
                                    }
                                )
                            case .personalRouter:
                                OrbitPersonalRouterSectionContent(
                                    currentPrimaryHostId: store.sidebarPrefs.primaryRouterHostId ?? primarySelection?.hostId,
                                    fleetRouterHosts: fleetRouterHosts,
                                    routerSnapshot: routerSnapshot,
                                    isSavingRouter: isSavingRouter,
                                    routerDraftEnabled: $routerDraftEnabled,
                                    routerDraftProvider: $routerDraftProvider,
                                    routerDraftAcpId: $routerDraftAcpId,
                                    routerDraftModel: $routerDraftModel,
                                    routerDraftEffort: $routerDraftEffort,
                                    routerDraftScope: $routerDraftScope,
                                    routerDraftPreReview: $routerDraftPreReview,
                                    routerDraftShareHermesMemory: $routerDraftShareHermesMemory,
                                    routerDraftSoulPrompt: $routerDraftSoulPrompt,
                                    routerDraftWebhookUrl: $routerDraftWebhookUrl,
                                    routerDraftWebhookSecret: $routerDraftWebhookSecret,
                                    routerClearWebhookSecret: $routerClearWebhookSecret,
                                    highlightedSettingId: highlightedSettingId,
                                    onSetPrimaryRouterHost: { cap in
                                        Task { @MainActor in await setPrimaryRouterHost(cap) }
                                    },
                                    onExportBridgeConfig: {
                                        Task { @MainActor in await exportBridgeConfig(hostId: hid) }
                                    },
                                    onSaveRouterConfig: { activate in
                                        Task { @MainActor in await saveRouterConfig(hostId: hid, activate: activate) }
                                    }
                                )
                            }
                        }
                        .formStyle(.grouped)
                    }
                }
                .onAppear {
                    applyRequestedSubTabIfNeeded()
                    decodeHarnessesJson(cachedHarnessesJson)
                }
                .onChange(of: requestedSubTab) { _, _ in
                    applyRequestedSubTabIfNeeded()
                }
                .onChange(of: jumpNonce) { _, _ in
                    applyRequestedSubTabIfNeeded()
                }
                .onChange(of: cachedHarnessesJson) { _, nextJson in
                    decodeHarnessesJson(nextJson)
                }
                .onChange(of: hostDetail != nil) { _, hasDetail in
                    if hasDetail && (!hasHydratedRuntimeConfig || fullProfilesById.isEmpty) {
                        Task { @MainActor in await hydrateRuntimeAndProfiles(hostId: hid) }
                    }
                }
                .task(id: "\(isSettingsVisible)::\(hid)") {
                    guard isSettingsVisible else { return }
                    await loadRouterData(hostId: hid)
                }
            } else {
                OrbitSettingsEmptyHostPlaceholder(
                    title: OrbitL10n.tr("No Host Selected"),
                    subtitle: OrbitL10n.tr("Connect a host to manage CLI harnesses, custom agents, profiles, and Personal Router.")
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: $isProfileSheetPresented) {
            if let hid = resolvedHostId {
                let existingFull = editingProfile.flatMap { fullProfilesById[fullProfileKey(hostId: hid, profileId: $0.profileId)] }
                OrbitAgentProfileEditorSheet(
                    existing: editingProfile,
                    existingFull: existingFull,
                    catalogs: hostDetail?.providerCatalogs ?? [],
                    isHydratingFull: isHydratingProfiles,
                    onRetryHydrate: {
                        Task { @MainActor in await hydrateRuntimeAndProfiles(hostId: hid) }
                    }
                ) { wireProfile in
                    try await saveProfile(hostId: hid, profile: wireProfile)
                    isProfileSheetPresented = false
                } onCancel: {
                    isProfileSheetPresented = false
                }
            }
        }
        .sheet(isPresented: Binding(
            get: { bridgeBundle != nil },
            set: { if !$0 { bridgeBundle = nil } }
        )) {
            if let bundle = bridgeBundle {
                OrbitHermesBridgeExportSheet(bundle: bundle) { bridgeBundle = nil }
            }
        }
        .confirmationDialog(
            OrbitL10n.tr("Delete Agent Profile?"),
            isPresented: Binding(
                get: { deleteTargetProfile != nil },
                set: { if !$0 { deleteTargetProfile = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let profile = deleteTargetProfile, let hid = resolvedHostId {
                Button(OrbitL10n.tr("Delete Profile"), role: .destructive) {
                    Task { @MainActor in await deleteProfile(hostId: hid, profile: profile) }
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {
                deleteTargetProfile = nil
            }
        }
    }

    private func applyRequestedSubTabIfNeeded() {
        guard let requestedSubTab else { return }
        switch requestedSubTab {
        case .cliHarnesses: activeTab = .cliHarnesses
        case .acpAndProfiles: activeTab = .acpAndProfiles
        case .runtimeConfig: activeTab = .runtimeConfig
        case .personalRouter: activeTab = .personalRouter
        default: break
        }
    }

    // MARK: Tab 2 — ACP Agents & Profiles

    @ViewBuilder
    private func acpAndProfilesSections(hostId: String) -> some View {
        Section {
            let profiles = store.composerParity.profilesByHost[hostId] ?? []
            HStack {
                Text(OrbitL10n.tr("Reusable agent templates with model, mode, MCP policy, and routing guidance."))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    editingProfile = nil
                    isProfileSheetPresented = true
                } label: {
                    Label(OrbitL10n.tr("New Profile"), systemImage: "plus")
                }
                .controlSize(.small)
            }

            if profiles.isEmpty {
                Text(OrbitL10n.tr("No custom Agent Profiles on this host yet."))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(profiles) { profile in
                    HStack(spacing: 10) {
                        if let kind = profile.providerKind {
                            OrbitProviderIcon(provider: kind, size: 16)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(profile.name)
                                    .font(.system(size: 13, weight: .semibold))
                                OrbitSettingsStatusBadge(text: OrbitSettingsProviderCatalog.providerLabel(profile.provider))
                                if let model = profile.model, !model.isEmpty {
                                    OrbitSettingsStatusBadge(text: model, tone: .info)
                                }
                                OrbitSettingsStatusBadge(text: profile.mode)
                            }
                            if !profile.whenToUse.isEmpty {
                                Text(profile.whenToUse)
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                        Spacer()
                        Button(OrbitL10n.tr("Edit")) {
                            editingProfile = profile
                            if fullProfilesById[fullProfileKey(hostId: hostId, profileId: profile.profileId)] == nil {
                                Task { @MainActor in
                                    await hydrateRuntimeAndProfiles(hostId: hostId)
                                }
                            }
                            isProfileSheetPresented = true
                        }
                        .controlSize(.small)
                        Button(role: .destructive) {
                            deleteTargetProfile = profile
                        } label: {
                            Image(systemName: "trash")
                        }
                        .controlSize(.small)
                    }
                    .padding(.vertical, 2)
                }
            }
        } header: {
            Text(OrbitL10n.tr("Agent Profiles"))
        }
        .orbitSettingsScrollAnchor("settings.agentProfiles", highlightedId: highlightedSettingId)

        Section {
            let acpAgents = (hostDetail?.acpAgents ?? []).filter { showUninstalledAcp || $0.installed }
            if acpAgents.isEmpty {
                Text(OrbitL10n.tr("No installed custom agents found on this host."))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(acpAgents, id: \.spec.id) { item in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(item.spec.name)
                                    .font(.system(size: 13, weight: .medium))
                                if let ver = item.spec.version, !ver.isEmpty {
                                    OrbitSettingsStatusBadge(text: ver)
                                }
                                OrbitSettingsStatusBadge(
                                    text: item.installed ? OrbitL10n.tr("Ready") : OrbitL10n.tr("Not Installed"),
                                    tone: item.installed ? .success : .neutral
                                )
                                if !item.availableModels.isEmpty {
                                    OrbitSettingsStatusBadge(
                                        text: OrbitL10n.fmt("%d models", item.availableModels.count),
                                        tone: .info
                                    )
                                }
                            }
                            if let resolved = item.resolvedPath, !resolved.isEmpty {
                                Text(resolved)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            if let probe = acpProbeResultById[item.spec.id] {
                                Text(
                                    probe.ok
                                        ? OrbitL10n.fmt("Probe OK (%d ms)", Int(probe.latencyMs))
                                        : (probe.error ?? OrbitL10n.tr("Probe failed"))
                                )
                                .font(.system(size: 11))
                                .foregroundStyle(probe.ok ? palette.direct : palette.danger)
                            }
                        }
                        Spacer()
                        if item.installed {
                            Button {
                                Task { @MainActor in await probeAcpAgent(hostId: hostId, agentId: item.spec.id) }
                            } label: {
                                if probingAcpId == item.spec.id {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Text(OrbitL10n.tr("Test"))
                                }
                            }
                            .controlSize(.small)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        } header: {
            HStack {
                Text(OrbitL10n.tr("Custom Agents"))
                Spacer()
                Toggle(OrbitL10n.tr("Show unavailable"), isOn: $showUninstalledAcp)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12))
            }
        }
    }

    // MARK: Async Actions (Deduplicated — Root Hydrates HostDetail & cliHarnessesJsonByHost)

    private func fullProfileKey(hostId: String, profileId: String) -> String {
        "\(hostId)::\(profileId)"
    }

    private func decodeHarnessesJson(_ raw: String) {
        guard !raw.isEmpty, let data = raw.data(using: .utf8) else {
            harnesses = []
            return
        }
        if let decoded = try? JSONDecoder().decode([WireCliHarnessStatus].self, from: data) {
            harnesses = decoded
        }
    }

    private func reloadAllFromHost(hostId: String) async {
        let capturedHostId = hostId
        await store.refreshSettingsAndAutomations(for: .providers, hostId: capturedHostId)
        guard isCurrentHost(capturedHostId) else { return }
        decodeHarnessesJson(store.cliHarnessesJson(forHostId: capturedHostId))
        await loadRouterData(hostId: capturedHostId)
    }

    private func hydrateRuntimeAndProfiles(hostId: String) async {
        let capturedHostId = hostId
        guard let desktop = store.session?.desktop else {
            if isCurrentHost(capturedHostId) {
                runtimeHydrationError = OrbitL10n.tr("Orbit Core desktop bridge is not ready yet.")
            }
            return
        }

        isHydratingRuntime = true
        isHydratingProfiles = true
        runtimeHydrationError = nil
        defer {
            if isCurrentHost(capturedHostId) {
                isHydratingRuntime = false
                isHydratingProfiles = false
            }
        }

        await withTaskGroup(of: Void.self) { group in
            group.addTask { @MainActor in
                do {
                    let decoded = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                        let raw = try desktop.getOrchestrationConfigJson(hostId: capturedHostId)
                        guard let data = raw.data(using: .utf8) else {
                            throw CocoaError(.coderInvalidValue)
                        }
                        return try JSONDecoder().decode(WireOrchestrationConfig.self, from: data)
                    }
                    guard !Task.isCancelled, self.isCurrentHost(capturedHostId) else { return }
                    self.runtimeConfig = decoded
                    self.hasHydratedRuntimeConfig = true
                    self.runtimeHydrationError = nil
                } catch is CancellationError {
                    return
                } catch {
                    guard !Task.isCancelled, self.isCurrentHost(capturedHostId) else { return }
                    self.runtimeHydrationError = error.localizedDescription
                    self.errorMessage = error.localizedDescription
                }
            }
            group.addTask { @MainActor in
                do {
                    let decodedProfiles = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                        let raw = try desktop.listProfilesJson(hostId: capturedHostId)
                        guard let data = raw.data(using: .utf8) else {
                            throw CocoaError(.coderInvalidValue)
                        }
                        return try JSONDecoder().decode([OrbitWireAgentProfile].self, from: data)
                    }
                    guard !Task.isCancelled, self.isCurrentHost(capturedHostId) else { return }
                    let prefix = "\(capturedHostId)::"
                    self.fullProfilesById = self.fullProfilesById.filter { !$0.key.hasPrefix(prefix) }
                    for profile in decodedProfiles {
                        self.fullProfilesById[self.fullProfileKey(hostId: capturedHostId, profileId: profile.profile_id)] = profile
                    }
                    let summaries = decodedProfiles.map { profile in
                        OrbitMacAgentProfileSummary(
                            profileId: profile.profile_id,
                            name: profile.name,
                            provider: profile.provider,
                            acpAgentId: profile.acp_agent_id,
                            model: profile.model,
                            effort: profile.effort,
                            fastMode: profile.fast_mode,
                            mode: profile.mode,
                            whenToUse: profile.when_to_use
                        )
                    }
                    self.store.registerHostProfiles(summaries, forHostId: capturedHostId)
                } catch is CancellationError {
                    return
                } catch {
                    guard !Task.isCancelled, self.isCurrentHost(capturedHostId) else { return }
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func loadRouterData(hostId: String) async {
        let capturedHostId = hostId
        guard let core = store.session?.core else { return }
        isLoadingRouter = true
        errorMessage = nil
        hasHydratedRuntimeConfig = false
        runtimeConfig = WireOrchestrationConfig()
        defer {
            if isCurrentHost(capturedHostId) {
                isLoadingRouter = false
            }
        }

        await withTaskGroup(of: Void.self) { group in
            group.addTask { @MainActor in
                await self.hydrateRuntimeAndProfiles(hostId: capturedHostId)
            }
            group.addTask { @MainActor in
                do {
                    let hosts = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                        try core.discoverFleetRouterHosts()
                    }
                    guard self.isCurrentHost(capturedHostId) else { return }
                    self.fleetRouterHosts = hosts
                } catch {}
                let sel = await OrbitCoreExecutor.shared.run(lane: .utility) {
                    core.getPrimaryRouterSelection()
                }
                guard self.isCurrentHost(capturedHostId) else { return }
                self.primarySelection = sel
                if let sel, self.store.sidebarPrefs.primaryRouterHostId == nil {
                    self.store.sidebarPrefs.primaryRouterHostId = sel.hostId
                }
            }
            group.addTask { @MainActor in
                do {
                    let status = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                        try core.getRouterConfig(hostId: capturedHostId)
                    }
                    guard self.isCurrentHost(capturedHostId) else { return }
                    self.applyRouterSnapshot(status)
                } catch {}
            }
        }
    }

    private func applyRouterSnapshot(_ snap: RouterStatusSnapshot) {
        routerSnapshot = snap
        routerDraftEnabled = snap.config.enabled
        routerDraftProvider = snap.config.provider
        routerDraftAcpId = snap.config.acpAgentId ?? "hermes"
        routerDraftModel = snap.config.model ?? ""
        routerDraftEffort = snap.config.effort
        routerDraftScope = snap.config.scope
        routerDraftPreReview = snap.config.preReviewMode
        routerDraftShareHermesMemory = snap.config.shareHostHermesMemory
        routerDraftSoulPrompt = snap.config.soulPromptOverride ?? ""
        routerDraftWebhookUrl = snap.config.externalWebhookUrl ?? ""
        routerDraftWebhookSecret = ""
        routerClearWebhookSecret = false
    }

    private func updateHarnesses(hostId: String, harnessIds: [String]) async {
        let capturedHostId = hostId
        guard let core = store.session?.core else { return }
        isUpdatingHarnesses = true
        updatingHarnessId = harnessIds.count == 1 ? harnessIds.first : nil
        defer {
            if isCurrentHost(capturedHostId) {
                isUpdatingHarnesses = false
                updatingHarnessId = nil
            }
        }
        do {
            let encodedIds = try JSONEncoder().encode(harnessIds)
            let idsJson = String(data: encodedIds, encoding: .utf8) ?? "[]"
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.updateCliHarnessesJson(
                    hostId: capturedHostId,
                    harnessIdsJson: idsJson,
                    includeAcp: true,
                    refreshModels: true
                )
            }
            guard isCurrentHost(capturedHostId) else { return }
            if let data = raw.data(using: .utf8) {
                updateReport = try JSONDecoder().decode(WireCliHarnessUpdateReport.self, from: data)
            }
            await reloadAllFromHost(hostId: capturedHostId)
            guard isCurrentHost(capturedHostId) else { return }
            store.showToast(OrbitL10n.tr("CLI harness update finished"), style: .success)
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func refreshModelsNow(hostId: String) async {
        let capturedHostId = hostId
        guard let core = store.session?.core else { return }
        isRefreshingModels = true
        defer {
            if isCurrentHost(capturedHostId) {
                isRefreshingModels = false
            }
        }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.refreshProviderModelsNowJson(hostId: capturedHostId, forceRefresh: true)
            }
            await store.fleet.refreshHostDetail(hostId: capturedHostId, core: core)
            guard isCurrentHost(capturedHostId) else { return }
            store.showToast(OrbitL10n.tr("Refreshed provider model catalogs"), style: .success)
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func probeAcpAgent(hostId: String, agentId: String) async {
        let capturedHostId = hostId
        guard let core = store.session?.core else { return }
        probingAcpId = agentId
        defer {
            if isCurrentHost(capturedHostId) {
                probingAcpId = nil
            }
        }
        do {
            let result = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.testAcpAgent(hostId: capturedHostId, agentId: agentId, cwd: nil)
            }
            guard isCurrentHost(capturedHostId) else { return }
            acpProbeResultById[agentId] = result
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func saveProfile(hostId: String, profile: OrbitWireAgentProfile) async throws {
        let capturedHostId = hostId
        guard let desktop = store.session?.desktop else { return }
        var resolvedProfile = profile
        if resolvedProfile.profile_id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let shortHex = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8).lowercased()
            resolvedProfile.profile_id = "prof_\(shortHex)"
        }
        let encoded = try JSONEncoder().encode(resolvedProfile)
        guard let json = String(data: encoded, encoding: .utf8) else { return }
        try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
            try desktop.upsertProfileJson(hostId: capturedHostId, profileJson: json)
        }
        var current = store.composerParity.profilesByHost[capturedHostId] ?? []
        let summary = OrbitMacAgentProfileSummary(
            profileId: resolvedProfile.profile_id,
            name: resolvedProfile.name,
            provider: resolvedProfile.provider,
            acpAgentId: resolvedProfile.acp_agent_id,
            model: resolvedProfile.model,
            effort: resolvedProfile.effort,
            fastMode: resolvedProfile.fast_mode,
            mode: resolvedProfile.mode,
            whenToUse: resolvedProfile.when_to_use
        )
        if let idx = current.firstIndex(where: { $0.profileId == summary.profileId }) {
            current[idx] = summary
        } else {
            current.append(summary)
        }
        store.registerHostProfiles(current, forHostId: capturedHostId)
        guard isCurrentHost(capturedHostId) else { return }
        fullProfilesById[fullProfileKey(hostId: capturedHostId, profileId: resolvedProfile.profile_id)] = resolvedProfile
        store.showToast(OrbitL10n.tr("Saved agent profile"), style: .success)
    }

    private func deleteProfile(hostId: String, profile: OrbitMacAgentProfileSummary) async {
        let capturedHostId = hostId
        guard let desktop = store.session?.desktop else { return }
        defer {
            if isCurrentHost(capturedHostId) {
                deleteTargetProfile = nil
            }
        }
        do {
            try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.deleteProfile(hostId: capturedHostId, profileId: profile.profileId)
            }
            var current = store.composerParity.profilesByHost[capturedHostId] ?? []
            current.removeAll { $0.profileId == profile.profileId }
            store.registerHostProfiles(current, forHostId: capturedHostId)
            guard isCurrentHost(capturedHostId) else { return }
            fullProfilesById.removeValue(forKey: fullProfileKey(hostId: capturedHostId, profileId: profile.profileId))
            store.showToast(OrbitL10n.tr("Deleted agent profile"), style: .info)
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func saveRuntimeConfig(hostId: String) async {
        let capturedHostId = hostId
        guard hasHydratedRuntimeConfig else {
            let msg = OrbitL10n.tr("Cannot save host runtime settings before the host's current configuration is hydrated.")
            errorMessage = msg
            store.showToast(msg, style: .warning)
            return
        }
        guard let desktop = store.session?.desktop else { return }
        isSavingRuntime = true
        defer {
            if isCurrentHost(capturedHostId) {
                isSavingRuntime = false
            }
        }
        let snapshot = runtimeConfig
        do {
            let encoded = try JSONEncoder().encode(snapshot)
            guard let json = String(data: encoded, encoding: .utf8) else { return }
            try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.updateOrchestrationConfigJson(hostId: capturedHostId, configJson: json)
            }
            guard isCurrentHost(capturedHostId) else { return }
            store.showToast(OrbitL10n.tr("Saved host runtime settings"), style: .success)
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func setPrimaryRouterHost(_ cap: RouterHostCapabilities) async {
        let capturedHostId = resolvedHostId
        guard let core = store.session?.core else { return }
        let selection = FfiPrimaryRouterSelection(
            hostId: cap.hostId,
            agentId: cap.activeRouterAgentId,
            updatedAtMs: UInt64(Date().timeIntervalSince1970 * 1000.0)
        )
        do {
            let saved = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.setPrimaryRouterSelection(selection: selection)
            }
            store.sidebarPrefs.primaryRouterHostId = cap.hostId
            guard isCurrentHost(capturedHostId) else { return }
            primarySelection = saved ?? selection
            store.showToast(OrbitL10n.fmt("Primary Router set to %@", cap.hostName), style: .success)
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func saveRouterConfig(hostId: String, activate: Bool) async {
        let capturedHostId = hostId
        guard let core = store.session?.core else { return }
        isSavingRouter = true
        defer {
            if isCurrentHost(capturedHostId) {
                isSavingRouter = false
            }
        }
        let cleanModel = routerDraftModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSoul = routerDraftSoulPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanWebhook = routerDraftWebhookUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSecret = routerDraftWebhookSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAcp = routerDraftAcpId.trimmingCharacters(in: .whitespacesAndNewlines)

        let secretPayload: String? = {
            if !cleanSecret.isEmpty { return cleanSecret }
            if routerClearWebhookSecret { return "" }
            return nil
        }()
        let nextHasSecret = routerClearWebhookSecret
            ? !cleanSecret.isEmpty
            : ((routerSnapshot?.config.hasExternalWebhookSecret ?? false) || !cleanSecret.isEmpty)

        let config = PersonalRouterConfig(
            enabled: activate ? true : routerDraftEnabled,
            routerAgentId: routerSnapshot?.config.routerAgentId,
            provider: routerDraftProvider,
            acpAgentId: routerDraftProvider == .acp ? (cleanAcp.isEmpty ? "hermes" : cleanAcp) : nil,
            model: cleanModel.isEmpty ? nil : cleanModel,
            effort: routerDraftEffort,
            cwd: routerSnapshot?.config.cwd,
            scope: routerDraftScope,
            preReviewMode: routerDraftPreReview,
            shareHostHermesMemory: routerDraftShareHermesMemory,
            soulPromptOverride: cleanSoul.isEmpty ? nil : cleanSoul,
            externalWebhookUrl: cleanWebhook.isEmpty ? nil : cleanWebhook,
            hasExternalWebhookSecret: nextHasSecret
        )
        do {
            let updated = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.updateRouterConfig(
                    hostId: capturedHostId,
                    config: config,
                    externalWebhookSecret: secretPayload,
                    activate: activate
                )
            }
            if activate {
                let selection = FfiPrimaryRouterSelection(
                    hostId: capturedHostId,
                    agentId: updated.config.routerAgentId,
                    updatedAtMs: UInt64(Date().timeIntervalSince1970 * 1000.0)
                )
                let savedSelection = try? await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.setPrimaryRouterSelection(selection: selection)
                }
                store.sidebarPrefs.primaryRouterHostId = capturedHostId
                if isCurrentHost(capturedHostId) {
                    primarySelection = savedSelection ?? selection
                }
            }
            guard isCurrentHost(capturedHostId) else { return }
            applyRouterSnapshot(updated)
            store.showToast(
                activate ? OrbitL10n.tr("Personal Router activated") : OrbitL10n.tr("Saved Personal Router config"),
                style: .success
            )
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func exportBridgeConfig(hostId: String) async {
        let capturedHostId = hostId
        guard let desktop = store.session?.desktop else { return }
        do {
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.exportHermesBridgeConfigJson(hostId: capturedHostId)
            }
            guard isCurrentHost(capturedHostId), let data = raw.data(using: .utf8) else { return }
            bridgeBundle = try JSONDecoder().decode(OrbitWireHermesBridgeBundle.self, from: data)
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }
}
