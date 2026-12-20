import AppKit
import Observation
import SwiftUI

// MARK: - Root Settings Shell (Sidebar + Debounced Trilingual Search + Independent Scoped Host Switcher)

struct OrbitMacSettingsRootView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    @Bindable var hotkeyController: OrbitMacGlobalHotkeyController
    @Bindable var presentationState: OrbitMacSettingsPresentationState
    let onHotkeyPresetChanged: (OrbitGlobalHotkeyPreset) -> Void
    let onMenuBarVisibilityChanged: (Bool) -> Void
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var selectedSection: OrbitMacSettingsSection
    @State private var searchQuery: String = ""
    @State private var debouncedSearchQuery: String = ""
    @State private var highlightedSettingId: String? = nil
    @State private var requestedSubTab: OrbitSettingsSubTabTarget? = nil
    @State private var searchJumpNonce: UInt64 = 0
    @State private var highlightClearTask: Task<Void, Never>? = nil

    private let l10n = OrbitLocalizationState.shared
    private let nativeSidebarMetrics = OrbitMacNativeSidebarMetrics.shared

    init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        hotkeyController: OrbitMacGlobalHotkeyController,
        presentationState: OrbitMacSettingsPresentationState,
        initialSection: OrbitMacSettingsSection = .general,
        onHotkeyPresetChanged: @escaping (OrbitGlobalHotkeyPreset) -> Void,
        onMenuBarVisibilityChanged: @escaping (Bool) -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.store = store
        self.preferences = preferences
        self.hotkeyController = hotkeyController
        self.presentationState = presentationState
        self._selectedSection = State(initialValue: initialSection)
        self.onHotkeyPresetChanged = onHotkeyPresetChanged
        self.onMenuBarVisibilityChanged = onMenuBarVisibilityChanged
        self.onDismiss = onDismiss
    }

    private var targetHostId: String? {
        store.effectiveSettingsHostId
    }

    private var effectiveSettingsHost: FfiHostCard? {
        OrbitSettingsHostScope.hostCard(for: targetHostId, store: store)
    }

    private var accountLoginBinding: Binding<OrbitMacAccountLoginRequest?> {
        Binding(
            get: { presentationState.isVisible ? store.ui.accountLoginRequest : nil },
            set: { next in
                if presentationState.isVisible || next != nil {
                    store.ui.accountLoginRequest = next
                }
            }
        )
    }

    private var sidebarSectionBinding: Binding<OrbitMacSettingsSection> {
        Binding(
            get: { selectedSection },
            set: { next in
                if selectedSection != next {
                    requestedSubTab = nil
                    selectedSection = next
                    presentationState.lastSelectedSection = next
                }
            }
        )
    }

    var body: some View {
        let _ = l10n.revision
        let palette = preferences.resolvedPalette(for: colorScheme)
        let sidebarSizing = nativeSidebarMetrics.sizing
        let filteredSections = OrbitMacSettingsSection.matching(query: debouncedSearchQuery)
        let rowHits = OrbitMacSettingsSection.searchRowHits(query: debouncedSearchQuery, limit: 12)

        NavigationSplitView(columnVisibility: .constant(.all)) {
            List(selection: sidebarSectionBinding) {
                ForEach(OrbitMacSettingsGroup.allCases) { group in
                    let items = filteredSections.filter { $0.group == group }
                    if !items.isEmpty {
                        Section(group.title) {
                            ForEach(items) { section in
                                OrbitMacSettingsSidebarRow(
                                    section: section,
                                    isSelected: selectedSection == section,
                                    sizing: sidebarSizing
                                )
                                .tag(section)
                            }
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .listItemTint(.monochrome)
            .overlay {
                if filteredSections.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 18, weight: .regular))
                            .foregroundStyle(.tertiary)
                        Text(OrbitL10n.tr("No Matching Settings"))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(.horizontal, 16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationSplitViewColumnWidth(
                min: OrbitMacSettingsWindowController.sidebarMinWidth,
                ideal: OrbitMacSettingsWindowController.sidebarIdealWidth,
                max: OrbitMacSettingsWindowController.sidebarMaxWidth
            )
            .toolbar(removing: .sidebarToggle)
        } detail: {
            detailDestinationView
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .safeAreaInset(edge: .top, spacing: 0) {
                    if !rowHits.isEmpty {
                        VStack(spacing: 0) {
                            searchHitsPillStrip(hits: rowHits, palette: palette)
                            OrbitMacHairline()
                        }
                    }
                }
                .navigationTitle(selectedSection.title)
                .toolbar {
                    if selectedSection.isHostScoped, !store.fleet.hosts.isEmpty {
                        ToolbarItem(placement: .automatic) {
                            scopedHostSwitcherToolbarMenu()
                        }
                    }
                    ToolbarItem(placement: .primaryAction) {
                        Button(action: onDismiss) {
                            Image(systemName: "xmark")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .help("\(OrbitL10n.tr("Close")) (Esc)")
                        .accessibilityLabel(OrbitL10n.tr("Close"))
                    }
                }
        }
        .searchable(
            text: $searchQuery,
            placement: .sidebar,
            prompt: OrbitL10n.tr("Search settings…")
        )
        .environment(\.orbitPalette, palette)
        .environment(\.orbitDensity, preferences.density)
        .environment(\.orbitSettingsIsVisible, presentationState.isVisible)
        .onExitCommand {
            guard !store.shortcuts.isRecordingShortcut else { return }
            onDismiss()
        }
        .onAppear {
            consumeRequestedSectionIfNeeded()
            ensureScopedHostInitialized()
        }
        .onChange(of: presentationState.openNonce) { _, _ in
            consumeRequestedSectionIfNeeded()
            ensureScopedHostInitialized()
        }
        .onChange(of: presentationState.requestedSection) { _, _ in
            consumeRequestedSectionIfNeeded()
        }
        .onChange(of: store.requestedSettingsSection) { _, _ in
            consumeRequestedSectionIfNeeded()
        }
        .onChange(of: presentationState.isVisible) { _, visible in
            if !visible {
                highlightClearTask?.cancel()
                highlightClearTask = nil
                store.shortcuts.isRecordingShortcut = false
            }
        }
        .onChange(of: store.fleet.hostsVersion) { _, _ in
            ensureScopedHostInitialized()
        }
        .task(id: searchQuery) {
            let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                debouncedSearchQuery = ""
                return
            }
            do {
                try await Task.sleep(nanoseconds: 100_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            debouncedSearchQuery = searchQuery
        }
        .task(id: "\(presentationState.isVisible)::\(selectedSection.rawValue)::\(targetHostId ?? "")") {
            guard presentationState.isVisible else { return }
            await store.refreshSettingsAndAutomations(
                for: selectedSection,
                hostId: targetHostId
            )
        }
        .sheet(item: accountLoginBinding) { request in
            OrbitAccountLoginSheet(
                store: store,
                request: request,
                onDismiss: { store.ui.accountLoginRequest = nil }
            )
        }
    }

    private func consumeRequestedSectionIfNeeded() {
        if let requested = presentationState.requestedSection ?? store.requestedSettingsSection {
            requestedSubTab = nil
            selectedSection = requested
            presentationState.lastSelectedSection = requested
            presentationState.requestedSection = nil
            store.requestedSettingsSection = nil
        }
    }

    private func ensureScopedHostInitialized() {
        if let explicit = store.ui.settingsHostId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty,
           (store.fleet.hosts.isEmpty || store.fleet.hosts.contains(where: { $0.hostId == explicit })) {
            return
        }
        store.ui.settingsHostId = store.effectiveSettingsHostId
    }

    // MARK: - Independent Scoped Host Switcher (Toolbar)

    @ViewBuilder
    private func scopedHostSwitcherToolbarMenu() -> some View {
        Menu {
            ForEach(store.fleet.hosts, id: \.hostId) { host in
                let badge = OrbitSettingsHostBadge.transportLabel(for: host)
                Toggle(
                    "\(host.displayName) · \(badge)",
                    isOn: Binding(
                        get: { host.hostId == targetHostId },
                        set: { selected in
                            if selected {
                                store.ui.settingsHostId = host.hostId
                            }
                        }
                    )
                )
            }
        } label: {
            HStack(spacing: 6) {
                if let host = effectiveSettingsHost {
                    OrbitSettingsHostStatusDot(state: host.connectionState, size: 7)
                    Text(host.displayName)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text("· \(OrbitSettingsHostBadge.transportLabel(for: host))")
                        .font(.system(size: 11, weight: .regular))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Image(systemName: "desktopcomputer")
                        .symbolRenderingMode(.monochrome)
                        .foregroundStyle(.secondary)
                    Text(OrbitL10n.tr("No Host"))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 4)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help(OrbitL10n.tr("Inspect and configure a specific host without changing your active conversation"))
    }

    // MARK: - Row-Level Search Jump Pills

    private func searchHitsPillStrip(hits: [OrbitMacSettingsSearchRowHit], palette: OrbitPalette) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            OrbitLiquidGlassGroup(spacing: 6) {
                HStack(spacing: 6) {
                    Label(OrbitL10n.tr("Matches"), systemImage: "magnifyingglass")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.trailing, 2)

                    ForEach(hits) { hit in
                        let isActive = selectedSection == hit.section && highlightedSettingId == hit.settingId
                        Button {
                            jumpToSearchHit(hit)
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: hit.section.systemImage)
                                    .symbolRenderingMode(.monochrome)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(isActive ? palette.onPrimary : palette.fgSecondary)
                                Text(hit.label)
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(isActive ? palette.onPrimary : palette.fgPrimary)
                                    .lineLimit(1)
                                Text(hit.section.title)
                                    .font(.system(size: 11, weight: .regular))
                                    .foregroundStyle(isActive ? palette.onPrimary.opacity(0.75) : palette.fgMuted)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .orbitSettingsSearchHitCapsule(isActive: isActive, palette: palette)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
            }
        }
        .background(.bar)
    }

    private func jumpToSearchHit(_ hit: OrbitMacSettingsSearchRowHit) {
        withAnimation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion)) {
            requestedSubTab = hit.subTabTarget
            selectedSection = hit.section
            highlightedSettingId = hit.settingId
            searchJumpNonce &+= 1
        }
        highlightClearTask?.cancel()
        highlightClearTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 1_200_000_000)
            } catch {
                return
            }
            if highlightedSettingId == hit.settingId {
                withAnimation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion)) {
                    highlightedSettingId = nil
                }
            }
        }
    }

    // MARK: - 16-Destination Routing (All 16 Receive Anchor, Jump Nonce & Target Sub-Tab)

    @ViewBuilder
    private var detailDestinationView: some View {
        Group {
            switch selectedSection {
            case .general:
                OrbitMacSettingsGeneralView(
                    store: store,
                    preferences: preferences,
                    hostId: targetHostId,
                    highlightedSettingId: highlightedSettingId,
                    jumpNonce: searchJumpNonce,
                    onMenuBarVisibilityChanged: onMenuBarVisibilityChanged,
                    onReopenOnboarding: {
                        onDismiss()
                        store.ui.isOnboardingPresented = true
                    },
                    onJumpToSection: { section in
                        requestedSubTab = nil
                        selectedSection = section
                    }
                )

            case .appearance:
                OrbitMacSettingsAppearanceView(
                    store: store,
                    preferences: preferences,
                    highlightedSettingId: highlightedSettingId,
                    jumpNonce: searchJumpNonce
                )

            case .shortcuts:
                OrbitMacSettingsShortcutsView(
                    store: store,
                    preferences: preferences,
                    hotkeyController: hotkeyController,
                    highlightedSettingId: highlightedSettingId,
                    jumpNonce: searchJumpNonce,
                    onHotkeyPresetChanged: onHotkeyPresetChanged
                )

            case .voice:
                OrbitMacSettingsVoiceView(
                    store: store,
                    hostId: targetHostId,
                    highlightedSettingId: highlightedSettingId,
                    jumpNonce: searchJumpNonce
                )

            case .hosts:
                OrbitMacSettingsHostsView(
                    store: store,
                    hostId: targetHostId,
                    highlightedSettingId: highlightedSettingId,
                    jumpNonce: searchJumpNonce,
                    onOpenArchived: {
                        onDismiss()
                        store.ui.isArchivedSheetPresented = true
                    },
                    onJumpToSection: { section in
                        requestedSubTab = nil
                        selectedSection = section
                    }
                )

            case .relay:
                OrbitMacSettingsRelayView(
                    store: store,
                    hostId: targetHostId,
                    highlightedSettingId: highlightedSettingId,
                    jumpNonce: searchJumpNonce
                )

            case .cloudSync:
                OrbitMacSettingsCloudSyncView(
                    store: store,
                    highlightedSettingId: highlightedSettingId,
                    jumpNonce: searchJumpNonce
                )

            case .quotas:
                OrbitMacSettingsUsageAndAccountsView(
                    store: store,
                    hostId: targetHostId,
                    highlightedSettingId: highlightedSettingId,
                    jumpNonce: searchJumpNonce,
                    requestedSubTab: requestedSubTab
                )

            case .providers:
                OrbitMacSettingsProvidersAndRuntimesView(
                    store: store,
                    hostId: targetHostId,
                    highlightedSettingId: highlightedSettingId,
                    jumpNonce: searchJumpNonce,
                    requestedSubTab: requestedSubTab
                )

            case .routing:
                OrbitMacSettingsTaskRoutingView(
                    store: store,
                    hostId: targetHostId,
                    highlightedSettingId: highlightedSettingId,
                    jumpNonce: searchJumpNonce
                )

            case .sandbox:
                OrbitMacSettingsSandboxAndGuardianView(
                    store: store,
                    hostId: targetHostId,
                    highlightedSettingId: highlightedSettingId,
                    jumpNonce: searchJumpNonce,
                    requestedSubTab: requestedSubTab
                )

            case .security:
                OrbitMacSettingsSecurityAndAuditView(
                    store: store,
                    hostId: targetHostId,
                    highlightedSettingId: highlightedSettingId,
                    jumpNonce: searchJumpNonce
                )

            case .plugins:
                OrbitMacSettingsPluginsMcpChannelsView(
                    store: store,
                    hostId: targetHostId,
                    highlightedSettingId: highlightedSettingId,
                    jumpNonce: searchJumpNonce,
                    requestedSubTab: requestedSubTab
                )

            case .skills:
                OrbitMacSettingsContextSkillsHooksView(
                    store: store,
                    hostId: targetHostId,
                    highlightedSettingId: highlightedSettingId,
                    jumpNonce: searchJumpNonce,
                    requestedSubTab: requestedSubTab
                )

            case .automations:
                OrbitMacSettingsAutomationsOverviewView(
                    store: store,
                    hostId: targetHostId,
                    highlightedSettingId: highlightedSettingId,
                    jumpNonce: searchJumpNonce,
                    onOpenFullAutomations: {
                        store.openAutomations()
                        onDismiss()
                    }
                )

            case .migration:
                OrbitMacSettingsMigrationView(
                    store: store,
                    hostId: targetHostId,
                    highlightedSettingId: highlightedSettingId,
                    jumpNonce: searchJumpNonce
                )
            }
        }
        .id("\(selectedSection.rawValue)::\((selectedSection.isHostScoped && selectedSection != .general) ? (targetHostId ?? "none") : "global")")
    }
}

private struct OrbitMacSettingsSidebarRow: View {
    let section: OrbitMacSettingsSection
    let isSelected: Bool
    let sizing: OrbitMacNativeSidebarSizing

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: section.systemImage)
                .symbolRenderingMode(.monochrome)
                .font(.system(size: max(13, sizing.iconFontSize.rounded()), weight: isSelected ? .medium : .regular))
                .foregroundStyle(
                    isSelected
                        ? HierarchicalShapeStyle.primary
                        : HierarchicalShapeStyle.secondary
                )
                .frame(width: 18, alignment: .center)

            Text(section.title)
                .font(.system(size: sizing.titleFontSize, weight: isSelected ? .medium : .regular))
                .foregroundStyle(HierarchicalShapeStyle.primary)
                .lineLimit(1)

            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .listItemTint(.monochrome)
    }
}

private extension View {
    @ViewBuilder
    func orbitSettingsSearchHitCapsule(isActive: Bool, palette: OrbitPalette) -> some View {
        if isActive {
            self.background(Capsule().fill(palette.primary))
        } else if #available(macOS 26.0, *) {
            self.glassEffect(.regular.interactive(), in: Capsule())
        } else {
            self
                .background(Capsule().fill(Color(nsColor: .quaternarySystemFill)))
                .overlay(
                    Capsule().strokeBorder(Color(nsColor: .separatorColor).opacity(0.65), lineWidth: 0.5)
                )
        }
    }
}
