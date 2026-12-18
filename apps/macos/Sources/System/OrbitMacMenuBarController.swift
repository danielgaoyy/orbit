import AppKit
import Observation
import SwiftUI

// MARK: - Raycast-Style MenuBar Status Item & Translucent HUD Popover

@MainActor
final class OrbitMacMenuBarController: NSObject {
    private let store: OrbitMacAppStore
    private let preferences: OrbitMacWindowPreferences
    private let onOpenWorkspace: () -> Void
    private let onOpenQuickPrompt: () -> Void
    private let onOpenCommandPalette: () -> Void
    private let onOpenSettings: () -> Void
    private let onCheckForUpdates: () -> Void

    private var statusItem: NSStatusItem?
    private let popover = NSPopover()
    private var observationToken: UInt64 = 0

    init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        onOpenWorkspace: @escaping () -> Void,
        onOpenQuickPrompt: @escaping () -> Void,
        onOpenCommandPalette: @escaping () -> Void,
        onOpenSettings: @escaping () -> Void,
        onCheckForUpdates: @escaping () -> Void
    ) {
        self.store = store
        self.preferences = preferences
        self.onOpenWorkspace = onOpenWorkspace
        self.onOpenQuickPrompt = onOpenQuickPrompt
        self.onOpenCommandPalette = onOpenCommandPalette
        self.onOpenSettings = onOpenSettings
        self.onCheckForUpdates = onCheckForUpdates
        super.init()
    }

    func install() {
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            if let trayImage = loadTrayTemplateImage() {
                button.image = trayImage
            } else {
                button.image = NSImage(systemSymbolName: "circle.hexagongrid.fill", accessibilityDescription: "Orbit")
            }
            button.imagePosition = .imageLeading
            button.target = self
            button.action = #selector(togglePopover(_:))
        }
        statusItem = item

        popover.behavior = .transient
        popover.animates = true
        popover.contentSize = NSSize(width: 340, height: 420)
        popover.contentViewController = NSHostingController(
            rootView: OrbitMacMenuBarHUDView(
                store: store,
                preferences: preferences,
                onDismiss: { [weak self] in self?.popover.performClose(nil) },
                onOpenWorkspace: { [weak self] in
                    self?.popover.performClose(nil)
                    self?.onOpenWorkspace()
                },
                onOpenQuickPrompt: { [weak self] in
                    self?.popover.performClose(nil)
                    self?.onOpenQuickPrompt()
                },
                onOpenCommandPalette: { [weak self] in
                    self?.popover.performClose(nil)
                    self?.onOpenCommandPalette()
                },
                onOpenSettings: { [weak self] in
                    self?.popover.performClose(nil)
                    self?.onOpenSettings()
                },
                onCheckForUpdates: { [weak self] in
                    self?.popover.performClose(nil)
                    self?.onCheckForUpdates()
                }
            )
        )

        observationToken &+= 1
        observePendingBadge(token: observationToken)
    }

    func teardown() {
        observationToken &+= 1
        popover.performClose(nil)
        if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }
    }

    @objc private func togglePopover(_ sender: Any?) {
        guard let button = statusItem?.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    private func observePendingBadge(token: UInt64) {
        guard token == observationToken else { return }
        withObservationTracking {
            _ = store.fleet.hosts
            _ = store.fleet.sidebar
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.observationToken == token else { return }
                self.updateStatusBadge()
                self.observePendingBadge(token: token)
            }
        }
        updateStatusBadge()
    }

    private func updateStatusBadge() {
        let pendingCount = store.totalPendingApprovalCount
        statusItem?.button?.title = pendingCount > 0 ? " \(pendingCount)" : ""
        NSApp.dockTile.badgeLabel = pendingCount > 0 ? "\(pendingCount)" : nil
    }

    private func loadTrayTemplateImage() -> NSImage? {
        if let url = Bundle.main.url(forResource: "TrayTemplate@2x", withExtension: "png"),
           let image = NSImage(contentsOf: url) {
            image.size = NSSize(width: 18, height: 18)
            image.isTemplate = true
            return image
        }
        return nil
    }
}

private struct OrbitMacMenuBarHUDView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let onDismiss: () -> Void
    let onOpenWorkspace: () -> Void
    let onOpenQuickPrompt: () -> Void
    let onOpenCommandPalette: () -> Void
    let onOpenSettings: () -> Void
    let onCheckForUpdates: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let attention = store.fleet.sidebar?.needsAttention ?? []
        let onlineHosts = store.fleet.hosts.filter { $0.connectionState == .onlineDirect || $0.connectionState == .onlineRelay }

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Circle()
                    .fill(onlineHosts.isEmpty ? palette.fgFaint : palette.direct)
                    .frame(width: 7, height: 7)
                Text("Orbit")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Text("\(onlineHosts.count)/\(store.fleet.hosts.count) \(OrbitL10n.tr("online"))")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(palette.fgMuted)
                Spacer()
                Button(action: onOpenQuickPrompt) {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.accentSky)
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Quick Dispatch"))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            OrbitMacHairline()

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if !attention.isEmpty {
                        Text(OrbitL10n.tr("Needs Attention"))
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(palette.warning)
                        ForEach(Array(attention.prefix(4)), id: \.id) { item in
                            OrbitMacSurfaceCard(cornerRadius: 9, fill: palette.elevated) {
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack(spacing: 6) {
                                        OrbitProviderIcon(provider: item.agent.provider, size: 13)
                                        Text(item.agent.title.isEmpty ? item.agent.agentId : item.agent.title)
                                            .font(.system(size: 11.5, weight: .semibold))
                                            .foregroundStyle(palette.fgPrimary)
                                            .lineLimit(1)
                                        Spacer()
                                    }
                                    HStack(spacing: 6) {
                                        Button(OrbitL10n.tr("Approve")) {
                                            store.resolveFirstPendingApproval(
                                                hostId: item.hostId,
                                                agentId: item.agent.agentId,
                                                decision: "allow"
                                            )
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .controlSize(.mini)

                                        Button(OrbitL10n.tr("Deny")) {
                                            store.resolveFirstPendingApproval(
                                                hostId: item.hostId,
                                                agentId: item.agent.agentId,
                                                decision: "deny"
                                            )
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.mini)

                                        Spacer()

                                        Button(OrbitL10n.tr("Inspect")) {
                                            store.selectSession(hostId: item.hostId, agentId: item.agent.agentId)
                                            onOpenWorkspace()
                                        }
                                        .buttonStyle(.borderless)
                                        .font(.system(size: 10.5))
                                    }
                                }
                                .padding(9)
                            }
                        }
                    } else {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle")
                                .foregroundStyle(palette.direct)
                            Text(OrbitL10n.tr("All clear — no pending approvals"))
                                .font(.system(size: 11.5))
                                .foregroundStyle(palette.fgMuted)
                        }
                        .padding(.vertical, 6)
                    }

                    if !store.fleet.hosts.isEmpty {
                        Text(OrbitL10n.tr("Fleet Hosts"))
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                        ForEach(store.fleet.hosts.prefix(6), id: \.hostId) { host in
                            let online = host.connectionState == .onlineDirect || host.connectionState == .onlineRelay
                            HStack(spacing: 8) {
                                Circle()
                                    .fill(online ? palette.direct : palette.fgFaint)
                                    .frame(width: 6, height: 6)
                                Text(host.displayName)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(palette.fgPrimary)
                                    .lineLimit(1)
                                Spacer()
                                Text("\(host.agentCount) agents")
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(palette.fgMuted)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
                .padding(12)
            }

            OrbitMacHairline()

            VStack(spacing: 2) {
                hudFooterButton(title: OrbitL10n.tr("Open Orbit Workspace"), shortcut: "", action: onOpenWorkspace, palette: palette)
                hudFooterButton(title: OrbitL10n.tr("Command Palette…"), shortcut: "⌘K", action: onOpenCommandPalette, palette: palette)
                hudFooterButton(title: OrbitL10n.tr("Settings…"), shortcut: "⌘,", action: onOpenSettings, palette: palette)
                hudFooterButton(title: OrbitL10n.tr("Check for Updates…"), shortcut: "", action: onCheckForUpdates, palette: palette)
                OrbitMacHairline().padding(.vertical, 4)
                hudFooterButton(title: OrbitL10n.tr("Quit Orbit"), shortcut: "⌘Q", action: {
                    onDismiss()
                    NSApp.terminate(nil)
                }, palette: palette)
            }
            .padding(8)
        }
        .background(palette.drawer)
        .environment(\.orbitPalette, palette)
    }

    private func hudFooterButton(
        title: String,
        shortcut: String,
        action: @escaping () -> Void,
        palette: OrbitPalette
    ) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                    .font(.system(size: 12))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                if !shortcut.isEmpty {
                    Text(shortcut)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(palette.fgFaint)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
