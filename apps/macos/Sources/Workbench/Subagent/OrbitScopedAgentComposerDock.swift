import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Shared Subagent & Peer Crew Models

struct OrbitSubagentCrewEntry: Identifiable, Equatable {
    let id: String
    let hostId: String
    let managedAgentId: String?
    let providerSubagentId: String?
    let parentAgentId: String?
    let parentHostId: String?
    let title: String
    let subtitle: String?
    let provider: FfiProviderKind?
    let isRunning: Bool
    let isAwaitingPermission: Bool
    let isFailed: Bool
    let isCanceled: Bool
    let avatarSlug: String?
    let worktreeBranch: String?

    var avatarSeed: String {
        if let managed = managedAgentId, !managed.isEmpty { return managed }
        if let providerSub = providerSubagentId, !providerSub.isEmpty { return providerSub }
        return id
    }

    var avatarStatus: OrbitSubagentAvatarStatus {
        if isAwaitingPermission { return .awaitingPermission }
        if isRunning { return .running }
        if isFailed { return .failed }
        if isCanceled { return .canceled }
        return .completed
    }
}

func orbitPeerAvatarStatus(for card: FfiAgentCard?) -> OrbitSubagentAvatarStatus {
    guard let card else { return .idle }
    if card.isAwaitingPermission { return .awaitingPermission }
    if card.isForegroundRunning || card.isRunning { return .running }
    let lower = card.statusLabel.lowercased()
    if lower.contains("err") || lower.contains("fail") { return .failed }
    if lower.contains("cancel") || lower.contains("stop") { return .canceled }
    return .idle
}

// MARK: - Unified Scope-Isolated Agent Composer Dock (100% Main Stage Composer Parity for Subagent & PeerSplit)

struct OrbitScopedAgentComposerDock: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let scope: OrbitSessionScopeKey
    let isBusy: Bool
    let palette: OrbitPalette

    @State private var draftStore: OrbitMacScopedComposerDraftStore
    @State private var stagedAttachments: [OrbitMacComposerAttachment] = []
    @State private var inFlightStagingCount: Int = 0
    @State private var isEditorFocused: Bool = false
    @State private var isDropTargeted: Bool = false
    @State private var localFocusNonce: Int = 0
    @State private var cursorRequest: OrbitComposerCursorRequest? = nil
    @State private var autocompleteState = OrbitMacComposerAutocompleteState()
    @State private var lastEscapeTapUptime: TimeInterval = 0
    @State private var lastShelfScopeKey: String = ""

    init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        scope: OrbitSessionScopeKey,
        isBusy: Bool,
        palette: OrbitPalette
    ) {
        self.store = store
        self.preferences = preferences
        self.scope = scope
        self.isBusy = isBusy
        self.palette = palette
        self._draftStore = State(initialValue: OrbitMacScopedComposerDraftStore(scopeKey: scope.storageKey))
    }

    private var isStagingAttachment: Bool {
        inFlightStagingCount > 0
    }

    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "heic", "tiff", "bmp", "svg",
    ]

    var body: some View {
        let scopedStageStore = store.stagePool.existingStore(for: scope)
        let scopedAgent: FfiAgentCard? = {
            if let stageCard = scopedStageStore?.agentCard, stageCard.agentId == scope.agentId {
                return stageCard
            }
            return store.fleet.hostDetailsById[scope.hostId]?.agents
                .first(where: { $0.agentId == scope.agentId })
        }()
        let isForegroundRunning = scopedAgent?.isForegroundRunning ?? isBusy
        let isAwaitingPermission = scopedAgent?.isAwaitingPermission ?? false
        let isTurnBusy = isForegroundRunning || isAwaitingPermission
        let activeTurnBehavior: OrbitActiveTurnSendBehavior =
            store.composer.effectiveDeliveryMode == .steer ? .steer : .queue
        let activeMode = OrbitMacComposerLogic.normalizePermissionMode(scopedAgent?.mode ?? .default)
        let effectiveProvider = scopedAgent?.provider ?? .claudeCode
        let queuedPrompts = scopedAgent?.queuedPrompts ?? []
        let hasPayload = draftStore.hasNonWhitespaceText || !stagedAttachments.isEmpty
        let isSameShelfScope = (scope.storageKey == lastShelfScopeKey)
        let placeholderText = OrbitMacComposerLogic.resolveDynamicPlaceholder(
            slashDirectiveRaw: nil,
            isPersonalAgentSession: false,
            isForegroundRunning: isForegroundRunning,
            isAwaitingPermission: isAwaitingPermission,
            activeTurnSendBehavior: activeTurnBehavior,
            hasCurrentAgent: scopedAgent != nil,
            isDraft: false,
            sendOnEnter: preferences.sendOnEnter
        )

        let actionState = OrbitMacComposerLogic.resolveActionButtonState(
            hasPayload: hasPayload,
            isForegroundRunning: isForegroundRunning,
            isAwaitingPermission: isAwaitingPermission,
            isPersonalAgentSession: false,
            isSubmitting: false,
            activeTurnSendBehavior: activeTurnBehavior,
            sendOnEnter: preferences.sendOnEnter,
            voiceEnabled: false,
            voiceRecording: false,
            voiceTranscribing: false
        )

        OrbitMacComposerPillShell(
            isEditorFocused: isEditorFocused,
            isPlanTint: false,
            isDropTargeted: $isDropTargeted,
            dropTypes: [.fileURL, .png, .tiff, .image],
            onDropProviders: { providers in
                handleDropProviders(providers)
            }
        ) {
            OrbitMacComposerAutocompleteAwareShelves(autocompleteState: autocompleteState) {
                VStack(alignment: .leading, spacing: 0) {
                    if let stageStore = scopedStageStore {
                        OrbitMacComposerPlanShelfView(
                            store: store,
                            preferences: preferences,
                            stageStore: stageStore,
                            bottomSpacing: 8
                        )
                        .id(stageStore.scope.storageKey)
                    }

                    if !scope.hostId.isEmpty, !scope.agentId.isEmpty {
                        OrbitMacComposerGoalShelfView(
                            store: store,
                            preferences: preferences,
                            hostId: scope.hostId,
                            agentId: scope.agentId,
                            bottomSpacing: 8
                        )
                        .id("goal::\(scope.storageKey)")
                    }

                    if let stageStore = scopedStageStore, !scope.hostId.isEmpty, !scope.agentId.isEmpty {
                        OrbitMacComposerLiveWorkBarView(
                            store: store,
                            preferences: preferences,
                            stageStore: stageStore,
                            hostId: scope.hostId,
                            agentId: scope.agentId,
                            bottomSpacing: 8,
                            supportsStageOverview: false
                        )
                        .id("live-work::\(scope.storageKey)")
                    }

                    if !queuedPrompts.isEmpty {
                        OrbitMacComposerQueueStripView(
                            store: store,
                            preferences: preferences,
                            hostId: scope.hostId,
                            agentId: scope.agentId,
                            queuedPrompts: queuedPrompts,
                            animateEntrance: isSameShelfScope,
                            onEditQueuedPrompt: { item in
                                store.editQueuedPrompt(
                                    hostId: scope.hostId,
                                    agentId: scope.agentId,
                                    item: item
                                ) { restoredText, _ in
                                    let existing = draftStore.text.trimmingCharacters(in: .whitespacesAndNewlines)
                                    if !restoredText.isEmpty {
                                        draftStore.text = existing.isEmpty
                                            ? restoredText
                                            : "\(restoredText)\n\n\(draftStore.text)"
                                    }
                                    localFocusNonce &+= 1
                                }
                            }
                        )
                        .padding(.bottom, 8)
                        .id(scope.storageKey)
                    }
                }
            }
        } contextTray: {
            if !stagedAttachments.isEmpty || isStagingAttachment {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(stagedAttachments) { item in
                            HStack(spacing: 5) {
                                Image(systemName: item.isImage ? "photo" : "doc")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(palette.fgMuted)
                                Text(item.displayName)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(palette.fgPrimary)
                                    .lineLimit(1)
                                    .frame(maxWidth: 160, alignment: .leading)
                                Button {
                                    stagedAttachments.removeAll { $0.id == item.id }
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(palette.fgMuted)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .strokeBorder(palette.hairline, lineWidth: 0.5)
                            )
                        }

                        if isStagingAttachment {
                            HStack(spacing: 4) {
                                OrbitMacActivitySpinner(.inline)
                                Text(OrbitL10n.tr("Staging…"))
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.fgMuted)
                            }
                            .padding(.horizontal, 6)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 2)
            }
        } editorRow: {
            OrbitMacScopedComposerEditorHost(
                draftStore: draftStore,
                placeholderText: placeholderText,
                readingFontSize: preferences.density.readingFontSize,
                contentFontFamily: preferences.fontFamilies.contentFontFamily,
                sendOnEnter: preferences.sendOnEnter,
                focusNonce: localFocusNonce,
                cursorRequest: cursorRequest,
                onTextEdited: {
                    draftStore.clearHistoryNavigation()
                    autocompleteState.clearDismissal()
                },
                onClearDismissal: {
                    autocompleteState.clearDismissal()
                },
                onActiveTokenChanged: { nextToken in
                    handleActiveTokenChanged(nextToken)
                },
                onEnterAction: { flags in
                    handleEnterKey(
                        flags: flags,
                        isTurnBusy: isTurnBusy,
                        activeTurnBehavior: activeTurnBehavior,
                        isAwaitingPermission: isAwaitingPermission
                    )
                },
                onNavigationKey: handleAutocompleteNavigationKey,
                onCyclePermissionMode: {
                    let nextMode = OrbitMacComposerLogic.nextCycledPermissionMode(after: activeMode)
                    store.selectComposerMode(nextMode, targetScope: scope)
                    store.showToast(
                        OrbitL10n.fmt("Permissions: %@", OrbitMacComposerLogic.permissionModeLabel(nextMode)),
                        style: .info,
                        durationSeconds: 1.8
                    )
                    return true
                },
                onEscapeKey: {
                    handleEscapeKey(isBusy: isForegroundRunning)
                },
                onHistoryNavigate: handleHistoryNavigate,
                onDropFiles: { urls in
                    stageLocalFileURLs(urls)
                },
                onDragTargetedChanged: { targeted in
                    if isDropTargeted != targeted {
                        isDropTargeted = targeted
                    }
                },
                onPasteImage: { pngData, filename in
                    stageBytesToHost(data: pngData, filename: filename, isImage: true)
                },
                onPasteTiffImage: { tiffData, filename in
                    if let rep = NSBitmapImageRep(data: tiffData),
                       let pngData = rep.representation(using: .png, properties: [:]) {
                        stageBytesToHost(data: pngData, filename: filename, isImage: true)
                    }
                },
                onFocusChanged: { focused in
                    if isEditorFocused != focused {
                        isEditorFocused = focused
                    }
                }
            )
        } recordingStrip: {
            EmptyView()
        } toolbarLeft: {
            Menu {
                Section {
                    Button {
                        pickFilesToAttach()
                    } label: {
                        Label(OrbitL10n.tr("Attach File or Image…"), systemImage: "paperclip")
                    }
                    Button {
                        insertAtTrigger()
                    } label: {
                        Label(OrbitL10n.tr("Mention File or Agent (@)"), systemImage: "at")
                    }
                }
                Section {
                    Button {
                        pasteClipboardImage()
                    } label: {
                        Label(OrbitL10n.tr("Paste Clipboard Image"), systemImage: "photo.on.rectangle")
                    }
                }
            } label: {
                OrbitMacComposerAttachIconLabel()
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(isStagingAttachment)
            .help(OrbitL10n.tr("Attach files or clipboard image"))

            HStack(spacing: 2) {
                OrbitMacUnifiedModelEffortButton(
                    store: store,
                    preferences: preferences,
                    explicitScope: scope
                )
                .layoutPriority(-1)

                OrbitMacContextOccupancyRingButton(
                    store: store,
                    hostId: scope.hostId,
                    agentId: scope.agentId,
                    model: scopedAgent?.model,
                    latestSeq: scopedAgent?.latestSeq ?? 0,
                    isForegroundRunning: isForegroundRunning
                )
                .fixedSize()
            }
        } toolbarRight: {
            OrbitMacComposerPermissionModeMenu(
                activeMode: activeMode,
                effectiveProvider: effectiveProvider,
                onSelectMode: { mode in
                    store.selectComposerMode(mode, targetScope: scope)
                }
            )

            OrbitMacComposerActionCircleButton(
                state: actionState,
                isVoiceRecording: false,
                onAction: {
                    handleActionCircleTap(actionState)
                }
            )
        } autocompleteOverlay: {
            OrbitMacComposerAutocompleteFloatingOverlay(
                store: store,
                state: autocompleteState,
                preferences: preferences,
                onSelect: { item, token in
                    acceptCompletion(item, replacing: token)
                }
            )
        }
        .onChange(of: scope.storageKey, initial: true) { _, nextKey in
            lastShelfScopeKey = nextKey
            draftStore.switchScope(to: nextKey)
            autocompleteState.reset()
            stagedAttachments.removeAll()
            inFlightStagingCount = 0
            isDropTargeted = false
            lastEscapeTapUptime = 0
        }
    }

    // MARK: - Keyboard, Autocomplete & Submission Handlers

    private func requestCursorMove(to offset: Int) {
        let nextNonce = (cursorRequest?.nonce ?? 0) &+ 1
        cursorRequest = OrbitComposerCursorRequest(nonce: nextNonce, offset: offset)
    }

    private func insertAtTrigger() {
        let current = draftStore.text
        let prefix = (current.isEmpty || current.hasSuffix(" ") || current.hasSuffix("\n")) ? "@" : " @"
        let updated = current + prefix
        draftStore.text = updated
        requestCursorMove(to: (updated as NSString).length)
        localFocusNonce &+= 1
    }

    private func handleActiveTokenChanged(_ nextToken: OrbitComposerActiveToken?) {
        // Scoped Subagent/Peer composers support `@` mentions (files, agents, symbols).
        let effectiveToken = (nextToken?.trigger == .at) ? nextToken : nil
        let tokenChanged = autocompleteState.activeToken != effectiveToken
        autocompleteState.setActiveToken(effectiveToken)
        guard let effectiveToken else { return }
        if !tokenChanged && !autocompleteState.items.isEmpty {
            return
        }
        let scopedCwd = store.resolvedConversationCwd(hostId: scope.hostId, agentId: scope.agentId)
        store.requestWorkspaceFiles(hostId: scope.hostId, cwd: scopedCwd)
        let scopedFiles = store.workspaceFiles(hostId: scope.hostId, cwd: scopedCwd)
        let filesVersion = Self.filesSignature(scopedFiles)
        autocompleteState.recomputeItems(
            for: effectiveToken,
            slashCommands: [],
            slashCommandsVersion: 0,
            workspaceFiles: scopedFiles,
            workspaceFilesVersion: filesVersion,
            sidebarSnapshotVersion: store.fleet.sidebarSnapshotVersion,
            agentHandlesProvider: { store.autocompleteAgentHandles },
            isDraftSession: false,
            richContext: nil
        )
    }

    private static func filesSignature(_ files: [String]) -> UInt64 {
        var hasher = Hasher()
        hasher.combine(files.count)
        hasher.combine(files.first)
        hasher.combine(files.last)
        return UInt64(bitPattern: Int64(hasher.finalize()))
    }

    private func handleAutocompleteNavigationKey(_ keyCode: UInt16) -> Bool {
        guard let token = autocompleteState.activeToken, !autocompleteState.items.isEmpty else {
            return false
        }
        switch keyCode {
        case 126: // Up Arrow
            autocompleteState.moveSelection(delta: -1)
            return true
        case 125: // Down Arrow
            autocompleteState.moveSelection(delta: 1)
            return true
        case 48, 36, 76: // Tab or Return
            let idx = autocompleteState.clampedSelectedIndex
            acceptCompletion(autocompleteState.items[idx], replacing: token)
            return true
        case 53: // Escape
            autocompleteState.dismissCurrent()
            return true
        default:
            return false
        }
    }

    private func acceptCompletion(_ item: OrbitComposerCompletionItem, replacing token: OrbitComposerActiveToken) {
        let applied = OrbitComposerCompletionParser.apply(
            item: item,
            replacing: token,
            in: draftStore.text
        )
        draftStore.text = applied.text
        requestCursorMove(to: applied.cursorUtf16Offset)
        if !item.keepsMenuOpenOnSelect {
            autocompleteState.reset()
        }
    }

    private func handleEnterKey(
        flags: NSEvent.ModifierFlags,
        isTurnBusy: Bool,
        activeTurnBehavior: OrbitActiveTurnSendBehavior,
        isAwaitingPermission: Bool
    ) -> Bool {
        let action = OrbitMacComposerLogic.resolveEnterAction(
            isReturnKey: true,
            metaKey: flags.contains(.command),
            ctrlKey: flags.contains(.control),
            shiftKey: flags.contains(.shift),
            altKey: flags.contains(.option),
            sendOnEnter: preferences.sendOnEnter,
            isTurnBusy: isTurnBusy,
            activeTurnSendBehavior: activeTurnBehavior,
            isAwaitingPermission: isAwaitingPermission
        )
        guard action.submit else { return false }
        let steerOverride: Bool? = (isTurnBusy && !isAwaitingPermission) ? action.steerImmediately : nil
        submitMessage(steerOverride: steerOverride)
        return true
    }

    private func handleActionCircleTap(_ state: OrbitMacComposerLogic.ComposerActionButtonState) {
        switch state.kind {
        case .stop, .paProcessing:
            interruptScopedAgent()
        case .send:
            submitMessage(steerOverride: nil)
        case .queue:
            let flags = NSEvent.modifierFlags
            let altFlip = preferences.sendOnEnter
                ? flags.contains(.command)
                : (flags.contains(.command) && flags.contains(.shift))
            submitMessage(steerOverride: altFlip ? true : false)
        case .steer:
            let flags = NSEvent.modifierFlags
            let altFlip = preferences.sendOnEnter
                ? flags.contains(.command)
                : (flags.contains(.command) && flags.contains(.shift))
            submitMessage(steerOverride: altFlip ? false : true)
        case .voice:
            break
        }
    }

    private func handleEscapeKey(isBusy: Bool) -> Bool {
        guard isBusy, !autocompleteState.isVisible else {
            lastEscapeTapUptime = 0
            return false
        }
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastEscapeTapUptime < 0.42 {
            lastEscapeTapUptime = 0
            interruptScopedAgent()
            return true
        }
        lastEscapeTapUptime = now
        return true
    }

    private func handleHistoryNavigate(_ delta: Int) -> Bool {
        guard !autocompleteState.isVisible else { return false }
        guard let nextText = draftStore.navigateHistory(delta: delta) else { return false }
        requestCursorMove(to: (nextText as NSString).length)
        return true
    }

    private func submitMessage(steerOverride: Bool?) {
        let trimmed = draftStore.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !stagedAttachments.isEmpty else { return }

        let attachmentsSnapshot = stagedAttachments
        stagedAttachments = []
        autocompleteState.reset()
        draftStore.recordSubmittedPrompt(trimmed)

        let prefixLines = attachmentsSnapshot.map { att -> String in
            OrbitMacFilesExplorerTreeLogic.formatQuotedFileMention(att.referencePath)
        }
        let composedPrompt: String = {
            if prefixLines.isEmpty { return trimmed }
            let joinedRefs = prefixLines.joined(separator: " ")
            return trimmed.isEmpty ? joinedRefs : "\(joinedRefs)\n\n\(trimmed)"
        }()

        Task { @MainActor in
            await store.sendDirectMessage(to: scope, prompt: composedPrompt, steerOverride: steerOverride)
        }
    }

    private func interruptScopedAgent() {
        guard let core = store.session?.core else { return }
        let targetScope = scope
        Task {
            await OrbitCoreExecutor.shared.run(lane: .userInteractive) {
                core.interruptAgent(hostId: targetScope.hostId, agentId: targetScope.agentId)
            }
        }
    }

    // MARK: - Attachment Staging & Drop Providers

    private func handleDropProviders(_ providers: [NSItemProvider]) -> Bool {
        OrbitClipboardAndDropExtractor.extractDroppedItems(
            from: providers,
            allowInlineImages: true,
            onFileURLs: { urls in
                stageLocalFileURLs(urls)
            },
            onPngImage: { pngBytes, filename in
                stageBytesToHost(data: pngBytes, filename: filename, isImage: true)
            }
        )
    }

    private func pickFilesToAttach() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.prompt = OrbitL10n.tr("Attach")
        let expectedScopeKey = scope.storageKey
        let handleSelection: @MainActor (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK,
                  expectedScopeKey == scope.storageKey,
                  !panel.urls.isEmpty else
            {
                return
            }
            stageLocalFileURLs(panel.urls)
        }
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            panel.beginSheetModal(for: window) { response in
                Task { @MainActor in handleSelection(response) }
            }
        } else {
            panel.begin { response in
                Task { @MainActor in handleSelection(response) }
            }
        }
    }

    private func pasteClipboardImage() {
        guard let pngData = OrbitClipboardAndDropExtractor.extractClipboardPngData(),
              !pngData.isEmpty else
        {
            store.showToast(OrbitL10n.tr("No image found on clipboard"), style: .info)
            return
        }
        let filename = "clipboard-\(Int(Date().timeIntervalSince1970)).png"
        stageBytesToHost(data: pngData, filename: filename, isImage: true)
    }

    private func stageLocalFileURLs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let targetHostId = scope.hostId
        let expectedScopeKey = scope.storageKey
        let isLocal = store.isHostLocal(targetHostId)

        for url in urls where url.isFileURL {
            let filename = url.lastPathComponent
            let ext = url.pathExtension.lowercased()
            let isImg = Self.imageExtensions.contains(ext)

            if isLocal {
                stagedAttachments.append(
                    OrbitMacComposerAttachment(
                        displayName: filename,
                        referencePath: url.path,
                        isImage: isImg
                    )
                )
            } else {
                inFlightStagingCount += 1
                Task { @MainActor in
                    defer {
                        if expectedScopeKey == scope.storageKey {
                            inFlightStagingCount = max(0, inFlightStagingCount - 1)
                        }
                    }
                    do {
                        let data = try await Task.detached(priority: .userInitiated) {
                            let values = try url.resourceValues(forKeys: [.fileSizeKey])
                            if let size = values.fileSize, size > OrbitMacComposerParityLogic.maxAttachmentUploadBytes {
                                throw OrbitWorkbenchFileError.operationFailed("Attachment exceeds 50 MB upload limit")
                            }
                            return try Data(contentsOf: url, options: [.mappedIfSafe])
                        }.value
                        guard expectedScopeKey == scope.storageKey else { return }
                        await stageBytesAsync(
                            data: data,
                            filename: filename,
                            isImage: isImg,
                            targetHost: targetHostId,
                            expectedScopeKey: expectedScopeKey
                        )
                    } catch {
                        guard expectedScopeKey == scope.storageKey else { return }
                        store.showToast(error.localizedDescription, style: .error)
                    }
                }
            }
        }
    }

    private func stageBytesToHost(data: Data, filename: String, isImage: Bool) {
        let targetHostId = scope.hostId
        let expectedScopeKey = scope.storageKey
        inFlightStagingCount += 1
        Task { @MainActor in
            defer {
                if expectedScopeKey == scope.storageKey {
                    inFlightStagingCount = max(0, inFlightStagingCount - 1)
                }
            }
            await stageBytesAsync(
                data: data,
                filename: filename,
                isImage: isImage,
                targetHost: targetHostId,
                expectedScopeKey: expectedScopeKey
            )
        }
    }

    private func stageBytesAsync(
        data: Data,
        filename: String,
        isImage: Bool,
        targetHost: String,
        expectedScopeKey: String
    ) async {
        guard let desktop = store.desktopBridge, !targetHost.isEmpty else {
            store.showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return
        }
        guard data.count <= OrbitMacComposerParityLogic.maxAttachmentUploadBytes else {
            store.showToast(OrbitL10n.tr("Attachment exceeds 50 MB upload limit"), style: .warning)
            return
        }
        do {
            let staged: FfiStagedAttachmentInfo = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.stageHostAttachmentBytes(hostId: targetHost, filename: filename, bytes: data)
            }
            guard expectedScopeKey == scope.storageKey else { return }
            stagedAttachments.append(
                OrbitMacComposerAttachment(
                    displayName: filename,
                    referencePath: staged.path,
                    isImage: isImage
                )
            )
        } catch {
            guard expectedScopeKey == scope.storageKey else { return }
            store.showToast(error.localizedDescription, style: .error)
        }
    }
}
