import AppKit
import Foundation
import Observation

/// Scoped composer attachment (dropped workspace file or staged clipboard image).
public struct OrbitMacComposerAttachment: Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let displayName: String
    /// Canonical path (staged host attachment path or dropped local path) sent in prompt context.
    public let referencePath: String
    public let isImage: Bool

    public init(id: String = UUID().uuidString, displayName: String, referencePath: String, isImage: Bool) {
        self.id = id
        self.displayName = displayName
        self.referencePath = referencePath
        self.isImage = isImage
    }
}

/// Root `@MainActor @Observable` orchestrator for the native macOS client.
///
/// Composes the shared `OrbitAppleKit` domain stores (`OrbitFleetStore`, `OrbitStageStorePool`,
/// `OrbitComposerDomainStore`, `OrbitSidePanelScopeStore`) directly over `OrbitDesktopCoreSession`,
/// `OrbitCoreEventBridge`, and `OrbitCoreExecutor` — zero legacy monolithic god-store!
@MainActor
@Observable
public final class OrbitMacAppStore {
    public enum BootState: Equatable, Sendable {
        case idle
        case booting
        case ready
        case failed(String)
    }

    public let fleet = OrbitFleetStore()
    public let stagePool = OrbitStageStorePool(maxActiveStores: 16)
    public let composer = OrbitComposerDomainStore()
    public let sidePanel = OrbitSidePanelScopeStore()
    public let updater = OrbitMacUpdaterController()

    public private(set) var bootState: BootState = .idle
    public private(set) var localDaemonSyncResult: FfiLocalDaemonSyncResult?
    public private(set) var activeDbURL: URL?
    public private(set) var masterKeySource: OrbitKeychain.MasterKeySource?
    public private(set) var isUsingIsolatedDevDatabase: Bool = false
    public private(set) var isDraftNewSession: Bool = false
    public internal(set) var activeGitReview: FfiGitReview?
    public var activeGitStashes: [GitStashEntry] = []
    public var activeGitConflicts: [GitConflictFile] = []
    public var activeTerminalId: String?
    public var activeWorkspaceBoard: FfiWorkspaceBoardSnapshot?
    public var activeWorkspaceScripts: [FfiWorkspaceScriptInfo] = []
    public var activeArtifacts: [FfiArtifactSummary] = []
    public var activeArtifactDetail: FfiArtifactDetail?
    public var sideQuestionMessages: [OrbitSideQuestionMessage] = []
    public var isSideQuestionStreaming: Bool = false
    public var activeSideQuestionRequestId: String?
    public var sshHosts: [FfiSshHostItem] = []
    public var cloudSyncStatus: FfiCloudSyncStatus?
    public var installedPlugins: [FfiInstalledPlugin] = []
    public var activeSandboxPolicy: FfiSandboxPolicy?
    public var taskRoutingPolicyJson: String = ""
    public var voiceConfigJson: String = ""
    public var cliHarnessesJson: String = ""
    public private(set) var activeWorkspaceFiles: [String] = []
    public private(set) var slashCommands: [FfiSlashCommand] = []
    public private(set) var activeFilePreview: FfiWorkspaceFile?
    public private(set) var activeFilePreviewPath: String?
    public private(set) var toastBanner: String?
    public internal(set) var lastActionError: String?
    public private(set) var attachmentsByDraftKey: [String: [OrbitMacComposerAttachment]] = [:]
    public private(set) var inFlightSubmitKeys: Set<String> = []

    @ObservationIgnored
    public var onPresentMediaPreview: ((OrbitMacMediaPreviewItem) -> Void)?
    @ObservationIgnored
    public var onNewPendingApproval: ((String, String, String, String, String) -> Void)?
    @ObservationIgnored
    var notifiedApprovalRequestIds: Set<String> = []

    public var draftProvider: FfiProviderKind = .claudeCode
    public var draftMode: FfiSessionMode = .acceptEdits
    public var draftCwd: String = "~"

    @ObservationIgnored
    var session: OrbitDesktopCoreSession?
    @ObservationIgnored
    private var eventBridge: OrbitCoreEventBridge?
    @ObservationIgnored
    private var pendingInvalidationBatch = OrbitCoreInvalidationBatch()
    @ObservationIgnored
    private var invalidationDrainTask: Task<Void, Never>?
    @ObservationIgnored
    private var selectSessionTask: Task<Void, Never>?
    @ObservationIgnored
    private var sidebarSearchTask: Task<Void, Never>?
    @ObservationIgnored
    private var toastClearTask: Task<Void, Never>?
    @ObservationIgnored
    private var inspectorRefreshGeneration: UInt64 = 0
    @ObservationIgnored
    private var filePreviewGeneration: UInt64 = 0
    @ObservationIgnored
    private var pendingDeepLinkURL: URL?

    public init() {}

    public var activeScope: OrbitSessionScopeKey? {
        guard !isDraftNewSession else { return nil }
        return fleet.activeScope
    }

    /// Pure read-only lookup (never mutates `stagePool` during SwiftUI/observation tracking!).
    public var activeStageStore: OrbitStageStore? {
        guard let scope = activeScope else { return nil }
        return stagePool.existingStore(for: scope)
    }

    public var activeAttachments: [OrbitMacComposerAttachment] {
        attachmentsByDraftKey[composer.activeDraftKey] ?? []
    }

    public var activeAgent: FfiAgentCard? {
        guard !isDraftNewSession, let aid = fleet.selectedAgentId else { return nil }
        if let stageAgent = activeStageStore?.stage?.agent, stageAgent.agentId == aid {
            return stageAgent
        }
        return fleet.activeHostDetail?.agents.first(where: { $0.agentId == aid })
    }

    public var activeCwd: String {
        if let cwd = activeAgent?.cwd, !cwd.isEmpty {
            return cwd
        }
        if let cwd = fleet.activeCwd, !cwd.isEmpty {
            return cwd
        }
        return draftCwd
    }

    public var activeBranch: String? {
        if let review = activeGitReview, let branch = review.branch, !branch.isEmpty {
            return branch
        }
        return activeAgent?.worktreeBranch
    }

    public var isActiveAgentBusy: Bool {
        guard let agent = activeAgent else { return false }
        return agent.isForegroundRunning || agent.isRunning
    }

    public var isActiveAgentAwaitingDecision: Bool {
        guard let stage = activeStageStore?.stage else {
            return activeAgent?.isAwaitingPermission ?? false
        }
        return !stage.pendingPermissions.isEmpty
            || !stage.pendingQuestions.isEmpty
            || stage.pendingPlanApproval != nil
    }

    // MARK: - Bootstrap & Local Daemon Sync

    public func bootstrap() async {
        guard bootState == .idle || {
            if case .failed = bootState { return true }
            return false
        }() else { return }

        bootState = .booting
        lastActionError = nil

        let orbitHome = Self.resolveOrbitHomeDirectory()
        let productionDbURL = orbitHome.appendingPathComponent("macos-client.sqlite")
        let legacySeedURL = orbitHome.appendingPathComponent("desktop-client.sqlite")

        do {
            let opened = try await openCoreWithPolicy(
                productionDbURL: productionDbURL,
                legacySeedURL: legacySeedURL,
                orbitHome: orbitHome
            )
            self.session = opened.session
            self.activeDbURL = opened.session.dbURL
            self.masterKeySource = opened.session.masterKeySource
            self.isUsingIsolatedDevDatabase = opened.isIsolatedDev

            let bridge = OrbitCoreEventBridge { [weak self] batch in
                self?.enqueueInvalidationBatch(batch)
            }
            self.eventBridge = bridge

            let core = opened.session.core
            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.subscribeThrottled(listener: bridge, intervalMs: 32)
            }

            bootState = .ready

            #if !DEBUG
            // Zero-config local daemon sync off main thread (never downgrades newer/dev daemons;
            // skipped in Debug previews so local developer daemons stay untouched).
            let desktop = opened.session.desktop
            Task { @MainActor [weak self] in
                let result: FfiLocalDaemonSyncResult? = await OrbitCoreExecutor.shared.run(lane: .utility) {
                    try? desktop.syncLocalDaemon(force: false)
                }
                guard let self, self.session != nil else { return }
                self.localDaemonSyncResult = result
                await self.refreshFleetAndActiveStage()
            }
            #endif

            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.connectAllHosts()
            }
            let loadedSlashCommands: [FfiSlashCommand] = await OrbitCoreExecutor.shared.run(lane: .utility) {
                core.slashCommands(platform: .desktop, query: nil)
            }
            self.slashCommands = loadedSlashCommands
            await refreshFleetAndActiveStage()

            if let queuedLink = pendingDeepLinkURL {
                pendingDeepLinkURL = nil
                handleDeepLink(queuedLink)
            } else {
                autoSelectInitialSessionIfNeeded()
            }
        } catch {
            bootState = .failed(error.localizedDescription)
        }
    }

    private func openCoreWithPolicy(
        productionDbURL: URL,
        legacySeedURL: URL,
        orbitHome: URL
    ) async throws -> (session: OrbitDesktopCoreSession, isIsolatedDev: Bool) {
        let seedURL = FileManager.default.fileExists(atPath: legacySeedURL.path) ? legacySeedURL : nil
        do {
            let opened = try await OrbitDesktopBootstrap.openDesktopCore(
                dbURL: productionDbURL,
                legacySeedURL: seedURL,
                keychain: OrbitKeychain(service: "dev.orbit.desktop.security", policy: .macOSDefault)
            )
            return (opened, false)
        } catch let OrbitDesktopBootstrapError.keychainFailure(detail) {
            if detail.contains("-34018") {
                #if DEBUG
                // Unsigned local debug builds lack a Developer ID provisioning profile (`-34018`).
                // Isolate to a segregated debug DB & macOS Login Keychain service so production
                // `macos-client.sqlite` and `desktop-client.sqlite` are NEVER mutated.
                let devDbURL = orbitHome.appendingPathComponent("macos-client-dev.sqlite")
                let devKeychain = OrbitKeychain(
                    service: "dev.orbit.desktop.beta.debug",
                    policy: OrbitKeychainPolicy(
                        useDataProtectionKeychain: false,
                        allowProtectedFileFallback: false
                    )
                )
                let opened = try await OrbitDesktopBootstrap.openDesktopCore(
                    dbURL: devDbURL,
                    legacySeedURL: seedURL,
                    keychain: devKeychain
                )
                return (opened, true)
                #else
                // Dual-track Beta/Native releases (`dev.orbit.desktop.beta`) shipped without a
                // Developer ID provisioning profile fall back strictly to macOS Login Keychain
                // (never plaintext files on disk). GA (`dev.orbit.desktop`) stays fail-closed.
                if Bundle.main.bundleIdentifier == "dev.orbit.desktop.beta" {
                    let betaLoginKeychain = OrbitKeychain(
                        service: "dev.orbit.desktop.beta.security",
                        policy: OrbitKeychainPolicy(
                            useDataProtectionKeychain: false,
                            allowProtectedFileFallback: false
                        )
                    )
                    let opened = try await OrbitDesktopBootstrap.openDesktopCore(
                        dbURL: productionDbURL,
                        legacySeedURL: seedURL,
                        keychain: betaLoginKeychain
                    )
                    return (opened, false)
                }
                #endif
            }
            throw OrbitDesktopBootstrapError.keychainFailure(detail)
        }
    }

    public func shutdown() {
        invalidationDrainTask?.cancel()
        invalidationDrainTask = nil
        pendingInvalidationBatch = OrbitCoreInvalidationBatch()
        selectSessionTask?.cancel()
        selectSessionTask = nil
        sidebarSearchTask?.cancel()
        sidebarSearchTask = nil
        toastClearTask?.cancel()
        toastClearTask = nil
        eventBridge?.stop()
        eventBridge = nil
        OrbitTerminalSurfaceRegistry.shared.closeAll()
        sidePanel.persist()
        session = nil
    }

    // MARK: - Fleet & Session Navigation

    public func refreshFleetAndActiveStage() async {
        guard let core = session?.core else { return }
        await fleet.refreshOverview(core: core)
        await fleet.refreshSidebar(core: core)
        if let hid = fleet.selectedHostId {
            await fleet.refreshHostDetail(hostId: hid, core: core)
        }
        if let scope = activeScope {
            let stageStore = stagePool.store(for: scope)
            stagePool.pin(scope)
            await stageStore.refreshDelta(core: core)
            composer.isAwaitingDecision = isActiveAgentAwaitingDecision
        }
    }

    /// Debounced (150ms) sidebar-only filter refresh so typing in the sidebar filter never
    /// triggers 4 FFI calls per keystroke.
    public func scheduleSidebarSearchRefresh() {
        sidebarSearchTask?.cancel()
        guard let core = session?.core else { return }
        sidebarSearchTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: 150_000_000)
            } catch {
                return
            }
            guard let self, !Task.isCancelled, self.session != nil else { return }
            await self.fleet.refreshSidebar(core: core)
        }
    }

    public func selectSession(hostId: String, agentId: String) {
        let prevScope = activeScope
        isDraftNewSession = false
        fleet.selectSession(hostId: hostId, agentId: agentId)
        let nextScope = OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
        if let prevScope, prevScope != nextScope {
            stagePool.unpin(prevScope)
        }
        _ = stagePool.store(for: nextScope)
        stagePool.pin(nextScope)
        sidePanel.setActiveScope(hostId: hostId, agentId: agentId)
        activeGitReview = nil
        activeWorkspaceFiles = []
        clearFilePreview()

        selectSessionTask?.cancel()
        guard let core = session?.core else { return }
        let targetDraftKey = OrbitComposerDomainStore.draftKey(hostId: hostId, agentId: agentId)
        selectSessionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.composer.switchScope(to: targetDraftKey, core: core)
            guard !Task.isCancelled, self.activeScope == nextScope else { return }
            await self.fleet.refreshHostDetail(hostId: hostId, core: core)
            guard !Task.isCancelled, self.activeScope == nextScope else { return }
            let store = self.stagePool.store(for: nextScope)
            await store.refreshDelta(core: core)
            guard !Task.isCancelled, self.activeScope == nextScope else { return }
            self.composer.isAwaitingDecision = self.isActiveAgentAwaitingDecision
            await OrbitCoreExecutor.shared.run(lane: .utility) {
                core.markAgentRead(hostId: hostId, agentId: agentId)
            }
            if self.sidePanel.isOpen && self.activeScope == nextScope {
                await self.refreshActiveInspectorContent()
            } else if self.activeScope == nextScope {
                let cwd = self.activeCwd
                let files: [String] = await OrbitCoreExecutor.shared.run(lane: .utility) {
                    core.workspaceFiles(hostId: hostId, cwd: cwd)
                }
                if !Task.isCancelled && self.activeScope == nextScope {
                    self.activeWorkspaceFiles = files
                }
            }
        }
    }

    public func selectHost(_ hostId: String) {
        selectSessionTask?.cancel()
        fleet.selectSession(hostId: hostId, agentId: nil)
        guard let core = session?.core else { return }
        Task { @MainActor [weak self] in
            guard let self, self.session != nil else { return }
            await self.fleet.refreshHostDetail(hostId: hostId, core: core)
            await self.fleet.refreshSidebar(core: core)
        }
    }

    public func startNewSessionDraft(hostId: String? = nil, cwd: String? = nil) {
        selectSessionTask?.cancel()
        if let prevScope = activeScope {
            stagePool.unpin(prevScope)
        }
        isDraftNewSession = true
        let resolvedHost = hostId ?? fleet.selectedHostId ?? fleet.hosts.first?.hostId
        if let cwd, !cwd.isEmpty {
            draftCwd = cwd
        }
        fleet.selectSession(hostId: resolvedHost, agentId: nil, cwd: draftCwd)
        sidePanel.setActiveScope(hostId: nil, agentId: nil)
        composer.isAwaitingDecision = false

        let draftKey = OrbitComposerDomainStore.draftKey(hostId: resolvedHost, agentId: nil)
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.composer.switchScope(to: draftKey, core: self.session?.core)
        }
    }

    // MARK: - Composer Draft Persistence, Attachments, Submit, Stop & Approvals

    public func scheduleComposerDraftPersist() {
        guard let core = session?.core else { return }
        composer.schedulePersist(core: core)
    }

    public func addDroppedFileAttachments(_ urls: [URL]) {
        let key = composer.activeDraftKey
        guard !key.isEmpty else { return }
        var list = attachmentsByDraftKey[key] ?? []
        for url in urls {
            let path = url.path
            guard !list.contains(where: { $0.referencePath == path }) else { continue }
            list.append(
                OrbitMacComposerAttachment(
                    displayName: OrbitPathLogic.basename(path),
                    referencePath: path,
                    isImage: false
                )
            )
        }
        attachmentsByDraftKey[key] = list
    }

    public func removeAttachment(id: String) {
        let key = composer.activeDraftKey
        guard !key.isEmpty else { return }
        attachmentsByDraftKey[key]?.removeAll { $0.id == id }
    }

    /// Reads a local image file off the main thread and stages it onto the target host.
    public func attachLatestScreenshotAsync() {
        Task { @MainActor [weak self] in
            let found: (url: URL, data: Data)? = await Task.detached(priority: .userInitiated) {
                guard let url = OrbitMacContextCaptureService.latestScreenshotURL(),
                      let data = try? Data(contentsOf: url) else {
                    return nil
                }
                return (url, data)
            }.value
            guard let self else { return }
            guard let found else {
                self.showToast(OrbitL10n.tr("No recent screenshot found"))
                return
            }
            self.stageClipboardImageAttachment(pngData: found.data, filename: found.url.lastPathComponent)
        }
    }

    /// Stages real PNG bytes onto the target host via Rust `stageHostAttachmentBytes` (never drops
    /// image bytes or invents nonexistent `@clipboard-image-*` paths!).
    public func stageClipboardImageAttachment(pngData: Data, filename: String) {
        let targetDraftKey = composer.activeDraftKey
        guard !targetDraftKey.isEmpty,
              let desktop = session?.desktop,
              let hostId = fleet.selectedHostId ?? fleet.hosts.first?.hostId else {
            showToast(OrbitL10n.tr("Connect a host before pasting images"))
            return
        }
        Task { @MainActor [weak self] in
            do {
                let staged: FfiStagedAttachmentInfo = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try desktop.stageHostAttachmentBytes(hostId: hostId, filename: filename, bytes: pngData)
                }
                guard let self else { return }
                var list = self.attachmentsByDraftKey[targetDraftKey] ?? []
                list.append(
                    OrbitMacComposerAttachment(
                        displayName: filename,
                        referencePath: staged.path,
                        isImage: true
                    )
                )
                self.attachmentsByDraftKey[targetDraftKey] = list
                self.showToast(OrbitL10n.fmt("Attached %@", filename))
            } catch {
                self?.lastActionError = error.localizedDescription
                self?.showToast(error.localizedDescription)
            }
        }
    }

    public func submitComposerPrompt() async {
        let rawText = composer.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let draftKey = composer.activeDraftKey
        let attachments = attachmentsByDraftKey[draftKey] ?? []
        guard (!rawText.isEmpty || !attachments.isEmpty),
              let core = session?.core,
              !inFlightSubmitKeys.contains(draftKey) else { return }

        inFlightSubmitKeys.insert(draftKey)
        defer { inFlightSubmitKeys.remove(draftKey) }

        let composedPrompt: String = {
            guard !attachments.isEmpty else { return rawText }
            let refs = attachments.map { item -> String in
                let escaped = item.referencePath.contains(" ") ? "\"\(item.referencePath)\"" : item.referencePath
                return "@\(escaped)"
            }.joined(separator: " ")
            return rawText.isEmpty ? refs : "\(refs)\n\(rawText)"
        }()

        if isDraftNewSession || activeScope == nil {
            guard let hostId = fleet.selectedHostId ?? fleet.hosts.first?.hostId else {
                showToast(OrbitL10n.tr("Connect or pair a host first"))
                return
            }
            let cwd = draftCwd.isEmpty ? "~" : draftCwd
            let provider = draftProvider
            let mode = draftMode
            let createdAgentId: String = await OrbitCoreExecutor.shared.run(lane: .userInteractive) {
                core.createAgentFull(
                    hostId: hostId,
                    cwd: cwd,
                    extraDirs: [],
                    provider: provider,
                    acpAgentId: nil,
                    model: nil,
                    effort: nil,
                    mode: mode,
                    initialPrompt: composedPrompt,
                    initialDisplayPrompt: rawText.isEmpty ? nil : rawText,
                    initialBadges: [],
                    worktreeBranch: nil
                )
            }
            guard !createdAgentId.isEmpty else {
                showToast(OrbitL10n.tr("Failed to start new session"))
                return
            }
            composer.clearDraft(forKey: draftKey, core: core)
            attachmentsByDraftKey.removeValue(forKey: draftKey)
            if composer.activeDraftKey == draftKey {
                selectSession(hostId: hostId, agentId: createdAgentId)
            }
            await fleet.refreshSidebar(core: core)
            return
        }

        guard let scope = activeScope else { return }
        let behavior = composer.effectiveDeliveryMode.ffiBehavior

        do {
            try await OrbitCoreExecutor.shared.runThrowing(lane: .userInteractive) {
                try core.sendPromptWithBehavior(
                    req: FfiSendPromptWithBehaviorRequest(
                        hostId: scope.hostId,
                        agentId: scope.agentId,
                        prompt: composedPrompt,
                        displayPrompt: rawText.isEmpty ? nil : rawText,
                        badges: [],
                        behavior: behavior,
                        messageId: UUID().uuidString
                    )
                )
            }
            // Clear only the submitted draftKey post-await so switching sessions mid-send
            // never wipes the newly focused session's draft.
            composer.clearDraft(forKey: draftKey, core: core)
            attachmentsByDraftKey.removeValue(forKey: draftKey)
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription)
        }
    }

    public func stopActiveAgent() {
        guard let core = session?.core, let scope = activeScope else { return }
        Task {
            await OrbitCoreExecutor.shared.run(lane: .userInteractive) {
                core.interruptAgent(hostId: scope.hostId, agentId: scope.agentId)
            }
        }
    }

    public func resolvePermission(requestId: String, decision: String) {
        guard let core = session?.core, let scope = activeScope else { return }
        Task { @MainActor [weak self] in
            await OrbitCoreExecutor.shared.run(lane: .userInteractive) {
                core.resolvePermission(
                    hostId: scope.hostId,
                    agentId: scope.agentId,
                    permissionRequestId: requestId,
                    decision: decision
                )
            }
            guard let self, self.session != nil else { return }
            if let store = self.stagePool.existingStore(for: scope) {
                await store.refreshDelta(core: core)
                if self.activeScope == scope {
                    self.composer.isAwaitingDecision = self.isActiveAgentAwaitingDecision
                }
            }
        }
    }

    public func loadOlderTurnsForActiveStage() {
        guard let core = session?.core, let scope = activeScope else { return }
        let store = stagePool.store(for: scope)
        Task { @MainActor in
            await store.loadOlderTurns(core: core)
        }
    }

    // MARK: - Inspector Helpers (Phase 2 On-Demand Right Panel)

    public func openInspectorTab(_ kind: OrbitSidePanelTabKind, title: String? = nil, targetId: String? = nil) {
        guard let scope = activeScope else { return }
        let resolvedTitle = title ?? Self.defaultTitle(for: kind)
        let tabId = targetId.map { "\(kind.rawValue):\($0)" } ?? kind.rawValue
        sidePanel.openTab(
            OrbitSidePanelTab(id: tabId, kind: kind, title: resolvedTitle, targetId: targetId),
            in: scope
        )
        Task { @MainActor [weak self] in
            await self?.refreshActiveInspectorContent()
        }
    }

    public func refreshActiveInspectorContent() async {
        guard let core = session?.core, let hostId = fleet.selectedHostId else { return }
        let cwd = activeCwd
        inspectorRefreshGeneration &+= 1
        let gen = inspectorRefreshGeneration

        let review = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.gitReview(hostId: hostId, cwd: cwd, path: nil)
        }
        guard inspectorRefreshGeneration == gen, fleet.selectedHostId == hostId else { return }
        activeGitReview = review

        let files = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.workspaceFiles(hostId: hostId, cwd: cwd)
        }
        guard inspectorRefreshGeneration == gen, fleet.selectedHostId == hostId else { return }
        activeWorkspaceFiles = files

        if let tab = sidePanel.activeTab, tab.kind == .fileViewer, let path = tab.targetId {
            await loadFilePreview(path: path)
        }
    }

    public func loadFilePreview(path: String) async {
        guard let core = session?.core, let hostId = fleet.selectedHostId else { return }
        let cwd = activeCwd
        filePreviewGeneration &+= 1
        let gen = filePreviewGeneration
        activeFilePreviewPath = path
        let loaded: FfiWorkspaceFile? = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            try? core.readWorkspaceFile(hostId: hostId, cwd: cwd, path: path)
        }
        guard filePreviewGeneration == gen,
              fleet.selectedHostId == hostId,
              activeFilePreviewPath == path else {
            return
        }
        activeFilePreview = loaded
    }

    public var autocompleteAgentHandles: [(handle: String, title: String, hostName: String)] {
        guard let sidebar = fleet.sidebar else { return [] }
        let hostNamesById = Dictionary(uniqueKeysWithValues: fleet.hosts.map { ($0.hostId, $0.displayName) })
        var seen: Set<String> = []
        var result: [(handle: String, title: String, hostName: String)] = []
        func collect(_ items: [FfiSidebarConversation]) {
            for item in items {
                let candidate = (item.agent.handle?.isEmpty == false ? item.agent.handle : nil) ?? item.agent.agentId
                guard seen.insert("\(item.hostId):\(candidate)").inserted else { continue }
                let hostName = hostNamesById[item.hostId] ?? item.hostId
                result.append((candidate, item.agent.title, hostName))
            }
        }
        collect(sidebar.needsAttention)
        collect(sidebar.pinnedConversations)
        for project in sidebar.projects {
            collect(project.conversations)
            for workspace in project.workspaces {
                collect(workspace.conversations)
            }
            collect(project.unclassifiedConversations)
        }
        return result
    }

    /// Strict external-scheme allowlist for direct media previewing: only `http`/`https` may skip
    /// Rust's `core.resolveMediaUrl` workspace confinement (never allow untrusted `file://` URLs!).
    public static func isAllowedDirectRemoteMediaURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else {
            return nil
        }
        return url
    }

    public func openMediaPreview(pathOrUrl: String, alt: String, mediaKind: String) {
        let trimmed = pathOrUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        // Reject raw `file://` URLs emitted in model markdown (must resolve via workspace-confined
        // `core.resolveMediaUrl`, never bypassing host path sandboxing).
        if trimmed.lowercased().hasPrefix("file://") {
            showToast(OrbitL10n.tr("Blocked direct file:// media URL; use workspace-relative path"))
            return
        }

        // Direct remote HTTP(S) URLs can preview directly; all workspace/host paths resolve
        // through Orbit's workspace-confined loopback HTTP `206` Range media server off the main thread.
        if let direct = Self.isAllowedDirectRemoteMediaURL(trimmed) {
            let modality = OrbitMacMediaModality.classify(mediaKind: mediaKind, mimeType: "", pathOrUrl: trimmed)
            let title = alt.isEmpty ? (direct.lastPathComponent.isEmpty ? trimmed : direct.lastPathComponent) : alt
            onPresentMediaPreview?(
                OrbitMacMediaPreviewItem(
                    sourcePathOrUrl: trimmed,
                    resolvedURL: direct,
                    displayTitle: title,
                    modality: modality,
                    mimeType: "",
                    hostId: fleet.selectedHostId,
                    cwd: activeCwd
                )
            )
            return
        }

        guard let core = session?.core,
              let hostId = fleet.selectedHostId ?? fleet.hosts.first?.hostId else {
            showToast(OrbitL10n.tr("Connect a host to preview remote media"))
            return
        }
        let cwd = activeCwd
        Task { @MainActor [weak self] in
            do {
                let resolved: FfiMediaUrl = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInteractive) {
                    try core.resolveMediaUrl(hostId: hostId, cwd: cwd, path: trimmed)
                }
                guard let self, let url = URL(string: resolved.url) else { return }
                let modality = OrbitMacMediaModality.classify(
                    mediaKind: resolved.modality.isEmpty ? mediaKind : resolved.modality,
                    mimeType: resolved.mimeType,
                    pathOrUrl: resolved.filename.isEmpty ? trimmed : resolved.filename
                )
                let title = !alt.isEmpty ? alt : (!resolved.filename.isEmpty ? resolved.filename : (trimmed as NSString).lastPathComponent)
                self.onPresentMediaPreview?(
                    OrbitMacMediaPreviewItem(
                        sourcePathOrUrl: trimmed,
                        resolvedURL: url,
                        displayTitle: title,
                        modality: modality,
                        mimeType: resolved.mimeType,
                        hostId: hostId,
                        cwd: cwd
                    )
                )
            } catch {
                self?.lastActionError = error.localizedDescription
                self?.showToast(error.localizedDescription)
            }
        }
    }

    public func saveMediaItem(_ item: OrbitMacMediaPreviewItem, to destinationURL: URL) {
        let desktop = session?.desktop
        Task { @MainActor [weak self] in
            do {
                if let desktop, let hostId = item.hostId, let cwd = item.cwd,
                   !item.sourcePathOrUrl.hasPrefix("http://"),
                   !item.sourcePathOrUrl.hasPrefix("https://") {
                    _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                        try desktop.saveMediaFile(
                            hostId: hostId,
                            cwd: cwd,
                            path: item.sourcePathOrUrl,
                            destinationPath: destinationURL.path
                        )
                    }
                } else if item.resolvedURL.isFileURL {
                    try await Task.detached(priority: .utility) {
                        let data = try Data(contentsOf: item.resolvedURL)
                        try data.write(to: destinationURL, options: .atomic)
                    }.value
                } else {
                    let maxBytes = 100 * 1024 * 1024
                    let (data, response) = try await URLSession.shared.data(from: item.resolvedURL)
                    if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                        throw NSError(
                            domain: "OrbitMediaSave",
                            code: http.statusCode,
                            userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"]
                        )
                    }
                    guard data.count <= maxBytes else {
                        throw NSError(
                            domain: "OrbitMediaSave",
                            code: 413,
                            userInfo: [NSLocalizedDescriptionKey: "Media file exceeds 100 MB safety limit"]
                        )
                    }
                    try await Task.detached(priority: .utility) {
                        try data.write(to: destinationURL, options: .atomic)
                    }.value
                }
                self?.showToast("\(OrbitL10n.tr("Saved")) \(destinationURL.lastPathComponent)")
            } catch {
                self?.lastActionError = error.localizedDescription
                self?.showToast(error.localizedDescription)
            }
        }
    }

    public func runRemoteFirstFleetUpgradePreflight(targetVersion: String? = nil) async {
        guard let core = session?.core else {
            showToast(OrbitL10n.tr("Orbit Core is not ready yet"))
            return
        }
        let errors = await updater.runRemoteFirstFleetUpgradePreflight(
            core: core,
            hosts: fleet.hosts,
            targetVersion: targetVersion
        )
        if errors.isEmpty {
            showToast(OrbitL10n.tr("Remote fleet daemons are ready for desktop update"))
        } else {
            showToast(errors.joined(separator: " · "))
        }
    }

    public func clearFilePreview() {
        filePreviewGeneration &+= 1
        activeFilePreview = nil
        activeFilePreviewPath = nil
    }

    public func showToast(_ message: String) {
        toastBanner = message
        toastClearTask?.cancel()
        toastClearTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: 3_000_000_000)
            } catch {
                return
            }
            if self?.toastBanner == message {
                self?.toastBanner = nil
            }
        }
    }

    public func handleDeepLink(_ url: URL) {
        guard bootState == .ready else {
            pendingDeepLinkURL = url
            return
        }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }
        if components.host == "session" {
            let queryItems = components.queryItems ?? []
            if let hostId = queryItems.first(where: { $0.name == "host_id" })?.value,
               let agentId = queryItems.first(where: { $0.name == "agent_id" })?.value,
               !hostId.isEmpty, !agentId.isEmpty {
                selectSession(hostId: hostId, agentId: agentId)
            }
        }
    }

    // MARK: - Serialized Coalescing Event Drain (Zero 32ms Task Storm!)

    private func enqueueInvalidationBatch(_ batch: OrbitCoreInvalidationBatch) {
        guard session != nil else { return }
        if let fleetRev = batch.fleetRevision {
            pendingInvalidationBatch.fleetRevision = max(pendingInvalidationBatch.fleetRevision ?? 0, fleetRev)
        }
        if let prefsRev = batch.uiPreferencesRevision {
            pendingInvalidationBatch.uiPreferencesRevision = max(pendingInvalidationBatch.uiPreferencesRevision ?? 0, prefsRev)
        }
        for (k, v) in batch.hosts {
            pendingInvalidationBatch.hosts[k] = max(pendingInvalidationBatch.hosts[k] ?? 0, v)
        }
        for (k, v) in batch.timelines {
            pendingInvalidationBatch.timelines[k] = max(pendingInvalidationBatch.timelines[k] ?? 0, v)
        }
        for (k, v) in batch.gitWorkspaces {
            pendingInvalidationBatch.gitWorkspaces[k] = max(pendingInvalidationBatch.gitWorkspaces[k] ?? 0, v)
        }
        for (k, v) in batch.terminals {
            pendingInvalidationBatch.terminals[k] = max(pendingInvalidationBatch.terminals[k] ?? 0, v)
        }
        for (k, v) in batch.composerDrafts {
            pendingInvalidationBatch.composerDrafts[k] = max(pendingInvalidationBatch.composerDrafts[k] ?? 0, v)
        }

        guard invalidationDrainTask == nil else { return }
        invalidationDrainTask = Task { @MainActor [weak self] in
            await self?.drainPendingInvalidationsLoop()
        }
    }

    private func drainPendingInvalidationsLoop() async {
        defer { invalidationDrainTask = nil }
        while !Task.isCancelled, let core = session?.core, !pendingInvalidationBatch.isEmpty {
            let batch = pendingInvalidationBatch
            pendingInvalidationBatch = OrbitCoreInvalidationBatch()

            await fleet.applyInvalidation(batch, core: core)
            guard !Task.isCancelled, session != nil else { return }

            await stagePool.applyInvalidation(batch, core: core)
            guard !Task.isCancelled, session != nil else { return }

            composer.isAwaitingDecision = isActiveAgentAwaitingDecision
            dispatchNewApprovalNotificationsIfNeeded()

            if sidePanel.isOpen,
               let activeHostId = fleet.selectedHostId,
               batch.gitWorkspaces.keys.contains(where: { key in
                   key.hostId == activeHostId
                       && OrbitPathLogic.areCanonicalPathsEqual(key.cwd, activeCwd)
               }) {
                await refreshActiveInspectorContent()
            }
        }
    }

    private func autoSelectInitialSessionIfNeeded() {
        guard activeScope == nil, !isDraftNewSession else { return }
        if let firstAttention = fleet.sidebar?.needsAttention.first {
            selectSession(hostId: firstAttention.hostId, agentId: firstAttention.agent.agentId)
            return
        }
        if let firstPinned = fleet.sidebar?.pinnedConversations.first {
            selectSession(hostId: firstPinned.hostId, agentId: firstPinned.agent.agentId)
            return
        }
        if let firstProject = fleet.sidebar?.projects.first,
           let firstConv = firstProject.conversations.first ?? firstProject.workspaces.first?.conversations.first {
            selectSession(hostId: firstConv.hostId, agentId: firstConv.agent.agentId)
            return
        }
        if let firstHost = fleet.hosts.first {
            startNewSessionDraft(hostId: firstHost.hostId, cwd: "~")
        }
    }

    private static func defaultTitle(for kind: OrbitSidePanelTabKind) -> String {
        switch kind {
        case .review: return OrbitL10n.tr("Review")
        case .files: return OrbitL10n.tr("Files")
        case .fileViewer: return OrbitL10n.tr("File")
        case .terminal: return OrbitL10n.tr("Terminal")
        case .subagent: return OrbitL10n.tr("Subagent")
        case .peerSplit: return OrbitL10n.tr("Peer")
        case .sideQuestion: return OrbitL10n.tr("Side Q&A")
        case .board: return OrbitL10n.tr("Board")
        case .scripts: return OrbitL10n.tr("Scripts")
        case .artifacts: return OrbitL10n.tr("Artifacts")
        case .browser: return OrbitL10n.tr("Browser")
        case .overview: return OrbitL10n.tr("Overview")
        }
    }

    public static func resolveOrbitHomeDirectory() -> URL {
        if let override = ProcessInfo.processInfo.environment["ORBIT_HOME"],
           !override.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".orbit", isDirectory: true)
    }
}
