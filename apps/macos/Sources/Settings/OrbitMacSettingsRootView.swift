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

    @State private var hostMenuAnchorView: NSView? = nil
    @FocusState private var isSearchFieldFocused: Bool

    private static let headerHeight: CGFloat = 52

    var body: some View {
        let _ = l10n.revision
        let palette = preferences.resolvedPalette(for: colorScheme)
        let sidebarSizing = nativeSidebarMetrics.sizing
        let filteredSections = OrbitMacSettingsSection.matching(query: debouncedSearchQuery)
        let rowHits = OrbitMacSettingsSection.searchRowHits(query: debouncedSearchQuery, limit: 12)

        HStack(spacing: 0) {
            // MARK: Left Sidebar Rail (Fixed 240pt from Frame 0 — Zero Traffic-Light Void!)
            VStack(spacing: 0) {
                // Top 52pt Sheet Title aligned pixel-for-pixel with Detail Section Title
                HStack(spacing: 8) {
                    Text(OrbitL10n.tr("Settings"))
                        .font(.system(size: 16, weight: .semibold))
                        .tracking(-0.25)
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
                .frame(height: Self.headerHeight)

                // Restrained Native-Style Capsule Search Bar
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                    TextField(OrbitL10n.tr("Search settings…"), text: $searchQuery)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5))
                        .foregroundStyle(palette.fgPrimary)
                        .focused($isSearchFieldFocused)
                    if !searchQuery.isEmpty {
                        Button {
                            searchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(palette.fgFaint)
                        }
                        .buttonStyle(.plain)
                        .orbitPointingHandCursor()
                        .help(OrbitL10n.tr("Clear search"))
                    }
                }
                .padding(.horizontal, 10)
                .frame(height: 30)
                .background(
                    Capsule().fill(
                        palette.isDark ? Color.white.opacity(0.075) : Color.black.opacity(0.055)
                    )
                )
                .padding(.horizontal, 12)
                .padding(.bottom, 10)

                // Grouped Navigation List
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
                } else {
                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 14) {
                            ForEach(OrbitMacSettingsGroup.allCases) { group in
                                let items = filteredSections.filter { $0.group == group }
                                if !items.isEmpty {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(group.title)
                                            .font(.system(size: 11, weight: .medium))
                                            .foregroundStyle(palette.fgFaint)
                                            .padding(.horizontal, 10)
                                            .padding(.bottom, 2)

                                        ForEach(items) { section in
                                            OrbitMacSettingsSidebarRow(
                                                section: section,
                                                isSelected: selectedSection == section,
                                                sizing: sidebarSizing,
                                                palette: palette
                                            ) {
                                                if selectedSection != section {
                                                    requestedSubTab = nil
                                                    selectedSection = section
                                                    presentationState.lastSelectedSection = section
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.top, 2)
                        .padding(.bottom, 16)
                    }
                    .orbitGlassScrollEdgeEffect(.vertical)
                }
            }
            .frame(width: OrbitMacSettingsWindowController.sidebarIdealWidth)
            .frame(maxHeight: .infinity)
            .background(
                OrbitSettingsSidebarMaterialBackground(isDark: palette.isDark)
            )
            .background(
                OrbitSettingsSidebarWidthProbe()
            )

            OrbitMacHairline(axis: .vertical)

            // MARK: Right Detail Column
            VStack(spacing: 0) {
                // Unified 52pt Header Bar (Section Title Left | Two Independent Liquid Glass Capsules Right)
                HStack(spacing: 10) {
                    Text(selectedSection.title)
                        .font(.system(size: 16, weight: .semibold))
                        .tracking(-0.25)
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                        .accessibilityAddTraits(.isHeader)

                    Spacer(minLength: 12)

                    OrbitLiquidGlassGroup(spacing: 8) {
                        HStack(spacing: 8) {
                            if selectedSection.isHostScoped, !store.fleet.hosts.isEmpty {
                                scopedHostSwitcherToolbarMenu(palette: palette)
                            }
                            closeSheetButton(palette: palette)
                        }
                    }
                }
                .padding(.leading, 22)
                .padding(.trailing, 16)
                .frame(height: Self.headerHeight)

                OrbitMacHairline()
                    .opacity(0.75)

                if !rowHits.isEmpty {
                    searchHitsPillStrip(hits: rowHits, palette: palette)
                    OrbitMacHairline()
                        .opacity(0.65)
                }

                detailDestinationView
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(palette.canvas)
        }
        .environment(\.orbitPalette, palette)
        .environment(\.orbitDensity, preferences.density)
        .environment(\.orbitSettingsIsVisible, presentationState.isVisible)
        .onExitCommand {
            guard !store.shortcuts.isRecordingShortcut else { return }
            if !searchQuery.isEmpty {
                searchQuery = ""
                return
            }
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

    // MARK: - Independent Scoped Host Switcher & Separate Liquid Glass Close Capsule

    @ViewBuilder
    private func closeSheetButton(palette: OrbitPalette) -> some View {
        Button(action: onDismiss) {
            Image(systemName: "xmark")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(palette.fgSecondary)
                .frame(width: 30, height: 30)
                .orbitLiquidGlassCapsule(interactive: true)
        }
        .buttonStyle(OrbitMacTactilePlainButtonStyle())
        .orbitPointingHandCursor()
        .help("\(OrbitL10n.tr("Close")) (Esc)")
        .accessibilityLabel(OrbitL10n.tr("Close"))
    }

    @ViewBuilder
    private func scopedHostSwitcherToolbarMenu(palette: OrbitPalette) -> some View {
        Button {
            presentScopedHostMenu()
        } label: {
            HStack(spacing: 6) {
                if let host = effectiveSettingsHost {
                    OrbitSettingsHostStatusDot(state: host.connectionState, size: 7)
                    Text(host.displayName)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                    if store.fleet.hosts.count > 1 {
                        Text(OrbitSettingsHostBadge.transportLabel(for: host))
                            .font(.system(size: 11, weight: .regular))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)
                    }
                } else {
                    Image(systemName: "desktopcomputer")
                        .symbolRenderingMode(.monochrome)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                    Text(OrbitL10n.tr("No Host"))
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                }
                Image(systemName: "chevron.down")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
            }
            .padding(.horizontal, 12)
            .frame(height: 30)
            .orbitLiquidGlassCapsule(interactive: true)
            .background(
                OrbitAnchorNSViewProbe { view in
                    hostMenuAnchorView = view
                }
            )
        }
        .buttonStyle(OrbitMacTactilePlainButtonStyle())
        .orbitPointingHandCursor()
        .fixedSize()
        .help(OrbitL10n.tr("Inspect and configure a specific host without changing your active conversation"))
    }

    private func presentScopedHostMenu() {
        let menu = NSMenu(title: OrbitL10n.tr("Hosts"))
        var proxies: [OrbitSettingsHostMenuActionProxy] = []
        for host in store.fleet.hosts {
            let badge = OrbitSettingsHostBadge.transportLabel(for: host)
            let proxy = OrbitSettingsHostMenuActionProxy {
                store.ui.settingsHostId = host.hostId
            }
            proxies.append(proxy)
            let item = NSMenuItem(
                title: "\(host.displayName) · \(badge)",
                action: #selector(OrbitSettingsHostMenuActionProxy.invoke(_:)),
                keyEquivalent: ""
            )
            item.target = proxy
            item.state = (host.hostId == targetHostId) ? .on : .off
            menu.addItem(item)
        }
        defer { withExtendedLifetime(proxies) {} }
        if let anchor = hostMenuAnchorView, anchor.window != nil {
            let y: CGFloat = anchor.isFlipped ? (anchor.bounds.maxY + 6) : -6
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: y), in: anchor)
        } else {
            menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        }
    }

    // MARK: - Row-Level Search Jump Pills

    private func searchHitsPillStrip(hits: [OrbitMacSettingsSearchRowHit], palette: OrbitPalette) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            OrbitLiquidGlassGroup(spacing: 6) {
                HStack(spacing: 6) {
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
    let palette: OrbitPalette
    let action: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        let selectionFill = palette.isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.068)
        let hoverFill = palette.isDark ? Color.white.opacity(0.055) : Color.black.opacity(0.035)

        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: section.systemImage)
                    .symbolRenderingMode(.monochrome)
                    .font(.system(size: max(13, sizing.iconFontSize.rounded()), weight: isSelected ? .medium : .regular))
                    .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgMuted)
                    .frame(width: 18, alignment: .center)

                Text(section.title)
                    .font(.system(size: sizing.titleFontSize, weight: isSelected ? .medium : .regular))
                    .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgSecondary)
                    .lineLimit(1)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? selectionFill : (isHovered ? hoverFill : Color.clear))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .orbitPointingHandCursor()
        .onHover { hovering in
            if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                return
            }
            if isHovered != hovering {
                isHovered = hovering
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Native sidebar translucent material backdrop for the sheet's left 240pt navigation rail.
private struct OrbitSettingsSidebarMaterialBackground: NSViewRepresentable {
    let isDark: Bool

    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .sidebar
        v.blendingMode = .withinWindow
        v.state = .active
        return v
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = .sidebar
        nsView.blendingMode = .withinWindow
    }
}

/// Lightweight marker view so unit tests can measure the exact laid-out Settings sidebar width.
final class OrbitSettingsSidebarColumnMarkerView: NSView {}

private struct OrbitSettingsSidebarWidthProbe: NSViewRepresentable {
    func makeNSView(context: Context) -> OrbitSettingsSidebarColumnMarkerView {
        OrbitSettingsSidebarColumnMarkerView(frame: .zero)
    }
    func updateNSView(_ nsView: OrbitSettingsSidebarColumnMarkerView, context: Context) {}
}

private final class OrbitSettingsHostMenuActionProxy: NSObject {
    private let handler: () -> Void
    init(_ handler: @escaping () -> Void) {
        self.handler = handler
    }
    @objc func invoke(_ sender: Any?) {
        handler()
    }
}

private struct OrbitAnchorNSViewProbe: NSViewRepresentable {
    let onAttach: (NSView) -> Void
    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        DispatchQueue.main.async { onAttach(view) }
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { onAttach(nsView) }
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
