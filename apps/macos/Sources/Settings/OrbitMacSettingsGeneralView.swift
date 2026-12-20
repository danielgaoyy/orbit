import AppKit
import Foundation
import SwiftUI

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
    var jumpNonce: UInt64 = 0
    let onMenuBarVisibilityChanged: (Bool) -> Void
    let onReopenOnboarding: () -> Void
    let onJumpToSection: (OrbitMacSettingsSection) -> Void

    @Environment(\.orbitPalette) private var palette
    @Environment(\.orbitSettingsIsVisible) private var isSettingsVisible
    private let l10n = OrbitLocalizationState.shared

    @State private var launchAtLogin: Bool = OrbitMacLaunchAtLoginService.isEnabled
    @State private var isInstallingCli: Bool = false
    @State private var installedCliPath: String? = nil
    @State private var cliError: String? = nil

    @State private var installedEditors: [OrbitExternalEditorInfo] = []
    @State private var customBranchPrefix: String = ""
    @State private var branchPrefixValidationError: String? = nil
    @FocusState private var isCustomBranchPrefixFocused: Bool

    // LSP Servers state
    @State private var selectedLspWorkspace: String = ""
    @State private var lspServers: [OrbitLspServerRecord] = []
    @State private var isLoadingLsp: Bool = false
    @State private var restartingLspId: String? = nil
    @State private var lspError: String? = nil
    @State private var lspPollGeneration: Int = 0

    private static let presetBranchPrefixes: [String] = ["auto", "orbit/", "feat/", "fix/", "chore/"]

    private var effectiveHostId: String? {
        OrbitSettingsHostScope.resolveHostId(explicit: hostId, store: store)
    }

    private func isCurrentHost(_ capturedHostId: String?) -> Bool {
        OrbitSettingsHostScope.isActiveHost(capturedHostId, resolvedHostId: effectiveHostId, store: store)
    }

    private var isHostOnline: Bool {
        OrbitSettingsHostScope.isHostOnline(effectiveHostId, store: store)
    }

    private var workspaceOptions: [String] {
        OrbitSettingsHostScope.workspaceOptions(for: effectiveHostId, store: store)
    }

    private var appVersionDisplay: String {
        let short = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "—"
        let build = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? ""
        return build.isEmpty ? "v\(short)" : "v\(short) (\(build))"
    }

    var body: some View {
        let _ = l10n.revision

        OrbitSettingsScrollContainer(highlightedSettingId: highlightedSettingId, jumpNonce: jumpNonce) {
            Form {
                languageSection
                cliAndStartupSection
                updatesSection
                composerAndWorkspaceDefaultsSection
                lspServersSection
                OrbitMacSettingsGeneralNotificationsAndPushSections(
                    store: store,
                    hostId: effectiveHostId,
                    highlightedSettingId: highlightedSettingId
                )
            }
            .formStyle(.grouped)
        }
        .onAppear {
            launchAtLogin = OrbitMacLaunchAtLoginService.isEnabled
            if !Self.presetBranchPrefixes.contains(preferences.worktreeBranchPrefix) {
                customBranchPrefix = preferences.worktreeBranchPrefix
            }
            branchPrefixValidationError = nil
            resolveLspWorkspaceForCurrentHost()
        }
        .onChange(of: preferences.worktreeBranchPrefix) { _, updated in
            if !isCustomBranchPrefixFocused, !Self.presetBranchPrefixes.contains(updated) {
                customBranchPrefix = updated
            }
        }
        .onChange(of: isCustomBranchPrefixFocused) { wasFocused, nowFocused in
            if wasFocused && !nowFocused {
                commitCustomBranchPrefix(explicitApply: false)
            }
        }
        .onChange(of: isSettingsVisible) { _, visible in
            if !visible {
                commitCustomBranchPrefix(explicitApply: false)
            }
        }
        .onDisappear {
            commitCustomBranchPrefix(explicitApply: false)
        }
        .onChange(of: effectiveHostId) { _, _ in
            resolveLspWorkspaceForCurrentHost()
        }
        .onChange(of: workspaceOptions) { _, _ in
            resolveLspWorkspaceForCurrentHost()
        }
        .task(id: isSettingsVisible) {
            guard isSettingsVisible else { return }
            await loadInstalledEditors(force: false)
        }
        .task(id: "\(isSettingsVisible)::\(effectiveHostId ?? "")::\(selectedLspWorkspace)::\(isHostOnline)::\(lspPollGeneration)") {
            guard isSettingsVisible else { return }
            if resolveLspWorkspaceForCurrentHost() {
                return
            }
            while !Task.isCancelled && isSettingsVisible {
                let needsPoll = await loadLspServers()
                guard needsPoll, !Task.isCancelled, isSettingsVisible else { break }
                do {
                    try await Task.sleep(nanoseconds: 3_000_000_000)
                } catch {
                    break
                }
            }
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
            .orbitSettingsScrollAnchor("settings.language", highlightedId: highlightedSettingId)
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
            .orbitSettingsScrollAnchor("settings.setupGuide", highlightedId: highlightedSettingId)
        }
    }

    // MARK: Sparkle Updates

    private var updatesSection: some View {
        Section(OrbitL10n.tr("Updates (Sparkle 2)")) {
            LabeledContent(OrbitL10n.tr("App Version"), value: appVersionDisplay)
                .orbitSettingsScrollAnchor("settings.appVersion", highlightedId: highlightedSettingId)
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
            .orbitSettingsScrollAnchor("settings.sendWithEnter", highlightedId: highlightedSettingId)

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
            .orbitSettingsScrollAnchor("settings.activeTurnSendBehavior", highlightedId: highlightedSettingId)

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
            .orbitSettingsScrollAnchor("settings.defaultPermissionMode", highlightedId: highlightedSettingId)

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
            .orbitSettingsScrollAnchor("settings.isolateWorktrees", highlightedId: highlightedSettingId)

            Picker(
                OrbitL10n.tr("Worktree Branch Prefix"),
                selection: Binding(
                    get: { prefixPickerSelection },
                    set: { chosen in
                        branchPrefixValidationError = nil
                        if chosen == "__custom__" {
                            let seed = customBranchPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
                            let next = (!seed.isEmpty && !seed.contains("..") && !seed.contains(" ")) ? seed : "wip/"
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
            .orbitSettingsScrollAnchor("settings.branchPrefix", highlightedId: highlightedSettingId)

            if isCustomPrefix {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        TextField("feature/", text: $customBranchPrefix)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                            .focused($isCustomBranchPrefixFocused)
                            .onSubmit {
                                commitCustomBranchPrefix(explicitApply: true)
                            }
                            .onChange(of: customBranchPrefix) { _, _ in
                                if branchPrefixValidationError != nil {
                                    branchPrefixValidationError = nil
                                }
                            }
                        Button(OrbitL10n.tr("Apply")) {
                            commitCustomBranchPrefix(explicitApply: true)
                        }
                        .controlSize(.small)
                    }
                    if let branchPrefixValidationError {
                        Text(branchPrefixValidationError)
                            .font(.caption)
                            .foregroundStyle(palette.danger)
                    }
                }
            }

            Picker(
                OrbitL10n.tr("Preferred External Editor"),
                selection: $preferences.preferredExternalEditor
            ) {
                Text(OrbitL10n.tr("Auto-Detect Installed Editor")).tag("")
                ForEach(installedEditors.filter { !$0.isTerminal }) { editor in
                    Label(editor.name, systemImage: editor.systemSymbolName).tag(editor.id)
                }
            }
            .orbitSettingsScrollAnchor("settings.externalEditor", highlightedId: highlightedSettingId)
        }
    }

    // MARK: Workspace Language Servers (LSP)

    private var lspServersSection: some View {
        Section {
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
        } header: {
            HStack {
                Text(OrbitL10n.tr("Workspace Language Servers (LSP)"))
                Spacer()
                OrbitSettingsInlineHostPickerMenu(store: store, selectedHostId: effectiveHostId)
            }
        }
        .orbitSettingsScrollAnchor("settings.subTabLsp", highlightedId: highlightedSettingId)
    }

    // MARK: Actions

    private func commitCustomBranchPrefix(explicitApply: Bool) {
        guard !Self.presetBranchPrefixes.contains(preferences.worktreeBranchPrefix) else { return }
        let cleaned = customBranchPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, !cleaned.contains(".."), !cleaned.contains(" ") else {
            let msg = OrbitL10n.tr("Branch prefix cannot be empty or contain spaces or '..'")
            if explicitApply {
                branchPrefixValidationError = msg
                store.showToast(msg, style: .warning)
            } else if cleaned != preferences.worktreeBranchPrefix {
                branchPrefixValidationError = msg
            }
            return
        }
        branchPrefixValidationError = nil
        customBranchPrefix = cleaned
        guard cleaned != preferences.worktreeBranchPrefix || explicitApply else { return }
        store.persistWorktreeDefaults(
            useWorktree: preferences.defaultUseWorktree,
            branchPrefix: cleaned
        )
        if explicitApply {
            store.showToast(OrbitL10n.tr("Saved branch prefix"), style: .success)
        }
    }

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
              let capturedHostId = effectiveHostId,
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
                try desktop.listLspServersJson(hostId: capturedHostId, cwd: cwd)
            }
            guard !Task.isCancelled, isCurrentHost(capturedHostId), selectedLspWorkspace == cwd else {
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
            guard !Task.isCancelled, isCurrentHost(capturedHostId), selectedLspWorkspace == cwd else {
                return false
            }
            lspError = error.localizedDescription
            isLoadingLsp = false
            return false
        }
    }

    private func restartLspServer(serverId: String) async {
        guard let capturedHostId = effectiveHostId,
              !selectedLspWorkspace.isEmpty,
              let desktop = store.session?.desktop else { return }
        restartingLspId = serverId
        lspError = nil
        let cwd = selectedLspWorkspace
        defer {
            if isCurrentHost(capturedHostId) {
                restartingLspId = nil
            }
        }
        do {
            let rawJson = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.restartLspServerJson(hostId: capturedHostId, cwd: cwd, serverId: serverId)
            }
            guard !Task.isCancelled, isCurrentHost(capturedHostId), selectedLspWorkspace == cwd else { return }
            if let data = rawJson.data(using: .utf8),
               let decoded = try? JSONDecoder().decode([OrbitLspServerRecord].self, from: data) {
                lspServers = decoded
                if decoded.contains(where: { $0.state == "starting" }) {
                    lspPollGeneration &+= 1
                }
            }
            store.showToast(OrbitL10n.tr("Restarted language server"), style: .success)
        } catch {
            guard !Task.isCancelled, isCurrentHost(capturedHostId), selectedLspWorkspace == cwd else { return }
            lspError = error.localizedDescription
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
}

/// Compact inline host switcher used in host-scoped General Settings section headers (LSP, Mobile Push)
/// so users can target any fleet host without leaving General Settings or losing scroll position.
struct OrbitSettingsInlineHostPickerMenu: View {
    @Bindable var store: OrbitMacAppStore
    let selectedHostId: String?

    var body: some View {
        let hosts = store.fleet.hosts
        let activeHost = OrbitSettingsHostScope.hostCard(for: selectedHostId, store: store)
        if hosts.count > 1 {
            Menu {
                ForEach(hosts, id: \.hostId) { host in
                    let badge = OrbitSettingsHostBadge.transportLabel(for: host)
                    Toggle(
                        "\(host.displayName) · \(badge)",
                        isOn: Binding(
                            get: { host.hostId == activeHost?.hostId },
                            set: { selected in
                                if selected {
                                    store.ui.settingsHostId = host.hostId
                                }
                            }
                        )
                    )
                }
            } label: {
                HStack(spacing: 5) {
                    if let activeHost {
                        OrbitSettingsHostStatusDot(state: activeHost.connectionState, size: 6)
                        Text(activeHost.displayName)
                            .font(.system(size: 11, weight: .medium))
                    } else {
                        Text(OrbitL10n.tr("Select Host"))
                            .font(.system(size: 11, weight: .medium))
                    }
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Color(nsColor: .quaternarySystemFill), in: Capsule())
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help(OrbitL10n.tr("Switch target host for this section"))
        } else if let activeHost {
            OrbitSettingsStatusBadge(text: activeHost.displayName, tone: .neutral)
        }
    }
}
