import AppKit
import Observation
import SwiftUI

// MARK: - P0 Safe MenuBar Approval Policy Model (`TRY-04`)

public struct OrbitMacMenuBarPendingApproval: Equatable, Sendable {
    public let requestId: String
    public let title: String
    public let commandOrPath: String
    public let riskLevel: OrbitPermissionRiskLevel
    public let isPlanApproval: Bool
    public let humanOnly: Bool
    public let actionPolicy: OrbitNotificationActionPolicy

    public init(
        requestId: String,
        title: String,
        commandOrPath: String,
        riskLevel: OrbitPermissionRiskLevel,
        isPlanApproval: Bool,
        humanOnly: Bool,
        actionPolicy: OrbitNotificationActionPolicy
    ) {
        self.requestId = requestId
        self.title = title
        self.commandOrPath = commandOrPath
        self.riskLevel = riskLevel
        self.isPlanApproval = isPlanApproval
        self.humanOnly = humanOnly
        self.actionPolicy = actionPolicy
    }

    public var reviewReasonLabel: String? {
        if isPlanApproval {
            return OrbitL10n.tr("Plan")
        }
        if humanOnly {
            return OrbitL10n.tr("Human Review")
        }
        switch riskLevel {
        case .critical:
            return OrbitL10n.tr("Critical Risk")
        case .high:
            return OrbitL10n.tr("High Risk")
        case .low, .medium:
            return nil
        }
    }
}

public struct OrbitMacMenuBarRunningSession: Identifiable, Equatable, Sendable {
    public let id: String
    public let hostId: String
    public let agentId: String
    public let title: String
    public let provider: FfiProviderKind
    public let statusLabel: String
}

// MARK: - Raycast-Style MenuBar Status Item, Native Right-Click Menu & Liquid Glass HUD Popover

@MainActor
public final class OrbitMacMenuBarController: NSObject, NSPopoverDelegate {
    private let store: OrbitMacAppStore
    private let preferences: OrbitMacWindowPreferences
    private let onOpenWorkspace: () -> Void
    private let onOpenQuickPrompt: () -> Void
    private let onOpenCommandPalette: () -> Void
    private let onOpenSettings: () -> Void
    private let onCheckForUpdates: () -> Void
    private let onNewConversationCallback: (() -> Void)?
    private let onRestartLocalDaemonCallback: (() -> Void)?
    private let onSelectSessionCallback: ((String, String) -> Void)?
    private let onQuitCallback: (() -> Void)?

    private var statusItem: NSStatusItem?
    private let popover = NSPopover()
    private var observationToken: UInt64 = 0
    private var lastAppliedBadgeCount: Int = -1
    private var lastAppliedTooltip: String = ""

    public init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        onOpenWorkspace: @escaping () -> Void,
        onOpenQuickPrompt: @escaping () -> Void,
        onOpenCommandPalette: @escaping () -> Void,
        onOpenSettings: @escaping () -> Void,
        onCheckForUpdates: @escaping () -> Void,
        onNewConversation: (() -> Void)? = nil,
        onRestartLocalDaemon: (() -> Void)? = nil,
        onSelectSession: ((String, String) -> Void)? = nil,
        onQuit: (() -> Void)? = nil
    ) {
        self.store = store
        self.preferences = preferences
        self.onOpenWorkspace = onOpenWorkspace
        self.onOpenQuickPrompt = onOpenQuickPrompt
        self.onOpenCommandPalette = onOpenCommandPalette
        self.onOpenSettings = onOpenSettings
        self.onCheckForUpdates = onCheckForUpdates
        self.onNewConversationCallback = onNewConversation
        self.onRestartLocalDaemonCallback = onRestartLocalDaemon
        self.onSelectSessionCallback = onSelectSession
        self.onQuitCallback = onQuit
        super.init()
    }

    public convenience init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        onActivateMainWindow: @escaping () -> Void,
        onSelectSession: @escaping (String, String) -> Void,
        onOpenSettings: @escaping () -> Void,
        onQuit: @escaping () -> Void
    ) {
        self.init(
            store: store,
            preferences: preferences,
            onOpenWorkspace: onActivateMainWindow,
            onOpenQuickPrompt: onActivateMainWindow,
            onOpenCommandPalette: onActivateMainWindow,
            onOpenSettings: onOpenSettings,
            onCheckForUpdates: {
                store.updater.checkForUpdates()
            },
            onNewConversation: nil,
            onRestartLocalDaemon: nil,
            onSelectSession: onSelectSession,
            onQuit: onQuit
        )
    }

    // MARK: - Pure Static Helpers (Unit-Testable)

    /// Formats the MenuBar tooltip & context menu header (`TRY-02`), e.g. `"Orbit — 2 running · 1 approval"`.
    public static func formatStatusTooltip(runningCount: Int, pendingApprovalCount: Int) -> String {
        let running = max(0, runningCount)
        let pending = max(0, pendingApprovalCount)
        guard running > 0 || pending > 0 else {
            return OrbitL10n.tr("Orbit — Idle")
        }
        var segments: [String] = []
        if running > 0 {
            segments.append("\(running) \(OrbitL10n.tr("running"))")
        }
        if pending > 0 {
            let suffix = pending == 1 ? OrbitL10n.tr("approval") : OrbitL10n.tr("approvals")
            segments.append("\(pending) \(suffix)")
        }
        return "Orbit — \(segments.joined(separator: " · "))"
    }

    /// Evaluates an `FfiTimelineItem` through `OrbitNotificationSafetyPolicy` (`TRY-04`).
    /// High/critical risk, `PlanApproval`, `humanOnly`, or empty `requestId` ALWAYS evaluate to `.openToReviewOnly`.
    public static func evaluatePendingApproval(from item: FfiTimelineItem) -> OrbitMacMenuBarPendingApproval? {
        guard case let .permissionRequest(
            _,
            requestId,
            title,
            commandOrPath,
            detail,
            allowedDecisions,
            resolvedDecision,
            guardianAssessment,
            planApproval,
            _,
            _
        ) = item,
              resolvedDecision == nil else {
            return nil
        }

        let toolName = OrbitMacAppStore.extractToolName(from: detail)
        let argumentsJson = OrbitMacAppStore.extractToolArgumentsJson(from: detail)
        let isPlan = planApproval != nil
            || OrbitPlanApprovalLogic.isPlanApprovalPermission(
                title: title,
                commandOrPath: commandOrPath,
                toolName: toolName,
                argumentsJson: argumentsJson
            )
        let assessedRisk = OrbitMacAppStore.resolveEffectivePermissionRisk(
            guardianAssessment: guardianAssessment,
            title: title,
            commandOrPath: commandOrPath,
            toolName: toolName
        )
        let humanOnly = guardianAssessment?.decision == .requireHuman
        let allowToken = OrbitMacAppStore.resolveWireAllowDecision(from: allowedDecisions)
        let denyToken = OrbitMacAppStore.resolveWireDenyDecision(from: allowedDecisions)
        let policy = OrbitNotificationSafetyPolicy.resolveActionPolicy(
            permissionRequestId: requestId,
            isPlanApproval: isPlan,
            humanOnly: humanOnly,
            riskLevel: assessedRisk,
            allowDecision: allowToken,
            denyDecision: denyToken
        )

        return OrbitMacMenuBarPendingApproval(
            requestId: requestId,
            title: title,
            commandOrPath: commandOrPath,
            riskLevel: assessedRisk,
            isPlanApproval: isPlan,
            humanOnly: humanOnly,
            actionPolicy: policy
        )
    }

    static func inspectCachedPendingApproval(
        store: OrbitMacAppStore,
        hostId: String,
        agentId: String
    ) -> OrbitMacMenuBarPendingApproval? {
        let scope = OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
        guard let stageStore = store.stagePool.existingStore(for: scope) else { return nil }
        for item in stageStore.pendingPermissions {
            if let evaluated = evaluatePendingApproval(from: item) {
                return evaluated
            }
        }
        return nil
    }

    static func collectRunningSessions(from store: OrbitMacAppStore) -> [OrbitMacMenuBarRunningSession] {
        var seen = Set<String>()
        var results: [OrbitMacMenuBarRunningSession] = []

        func appendIfRunning(hostId: String, agent: FfiAgentCard) {
            guard OrbitMacSidebarPresentation.isVisibleSidebarCard(agent),
                  agent.isRunningOrAsync else {
                return
            }
            let key = "\(hostId)::\(agent.agentId)"
            guard seen.insert(key).inserted else { return }
            results.append(
                OrbitMacMenuBarRunningSession(
                    id: key,
                    hostId: hostId,
                    agentId: agent.agentId,
                    title: agent.title.isEmpty ? agent.agentId : agent.title,
                    provider: agent.provider,
                    statusLabel: agent.statusLabel
                )
            )
        }

        for (hostId, detail) in store.fleet.hostDetailsById {
            for agent in detail.agents {
                appendIfRunning(hostId: hostId, agent: agent)
            }
        }

        if let sidebar = store.fleet.sidebar {
            for item in sidebar.needsAttention + sidebar.pinnedConversations {
                appendIfRunning(hostId: item.hostId, agent: item.agent)
            }
            for project in sidebar.projects {
                for item in project.conversations + project.unclassifiedConversations {
                    appendIfRunning(hostId: item.hostId, agent: item.agent)
                }
                for ws in project.workspaces {
                    for item in ws.conversations {
                        appendIfRunning(hostId: item.hostId, agent: item.agent)
                    }
                }
            }
        }

        return results
    }

    // MARK: - Lifecycle

    public func install() {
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
            button.action = #selector(handleStatusItemClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseDown])
            button.toolTip = Self.formatStatusTooltip(runningCount: 0, pendingApprovalCount: 0)
        }
        statusItem = item

        popover.behavior = .transient
        popover.animates = true
        popover.contentSize = NSSize(width: 356, height: 460)
        popover.delegate = self

        observationToken &+= 1
        lastAppliedBadgeCount = -1
        lastAppliedTooltip = ""
        observeStatusBadge(token: observationToken)
    }

    public func teardown() {
        observationToken &+= 1
        popover.close()
        popover.contentViewController = nil
        popover.delegate = nil
        if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }
        lastAppliedBadgeCount = -1
        lastAppliedTooltip = ""
    }

    // MARK: - Click Routing (Left-Click -> Liquid Glass Popover, Right-Click -> Native NSMenu)

    @objc private func handleStatusItemClick(_ sender: Any?) {
        guard let button = statusItem?.button else { return }
        if let event = NSApp.currentEvent,
           event.type == .rightMouseDown
            || event.type == .rightMouseUp
            || (event.type == .leftMouseUp && event.modifierFlags.contains(.control)) {
            if popover.isShown {
                popover.performClose(sender)
            }
            let menu = buildContextMenu()
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
            return
        }
        togglePopover(sender)
    }

    private func togglePopover(_ sender: Any?) {
        guard let button = statusItem?.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            // Compute running session count & tooltip lazily on popover open (zero background fleet scans).
            let runningCount = Self.collectRunningSessions(from: store).count
            let pendingCount = Int(store.fleet.totalPendingApprovals)
            updateStatusBadgeAndTooltip(runningCount: runningCount, pendingCount: pendingCount)

            // Mount SwiftUI HUD lazily on open so closed popover holds zero active @Observable subscriptions.
            if popover.contentViewController == nil {
                popover.contentViewController = makePopoverContentController()
            }
            popover.contentSize = NSSize(width: 356, height: 460)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    public func popoverDidClose(_ notification: Notification) {
        // Guard against animated close completing after a rapid reopen.
        guard !popover.isShown else { return }
        popover.contentViewController = nil
    }

    // MARK: - Native Right-Click NSMenu (`TRY-05`)

    private func buildContextMenu() -> NSMenu {
        let menu = NSMenu(title: "Orbit")
        menu.autoenablesItems = false

        let runningCount = Self.collectRunningSessions(from: store).count
        let pendingCount = Int(store.fleet.totalPendingApprovals)
        updateStatusBadgeAndTooltip(runningCount: runningCount, pendingCount: pendingCount)
        let statusHeader = NSMenuItem(
            title: Self.formatStatusTooltip(runningCount: runningCount, pendingApprovalCount: pendingCount),
            action: nil,
            keyEquivalent: ""
        )
        statusHeader.isEnabled = false
        menu.addItem(statusHeader)
        menu.addItem(.separator())

        let openItem = NSMenuItem(
            title: OrbitL10n.tr("Open Orbit"),
            action: #selector(menuOpenOrbitAction(_:)),
            keyEquivalent: ""
        )
        openItem.target = self
        menu.addItem(openItem)

        let newConvItem = NSMenuItem(
            title: OrbitL10n.tr("New Conversation"),
            action: #selector(menuNewConversationAction(_:)),
            keyEquivalent: ""
        )
        newConvItem.target = self
        menu.addItem(newConvItem)

        let quickDispatchItem = NSMenuItem(
            title: OrbitL10n.tr("Quick Dispatch…"),
            action: #selector(menuQuickDispatchAction(_:)),
            keyEquivalent: ""
        )
        quickDispatchItem.target = self
        menu.addItem(quickDispatchItem)

        menu.addItem(.separator())

        let loginItem = NSMenuItem(
            title: OrbitL10n.tr("Launch at Login"),
            action: #selector(menuToggleLaunchAtLoginAction(_:)),
            keyEquivalent: ""
        )
        loginItem.target = self
        loginItem.state = OrbitMacLaunchAtLoginService.isEnabled ? .on : .off
        menu.addItem(loginItem)

        let restartDaemonItem = NSMenuItem(
            title: OrbitL10n.tr("Restart Local Daemon"),
            action: #selector(menuRestartLocalDaemonAction(_:)),
            keyEquivalent: ""
        )
        restartDaemonItem.target = self
        menu.addItem(restartDaemonItem)

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(
            title: OrbitL10n.tr("Settings…"),
            action: #selector(menuOpenSettingsAction(_:)),
            keyEquivalent: ""
        )
        settingsItem.target = self
        menu.addItem(settingsItem)

        let updatesItem = NSMenuItem(
            title: OrbitL10n.tr("Check for Updates…"),
            action: #selector(menuCheckForUpdatesAction(_:)),
            keyEquivalent: ""
        )
        updatesItem.target = self
        menu.addItem(updatesItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: OrbitL10n.tr("Quit Orbit"),
            action: #selector(menuQuitAction(_:)),
            keyEquivalent: ""
        )
        quitItem.target = self
        menu.addItem(quitItem)

        return menu
    }

    @objc private func menuOpenOrbitAction(_ sender: Any?) {
        onOpenWorkspace()
    }

    @objc private func menuNewConversationAction(_ sender: Any?) {
        performNewConversation()
    }

    @objc private func menuQuickDispatchAction(_ sender: Any?) {
        onOpenQuickPrompt()
    }

    @objc private func menuToggleLaunchAtLoginAction(_ sender: Any?) {
        let nextEnabled = !OrbitMacLaunchAtLoginService.isEnabled
        do {
            try OrbitMacLaunchAtLoginService.setEnabled(nextEnabled)
            store.showToast(
                nextEnabled
                    ? OrbitL10n.tr("Enabled Launch at Login")
                    : OrbitL10n.tr("Disabled Launch at Login"),
                style: .success
            )
        } catch {
            OrbitMacLogger.shared.log(
                category: "menubar",
                level: .error,
                message: "Toggle Launch at Login failed: \(error.localizedDescription)"
            )
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    @objc private func menuRestartLocalDaemonAction(_ sender: Any?) {
        performRestartLocalDaemon()
    }

    @objc private func menuOpenSettingsAction(_ sender: Any?) {
        onOpenSettings()
    }

    @objc private func menuCheckForUpdatesAction(_ sender: Any?) {
        onCheckForUpdates()
    }

    @objc private func menuQuitAction(_ sender: Any?) {
        performQuit()
    }

    // MARK: - Action Dispatchers

    private func performNewConversation() {
        if let custom = onNewConversationCallback {
            custom()
        } else {
            store.startNewSessionDraft()
            onOpenWorkspace()
        }
    }

    private func performRestartLocalDaemon() {
        Task { @MainActor [weak self] in
            await self?.performRestartLocalDaemonAsync()
        }
    }

    private func performRestartLocalDaemonAsync() async {
        if let custom = onRestartLocalDaemonCallback {
            custom()
        } else {
            await store.restartLocalDaemon()
        }
    }

    private func performSelectSession(hostId: String, agentId: String) {
        if let custom = onSelectSessionCallback {
            custom(hostId, agentId)
        } else {
            store.selectSession(hostId: hostId, agentId: agentId)
            onOpenWorkspace()
        }
    }

    private func performQuit() {
        if let custom = onQuitCallback {
            custom()
        } else {
            NSApp.terminate(nil)
        }
    }

    // MARK: - Popover Hosting & Observation

    private func makePopoverContentController() -> NSHostingController<OrbitMacMenuBarHUDView> {
        let controller = NSHostingController(
            rootView: OrbitMacMenuBarHUDView(
                store: store,
                preferences: preferences,
                onDismiss: { [weak self] in self?.popover.performClose(nil) },
                onOpenWorkspace: { [weak self] in
                    self?.popover.performClose(nil)
                    self?.onOpenWorkspace()
                },
                onNewConversation: { [weak self] in
                    self?.popover.performClose(nil)
                    self?.performNewConversation()
                },
                onRestartLocalDaemon: { [weak self] in
                    await self?.performRestartLocalDaemonAsync()
                },
                onSelectSession: { [weak self] hostId, agentId in
                    self?.popover.performClose(nil)
                    self?.performSelectSession(hostId: hostId, agentId: agentId)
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
                },
                onQuit: { [weak self] in
                    self?.popover.performClose(nil)
                    self?.performQuit()
                }
            )
        )
        controller.sizingOptions = []
        return controller
    }

    /// Observes ONLY O(1) `totalPendingApprovals` while the HUD is closed so background
    /// `sidebarSnapshotVersion` streaming ticks never scan hosts/projects/agents.
    private func observeStatusBadge(token: UInt64) {
        guard token == observationToken else { return }
        let pendingCount = withObservationTracking {
            Int(store.fleet.totalPendingApprovals)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.observationToken == token else { return }
                self.observeStatusBadge(token: token)
            }
        }
        let runningCount = popover.isShown ? Self.collectRunningSessions(from: store).count : 0
        updateStatusBadgeAndTooltip(runningCount: runningCount, pendingCount: pendingCount)
    }

    private func updateStatusBadgeAndTooltip(runningCount: Int, pendingCount: Int) {
        if pendingCount != lastAppliedBadgeCount {
            lastAppliedBadgeCount = pendingCount
            statusItem?.button?.title = pendingCount > 0 ? " \(pendingCount)" : ""
        }
        let nextTooltip = Self.formatStatusTooltip(runningCount: runningCount, pendingApprovalCount: pendingCount)
        if nextTooltip != lastAppliedTooltip {
            lastAppliedTooltip = nextTooltip
            statusItem?.button?.toolTip = nextTooltip
        }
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

// MARK: - Liquid Glass MenuBar HUD View

private struct OrbitMacMenuBarHUDView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let onDismiss: () -> Void
    let onOpenWorkspace: () -> Void
    let onNewConversation: () -> Void
    let onRestartLocalDaemon: () async -> Void
    let onSelectSession: (String, String) -> Void
    let onOpenQuickPrompt: () -> Void
    let onOpenCommandPalette: () -> Void
    let onOpenSettings: () -> Void
    let onCheckForUpdates: () -> Void
    let onQuit: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var inspectedApprovalsByKey: [String: OrbitMacMenuBarPendingApproval] = [:]
    @State private var resolvingRequestIds: Set<String> = []
    @State private var isHydratingApprovals = false
    @State private var isRestartingDaemon = false

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let attention = Array((store.fleet.sidebar?.needsAttention ?? []).prefix(4))
        let attentionKeys = Set(attention.map { "\($0.hostId)::\($0.agent.agentId)" })
        let allRunning = OrbitMacMenuBarController.collectRunningSessions(from: store)
        let runningNotInAttention = allRunning.filter { !attentionKeys.contains($0.id) }
        let onlineHosts = store.fleet.hosts.filter { $0.connectionState == .onlineDirect || $0.connectionState == .onlineRelay }
        let attentionFetchSignature = attention
            .map { "\($0.hostId)::\($0.agent.agentId)::\($0.agent.latestSeq)" }
            .joined(separator: "|")

        VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack(spacing: 8) {
                Circle()
                    .fill(onlineHosts.isEmpty ? palette.fgFaint : palette.direct)
                    .frame(width: 7, height: 7)
                Text("Orbit")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Text("\(onlineHosts.count)/\(store.fleet.hosts.count) \(OrbitL10n.tr("online"))")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(palette.fgMuted)
                if !allRunning.isEmpty {
                    Text("\(allRunning.count) \(OrbitL10n.tr("running"))")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(palette.fgSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(palette.subtleFill, in: Capsule())
                }
                Spacer()
                Button(action: onNewConversation) {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgSecondary)
                }
                .buttonStyle(OrbitMacTactilePlainButtonStyle())
                .orbitPointingHandCursor()
                .help(OrbitL10n.tr("New Conversation"))

                Button(action: onOpenQuickPrompt) {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.accentSky)
                }
                .buttonStyle(OrbitMacTactilePlainButtonStyle())
                .orbitPointingHandCursor()
                .help(OrbitL10n.tr("Quick Dispatch"))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            OrbitMacHairline()

            ScrollView {
                OrbitLiquidGlassGroup(spacing: 8) {
                    VStack(alignment: .leading, spacing: 10) {
                        // 1. Needs Attention (P0 safety-gated)
                        if !attention.isEmpty {
                            Text(OrbitL10n.tr("Needs Attention"))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.warning)

                            ForEach(attention, id: \.id) { item in
                                let key = "\(item.hostId)::\(item.agent.agentId)"
                                let approval = OrbitMacMenuBarController.inspectCachedPendingApproval(
                                    store: store,
                                    hostId: item.hostId,
                                    agentId: item.agent.agentId
                                ) ?? inspectedApprovalsByKey[key]

                                attentionRow(item: item, key: key, approval: approval, palette: palette)
                            }
                        } else {
                            HStack(spacing: 8) {
                                Image(systemName: "checkmark.circle")
                                    .foregroundStyle(palette.direct)
                                Text(OrbitL10n.tr("All clear — no pending approvals"))
                                    .font(.system(size: 12))
                                    .foregroundStyle(palette.fgMuted)
                            }
                            .padding(.vertical, 4)
                        }

                        // 2. Active Running Sessions
                        if !runningNotInAttention.isEmpty {
                            Text(OrbitL10n.tr("Running Sessions"))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)
                            VStack(spacing: 4) {
                                ForEach(runningNotInAttention.prefix(4)) { running in
                                    OrbitMacMenuBarRunningRow(
                                        running: running,
                                        palette: palette,
                                        action: { onSelectSession(running.hostId, running.agentId) }
                                    )
                                }
                            }
                        }

                        // 3. Fleet Hosts
                        if !store.fleet.hosts.isEmpty {
                            Text(OrbitL10n.tr("Fleet Hosts"))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)
                            ForEach(store.fleet.hosts.prefix(6), id: \.hostId) { host in
                                let online = host.connectionState == .onlineDirect || host.connectionState == .onlineRelay
                                HStack(spacing: 8) {
                                    Circle()
                                        .fill(online ? palette.direct : palette.fgFaint)
                                        .frame(width: 6, height: 6)
                                    Text(host.displayName)
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(palette.fgPrimary)
                                        .lineLimit(1)
                                    Spacer()
                                    Text("\(host.agentCount) \(OrbitL10n.tr("agents"))")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(palette.fgMuted)
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    }
                    .padding(12)
                }
            }

            OrbitMacHairline()

            // Quick Actions Footer (dynamic customizable shortcuts via `store.shortcuts`)
            VStack(spacing: 2) {
                OrbitMacMenuBarFooterRow(
                    title: OrbitL10n.tr("New Conversation"),
                    symbol: "plus.message",
                    shortcut: store.shortcuts.effectiveChord(for: .newConversation).macDisplayString,
                    palette: palette,
                    action: onNewConversation
                )
                OrbitMacMenuBarFooterRow(
                    title: OrbitL10n.tr("Open Orbit"),
                    symbol: "macwindow",
                    shortcut: "",
                    palette: palette,
                    action: onOpenWorkspace
                )
                OrbitMacMenuBarFooterRow(
                    title: OrbitL10n.tr("Command Palette…"),
                    symbol: "magnifyingglass",
                    shortcut: store.shortcuts.effectiveChord(for: .commandPalette).macDisplayString,
                    palette: palette,
                    action: onOpenCommandPalette
                )
                OrbitMacMenuBarFooterRow(
                    title: isRestartingDaemon ? OrbitL10n.tr("Restarting Local Daemon…") : OrbitL10n.tr("Restart Local Daemon"),
                    symbol: "arrow.clockwise",
                    shortcut: "",
                    disabled: isRestartingDaemon,
                    palette: palette,
                    action: {
                        guard !isRestartingDaemon else { return }
                        isRestartingDaemon = true
                        Task { @MainActor in
                            await onRestartLocalDaemon()
                            isRestartingDaemon = false
                        }
                    }
                )
                OrbitMacMenuBarFooterRow(
                    title: OrbitL10n.tr("Settings…"),
                    symbol: "gearshape",
                    shortcut: store.shortcuts.effectiveChord(for: .openSettings).macDisplayString,
                    palette: palette,
                    action: onOpenSettings
                )
                OrbitMacMenuBarFooterRow(
                    title: OrbitL10n.tr("Check for Updates…"),
                    symbol: "arrow.down.circle",
                    shortcut: "",
                    palette: palette,
                    action: onCheckForUpdates
                )
                OrbitMacHairline().padding(.vertical, 4)
                OrbitMacMenuBarFooterRow(
                    title: OrbitL10n.tr("Quit Orbit"),
                    symbol: "power",
                    shortcut: "⌘Q",
                    palette: palette,
                    action: onQuit
                )
            }
            .padding(8)
        }
        .background(palette.drawer.opacity(0.75))
        .environment(\.orbitPalette, palette)
        .task(id: attentionFetchSignature) {
            await hydratePendingApprovals(for: attention)
        }
    }

    @ViewBuilder
    private func attentionRow(
        item: FfiSidebarConversation,
        key: String,
        approval: OrbitMacMenuBarPendingApproval?,
        palette: OrbitPalette
    ) -> some View {
        let isResolving = approval.map { resolvingRequestIds.contains($0.requestId) } ?? false
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                OrbitProviderIcon(provider: item.agent.provider, size: 13)
                Text(item.agent.title.isEmpty ? item.agent.agentId : item.agent.title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                Spacer()
                if let reason = approval?.reviewReasonLabel {
                    Text(reason)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.warning)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(palette.warning.opacity(0.14), in: Capsule())
                }
            }

            let detailText: String? = {
                guard let approval else { return nil }
                if !approval.commandOrPath.isEmpty { return approval.commandOrPath }
                return approval.title.isEmpty ? nil : approval.title
            }()
            if let detailText {
                Text(detailText)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(palette.fgSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            // P0 SAFETY GATE (TRY-04): Expose Approve/Deny ONLY when OrbitNotificationSafetyPolicy
            // explicitly permits `.inlineApproveDeny` (low/medium non-plan, non-human-only) and pass
            // exact wire decision tokens. Keep "Open to Review" permanently pinned at the leading
            // edge (`x = 0`) so async hydration NEVER mutates "Open to Review" into "Approve" mid-hover!
            HStack(spacing: 6) {
                Button(OrbitL10n.tr("Open to Review")) {
                    onSelectSession(item.hostId, item.agent.agentId)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)

                Spacer()

                if let approval,
                   case let .inlineApproveDeny(allowToken, denyToken) = approval.actionPolicy {
                    Button(OrbitL10n.tr("Deny")) {
                        resolvingRequestIds.insert(approval.requestId)
                        inspectedApprovalsByKey.removeValue(forKey: key)
                        (NSApp?.delegate as? OrbitMacAppDelegate)?.notificationController
                            .removeDeliveredApprovalNotification(requestId: approval.requestId)
                        store.resolveApproval(
                            hostId: item.hostId,
                            agentId: item.agent.agentId,
                            requestId: approval.requestId,
                            decision: denyToken
                        )
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(isResolving)

                    Button(OrbitL10n.tr("Approve")) {
                        resolvingRequestIds.insert(approval.requestId)
                        inspectedApprovalsByKey.removeValue(forKey: key)
                        (NSApp?.delegate as? OrbitMacAppDelegate)?.notificationController
                            .removeDeliveredApprovalNotification(requestId: approval.requestId)
                        store.resolveApproval(
                            hostId: item.hostId,
                            agentId: item.agent.agentId,
                            requestId: approval.requestId,
                            decision: allowToken
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                    .disabled(isResolving)
                } else if approval == nil && isHydratingApprovals {
                    ProgressView()
                        .controlSize(.mini)
                }
            }
            .frame(minHeight: 22)
        }
        .padding(9)
        .orbitLiquidGlassSurface(cornerRadius: 10, interactive: true)
    }

    private func hydratePendingApprovals(for attention: [FfiSidebarConversation]) async {
        guard let core = store.session?.core else { return }
        isHydratingApprovals = true
        defer { isHydratingApprovals = false }
        for item in attention where item.agent.isAwaitingPermission {
            guard !Task.isCancelled else { return }
            let key = "\(item.hostId)::\(item.agent.agentId)"
            if OrbitMacMenuBarController.inspectCachedPendingApproval(
                store: store,
                hostId: item.hostId,
                agentId: item.agent.agentId
            ) != nil {
                continue
            }
            let hostId = item.hostId
            let agentId = item.agent.agentId
            let delta: FfiAgentStageDelta = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.agentStageDeltaRequest(
                    req: FfiAgentStageDeltaRequest(
                        hostId: hostId,
                        agentId: agentId,
                        sinceRevision: 0,
                        sinceAuxRevision: nil,
                        turnLimit: 1,
                        sinceWindowStartTurnIndex: nil
                    )
                )
            }
            guard !Task.isCancelled else { return }
            if let evaluated = delta.pendingPermissions.compactMap(OrbitMacMenuBarController.evaluatePendingApproval(from:)).first {
                inspectedApprovalsByKey[key] = evaluated
                resolvingRequestIds.remove(evaluated.requestId)
            }
        }
    }

}

private struct OrbitMacMenuBarRunningRow: View {
    let running: OrbitMacMenuBarRunningSession
    let palette: OrbitPalette
    let action: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                OrbitProviderIcon(provider: running.provider, size: 12)
                Text(running.title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                Spacer()
                Circle()
                    .fill(palette.accentSky)
                    .frame(width: 5, height: 5)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isHovered ? palette.activeRowFill : palette.subtleFill)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(OrbitMacTactilePlainButtonStyle())
        .orbitPointingHandCursor()
        .onHover { isHovered = $0 }
    }
}

private struct OrbitMacMenuBarFooterRow: View {
    let title: String
    let symbol: String
    let shortcut: String
    var disabled: Bool = false
    let palette: OrbitPalette
    let action: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: symbol)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(isHovered && !disabled ? palette.fgPrimary : palette.fgMuted)
                    .frame(width: 14)
                Text(title)
                    .font(.system(size: 12))
                    .foregroundStyle(disabled ? palette.fgMuted : palette.fgPrimary)
                Spacer()
                if !shortcut.isEmpty {
                    Text(shortcut)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgFaint)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isHovered && !disabled ? palette.subtleFill : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(OrbitMacTactilePlainButtonStyle())
        .orbitPointingHandCursor(!disabled)
        .disabled(disabled)
        .onHover { isHovered = $0 }
    }
}
