import AppKit
import SwiftUI

// MARK: - Authentic Native macOS 16-Destination Settings Window (`⌘,`) across 4 Canonical Groups

public enum OrbitMacSettingsGroup: String, CaseIterable, Identifiable, Sendable {
    case preferences
    case fleetAndSync
    case agentsAndSafety
    case contextAndExtensions

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .preferences: return OrbitL10n.tr("Preferences")
        case .fleetAndSync: return OrbitL10n.tr("Fleet & Sync")
        case .agentsAndSafety: return OrbitL10n.tr("Agents & Safety")
        case .contextAndExtensions: return OrbitL10n.tr("Context & Extensions")
        }
    }
}

public enum OrbitMacSettingsSection: String, CaseIterable, Identifiable, Sendable {
    // 1. Preferences (4)
    case general
    case appearance
    case shortcuts
    case voice
    // 2. Fleet & Sync (4)
    case hosts
    case relay
    case cloudSync
    case quotas
    // 3. Agents & Safety (4)
    case providers
    case routing
    case sandbox
    case security
    // 4. Context & Extensions (4)
    case plugins
    case skills
    case automations
    case migration

    public var id: String { rawValue }

    public var group: OrbitMacSettingsGroup {
        switch self {
        case .general, .appearance, .shortcuts, .voice:
            return .preferences
        case .hosts, .relay, .cloudSync, .quotas:
            return .fleetAndSync
        case .providers, .routing, .sandbox, .security:
            return .agentsAndSafety
        case .plugins, .skills, .automations, .migration:
            return .contextAndExtensions
        }
    }

    public var title: String {
        switch self {
        case .general: return OrbitL10n.tr("General")
        case .appearance: return OrbitL10n.tr("Appearance")
        case .shortcuts: return OrbitL10n.tr("Shortcuts")
        case .voice: return OrbitL10n.tr("Voice")
        case .hosts: return OrbitL10n.tr("Hosts")
        case .relay: return OrbitL10n.tr("Relay")
        case .cloudSync: return OrbitL10n.tr("Cloud Sync")
        case .quotas: return OrbitL10n.tr("Quotas")
        case .providers: return OrbitL10n.tr("Providers")
        case .routing: return OrbitL10n.tr("Routing")
        case .sandbox: return OrbitL10n.tr("Sandbox")
        case .security: return OrbitL10n.tr("Security")
        case .plugins: return OrbitL10n.tr("Plugins")
        case .skills: return OrbitL10n.tr("Skills")
        case .automations: return OrbitL10n.tr("Automations")
        case .migration: return OrbitL10n.tr("Migration")
        }
    }

    public var systemImage: String {
        switch self {
        case .general: return "slider.horizontal.3"
        case .appearance: return "textformat.size"
        case .shortcuts: return "command"
        case .voice: return "waveform"
        case .hosts: return "desktopcomputer"
        case .relay: return "network"
        case .cloudSync: return "icloud"
        case .quotas: return "gauge.with.dots.needle.67percent"
        case .providers: return "cpu"
        case .routing: return "arrow.triangle.branch"
        case .sandbox: return "shield.lefthalf.filled"
        case .security: return "lock.shield"
        case .plugins: return "puzzlepiece.extension"
        case .skills: return "sparkles"
        case .automations: return "clock.arrow.2.circlepath"
        case .migration: return "arrow.left.arrow.right.circle"
        }
    }

    public var searchKeywords: String {
        switch self {
        case .general: return "startup login tray sparkle updates storage database"
        case .appearance: return "theme dark light raycast obsidian font code zoom scale"
        case .shortcuts: return "hotkey global keybindings quick dispatch space"
        case .voice: return "speech whisper transcription microphone tts"
        case .hosts: return "daemon sidecar ssh pair fleet machines"
        case .relay: return "e2ee noise tunnel remote network"
        case .cloudSync: return "vault zero-knowledge passphrase sync"
        case .quotas: return "limits credits usage claude codex antigravity"
        case .providers: return "cli harness acp models"
        case .routing: return "subagent 10-role orchestration policy"
        case .sandbox: return "guardian filesystem isolation writable"
        case .security: return "keychain data protection audit diagnostics"
        case .plugins: return "mcp servers extensions wasm"
        case .skills: return "hooks slash commands prompts"
        case .automations: return "goals schedules cron workflows archived"
        case .migration: return "import cursor zed vscode ide"
        }
    }

    public static func matching(query: String) -> [OrbitMacSettingsSection] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return allCases }
        return allCases.filter {
            $0.title.lowercased().contains(q)
                || $0.group.title.lowercased().contains(q)
                || $0.searchKeywords.contains(q)
        }
    }
}

@MainActor
final class OrbitMacSettingsWindowController: NSWindowController {
    private let store: OrbitMacAppStore

    init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        hotkeyController: OrbitMacGlobalHotkeyController,
        onHotkeyPresetChanged: @escaping (OrbitGlobalHotkeyPreset) -> Void,
        onMenuBarVisibilityChanged: @escaping (Bool) -> Void
    ) {
        self.store = store
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 580),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = OrbitL10n.tr("Orbit Settings")
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 680, height: 480)
        window.center()
        window.setFrameAutosaveName("OrbitSettingsWindow")
        window.contentViewController = NSHostingController(
            rootView: OrbitMacSettingsRootView(
                store: store,
                preferences: preferences,
                hotkeyController: hotkeyController,
                onHotkeyPresetChanged: onHotkeyPresetChanged,
                onMenuBarVisibilityChanged: onMenuBarVisibilityChanged
            )
        )
        super.init(window: window)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        Task { @MainActor [weak self] in
            await self?.store.refreshSettingsAndAutomations()
        }
    }
}

private struct OrbitMacSettingsRootView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    @Bindable var hotkeyController: OrbitMacGlobalHotkeyController
    let onHotkeyPresetChanged: (OrbitGlobalHotkeyPreset) -> Void
    let onMenuBarVisibilityChanged: (Bool) -> Void

    @State private var selectedSection: OrbitMacSettingsSection = .general
    @State private var searchQuery: String = ""
    @State private var launchAtLogin: Bool = OrbitMacLaunchAtLoginService.isEnabled
    @State private var relayUrlInput: String = ""
    @State private var routingDraft: String = ""
    @State private var voiceDraft: String = ""

    var body: some View {
        let filtered = OrbitMacSettingsSection.matching(query: searchQuery)

        NavigationSplitView {
            List(selection: $selectedSection) {
                ForEach(OrbitMacSettingsGroup.allCases) { group in
                    let items = filtered.filter { $0.group == group }
                    if !items.isEmpty {
                        Section(group.title) {
                            ForEach(items) { section in
                                Label(section.title, systemImage: section.systemImage)
                                    .tag(section)
                            }
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .searchable(text: $searchQuery, placement: .sidebar, prompt: OrbitL10n.tr("Search 16 sections…"))
            .navigationSplitViewColumnWidth(min: 200, ideal: 224, max: 260)
        } detail: {
            Form {
                detailFormBody
            }
            .formStyle(.grouped)
            .navigationTitle(selectedSection.title)
        }
        .task {
            await store.refreshSettingsAndAutomations()
            routingDraft = store.taskRoutingPolicyJson
            voiceDraft = store.voiceConfigJson
        }
        .onChange(of: store.taskRoutingPolicyJson) { _, next in
            if !next.isEmpty {
                routingDraft = next
            }
        }
        .onChange(of: store.voiceConfigJson) { _, next in
            if !next.isEmpty {
                voiceDraft = next
            }
        }
    }

    private var resolvedHostDetail: FfiHostDetail? {
        store.fleet.activeHostDetail
            ?? store.fleet.hosts.first.flatMap { store.fleet.detail(forHostId: $0.hostId) }
    }

    @ViewBuilder
    private var detailFormBody: some View {
        switch selectedSection {
        case .general:
            Section(OrbitL10n.tr("Window, MenuBar & Launch")) {
                Toggle(OrbitL10n.tr("Launch Orbit at Login (SMAppService)"), isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, enabled in
                        do {
                            try OrbitMacLaunchAtLoginService.setEnabled(enabled)
                        } catch {
                            launchAtLogin = OrbitMacLaunchAtLoginService.isEnabled
                            store.showToast(error.localizedDescription)
                        }
                    }
                LabeledContent(OrbitL10n.tr("Login Service Status"), value: OrbitMacLaunchAtLoginService.statusDescription)
                Toggle(OrbitL10n.tr("Show Orbit MenuBar HUD"), isOn: $preferences.showMenuBarItem)
                    .onChange(of: preferences.showMenuBarItem) { _, visible in
                        onMenuBarVisibilityChanged(visible)
                    }
                Toggle(OrbitL10n.tr("Keep Orbit running when closing last window"), isOn: $preferences.closeToTray)
                Toggle(OrbitL10n.tr("Send prompt on Return (Shift+Return for newline)"), isOn: $preferences.sendOnEnter)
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
                }
                LabeledContent(OrbitL10n.tr("Reading Size"), value: "\(Int(preferences.readingFontSize)) pt")

                Slider(
                    value: $preferences.codeFontSize,
                    in: OrbitPlatformDensity.minCodeFontSize...OrbitPlatformDensity.maxCodeFontSize,
                    step: 0.5
                ) {
                    Text(OrbitL10n.tr("Code Font"))
                }
                LabeledContent(OrbitL10n.tr("Code Size"), value: String(format: "%.1f pt", preferences.codeFontSize))

                Slider(
                    value: $preferences.uiScale,
                    in: OrbitPlatformDensity.minUIScale...OrbitPlatformDensity.maxUIScale,
                    step: 0.05
                ) {
                    Text(OrbitL10n.tr("UI Scale"))
                }
                LabeledContent(OrbitL10n.tr("Scale Factor"), value: "\(Int((preferences.uiScale * 100).rounded()))%")
            }

        case .shortcuts:
            Section(OrbitL10n.tr("Global Quick Dispatch Hotkey")) {
                Picker(OrbitL10n.tr("Global Shortcut"), selection: $preferences.globalHotkeyPreset) {
                    ForEach(OrbitGlobalHotkeyPreset.allCases) { preset in
                        Text(preset.label).tag(preset)
                    }
                }
                .onChange(of: preferences.globalHotkeyPreset) { _, next in
                    onHotkeyPresetChanged(next)
                }
                LabeledContent(OrbitL10n.tr("Registration Status"), value: hotkeyController.status.summaryText)
            }
            Section(OrbitL10n.tr("Native macOS Shortcuts")) {
                LabeledContent(OrbitL10n.tr("Command Palette"), value: "⌘K")
                LabeledContent(OrbitL10n.tr("Toggle Right Workbench"), value: "⌘\\")
                LabeledContent(OrbitL10n.tr("New Terminal Tab"), value: "⌘T")
                LabeledContent(OrbitL10n.tr("Reopen Closed Tab"), value: "⌘⇧T")
                LabeledContent(OrbitL10n.tr("Find in Conversation"), value: "⌘F")
            }

        case .voice:
            Section(OrbitL10n.tr("Voice Configuration JSON")) {
                TextEditor(text: $voiceDraft)
                    .font(.system(.caption, design: .monospaced))
                    .frame(minHeight: 160)
                Button(OrbitL10n.tr("Save Voice Config")) {
                    Task { @MainActor in await store.saveVoiceConfigJson(voiceDraft) }
                }
                .disabled(voiceDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

        case .hosts:
            Section(OrbitL10n.tr("Local Daemon Sidecar")) {
                LabeledContent(OrbitL10n.tr("Sync Status"), value: store.localDaemonSyncResult?.status ?? OrbitL10n.tr("Pending"))
                LabeledContent(OrbitL10n.tr("Daemon Version"), value: store.localDaemonSyncResult?.daemonVersion ?? "—")
                LabeledContent(OrbitL10n.tr("Binary Source"), value: store.localDaemonSyncResult?.source ?? "—")
            }
            Section(OrbitL10n.tr("Paired Fleet Hosts")) {
                if store.fleet.hosts.isEmpty {
                    Text(OrbitL10n.tr("No paired hosts yet")).foregroundStyle(.secondary)
                } else {
                    ForEach(store.fleet.hosts, id: \.hostId) { host in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(host.displayName).fontWeight(.medium)
                                Text(host.hostname).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(host.daemonVersion ?? "—")
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Section(OrbitL10n.tr("Discovered SSH Hosts (~/.ssh/config)")) {
                if store.sshHosts.isEmpty {
                    Text(OrbitL10n.tr("No SSH aliases detected")).foregroundStyle(.secondary)
                } else {
                    ForEach(store.sshHosts.prefix(12), id: \.alias) { ssh in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(ssh.alias).fontWeight(.medium)
                                Text(ssh.displayTarget).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(OrbitL10n.tr("Pair")) {
                                Task { @MainActor in await store.pairSshHost(alias: ssh.alias, remotePort: ssh.port) }
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }

        case .relay:
            Section(OrbitL10n.tr("Zero-Knowledge Noise E2EE Relay")) {
                TextField("wss://relay.example.com", text: $relayUrlInput)
                Button(OrbitL10n.tr("Apply Relay URL to Fleet")) {
                    Task { @MainActor in await store.applyRelayUrlToFleet(relayUrlInput) }
                }
                .disabled(relayUrlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

        case .cloudSync:
            Section(OrbitL10n.tr("Zero-Knowledge Cloud Vault")) {
                LabeledContent(OrbitL10n.tr("State"), value: "\(store.cloudSyncStatus?.state ?? .signedOut)")
                LabeledContent(OrbitL10n.tr("Account"), value: store.cloudSyncStatus?.accountLogin ?? "—")
                LabeledContent(OrbitL10n.tr("Synced Hosts"), value: "\(store.cloudSyncStatus?.syncedHostCount ?? 0)")
                LabeledContent(OrbitL10n.tr("Vault Revision"), value: "\(store.cloudSyncStatus?.lastVaultRevision ?? 0)")
                Button(OrbitL10n.tr("Sync Now")) {
                    Task { @MainActor in await store.triggerCloudSyncNow() }
                }
            }

        case .quotas:
            Section(OrbitL10n.tr("Live Provider Quotas")) {
                Button(OrbitL10n.tr("Refresh Quotas")) {
                    Task { @MainActor in await store.refreshActiveHostQuotas() }
                }
                let quotas = resolvedHostDetail?.quotas ?? []
                if quotas.isEmpty {
                    Text(OrbitL10n.tr("No quota telemetry available for active host")).foregroundStyle(.secondary)
                } else {
                    ForEach(Array(quotas.enumerated()), id: \.offset) { _, q in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(q.providerLabel).fontWeight(.semibold)
                            ForEach(q.windows, id: \.label) { win in
                                HStack {
                                    Text(win.label).font(.caption).foregroundStyle(.secondary)
                                    Spacer()
                                    Text(win.unknown ? "—" : "\(Int(win.usedPercent.rounded()))% used")
                                        .font(.system(.caption, design: .monospaced))
                                }
                            }
                        }
                    }
                }
            }

        case .providers:
            Section(OrbitL10n.tr("Installed ACP Agents & CLI Harnesses")) {
                let acpAgents = resolvedHostDetail?.acpAgents ?? []
                if acpAgents.isEmpty {
                    Text(OrbitL10n.tr("No ACP agents discovered yet")).foregroundStyle(.secondary)
                } else {
                    ForEach(acpAgents, id: \.spec.id) { item in
                        LabeledContent(item.spec.name, value: item.installed ? (item.spec.version ?? "Installed") : "Not installed")
                    }
                }
            }
            Section(OrbitL10n.tr("CLI Harness Inventory")) {
                if store.cliHarnessesJson.isEmpty {
                    Text(OrbitL10n.tr("No CLI harness metadata loaded yet")).foregroundStyle(.secondary)
                } else {
                    Text(verbatim: store.cliHarnessesJson)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(12)
                }
            }

        case .routing:
            Section(OrbitL10n.tr("10-Role Task Routing Policy JSON")) {
                TextEditor(text: $routingDraft)
                    .font(.system(.caption, design: .monospaced))
                    .frame(minHeight: 180)
                Button(OrbitL10n.tr("Save Routing Policy")) {
                    Task { @MainActor in await store.saveTaskRoutingPolicyJson(routingDraft) }
                }
                .disabled(routingDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

        case .sandbox:
            Section(OrbitL10n.tr("Host Sandbox & Guardian Policy")) {
                if let policy = store.activeSandboxPolicy {
                    LabeledContent(OrbitL10n.tr("Mode"), value: "\(policy.mode)")
                    LabeledContent(OrbitL10n.tr("Network Access"), value: policy.allowNetwork ? OrbitL10n.tr("Allowed") : OrbitL10n.tr("Restricted"))
                    LabeledContent(OrbitL10n.tr("Writable Roots"), value: "\(policy.writableRoots.count)")
                } else {
                    Text(OrbitL10n.tr("Default host sandbox policy active")).foregroundStyle(.secondary)
                }
            }

        case .security:
            Section(OrbitL10n.tr("Database & Keychain Protection")) {
                LabeledContent(OrbitL10n.tr("Orbit Home"), value: OrbitMacAppStore.resolveOrbitHomeDirectory().path)
                LabeledContent(OrbitL10n.tr("Database"), value: store.activeDbURL?.path ?? "—")
                LabeledContent(OrbitL10n.tr("Keychain Source"), value: store.masterKeySource?.rawValue ?? "—")
                LabeledContent(
                    OrbitL10n.tr("Database Mode"),
                    value: store.isUsingIsolatedDevDatabase
                        ? OrbitL10n.tr("Isolated Unsigned Debug DB")
                        : OrbitL10n.tr("Production Exclusive-Locked Keyed DB")
                )
            }

        case .plugins:
            Section(OrbitL10n.tr("Installed Plugins & MCP Extensions")) {
                if store.installedPlugins.isEmpty {
                    Text(OrbitL10n.tr("No plugins installed on active host")).foregroundStyle(.secondary)
                } else {
                    ForEach(store.installedPlugins, id: \.manifest.id) { plugin in
                        Toggle(isOn: Binding(
                            get: { plugin.enabled },
                            set: { enabled in
                                Task { @MainActor in await store.setPluginEnabled(pluginId: plugin.manifest.id, enabled: enabled) }
                            }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(plugin.manifest.name) v\(plugin.manifest.version)").fontWeight(.medium)
                                Text(plugin.manifest.description).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }

        case .skills:
            Section(OrbitL10n.tr("Registered Slash Commands & Skills")) {
                if store.slashCommands.isEmpty {
                    Text(OrbitL10n.tr("Built-in directives active (/btw, /plan, /review, /compact, /clear)")).foregroundStyle(.secondary)
                } else {
                    ForEach(store.slashCommands.prefix(20), id: \.id) { cmd in
                        LabeledContent(cmd.command, value: cmd.description.isEmpty ? cmd.label : cmd.description)
                    }
                }
            }

        case .automations:
            Section(OrbitL10n.tr("Active Goal Runs")) {
                let goals = resolvedHostDetail?.goalRuns ?? []
                if goals.isEmpty {
                    Text(OrbitL10n.tr("No autonomous goals running")).foregroundStyle(.secondary)
                } else {
                    ForEach(goals, id: \.goalId) { goal in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(goal.objective).fontWeight(.medium).lineLimit(1)
                                Text(verbatim: "Iter \(goal.currentIteration)/\(goal.maxIterations) · \(String(describing: goal.status))")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(goal.status == .paused ? OrbitL10n.tr("Resume") : OrbitL10n.tr("Pause")) {
                                Task { @MainActor in
                                    await store.controlGoalRun(goalId: goal.goalId, action: goal.status == .paused ? .resume : .pause)
                                }
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }
            Section(OrbitL10n.tr("Schedules & Cron Jobs")) {
                let schedules = resolvedHostDetail?.schedules ?? []
                if schedules.isEmpty {
                    Text(OrbitL10n.tr("No schedules configured")).foregroundStyle(.secondary)
                } else {
                    ForEach(schedules, id: \.scheduleId) { sched in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(sched.name).fontWeight(.medium)
                                Text(verbatim: "\(sched.cronExpr) · \(String(describing: sched.status))").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(OrbitL10n.tr("Run")) {
                                Task { @MainActor in await store.runScheduleOnce(sched) }
                            }
                            .controlSize(.small)
                            Button(sched.status == .active ? OrbitL10n.tr("Pause") : OrbitL10n.tr("Resume")) {
                                Task { @MainActor in await store.toggleSchedulePaused(sched) }
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }
            Section(OrbitL10n.tr("Archived Sessions")) {
                let archived = resolvedHostDetail?.archivedAgents ?? []
                if archived.isEmpty {
                    Text(OrbitL10n.tr("No archived sessions on active host")).foregroundStyle(.secondary)
                } else {
                    ForEach(archived.prefix(20), id: \.agentId) { agent in
                        HStack {
                            Text(agent.title.isEmpty ? agent.agentId : agent.title).lineLimit(1)
                            Spacer()
                            Button(OrbitL10n.tr("Restore")) {
                                Task { @MainActor in await store.unarchiveAgent(agentId: agent.agentId) }
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }

        case .migration:
            Section(OrbitL10n.tr("CLI & Legacy Tauri Migration")) {
                LabeledContent(OrbitL10n.tr("Legacy DB Seeding"), value: OrbitL10n.tr("Automatic online backup copy from desktop-client.sqlite"))
                LabeledContent(OrbitL10n.tr("Autostart Migration"), value: OrbitL10n.tr("Replaces legacy LaunchAgent plist with SMAppService.mainApp"))
                Button(OrbitL10n.tr("Run Legacy LaunchAgent Cleanup Check")) {
                    let removed = OrbitMacLaunchAtLoginService.migrateLegacyTauriAutostartIfNeeded()
                    store.showToast(
                        removed.isEmpty
                            ? OrbitL10n.tr("No legacy Tauri LaunchAgent plists found")
                            : "\(OrbitL10n.tr("Migrated")) \(removed.count) \(OrbitL10n.tr("legacy plist(s)"))"
                    )
                }
            }
        }
    }
}
