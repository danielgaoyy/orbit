import SwiftUI

// MARK: - Group 4 · 4. Plugins

struct OrbitSettingsPluginsPage: View {
    @ObservedObject var store: OrbitIosStore
    let hostId: String
    let rootEpoch: UInt64
    let focusKey: String?

    @Environment(\.orbitPalette) private var palette
    @State private var plugins: [FfiInstalledPlugin] = []
    @State private var togglingIds: Set<String> = []
    @State private var mutationTasks: [String: Task<Void, Never>] = [:]
    @State private var isLoading = false
    @State private var errorMessage: String? = nil
    @State private var loadNonce: UInt64 = 0
    @State private var requestGeneration: UInt64 = 0
    @State private var loadedScope: OrbitExtensionRequestScope?

    private static let rowInsets = EdgeInsets(top: 12, leading: OrbitSpacing.lg, bottom: 12, trailing: OrbitSpacing.lg)

    private var currentScope: OrbitExtensionRequestScope {
        OrbitExtensionRequestScope(
            hostId: hostId,
            rootEpoch: rootEpoch,
            hostEpoch: store.hostSelectionEpoch,
            cwd: nil
        )
    }

    var body: some View {
        let scope = currentScope

        List {
            if let errorMessage, !errorMessage.isEmpty {
                Section {
                    OrbitSubpageErrorRow(message: errorMessage)
                        .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                }
            }

            if isLoading && plugins.isEmpty {
                Section {
                    OrbitSubpageLoadingRow(message: OrbitL10n.tr("Loading plugins…"))
                        .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                }
            } else if plugins.isEmpty && (errorMessage == nil || errorMessage?.isEmpty == true) {
                Section {
                    OrbitSubpageEmptyRow(
                        icon: "puzzlepiece.extension",
                        title: OrbitL10n.tr("No plugins installed"),
                        subtitle: OrbitL10n.tr("WASM plugins installed under $ORBIT_HOME/plugins on this host appear here.")
                    )
                    .orbitSubpageRowSurface(palette, focusKey: "plugins", activeFocusKey: focusKey, insets: Self.rowInsets)
                }
            } else if !plugins.isEmpty {
                Section {
                    ForEach(Array(plugins.enumerated()), id: \.element.manifest.id) { idx, plugin in
                        pluginRow(plugin)
                            .orbitSubpageRowSurface(
                                palette,
                                focusKey: idx == 0 ? "plugins" : nil,
                                activeFocusKey: focusKey,
                                insets: Self.rowInsets
                            )
                    }
                } header: {
                    OrbitSubpageSectionHeader(
                        title: OrbitL10n.fmt("%d Installed", plugins.count)
                    )
                }
            }
        }
        .orbitSubpageListStyle(palette)
        .navigationTitle(OrbitL10n.tr("Plugins"))
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            await OrbitSettingsRefreshHelper.settle {
                await reloadPlugins(showSpinnerIfEmpty: false, expectedScope: currentScope)
            }
        }
        .task(id: scope) {
            if loadedScope != scope {
                cancelAllMutationTasks()
                requestGeneration &+= 1
                loadedScope = scope
                plugins = []
                togglingIds = []
                errorMessage = nil
            }
            await reloadPlugins(showSpinnerIfEmpty: plugins.isEmpty, expectedScope: scope)
        }
        .onDisappear {
            cancelAllMutationTasks()
            requestGeneration &+= 1
            loadNonce &+= 1
            togglingIds = []
            isLoading = false
        }
    }

    private func pluginRow(_ plugin: FfiInstalledPlugin) -> some View {
        let pluginId = plugin.manifest.id
        let isBusy = togglingIds.contains(pluginId)
        let toolCount = plugin.manifest.mcpOps.count
        let hookCount = plugin.manifest.capabilities.hookEvents.count

        return HStack(alignment: .center, spacing: OrbitSpacing.md) {
            VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                HStack(spacing: 6) {
                    Text(plugin.manifest.name)
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)

                    Text("v\(plugin.manifest.version)")
                        .font(OrbitTypography.code())
                        .foregroundStyle(palette.fgMuted)
                        .monospacedDigit()
                        .fixedSize()
                }

                if !plugin.manifest.description.isEmpty {
                    Text(plugin.manifest.description)
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(2)
                }

                HStack(spacing: OrbitSpacing.sm) {
                    Text(OrbitL10n.fmt("%d tools · %d hooks", toolCount, hookCount))
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .monospacedDigit()

                    if !plugin.manifest.capabilities.httpDomains.isEmpty {
                        Text(OrbitL10n.fmt("%d domains", plugin.manifest.capabilities.httpDomains.count))
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .monospacedDigit()
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if isBusy {
                OrbitSpinnerRingView(color: palette.fgSecondary, size: 16)
                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                    .accessibilityLabel(OrbitL10n.tr("Loading…"))
            } else {
                Toggle(OrbitL10n.fmt("Enable %@", plugin.manifest.name), isOn: Binding(
                    get: { plugin.enabled },
                    set: { next in
                        startTogglePlugin(plugin, enabled: next)
                    }
                ))
                .labelsHidden()
                .fixedSize()
                .tint(palette.direct)
                .frame(minHeight: OrbitSpacing.hitTarget)
            }
        }
    }

    @MainActor
    private func cancelAllMutationTasks() {
        for task in mutationTasks.values {
            task.cancel()
        }
        mutationTasks.removeAll()
    }

    @MainActor
    private func reloadPlugins(showSpinnerIfEmpty: Bool, expectedScope: OrbitExtensionRequestScope) async {
        loadNonce &+= 1
        let nonce = loadNonce
        let generation = requestGeneration
        if showSpinnerIfEmpty && plugins.isEmpty {
            isLoading = true
        }
        defer {
            if loadNonce == nonce, requestGeneration == generation {
                isLoading = false
            }
        }
        errorMessage = nil
        let outcome = await store.fetchPlugins(hostId: expectedScope.hostId)
        guard !Task.isCancelled,
              loadNonce == nonce,
              requestGeneration == generation,
              loadedScope == expectedScope,
              currentScope == expectedScope else { return }
        switch outcome {
        case .success(let items):
            plugins = items
        case .stale:
            break
        case .failure(let msg):
            errorMessage = msg
        }
    }

    @MainActor
    private func startTogglePlugin(_ plugin: FfiInstalledPlugin, enabled: Bool) {
        let scope = currentScope
        let pluginId = plugin.manifest.id
        guard loadedScope == scope, !togglingIds.contains(pluginId) else { return }
        mutationTasks[pluginId] = Task { @MainActor in
            await togglePlugin(plugin, enabled: enabled, scope: scope)
        }
    }

    @MainActor
    private func togglePlugin(
        _ plugin: FfiInstalledPlugin,
        enabled: Bool,
        scope: OrbitExtensionRequestScope
    ) async {
        let pluginId = plugin.manifest.id
        let generation = requestGeneration
        guard loadedScope == scope, !togglingIds.contains(pluginId) else { return }
        togglingIds.insert(pluginId)
        defer {
            if requestGeneration == generation {
                togglingIds.remove(pluginId)
                mutationTasks.removeValue(forKey: pluginId)
            }
        }
        OrbitHaptics.trigger(.selection)
        let outcome = await store.setPluginEnabled(hostId: scope.hostId, pluginId: pluginId, enabled: enabled)
        guard !Task.isCancelled,
              requestGeneration == generation,
              loadedScope == scope,
              currentScope == scope else { return }
        switch outcome {
        case .success:
            if let idx = plugins.firstIndex(where: { $0.manifest.id == pluginId }) {
                plugins[idx].enabled = enabled
            }
            store.showToast(
                enabled
                    ? OrbitL10n.fmt("Enabled %@", plugin.manifest.name)
                    : OrbitL10n.fmt("Disabled %@", plugin.manifest.name)
            )
        case .stale:
            break
        case .failure(let msg):
            OrbitHaptics.trigger(.warning)
            store.showToast(msg, isWarning: true)
        }
    }
}

// MARK: - Group 4 · 5. OS Sandbox (Read-Only)

struct OrbitSettingsSandboxPage: View {
    @ObservedObject var store: OrbitIosStore
    let hostId: String
    let rootEpoch: UInt64
    let focusKey: String?

    @Environment(\.orbitPalette) private var palette
    @State private var policy: FfiSandboxPolicy? = nil
    @State private var hasLoaded = false
    @State private var isLoading = false
    @State private var errorMessage: String? = nil
    @State private var loadNonce: UInt64 = 0
    @State private var requestGeneration: UInt64 = 0
    @State private var loadedScope: OrbitExtensionRequestScope?

    private static let rowInsets = EdgeInsets(top: 12, leading: OrbitSpacing.lg, bottom: 12, trailing: OrbitSpacing.lg)
    private static let pathRowInsets = EdgeInsets(top: 10, leading: OrbitSpacing.lg, bottom: 10, trailing: OrbitSpacing.lg)

    private var currentScope: OrbitExtensionRequestScope {
        OrbitExtensionRequestScope(
            hostId: hostId,
            rootEpoch: rootEpoch,
            hostEpoch: store.hostSelectionEpoch,
            cwd: nil
        )
    }

    var body: some View {
        let scope = currentScope

        List {
            Section {
                OrbitReadOnlyBannerRow(
                    message: OrbitL10n.tr("Configured on the host daemon to enforce filesystem & network boundaries.")
                )
                .orbitSubpageClearRow(insets: EdgeInsets(top: OrbitSpacing.xs, leading: 2, bottom: OrbitSpacing.xs, trailing: 2))
            }

            if let errorMessage, !errorMessage.isEmpty {
                Section {
                    OrbitSubpageErrorRow(message: errorMessage)
                        .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                }
            }

            if isLoading && !hasLoaded {
                Section {
                    OrbitSubpageLoadingRow(message: OrbitL10n.tr("Loading OS sandbox policy…"))
                        .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                }
            } else if let policy {
                Section {
                    summaryRow(
                        label: OrbitL10n.tr("Sandbox Mode"),
                        value: sandboxModeLabel(policy.mode),
                        tone: sandboxModeTone(policy.mode)
                    )
                    .orbitSubpageRowSurface(palette, focusKey: "sandbox", activeFocusKey: focusKey, insets: Self.rowInsets)

                    summaryRow(
                        label: OrbitL10n.tr("Network Access"),
                        value: policy.allowNetwork ? OrbitL10n.tr("Allowed") : OrbitL10n.tr("Blocked"),
                        tone: policy.allowNetwork ? palette.warning : palette.direct
                    )
                    .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
                } header: {
                    OrbitSubpageSectionHeader(title: OrbitL10n.tr("Policy Overview"))
                }

                pathListSection(
                    title: OrbitL10n.tr("Writable Roots"),
                    items: policy.writableRoots,
                    emptyText: OrbitL10n.tr("No extra writable roots configured.")
                )

                pathListSection(
                    title: OrbitL10n.tr("Denied Read Paths"),
                    items: policy.deniedReadPaths,
                    emptyText: OrbitL10n.tr("Default credential paths protected by host policy.")
                )

                if !policy.allowedDomains.isEmpty {
                    pathListSection(
                        title: OrbitL10n.tr("Allowed Domains"),
                        items: policy.allowedDomains,
                        emptyText: ""
                    )
                }

                if !policy.deniedDomains.isEmpty {
                    pathListSection(
                        title: OrbitL10n.tr("Denied Domains"),
                        items: policy.deniedDomains,
                        emptyText: ""
                    )
                }
            } else if errorMessage == nil || errorMessage?.isEmpty == true {
                Section {
                    OrbitSubpageEmptyRow(
                        icon: "lock.shield",
                        title: OrbitL10n.tr("OS Sandbox Disabled"),
                        subtitle: OrbitL10n.tr("No explicit OS-level sandbox policy is active on this host.")
                    )
                    .orbitSubpageRowSurface(palette, focusKey: "sandbox", activeFocusKey: focusKey, insets: Self.rowInsets)
                }
            }
        }
        .orbitSubpageListStyle(palette)
        .navigationTitle(OrbitL10n.tr("OS Sandbox"))
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            await OrbitSettingsRefreshHelper.settle {
                await reloadSandbox(showSpinnerIfEmpty: false, expectedScope: currentScope)
            }
        }
        .task(id: scope) {
            if loadedScope != scope {
                requestGeneration &+= 1
                loadedScope = scope
                policy = nil
                hasLoaded = false
                errorMessage = nil
            }
            await reloadSandbox(showSpinnerIfEmpty: !hasLoaded, expectedScope: scope)
        }
        .onDisappear {
            requestGeneration &+= 1
            loadNonce &+= 1
            isLoading = false
        }
    }

    private func summaryRow(label: String, value: String, tone: Color) -> some View {
        HStack(spacing: OrbitSpacing.md) {
            Text(label)
                .font(OrbitTypography.subhead(.medium))
                .foregroundStyle(palette.fgPrimary)
            Spacer(minLength: OrbitSpacing.sm)
            Text(value)
                .font(OrbitTypography.meta(.semibold))
                .foregroundStyle(tone)
                .padding(.horizontal, 9)
                .padding(.vertical, 3)
                .background(tone.opacity(0.14), in: Capsule())
                .fixedSize()
        }
        .accessibilityElement(children: .combine)
    }

    private func pathListSection(title: String, items: [String], emptyText: String) -> some View {
        let stableEntries = orbitStableItems(items) { $0 }
        return Section {
            if stableEntries.isEmpty {
                Text(emptyText)
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgMuted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .orbitSubpageRowSurface(palette, insets: Self.rowInsets)
            } else {
                ForEach(stableEntries) { entry in
                    Text(entry.value)
                        .font(OrbitTypography.code())
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .orbitSubpageRowSurface(palette, insets: Self.pathRowInsets)
                }
            }
        } header: {
            OrbitSubpageSectionHeader(title: title)
        }
    }

    @MainActor
    private func reloadSandbox(showSpinnerIfEmpty: Bool, expectedScope: OrbitExtensionRequestScope) async {
        loadNonce &+= 1
        let nonce = loadNonce
        let generation = requestGeneration
        if showSpinnerIfEmpty && !hasLoaded {
            isLoading = true
        }
        defer {
            if loadNonce == nonce, requestGeneration == generation {
                isLoading = false
            }
        }
        errorMessage = nil
        let outcome = await store.fetchSandboxConfig(hostId: expectedScope.hostId)
        guard !Task.isCancelled,
              loadNonce == nonce,
              requestGeneration == generation,
              loadedScope == expectedScope,
              currentScope == expectedScope else { return }
        hasLoaded = true
        switch outcome {
        case .success(let cfg):
            policy = cfg
        case .stale:
            break
        case .failure(let msg):
            errorMessage = msg
        }
    }

    private func sandboxModeLabel(_ mode: FfiSandboxMode) -> String {
        switch mode {
        case .off: return OrbitL10n.tr("Off")
        case .workspaceWrite: return OrbitL10n.tr("Workspace Write")
        case .strictReadOnly: return OrbitL10n.tr("Strict Read-Only")
        }
    }

    private func sandboxModeTone(_ mode: FfiSandboxMode) -> Color {
        switch mode {
        case .off: return palette.fgMuted
        case .workspaceWrite: return palette.accentSky
        case .strictReadOnly: return palette.direct
        }
    }
}
