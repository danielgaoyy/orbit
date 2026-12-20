import AppKit
import Foundation
import SwiftUI

// MARK: - 7. OrbitMacSettingsPluginsMcpChannelsView (WASM Plugins | MCP Servers | IM Channels)

public struct OrbitMacSettingsPluginsMcpChannelsView: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String?
    var highlightedSettingId: String? = nil
    var jumpNonce: UInt64 = 0
    var requestedSubTab: OrbitSettingsSubTabTarget? = nil

    private enum SubTab: String, CaseIterable, Identifiable {
        case wasmPlugins
        case mcpServers
        case imChannels

        var id: String { rawValue }
        var title: String {
            switch self {
            case .wasmPlugins: return OrbitL10n.tr("WASM Plugins")
            case .mcpServers: return OrbitL10n.tr("MCP Servers")
            case .imChannels: return OrbitL10n.tr("IM Channels")
            }
        }
    }

    @Environment(\.orbitPalette) private var palette
    @Environment(\.orbitSettingsIsVisible) private var isSettingsVisible
    private let l10n = OrbitLocalizationState.shared

    @State private var activeTab: SubTab = .wasmPlugins
    @State private var isLoading: Bool = false
    @State private var errorMessage: String?
    @State private var lastResolvedHostId: String?

    // MCP State
    @State private var mcpProjectScopeEnabled: Bool = false
    @State private var mcpProjectCwd: String = ""
    @State private var mcpServers: [FfiExternalMcpServerRecord] = []
    @State private var probingServerId: String?
    @State private var liveProbeByServerId: [String: OrbitWireMcpProbeResult] = [:]
    @State private var expandedToolsServerId: String?
    @State private var isMcpEditorOpen: Bool = false
    @State private var editingMcpServer: FfiExternalMcpServerRecord?
    @State private var deleteMcpServerTarget: FfiExternalMcpServerRecord?

    // Plugins State
    @State private var isInstallPluginSheetOpen: Bool = false
    @State private var inspectingPlugin: FfiInstalledPlugin?
    @State private var uninstallPluginTarget: FfiInstalledPlugin?

    // IM Channels State
    @State private var imSnapshot: OrbitWireImChannelsSnapshot?
    @State private var isImEditorOpen: Bool = false
    @State private var editingImChannel: OrbitWireImChannelRecord?
    @State private var testingImChannel: OrbitWireImChannelRecord?
    @State private var deleteImChannelTarget: OrbitWireImChannelRecord?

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

    private var effectiveMcpCwd: String? {
        guard mcpProjectScopeEnabled else { return nil }
        let trimmedCheck = mcpProjectCwd.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedCheck.isEmpty ? nil : mcpProjectCwd.trimmingCharacters(in: .newlines)
    }

    private var hasConnectingImChannel: Bool {
        (imSnapshot?.channels ?? []).contains {
            $0.enabled && ($0.status == "connecting" || $0.status == "reconnecting")
        }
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
                        .frame(maxWidth: 420)
                        Spacer()
                        if isLoading {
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
                            onRetry: { Task { @MainActor in await loadActiveTab(hostId: hid, forcePluginsReload: true) } },
                            onDismiss: { self.errorMessage = nil }
                        )
                        .padding(.horizontal, 20)
                        .padding(.top, 12)
                    }

                    OrbitSettingsScrollContainer(highlightedSettingId: highlightedSettingId, jumpNonce: jumpNonce) {
                        Form {
                            switch activeTab {
                            case .wasmPlugins:
                                wasmPluginsSections(hostId: hid)
                            case .mcpServers:
                                mcpServersSections(hostId: hid)
                            case .imChannels:
                                imChannelsSections(hostId: hid)
                            }
                        }
                        .formStyle(.grouped)
                    }
                }
                .onAppear {
                    applyRequestedSubTabIfNeeded()
                }
                .onChange(of: requestedSubTab) { _, _ in
                    applyRequestedSubTabIfNeeded()
                }
                .onChange(of: jumpNonce) { _, _ in
                    applyRequestedSubTabIfNeeded()
                }
                .onChange(of: mcpProjectScopeEnabled) { _, _ in
                    liveProbeByServerId = [:]
                    expandedToolsServerId = nil
                }
                .onChange(of: mcpProjectCwd) { _, _ in
                    liveProbeByServerId = [:]
                    expandedToolsServerId = nil
                }
                .task(id: "\(isSettingsVisible)::\(hid)::\(activeTab.rawValue)::\(mcpProjectScopeEnabled)::\(mcpProjectCwd)") {
                    guard isSettingsVisible else { return }
                    let workspaces = OrbitSettingsHostScope.workspaceOptions(for: hid, store: store)
                    let hostChanged = lastResolvedHostId != hid
                    if hostChanged {
                        lastResolvedHostId = hid
                        mcpServers = []
                        liveProbeByServerId = [:]
                        expandedToolsServerId = nil
                        imSnapshot = nil
                        if mcpProjectCwd.isEmpty || !workspaces.contains(mcpProjectCwd) {
                            mcpProjectCwd = workspaces.first ?? ""
                        }
                    } else if mcpProjectCwd.isEmpty {
                        mcpProjectCwd = workspaces.first ?? ""
                    }
                    await loadActiveTab(hostId: hid, forcePluginsReload: false)
                }
                .task(id: "\(isSettingsVisible)::\(hid)::\(activeTab == .imChannels)::\(hasConnectingImChannel)") {
                    guard isSettingsVisible, activeTab == .imChannels, hasConnectingImChannel else { return }
                    while !Task.isCancelled && isSettingsVisible && hasConnectingImChannel {
                        do {
                            try await Task.sleep(nanoseconds: 3_000_000_000)
                        } catch {
                            return
                        }
                        guard !Task.isCancelled, isSettingsVisible else { return }
                        await loadImChannels(hostId: hid)
                    }
                }
            } else {
                OrbitSettingsEmptyHostPlaceholder(
                    title: OrbitL10n.tr("No Host Selected"),
                    subtitle: OrbitL10n.tr("Connect a host to configure WASM plugins, MCP servers, and IM channels.")
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: $isMcpEditorOpen) {
            if let hid = resolvedHostId {
                McpServerEditorSheet(
                    hostId: hid,
                    existing: editingMcpServer,
                    defaultProjectCwd: effectiveMcpCwd ?? mcpProjectCwd
                ) { req in
                    try await saveMcpServer(hostId: hid, req: req)
                    isMcpEditorOpen = false
                } onCancel: {
                    isMcpEditorOpen = false
                }
            }
        }
        .sheet(isPresented: $isInstallPluginSheetOpen) {
            if let hid = resolvedHostId {
                OrbitInstallPluginSheet(isLocalHost: store.isHostLocal(hid)) { sourcePath, enable in
                    try await installPlugin(hostId: hid, sourcePath: sourcePath, enable: enable)
                    isInstallPluginSheetOpen = false
                } onCancel: {
                    isInstallPluginSheetOpen = false
                }
            }
        }
        .sheet(isPresented: Binding(
            get: { inspectingPlugin != nil },
            set: { if !$0 { inspectingPlugin = nil } }
        )) {
            if let plugin = inspectingPlugin, let hid = resolvedHostId {
                OrbitWasmPluginInspectorSheet(
                    store: store,
                    hostId: hid,
                    plugin: plugin,
                    cwd: OrbitSettingsHostScope.workspaceOptions(for: hid, store: store).first
                ) {
                    inspectingPlugin = nil
                }
            }
        }
        .sheet(isPresented: $isImEditorOpen) {
            if let hid = resolvedHostId {
                OrbitImChannelEditorSheet(
                    existing: editingImChannel,
                    workspaceOptions: OrbitSettingsHostScope.workspaceOptions(for: hid, store: store)
                ) { req in
                    try await saveImChannel(hostId: hid, req: req)
                    isImEditorOpen = false
                } onCancel: {
                    isImEditorOpen = false
                }
            }
        }
        .sheet(item: $testingImChannel) { channel in
            if let hid = resolvedHostId {
                OrbitImChannelTestMessageSheet(store: store, hostId: hid, channel: channel) {
                    testingImChannel = nil
                }
            }
        }
        .confirmationDialog(
            OrbitL10n.tr("Delete MCP Server?"),
            isPresented: Binding(
                get: { deleteMcpServerTarget != nil },
                set: { if !$0 { deleteMcpServerTarget = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let target = deleteMcpServerTarget, let hid = resolvedHostId {
                Button(OrbitL10n.tr("Delete"), role: .destructive) {
                    Task { @MainActor in await deleteMcpServer(hostId: hid, server: target) }
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) { deleteMcpServerTarget = nil }
        }
        .confirmationDialog(
            OrbitL10n.tr("Uninstall WASM Plugin?"),
            isPresented: Binding(
                get: { uninstallPluginTarget != nil },
                set: { if !$0 { uninstallPluginTarget = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let target = uninstallPluginTarget, let hid = resolvedHostId {
                Button(OrbitL10n.tr("Uninstall"), role: .destructive) {
                    Task { @MainActor in await uninstallPlugin(hostId: hid, pluginId: target.manifest.id) }
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) { uninstallPluginTarget = nil }
        }
        .confirmationDialog(
            OrbitL10n.tr("Delete IM Channel?"),
            isPresented: Binding(
                get: { deleteImChannelTarget != nil },
                set: { if !$0 { deleteImChannelTarget = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let target = deleteImChannelTarget, let hid = resolvedHostId {
                Button(OrbitL10n.tr("Delete"), role: .destructive) {
                    Task { @MainActor in await deleteImChannel(hostId: hid, channelId: target.channel_id) }
                }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) { deleteImChannelTarget = nil }
        }
    }

    private func applyRequestedSubTabIfNeeded() {
        guard let requestedSubTab else { return }
        switch requestedSubTab {
        case .wasmPlugins: activeTab = .wasmPlugins
        case .mcpServers: activeTab = .mcpServers
        case .imChannels: activeTab = .imChannels
        default: break
        }
    }

    // MARK: Tab 1 — WASM Plugins (Consumes Store Host-Scoped Cache)

    @ViewBuilder
    private func wasmPluginsSections(hostId: String) -> some View {
        let list = store.installedPlugins(forHostId: hostId)

        Section {
            HStack {
                Text(OrbitL10n.tr("Sandboxed WebAssembly plugins providing custom MCP tools, lifecycle hooks, and live UI slots."))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    isInstallPluginSheetOpen = true
                } label: {
                    Label(OrbitL10n.tr("Install Plugin…"), systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        } header: {
            Text(OrbitL10n.tr("WASM Extension Runtime"))
        }
        .orbitSettingsScrollAnchor("plugins.installSection", highlightedId: highlightedSettingId)

        Section {
            if list.isEmpty {
                Text(OrbitL10n.tr("No WASM plugins installed on this host."))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(list, id: \.manifest.id) { plugin in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 10) {
                            Toggle("", isOn: Binding(
                                get: { plugin.enabled },
                                set: { enabled in
                                    Task { @MainActor in
                                        await store.setPluginEnabled(
                                            pluginId: plugin.manifest.id,
                                            enabled: enabled,
                                            hostId: hostId
                                        )
                                    }
                                }
                            ))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)

                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(plugin.manifest.name)
                                        .font(.system(size: 13, weight: .semibold))
                                    OrbitSettingsStatusBadge(text: "v\(plugin.manifest.version)")
                                    if !plugin.manifest.mcpOps.isEmpty {
                                        OrbitSettingsStatusBadge(
                                            text: OrbitL10n.fmt("%d ops", plugin.manifest.mcpOps.count),
                                            tone: .info
                                        )
                                    }
                                    ForEach(plugin.manifest.uiSlots, id: \.title) { decl in
                                        OrbitSettingsStatusBadge(text: "\(pluginSlotLabel(decl.slot)): \(decl.title)", tone: .success)
                                    }
                                }
                                if !plugin.manifest.description.isEmpty {
                                    Text(plugin.manifest.description)
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                                HStack(spacing: 6) {
                                    let caps = plugin.manifest.capabilities
                                    if caps.fsReadGlobs.isEmpty && caps.httpDomains.isEmpty && caps.hookEvents.isEmpty {
                                        Text(OrbitL10n.tr("Pure sandbox (no FS or network grants)"))
                                            .font(.system(size: 10))
                                            .foregroundStyle(palette.fgMuted)
                                    } else {
                                        if !caps.fsReadGlobs.isEmpty {
                                            Text("FS: \(caps.fsReadGlobs.joined(separator: ", "))")
                                                .font(.system(size: 10, design: .monospaced))
                                                .foregroundStyle(palette.warning)
                                        }
                                        if !caps.httpDomains.isEmpty {
                                            Text("HTTP: \(caps.httpDomains.joined(separator: ", "))")
                                                .font(.system(size: 10, design: .monospaced))
                                                .foregroundStyle(palette.accentSky)
                                        }
                                    }
                                }
                            }
                            Spacer()
                            Button(OrbitL10n.tr("Inspect & Run…")) {
                                inspectingPlugin = plugin
                            }
                            .controlSize(.small)

                            Button(role: .destructive) {
                                uninstallPluginTarget = plugin
                            } label: {
                                Image(systemName: "trash")
                            }
                            .controlSize(.small)
                        }
                    }
                    .padding(.vertical, 3)
                }
            }
        } header: {
            Text(OrbitL10n.tr("Installed Plugins"))
        }
        .orbitSettingsScrollAnchor("plugins.title", highlightedId: highlightedSettingId)
    }

    // MARK: Tab 2 — MCP Servers

    @ViewBuilder
    private func mcpServersSections(hostId: String) -> some View {
        OrbitMcpServersSectionContent(
            workspaces: OrbitSettingsHostScope.workspaceOptions(for: hostId, store: store),
            mcpProjectScopeEnabled: $mcpProjectScopeEnabled,
            mcpProjectCwd: $mcpProjectCwd,
            mcpServers: mcpServers,
            probingServerId: probingServerId,
            liveProbeByServerId: liveProbeByServerId,
            expandedToolsServerId: $expandedToolsServerId,
            highlightedSettingId: highlightedSettingId,
            onAddServer: {
                editingMcpServer = nil
                isMcpEditorOpen = true
            },
            onToggleServer: { server, enabled in
                Task { @MainActor in await toggleMcpServer(hostId: hostId, server: server, enabled: enabled) }
            },
            onProbeServer: { server in
                Task { @MainActor in await probeMcpServer(hostId: hostId, server: server) }
            },
            onEditServer: { server in
                editingMcpServer = server
                isMcpEditorOpen = true
            },
            onDeleteServer: { server in
                deleteMcpServerTarget = server
            }
        )
    }

    // MARK: Tab 3 — IM Channels

    @ViewBuilder
    private func imChannelsSections(hostId: String) -> some View {
        OrbitImChannelsSectionContent(
            store: store,
            snapshot: imSnapshot,
            highlightedSettingId: highlightedSettingId,
            onAdd: {
                editingImChannel = nil
                isImEditorOpen = true
            },
            onTest: { testingImChannel = $0 },
            onEdit: {
                editingImChannel = $0
                isImEditorOpen = true
            },
            onDelete: { deleteImChannelTarget = $0 }
        )
    }

    // MARK: Formatting & RPCs

    private func pluginSlotLabel(_ slot: FfiOrbitPluginUiSlot) -> String {
        switch slot {
        case .sidePanelTab: return "Side Tab"
        case .stageCard: return "Stage Card"
        case .settingsPanel: return "Settings"
        }
    }

    private func loadActiveTab(hostId: String, forcePluginsReload: Bool) async {
        let capturedHostId = hostId
        errorMessage = nil
        switch activeTab {
        case .wasmPlugins:
            if forcePluginsReload {
                isLoading = true
                await reloadPluginsFromHost(hostId: capturedHostId)
                if isCurrentHost(capturedHostId) { isLoading = false }
            }
        case .mcpServers:
            isLoading = true
            await loadMcpServers(hostId: capturedHostId)
            if isCurrentHost(capturedHostId) { isLoading = false }
        case .imChannels:
            isLoading = true
            await loadImChannels(hostId: capturedHostId)
            if isCurrentHost(capturedHostId) { isLoading = false }
        }
    }

    private func loadMcpServers(hostId: String) async {
        let capturedHostId = hostId
        let capturedCwd = effectiveMcpCwd
        guard let core = store.session?.core else { return }
        do {
            let loaded = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.listExternalMcpServers(hostId: capturedHostId, cwd: capturedCwd)
            }
            guard !Task.isCancelled, isCurrentHost(capturedHostId), effectiveMcpCwd == capturedCwd else { return }
            mcpServers = loaded
        } catch is CancellationError {
            return
        } catch {
            guard isCurrentHost(capturedHostId), effectiveMcpCwd == capturedCwd else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func toggleMcpServer(hostId: String, server: FfiExternalMcpServerRecord, enabled: Bool) async {
        let capturedHostId = hostId
        let capturedCwd = effectiveMcpCwd
        guard let core = store.session?.core else { return }
        do {
            let updated = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.toggleExternalMcpServer(hostId: capturedHostId, serverId: server.id, enabled: enabled, cwd: capturedCwd)
            }
            guard isCurrentHost(capturedHostId), effectiveMcpCwd == capturedCwd else { return }
            mcpServers = updated
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func probeMcpServer(hostId: String, server: FfiExternalMcpServerRecord) async {
        let capturedHostId = hostId
        let capturedCwd = effectiveMcpCwd
        guard let desktop = store.session?.desktop else { return }
        probingServerId = server.id
        defer {
            if isCurrentHost(capturedHostId) && probingServerId == server.id {
                probingServerId = nil
            }
        }
        do {
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.probeExternalMcpServerJson(hostId: capturedHostId, serverId: server.id, cwd: capturedCwd)
            }
            guard !Task.isCancelled, isCurrentHost(capturedHostId), effectiveMcpCwd == capturedCwd else { return }
            if let data = raw.data(using: .utf8) {
                let decoded = try JSONDecoder().decode(OrbitWireMcpProbeResult.self, from: data)
                liveProbeByServerId[server.id] = decoded
                if decoded.ok {
                    expandedToolsServerId = server.id
                    store.showToast(
                        OrbitL10n.fmt("MCP server ready (%d tools)", decoded.tools?.count ?? 0),
                        style: .success
                    )
                } else {
                    store.showToast(decoded.error ?? OrbitL10n.tr("MCP probe failed"), style: .error)
                }
            }
        } catch is CancellationError {
            return
        } catch {
            guard isCurrentHost(capturedHostId), effectiveMcpCwd == capturedCwd else { return }
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func saveMcpServer(hostId: String, req: OrbitWireUpsertExternalMcpServerRequest) async throws {
        let capturedHostId = hostId
        guard let desktop = store.session?.desktop else { return }
        let encoded = try JSONEncoder().encode(req)
        guard let json = String(data: encoded, encoding: .utf8) else { return }
        _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
            try desktop.upsertExternalMcpServerJson(reqJson: json)
        }
        guard isCurrentHost(capturedHostId) else { return }
        await loadMcpServers(hostId: capturedHostId)
        guard isCurrentHost(capturedHostId) else { return }
        store.showToast(OrbitL10n.tr("Saved MCP server"), style: .success)
    }

    private func deleteMcpServer(hostId: String, server: FfiExternalMcpServerRecord) async {
        let capturedHostId = hostId
        let capturedCwd = effectiveMcpCwd
        guard let desktop = store.session?.desktop else { return }
        defer {
            if isCurrentHost(capturedHostId) {
                deleteMcpServerTarget = nil
            }
        }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.deleteExternalMcpServerJson(hostId: capturedHostId, serverId: server.id, cwd: capturedCwd)
            }
            guard isCurrentHost(capturedHostId) else { return }
            await loadMcpServers(hostId: capturedHostId)
            guard isCurrentHost(capturedHostId) else { return }
            store.showToast(OrbitL10n.tr("Deleted MCP server"), style: .info)
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func reloadPluginsFromHost(hostId: String) async {
        let capturedHostId = hostId
        guard let core = store.session?.core else { return }
        do {
            let list = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.listPlugins(hostId: capturedHostId)
            }
            guard !Task.isCancelled else { return }
            store.installedPluginsByHost[capturedHostId] = list
        } catch is CancellationError {
            return
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func installPlugin(hostId: String, sourcePath: String, enable: Bool) async throws {
        let capturedHostId = hostId
        guard let desktop = store.session?.desktop else { return }
        _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
            try desktop.installPluginJson(hostId: capturedHostId, sourcePath: sourcePath, enable: enable)
        }
        await reloadPluginsFromHost(hostId: capturedHostId)
        guard isCurrentHost(capturedHostId) else { return }
        store.showToast(OrbitL10n.tr("Installed WASM plugin"), style: .success)
    }

    private func uninstallPlugin(hostId: String, pluginId: String) async {
        let capturedHostId = hostId
        guard let desktop = store.session?.desktop else { return }
        defer {
            if isCurrentHost(capturedHostId) {
                uninstallPluginTarget = nil
            }
        }
        do {
            try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.uninstallPlugin(hostId: capturedHostId, pluginId: pluginId)
            }
            await reloadPluginsFromHost(hostId: capturedHostId)
            guard isCurrentHost(capturedHostId) else { return }
            store.showToast(OrbitL10n.tr("Uninstalled plugin"), style: .info)
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func loadImChannels(hostId: String) async {
        let capturedHostId = hostId
        guard let desktop = store.session?.desktop else { return }
        do {
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.listImChannelsJson(hostId: capturedHostId)
            }
            guard !Task.isCancelled, isCurrentHost(capturedHostId) else { return }
            if let data = raw.data(using: .utf8) {
                imSnapshot = try JSONDecoder().decode(OrbitWireImChannelsSnapshot.self, from: data)
            }
        } catch is CancellationError {
            return
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func saveImChannel(hostId: String, req: OrbitWireUpsertImChannelRequest) async throws {
        let capturedHostId = hostId
        guard let desktop = store.session?.desktop else { return }
        let encoded = try JSONEncoder().encode(req)
        guard let json = String(data: encoded, encoding: .utf8) else { return }
        let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
            try desktop.upsertImChannelJson(hostId: capturedHostId, reqJson: json)
        }
        guard isCurrentHost(capturedHostId) else { return }
        if let data = raw.data(using: .utf8) {
            imSnapshot = try JSONDecoder().decode(OrbitWireImChannelsSnapshot.self, from: data)
        }
        store.showToast(OrbitL10n.tr("Saved IM channel"), style: .success)
    }

    private func deleteImChannel(hostId: String, channelId: String) async {
        let capturedHostId = hostId
        guard let desktop = store.session?.desktop else { return }
        defer {
            if isCurrentHost(capturedHostId) {
                deleteImChannelTarget = nil
            }
        }
        do {
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.deleteImChannelJson(hostId: capturedHostId, channelId: channelId)
            }
            guard isCurrentHost(capturedHostId) else { return }
            if let data = raw.data(using: .utf8) {
                imSnapshot = try JSONDecoder().decode(OrbitWireImChannelsSnapshot.self, from: data)
            }
            store.showToast(OrbitL10n.tr("Deleted IM channel"), style: .info)
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }
}
