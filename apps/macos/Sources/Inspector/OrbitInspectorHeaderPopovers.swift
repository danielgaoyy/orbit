import AppKit
import Foundation
import OrbitAppleLogic
import SwiftUI

// MARK: - Conditional Inspector Header Services & Plugins Popovers (`0pt` when empty!)

enum OrbitInspectorHeaderScopeResolver {
    @MainActor
    static func focusedTab(in store: OrbitMacAppStore) -> OrbitSidePanelTab? {
        if store.workbench.focusedInspectorSlot == 1, let split = store.sidePanel.splitSecondaryTab {
            return split
        }
        return store.sidePanel.activeTab
    }

    @MainActor
    static func scopedScripts(in store: OrbitMacAppStore) -> (scope: OrbitInspectorTabScopeContext, scripts: [FfiWorkspaceScriptInfo]) {
        let tab = focusedTab(in: store)
        let scope = OrbitInspectorTabScopeContext.resolve(tab: tab, store: store)
        if let wsId = scope.workspaceId, !wsId.isEmpty {
            let keyed = store.workspaceScripts(hostId: scope.hostId, workspaceId: wsId)
            if !keyed.isEmpty {
                return (scope, keyed)
            }
        }
        if scope.matchesActiveStoreHostAndCwd(store),
           scope.workspaceId == nil || scope.workspaceId == store.activeWorkspaceId {
            return (scope, store.activeWorkspaceScripts)
        }
        return (scope, [])
    }

    @MainActor
    static func scopedUiPlugins(in store: OrbitMacAppStore) -> (scope: OrbitInspectorTabScopeContext, plugins: [FfiInstalledPlugin]) {
        let tab = focusedTab(in: store)
        let scope = OrbitInspectorTabScopeContext.resolve(tab: tab, store: store)
        let hostPlugins: [FfiInstalledPlugin] = {
            if !scope.hostId.isEmpty, let cached = store.installedPluginsByHost[scope.hostId] {
                return cached
            }
            if scope.matchesActiveStoreHost(store) {
                return store.installedPlugins
            }
            return []
        }()
        let uiPlugins = hostPlugins.filter { plugin in
            plugin.enabled && plugin.manifest.uiSlots.contains(where: {
                $0.slot == .sidePanelTab || $0.slot == .stageCard
            })
        }
        return (scope, uiPlugins)
    }
}

struct OrbitInspectorServicesHeaderButton: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    @Environment(\.orbitPalette) private var palette
    @State private var showServicesPopover: Bool = false

    var body: some View {
        let resolved = OrbitInspectorHeaderScopeResolver.scopedScripts(in: store)
        let scripts = resolved.scripts
        // Strictly conditional: 0pt when 0 workspace scripts exist (matching Tauri!)
        if !scripts.isEmpty {
            let runningCount = scripts.filter { $0.status == .running }.count
            Button {
                showServicesPopover.toggle()
            } label: {
                HStack(spacing: 4) {
                    Circle()
                        .fill(runningCount > 0 ? palette.direct : palette.fgFaint)
                        .frame(width: 6, height: 6)
                    Text("\(runningCount)/\(scripts.count)")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(runningCount > 0 ? palette.fgPrimary : palette.fgMuted)
                }
                .padding(.horizontal, 6)
                .frame(height: 22)
                .background(
                    showServicesPopover ? palette.activeRowFill : palette.subtleFill,
                    in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                )
            }
            .buttonStyle(.plain)
            .help(OrbitL10n.tr("Workspace Services"))
            .popover(isPresented: $showServicesPopover, arrowEdge: .bottom) {
                OrbitMacInspectorServicesPopover(
                    store: store,
                    preferences: preferences,
                    scope: resolved.scope,
                    scripts: scripts
                ) {
                    showServicesPopover = false
                }
            }
        }
    }
}

struct OrbitInspectorPluginsHeaderButton: View {
    @Bindable var store: OrbitMacAppStore
    @Environment(\.orbitPalette) private var palette
    @State private var showPluginsPopover: Bool = false

    var body: some View {
        let resolved = OrbitInspectorHeaderScopeResolver.scopedUiPlugins(in: store)
        if !resolved.plugins.isEmpty {
            OrbitInspectorIconButton(
                systemName: "puzzlepiece.extension",
                palette: palette,
                isActive: showPluginsPopover,
                size: 22,
                iconSize: 11,
                tooltip: OrbitL10n.tr("Workspace Plugins")
            ) {
                showPluginsPopover.toggle()
            }
            .popover(isPresented: $showPluginsPopover, arrowEdge: .bottom) {
                OrbitMacWorkspacePluginsPopover(
                    store: store,
                    tab: OrbitInspectorHeaderScopeResolver.focusedTab(in: store),
                    paneSlot: store.workbench.focusedInspectorSlot
                )
            }
        }
    }
}

/// Compact overflow menu used when the Inspector width drops below `380pt`, collapsing
/// Services, Plugins, and Split Pane controls so the tab bar remains calm and navigable at 320pt.
struct OrbitInspectorNarrowHeaderOverflowButton: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let openTabs: [OrbitSidePanelTab]
    let activeTab: OrbitSidePanelTab?
    let secondaryTab: OrbitSidePanelTab?
    let canSplitAtCurrentWidth: Bool
    let palette: OrbitPalette
    let onToggleSplit: () -> Void

    @State private var showServicesPopover: Bool = false
    @State private var showPluginsPopover: Bool = false

    var body: some View {
        let resolvedScripts = OrbitInspectorHeaderScopeResolver.scopedScripts(in: store)
        let resolvedPlugins = OrbitInspectorHeaderScopeResolver.scopedUiPlugins(in: store)
        let hasSplitItem = openTabs.count > 1 && (secondaryTab != nil || canSplitAtCurrentWidth)
        let hasAnyItem = !resolvedScripts.scripts.isEmpty || !resolvedPlugins.plugins.isEmpty || hasSplitItem

        if hasAnyItem {
            Menu {
                if !resolvedScripts.scripts.isEmpty {
                    let runningCount = resolvedScripts.scripts.filter { $0.status == .running }.count
                    Button {
                        showServicesPopover = true
                    } label: {
                        Label(
                            OrbitL10n.fmt("Services (%d/%d)", runningCount, resolvedScripts.scripts.count),
                            systemImage: OrbitMacInspectorView.iconName(for: .scripts)
                        )
                    }
                }
                if !resolvedPlugins.plugins.isEmpty {
                    Button {
                        showPluginsPopover = true
                    } label: {
                        Label(
                            OrbitL10n.fmt("Plugins (%d)", resolvedPlugins.plugins.count),
                            systemImage: "puzzlepiece.extension"
                        )
                    }
                }
                if hasSplitItem {
                    if !resolvedScripts.scripts.isEmpty || !resolvedPlugins.plugins.isEmpty {
                        Divider()
                    }
                    Button {
                        onToggleSplit()
                    } label: {
                        Label(
                            secondaryTab != nil ? OrbitL10n.tr("Close Split Pane") : OrbitL10n.tr("Split Active Tab"),
                            systemImage: secondaryTab != nil ? "rectangle.split.2x1.fill" : "rectangle.split.2x1"
                        )
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(OrbitL10n.tr("More Panel Controls"))
            .popover(isPresented: $showServicesPopover, arrowEdge: .bottom) {
                OrbitMacInspectorServicesPopover(
                    store: store,
                    preferences: preferences,
                    scope: resolvedScripts.scope,
                    scripts: resolvedScripts.scripts
                ) {
                    showServicesPopover = false
                }
            }
            .popover(isPresented: $showPluginsPopover, arrowEdge: .bottom) {
                OrbitMacWorkspacePluginsPopover(
                    store: store,
                    tab: OrbitInspectorHeaderScopeResolver.focusedTab(in: store),
                    paneSlot: store.workbench.focusedInspectorSlot
                )
            }
        }
    }
}

struct OrbitMacInspectorServicesPopover: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let scope: OrbitInspectorTabScopeContext
    let scripts: [FfiWorkspaceScriptInfo]
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)

        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(OrbitL10n.tr("Workspace Services"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                Button(OrbitL10n.tr("Open Tab")) {
                    onDismiss()
                    scope.openInspectorTab(.scripts, title: OrbitL10n.tr("Services"), store: store)
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.fgSecondary)
            }

            OrbitMacHairline()

            ScrollView {
                VStack(spacing: 6) {
                    ForEach(scripts, id: \.name) { script in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(statusColor(script.status, palette: palette))
                                    .frame(width: 6, height: 6)
                                Text(script.name)
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(palette.fgPrimary)
                                    .lineLimit(1)
                                if let port = script.port {
                                    Text(":\(port)")
                                        .font(.system(size: 11, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(palette.fgMuted)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1)
                                        .background(palette.subtleFill, in: Capsule())
                                }
                                Spacer(minLength: 4)
                                if let tid = script.terminalId, !tid.isEmpty {
                                    Button(OrbitL10n.tr("Logs")) {
                                        onDismiss()
                                        scope.openInspectorTab(.terminal, title: script.name, targetId: tid, store: store)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                }
                                if let wsId = scope.workspaceId, !wsId.isEmpty {
                                    Button(script.status == .running ? OrbitL10n.tr("Stop") : OrbitL10n.tr("Start")) {
                                        if script.status == .running {
                                            store.stopWorkspaceScript(
                                                name: script.name,
                                                hostId: scope.hostId,
                                                workspaceId: wsId
                                            )
                                        } else {
                                            store.startWorkspaceScript(
                                                name: script.name,
                                                hostId: scope.hostId,
                                                workspaceId: wsId
                                            )
                                        }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                }
                            }

                            if script.status == .running,
                               let targetUrl = script.proxyUrl ?? script.port.map({ "http://127.0.0.1:\($0)" }) {
                                HStack(spacing: 6) {
                                    Button {
                                        openServiceUrl(script: script, fallbackUrl: targetUrl, scope: scope)
                                    } label: {
                                        Label(targetUrl, systemImage: scope.isLocalHost ? "globe" : "lock.shield")
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(palette.fgSecondary)
                                            .lineLimit(1)
                                    }
                                    .buttonStyle(.plain)
                                    Spacer()
                                    OrbitInspectorIconButton(
                                        systemName: "doc.on.doc",
                                        palette: palette,
                                        size: 20,
                                        iconSize: 11,
                                        tooltip: OrbitL10n.tr("Copy URL")
                                    ) {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(targetUrl, forType: .string)
                                        store.showToast(OrbitL10n.tr("Copied service URL"), style: .info)
                                    }
                                }
                            } else {
                                Text(script.command)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(palette.fgFaint)
                                    .lineLimit(1)
                            }

                            if let err = script.lastError, !err.isEmpty {
                                Text(err)
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.danger)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .help(err)
                            }
                        }
                        .padding(8)
                        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
            }
            .frame(maxHeight: 280)
        }
        .padding(12)
        .frame(width: 280)
        .background(palette.drawer)
        .environment(\.orbitPalette, palette)
    }

    private func statusColor(_ status: FfiWorkspaceScriptStatus, palette: OrbitPalette) -> Color {
        switch status {
        case .running: return palette.direct
        case .failed: return palette.danger
        case .stopped: return palette.fgFaint
        }
    }

    private func openServiceUrl(
        script: FfiWorkspaceScriptInfo,
        fallbackUrl: String,
        scope: OrbitInspectorTabScopeContext
    ) {
        onDismiss()
        if !scope.isLocalHost, !scope.hostId.isEmpty, let port = script.port {
            Task { @MainActor in
                let proxyHost = script.proxyUrl.flatMap { URL(string: $0)?.host }
                if let tunneled = await store.openRemotePreviewTunnel(
                    hostId: scope.hostId,
                    port: port,
                    proxyHost: proxyHost
                ) {
                    scope.openInspectorTab(.browser, title: script.name, targetId: tunneled, store: store)
                }
            }
        } else {
            scope.openInspectorTab(.browser, title: script.name, targetId: fallbackUrl, store: store)
        }
    }
}
