import AppKit
import AVFoundation
import CoreText
import Foundation
import Observation
import os
import SwiftUI
import UserNotifications

// MARK: - Shared Private Helpers for Preferences Views

@MainActor
private let orbitSettingsChimePreviewPlayer = OrbitMacNotificationController()

@MainActor
private final class OrbitSettingsFontFamilyCache {
    static let shared = OrbitSettingsFontFamilyCache()

    private(set) var allFamilies: [String] = []
    private(set) var monospaceFamilies: [String] = []
    private var hasLoaded = false
    private var loadTask: Task<(all: [String], monospace: [String]), Never>? = nil

    func loadIfNeeded() async -> (all: [String], monospace: [String]) {
        if hasLoaded {
            return (allFamilies, monospaceFamilies)
        }
        if let existing = loadTask {
            return await existing.value
        }
        let task = Task.detached(priority: .utility) { () -> (all: [String], monospace: [String]) in
            let rawFamilies = (CTFontManagerCopyAvailableFontFamilyNames() as? [String]) ?? []
            let sorted = rawFamilies.sorted {
                $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
            }
            let mono = sorted.filter { family in
                let descriptor = CTFontDescriptorCreateWithAttributes(
                    [kCTFontFamilyNameAttribute: family] as CFDictionary
                )
                let font = CTFontCreateWithFontDescriptor(descriptor, 12, nil)
                return CTFontGetSymbolicTraits(font).contains(.traitMonoSpace)
            }
            return (all: sorted, monospace: mono)
        }
        loadTask = task
        let result = await task.value
        allFamilies = result.all
        monospaceFamilies = result.monospace
        hasLoaded = true
        loadTask = nil
        return result
    }
}

private struct OrbitLspServerRecord: Decodable, Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let state: String
    let workspace_cwd: String?
    let binary_path: String?
    let diagnostics_count: Int?
    let error: String?
    let language_ids: [String]?
    let file_extensions: [String]?
    let source: String?
}

// MARK: - 1. General Settings (Language, CLI/Startup, Updates, Composer/Worktrees/Editor, LSP, Notifications & Push)

struct OrbitMacSettingsGeneralView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let hostId: String?
    let highlightedSettingId: String?
    let onMenuBarVisibilityChanged: (Bool) -> Void
    let onReopenOnboarding: () -> Void
    let onJumpToSection: (OrbitMacSettingsSection) -> Void

    @Environment(\.orbitPalette) private var palette
    private let l10n = OrbitLocalizationState.shared

    @State private var launchAtLogin: Bool = OrbitMacLaunchAtLoginService.isEnabled
    @State private var isInstallingCli: Bool = false
    @State private var installedCliPath: String? = nil
    @State private var cliError: String? = nil

    @State private var installedEditors: [OrbitExternalEditorInfo] = []
    @State private var isScanningEditors: Bool = false
    @State private var customBranchPrefix: String = ""

    // LSP Servers state
    @State private var selectedLspWorkspace: String = ""
    @State private var lspServers: [OrbitLspServerRecord] = []
    @State private var isLoadingLsp: Bool = false
    @State private var restartingLspId: String? = nil
    @State private var lspError: String? = nil
    @State private var lspPollGeneration: Int = 0

    // Notifications & Push Devices state
    @State private var osNotifStatus: String = ""
    @State private var osNotifDenied: Bool = false
    @State private var pushSnapshot: FfiPushDevicesSnapshot? = nil
    @State private var isLoadingPush: Bool = false
    @State private var pushError: String? = nil
    @State private var testingPushDeviceId: String? = nil

    private static let presetBranchPrefixes: [String] = ["auto", "orbit/", "feat/", "fix/", "chore/"]

    private var effectiveHostId: String? {
        hostId ?? store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId
    }

    private var effectiveHost: FfiHostCard? {
        guard let id = effectiveHostId else { return nil }
        return store.fleet.hosts.first(where: { $0.hostId == id })
    }

    private var isHostOnline: Bool {
        OrbitSettingsHostBadge.isOnline(effectiveHost)
    }

    private var workspaceOptions: [String] {
        var seen = Set<String>()
        var result: [String] = []
        func appendPath(_ raw: String?) {
            guard let raw else { return }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != "~", seen.insert(trimmed).inserted else { return }
            result.append(trimmed)
        }
        if let active = store.fleet.activeCwd, effectiveHostId == store.fleet.selectedHostId {
            appendPath(active)
        }
        if let sidebar = store.fleet.sidebar {
            for proj in sidebar.projects where proj.hostId == effectiveHostId {
                appendPath(proj.primaryCwd)
                for dir in proj.directories {
                    appendPath(dir)
                }
                for ws in proj.workspaces {
                    appendPath(ws.cwd)
                }
            }
        }
        if let targetId = effectiveHostId,
           let detail = store.fleet.detail(forHostId: targetId) {
            for discovered in detail.discoveredProjects {
                appendPath(discovered.path)
            }
            for agent in detail.agents {
                appendPath(agent.cwd)
            }
        }
        return result
    }

    private var appVersionDisplay: String {
        let short = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "—"
        let build = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? ""
        return build.isEmpty ? "v\(short)" : "v\(short) (\(build))"
    }

    var body: some View {
        let _ = l10n.revision

        Form {
            languageSection
            cliAndStartupSection
            updatesSection
            composerAndWorkspaceDefaultsSection
            lspServersSection
            notificationsAndQuietHoursSection
            mobilePushDevicesSection
        }
        .formStyle(.grouped)
        .onAppear {
            launchAtLogin = OrbitMacLaunchAtLoginService.isEnabled
            if !Self.presetBranchPrefixes.contains(preferences.worktreeBranchPrefix) {
                customBranchPrefix = preferences.worktreeBranchPrefix
            }
            resolveLspWorkspaceForCurrentHost()
        }
        .onChange(of: effectiveHostId) { _, _ in
            resolveLspWorkspaceForCurrentHost()
        }
        .onChange(of: workspaceOptions) { _, _ in
            resolveLspWorkspaceForCurrentHost()
        }
        .task {
            await loadInstalledEditors(force: false)
            await refreshNotificationAuthorizationStatus()
        }
        .task(id: "\(effectiveHostId ?? "")::\(selectedLspWorkspace)::\(isHostOnline)::\(lspPollGeneration)") {
            if resolveLspWorkspaceForCurrentHost() {
                return
            }
            while !Task.isCancelled {
                let needsPoll = await loadLspServers()
                guard needsPoll, !Task.isCancelled else { break }
                do {
                    try await Task.sleep(nanoseconds: 3_000_000_000)
                } catch {
                    break
                }
            }
        }
        .task(id: "\(effectiveHostId ?? "")::\(isHostOnline)") {
            await loadPushDevices()
        }
    }

    // MARK: Language & Region

    private var languageSection: some View {
        Section(OrbitL10n.tr("Language & Region")) {
            Picker(
                OrbitL10n.tr("Interface Language"),
                selection: Binding(
                    get: { l10n.preferredLanguage },
                    set: { next in
                        store.persistLocalePreference(next)
                    }
                )
            ) {
                Text(OrbitL10n.tr("System Default")).tag("system")
                Text("English").tag("en")
                Text("简体中文").tag("zh-Hans")
                Text("日本語").tag("ja")
            }
            .orbitSettingsHighlight(active: highlightedSettingId == "settings.language", accent: nil)
        }
    }

    // MARK: CLI, Launch & Window

    private var cliAndStartupSection: some View {
        Section(OrbitL10n.tr("CLI, Startup & Window")) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(OrbitL10n.tr("Orbit Command-Line Tool (`orbit`)"))
                        .fontWeight(.medium)
                    Text(
                        installedCliPath
                            ?? OrbitL10n.tr("Install bundled `orbit` binary to ~/.local/bin/orbit for terminal & SSH workflows")
                    )
                    .font(.system(size: 11, design: installedCliPath != nil ? .monospaced : .default))
                    .foregroundStyle(installedCliPath != nil ? palette.direct : palette.fgMuted)
                    .lineLimit(2)
                }
                Spacer()
                if let path = installedCliPath {
                    Button {
                        OrbitSettingsPasteboard.copy(path)
                        store.showToast(OrbitL10n.tr("Copied CLI path"), style: .success)
                    } label: {
                        Image(systemName: "doc.on.doc")
                    }
                    .controlSize(.small)
                    .help(OrbitL10n.tr("Copy path"))
                }
                Button {
                    Task { @MainActor in await installBundledCli() }
                } label: {
                    if isInstallingCli {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(installedCliPath == nil ? OrbitL10n.tr("Install to PATH") : OrbitL10n.tr("Reinstall"))
                    }
                }
                .controlSize(.small)
                .disabled(isInstallingCli || store.session?.desktop == nil)
            }

            if let cliError {
                OrbitSettingsFeedbackBanner(message: cliError, tone: .danger) {
                    self.cliError = nil
                }
            }

            Toggle(OrbitL10n.tr("Launch Orbit at Login (SMAppService)"), isOn: $launchAtLogin)
                .onChange(of: launchAtLogin) { _, enabled in
                    do {
                        try OrbitMacLaunchAtLoginService.setEnabled(enabled)
                    } catch {
                        launchAtLogin = OrbitMacLaunchAtLoginService.isEnabled
                        store.showToast(error.localizedDescription, style: .error)
                    }
                }

            HStack {
                LabeledContent(OrbitL10n.tr("Login Service Status"), value: OrbitMacLaunchAtLoginService.statusDescription)
                if OrbitMacLaunchAtLoginService.requiresApproval {
                    Button(OrbitL10n.tr("Open Login Items…")) {
                        OrbitMacLaunchAtLoginService.openSystemSettingsLoginItems()
                    }
                    .controlSize(.small)
                }
            }

            Toggle(OrbitL10n.tr("Show Orbit MenuBar HUD"), isOn: $preferences.showMenuBarItem)
                .onChange(of: preferences.showMenuBarItem) { _, visible in
                    onMenuBarVisibilityChanged(visible)
                }

            Toggle(OrbitL10n.tr("Keep Orbit running when closing last window"), isOn: $preferences.closeToTray)

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(OrbitL10n.tr("Setup Guide"))
                        .fontWeight(.medium)
                    Text(OrbitL10n.tr("Review local daemon setup, AI CLI readiness, and mobile pairing QR"))
                        .font(.caption)
                        .foregroundStyle(palette.fgMuted)
                }
                Spacer()
                Button(OrbitL10n.tr("Open Setup Guide…")) {
                    onReopenOnboarding()
                }
                .controlSize(.small)
            }
            .orbitSettingsHighlight(active: highlightedSettingId == "settings.setupGuide", accent: nil)
        }
    }

    // MARK: Sparkle Updates

    private var updatesSection: some View {
        Section(OrbitL10n.tr("Updates (Sparkle 2)")) {
            LabeledContent(OrbitL10n.tr("App Version"), value: appVersionDisplay)
                .orbitSettingsHighlight(active: highlightedSettingId == "settings.appVersion", accent: nil)
            LabeledContent(OrbitL10n.tr("Channel"), value: store.updater.channel.rawValue.uppercased())
            LabeledContent(OrbitL10n.tr("Appcast Feed"), value: store.updater.feedURLString)

            if let available = store.updater.availableUpdateVersion, !available.isEmpty {
                OrbitSettingsFeedbackBanner(
                    message: OrbitL10n.fmt("Orbit v%@ is available. Remote fleet daemons upgrade first before desktop relaunch.", available),
                    tone: .info
                )
            }

            HStack(spacing: 10) {
                Button(OrbitL10n.tr("Check for Updates…")) {
                    store.updater.checkForUpdates()
                    if case let .unavailable(detail) = store.updater.status {
                        store.showToast(detail, style: .info)
                    }
                }
                .disabled(!store.updater.canCheckForUpdates)

                Button(OrbitL10n.tr("Upgrade Remote Fleet First")) {
                    Task { @MainActor in
                        await store.runRemoteFirstFleetUpgradePreflight()
                    }
                }
                .disabled(!store.updater.canCheckForUpdates || store.fleet.hosts.isEmpty)

                Spacer()

                Button(OrbitL10n.tr("Manage Fleet…")) {
                    onJumpToSection(.hosts)
                }
                .buttonStyle(.link)
                .font(.caption)
            }
        }
    }

    // MARK: Composer & Workspace Defaults

    private var composerAndWorkspaceDefaultsSection: some View {
        let isCustomPrefix = !Self.presetBranchPrefixes.contains(preferences.worktreeBranchPrefix)
        let prefixPickerSelection = isCustomPrefix ? "__custom__" : preferences.worktreeBranchPrefix

        return Section(OrbitL10n.tr("Composer & Workspace Defaults")) {
            Toggle(
                OrbitL10n.tr("Send prompt on Return (Shift+Return for newline)"),
                isOn: Binding(
                    get: { preferences.sendOnEnter },
                    set: { enabled in store.persistEnterToSend(enabled) }
                )
            )
            .orbitSettingsHighlight(active: highlightedSettingId == "settings.sendWithEnter", accent: nil)

            VStack(alignment: .leading, spacing: 4) {
                Picker(
                    OrbitL10n.tr("While Agent Is Running"),
                    selection: Binding(
                        get: { store.composer.deliveryMode },
                        set: { next in store.setComposerDeliveryMode(next) }
                    )
                ) {
                    Text(OrbitL10n.tr("Queue Follow-Up")).tag(OrbitComposerDeliveryMode.queue)
                    Text(OrbitL10n.tr("Steer Active Turn")).tag(OrbitComposerDeliveryMode.steer)
                }
                let altShortcut = OrbitMacComposerLogic.alternateSendShortcutLabel(sendOnEnter: preferences.sendOnEnter)
                Text(
                    store.composer.deliveryMode == .steer
                        ? OrbitL10n.fmt(
                            "Immediately redirects the running turn (%@ queues instead; synced across devices).",
                            altShortcut
                        )
                        : OrbitL10n.fmt(
                            "Waits for the current turn to finish before sending (%@ steers immediately; synced across devices).",
                            altShortcut
                        )
                )
                .font(.caption)
                .foregroundStyle(palette.fgMuted)
            }
            .orbitSettingsHighlight(active: highlightedSettingId == "settings.activeTurnSendBehavior", accent: nil)

            Picker(
                OrbitL10n.tr("Default Permission Mode"),
                selection: Binding(
                    get: { OrbitMacAppStore.wireSessionModeKey(store.draftMode) },
                    set: { wireKey in
                        if let parsed = OrbitMacAppStore.parseSessionMode(wireKey) {
                            store.persistDefaultSessionMode(parsed)
                        }
                    }
                )
            ) {
                Text(OrbitL10n.tr("Ask Before Actions")).tag("default")
                Text(OrbitL10n.tr("Accept File Edits")).tag("accept_edits")
                Text(OrbitL10n.tr("Auto (Guardian)")).tag("auto")
                Text(OrbitL10n.tr("Full Access")).tag("full_access")
            }
            .orbitSettingsHighlight(active: highlightedSettingId == "settings.defaultPermissionMode", accent: nil)

            Toggle(
                OrbitL10n.tr("Isolate new agent sessions in Git Worktrees"),
                isOn: Binding(
                    get: { preferences.defaultUseWorktree },
                    set: { enabled in
                        store.persistWorktreeDefaults(
                            useWorktree: enabled,
                            branchPrefix: preferences.worktreeBranchPrefix
                        )
                    }
                )
            )
            .orbitSettingsHighlight(active: highlightedSettingId == "settings.isolateWorktrees", accent: nil)

            Picker(
                OrbitL10n.tr("Worktree Branch Prefix"),
                selection: Binding(
                    get: { prefixPickerSelection },
                    set: { chosen in
                        if chosen == "__custom__" {
                            let seed = customBranchPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
                            let next = seed.isEmpty ? "wip/" : seed
                            customBranchPrefix = next
                            store.persistWorktreeDefaults(
                                useWorktree: preferences.defaultUseWorktree,
                                branchPrefix: next
                            )
                        } else {
                            store.persistWorktreeDefaults(
                                useWorktree: preferences.defaultUseWorktree,
                                branchPrefix: chosen
                            )
                        }
                    }
                )
            ) {
                Text(OrbitL10n.tr("Auto (orbit/<slug>)")).tag("auto")
                Text("orbit/").tag("orbit/")
                Text("feat/").tag("feat/")
                Text("fix/").tag("fix/")
                Text("chore/").tag("chore/")
                Text(OrbitL10n.tr("Custom…")).tag("__custom__")
            }
            .orbitSettingsHighlight(active: highlightedSettingId == "settings.branchPrefix", accent: nil)

            if isCustomPrefix {
                HStack(spacing: 8) {
                    TextField("feature/", text: $customBranchPrefix)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                    Button(OrbitL10n.tr("Apply")) {
                        let cleaned = customBranchPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !cleaned.isEmpty, !cleaned.contains(".."), !cleaned.contains(" ") else {
                            store.showToast(OrbitL10n.tr("Branch prefix cannot contain spaces or '..'"), style: .warning)
                            return
                        }
                        store.persistWorktreeDefaults(
                            useWorktree: preferences.defaultUseWorktree,
                            branchPrefix: cleaned
                        )
                        store.showToast(OrbitL10n.tr("Saved branch prefix"), style: .success)
                    }
                    .controlSize(.small)
                }
            }

            HStack(spacing: 8) {
                Picker(
                    OrbitL10n.tr("Preferred External Editor"),
                    selection: $preferences.preferredExternalEditor
                ) {
                    Text(OrbitL10n.tr("Auto-Detect Installed Editor")).tag("")
                    ForEach(installedEditors.filter { !$0.isTerminal }) { editor in
                        Label(editor.name, systemImage: editor.systemSymbolName).tag(editor.id)
                    }
                }
                Button {
                    Task { @MainActor in await loadInstalledEditors(force: true) }
                } label: {
                    if isScanningEditors {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .controlSize(.small)
                .help(OrbitL10n.tr("Re-scan installed macOS editors"))
            }
            .orbitSettingsHighlight(active: highlightedSettingId == "settings.externalEditor", accent: nil)
        }
    }

    // MARK: Workspace Language Servers (LSP)

    private var lspServersSection: some View {
        Section(OrbitL10n.tr("Workspace Language Servers (LSP)")) {
            if !isHostOnline {
                Text(OrbitL10n.tr("Connect a host to inspect workspace Language Servers."))
                    .font(.caption)
                    .foregroundStyle(palette.fgMuted)
            } else if workspaceOptions.isEmpty {
                Text(OrbitL10n.tr("Pin or open a project folder to inspect detected LSP servers."))
                    .font(.caption)
                    .foregroundStyle(palette.fgMuted)
            } else {
                Picker(OrbitL10n.tr("Workspace"), selection: $selectedLspWorkspace) {
                    ForEach(workspaceOptions, id: \.self) { cwd in
                        Text("\(OrbitPathLogic.basename(cwd)) — \(OrbitPathLogic.shortPath(cwd))")
                            .tag(cwd)
                    }
                }

                if let lspError {
                    OrbitSettingsFeedbackBanner(message: lspError, tone: .danger) {
                        self.lspError = nil
                    }
                }

                if isLoadingLsp && lspServers.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(OrbitL10n.tr("Detecting language servers…"))
                            .font(.caption)
                            .foregroundStyle(palette.fgMuted)
                    }
                } else if lspServers.isEmpty {
                    Text(OrbitL10n.tr("No language servers detected for this workspace. Install rust-analyzer, typescript-language-server, pyright, gopls, or configure .lsp.json."))
                        .font(.caption)
                        .foregroundStyle(palette.fgMuted)
                } else {
                    ForEach(lspServers) { server in
                        HStack(spacing: 10) {
                            Circle()
                                .fill(lspStateColor(server.state))
                                .frame(width: 8, height: 8)

                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(server.name).fontWeight(.medium)
                                    OrbitSettingsStatusBadge(
                                        text: lspStateLabel(server.state),
                                        tone: lspStateTone(server.state)
                                    )
                                    if server.source == "project_json" {
                                        OrbitSettingsStatusBadge(text: ".lsp.json", tone: .info)
                                    }
                                    if let diag = server.diagnostics_count, diag > 0 {
                                        OrbitSettingsStatusBadge(
                                            text: "\(diag) \(OrbitL10n.tr("diagnostics"))",
                                            tone: .warning
                                        )
                                    }
                                }
                                let metaParts: [String] = [
                                    (server.language_ids ?? []).prefix(4).joined(separator: ", "),
                                    server.binary_path ?? "",
                                    server.error ?? "",
                                ].filter { !$0.isEmpty }
                                if !metaParts.isEmpty {
                                    Text(metaParts.joined(separator: " · "))
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(server.error != nil ? palette.danger : palette.fgMuted)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }

                            Spacer()

                            if server.state != "unavailable" {
                                Button {
                                    Task { @MainActor in await restartLspServer(serverId: server.id) }
                                } label: {
                                    if restartingLspId == server.id {
                                        ProgressView().controlSize(.mini)
                                    } else {
                                        Label(OrbitL10n.tr("Restart"), systemImage: "arrow.clockwise")
                                    }
                                }
                                .controlSize(.small)
                                .disabled(restartingLspId != nil)
                            }
                        }
                    }
                }
            }
        }
        .orbitSettingsHighlight(active: highlightedSettingId == "settings.subTabLsp", accent: nil)
    }

    // MARK: Notifications & Quiet Hours

    private var notificationsAndQuietHoursSection: some View {
        let notifPrefs = store.notifications.preferences
        return Section(OrbitL10n.tr("Notifications & Quiet Hours")) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(OrbitL10n.tr("macOS Notification Permission"))
                        .fontWeight(.medium)
                    Text(osNotifStatus.isEmpty ? OrbitL10n.tr("Checking permission status…") : osNotifStatus)
                        .font(.caption)
                        .foregroundStyle(osNotifDenied ? palette.warning : palette.fgMuted)
                }
                Spacer()
                if osNotifDenied {
                    Button(OrbitL10n.tr("Open System Settings…")) {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .controlSize(.small)
                }
                Button(OrbitL10n.tr("Test Notification")) {
                    sendTestDesktopNotification()
                }
                .controlSize(.small)
            }
            .orbitSettingsHighlight(active: highlightedSettingId == "settings.desktopNotificationPermission", accent: nil)

            Toggle(
                OrbitL10n.tr("Approval Required"),
                isOn: Binding(
                    get: { notifPrefs.notifyApproval },
                    set: { next in
                        var updated = notifPrefs
                        updated.notifyApproval = next
                        store.persistNotificationPreferences(updated)
                    }
                )
            )
            .orbitSettingsHighlight(active: highlightedSettingId == "settings.notifyApproval", accent: nil)

            Toggle(
                OrbitL10n.tr("Turn Completed"),
                isOn: Binding(
                    get: { notifPrefs.notifyTurnComplete },
                    set: { next in
                        var updated = notifPrefs
                        updated.notifyTurnComplete = next
                        store.persistNotificationPreferences(updated)
                    }
                )
            )
            .orbitSettingsHighlight(active: highlightedSettingId == "settings.notifyTurnComplete", accent: nil)

            Toggle(
                OrbitL10n.tr("Agent Error"),
                isOn: Binding(
                    get: { notifPrefs.notifyAgentError },
                    set: { next in
                        var updated = notifPrefs
                        updated.notifyAgentError = next
                        store.persistNotificationPreferences(updated)
                    }
                )
            )
            .orbitSettingsHighlight(active: highlightedSettingId == "settings.notifyAgentError", accent: nil)

            Toggle(
                OrbitL10n.tr("Goal Finished"),
                isOn: Binding(
                    get: { notifPrefs.notifyGoalFinished },
                    set: { next in
                        var updated = notifPrefs
                        updated.notifyGoalFinished = next
                        store.persistNotificationPreferences(updated)
                    }
                )
            )
            .orbitSettingsHighlight(active: highlightedSettingId == "settings.notifyGoalFinished", accent: nil)

            Toggle(
                OrbitL10n.tr("Notification Sound"),
                isOn: Binding(
                    get: { notifPrefs.soundEnabled },
                    set: { next in
                        var updated = notifPrefs
                        updated.soundEnabled = next
                        store.persistNotificationPreferences(updated)
                    }
                )
            )
            .orbitSettingsHighlight(active: highlightedSettingId == "settings.notificationSoundTitle", accent: nil)

            HStack(spacing: 8) {
                Text(OrbitL10n.tr("Preview Chimes"))
                    .font(.caption)
                    .foregroundStyle(palette.fgMuted)
                Spacer()
                Button(OrbitL10n.tr("Default")) {
                    orbitSettingsChimePreviewPlayer.playTestChime(.default)
                }
                .controlSize(.small)
                Button(OrbitL10n.tr("Approval")) {
                    orbitSettingsChimePreviewPlayer.playTestChime(.approval)
                }
                .controlSize(.small)
                Button(OrbitL10n.tr("Error")) {
                    orbitSettingsChimePreviewPlayer.playTestChime(.error)
                }
                .controlSize(.small)
            }

            Toggle(
                OrbitL10n.tr("Quiet Hours (Do Not Disturb)"),
                isOn: Binding(
                    get: { notifPrefs.quietHours.enabled },
                    set: { next in
                        var updated = notifPrefs
                        updated.quietHours.enabled = next
                        store.persistNotificationPreferences(updated)
                    }
                )
            )
            .orbitSettingsHighlight(active: highlightedSettingId == "settings.notifyQuietHours", accent: nil)

            if notifPrefs.quietHours.enabled {
                HStack(spacing: 14) {
                    Picker(
                        OrbitL10n.tr("Start"),
                        selection: Binding(
                            get: { notifPrefs.quietHours.startHour },
                            set: { hour in
                                var updated = notifPrefs
                                updated.quietHours.startHour = hour
                                store.persistNotificationPreferences(updated)
                            }
                        )
                    ) {
                        ForEach(0..<24, id: \.self) { h in
                            Text(String(format: "%02d:00", h)).tag(h)
                        }
                    }

                    Picker(
                        OrbitL10n.tr("End"),
                        selection: Binding(
                            get: { notifPrefs.quietHours.endHour },
                            set: { hour in
                                var updated = notifPrefs
                                updated.quietHours.endHour = hour
                                store.persistNotificationPreferences(updated)
                            }
                        )
                    ) {
                        ForEach(0..<24, id: \.self) { h in
                            Text(String(format: "%02d:00", h)).tag(h)
                        }
                    }
                }
            }
        }
    }

    // MARK: Mobile Push Devices

    private var mobilePushDevicesSection: some View {
        Section(OrbitL10n.tr("Mobile Push Devices")) {
            if let pushError {
                OrbitSettingsFeedbackBanner(message: pushError, tone: .danger) {
                    self.pushError = nil
                }
            }
            if !isHostOnline {
                Text(OrbitL10n.tr("Connect a host to manage registered iOS, Android, and HarmonyOS push devices."))
                    .font(.caption)
                    .foregroundStyle(palette.fgMuted)
            } else if isLoadingPush && pushSnapshot == nil {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(OrbitL10n.tr("Loading push devices…"))
                        .font(.caption)
                        .foregroundStyle(palette.fgMuted)
                }
            } else if let snapshot = pushSnapshot {
                Toggle(
                    OrbitL10n.tr("Enable Mobile Push Delivery"),
                    isOn: Binding(
                        get: { snapshot.preferences.enabled },
                        set: { enabled in
                            Task { @MainActor in await updatePushEnabled(enabled, current: snapshot.preferences) }
                        }
                    )
                )

                Toggle(
                    OrbitL10n.tr("Include Message Previews in Push"),
                    isOn: Binding(
                        get: { snapshot.preferences.includeMessagePreview },
                        set: { include in
                            Task { @MainActor in
                                await updatePushPreference(current: snapshot.preferences) { $0.includeMessagePreview = include }
                            }
                        }
                    )
                )

                if snapshot.devices.isEmpty {
                    Text(OrbitL10n.tr("No mobile devices registered on this host yet. Open Orbit on iOS or HarmonyOS and pair with this host."))
                        .font(.caption)
                        .foregroundStyle(palette.fgMuted)
                } else {
                    ForEach(snapshot.devices, id: \.deviceId) { device in
                        HStack(spacing: 10) {
                            Image(systemName: pushPlatformIcon(device.platform))
                                .foregroundStyle(palette.fgSecondary)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(device.deviceName.isEmpty ? device.deviceId : device.deviceName)
                                        .fontWeight(.medium)
                                    OrbitSettingsStatusBadge(
                                        text: pushPlatformLabel(device.platform),
                                        tone: .info
                                    )
                                    if device.sandbox {
                                        OrbitSettingsStatusBadge(text: "Sandbox", tone: .warning)
                                    }
                                }
                                Text(device.maskedToken)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(palette.fgMuted)
                                    .lineLimit(1)
                                if let err = device.lastError, !err.isEmpty {
                                    Text(err)
                                        .font(.caption2)
                                        .foregroundStyle(palette.danger)
                                        .lineLimit(1)
                                }
                            }
                            Spacer()
                            Button {
                                Task { @MainActor in await sendTestPush(deviceId: device.deviceId) }
                            } label: {
                                if testingPushDeviceId == device.deviceId {
                                    ProgressView().controlSize(.mini)
                                } else {
                                    Text(OrbitL10n.tr("Test"))
                                }
                            }
                            .controlSize(.small)
                            .disabled(testingPushDeviceId != nil)

                            Button(role: .destructive) {
                                Task { @MainActor in await unregisterPushDevice(deviceId: device.deviceId) }
                            } label: {
                                Image(systemName: "trash")
                            }
                            .controlSize(.small)
                            .help(OrbitL10n.tr("Unregister device"))
                        }
                    }
                }
            } else {
                Text(OrbitL10n.tr("No push devices registered yet."))
                    .font(.caption)
                    .foregroundStyle(palette.fgMuted)
            }
        }
    }

    // MARK: Async Actions

    private func installBundledCli() async {
        guard let desktop = store.session?.desktop else { return }
        isInstallingCli = true
        cliError = nil
        defer { isInstallingCli = false }
        do {
            let installedPath = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.installBundledCliToPath()
            }
            installedCliPath = installedPath
            store.showToast(OrbitL10n.fmt("Installed orbit CLI to %@", installedPath), style: .success)
        } catch {
            cliError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func loadInstalledEditors(force: Bool) async {
        isScanningEditors = true
        defer { isScanningEditors = false }
        installedEditors = await OrbitExternalEditorService.detectInstalledEditorsAsync(forceRefresh: force)
    }

    @discardableResult
    private func resolveLspWorkspaceForCurrentHost() -> Bool {
        let options = workspaceOptions
        if options.contains(selectedLspWorkspace) {
            return false
        }
        let next = options.first ?? ""
        guard selectedLspWorkspace != next else { return false }
        selectedLspWorkspace = next
        lspServers = []
        lspError = nil
        return true
    }

    @discardableResult
    private func loadLspServers() async -> Bool {
        guard isHostOnline,
              let hostId = effectiveHostId,
              !selectedLspWorkspace.isEmpty,
              let desktop = store.session?.desktop else {
            lspServers = []
            isLoadingLsp = false
            return false
        }
        isLoadingLsp = true
        lspError = nil
        let cwd = selectedLspWorkspace
        do {
            let rawJson = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.listLspServersJson(hostId: hostId, cwd: cwd)
            }
            guard !Task.isCancelled, effectiveHostId == hostId, selectedLspWorkspace == cwd else {
                return false
            }
            var hasStarting = false
            if let data = rawJson.data(using: .utf8) {
                let decoded = try JSONDecoder().decode([OrbitLspServerRecord].self, from: data)
                lspServers = decoded
                hasStarting = decoded.contains(where: { $0.state == "starting" })
            }
            isLoadingLsp = false
            return hasStarting
        } catch {
            guard !Task.isCancelled, effectiveHostId == hostId, selectedLspWorkspace == cwd else {
                return false
            }
            lspError = error.localizedDescription
            isLoadingLsp = false
            return false
        }
    }

    private func restartLspServer(serverId: String) async {
        guard let hostId = effectiveHostId,
              !selectedLspWorkspace.isEmpty,
              let desktop = store.session?.desktop else { return }
        restartingLspId = serverId
        lspError = nil
        let cwd = selectedLspWorkspace
        defer { restartingLspId = nil }
        do {
            let rawJson = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.restartLspServerJson(hostId: hostId, cwd: cwd, serverId: serverId)
            }
            guard !Task.isCancelled, effectiveHostId == hostId, selectedLspWorkspace == cwd else { return }
            if let data = rawJson.data(using: .utf8),
               let decoded = try? JSONDecoder().decode([OrbitLspServerRecord].self, from: data) {
                lspServers = decoded
                if decoded.contains(where: { $0.state == "starting" }) {
                    lspPollGeneration &+= 1
                }
            }
            store.showToast(OrbitL10n.tr("Restarted language server"), style: .success)
        } catch {
            guard !Task.isCancelled, effectiveHostId == hostId, selectedLspWorkspace == cwd else { return }
            lspError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func refreshNotificationAuthorizationStatus() async {
        guard OrbitMacNotificationController.canUseUserNotifications else {
            osNotifStatus = OrbitL10n.tr("Notifications activate when running from signed Orbit.app bundle")
            osNotifDenied = false
            return
        }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            osNotifStatus = OrbitL10n.tr("Allowed")
            osNotifDenied = false
        case .denied:
            osNotifStatus = OrbitL10n.tr("Denied in macOS System Settings")
            osNotifDenied = true
        case .notDetermined:
            osNotifStatus = OrbitL10n.tr("Not yet requested")
            osNotifDenied = false
        @unknown default:
            osNotifStatus = OrbitL10n.tr("Unknown")
            osNotifDenied = false
        }
    }

    private func sendTestDesktopNotification() {
        let payload = OrbitMacNotificationPayload(
            trigger: .turnComplete,
            hostId: effectiveHostId ?? "local",
            agentId: nil,
            title: OrbitL10n.tr("Orbit Test Notification"),
            body: OrbitL10n.tr("Desktop alerts and notification chimes are active."),
            tag: "test-notification"
        )
        orbitSettingsChimePreviewPlayer.deliver(
            payload,
            preferences: store.notifications.preferences,
            forceEvenIfVisible: true
        )
        store.showToast(OrbitL10n.tr("Sent test notification"), style: .info)
    }

    private func loadPushDevices() async {
        guard isHostOnline,
              let hostId = effectiveHostId,
              let core = store.session?.core else {
            pushSnapshot = nil
            return
        }
        isLoadingPush = true
        pushError = nil
        defer { isLoadingPush = false }
        do {
            let fetched = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.listPushDevices(hostId: hostId)
            }
            guard !Task.isCancelled, effectiveHostId == hostId else { return }
            pushSnapshot = fetched
        } catch {
            guard !Task.isCancelled, effectiveHostId == hostId else { return }
            pushError = error.localizedDescription
        }
    }

    private func updatePushEnabled(_ enabled: Bool, current: FfiPushPreferences) async {
        await updatePushPreference(current: current) { $0.enabled = enabled }
    }

    private func updatePushPreference(
        current: FfiPushPreferences,
        mutate: (inout PushPreferences) -> Void
    ) async {
        guard let hostId = effectiveHostId, let core = store.session?.core else { return }
        var next = PushPreferences(
            enabled: current.enabled,
            notifyPermissionRequired: current.notifyPermissionRequired,
            notifyTurnCompleted: current.notifyTurnCompleted,
            notifyAgentError: current.notifyAgentError,
            notifyGoalFinished: current.notifyGoalFinished,
            notifyTimerFired: current.notifyTimerFired,
            includeMessagePreview: current.includeMessagePreview,
            quietHoursEnabled: current.quietHoursEnabled,
            quietStartHour: current.quietStartHour,
            quietEndHour: current.quietEndHour,
            pushGatewayUrl: current.pushGatewayUrl,
            hasGatewayAuthToken: current.hasGatewayAuthToken
        )
        mutate(&next)
        let req = UpdatePushPreferencesRequest(
            preferences: next,
            gatewayAuthToken: nil,
            keepExistingGatewayToken: true
        )
        do {
            pushSnapshot = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.updatePushPreferences(hostId: hostId, req: req)
            }
        } catch {
            pushError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func sendTestPush(deviceId: String) async {
        guard let hostId = effectiveHostId, let core = store.session?.core else { return }
        testingPushDeviceId = deviceId
        defer { testingPushDeviceId = nil }
        do {
            let result = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.testPushNotification(hostId: hostId, deviceId: deviceId)
            }
            store.showToast(
                "\(OrbitL10n.tr("Push test")): \(result.delivered)/\(result.attempted) · \(result.detail)",
                style: result.delivered > 0 ? .success : .warning
            )
        } catch {
            pushError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func unregisterPushDevice(deviceId: String) async {
        guard let hostId = effectiveHostId, let core = store.session?.core else { return }
        do {
            pushSnapshot = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.unregisterPushDevice(hostId: hostId, deviceId: deviceId)
            }
            store.showToast(OrbitL10n.tr("Unregistered push device"), style: .success)
        } catch {
            pushError = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func lspStateColor(_ state: String) -> Color {
        switch state {
        case "ready": return palette.direct
        case "starting": return palette.warning
        case "error": return palette.danger
        case "stopped": return palette.fgMuted
        default: return palette.fgFaint
        }
    }

    private func lspStateTone(_ state: String) -> OrbitSettingsBadgeTone {
        switch state {
        case "ready": return .success
        case "starting": return .warning
        case "error": return .danger
        default: return .neutral
        }
    }

    private func lspStateLabel(_ state: String) -> String {
        switch state {
        case "ready": return OrbitL10n.tr("Ready")
        case "starting": return OrbitL10n.tr("Starting")
        case "error": return OrbitL10n.tr("Error")
        case "stopped": return OrbitL10n.tr("Idle")
        default: return OrbitL10n.tr("Unavailable")
        }
    }

    private func pushPlatformIcon(_ platform: FfiPushPlatform) -> String {
        switch platform {
        case .apns: return "iphone"
        case .fcm: return "apps.iphone"
        case .harmonyPushKit: return "iphone.gen3"
        }
    }

    private func pushPlatformLabel(_ platform: FfiPushPlatform) -> String {
        switch platform {
        case .apns: return "APNs"
        case .fcm: return "FCM"
        case .harmonyPushKit: return "Harmony"
        }
    }
}

// MARK: - 2. Appearance Settings (Theme Cards, Zoom, Orthogonal Typography, 3 Font Pickers, Diff & Step Display — NO Composer Footer)

struct OrbitMacSettingsAppearanceView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let highlightedSettingId: String?

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let l10n = OrbitLocalizationState.shared

    @State private var installedFontFamilies: [String] = []
    @State private var installedMonospaceFamilies: [String] = []

    private static let curatedUiPresets: [String] = ["SF Pro Text", "Inter", "Helvetica Neue", "Avenir Next"]
    private static let curatedContentPresets: [String] = ["SF Pro Text", "New York", "Georgia", "Inter", "Iowan Old Style"]
    private static let curatedCodePresets: [String] = ["SF Mono", "JetBrains Mono", "Menlo", "Fira Code", "Cascadia Code", "Hack"]

    var body: some View {
        let _ = l10n.revision

        Form {
            Section(OrbitL10n.tr("Theme")) {
                HStack(spacing: 12) {
                    themePreviewCard(
                        mode: .system,
                        title: OrbitL10n.tr("System"),
                        subtitle: OrbitL10n.tr("Match macOS")
                    )
                    themePreviewCard(
                        mode: .light,
                        title: OrbitL10n.tr("Light"),
                        subtitle: OrbitL10n.tr("Alabaster Paper")
                    )
                    themePreviewCard(
                        mode: .dark,
                        title: OrbitL10n.tr("Dark"),
                        subtitle: OrbitL10n.tr("Raycast Obsidian")
                    )
                }
                .padding(.vertical, 4)
                .orbitSettingsHighlight(active: highlightedSettingId == "settings.groupTheme", accent: nil)
            }

            Section(OrbitL10n.tr("Interface Zoom & Orthogonal Typography")) {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(OrbitL10n.tr("Interface Zoom"))
                            .fontWeight(.medium)
                        Text(OrbitL10n.tr("Scales window chrome and typography smoothly (80% – 150%)"))
                            .font(.caption)
                            .foregroundStyle(palette.fgMuted)
                    }
                    Spacer()
                    HStack(spacing: 6) {
                        Button {
                            preferences.adjustZoom(by: -0.10)
                        } label: {
                            Image(systemName: "minus")
                                .frame(width: 22, height: 22)
                        }
                        .disabled(!preferences.canZoomOut)

                        Text("\(Int((preferences.uiScale * 100).rounded()))%")
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .monospacedDigit()
                            .frame(minWidth: 46)

                        Button {
                            preferences.adjustZoom(by: 0.10)
                        } label: {
                            Image(systemName: "plus")
                                .frame(width: 22, height: 22)
                        }
                        .disabled(!preferences.canZoomIn)

                        Button(OrbitL10n.tr("Reset")) {
                            preferences.resetZoom()
                        }
                        .controlSize(.small)
                        .disabled(preferences.isDefaultZoom)
                    }
                }
                .orbitSettingsHighlight(active: highlightedSettingId == "settings.windowZoom", accent: nil)

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(OrbitL10n.tr("Reading Font Size"))
                        Spacer()
                        Text("\(Int(preferences.readingFontSize)) pt")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(palette.fgMuted)
                    }
                    Slider(
                        value: $preferences.readingFontSize,
                        in: OrbitPlatformDensity.minReadingFontSize...OrbitPlatformDensity.maxReadingFontSize,
                        step: 1
                    )
                }
                .orbitSettingsHighlight(active: highlightedSettingId == "settings.conversationTextSize", accent: nil)

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(OrbitL10n.tr("Code Font Size"))
                        Spacer()
                        Text(String(format: "%.1f pt", preferences.codeFontSize))
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(palette.fgMuted)
                    }
                    Slider(
                        value: $preferences.codeFontSize,
                        in: OrbitPlatformDensity.minCodeFontSize...OrbitPlatformDensity.maxCodeFontSize,
                        step: 0.5
                    )
                }
                .orbitSettingsHighlight(active: highlightedSettingId == "settings.codeTextSize", accent: nil)
            }

            Section(OrbitL10n.tr("Font Families")) {
                fontFamilyPickerRow(
                    title: OrbitL10n.tr("Interface Font"),
                    selection: Binding(
                        get: { preferences.fontFamilies.uiFontFamily ?? "" },
                        set: { next in
                            var updated = preferences.fontFamilies
                            updated.uiFontFamily = OrbitFontFamilySettings.normalizeFamilyName(next)
                            preferences.fontFamilies = updated
                        }
                    ),
                    presets: Self.curatedUiPresets,
                    available: installedFontFamilies,
                    previewSample: "Orbit Workspace · Command Palette ⌘K",
                    previewFont: preferences.density.uiFont(size: 13, scaled: false)
                )
                .orbitSettingsHighlight(active: highlightedSettingId == "settings.uiFont", accent: nil)

                fontFamilyPickerRow(
                    title: OrbitL10n.tr("Conversation Content Font"),
                    selection: Binding(
                        get: { preferences.fontFamilies.contentFontFamily ?? "" },
                        set: { next in
                            var updated = preferences.fontFamilies
                            updated.contentFontFamily = OrbitFontFamilySettings.normalizeFamilyName(next)
                            preferences.fontFamilies = updated
                        }
                    ),
                    presets: Self.curatedContentPresets,
                    available: installedFontFamilies,
                    previewSample: "Refactored the scheduler to preserve zero-downtime shims.",
                    previewFont: preferences.density.contentFont(size: preferences.readingFontSize, scaled: false)
                )
                .orbitSettingsHighlight(active: highlightedSettingId == "settings.contentFont", accent: nil)

                fontFamilyPickerRow(
                    title: OrbitL10n.tr("Monospace Code Font"),
                    selection: Binding(
                        get: { preferences.fontFamilies.codeFontFamily ?? "" },
                        set: { next in
                            var updated = preferences.fontFamilies
                            updated.codeFontFamily = OrbitFontFamilySettings.normalizeFamilyName(next)
                            preferences.fontFamilies = updated
                        }
                    ),
                    presets: Self.curatedCodePresets,
                    available: installedMonospaceFamilies.isEmpty ? installedFontFamilies : installedMonospaceFamilies,
                    previewSample: "let route = OrbitTaskRoutingModel.buildPresetPolicy(policy, preset: .qualityFirst)",
                    previewFont: preferences.density.codeFont(size: preferences.codeFontSize, scaled: false)
                )
                .orbitSettingsHighlight(active: highlightedSettingId == "settings.codeFont", accent: nil)

                if preferences.fontFamilies != .systemDefault {
                    HStack {
                        Spacer()
                        Button(OrbitL10n.tr("Reset Font Families to System Defaults")) {
                            preferences.fontFamilies = .systemDefault
                        }
                        .controlSize(.small)
                    }
                }
            }

            Section(OrbitL10n.tr("Diff Review & Timeline Steps")) {
                Picker(OrbitL10n.tr("Code Review Diff Layout"), selection: $preferences.diffLayoutMode) {
                    Text(OrbitL10n.tr("Unified")).tag(OrbitMacWindowPreferences.DiffLayoutMode.unified)
                    Text(OrbitL10n.tr("Split")).tag(OrbitMacWindowPreferences.DiffLayoutMode.split)
                }
                .pickerStyle(.segmented)
                .orbitSettingsHighlight(active: highlightedSettingId == "settings.diffLayout", accent: nil)

                VStack(alignment: .leading, spacing: 4) {
                    Picker(
                        OrbitL10n.tr("Step Display Mode"),
                        selection: Binding(
                            get: { preferences.stepDisplayMode },
                            set: { mode in store.persistStepDisplayMode(mode) }
                        )
                    ) {
                        Text(OrbitL10n.tr("Always Collapsed")).tag(OrbitMacWindowPreferences.StepDisplayMode.alwaysCollapsed)
                        Text(OrbitL10n.tr("Active Only (Default)")).tag(OrbitMacWindowPreferences.StepDisplayMode.expandActive)
                        Text(OrbitL10n.tr("Always Expanded")).tag(OrbitMacWindowPreferences.StepDisplayMode.alwaysExpanded)
                    }
                    Text(stepDisplayModeDescription(preferences.stepDisplayMode))
                        .font(.caption)
                        .foregroundStyle(palette.fgMuted)
                }
                .orbitSettingsHighlight(active: highlightedSettingId == "settings.stepDisplay", accent: nil)
            }
        }
        .formStyle(.grouped)
        .task {
            let loaded = await OrbitSettingsFontFamilyCache.shared.loadIfNeeded()
            guard !Task.isCancelled else { return }
            installedFontFamilies = loaded.all
            installedMonospaceFamilies = loaded.monospace
        }
    }

    private func stepDisplayModeDescription(_ mode: OrbitMacWindowPreferences.StepDisplayMode) -> String {
        switch mode {
        case .alwaysCollapsed:
            return OrbitL10n.tr("Keeps all step groups collapsed unless an unrecovered error occurs (synced across devices).")
        case .expandActive:
            return OrbitL10n.tr("Automatically expands the active step group while working and collapses once settled or replying (synced across devices).")
        case .alwaysExpanded:
            return OrbitL10n.tr("Keeps outer step groups expanded for all turns; earlier steps (>12) and step details remain collapsed by default (synced across devices).")
        }
    }

    private func themePreviewCard(
        mode: OrbitAppearanceMode,
        title: String,
        subtitle: String
    ) -> some View {
        let isSelected = preferences.appearanceMode == mode
        return Button {
            withAnimation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion)) {
                store.persistThemeMode(mode)
            }
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                themeSwatchGraphic(for: mode)
                    .frame(height: 54)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(
                                isSelected ? palette.primary : Color(nsColor: .separatorColor).opacity(0.65),
                                lineWidth: isSelected ? 1.5 : 0.5
                            )
                    )

                HStack(spacing: 4) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(title)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.primary)
                        Text(subtitle)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .symbolRenderingMode(.monochrome)
                            .font(.system(size: 13))
                            .foregroundStyle(.primary)
                    }
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isSelected ? Color(nsColor: .tertiarySystemFill) : Color(nsColor: .quaternarySystemFill))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        isSelected ? palette.primary.opacity(0.55) : Color(nsColor: .separatorColor).opacity(0.55),
                        lineWidth: isSelected ? 1 : 0.5
                    )
            )
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func themeSwatchGraphic(for mode: OrbitAppearanceMode) -> some View {
        switch mode {
        case .light:
            miniWindowCanvas(sidebar: Color(hex: "#F1F3F6"), stage: Color(hex: "#FCFCFE"), line: Color(hex: "#14161D"))
        case .dark:
            miniWindowCanvas(sidebar: Color(hex: "#0B0C10"), stage: Color(hex: "#17181E"), line: Color(hex: "#F1F2F7"))
        case .system:
            HStack(spacing: 0) {
                miniWindowCanvas(sidebar: Color(hex: "#F1F3F6"), stage: Color(hex: "#FCFCFE"), line: Color(hex: "#14161D"))
                miniWindowCanvas(sidebar: Color(hex: "#0B0C10"), stage: Color(hex: "#17181E"), line: Color(hex: "#F1F2F7"))
            }
        }
    }

    private func miniWindowCanvas(sidebar: Color, stage: Color, line: Color) -> some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 2.5) {
                    Circle().fill(Color.red.opacity(0.75)).frame(width: 4, height: 4)
                    Circle().fill(Color.yellow.opacity(0.75)).frame(width: 4, height: 4)
                    Circle().fill(Color.green.opacity(0.75)).frame(width: 4, height: 4)
                }
                RoundedRectangle(cornerRadius: 2).fill(line.opacity(0.18)).frame(height: 5)
                RoundedRectangle(cornerRadius: 2).fill(line.opacity(0.10)).frame(height: 5)
                Spacer()
            }
            .padding(6)
            .frame(width: 34)
            .background(sidebar)

            VStack(alignment: .leading, spacing: 5) {
                RoundedRectangle(cornerRadius: 2).fill(line.opacity(0.24)).frame(width: 44, height: 5)
                RoundedRectangle(cornerRadius: 2).fill(line.opacity(0.12)).frame(height: 4)
                RoundedRectangle(cornerRadius: 2).fill(line.opacity(0.12)).frame(width: 38, height: 4)
                Spacer()
            }
            .padding(7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(stage)
        }
    }

    private func fontFamilyPickerRow(
        title: String,
        selection: Binding<String>,
        presets: [String],
        available: [String],
        previewSample: String,
        previewFont: Font
    ) -> some View {
        let installedSet = Set(available)
        let installedPresets = presets.filter { installedSet.contains($0) }
        let remainingFamilies = available.filter { !installedPresets.contains($0) }
        let currentSelection = selection.wrappedValue
        let hasUnlistedSelection = !currentSelection.isEmpty
            && !installedPresets.contains(currentSelection)
            && !remainingFamilies.contains(currentSelection)

        return VStack(alignment: .leading, spacing: 6) {
            Picker(title, selection: selection) {
                Text(OrbitL10n.tr("System Default")).tag("")
                if hasUnlistedSelection {
                    Text(currentSelection).tag(currentSelection)
                }
                if !installedPresets.isEmpty {
                    Divider()
                    ForEach(installedPresets, id: \.self) { family in
                        Text(family).tag(family)
                    }
                }
                if !remainingFamilies.isEmpty {
                    Divider()
                    ForEach(remainingFamilies, id: \.self) { family in
                        Text(family).tag(family)
                    }
                }
            }
            Text(previewSample)
                .font(previewFont)
                .foregroundStyle(palette.fgSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
    }
}

// MARK: - 3. Shortcuts Settings (Global Hotkey + Interactive 26-Action Keybinding Recorder)

private final class OrbitShortcutMonitorTokenBox: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<Any?>(initialState: nil)

    private struct SendableMonitorToken: @unchecked Sendable {
        let token: Any
    }

    func replace(with monitor: Any?) {
        let previous = lock.withLock { state -> Any? in
            let old = state
            state = monitor
            return old
        }
        Self.removeMonitorIfNeeded(previous)
    }

    func invalidate() {
        replace(with: nil)
    }

    deinit {
        invalidate()
    }

    private static func removeMonitorIfNeeded(_ monitor: Any?) {
        guard let monitor else { return }
        if Thread.isMainThread {
            NSEvent.removeMonitor(monitor)
        } else {
            let boxed = SendableMonitorToken(token: monitor)
            DispatchQueue.main.async {
                NSEvent.removeMonitor(boxed.token)
            }
        }
    }
}

@MainActor
final class OrbitShortcutRecorderMonitor {
    private let tokenBox = OrbitShortcutMonitorTokenBox()
    private weak var boundStore: OrbitMacAppStore?

    func start(store: OrbitMacAppStore, onKeyDown: @escaping @MainActor (NSEvent) -> NSEvent?) {
        stop()
        boundStore = store
        store.shortcuts.isRecordingShortcut = true
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            onKeyDown(event)
        }
        tokenBox.replace(with: monitor)
    }

    func stop() {
        tokenBox.invalidate()
        boundStore?.shortcuts.isRecordingShortcut = false
        boundStore = nil
    }

    deinit {
        tokenBox.invalidate()
    }
}

struct OrbitMacSettingsShortcutsView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    @Bindable var hotkeyController: OrbitMacGlobalHotkeyController
    let highlightedSettingId: String?
    let onHotkeyPresetChanged: (OrbitGlobalHotkeyPreset) -> Void

    @Environment(\.orbitPalette) private var palette
    private let l10n = OrbitLocalizationState.shared

    @State private var shortcutFilter: String = ""
    @State private var recordingActionId: OrbitShortcutActionId? = nil
    @State private var recorderFeedback: String? = nil
    @State private var pendingConflict: (actionId: OrbitShortcutActionId, chord: OrbitKeyChord, conflict: OrbitShortcutActionDefinition)? = nil
    @State private var recorderMonitor = OrbitShortcutRecorderMonitor()

    private var customCount: Int {
        store.shortcuts.customBindings.count
    }

    var body: some View {
        let _ = l10n.revision
        let _ = store.shortcuts.revision

        Form {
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

            Section {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(palette.fgMuted)
                        .font(.system(size: 12))
                    TextField(OrbitL10n.tr("Filter 26 actions or key chords…"), text: $shortcutFilter)
                        .textFieldStyle(.plain)
                    if !shortcutFilter.isEmpty {
                        Button {
                            shortcutFilter = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(palette.fgMuted)
                        }
                        .buttonStyle(.plain)
                    }
                    Divider().frame(height: 14)
                    Button(OrbitL10n.tr("Reset All Defaults")) {
                        stopRecording()
                        store.shortcuts.resetAll()
                        store.persistCustomKeybindings()
                        store.showToast(OrbitL10n.tr("Reset all shortcuts to defaults"), style: .info)
                    }
                    .controlSize(.small)
                    .disabled(customCount == 0)
                }

                if let feedback = recorderFeedback {
                    OrbitSettingsFeedbackBanner(message: feedback, tone: .warning) {
                        recorderFeedback = nil
                    }
                }

                if let conflictState = pendingConflict {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .foregroundStyle(palette.warning)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(
                                OrbitL10n.fmt(
                                    "%@ is already assigned to %@",
                                    conflictState.chord.macDisplayString,
                                    Self.localizedActionLabel(conflictState.conflict.id)
                                )
                            )
                            .font(.system(size: 12, weight: .medium))
                            Text(OrbitL10n.tr("Swap chords between the two actions?"))
                                .font(.caption)
                                .foregroundStyle(palette.fgMuted)
                        }
                        Spacer()
                        Button(OrbitL10n.tr("Cancel")) {
                            pendingConflict = nil
                        }
                        .controlSize(.small)
                        Button(OrbitL10n.tr("Swap")) {
                            store.shortcuts.swapOrAssign(conflictState.chord, for: conflictState.actionId)
                            store.persistCustomKeybindings()
                            pendingConflict = nil
                            recorderFeedback = nil
                            store.showToast(OrbitL10n.tr("Swapped keyboard shortcuts"), style: .success)
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                    }
                    .padding(8)
                    .background(palette.warning.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            } header: {
                HStack {
                    Text(OrbitL10n.tr("Interactive Keybindings (26 Actions)"))
                    if customCount > 0 {
                        OrbitSettingsStatusBadge(text: "\(customCount) \(OrbitL10n.tr("Custom"))", tone: .info)
                    }
                }
            }

            let contextualRows = filteredContextualComposerShortcuts()
            if !contextualRows.isEmpty {
                Section(OrbitL10n.tr("Composer Send Shortcuts")) {
                    ForEach(contextualRows, id: \.id) { row in
                        HStack(spacing: 10) {
                            Text(row.label)
                                .fontWeight(.medium)
                            Spacer()
                            Text(row.keys)
                                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(palette.fgSecondary)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(palette.borderDefault, lineWidth: 0.5)
                                )
                        }
                    }
                }
            }

            ForEach(OrbitShortcutScope.allCases, id: \.self) { scope in
                let actions = filteredActions(for: scope)
                if !actions.isEmpty {
                    Section(Self.scopeTitle(scope)) {
                        ForEach(actions) { def in
                            shortcutRow(def)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onChange(of: store.shortcuts.isRecordingShortcut) { _, isRecording in
            if !isRecording && recordingActionId != nil {
                stopRecording()
            }
        }
        .onDisappear {
            stopRecording()
        }
    }

    private struct ContextualShortcutRow: Identifiable {
        let id: String
        let label: String
        let keys: String
    }

    private func filteredContextualComposerShortcuts() -> [ContextualShortcutRow] {
        let isSteer = store.composer.deliveryMode == .steer
        let primaryKeys = preferences.sendOnEnter ? "↵" : "⌘↵"
        let newlineKeys = preferences.sendOnEnter ? "⇧↵" : "↵"
        let altKeys = OrbitMacComposerLogic.alternateSendShortcutLabel(sendOnEnter: preferences.sendOnEnter)
        let rows: [ContextualShortcutRow] = [
            ContextualShortcutRow(
                id: "primary-send",
                label: isSteer
                    ? OrbitL10n.tr("Send or Steer Running Agent")
                    : OrbitL10n.tr("Send or Queue Prompt"),
                keys: primaryKeys
            ),
            ContextualShortcutRow(
                id: "newline",
                label: OrbitL10n.tr("Insert New Line"),
                keys: newlineKeys
            ),
            ContextualShortcutRow(
                id: "alt-send",
                label: isSteer
                    ? OrbitL10n.tr("Queue Follow-Up While Running")
                    : OrbitL10n.tr("Steer Running Agent"),
                keys: altKeys
            ),
            ContextualShortcutRow(
                id: "stop-generation",
                label: OrbitL10n.tr("Stop Generation"),
                keys: "Esc Esc"
            ),
        ]
        let q = shortcutFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return rows }
        return rows.filter {
            $0.label.lowercased().contains(q) || $0.keys.lowercased().contains(q)
        }
    }

    private func filteredActions(for scope: OrbitShortcutScope) -> [OrbitShortcutActionDefinition] {
        let q = shortcutFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return OrbitShortcutRegistryLogic.actions.filter { def in
            guard def.scope == scope else { return false }
            guard !q.isEmpty else { return true }
            let label = Self.localizedActionLabel(def.id).lowercased()
            let chord = store.shortcuts.effectiveChord(for: def.id)
            return label.contains(q)
                || def.id.rawValue.lowercased().contains(q)
                || chord.canonicalString.lowercased().contains(q)
                || chord.macDisplayString.lowercased().contains(q)
        }
    }

    private func shortcutRow(_ def: OrbitShortcutActionDefinition) -> some View {
        let isRecording = recordingActionId == def.id
        let effective = store.shortcuts.effectiveChord(for: def.id)
        let isCustom = store.shortcuts.customBindings[def.id.rawValue] != nil

        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(Self.localizedActionLabel(def.id))
                        .fontWeight(.medium)
                    if isCustom {
                        OrbitSettingsStatusBadge(text: OrbitL10n.tr("Custom"), tone: .info)
                    }
                }
                if let alt = def.altDefaultChord, !isCustom {
                    Text("\(OrbitL10n.tr("Also")): \(alt.macDisplayString)")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(palette.fgMuted)
                }
            }

            Spacer()

            if isRecording {
                Button {
                    stopRecording()
                } label: {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(palette.danger)
                            .frame(width: 6, height: 6)
                        Text(OrbitL10n.tr("Press shortcut… (Esc to cancel)"))
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(palette.accentSky.opacity(0.16), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(palette.accentSky, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
            } else {
                Button {
                    startRecording(for: def.id)
                } label: {
                    Text(effective.macDisplayString)
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(palette.fgPrimary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(palette.recessed, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(palette.borderDefault, lineWidth: 0.5)
                        )
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Click to record a new keyboard shortcut"))
            }

            if isCustom {
                Button {
                    store.shortcuts.setCustomChord(nil, for: def.id)
                    store.persistCustomKeybindings()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 11))
                }
                .controlSize(.small)
                .help(OrbitL10n.fmt("Reset to default (%@)", def.defaultChord.macDisplayString))
            }
        }
        .orbitSettingsHighlight(active: highlightedSettingId == def.labelKey, accent: nil)
    }

    // MARK: AppKit NSEvent Keybinding Recorder

    private func startRecording(for actionId: OrbitShortcutActionId) {
        stopRecording()
        recordingActionId = actionId
        recorderFeedback = nil
        pendingConflict = nil

        recorderMonitor.start(store: store) { event in
            guard let targetAction = recordingActionId else { return event }

            // Bare Escape cancels recording cleanly without closing the Settings sheet.
            let cleanMods = event.modifierFlags.intersection([.command, .control, .option, .shift])
            if event.keyCode == 53 && cleanMods.isEmpty {
                stopRecording()
                return nil
            }

            // Modified Escape (e.g. ⌘Esc) is never a valid rebindable shortcut.
            if event.keyCode == 53 {
                recorderFeedback = OrbitL10n.tr("Escape cannot be assigned to a keyboard shortcut.")
                return nil
            }

            guard let chord = Self.chord(from: event) else {
                recorderFeedback = OrbitL10n.tr("Include ⌘, ⌃, ⌥, or use a function key (F1–F12).")
                return nil
            }

            if OrbitShortcutRegistryLogic.isOsReservedChord(chord, isMac: true) {
                recorderFeedback = OrbitL10n.fmt(
                    "%@ is reserved by macOS and cannot be reassigned.",
                    chord.macDisplayString
                )
                return nil
            }

            let conflicts = OrbitShortcutRegistryLogic.findConflicts(
                for: targetAction,
                candidateChord: chord.canonicalString,
                customKeybindings: store.shortcuts.customBindings,
                isMac: true
            )
            stopRecording()
            if let firstConflict = conflicts.first {
                pendingConflict = (actionId: targetAction, chord: chord, conflict: firstConflict)
            } else {
                store.shortcuts.setCustomChord(chord, for: targetAction)
                store.persistCustomKeybindings()
                store.showToast(
                    OrbitL10n.fmt("Bound %@ to %@", Self.localizedActionLabel(targetAction), chord.macDisplayString),
                    style: .success
                )
            }
            return nil
        }
    }

    private func stopRecording() {
        recorderMonitor.stop()
        recordingActionId = nil
        store.shortcuts.isRecordingShortcut = false
    }

    private static func chord(from event: NSEvent) -> OrbitKeyChord? {
        // Escape (keyCode 53) is never rebindable and must not fall through to raw "\u{1b}".
        if event.keyCode == 53 {
            return nil
        }

        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        var mods: OrbitKeyModifiers = []
        if flags.contains(.command) { mods.insert(.mod) }
        if flags.contains(.control) { mods.insert(.control) }
        if flags.contains(.option) { mods.insert(.option) }
        if flags.contains(.shift) { mods.insert(.shift) }

        let specialKey: String? = {
            switch event.keyCode {
            case 36, 76: return "Enter"
            case 48: return "Tab"
            case 49: return "Space"
            case 51: return "Backspace"
            case 53: return nil
            case 117: return "Delete"
            case 123: return "ArrowLeft"
            case 124: return "ArrowRight"
            case 125: return "ArrowDown"
            case 126: return "ArrowUp"
            case 122: return "F1"
            case 120: return "F2"
            case 99: return "F3"
            case 118: return "F4"
            case 96: return "F5"
            case 97: return "F6"
            case 98: return "F7"
            case 100: return "F8"
            case 101: return "F9"
            case 109: return "F10"
            case 103: return "F11"
            case 111: return "F12"
            default: return nil
            }
        }()

        let rawKey: String
        if let specialKey {
            rawKey = specialKey
        } else if let chars = event.charactersIgnoringModifiers, !chars.isEmpty {
            rawKey = chars
        } else {
            return nil
        }

        guard let base = OrbitShortcutRegistryLogic.normalizeBaseKey(rawKey),
              base != "Escape" else {
            return nil
        }
        let isFunctionKey = base.hasPrefix("F") && Int(base.dropFirst()).map({ (1...12).contains($0) }) == true
        guard mods.contains(.mod)
            || mods.contains(.control)
            || mods.contains(.option)
            || isFunctionKey
            || (mods == [.shift] && base == "Tab") else {
            return nil
        }
        return OrbitKeyChord(key: base, modifiers: mods)
    }

    private static func scopeTitle(_ scope: OrbitShortcutScope) -> String {
        switch scope {
        case .global: return OrbitL10n.tr("Global & Navigation")
        case .stage: return OrbitL10n.tr("Conversation Stage")
        case .panels: return OrbitL10n.tr("Panels & Workbench")
        case .composer: return OrbitL10n.tr("Composer")
        case .approvals: return OrbitL10n.tr("Approvals")
        }
    }

    private static func localizedActionLabel(_ id: OrbitShortcutActionId) -> String {
        switch id {
        case .commandPalette: return OrbitL10n.tr("Command Palette")
        case .openWorkspaceDirectory: return OrbitL10n.tr("Workspace Directory")
        case .prevWorkspaceSession: return OrbitL10n.tr("Previous Session in Workspace")
        case .nextWorkspaceSession: return OrbitL10n.tr("Next Session in Workspace")
        case .find: return OrbitL10n.tr("Find in Conversation")
        case .sidebarFilter: return OrbitL10n.tr("Filter Sidebar Conversations")
        case .openSettings: return OrbitL10n.tr("Open Settings")
        case .newConversation: return OrbitL10n.tr("New Conversation")
        case .openGlobalOverview: return OrbitL10n.tr("Open Personal Agent")
        case .nextAttention: return OrbitL10n.tr("Next Pending Approval")
        case .toggleSidebar: return OrbitL10n.tr("Toggle Left Sidebar")
        case .toggleSidePanel: return OrbitL10n.tr("Toggle Right Workbench")
        case .newSideTab: return OrbitL10n.tr("New Side Panel Tab")
        case .reopenClosedSideTab: return OrbitL10n.tr("Reopen Closed Tab")
        case .toggleOverviewHud: return OrbitL10n.tr("Toggle Stage Overview HUD")
        case .quickOpenFile: return OrbitL10n.tr("Quick Open File")
        case .toggleDiff: return OrbitL10n.tr("Toggle Diff Review")
        case .toggleTerminal: return OrbitL10n.tr("Toggle Terminal")
        case .toggleSideQuestion: return OrbitL10n.tr("Side Question (/btw)")
        case .openExternalEditor: return OrbitL10n.tr("Open in External Editor")
        case .cycleMode: return OrbitL10n.tr("Cycle Permission Mode")
        case .approveAllow: return OrbitL10n.tr("Approve Request")
        case .approveAlways: return OrbitL10n.tr("Always Allow in Session")
        case .approveDeny: return OrbitL10n.tr("Deny Request")
        case .approvalPrev: return OrbitL10n.tr("Previous Pending Approval")
        case .approvalNext: return OrbitL10n.tr("Next Pending Approval in Queue")
        }
    }
}

// MARK: - 4. Structured Voice Settings (AVCaptureDevice Mic Picker, STT/Whisper Models, TTS & Test Speech)

private struct OrbitVoiceWireConfig: Codable, Equatable, Sendable {
    var enabled: Bool = false
    var stt_backend: String = "local_whisper"
    var tts_backend: String = "system_native"
    var language: String? = nil
    var vad_threshold: Double = 0.012
    var preroll_ms: Int = 300
    var silence_hangover_ms: Int = 750
    var auto_speak_responses: Bool = false
    var voice_id: String? = nil
    var openai_endpoint_url: String? = nil
    var openai_api_key_env: String? = nil
    var stt_model_id: String = "whisper-base-q5"
    var tts_model_id: String = "kokoro-82m-q8"

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        stt_backend = try c.decodeIfPresent(String.self, forKey: .stt_backend) ?? "local_whisper"
        tts_backend = try c.decodeIfPresent(String.self, forKey: .tts_backend) ?? "system_native"
        language = try c.decodeIfPresent(String.self, forKey: .language)
        vad_threshold = try c.decodeIfPresent(Double.self, forKey: .vad_threshold) ?? 0.012
        preroll_ms = try c.decodeIfPresent(Int.self, forKey: .preroll_ms) ?? 300
        silence_hangover_ms = try c.decodeIfPresent(Int.self, forKey: .silence_hangover_ms) ?? 750
        auto_speak_responses = try c.decodeIfPresent(Bool.self, forKey: .auto_speak_responses) ?? false
        voice_id = try c.decodeIfPresent(String.self, forKey: .voice_id)
        openai_endpoint_url = try c.decodeIfPresent(String.self, forKey: .openai_endpoint_url)
        openai_api_key_env = try c.decodeIfPresent(String.self, forKey: .openai_api_key_env)
        stt_model_id = try c.decodeIfPresent(String.self, forKey: .stt_model_id) ?? "whisper-base-q5"
        tts_model_id = try c.decodeIfPresent(String.self, forKey: .tts_model_id) ?? "kokoro-82m-q8"
    }
}

private struct OrbitVoiceModelDescriptor: Decodable, Identifiable, Equatable, Sendable {
    let id: String
    let kind: String
    let name: String
    let size_bytes: UInt64
    let installed: Bool
}

private struct OrbitVoiceWireState: Decodable, Equatable, Sendable {
    let config: OrbitVoiceWireConfig
    let models: [OrbitVoiceModelDescriptor]?
}

private struct OrbitSystemVoiceOption: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let language: String
}

private final class OrbitSettingsTtsPlaybackBox: NSObject, AVSpeechSynthesizerDelegate, AVAudioPlayerDelegate, @unchecked Sendable {
    private struct State {
        var synthesizer: AVSpeechSynthesizer?
        var audioPlayer: AVAudioPlayer?
        var synthesisTask: Task<Void, Never>?
        var onFinished: (@MainActor () -> Void)?
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    func configure(onFinished: @escaping @MainActor () -> Void) {
        lock.withLock { state in
            state.onFinished = onFinished
        }
    }

    func replaceSynthesisTask(_ task: Task<Void, Never>?) {
        let previous = lock.withLock { state -> Task<Void, Never>? in
            let old = state.synthesisTask
            state.synthesisTask = task
            return old
        }
        previous?.cancel()
    }

    func speakUtterance(_ utterance: AVSpeechUtterance) {
        stopPlaybackOnly()
        let synth = lock.withLock { state -> AVSpeechSynthesizer in
            if let existing = state.synthesizer {
                return existing
            }
            let created = AVSpeechSynthesizer()
            created.delegate = self
            state.synthesizer = created
            return created
        }
        synth.speak(utterance)
    }

    func playAudio(_ player: AVAudioPlayer) -> Bool {
        stopPlaybackOnly()
        player.delegate = self
        player.prepareToPlay()
        lock.withLock { state in
            state.audioPlayer = player
        }
        if player.play() {
            return true
        }
        lock.withLock { state in
            if state.audioPlayer === player {
                state.audioPlayer = nil
            }
        }
        player.delegate = nil
        return false
    }

    func stopAll() {
        let (task, synth, player) = lock.withLock { state -> (Task<Void, Never>?, AVSpeechSynthesizer?, AVAudioPlayer?) in
            let t = state.synthesisTask
            let s = state.synthesizer
            let p = state.audioPlayer
            state.synthesisTask = nil
            state.audioPlayer = nil
            return (t, s, p)
        }
        task?.cancel()
        if let player {
            player.delegate = nil
            player.stop()
        }
        if let synth, synth.isSpeaking {
            synth.stopSpeaking(at: .immediate)
        }
    }

    private func stopPlaybackOnly() {
        let (synth, player) = lock.withLock { state -> (AVSpeechSynthesizer?, AVAudioPlayer?) in
            let s = state.synthesizer
            let p = state.audioPlayer
            state.audioPlayer = nil
            return (s, p)
        }
        if let player {
            player.delegate = nil
            player.stop()
        }
        if let synth, synth.isSpeaking {
            synth.stopSpeaking(at: .immediate)
        }
    }

    func teardown() {
        let (task, synth, player) = lock.withLock { state -> (Task<Void, Never>?, AVSpeechSynthesizer?, AVAudioPlayer?) in
            let t = state.synthesisTask
            let s = state.synthesizer
            let p = state.audioPlayer
            state.synthesisTask = nil
            state.synthesizer = nil
            state.audioPlayer = nil
            state.onFinished = nil
            return (t, s, p)
        }
        task?.cancel()
        if let player {
            player.delegate = nil
            player.stop()
        }
        if let synth {
            synth.delegate = nil
            if synth.isSpeaking {
                synth.stopSpeaking(at: .immediate)
            }
        }
    }

    deinit {
        teardown()
    }

    private func notifyFinishedIfIdle() {
        let callback: (@MainActor () -> Void)? = lock.withLock { state in
            let synthBusy = state.synthesizer?.isSpeaking ?? false
            let playerBusy = state.audioPlayer?.isPlaying ?? false
            guard !synthBusy, !playerBusy else { return nil }
            return state.onFinished
        }
        if let callback {
            Task { @MainActor in callback() }
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        notifyFinishedIfIdle()
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        notifyFinishedIfIdle()
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        lock.withLock { state in
            if state.audioPlayer === player {
                state.audioPlayer = nil
            }
        }
        notifyFinishedIfIdle()
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        lock.withLock { state in
            if state.audioPlayer === player {
                state.audioPlayer = nil
            }
        }
        notifyFinishedIfIdle()
    }
}

@MainActor
@Observable
private final class OrbitSettingsTtsPreviewPlayer {
    private(set) var isSpeaking: Bool = false

    @ObservationIgnored
    private let box = OrbitSettingsTtsPlaybackBox()

    init() {
        box.configure { [weak self] in
            self?.isSpeaking = false
        }
    }

    deinit {
        box.teardown()
    }

    func stop() {
        box.stopAll()
        isSpeaking = false
    }

    func preview(
        text: String,
        ttsBackend: String,
        language: String?,
        voiceId: String?,
        hostId: String?,
        desktop: OrbitDesktopCore?
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        stop()

        let trimmedVoiceId = voiceId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveVoiceId = (trimmedVoiceId?.isEmpty == false) ? trimmedVoiceId : nil
        let effectiveLanguage = language?.trimmingCharacters(in: .whitespacesAndNewlines)

        if ttsBackend != "system_native", let desktop, let hostId {
            isSpeaking = true
            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.box.replaceSynthesisTask(nil) }
                do {
                    let wavBytes: Data? = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                        let rawJson = try desktop.synthesizeVoiceSpeechJson(
                            hostId: hostId,
                            text: trimmed,
                            language: effectiveLanguage,
                            voiceId: effectiveVoiceId
                        )
                        guard let data = rawJson.data(using: .utf8) else { return nil }
                        let speech = try JSONDecoder().decode(OrbitMacVoiceSpeechResult.self, from: data)
                        return Data(base64Encoded: speech.audioWavBase64)
                    }
                    guard !Task.isCancelled else { return }
                    if let wavBytes, !wavBytes.isEmpty,
                       let player = try? AVAudioPlayer(data: wavBytes),
                       self.box.playAudio(player) {
                        self.isSpeaking = true
                        return
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                }
                self.speakNative(trimmed, language: effectiveLanguage, voiceId: effectiveVoiceId)
            }
            box.replaceSynthesisTask(task)
            return
        }

        speakNative(trimmed, language: effectiveLanguage, voiceId: effectiveVoiceId)
    }

    private func speakNative(_ text: String, language: String?, voiceId: String?) {
        let utterance = AVSpeechUtterance(string: text)
        if let voiceId, let matched = AVSpeechSynthesisVoice(identifier: voiceId) {
            utterance.voice = matched
        } else if let language, !language.isEmpty {
            utterance.voice = AVSpeechSynthesisVoice(language: language)
        }
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        isSpeaking = true
        box.speakUtterance(utterance)
    }
}

struct OrbitMacSettingsVoiceView: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String?

    @Environment(\.orbitPalette) private var palette
    private let l10n = OrbitLocalizationState.shared

    private static let selectedMicDefaultsKey = "orbit.macos.voiceInputDeviceId"

    @State private var config = OrbitVoiceWireConfig()
    @State private var models: [OrbitVoiceModelDescriptor] = []
    @State private var isLoading: Bool = false
    @State private var isSaving: Bool = false
    @State private var busyModelId: String? = nil
    @State private var errorMessage: String? = nil

    @State private var availableMics: [(id: String, name: String)] = []
    @State private var selectedMicId: String = UserDefaults.standard.string(forKey: "orbit.macos.voiceInputDeviceId") ?? "default"
    @State private var micAuthStatus: AVAuthorizationStatus = .notDetermined

    @State private var availableVoices: [OrbitSystemVoiceOption] = []
    @State private var ttsPreviewPlayer = OrbitSettingsTtsPreviewPlayer()

    private var effectiveHostId: String? {
        hostId ?? store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId
    }

    private var isHostOnline: Bool {
        guard let id = effectiveHostId else { return false }
        return OrbitSettingsHostBadge.isOnline(store.fleet.hosts.first(where: { $0.hostId == id }))
    }

    private var ttsEnabled: Bool {
        config.tts_backend != "disabled"
    }

    var body: some View {
        let _ = l10n.revision

        Form {
            if let errorMessage {
                Section {
                    OrbitSettingsFeedbackBanner(message: errorMessage, tone: .danger) {
                        self.errorMessage = nil
                    }
                }
            }

            Section(OrbitL10n.tr("Voice Dictation & Microphone")) {
                Toggle(
                    OrbitL10n.tr("Enable Host Voice Dictation & Commands"),
                    isOn: Binding(
                        get: { config.enabled },
                        set: { enabled in
                            config.enabled = enabled
                            Task { @MainActor in await saveVoiceConfig() }
                        }
                    )
                )
                .disabled(!isHostOnline || isSaving)

                HStack(spacing: 8) {
                    Picker(OrbitL10n.tr("Input Microphone"), selection: $selectedMicId) {
                        Text(OrbitL10n.tr("System Default Microphone")).tag("default")
                        ForEach(availableMics, id: \.id) { mic in
                            Text(mic.name).tag(mic.id)
                        }
                    }
                    .onChange(of: selectedMicId) { _, next in
                        UserDefaults.standard.set(next, forKey: Self.selectedMicDefaultsKey)
                    }

                    Button {
                        refreshMicrophones()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .controlSize(.small)
                    .help(OrbitL10n.tr("Refresh connected microphones"))
                }

                HStack {
                    LabeledContent(OrbitL10n.tr("Microphone Access"), value: micPermissionLabel)
                    if micAuthStatus == .notDetermined {
                        Button(OrbitL10n.tr("Allow Microphone…")) {
                            requestMicrophoneAccess()
                        }
                        .controlSize(.small)
                    } else if micAuthStatus == .denied || micAuthStatus == .restricted {
                        Button(OrbitL10n.tr("Open Privacy Settings…")) {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .controlSize(.small)
                    }
                }
            }

            Section(OrbitL10n.tr("Speech-to-Text (STT)")) {
                Picker(
                    OrbitL10n.tr("STT Engine"),
                    selection: Binding(
                        get: { config.stt_backend },
                        set: { backend in
                            config.stt_backend = backend
                            if let validModelId = sttModelOptions(for: backend).first?.id
                                ?? Self.canonicalSttModelId(for: backend) {
                                config.stt_model_id = validModelId
                            }
                            Task { @MainActor in await saveVoiceConfig() }
                        }
                    )
                ) {
                    Text(OrbitL10n.tr("On-Device Apple Speech")).tag("system_client_fallback")
                    Text(OrbitL10n.tr("Host Local Whisper")).tag("local_whisper")
                    Text(OrbitL10n.tr("Host Local SenseVoice")).tag("local_sense_voice")
                    Text(OrbitL10n.tr("OpenAI-Compatible API")).tag("open_ai_compatible")
                }
                .disabled(!isHostOnline || !config.enabled)

                if config.stt_backend == "local_whisper" || config.stt_backend == "local_sense_voice" {
                    let options = sttModelOptions(for: config.stt_backend)
                    Picker(
                        config.stt_backend == "local_sense_voice"
                            ? OrbitL10n.tr("SenseVoice Model")
                            : OrbitL10n.tr("Whisper Model"),
                        selection: Binding(
                            get: {
                                if options.contains(where: { $0.id == config.stt_model_id }) {
                                    return config.stt_model_id
                                }
                                return options.first?.id
                                    ?? Self.canonicalSttModelId(for: config.stt_backend)
                                    ?? config.stt_model_id
                            },
                            set: { model in
                                config.stt_model_id = model
                                Task { @MainActor in await saveVoiceConfig() }
                            }
                        )
                    ) {
                        ForEach(options, id: \.id) { option in
                            Text(option.label).tag(option.id)
                        }
                    }
                    .disabled(!isHostOnline || !config.enabled)
                }

                Picker(
                    OrbitL10n.tr("Recognition Language"),
                    selection: Binding(
                        get: { config.language ?? "auto" },
                        set: { lang in
                            config.language = (lang == "auto") ? nil : lang
                            Task { @MainActor in await saveVoiceConfig() }
                        }
                    )
                ) {
                    Text(OrbitL10n.tr("Auto-Detect")).tag("auto")
                    Text("English").tag("en")
                    Text("简体中文").tag("zh")
                    Text("日本語").tag("ja")
                }
                .disabled(!isHostOnline || !config.enabled)

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(OrbitL10n.tr("Silence Timeout"))
                        Spacer()
                        Text("\(config.silence_hangover_ms) ms")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(palette.fgMuted)
                    }
                    Slider(
                        value: Binding(
                            get: { Double(config.silence_hangover_ms) },
                            set: { config.silence_hangover_ms = Int($0.rounded()) }
                        ),
                        in: 300...2500,
                        step: 50,
                        onEditingChanged: { editing in
                            if !editing {
                                Task { @MainActor in await saveVoiceConfig() }
                            }
                        }
                    )
                    .disabled(!isHostOnline || !config.enabled)
                }
            }

            Section(OrbitL10n.tr("Text-to-Speech (TTS)")) {
                Toggle(
                    OrbitL10n.tr("Enable Text-to-Speech"),
                    isOn: Binding(
                        get: { ttsEnabled },
                        set: { on in
                            config.tts_backend = on ? "system_native" : "disabled"
                            if !on { config.auto_speak_responses = false }
                            Task { @MainActor in await saveVoiceConfig() }
                        }
                    )
                )
                .disabled(!isHostOnline || !config.enabled)

                if ttsEnabled {
                    Picker(
                        OrbitL10n.tr("TTS Engine"),
                        selection: Binding(
                            get: { config.tts_backend },
                            set: { backend in
                                config.tts_backend = backend
                                Task { @MainActor in await saveVoiceConfig() }
                            }
                        )
                    ) {
                        Text(OrbitL10n.tr("macOS System Native")).tag("system_native")
                        Text(OrbitL10n.tr("Host Local Kokoro")).tag("local_kokoro")
                        Text(OrbitL10n.tr("OpenAI-Compatible API")).tag("open_ai_compatible")
                    }
                    .disabled(!isHostOnline || !config.enabled)

                    Picker(
                        OrbitL10n.tr("Voice"),
                        selection: Binding(
                            get: { config.voice_id ?? "" },
                            set: { voiceId in
                                config.voice_id = voiceId.isEmpty ? nil : voiceId
                                Task { @MainActor in await saveVoiceConfig() }
                            }
                        )
                    ) {
                        Text(OrbitL10n.tr("System Default Voice")).tag("")
                        if let currentVoiceId = config.voice_id,
                           !currentVoiceId.isEmpty,
                           !availableVoices.contains(where: { $0.id == currentVoiceId }) {
                            Text(currentVoiceId).tag(currentVoiceId)
                        }
                        ForEach(availableVoices) { voice in
                            Text("\(voice.name) (\(voice.language))").tag(voice.id)
                        }
                    }
                    .disabled(!isHostOnline || !config.enabled)

                    Toggle(
                        OrbitL10n.tr("Auto-Speak Assistant Replies"),
                        isOn: Binding(
                            get: { config.auto_speak_responses },
                            set: { autoSpeak in
                                config.auto_speak_responses = autoSpeak
                                Task { @MainActor in await saveVoiceConfig() }
                            }
                        )
                    )
                    .disabled(!isHostOnline || !config.enabled)

                    HStack {
                        Button {
                            if ttsPreviewPlayer.isSpeaking {
                                ttsPreviewPlayer.stop()
                            } else {
                                let sample = OrbitL10n.tr("Orbit voice synthesis is ready on this Mac.")
                                ttsPreviewPlayer.preview(
                                    text: sample,
                                    ttsBackend: config.tts_backend,
                                    language: config.language,
                                    voiceId: config.voice_id,
                                    hostId: isHostOnline ? effectiveHostId : nil,
                                    desktop: store.session?.desktop
                                )
                            }
                        } label: {
                            Label(
                                ttsPreviewPlayer.isSpeaking ? OrbitL10n.tr("Stop Test") : OrbitL10n.tr("Test TTS"),
                                systemImage: ttsPreviewPlayer.isSpeaking ? "stop.fill" : "speaker.wave.2.fill"
                            )
                        }
                        .controlSize(.small)

                        Spacer()

                        if isSaving {
                            ProgressView().controlSize(.small)
                        }
                    }
                }
            }

            if !models.isEmpty {
                Section(OrbitL10n.tr("Host Voice Models")) {
                    ForEach(models) { model in
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(model.name).fontWeight(.medium)
                                    OrbitSettingsStatusBadge(text: model.kind.uppercased(), tone: .neutral)
                                    if model.installed {
                                        OrbitSettingsStatusBadge(text: OrbitL10n.tr("Installed"), tone: .success)
                                    }
                                }
                                Text(ByteCountFormatter.string(fromByteCount: Int64(min(model.size_bytes, UInt64(Int64.max))), countStyle: .file))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(palette.fgMuted)
                            }
                            Spacer()
                            if model.installed {
                                Button(role: .destructive) {
                                    Task { @MainActor in await deleteVoiceModel(model.id) }
                                } label: {
                                    if busyModelId == model.id {
                                        ProgressView().controlSize(.mini)
                                    } else {
                                        Text(OrbitL10n.tr("Delete"))
                                    }
                                }
                                .controlSize(.small)
                                .disabled(busyModelId != nil)
                            } else {
                                Button {
                                    Task { @MainActor in await downloadVoiceModel(model.id) }
                                } label: {
                                    if busyModelId == model.id {
                                        ProgressView().controlSize(.mini)
                                    } else {
                                        Text(OrbitL10n.tr("Download"))
                                    }
                                }
                                .controlSize(.small)
                                .disabled(busyModelId != nil)
                            }
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            refreshMicrophones()
            micAuthStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        }
        .onDisappear {
            ttsPreviewPlayer.stop()
        }
        .task {
            await loadSystemVoices()
        }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification)) { _ in
            refreshMicrophones()
        }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification)) { _ in
            refreshMicrophones()
        }
        .task(id: "\(effectiveHostId ?? "")::\(isHostOnline)") {
            await loadVoiceConfig()
        }
    }

    private var micPermissionLabel: String {
        switch micAuthStatus {
        case .authorized: return OrbitL10n.tr("Authorized")
        case .denied: return OrbitL10n.tr("Denied")
        case .restricted: return OrbitL10n.tr("Restricted")
        case .notDetermined: return OrbitL10n.tr("Not Requested")
        @unknown default: return OrbitL10n.tr("Unknown")
        }
    }

    private static func canonicalSttModelId(for backend: String) -> String? {
        switch backend {
        case "local_whisper":
            return "whisper-base-q5"
        case "local_sense_voice":
            return "sensevoice-small-int8"
        default:
            return nil
        }
    }

    private static func modelMatchesSttBackend(_ model: OrbitVoiceModelDescriptor, backend: String) -> Bool {
        guard model.kind.lowercased() == "stt" else { return false }
        let lowerId = model.id.lowercased()
        switch backend {
        case "local_whisper":
            return lowerId.contains("whisper")
        case "local_sense_voice":
            return lowerId.contains("sensevoice") || lowerId.contains("sense_voice")
        default:
            return false
        }
    }

    private func sttModelOptions(for backend: String) -> [(id: String, label: String)] {
        let daemonMatches = models
            .filter { Self.modelMatchesSttBackend($0, backend: backend) }
            .map { model in
                let suffix = model.installed ? "" : " (\(OrbitL10n.tr("Not Installed")))"
                return (id: model.id, label: "\(model.name)\(suffix)")
            }
        if !daemonMatches.isEmpty {
            return daemonMatches
        }
        switch backend {
        case "local_whisper":
            return [("whisper-base-q5", "Whisper multilingual base Q5_1")]
        case "local_sense_voice":
            return [("sensevoice-small-int8", "SenseVoice Small INT8")]
        default:
            return []
        }
    }

    private func refreshMicrophones() {
        let session = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone],
            mediaType: .audio,
            position: .unspecified
        )
        availableMics = session.devices.map { ($0.uniqueID, $0.localizedName) }
        if selectedMicId != "default" && !availableMics.contains(where: { $0.id == selectedMicId }) {
            selectedMicId = "default"
        }
    }

    private func loadSystemVoices() async {
        let loaded: [OrbitSystemVoiceOption] = await Task.detached(priority: .utility) {
            let preferredLangs = ["en", "zh", "ja"]
            return AVSpeechSynthesisVoice.speechVoices()
                .filter { voice in
                    preferredLangs.contains(where: { voice.language.lowercased().hasPrefix($0) })
                }
                .map { OrbitSystemVoiceOption(id: $0.identifier, name: $0.name, language: $0.language) }
                .sorted { lhs, rhs in
                    if lhs.language != rhs.language {
                        return lhs.language < rhs.language
                    }
                    return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
                }
        }.value
        guard !Task.isCancelled else { return }
        availableVoices = loaded
    }

    private func requestMicrophoneAccess() {
        guard let desc = Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") as? String,
              !desc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            errorMessage = OrbitL10n.tr("Microphone permission requires NSMicrophoneUsageDescription in Orbit.app Info.plist.")
            return
        }
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            Task { @MainActor in
                micAuthStatus = granted ? .authorized : .denied
                refreshMicrophones()
            }
        }
    }

    private func loadVoiceConfig() async {
        guard isHostOnline,
              let hostId = effectiveHostId,
              let desktop = store.session?.desktop else {
            if !store.voiceConfigJson.isEmpty {
                decodeVoiceSnapshot(store.voiceConfigJson)
            }
            return
        }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            let json = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.getVoiceConfigJson(hostId: hostId)
            }
            store.voiceConfigJson = json
            decodeVoiceSnapshot(json)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func decodeVoiceSnapshot(_ json: String) {
        guard let data = json.data(using: .utf8) else { return }
        if let state = try? JSONDecoder().decode(OrbitVoiceWireState.self, from: data) {
            config = state.config
            models = state.models ?? []
        } else if let direct = try? JSONDecoder().decode(OrbitVoiceWireConfig.self, from: data) {
            config = direct
        }
    }

    private func saveVoiceConfig() async {
        guard let hostId = effectiveHostId,
              let desktop = store.session?.desktop else { return }
        isSaving = true
        errorMessage = nil
        defer { isSaving = false }
        do {
            let data = try JSONEncoder().encode(config)
            let payload = String(decoding: data, as: UTF8.self)
            let updatedJson = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.updateVoiceConfigJson(hostId: hostId, configJson: payload)
            }
            store.voiceConfigJson = updatedJson
            decodeVoiceSnapshot(updatedJson)
            store.showToast(OrbitL10n.tr("Updated Voice configuration"), style: .success)
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func downloadVoiceModel(_ modelId: String) async {
        guard let hostId = effectiveHostId, let desktop = store.session?.desktop else { return }
        busyModelId = modelId
        errorMessage = nil
        defer { busyModelId = nil }
        do {
            let updated = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.downloadVoiceModelJson(hostId: hostId, modelId: modelId)
            }
            decodeVoiceSnapshot(updated)
            store.showToast(OrbitL10n.fmt("Downloaded voice model %@", modelId), style: .success)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func deleteVoiceModel(_ modelId: String) async {
        guard let hostId = effectiveHostId, let desktop = store.session?.desktop else { return }
        busyModelId = modelId
        errorMessage = nil
        defer { busyModelId = nil }
        do {
            let updated = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.deleteVoiceModelJson(hostId: hostId, modelId: modelId)
            }
            decodeVoiceSnapshot(updated)
            store.showToast(OrbitL10n.fmt("Removed voice model %@", modelId), style: .info)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - 5. External IDE Migration Wizard & Legacy macOS Cleanup

private struct OrbitWireIdeMigrationItem: Decodable, Equatable, Sendable {
    let source: String
    let kind: String
    let name: String
    let destination: String
    let decision: String

    func toDomainItem() -> OrbitIdeMigrationItem {
        let mappedDecision: OrbitMigrationItemDecision = {
            switch decision.lowercased() {
            case "create": return .create
            case "overwrite": return .overwrite
            case "skip": return .skip
            case "unchanged": return .unchanged
            case "error": return .error
            default: return .create
            }
        }()
        return OrbitIdeMigrationItem(
            source: source,
            destination: destination,
            decision: mappedDecision,
            category: kind,
            detail: name
        )
    }
}

struct OrbitMacSettingsMigrationView: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String?

    @Environment(\.orbitPalette) private var palette
    private let l10n = OrbitLocalizationState.shared

    @State private var selectedSource: String = "all"
    @State private var conflictStrategy: String = "skip"
    @State private var includeWorkspace: Bool = true
    @State private var selectedWorkspaceCwd: String = ""

    @State private var isInspecting: Bool = false
    @State private var isExecuting: Bool = false
    @State private var previewKey: String = ""
    @State private var previewWireItems: [OrbitWireIdeMigrationItem]? = nil
    @State private var didExecuteCurrentPreview: Bool = false
    @State private var unexpectedOverwrites: [String] = []
    @State private var errorMessage: String? = nil
    @State private var showOverwriteConfirmation: Bool = false

    private static let ideSources: [(id: String, label: String)] = [
        ("all", "All Detected IDEs"),
        ("claude", "Claude Code / Claude Desktop"),
        ("codex", "Codex"),
        ("antigravity", "Antigravity"),
        ("cursor", "Cursor"),
        ("vscode", "VS Code"),
    ]

    private var effectiveHostId: String? {
        hostId ?? store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId
    }

    private var isHostOnline: Bool {
        guard let id = effectiveHostId else { return false }
        return OrbitSettingsHostBadge.isOnline(store.fleet.hosts.first(where: { $0.hostId == id }))
    }

    private var workspaceChoices: [String] {
        var seen = Set<String>()
        var list: [String] = []
        func add(_ raw: String?) {
            guard let raw else { return }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != "~", seen.insert(trimmed).inserted else { return }
            list.append(trimmed)
        }
        if let active = store.fleet.activeCwd, effectiveHostId == store.fleet.selectedHostId {
            add(active)
        }
        if let sidebar = store.fleet.sidebar {
            for proj in sidebar.projects where proj.hostId == effectiveHostId {
                add(proj.primaryCwd)
                for dir in proj.directories {
                    add(dir)
                }
            }
        }
        if let id = effectiveHostId, let detail = store.fleet.detail(forHostId: id) {
            for p in detail.discoveredProjects {
                add(p.path)
            }
        }
        return list
    }

    private var activeCwd: String? {
        guard includeWorkspace, !selectedWorkspaceCwd.isEmpty else { return nil }
        return selectedWorkspaceCwd
    }

    private var currentPreviewKey: String {
        let modelConflict: OrbitMigrationConflictStrategy = {
            switch conflictStrategy {
            case "overwrite": return .overwrite
            case "rename": return .backup
            default: return .skip
            }
        }()
        return OrbitIdeMigrationModel.previewKey(
            source: selectedSource,
            cwd: activeCwd,
            conflict: modelConflict
        )
    }

    private var activePreviewItems: [OrbitWireIdeMigrationItem]? {
        previewKey == currentPreviewKey ? previewWireItems : nil
    }

    private var activeDomainItems: [OrbitIdeMigrationItem] {
        (activePreviewItems ?? []).map { $0.toDomainItem() }
    }

    private var overwriteCount: Int {
        OrbitIdeMigrationModel.countOverwrites(activeDomainItems)
    }

    var body: some View {
        let _ = l10n.revision

        Form {
            Section(OrbitL10n.tr("External IDE & CLI Migration Wizard")) {
                if !isHostOnline {
                    Text(OrbitL10n.tr("Connect a host to inspect and import rules, skills, slash commands, and MCP servers from external IDEs."))
                        .font(.caption)
                        .foregroundStyle(palette.fgMuted)
                }

                Picker(OrbitL10n.tr("External Source"), selection: $selectedSource) {
                    ForEach(Self.ideSources, id: \.id) { src in
                        Text(src.id == "all" ? OrbitL10n.tr(src.label) : src.label).tag(src.id)
                    }
                }
                .disabled(!isHostOnline || isInspecting || isExecuting)

                Picker(OrbitL10n.tr("Conflict Strategy"), selection: $conflictStrategy) {
                    Text(OrbitL10n.tr("Skip Existing")).tag("skip")
                    Text(OrbitL10n.tr("Rename New Copy")).tag("rename")
                    Text(OrbitL10n.tr("Overwrite Existing")).tag("overwrite")
                }
                .disabled(!isHostOnline || isInspecting || isExecuting)

                if !workspaceChoices.isEmpty {
                    Toggle(OrbitL10n.tr("Include Project Workspace Rules & MCP"), isOn: $includeWorkspace)
                        .disabled(!isHostOnline || isInspecting || isExecuting)
                    if includeWorkspace {
                        Picker(OrbitL10n.tr("Target Workspace"), selection: $selectedWorkspaceCwd) {
                            ForEach(workspaceChoices, id: \.self) { cwd in
                                Text("\(OrbitPathLogic.basename(cwd)) — \(OrbitPathLogic.shortPath(cwd))").tag(cwd)
                            }
                        }
                        .disabled(!isHostOnline || isInspecting || isExecuting)
                    }
                }

                HStack(spacing: 10) {
                    Button {
                        Task { @MainActor in await runDryRunPreview() }
                    } label: {
                        if isInspecting {
                            ProgressView().controlSize(.small)
                        } else {
                            Label(OrbitL10n.tr("Run Dry-Run Preview"), systemImage: "magnifyingglass.circle")
                        }
                    }
                    .disabled(!isHostOnline || isInspecting || isExecuting)

                    Button {
                        if overwriteCount > 0 {
                            showOverwriteConfirmation = true
                        } else {
                            Task { @MainActor in await executeMigration() }
                        }
                    } label: {
                        if isExecuting {
                            ProgressView().controlSize(.small)
                        } else {
                            Label(OrbitL10n.tr("Apply Migration"), systemImage: "arrow.down.doc")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!isHostOnline || isInspecting || isExecuting || didExecuteCurrentPreview || (activePreviewItems?.isEmpty ?? true))

                    if !didExecuteCurrentPreview && overwriteCount > 0 {
                        OrbitSettingsStatusBadge(
                            text: OrbitL10n.fmt("%d overwrite(s)", overwriteCount),
                            tone: .warning
                        )
                    }
                }

                if let errorMessage {
                    OrbitSettingsFeedbackBanner(message: errorMessage, tone: .danger) {
                        self.errorMessage = nil
                    }
                }

                if !unexpectedOverwrites.isEmpty {
                    OrbitSettingsFeedbackBanner(
                        message: "\(OrbitL10n.tr("Unexpected overwrites detected during apply")): \(unexpectedOverwrites.joined(separator: " · "))",
                        tone: .warning
                    )
                }
            }

            if let items = activePreviewItems {
                let summary = OrbitIdeMigrationModel.summarize(activeDomainItems)
                Section {
                    if items.isEmpty {
                        Text(OrbitL10n.tr("No migratable rules, skills, or MCP configurations found for the selected source."))
                            .font(.caption)
                            .foregroundStyle(palette.fgMuted)
                    } else {
                        HStack(spacing: 6) {
                            OrbitSettingsStatusBadge(text: "\(summary.createCount) \(OrbitL10n.tr("Create"))", tone: .success)
                            if summary.overwriteCount > 0 {
                                OrbitSettingsStatusBadge(text: "\(summary.overwriteCount) \(OrbitL10n.tr("Overwrite"))", tone: .warning)
                            }
                            if summary.skipCount > 0 {
                                OrbitSettingsStatusBadge(text: "\(summary.skipCount) \(OrbitL10n.tr("Skip"))", tone: .neutral)
                            }
                            if summary.errorCount > 0 {
                                OrbitSettingsStatusBadge(text: "\(summary.errorCount) \(OrbitL10n.tr("Error"))", tone: .danger)
                            }
                            Spacer()
                            Text(didExecuteCurrentPreview ? OrbitL10n.tr("Applied") : OrbitL10n.tr("Dry-Run Preview"))
                                .font(.caption)
                                .foregroundStyle(palette.fgMuted)
                        }

                        ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                            HStack(spacing: 8) {
                                OrbitSettingsStatusBadge(text: item.source.uppercased(), tone: .info)
                                OrbitSettingsStatusBadge(text: item.kind, tone: .neutral)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.name)
                                        .font(.system(size: 12, weight: .medium))
                                        .lineLimit(1)
                                    Text(item.destination)
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(palette.fgMuted)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Spacer()
                                OrbitSettingsStatusBadge(
                                    text: item.decision,
                                    tone: migrationDecisionTone(item.decision)
                                )
                            }
                        }
                    }
                } header: {
                    Text(
                        didExecuteCurrentPreview
                            ? OrbitL10n.fmt("Migration Result (%d items)", items.count)
                            : OrbitL10n.fmt("Dry-Run Preview (%d items)", items.count)
                    )
                }
            }

            Section(OrbitL10n.tr("macOS Legacy Tauri Cleanup")) {
                LabeledContent(OrbitL10n.tr("Legacy DB Seeding"), value: OrbitL10n.tr("Automatic online backup copy from desktop-client.sqlite"))
                LabeledContent(OrbitL10n.tr("Autostart Migration"), value: OrbitL10n.tr("Replaces legacy LaunchAgent plist with SMAppService.mainApp"))
                Button(OrbitL10n.tr("Run Legacy LaunchAgent Cleanup Check")) {
                    Task { @MainActor in
                        let removed = await Task.detached(priority: .utility) {
                            OrbitMacLaunchAtLoginService.migrateLegacyTauriAutostartIfNeeded()
                        }.value
                        store.showToast(
                            removed.isEmpty
                                ? OrbitL10n.tr("No legacy Tauri LaunchAgent plists found")
                                : "\(OrbitL10n.tr("Migrated")) \(removed.count) \(OrbitL10n.tr("legacy plist(s)"))",
                            style: .info
                        )
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            resolveWorkspaceCwdForCurrentHost()
        }
        .onChange(of: effectiveHostId) { _, _ in
            resolveWorkspaceCwdForCurrentHost()
            previewKey = ""
            previewWireItems = nil
            didExecuteCurrentPreview = false
            unexpectedOverwrites = []
            errorMessage = nil
        }
        .onChange(of: workspaceChoices) { _, _ in
            resolveWorkspaceCwdForCurrentHost()
        }
        .confirmationDialog(
            OrbitL10n.fmt("Overwrite %d existing configuration file(s)?", overwriteCount),
            isPresented: $showOverwriteConfirmation,
            titleVisibility: .visible
        ) {
            Button(OrbitL10n.tr("Overwrite & Apply"), role: .destructive) {
                Task { @MainActor in await executeMigration() }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {}
        } message: {
            Text(OrbitL10n.tr("Existing files marked for overwrite in the dry-run preview will be replaced."))
        }
    }

    private func resolveWorkspaceCwdForCurrentHost() {
        let options = workspaceChoices
        if options.contains(selectedWorkspaceCwd) {
            return
        }
        selectedWorkspaceCwd = options.first ?? ""
    }

    private func runDryRunPreview() async {
        guard let hostId = effectiveHostId,
              let desktop = store.session?.desktop else { return }
        isInspecting = true
        errorMessage = nil
        unexpectedOverwrites = []
        let sourceArg: String? = (selectedSource == "all") ? nil : selectedSource
        let cwdArg = activeCwd
        let conflictJson = "\"\(conflictStrategy)\""
        let keySnapshot = currentPreviewKey
        defer { isInspecting = false }

        do {
            let rawJson = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.inspectExternalIdeMigrationJson(
                    hostId: hostId,
                    source: sourceArg,
                    cwd: cwdArg,
                    conflictJson: conflictJson
                )
            }
            let decoded = Self.decodeMigrationItems(from: rawJson)
            previewKey = keySnapshot
            previewWireItems = decoded
            didExecuteCurrentPreview = false
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func executeMigration() async {
        guard let hostId = effectiveHostId,
              let desktop = store.session?.desktop,
              let confirmedPreview = activePreviewItems else { return }
        isExecuting = true
        errorMessage = nil
        let sourceArg: String? = (selectedSource == "all") ? nil : selectedSource
        let cwdArg = activeCwd
        let conflictJson = "\"\(conflictStrategy)\""
        let keySnapshot = currentPreviewKey
        let previewDomain = confirmedPreview.map { $0.toDomainItem() }
        defer { isExecuting = false }

        do {
            let rawJson = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.executeExternalIdeMigrationJson(
                    hostId: hostId,
                    source: sourceArg,
                    cwd: cwdArg,
                    conflictJson: conflictJson
                )
            }
            let resultWire = Self.decodeMigrationItems(from: rawJson)
            let resultDomain = resultWire.map { $0.toDomainItem() }
            previewKey = keySnapshot
            previewWireItems = resultWire
            didExecuteCurrentPreview = true
            unexpectedOverwrites = OrbitIdeMigrationModel.unexpectedOverwrites(
                preview: previewDomain,
                result: resultDomain
            )
            store.showToast(
                OrbitL10n.fmt("Migrated %d item(s)", resultWire.count),
                style: unexpectedOverwrites.isEmpty ? .success : .warning
            )
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private static func decodeMigrationItems(from rawJson: String) -> [OrbitWireIdeMigrationItem] {
        guard let data = rawJson.data(using: .utf8) else { return [] }
        if let arr = try? JSONDecoder().decode([OrbitWireIdeMigrationItem].self, from: data) {
            return arr
        }
        return []
    }

    private func migrationDecisionTone(_ decision: String) -> OrbitSettingsBadgeTone {
        switch decision.lowercased() {
        case "create": return .success
        case "overwrite": return .warning
        case "error": return .danger
        default: return .neutral
        }
    }
}
