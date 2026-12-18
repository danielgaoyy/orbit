import AppKit
import SwiftUI

// MARK: - Authentic Native macOS Settings Window (`⌘,`)

enum OrbitMacSettingsSection: String, CaseIterable, Identifiable {
    case general
    case hosts
    case appearance
    case diagnostics

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return OrbitL10n.tr("General")
        case .hosts: return OrbitL10n.tr("Hosts & Daemon")
        case .appearance: return OrbitL10n.tr("Appearance & Typography")
        case .diagnostics: return OrbitL10n.tr("Keychain & Diagnostics")
        }
    }

    var systemImage: String {
        switch self {
        case .general: return "slider.horizontal.3"
        case .hosts: return "desktopcomputer"
        case .appearance: return "textformat.size"
        case .diagnostics: return "lock.shield"
        }
    }
}

@MainActor
final class OrbitMacSettingsWindowController: NSWindowController {
    init(store: OrbitMacAppStore, preferences: OrbitMacWindowPreferences) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 500),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = OrbitL10n.tr("Orbit Settings")
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 620, height: 420)
        window.center()
        window.setFrameAutosaveName("OrbitSettingsWindow")
        window.contentViewController = NSHostingController(
            rootView: OrbitMacSettingsRootView(store: store, preferences: preferences)
        )
        super.init(window: window)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

private struct OrbitMacSettingsRootView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences

    @State private var selectedSection: OrbitMacSettingsSection = .general

    var body: some View {
        NavigationSplitView {
            List(OrbitMacSettingsSection.allCases, selection: $selectedSection) { section in
                Label(section.title, systemImage: section.systemImage)
                    .tag(section)
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 240)
        } detail: {
            Form {
                switch selectedSection {
                case .general:
                    Section(OrbitL10n.tr("Window & Input")) {
                        Toggle(OrbitL10n.tr("Keep Orbit running when closing last window"), isOn: $preferences.closeToTray)
                        Toggle(OrbitL10n.tr("Send prompt on Return (Shift+Return for newline)"), isOn: $preferences.sendOnEnter)
                    }
                    Section(OrbitL10n.tr("Storage")) {
                        LabeledContent(OrbitL10n.tr("Orbit Home"), value: OrbitMacAppStore.resolveOrbitHomeDirectory().path)
                        LabeledContent(OrbitL10n.tr("Client Database"), value: store.activeDbURL?.lastPathComponent ?? "—")
                    }
                    Section(OrbitL10n.tr("Updates (Sparkle 2 Beta)")) {
                        LabeledContent(OrbitL10n.tr("Channel"), value: store.updater.channel.rawValue.uppercased())
                        LabeledContent(OrbitL10n.tr("Appcast Feed"), value: store.updater.feedURLString)
                        HStack(spacing: 10) {
                            Button(OrbitL10n.tr("Check for Updates…")) {
                                store.updater.checkForUpdates()
                                if case let .unavailable(detail) = store.updater.status {
                                    store.showToast(detail)
                                }
                            }
                            .disabled(!store.updater.canCheckForUpdates)

                            Button(OrbitL10n.tr("Upgrade Remote Fleet First")) {
                                Task { @MainActor in
                                    await store.runRemoteFirstFleetUpgradePreflight()
                                }
                            }
                            .disabled(!store.updater.canCheckForUpdates || store.fleet.hosts.isEmpty)
                        }
                    }

                case .hosts:
                    Section(OrbitL10n.tr("Local Daemon Sidecar")) {
                        LabeledContent(OrbitL10n.tr("Sync Status"), value: store.localDaemonSyncResult?.status ?? OrbitL10n.tr("Pending"))
                        LabeledContent(OrbitL10n.tr("Daemon Version"), value: store.localDaemonSyncResult?.daemonVersion ?? "—")
                        LabeledContent(OrbitL10n.tr("Binary Source"), value: store.localDaemonSyncResult?.source ?? "—")
                    }
                    Section(OrbitL10n.tr("Paired Fleet Hosts")) {
                        if store.fleet.hosts.isEmpty {
                            Text(OrbitL10n.tr("No paired hosts yet"))
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(store.fleet.hosts, id: \.hostId) { host in
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(host.displayName)
                                            .fontWeight(.medium)
                                        Text(host.hostname)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text(host.daemonVersion ?? "—")
                                        .font(.system(.caption, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }

                case .appearance:
                    Section(OrbitL10n.tr("Theme")) {
                        Picker(OrbitL10n.tr("Appearance"), selection: $preferences.appearanceMode) {
                            ForEach(OrbitAppearanceMode.allCases) { mode in
                                Text(mode.label).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                    }
                    Section(OrbitL10n.tr("Orthogonal Typography")) {
                        Slider(
                            value: $preferences.readingFontSize,
                            in: OrbitPlatformDensity.minReadingFontSize...OrbitPlatformDensity.maxReadingFontSize,
                            step: 1
                        ) {
                            Text(OrbitL10n.tr("Reading Font"))
                        } minimumValueLabel: {
                            Text("13").font(.caption)
                        } maximumValueLabel: {
                            Text("22").font(.caption)
                        }
                        LabeledContent(OrbitL10n.tr("Reading Size"), value: "\(Int(preferences.readingFontSize)) pt")

                        Slider(
                            value: $preferences.codeFontSize,
                            in: OrbitPlatformDensity.minCodeFontSize...OrbitPlatformDensity.maxCodeFontSize,
                            step: 0.5
                        ) {
                            Text(OrbitL10n.tr("Code Font"))
                        } minimumValueLabel: {
                            Text("11").font(.caption)
                        } maximumValueLabel: {
                            Text("18").font(.caption)
                        }
                        LabeledContent(OrbitL10n.tr("Code Size"), value: String(format: "%.1f pt", preferences.codeFontSize))

                        Slider(
                            value: $preferences.uiScale,
                            in: OrbitPlatformDensity.minUIScale...OrbitPlatformDensity.maxUIScale,
                            step: 0.05
                        ) {
                            Text(OrbitL10n.tr("Interface Zoom"))
                        }
                        LabeledContent(OrbitL10n.tr("Zoom"), value: "\(Int((preferences.uiScale * 100).rounded()))%")
                    }

                case .diagnostics:
                    Section(OrbitL10n.tr("Security & Isolation")) {
                        LabeledContent(OrbitL10n.tr("Bundle ID"), value: Bundle.main.bundleIdentifier ?? "dev.orbit.desktop.beta")
                        LabeledContent(OrbitL10n.tr("Executable"), value: Bundle.main.executableURL?.lastPathComponent ?? "OrbitApp")
                        LabeledContent(OrbitL10n.tr("Keychain Source"), value: store.masterKeySource?.rawValue ?? "—")
                        LabeledContent(
                            OrbitL10n.tr("Database Mode"),
                            value: store.isUsingIsolatedDevDatabase
                                ? OrbitL10n.tr("Isolated Debug DB (unsigned dev build)")
                                : OrbitL10n.tr("Data Protection Keychain (Production/Beta)")
                        )
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(selectedSection.title)
        }
    }
}
