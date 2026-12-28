import SwiftUI
import UIKit

// MARK: - Settings Root (Full-Screen Single-Stack 4-Group Hierarchy)

struct SettingsAndQuotasSheet: View {
    @ObservedObject var store: OrbitIosStore
    @Binding var appearanceRaw: String

    @Environment(\.dismiss) private var dismiss
    @Environment(\.orbitPalette) private var palette

    @State private var navPath: [OrbitIosSettingsDestination] = []
    @State private var searchQuery: String = ""
    @State private var targetHostId: String = ""
    @State private var rootScopeEpoch: UInt64 = 0
    @State private var pushSnapshotsByHost: [String: FfiPushDevicesSnapshot] = [:]
    @State private var showResetVaultConfirmation: Bool = false

    private var resolvedHostId: String {
        let trimmed = targetHostId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, store.hosts.contains(where: { $0.hostId == trimmed }) {
            return trimmed
        }
        if let selected = store.selectedHostId?.trimmingCharacters(in: .whitespacesAndNewlines), !selected.isEmpty {
            return selected
        }
        return store.hosts.first?.hostId ?? ""
    }

    private var selectedAppearance: OrbitAppearanceMode {
        OrbitAppearanceMode.fromStorage(appearanceRaw)
    }

    private var searchHits: [OrbitSettingsSearchHit] {
        OrbitIosSettingsSearchCatalog.search(query: searchQuery, hasHost: !store.hosts.isEmpty)
    }

    private var appVersionLabel: String {
        let short = store.appShortVersion
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "v\(short) (\(build))"
    }

    private var languageSummary: String {
        switch store.preferredLanguageCode {
        case "en": return "English"
        case "zh-Hans": return "简体中文"
        case "ja": return "日本語"
        default: return OrbitL10n.tr("System")
        }
    }

    private var notificationsSummary: String {
        let target = resolvedHostId
        if target.isEmpty {
            return store.liveActivitiesEnabled ? OrbitL10n.tr("Enabled") : OrbitL10n.tr("Off")
        }
        if let prefs = pushSnapshotsByHost[target]?.preferences {
            return prefs.enabled ? OrbitL10n.tr("Enabled") : OrbitL10n.tr("Off")
        }
        return OrbitL10n.tr("Alerts & Live Activity")
    }

    private var cloudSyncSummary: String {
        guard let st = store.cloudSyncStatus else {
            return OrbitL10n.tr("Not Connected")
        }
        switch st.state {
        case .signedOut: return OrbitL10n.tr("Not Connected")
        case .locked: return OrbitL10n.tr("Locked")
        case .syncing: return OrbitL10n.tr("Syncing…")
        case .error: return OrbitL10n.tr("Auth Expired")
        case .ready:
            if let login = st.accountLogin, !login.isEmpty {
                return (st.authProvider == "github" && !login.contains("@")) ? "@\(login)" : login
            }
            return OrbitL10n.tr("Synced")
        }
    }

    private var rootPushScopeKey: String {
        "\(resolvedHostId)::\(rootScopeEpoch)"
    }

    var body: some View {
        NavigationStack(path: $navPath) {
            List {
                if !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    searchResultsSection
                } else {
                    if store.hosts.count > 1 {
                        Section {
                            OrbitSettingsHostScopeBar(
                                hosts: store.hosts,
                                selectedHostId: resolvedHostId,
                                showsHeader: false
                            ) { nextHost in
                                targetHostId = nextHost
                                rootScopeEpoch &+= 1
                            }
                            .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                        } header: {
                            listSectionHeader(OrbitL10n.tr("Target Host"))
                        }
                    }

                    preferencesGroup
                    fleetSyncGroup
                    agentsSafetyGroup
                    contextExtensionsGroup

                    if store.core == nil {
                        vaultRecoverySection
                    }

                    footerSummary
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(palette.groupedCanvas.ignoresSafeArea())
            .environment(\.defaultMinListRowHeight, OrbitSpacing.hitTarget)
            .orbitSoftScrollEdgeEffect()
            .refreshable {
                let hostId = resolvedHostId
                await OrbitSettingsRefreshHelper.settle {
                    store.reloadFleet()
                    store.refreshCloudSyncStatus()
                    guard !hostId.isEmpty else { return }
                    store.reloadHostDetail(hostId)
                    if hostId == store.selectedHostId {
                        store.refreshQuotas()
                    } else {
                        _ = await store.runScopedCoreRpc(hostId: hostId) { core, hid in
                            core.refreshQuotas(hostId: hid)
                        }
                    }
                    await loadScopedPushSnapshot(for: hostId)
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(OrbitL10n.tr("Settings"))
            .navigationBarTitleDisplayMode(.inline)
            .searchable(
                text: $searchQuery,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: Text(OrbitL10n.tr("Search settings"))
            )
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(palette.fgPrimary)
                    }
                    .accessibilityLabel(OrbitL10n.tr("Close"))
                }
            }
            .navigationDestination(for: OrbitIosSettingsDestination.self) { dest in
                destinationView(for: dest)
                    .environment(\.orbitPalette, palette)
            }
            .confirmationDialog(
                OrbitL10n.tr("Reset Local Store"),
                isPresented: $showResetVaultConfirmation,
                titleVisibility: .visible
            ) {
                Button(OrbitL10n.tr("Reset Local Store"), role: .destructive) {
                    OrbitHaptics.trigger(.warning)
                    pushSnapshotsByHost = [:]
                    store.resetLocalVaultAndReinitialize()
                }
                Button(OrbitL10n.tr("Cancel"), role: .cancel) {}
            } message: {
                Text(OrbitL10n.tr("This resets the local Orbit store and removes locally cached data on this device."))
            }
        }
        .overlay(alignment: .top) {
            OrbitFullScreenToastOverlay(store: store)
                .environment(\.orbitPalette, palette)
        }
        .onAppear {
            // Migrate any legacy appearance storage (`graphite` / `oled`) strictly into 3 modes (H-58)
            let normalizedAppearance = OrbitAppearanceMode.fromStorage(appearanceRaw).rawValue
            if appearanceRaw != normalizedAppearance {
                appearanceRaw = normalizedAppearance
            }
            if targetHostId.isEmpty {
                targetHostId = store.selectedHostId ?? store.hosts.first?.hostId ?? ""
            }
            if let pendingSection = store.pendingSettingsInitialSection {
                store.pendingSettingsInitialSection = nil
                if navPath.isEmpty {
                    if pendingSection == "hosts" {
                        navPath = [.hosts()]
                    } else if pendingSection == "cloud_sync" {
                        navPath = [.cloudSync()]
                    } else if pendingSection == "archived_sessions" || pendingSection == "archived" {
                        navPath = [.archivedSessions()]
                    }
                }
            }
        }
        .task {
            store.refreshCloudSyncStatus()
        }
        .task(id: rootPushScopeKey) {
            await loadScopedPushSnapshot(for: resolvedHostId)
        }
        .onChange(of: store.selectedHostId) { _, nextSelected in
            rootScopeEpoch &+= 1
            if let nextSelected, !nextSelected.isEmpty {
                targetHostId = nextSelected
            }
        }
        .onChange(of: store.hosts.map(\.hostId)) { _, hostIds in
            let validIds = Set(hostIds)
            pushSnapshotsByHost = pushSnapshotsByHost.filter { validIds.contains($0.key) }
        }
    }

    @MainActor
    private func loadScopedPushSnapshot(for hostId: String) async {
        let target = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return }
        let outcome = await store.runScopedCoreRpc(hostId: target) { core, hid in
            try core.listPushDevices(hostId: hid)
        }
        guard !Task.isCancelled else { return }
        if case let .success(snap) = outcome {
            pushSnapshotsByHost[target] = snap
            if target == store.selectedHostId {
                store.pushDevicesSnapshot = snap
            }
        }
    }

    private func listSectionHeader(_ title: String) -> some View {
        Text(title)
            .font(OrbitTypography.meta(.medium))
            .foregroundStyle(palette.fgMuted)
    }

    // MARK: - Search Results

    @ViewBuilder
    private var searchResultsSection: some View {
        if searchHits.isEmpty {
            Section {
                if #available(iOS 17.0, *) {
                    ContentUnavailableView {
                        Label(OrbitL10n.tr("No Matching Settings"), systemImage: "magnifyingglass")
                            .foregroundStyle(palette.fgPrimary)
                    } description: {
                        Text(OrbitL10n.tr("Try another keyword in English, 中文, or 日本語."))
                            .foregroundStyle(palette.fgMuted)
                    } actions: {
                        Button {
                            OrbitHaptics.trigger(.selection)
                            searchQuery = ""
                        } label: {
                            Text(OrbitL10n.tr("Clear Search"))
                                .font(OrbitTypography.meta(.semibold))
                                .foregroundStyle(palette.primary)
                                .padding(.horizontal, OrbitSpacing.sm)
                                .frame(minHeight: OrbitSpacing.hitTarget - 10)
                        }
                        .buttonStyle(.bordered)
                        .tint(palette.primary)
                        .frame(minHeight: OrbitSpacing.hitTarget)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, OrbitSpacing.lg)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                } else {
                    VStack(spacing: OrbitSpacing.md) {
                        OrbitSettingsEmptyCard(
                            icon: "magnifyingglass",
                            title: OrbitL10n.tr("No Matching Settings"),
                            subtitle: OrbitL10n.tr("Try another keyword in English, 中文, or 日本語.")
                        )
                        Button {
                            OrbitHaptics.trigger(.selection)
                            searchQuery = ""
                        } label: {
                            Text(OrbitL10n.tr("Clear Search"))
                                .font(OrbitTypography.meta(.semibold))
                                .foregroundStyle(palette.primary)
                                .padding(.horizontal, 14)
                                .frame(minHeight: OrbitSpacing.hitTarget)
                        }
                        .buttonStyle(.bordered)
                        .tint(palette.primary)
                    }
                    .frame(maxWidth: .infinity)
                    .listRowInsets(EdgeInsets(top: OrbitSpacing.sm, leading: 0, bottom: OrbitSpacing.sm, trailing: 0))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
            }
        } else {
            Section {
                ForEach(searchHits) { hit in
                    Button {
                        OrbitHaptics.trigger(.selection)
                        let dest = hit.entry.destination(resolvedHostId: resolvedHostId)
                        searchQuery = ""
                        navPath.append(dest)
                    } label: {
                        HStack(spacing: OrbitSpacing.md) {
                            Image(systemName: hit.entry.systemImage)
                                .font(.system(size: 14.5, weight: .medium))
                                .foregroundStyle(palette.fgPrimary)
                                .frame(width: 24, alignment: .center)
                                .accessibilityHidden(true)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(hit.entry.localizedTitle(preferredLanguageCode: store.preferredLanguageCode))
                                    .font(OrbitTypography.subhead(.medium))
                                    .foregroundStyle(palette.fgPrimary)
                                    .lineLimit(2)
                                Text(hit.entry.localizedGroup(preferredLanguageCode: store.preferredLanguageCode))
                                    .font(OrbitTypography.meta(.regular))
                                    .foregroundStyle(palette.fgMuted)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .alignmentGuide(.listRowSeparatorLeading) { dimensions in
                                dimensions[.leading]
                            }

                            Image(systemName: "chevron.right")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(palette.fgFaint)
                                .accessibilityHidden(true)
                        }
                        .padding(.vertical, 10)
                        .frame(minHeight: 54)
                        .contentShape(Rectangle())
                    }
                    .listRowInsets(EdgeInsets(top: 0, leading: OrbitSpacing.lg, bottom: 0, trailing: OrbitSpacing.lg))
                    .listRowBackground(palette.elevated)
                    .listRowSeparatorTint(palette.hairline)
                }
            }
        }
    }

    // MARK: - 4 Canonical Groups

    private var preferencesGroup: some View {
        Section {
            OrbitSettingsNavRow(
                icon: "slider.horizontal.3",
                title: OrbitL10n.tr("General"),
                subtitle: "\(languageSummary) · \(OrbitFormatters.sessionModeLabel(OrbitIosStore.sessionModeFromRaw(store.defaultPermissionModeRaw)))",
                destination: .general()
            )
            OrbitSettingsNavRow(
                icon: selectedAppearance.systemImage,
                title: OrbitL10n.tr("Appearance"),
                subtitle: selectedAppearance.label,
                destination: .appearance()
            )
            OrbitSettingsNavRow(
                icon: "bell",
                title: OrbitL10n.tr("Notifications"),
                subtitle: notificationsSummary,
                destination: .notifications()
            )
        } header: {
            listSectionHeader(OrbitL10n.tr("Preferences"))
        }
    }

    private var archivedSessionsSummary: String {
        let count = store.archivedAgentsCount
        if count <= 0 {
            return OrbitL10n.tr("No archived sessions")
        }
        if count == 1 {
            return OrbitL10n.tr("1 archived session")
        }
        return OrbitL10n.fmt("%d archived sessions", count)
    }

    private var fleetSyncGroup: some View {
        Section {
            OrbitSettingsNavRow(
                icon: "server.rack",
                title: OrbitL10n.tr("Hosts"),
                subtitle: store.hosts.count == 1
                    ? OrbitL10n.tr("1 host paired")
                    : OrbitL10n.fmt("%d hosts paired", store.hosts.count),
                destination: .hosts()
            )
            OrbitSettingsNavRow(
                icon: "icloud",
                title: OrbitL10n.tr("Cloud Sync"),
                subtitle: cloudSyncSummary,
                destination: .cloudSync()
            )
            OrbitSettingsNavRow(
                icon: "archivebox",
                title: OrbitL10n.tr("Archived Sessions"),
                subtitle: archivedSessionsSummary,
                destination: .archivedSessions()
            )
        } header: {
            listSectionHeader(OrbitL10n.tr("Fleet & Sync"))
        }
    }

    private var agentsSafetyGroup: some View {
        Section {
            OrbitSettingsNavRow(
                icon: "cpu",
                title: OrbitL10n.tr("Agents & Models"),
                subtitle: OrbitL10n.tr("Default provider, models & ACP registry"),
                destination: .agentsModels()
            )
            OrbitSettingsNavRow(
                icon: "shield.lefthalf.filled",
                title: OrbitL10n.tr("Permissions & Guardian"),
                subtitle: OrbitL10n.tr("Guardian policy & permission rules"),
                destination: .permissionsGuardian()
            )
            OrbitSettingsNavRow(
                icon: "chart.bar",
                title: OrbitL10n.tr("Usage & Quotas"),
                subtitle: OrbitL10n.tr("Spend, token insights & rate limits"),
                destination: .usageQuotas()
            )
        } header: {
            listSectionHeader(OrbitL10n.tr("Agents & Safety"))
        }
    }

    private var contextExtensionsGroup: some View {
        Section {
            OrbitSettingsNavRow(
                icon: "powerplug",
                title: OrbitL10n.tr("MCP Servers"),
                subtitle: OrbitL10n.tr("External Model Context Protocol tools"),
                destination: .mcp()
            )
            OrbitSettingsNavRow(
                icon: "book.closed",
                title: OrbitL10n.tr("Skills"),
                subtitle: OrbitL10n.tr("Installed workflows & slash skills"),
                destination: .skills()
            )
            OrbitSettingsNavRow(
                icon: "brain",
                title: OrbitL10n.tr("Project Memory"),
                subtitle: OrbitL10n.tr("Conventions & learned project context"),
                destination: .memory()
            )
            OrbitSettingsNavRow(
                icon: "puzzlepiece.extension",
                title: OrbitL10n.tr("Plugins"),
                subtitle: OrbitL10n.tr("Installed WASM plugins"),
                destination: .plugins()
            )
            OrbitSettingsNavRow(
                icon: "lock.shield",
                title: OrbitL10n.tr("OS Sandbox"),
                subtitle: OrbitL10n.tr("Filesystem & network isolation policy"),
                destination: .sandbox()
            )
        } header: {
            listSectionHeader(OrbitL10n.tr("Context & Extensions"))
        }
    }

    private var vaultRecoverySection: some View {
        Section {
            if let err = store.lastError, !err.isEmpty {
                HStack(alignment: .top, spacing: OrbitSpacing.sm) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(palette.danger)
                        .padding(.top, 1)
                        .accessibilityHidden(true)
                    Text(err)
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.danger)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.vertical, 10)
                .accessibilityElement(children: .combine)
                .listRowInsets(EdgeInsets(top: 0, leading: OrbitSpacing.lg, bottom: 0, trailing: OrbitSpacing.lg))
                .listRowBackground(palette.elevated)
                .listRowSeparatorTint(palette.hairline)
            }

            Button(role: .destructive) {
                OrbitHaptics.trigger(.warning)
                showResetVaultConfirmation = true
            } label: {
                Text(OrbitL10n.tr("Reset Local Store"))
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.danger)
                    .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget, alignment: .center)
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
            }
            .listRowInsets(EdgeInsets(top: 0, leading: OrbitSpacing.lg, bottom: 0, trailing: OrbitSpacing.lg))
            .listRowBackground(palette.elevated)
            .listRowSeparatorTint(palette.hairline)
        } header: {
            listSectionHeader(OrbitL10n.tr("Local Store Recovery"))
        }
    }

    private var footerSummary: some View {
        Section {
            EmptyView()
        } footer: {
            Text("Orbit \(appVersionLabel) · Noise NK E2EE")
                .font(OrbitTypography.meta(.regular))
                .monospacedDigit()
                .foregroundStyle(palette.fgFaint)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.bottom, OrbitSpacing.sm)
        }
    }

    // MARK: - Single NavigationStack Destination Router (All 15 Subpages)

    @ViewBuilder
    private func destinationView(for dest: OrbitIosSettingsDestination) -> some View {
        switch dest {
        case let .general(focusKey):
            OrbitSettingsGeneralPage(store: store, composerState: store.composerState, focusKey: focusKey)
        case let .appearance(focusKey):
            OrbitSettingsAppearancePage(store: store, appearanceRaw: $appearanceRaw, focusKey: focusKey)
        case let .notifications(focusKey):
            let scopedHostId = resolvedHostId
            let scopedCached = pushSnapshotsByHost[scopedHostId].map {
                OrbitScopedPushSnapshot(hostId: scopedHostId, snapshot: $0)
            }
            OrbitSettingsNotificationsPage(
                store: store,
                hostId: scopedHostId,
                rootEpoch: rootScopeEpoch,
                focusKey: focusKey,
                cachedSnapshot: scopedCached,
                onSnapshotUpdated: { updatedHostId, snap in
                    pushSnapshotsByHost[updatedHostId] = snap
                }
            )
        case let .hosts(focusKey):
            OrbitSettingsHostsPage(
                store: store,
                focusKey: focusKey,
                onSelectHostDetail: { hostId in
                    navPath.append(.hostDetail(hostId: hostId))
                },
                onOpenPairHost: {
                    navPath.append(.pairHost())
                }
            )
        case let .hostDetail(hostId, focusKey):
            OrbitSettingsHostDetailPage(
                store: store,
                hostId: hostId,
                focusKey: focusKey,
                onHostRemoved: {
                    if !navPath.isEmpty {
                        navPath.removeLast()
                    }
                    if store.hosts.isEmpty {
                        dismiss()
                    }
                }
            )
        case let .pairHost(focusKey):
            OrbitSettingsPairHostPage(
                store: store,
                focusKey: focusKey,
                onPaired: {
                    if !navPath.isEmpty {
                        navPath.removeLast()
                    }
                }
            )
        case let .cloudSync(focusKey):
            OrbitSettingsCloudSyncPage(store: store, focusKey: focusKey)
        case let .archivedSessions(focusKey):
            OrbitSettingsArchivedSessionsPage(
                store: store,
                focusKey: focusKey,
                onCloseAll: { dismiss() }
            )
        case let .agentsModels(focusKey):
            OrbitSettingsAgentsModelsPage(
                store: store,
                hostId: resolvedHostId,
                rootEpoch: rootScopeEpoch,
                focusKey: focusKey
            )
        case let .permissionsGuardian(focusKey):
            OrbitSettingsPermissionsGuardianPage(
                store: store,
                hostId: resolvedHostId,
                rootEpoch: rootScopeEpoch,
                focusKey: focusKey
            )
        case let .usageQuotas(focusKey):
            OrbitSettingsUsageQuotasPage(
                store: store,
                hostId: resolvedHostId,
                rootEpoch: rootScopeEpoch,
                focusKey: focusKey
            )
        case let .mcp(focusKey):
            OrbitSettingsMcpPage(
                store: store,
                hostId: resolvedHostId,
                rootEpoch: rootScopeEpoch,
                focusKey: focusKey
            )
        case let .skills(focusKey):
            OrbitSettingsSkillsPage(
                store: store,
                hostId: resolvedHostId,
                rootEpoch: rootScopeEpoch,
                focusKey: focusKey
            )
        case let .memory(focusKey):
            OrbitSettingsMemoryPage(
                store: store,
                hostId: resolvedHostId,
                rootEpoch: rootScopeEpoch,
                focusKey: focusKey
            )
        case let .plugins(focusKey):
            OrbitSettingsPluginsPage(
                store: store,
                hostId: resolvedHostId,
                rootEpoch: rootScopeEpoch,
                focusKey: focusKey
            )
        case let .sandbox(focusKey):
            OrbitSettingsSandboxPage(
                store: store,
                hostId: resolvedHostId,
                rootEpoch: rootScopeEpoch,
                focusKey: focusKey
            )
        }
    }
}
