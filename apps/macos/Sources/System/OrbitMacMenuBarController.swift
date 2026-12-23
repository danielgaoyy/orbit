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
                store.checkForUpdatesWithFeedback()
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
            if let trayImage = Self.loadTrayTemplateImage() {
                button.image = trayImage
            } else {
                button.image = NSImage(systemSymbolName: "circle.hexagongrid.fill", accessibilityDescription: "Orbit")
            }
            button.imageScaling = .scaleProportionallyDown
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

    /// Preserves the intrinsic pixel aspect ratio of the monochrome menu bar template mark
    /// (e.g., `53×36 px` → `26.5×18 pt` @2x) so AppKit never squishes it into a square `18×18 pt` box.
    public static func resolvedTrayTemplateImage(
        from image: NSImage,
        targetHeight: CGFloat = 18
    ) -> NSImage {
        let clampedHeight = max(1, targetHeight)
        let pixelRep = image.representations.first(where: { $0.pixelsWide > 0 && $0.pixelsHigh > 0 })
        let aspectRatio: CGFloat
        if let rep = pixelRep {
            aspectRatio = CGFloat(rep.pixelsWide) / CGFloat(rep.pixelsHigh)
        } else if image.size.width > 0, image.size.height > 0 {
            aspectRatio = image.size.width / image.size.height
        } else {
            aspectRatio = 1
        }
        let targetSize = NSSize(width: clampedHeight * aspectRatio, height: clampedHeight)
        for rep in image.representations {
            rep.size = targetSize
        }
        image.size = targetSize
        image.isTemplate = true
        return image
    }

    public static func loadTrayTemplateImage(
        in bundle: Bundle = .main,
        targetHeight: CGFloat = 18
    ) -> NSImage? {
        guard let url = bundle.url(forResource: "TrayTemplate@2x", withExtension: "png"),
              let image = NSImage(contentsOf: url) else {
            return nil
        }
        return resolvedTrayTemplateImage(from: image, targetHeight: targetHeight)
    }
}
