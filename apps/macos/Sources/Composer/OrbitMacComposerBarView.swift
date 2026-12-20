import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Raycast-Inspired Floating Liquid Glass OmniComposer Bar (Zero External Bottom Footer!)

struct OrbitMacComposerBarView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let focusNonce: Int

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isEditorFocused: Bool = false
    @State private var cursorRequest: OrbitComposerCursorRequest?
    @State private var autocompleteState = OrbitMacComposerAutocompleteState()
    @State private var voiceController = OrbitMacVoiceDictationController()
    @State private var localFocusNonce: Int = 0
    @State private var isDropTargeted: Bool = false
    @State private var historyCursor: Int? = nil
    @State private var savedDraftBeforeHistory: String? = nil
    @State private var lastEscapeTapUptime: TimeInterval = 0
    @State private var pendingClipboardUploads: [OrbitComposerPendingClipboardUpload] = []

    var body: some View {
        let activeAgent = store.activeAgent
        let activeScope = store.activeScope
        let composerHostId = store.activeComposerHostId
        let isForegroundRunning = activeAgent?.isForegroundRunning ?? store.activeAgentBusy
        let isAwaitingPermission = store.composer.isAwaitingDecision
        let isTurnBusy = isForegroundRunning || isAwaitingPermission
        let isSubmitting = store.isComposerSubmitting
        let isPersonalAgentSession = store.isActiveSessionPersonalRouter
        let activeDirective = store.activeComposerSlashDirective
        let directivePresentation = activeDirective.map { OrbitMacComposerLogic.directiveChipPresentation(for: $0) }
        let activeTurnBehavior: OrbitActiveTurnSendBehavior =
            isPersonalAgentSession
                ? .queue
                : (store.composer.effectiveDeliveryMode == .steer ? .steer : .queue)

        let richAttachments = store.activeRichAttachments
        let decodedMentions = OrbitComposerInlineMentionRecord.decodeCached(
            from: store.composer.inlineMentionsJson
        )
        let inlineMentionRecords = decodedMentions.records
        let inlineMentionTargets = decodedMentions.targets

        // Observe ONLY `store.composer.hasNonWhitespaceText` (mutates solely on false <-> true
        // transitions!) so 120Hz typing inside `OrbitMacComposerEditorHost` never invalidates this bar.
        let hasNonWhitespaceText = store.composer.hasNonWhitespaceText
        let allowsEmptyDirective = directivePresentation?.allowsEmptySubmission ?? false
        let hasPayload = hasNonWhitespaceText
            || !richAttachments.isEmpty
            || allowsEmptyDirective

        let placeholderText = OrbitMacComposerLogic.resolveDynamicPlaceholder(
            slashDirectiveRaw: activeDirective?.rawValue,
            isPersonalAgentSession: isPersonalAgentSession,
            isForegroundRunning: isForegroundRunning,
            isAwaitingPermission: isAwaitingPermission,
            activeTurnSendBehavior: activeTurnBehavior,
            hasCurrentAgent: activeAgent != nil,
            isDraft: store.isDraftNewSession,
            sendOnEnter: preferences.sendOnEnter
        )
        let actionState = OrbitMacComposerLogic.resolveActionButtonState(
            hasPayload: hasPayload,
            isForegroundRunning: isForegroundRunning,
            isAwaitingPermission: isAwaitingPermission,
            isPersonalAgentSession: isPersonalAgentSession,
            isSubmitting: isSubmitting,
            activeTurnSendBehavior: activeTurnBehavior,
            sendOnEnter: preferences.sendOnEnter,
            voiceEnabled: true,
            voiceRecording: voiceController.isRecording,
            voiceTranscribing: voiceController.isTranscribing
        )

        let activeMode = store.effectiveComposerMode
        let effectiveProvider = activeAgent?.provider ?? store.draftProvider
        let queuedPrompts = activeAgent?.queuedPrompts ?? []
        let activeStageStore = store.activeStageStore
        let hasDockGoalRun: Bool = {
            guard !store.isDraftNewSession, let scope = activeScope else { return false }
            return store.dockGoalForSession(hostId: scope.hostId, agentId: scope.agentId) != nil
        }()
        let hasContextTrayContent = !richAttachments.isEmpty
            || !pendingClipboardUploads.isEmpty
            || !inlineMentionRecords.isEmpty
        let shelfVisibilitySignature = "\(store.isDraftNewSession)|\(activeStageStore != nil)|\(hasDockGoalRun)|\(!queuedPrompts.isEmpty)|\(voiceController.isRecording)"

        VStack(alignment: .leading, spacing: 8) {
            // MARK: Top Shelves Above Floating Liquid Glass Composer Pill (740pt Column)

            if store.isDraftNewSession {
                OrbitMacComposerHeroHeaderView(store: store, preferences: preferences)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            if !store.isDraftNewSession, let stageStore = activeStageStore {
                OrbitMacComposerPlanShelfView(
                    store: store,
                    preferences: preferences,
                    stageStore: stageStore
                )
                .id(stageStore.scope.storageKey)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            if !store.isDraftNewSession, let scope = activeScope, hasDockGoalRun {
                OrbitMacComposerGoalShelfView(
                    store: store,
                    preferences: preferences,
                    hostId: scope.hostId,
                    agentId: scope.agentId
                )
                .id("\(scope.hostId)::\(scope.agentId)")
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            if !store.isDraftNewSession, let scope = activeScope, !queuedPrompts.isEmpty {
                OrbitMacComposerQueueStripView(
                    store: store,
                    preferences: preferences,
                    hostId: scope.hostId,
                    agentId: scope.agentId,
                    queuedPrompts: queuedPrompts
                )
                .id("\(scope.hostId)::\(scope.agentId)")
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            // MARK: Floating Liquid Glass Composer Pill (Zero External Footer Bar!)

            VStack(alignment: .leading, spacing: 0) {
                if hasContextTrayContent {
                    OrbitMacComposerContextTrayView(
                        store: store,
                        hostId: composerHostId,
                        richAttachments: richAttachments,
                        pendingClipboardUploads: pendingClipboardUploads,
                        inlineMentions: inlineMentionRecords,
                        onRemoveRichAttachment: { id in
                            store.removeRichAttachment(id: id)
                        },
                        onRetryRichAttachment: { id in
                            store.retryFailedRichAttachment(id: id)
                        },
                        onRemoveInlineMention: { token in
                            removeInlineMention(token: token)
                        }
                    )
                    .padding(.horizontal, 12)
                    .padding(.top, 10)
                    .padding(.bottom, 2)
                }

                // Inline Directive Chip + Keystroke-Isolated Native CJK-IME-Safe NSTextView Host
                HStack(alignment: .top, spacing: 6) {
                    if let presentation = directivePresentation {
                        OrbitMacDirectiveTokenChip(
                            presentation: presentation,
                            onFocus: {
                                localFocusNonce &+= 1
                            },
                            onClear: {
                                clearActiveDirective()
                            }
                        )
                        .padding(.top, 3)
                    }

                    OrbitMacComposerEditorHost(
                        store: store,
                        placeholderText: placeholderText,
                        readingFontSize: preferences.density.readingFontSize,
                        contentFontFamily: preferences.fontFamilies.contentFontFamily,
                        sendOnEnter: preferences.sendOnEnter,
                        focusNonce: focusNonce &+ localFocusNonce,
                        cursorRequest: cursorRequest,
                        inlineMentionTargets: inlineMentionTargets,
                        onTextEdited: {
                            historyCursor = nil
                            savedDraftBeforeHistory = nil
                            autocompleteState.clearDismissal()
                            pruneOrphanedInlineMentions(in: store.composer.text)
                            store.scheduleComposerDraftPersist()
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
                        onSpaceKey: handleSpaceTokenizeDirective,
                        onCyclePermissionMode: handleCyclePermissionMode,
                        onAtomicMentionEdit: handleAtomicMentionEdit,
                        onBackspaceAtStart: { hasMarkedText in
                            handleBackspaceAtStart(hasMarkedText: hasMarkedText)
                        },
                        onEscapeKey: handleEscapeKey,
                        onHistoryNavigate: handleHistoryNavigate,
                        onDropFiles: { urls in
                            handleFilesDropped(urls)
                        },
                        onDragTargetedChanged: { targeted in
                            if isDropTargeted != targeted {
                                isDropTargeted = targeted
                            }
                        },
                        onPasteImage: { data, filename in
                            let pendingId = enqueuePendingClipboardUpload(data: data, filename: filename)
                            store.stageClipboardImageAttachment(pngData: data, filename: filename) { _ in
                                clearPendingClipboardUpload(id: pendingId)
                            }
                        },
                        onPasteTiffImage: { tiffData, filename in
                            let pendingId = enqueuePendingClipboardUpload(data: tiffData, filename: filename)
                            store.stageClipboardTiffImageAttachment(tiffData: tiffData, filename: filename) { _ in
                                clearPendingClipboardUpload(id: pendingId)
                            }
                        },
                        onLargeTextPasted: { largeText in
                            store.addLargePasteChip(content: largeText)
                            return true
                        },
                        onFocusChanged: { focused in
                            if isEditorFocused != focused {
                                isEditorFocused = focused
                            }
                        }
                    )
                }
                .padding(
                    .horizontal,
                    OrbitMacComposerLogic.editorHorizontalPadding - OrbitMacComposerLogic.editorCaretClearancePadding
                )
                .padding(.top, OrbitMacComposerLogic.editorTopPadding)
                .padding(.bottom, OrbitMacComposerLogic.editorBottomPadding)

                // Live Native Voice Recording Strip (shown strictly while capturing microphone audio)
                if voiceController.isRecording {
                    OrbitMacVoiceRecordingStripView(
                        audioLevel: voiceController.audioLevel,
                        elapsedMs: voiceController.elapsedMs,
                        partialTranscript: voiceController.partialTranscript,
                        onCancel: {
                            voiceController.cancelRecording()
                        }
                    )
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                }

                // Composer Bottom Toolbar (Left: [+] + Model Picker | Right: Permissions/PA + Voice + 6-State Action Circle)
                // Strictly NO Queue/Steer toggle buttons and NO external bottom footer strip!
                HStack(spacing: 6) {
                    HStack(spacing: 4) {
                        Menu {
                            Section {
                                Button {
                                    pickFilesFromDisk()
                                } label: {
                                    Label(OrbitL10n.tr("Attach File…"), systemImage: "paperclip")
                                }
                                Button {
                                    insertTriggerPrefix("@")
                                } label: {
                                    Label(OrbitL10n.tr("Mention File or Agent (@)"), systemImage: "at")
                                }
                                Button {
                                    insertTriggerPrefix("/")
                                } label: {
                                    Label(OrbitL10n.tr("Commands (/)"), systemImage: "command")
                                }
                            }
                            Section {
                                Button {
                                    attachClipboardImageFromMenu()
                                } label: {
                                    Label(OrbitL10n.tr("Paste Clipboard Image"), systemImage: "photo.on.rectangle")
                                }
                                Button {
                                    attachLatestScreenshot()
                                } label: {
                                    Label(OrbitL10n.tr("Attach Latest Screenshot"), systemImage: "camera.viewfinder")
                                }
                                Button {
                                    attachActiveWindowsContext()
                                } label: {
                                    Label(OrbitL10n.tr("Attach Active Windows Context"), systemImage: "macwindow.on.rectangle")
                                }
                            }
                        } label: {
                            OrbitMacComposerAttachIconLabel()
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .help(OrbitL10n.tr("Attach Context (Files, Screenshot, Active Windows)"))

                        // Unified Two-Level Cascading Model + Thinking Effort + Profiles Picker
                        OrbitMacUnifiedModelEffortButton(
                            store: store,
                            preferences: preferences,
                            profiles: mappedDraftProfiles,
                            selectedProfileId: store.composerParity.draftProfileId,
                            onSelectProfile: { option in
                                let nextId = (store.composerParity.draftProfileId == option.id) ? nil : option.id
                                store.selectComposerProfile(nextId)
                            }
                        )
                    }

                    Spacer(minLength: 8)

                    HStack(spacing: 6) {
                        if isPersonalAgentSession {
                            if isForegroundRunning && !voiceController.isRecording && activeScope != nil {
                                OrbitMacPersonalAgentProcessingPill {
                                    store.stopActiveAgent()
                                }
                            }
                        } else {
                            permissionModeMenu(activeMode: activeMode, effectiveProvider: effectiveProvider)
                        }

                        // Secondary Voice / Stop-Speaking button whenever the stationary Action Circle
                        // is occupied by Send/Queue/Steer or while TTS playback is active.
                        if voiceController.isSpeaking {
                            OrbitMacGhostActionButton(cornerRadius: 13, horizontalPadding: 0, minSize: CGSize(width: 26, height: 26)) {
                                voiceController.stopSpeaking()
                            } label: { isHovered in
                                Image(systemName: "speaker.slash.fill")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(isHovered ? palette.fgPrimary : palette.fgMuted)
                            }
                            .help(OrbitL10n.tr("Stop Speech Playback"))
                        } else if actionState.kind != .voice && !voiceController.isRecording {
                            OrbitMacGhostActionButton(cornerRadius: 13, horizontalPadding: 0, minSize: CGSize(width: 26, height: 26)) {
                                startVoiceDictation()
                            } label: { isHovered in
                                Image(systemName: "mic")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(isHovered ? palette.fgPrimary : palette.fgMuted)
                            }
                            .disabled(voiceController.isTranscribing || voiceController.isStartingRecording)
                            .help(OrbitL10n.tr("Voice Dictation"))
                        }

                        // Stationary 6-State Action Circle (Send / Stop / Queue / Steer / Voice / PA Processing)
                        OrbitMacComposerActionCircleButton(
                            state: actionState,
                            isVoiceRecording: voiceController.isRecording,
                            onAction: {
                                handleActionCircleTap(actionState)
                            }
                        )
                    }
                }
                .padding(.horizontal, OrbitMacComposerLogic.bottomBarHorizontalPadding)
                .padding(.vertical, OrbitMacComposerLogic.bottomBarVerticalPadding)
            }
            .orbitLiquidGlassSurface(cornerRadius: 20)
            // Upward-anchored non-activating floating autocomplete overlay: never shifts Plan/Goal/Queue
            // shelves up and down by 280pt as the user types `/` or `@`.
            .overlay(alignment: .top) {
                OrbitMacComposerAutocompleteFloatingOverlay(
                    store: store,
                    state: autocompleteState,
                    preferences: preferences,
                    onSelect: { item, token in
                        acceptCompletion(item, replacing: token)
                    }
                )
            }
            .overlay {
                if !isDropTargeted {
                    let isPlan = directivePresentation?.isPlanTint == true
                    let borderColor: Color = {
                        if isPlan {
                            return palette.link.opacity(isEditorFocused ? 0.68 : 0.42)
                        }
                        if isEditorFocused {
                            return palette.focusRing
                        }
                        return Color.clear
                    }()
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(borderColor, lineWidth: isEditorFocused || isPlan ? 1.0 : 0.5)
                        .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isEditorFocused)
                        .allowsHitTesting(false)
                }
            }
            .overlay {
                if isDropTargeted {
                    ZStack {
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .fill(Color(nsColor: .controlAccentColor).opacity(0.08))
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .strokeBorder(Color(nsColor: .controlAccentColor).opacity(0.8), lineWidth: 1.5)
                        HStack(spacing: 6) {
                            Image(systemName: "tray.and.arrow.down.fill")
                                .font(.system(size: 12, weight: .semibold))
                            Text(OrbitL10n.tr("Drop files to attach"))
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundStyle(Color(nsColor: .controlAccentColor))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.regularMaterial, in: Capsule())
                    }
                    .allowsHitTesting(false)
                }
            }
            .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                handleDropProviders(providers)
            }
        }
        .animation(OrbitMotion.resolve(OrbitMotion.overlay, reduceMotion: reduceMotion), value: shelfVisibilitySignature)
        .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isDropTargeted)
        .sheet(
            item: Binding(
                get: { store.ui.editGoalRequest },
                set: { store.ui.editGoalRequest = $0 }
            )
        ) { request in
            OrbitMacEditGoalSheet(
                store: store,
                request: request,
                onDismiss: {
                    store.ui.editGoalRequest = nil
                }
            )
        }
        .sheet(
            item: Binding(
                get: { store.composerParity.pendingReplaceGoalRequest },
                set: { store.composerParity.pendingReplaceGoalRequest = $0 }
            )
        ) { request in
            OrbitMacReplaceGoalConfirmSheet(
                store: store,
                request: request,
                onDismiss: {
                    store.composerParity.pendingReplaceGoalRequest = nil
                }
            )
        }
        .task(id: composerHostId) {
            await voiceController.refreshHostVoiceConfig(store: store)
        }
        .onChange(of: store.composer.activeDraftKey) { _, nextKey in
            if voiceController.isRecording || voiceController.isStartingRecording {
                voiceController.cancelRecording()
            }
            autocompleteState.reset()
            historyCursor = nil
            savedDraftBeforeHistory = nil
            pendingClipboardUploads.removeAll()
            store.hydrateRichAttachmentsFromComposerDraftIfNeeded(forDraftKey: nextKey)
        }
        .onDisappear {
            if voiceController.isRecording || voiceController.isStartingRecording {
                voiceController.cancelRecording()
            }
            voiceController.stopSpeaking()
        }
    }

    // MARK: - Upgraded Native Permission Mode Menu (Checkmarks + Semantic Icons + Subtitles)

    private func permissionModeMenu(
        activeMode: FfiSessionMode,
        effectiveProvider: FfiProviderKind
    ) -> some View {
        let normalizedActive = OrbitMacComposerLogic.normalizePermissionMode(activeMode)
        return Menu {
            Section("\(OrbitL10n.tr("Access Permissions")) (⇧Tab)") {
                if case let .custom(customName) = normalizedActive {
                    Toggle(isOn: Binding(
                        get: { true },
                        set: { _ in store.selectComposerMode(.custom(name: customName)) }
                    )) {
                        Label(customName, systemImage: "shield")
                        Text(OrbitMacComposerLogic.permissionModeDescription(normalizedActive))
                    }
                }
                ForEach(OrbitMacComposerLogic.standardPermissionModes, id: \.self) { mode in
                    let isSelected = normalizedActive == mode
                    Toggle(isOn: Binding(
                        get: { isSelected },
                        set: { _ in store.selectComposerMode(mode) }
                    )) {
                        Label(
                            OrbitMacComposerLogic.permissionModeLabel(mode),
                            systemImage: OrbitMacComposerLogic.permissionModeSymbol(mode)
                        )
                        Text(OrbitMacComposerLogic.permissionModeDescription(mode))
                    }
                }
            }
            if effectiveProvider == .pi {
                Section {
                    Text(OrbitMacComposerLogic.piModeLimitedHint)
                }
            }
        } label: {
            OrbitMacComposerMenuPill {
                Image(systemName: OrbitMacComposerLogic.permissionModeSymbol(normalizedActive))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                Text(OrbitMacComposerLogic.permissionModeLabel(normalizedActive))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
            }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .orbitPointingHandCursor()
        .orbitKbdTooltip(
            OrbitL10n.fmt(
                "Access Permissions: %@ — %@",
                OrbitMacComposerLogic.permissionModeLabel(normalizedActive),
                OrbitMacComposerLogic.permissionModeShortDescription(normalizedActive)
            ),
            shortcut: "⇧Tab"
        )
    }

    // MARK: - Action Circle & Voice Dictation Flow

    private func handleActionCircleTap(_ state: OrbitMacComposerLogic.ComposerActionButtonState) {
        switch state.kind {
        case .voice:
            if voiceController.isRecording {
                stopVoiceAndTranscribe()
            } else {
                startVoiceDictation()
            }
        case .stop, .paProcessing:
            store.stopActiveAgent()
        case .send:
            submitNow(steerOverride: nil)
        case .queue:
            let flags = NSEvent.modifierFlags
            let altFlip = preferences.sendOnEnter
                ? flags.contains(.command)
                : (flags.contains(.command) && flags.contains(.shift))
            submitNow(steerOverride: altFlip ? true : false)
        case .steer:
            let flags = NSEvent.modifierFlags
            let altFlip = preferences.sendOnEnter
                ? flags.contains(.command)
                : (flags.contains(.command) && flags.contains(.shift))
            submitNow(steerOverride: altFlip ? false : true)
        }
    }

    private func startVoiceDictation() {
        let targetScope = OrbitMacVoiceDictationController.currentScope(for: store)
        Task { @MainActor in
            _ = await voiceController.startRecording(
                store: store,
                scope: targetScope,
                onError: { message in
                    store.showToast(message, style: .error)
                }
            )
        }
    }

    private func stopVoiceAndTranscribe() {
        let expectedScope = voiceController.capturedRecordingScope
            ?? OrbitMacVoiceDictationController.currentScope(for: store)
        Task { @MainActor in
            guard let outcome = await voiceController.stopAndTranscribe(store: store) else {
                return
            }
            await voiceController.executeTranscriptionResult(
                outcome,
                store: store,
                expectedScope: expectedScope,
                onAppendText: { spoken in
                    guard store.composer.activeDraftKey == expectedScope.draftKey else { return }
                    let current = store.composer.text
                    let next: String
                    if current.allSatisfy(\.isWhitespace) {
                        next = spoken
                    } else if current.hasSuffix(" ") || current.hasSuffix("\n") {
                        next = current + spoken
                    } else {
                        next = current + " " + spoken
                    }
                    store.composer.text = next
                    requestCursorMove(to: (next as NSString).length)
                    localFocusNonce &+= 1
                    store.scheduleComposerDraftPersist()
                },
                onSubmitPrompt: { steerOverride in
                    guard store.composer.activeDraftKey == expectedScope.draftKey else { return }
                    submitNow(steerOverride: steerOverride)
                }
            )
        }
    }

    // MARK: - Keyboard Handlers (Enter/Alt-Enter, Space Directive, Atomic Mention, Esc Esc, History, ⇧Tab)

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
        submitNow(steerOverride: steerOverride)
        return true
    }

    private func handleSpaceTokenizeDirective(_ selection: NSRange) -> Bool {
        guard store.activeComposerSlashDirective == nil,
              selection.length == 0 else {
            return false
        }
        guard let tokenized = OrbitMacComposerLogic.tryTokenizeLeadingDirectiveOnSpace(
            text: store.composer.text,
            cursorUtf16Offset: selection.location,
            currentDirective: nil
        ) else {
            return false
        }
        store.setComposerSlashDirective(tokenized.directive)
        store.composer.text = tokenized.remainingText
        requestCursorMove(to: tokenized.cursorUtf16Offset)
        autocompleteState.reset()
        store.scheduleComposerDraftPersist()
        return true
    }

    private func handleCyclePermissionMode() -> Bool {
        guard !store.isActiveSessionPersonalRouter else { return false }
        let nextMode = OrbitMacComposerLogic.nextCycledPermissionMode(after: store.effectiveComposerMode)
        store.selectComposerMode(nextMode)
        store.showToast(
            OrbitL10n.fmt("Permissions: %@", OrbitMacComposerLogic.permissionModeLabel(nextMode)),
            style: .info,
            durationSeconds: 1.8
        )
        return true
    }

    private func handleAtomicMentionEdit(_ isForwardDelete: Bool, range: NSRange) -> Bool {
        guard !autocompleteState.isVisible else { return false }
        let targets = OrbitComposerInlineMentionRecord.decodeTargets(
            from: store.composer.inlineMentionsJson
        )
        guard !targets.isEmpty else { return false }
        let selectionStart = range.location
        let selectionEnd = range.location + range.length
        let editResult: OrbitAtomicMentionEditResult? = isForwardDelete
            ? OrbitMacComposerLogic.resolveAtomicMentionDelete(
                text: store.composer.text,
                selectionStart: selectionStart,
                selectionEnd: selectionEnd,
                mentions: targets
            )
            : OrbitMacComposerLogic.resolveAtomicMentionBackspace(
                text: store.composer.text,
                selectionStart: selectionStart,
                selectionEnd: selectionEnd,
                mentions: targets
            )
        guard let editResult else { return false }
        store.composer.text = editResult.nextText
        requestCursorMove(to: editResult.nextCursor)
        pruneOrphanedInlineMentions(in: editResult.nextText)
        store.scheduleComposerDraftPersist()
        return true
    }

    private func handleBackspaceAtStart(hasMarkedText: Bool) -> Bool {
        guard OrbitMacComposerLogic.shouldClearDirectiveOnBackspace(
            selection: NSRange(location: 0, length: 0),
            hasMarkedText: hasMarkedText,
            currentDirective: store.activeComposerSlashDirective
        ) else {
            return false
        }
        clearActiveDirective()
        return true
    }

    private func handleEscapeKey() -> Bool {
        if voiceController.isRecording || voiceController.isStartingRecording {
            voiceController.cancelRecording()
            return true
        }
        guard store.activeAgentBusy, !autocompleteState.isVisible else {
            lastEscapeTapUptime = 0
            return false
        }
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastEscapeTapUptime < 0.42 {
            lastEscapeTapUptime = 0
            store.stopActiveAgent()
            store.showToast(OrbitL10n.tr("Stopped active agent"), style: .info, durationSeconds: 2.0)
            return true
        }
        lastEscapeTapUptime = now
        return true
    }

    private func handleHistoryNavigate(_ delta: Int) -> Bool {
        guard !autocompleteState.isVisible else { return false }
        if delta < 0, !(store.composer.text.isEmpty || historyCursor != nil) {
            return false
        }
        if delta > 0, historyCursor == nil {
            return false
        }
        guard let nextText = store.composer.historyEntry(
            movingDelta: delta,
            currentDraft: store.composer.text,
            cursor: &historyCursor,
            savedDraft: &savedDraftBeforeHistory
        ) else {
            return false
        }
        store.composer.text = nextText
        requestCursorMove(to: (nextText as NSString).length)
        store.scheduleComposerDraftPersist()
        return true
    }

    private func clearActiveDirective() {
        store.setComposerSlashDirective(nil)
        localFocusNonce &+= 1
    }

    // MARK: - Autocomplete, Ranked Mentions, Symbols & Managed Skills Integration

    private func requestCursorMove(to offset: Int) {
        let nextNonce = (cursorRequest?.nonce ?? 0) &+ 1
        cursorRequest = OrbitComposerCursorRequest(nonce: nextNonce, offset: offset)
    }

    /// Synchronously ranks completion items once on the exact event turn the token changes, and delegates
    /// off-main-thread Rust mention ranking (`rankMentionCandidatesWithWorkspace`), symbol search
    /// (`searchWorkspaceSymbolsJson`), and managed skill hydration (`listManagedSkills`) cleanly to
    /// `OrbitMacComposerAutocompleteState`.
    private func handleActiveTokenChanged(_ nextToken: OrbitComposerActiveToken?) {
        // Suppress `/` menu when a slash directive chip is already active or mid-message.
        let effectiveToken: OrbitComposerActiveToken? = {
            guard let nextToken else { return nil }
            if nextToken.trigger == .slash {
                if store.activeComposerSlashDirective != nil { return nil }
                let ns = store.composer.text as NSString
                let before = ns.substring(to: min(nextToken.replaceRange.location, ns.length))
                if before.contains(where: { !$0.isWhitespace }) { return nil }
            }
            return nextToken
        }()

        let tokenChanged = autocompleteState.activeToken != effectiveToken
        autocompleteState.setActiveToken(effectiveToken)
        guard let effectiveToken else { return }
        if !tokenChanged && !autocompleteState.items.isEmpty {
            return
        }
        autocompleteState.ensureManagedSkillsLoaded(store: store)
        if effectiveToken.trigger == .at {
            store.ensureWorkspaceFilesLoaded()
        }
        let richContext = OrbitMacComposerAutocompleteState.buildStoreRichContext(
            store: store,
            managedSkills: autocompleteState.managedSkills
        )
        autocompleteState.recomputeItems(
            for: effectiveToken,
            slashCommands: store.slashCommands,
            slashCommandsVersion: store.slashCommandsVersion,
            workspaceFiles: store.activeWorkspaceFiles,
            workspaceFilesVersion: store.workspaceFilesVersion,
            sidebarSnapshotVersion: store.fleet.sidebarSnapshotVersion,
            agentHandlesProvider: { store.autocompleteAgentHandles },
            isDraftSession: store.isDraftNewSession,
            richContext: richContext
        )
        if effectiveToken.trigger == .at {
            autocompleteState.scheduleAsyncAtEnrichment(for: effectiveToken, store: store)
        }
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
        if item.trigger == .slash {
            // 1. Tokenize inline directives directly into the leading Liquid Glass directive chip.
            if store.activeComposerSlashDirective == nil,
               let directive = OrbitMacComposerLogic.parseDirectiveToken(item.insertionText) {
                let ns = store.composer.text as NSString
                let safeLoc = min(max(0, token.replaceRange.location), ns.length)
                let safeLen = min(max(0, token.replaceRange.length), max(0, ns.length - safeLoc))
                let updated = ns.replacingCharacters(in: NSRange(location: safeLoc, length: safeLen), with: "")
                var cleaned = updated
                while cleaned.hasPrefix(" ") { cleaned.removeFirst() }
                store.setComposerSlashDirective(directive)
                store.composer.text = cleaned
                requestCursorMove(to: 0)
                autocompleteState.reset()
                store.scheduleComposerDraftPersist()
                return
            }

            // 2. Attach managed skills cleanly as structured skill context chips.
            if item.isSkill {
                let slug = OrbitSlashCommandLogic.normalizeDirectiveLabel(item.insertionText)
                if !slug.isEmpty {
                    let ns = store.composer.text as NSString
                    let safeLoc = min(max(0, token.replaceRange.location), ns.length)
                    let safeLen = min(max(0, token.replaceRange.length), max(0, ns.length - safeLoc))
                    let updated = ns.replacingCharacters(in: NSRange(location: safeLoc, length: safeLen), with: "")
                    store.composer.text = updated
                    requestCursorMove(to: safeLoc)
                    store.addRichAttachment(
                        OrbitMacRichAttachment(
                            kind: .skill(name: slug),
                            displayName: "/\(slug)",
                            subtitle: item.subtitle.isEmpty ? nil : item.subtitle
                        )
                    )
                    autocompleteState.reset()
                    store.scheduleComposerDraftPersist()
                    return
                }
            }
        }

        let applied = OrbitComposerCompletionParser.apply(
            item: item,
            replacing: token,
            in: store.composer.text
        )
        store.composer.text = applied.text
        requestCursorMove(to: applied.cursorUtf16Offset)

        if item.trigger == .at && !item.keepsMenuOpenOnSelect {
            let insertedToken = OrbitComposerCompletionParser.formattedInsertionText(for: item)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            registerInlineMention(from: item, insertedToken: insertedToken)
        }

        if !item.keepsMenuOpenOnSelect {
            autocompleteState.reset()
        }
        store.scheduleComposerDraftPersist()
    }

    // MARK: - Inline Mention Persistence & Zero-Churn Synchronization

    private func registerInlineMention(from item: OrbitComposerCompletionItem, insertedToken: String) {
        guard !insertedToken.isEmpty else { return }
        var records = OrbitComposerInlineMentionRecord.decodeArray(from: store.composer.inlineMentionsJson)
        if records.contains(where: { $0.token == insertedToken }) {
            return
        }
        let unwrappedTokenPayload: String = {
            var payload = insertedToken.trimmingCharacters(in: .whitespacesAndNewlines)
            if payload.hasPrefix("@") {
                payload = String(payload.dropFirst())
            }
            if payload.count >= 2 && payload.hasPrefix("\"") && payload.hasSuffix("\"") {
                payload = String(payload.dropFirst().dropLast())
            }
            return payload
        }()

        let kind: String = {
            switch item.kind {
            case .codeSymbol:
                return "code_symbol"
            case .file:
                return "file"
            case .folder, .folderHint:
                return "folder"
            case .agentHandle:
                return "workspace_peer"
            case .subagent:
                return "subagent"
            case .artifact:
                return "artifact"
            case .gitBranch:
                return "git_branch"
            case .gitCommit:
                return "git_commit"
            case .gitDiff:
                return "git_diff"
            case .gitStagedDiff:
                return "git_staged_diff"
            case .pullRequest:
                return "pr"
            case .terminalOutput:
                return "terminal_output"
            case .skill:
                return "skill"
            case .pathRule:
                return "path_rule"
            case .web, .webHint:
                return "web"
            case .generic, .slashCommand:
                let lower = unwrappedTokenPayload.lowercased()
                if lower.hasPrefix("branch:") { return "git_branch" }
                if lower.hasPrefix("commit:") { return "git_commit" }
                if lower.hasPrefix("subagent:") { return "subagent" }
                if lower.hasPrefix("artifact:") { return "artifact" }
                if lower.hasPrefix("folder:") { return "folder" }
                if lower.hasPrefix("skill:") { return "skill" }
                if lower.hasPrefix("web:") { return "web" }
                return "file"
            }
        }()

        if kind == "terminal_output" {
            let hostId = store.activeComposerHostId
            let hostDetail = hostId.flatMap { store.fleet.hostDetailsById[$0] }
            let preferredTerminalId = (item.filePath?.isEmpty == false ? item.filePath : nil)
                ?? hostId.flatMap { store.ui.activeTerminalIdByHost[$0] }
                ?? hostDetail?.activeTerminalId
            let matchedTerminal: FfiTerminalSummary? = {
                if let tid = preferredTerminalId, !tid.isEmpty,
                   let exact = hostDetail?.terminals.first(where: { $0.terminalId == tid }) {
                    return exact
                }
                return hostDetail?.terminals.first
            }()
            let resolvedTerminalId = matchedTerminal?.terminalId ?? preferredTerminalId
            let resolvedSlot: Int? = {
                if let itemSlot = item.startLine, itemSlot > 0 { return itemSlot }
                if let detailSlot = hostDetail?.activeTerminalSlot, detailSlot > 0 { return Int(detailSlot) }
                if let tid = resolvedTerminalId, tid.hasPrefix("slot-"),
                   let parsed = Int(tid.dropFirst(5)), parsed > 0 {
                    return parsed
                }
                return nil
            }()
            let realTabTitle: String? = {
                if let containerTitle = item.symbolContainer?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !containerTitle.isEmpty {
                    return containerTitle
                }
                let raw = matchedTerminal?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return raw.isEmpty ? nil : raw
            }()
            let terminalLabel: String = {
                if let tabTitle = realTabTitle {
                    if let slot = resolvedSlot {
                        return "Terminal \(slot) · \(tabTitle)"
                    }
                    return "Terminal · \(tabTitle)"
                }
                if let slot = resolvedSlot {
                    return "Terminal \(slot)"
                }
                return "@terminal"
            }()
            let terminalPath: String? = resolvedTerminalId ?? resolvedSlot.map { "slot-\($0)" }
            let terminalRecord = OrbitComposerInlineMentionRecord(
                token: insertedToken,
                kind: kind,
                path: terminalPath,
                label: terminalLabel,
                number: resolvedSlot,
                title: realTabTitle
            )
            records.append(terminalRecord)
            saveInlineMentions(records)
            return
        }

        func stripCaseInsensitivePrefix(_ prefix: String, from raw: String) -> String {
            if raw.lowercased().hasPrefix(prefix.lowercased()) {
                return String(raw.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return raw
        }

        let rawPath: String? = {
            if let fp = item.filePath, !fp.isEmpty {
                return fp
            }
            switch kind {
            case "folder":
                return stripCaseInsensitivePrefix("folder:", from: unwrappedTokenPayload)
            case "web":
                return stripCaseInsensitivePrefix("web:", from: unwrappedTokenPayload)
            case "git_branch":
                return stripCaseInsensitivePrefix("branch:", from: unwrappedTokenPayload)
            case "git_commit":
                return stripCaseInsensitivePrefix("commit:", from: unwrappedTokenPayload)
            case "subagent":
                return stripCaseInsensitivePrefix("subagent:", from: unwrappedTokenPayload)
            case "artifact":
                return stripCaseInsensitivePrefix("artifact:", from: unwrappedTokenPayload)
            case "skill":
                return nil
            case "git_diff", "git_staged_diff", "pr", "workspace_peer":
                return nil
            default:
                return unwrappedTokenPayload
            }
        }()

        let cleanLabel: String = {
            let trimmedTitle = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            switch kind {
            case "git_branch":
                let stripped = stripCaseInsensitivePrefix("@branch:", from: trimmedTitle)
                return stripped.isEmpty ? (rawPath ?? trimmedTitle) : stripped
            case "git_commit":
                let stripped = stripCaseInsensitivePrefix("@commit:", from: trimmedTitle)
                return stripped.isEmpty ? (rawPath ?? trimmedTitle) : stripped
            case "subagent":
                let stripped = stripCaseInsensitivePrefix("@subagent:", from: trimmedTitle)
                return stripped.isEmpty ? (rawPath ?? trimmedTitle) : stripped
            case "artifact":
                let stripped = stripCaseInsensitivePrefix("@artifact:", from: trimmedTitle)
                return stripped.isEmpty ? (rawPath ?? trimmedTitle) : stripped
            case "skill":
                let stripped = stripCaseInsensitivePrefix("@skill:", from: trimmedTitle)
                return stripped.isEmpty ? trimmedTitle : stripped
            default:
                return trimmedTitle
            }
        }()

        let prNumber: Int? = {
            guard kind == "pr" else { return nil }
            let digits = unwrappedTokenPayload
                .drop(while: { !$0.isNumber })
                .prefix(while: { $0.isNumber })
            if !digits.isEmpty, let num = Int(digits), num > 0 {
                return num
            }
            let titleDigits = item.title
                .drop(while: { !$0.isNumber })
                .prefix(while: { $0.isNumber })
            if !titleDigits.isEmpty, let num = Int(titleDigits), num > 0 {
                return num
            }
            return nil
        }()
        let record = OrbitComposerInlineMentionRecord(
            token: insertedToken,
            kind: kind,
            path: rawPath,
            label: cleanLabel,
            symbolName: kind == "code_symbol" ? item.title : nil,
            symbolKind: item.symbolKind,
            startLine: item.startLine,
            endLine: item.endLine,
            symbolContainer: item.symbolContainer,
            symbolSignature: item.symbolSignature,
            language: item.language,
            url: kind == "web" ? rawPath : nil,
            number: prNumber,
            title: item.subtitle.isEmpty ? nil : item.subtitle,
            staged: item.kind == .gitStagedDiff ? true : nil
        )
        records.append(record)
        saveInlineMentions(records)
    }

    private func removeInlineMention(token: String) {
        let updatedText = OrbitInlineMentionsLogic.removeMention(from: store.composer.text, token: token)
        if updatedText != store.composer.text {
            store.composer.text = updatedText
        }
        var records = OrbitComposerInlineMentionRecord.decodeArray(from: store.composer.inlineMentionsJson)
        records.removeAll { $0.token == token }
        saveInlineMentions(records)
        store.scheduleComposerDraftPersist()
    }

    /// Prunes deleted `@mention` tokens in a single `OrbitInlineMentionsLogic.findSpans` pass
    /// (one UTF-16 buffer conversion across all mentions, zero per-keystroke `JSONDecoder`).
    private func pruneOrphanedInlineMentions(in text: String) {
        let decoded = OrbitComposerInlineMentionRecord.decodeCached(
            from: store.composer.inlineMentionsJson
        )
        guard !decoded.records.isEmpty else { return }
        if text.isEmpty {
            saveInlineMentions([])
            return
        }
        let presentTokens = Set(
            OrbitInlineMentionsLogic.findSpans(in: text, mentions: decoded.targets)
                .map(\.mention.token)
        )
        if presentTokens.count < decoded.records.count {
            let kept = decoded.records.filter { presentTokens.contains($0.token) }
            if kept.count != decoded.records.count {
                saveInlineMentions(kept)
            }
        }
    }

    private func saveInlineMentions(_ records: [OrbitComposerInlineMentionRecord]) {
        store.composer.inlineMentionsJson = OrbitComposerInlineMentionRecord.encodeArray(records)
    }

    // MARK: - Files, Off-Main Clipboard Image Uploads, Drop & Context Actions

    private func handleFilesDropped(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        store.stageDroppedFilesSmart(urls)
        localFocusNonce &+= 1
    }

    /// Inserts the pending upload chip immediately on `@MainActor` and decodes the preview
    /// thumbnail asynchronously off `@MainActor` so `⌘V` on multi-megabyte screenshots never stalls input.
    @discardableResult
    private func enqueuePendingClipboardUpload(data: Data, filename: String) -> String {
        let pendingId = UUID().uuidString
        let capturedDraftKey = store.composer.activeDraftKey
        let pending = OrbitComposerPendingClipboardUpload(
            id: pendingId,
            displayName: filename,
            localPreviewImage: nil
        )
        pendingClipboardUploads.append(pending)

        Task { @MainActor in
            let preview: NSImage? = await Task.detached(priority: .userInitiated) {
                OrbitMacComposerThumbnailCache.downsampleThumbnail(from: data)
            }.value
            guard let preview,
                  store.composer.activeDraftKey == capturedDraftKey,
                  let idx = pendingClipboardUploads.firstIndex(where: { $0.id == pendingId }) else {
                return
            }
            pendingClipboardUploads[idx].localPreviewImage = preview
        }

        Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 12_000_000_000)
            } catch {
                return
            }
            pendingClipboardUploads.removeAll { $0.id == pendingId }
        }
        return pendingId
    }

    private func clearPendingClipboardUpload(id: String) {
        pendingClipboardUploads.removeAll { $0.id == id }
    }

    private func handleDropProviders(_ providers: [NSItemProvider]) -> Bool {
        let fileProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !fileProviders.isEmpty else { return false }
        Task { @MainActor in
            var urls: [URL] = []
            for provider in fileProviders {
                let resolved: URL? = await withCheckedContinuation { continuation in
                    provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                        if let data = item as? Data,
                           let url = URL(dataRepresentation: data, relativeTo: nil) {
                            continuation.resume(returning: url)
                        } else if let url = item as? URL {
                            continuation.resume(returning: url)
                        } else if let nsurl = item as? NSURL {
                            continuation.resume(returning: nsurl as URL)
                        } else {
                            continuation.resume(returning: nil)
                        }
                    }
                }
                if let resolved {
                    urls.append(resolved)
                }
            }
            if !urls.isEmpty {
                handleFilesDropped(urls)
            }
        }
        return true
    }

    private func pickFilesFromDisk() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        let capturedDraftKey = store.composer.activeDraftKey
        OrbitMacOpenPanelPresenter.present(panel) { urls in
            guard store.composer.activeDraftKey == capturedDraftKey else { return }
            handleFilesDropped(urls)
        }
    }

    private func attachClipboardImageFromMenu() {
        let pb = NSPasteboard.general
        if let payload = OrbitMacComposerTextView.inspectClipboardImageOrFiles(from: pb) {
            switch payload {
            case let .fileURLs(urls):
                handleFilesDropped(urls)
                return
            case let .imageBytes(data, filename, needsPngConversion):
                let pendingId = enqueuePendingClipboardUpload(data: data, filename: filename)
                if needsPngConversion {
                    store.stageClipboardTiffImageAttachment(
                        tiffData: data,
                        filename: filename,
                        showFailureToast: true
                    ) { _ in
                        clearPendingClipboardUpload(id: pendingId)
                    }
                } else {
                    store.stageClipboardImageAttachment(pngData: data, filename: filename) { _ in
                        clearPendingClipboardUpload(id: pendingId)
                    }
                }
                return
            }
        }
        store.showToast(OrbitL10n.tr("No image found on clipboard"))
    }

    private func attachLatestScreenshot() {
        store.attachLatestScreenshotAsync()
    }

    private func attachActiveWindowsContext() {
        let targetDraftKey = store.composer.activeDraftKey
        Task { @MainActor in
            let windows = await Task.detached(priority: .userInitiated) {
                OrbitMacContextCaptureService.activeVisibleWindowSummaries()
            }.value
            guard store.composer.activeDraftKey == targetDraftKey else { return }
            guard !windows.isEmpty else {
                store.showToast(OrbitL10n.tr("No visible desktop windows found"))
                return
            }
            let snippet = "[Active macOS Windows: \(windows.joined(separator: "; "))]\n"
            if store.composer.text.isEmpty {
                store.composer.text = snippet
            } else {
                store.composer.text += "\n" + snippet
            }
            requestCursorMove(to: (store.composer.text as NSString).length)
            store.scheduleComposerDraftPersist()
        }
    }

    private func insertTriggerPrefix(_ prefix: String) {
        autocompleteState.clearDismissal()
        autocompleteState.selectedIndex = 0

        if prefix == "/" {
            if store.activeComposerSlashDirective != nil {
                store.setComposerSlashDirective(nil)
            }
            let current = store.composer.text
            let nextText: String
            if current.isEmpty {
                nextText = "/"
            } else if current.hasPrefix("/ ") || current == "/" {
                nextText = current
            } else if current.first?.isWhitespace == true {
                nextText = "/" + current
            } else {
                nextText = "/ " + current
            }
            store.composer.text = nextText
            let caretOffset = 1
            requestCursorMove(to: caretOffset)
            localFocusNonce &+= 1
            store.scheduleComposerDraftPersist()
            handleActiveTokenChanged(
                OrbitComposerCompletionParser.activeToken(
                    in: nextText,
                    cursorUtf16Offset: caretOffset
                )
            )
            return
        }

        let current = store.composer.text
        let needsLeadingSpace = !current.isEmpty
            && !current.hasSuffix(" ")
            && !current.hasSuffix("\n")
        let insertion = needsLeadingSpace ? " \(prefix)" : prefix
        let nextText = current + insertion
        let caretOffset = (nextText as NSString).length
        store.composer.text = nextText
        requestCursorMove(to: caretOffset)
        localFocusNonce &+= 1
        store.scheduleComposerDraftPersist()
        handleActiveTokenChanged(
            OrbitComposerCompletionParser.activeToken(
                in: nextText,
                cursorUtf16Offset: caretOffset
            )
        )
    }

    private func submitNow(steerOverride: Bool?) {
        let directive = store.activeComposerSlashDirective
        historyCursor = nil
        savedDraftBeforeHistory = nil
        Task { @MainActor in
            await store.submitComposerWithDirective(directive: directive, steerOverride: steerOverride)
        }
    }

    private var mappedDraftProfiles: [OrbitMacAgentProfileOption] {
        guard store.isDraftNewSession else { return [] }
        return store.activeHostProfiles.compactMap { summary in
            guard let provider = summary.providerKind else { return nil }
            let effort = summary.effort
                .flatMap { OrbitReasoningEffort(rawValue: $0.lowercased()) }
                .map(OrbitMacComposerLogic.convertEffort)
            let mode: FfiSessionMode = {
                switch summary.mode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                case "auto": return .auto
                case "accept_edits", "acceptedits", "edits": return .acceptEdits
                case "full_access", "fullaccess", "full": return .fullAccess
                case "default", "supervised", "": return .default
                default: return .custom(name: summary.mode)
                }
            }()
            return OrbitMacAgentProfileOption(
                id: summary.profileId,
                name: summary.name,
                provider: provider,
                acpAgentId: summary.acpAgentId,
                model: summary.model,
                effort: effort,
                fastMode: summary.fastMode,
                mode: mode
            )
        }
    }
}

// MARK: - Inline Directive Token Chip (Liquid Glass Leading Pill)

private struct OrbitMacDirectiveTokenChip: View, Equatable {
    let presentation: OrbitMacComposerLogic.DirectiveChipPresentation
    let onFocus: () -> Void
    let onClear: () -> Void

    @State private var isHovered: Bool = false

    static func == (lhs: OrbitMacDirectiveTokenChip, rhs: OrbitMacDirectiveTokenChip) -> Bool {
        lhs.presentation == rhs.presentation
    }

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onFocus) {
                HStack(spacing: 4) {
                    Image(systemName: presentation.sfSymbol)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(
                            presentation.isPlanTint
                                ? Color(nsColor: .controlAccentColor)
                                : Color(nsColor: .secondaryLabelColor)
                        )
                    Text(presentation.displayLabel)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color(nsColor: .labelColor))
                        .lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .orbitPointingHandCursor()

            Button(action: onClear) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(
                        isHovered ? Color(nsColor: .labelColor) : Color(nsColor: .tertiaryLabelColor)
                    )
                    .frame(width: 14, height: 14)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .orbitPointingHandCursor()
            .accessibilityLabel(OrbitL10n.fmt("Remove /%@ directive", presentation.displayLabel))
        }
        .padding(.leading, 8)
        .padding(.trailing, 5)
        .frame(height: 24)
        .background(
            presentation.isPlanTint
                ? Color(nsColor: .controlAccentColor).opacity(0.14)
                : Color(nsColor: .quaternarySystemFill),
            in: Capsule()
        )
        .overlay(
            Capsule().strokeBorder(
                presentation.isPlanTint
                    ? Color(nsColor: .controlAccentColor).opacity(0.38)
                    : Color(nsColor: .separatorColor).opacity(0.45),
                lineWidth: 0.5
            )
        )
        .onHover { hovering in
            isHovered = hovering
        }
        .help("\(presentation.commandLabel) — \(presentation.description)")
    }
}

// MARK: - Live Native Voice Recording Strip (5-Bar RMS Waveform + Elapsed Timer + Live Transcript)

private struct OrbitMacVoiceRecordingStripView: View {
    let audioLevel: CGFloat
    let elapsedMs: Int64
    let partialTranscript: String
    let onCancel: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let barWeights: [CGFloat] = [0.45, 0.78, 1.0, 0.72, 0.42]

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(Color(nsColor: .systemRed))
                .frame(width: 7, height: 7)

            HStack(spacing: 2.5) {
                ForEach(0..<barWeights.count, id: \.self) { idx in
                    let scale = min(1.0, max(0.22, 0.22 + audioLevel * barWeights[idx] * 0.95))
                    Capsule()
                        .fill(Color(nsColor: .secondaryLabelColor).opacity(0.85))
                        .frame(width: 2.2, height: 13 * scale)
                }
            }
            .frame(height: 14)
            .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: audioLevel)

            Text(OrbitMacVoiceDictationController.formatDuration(ms: elapsedMs))
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(Color(nsColor: .secondaryLabelColor))

            Text(partialTranscript.isEmpty ? OrbitL10n.tr("Listening…") : partialTranscript)
                .font(.system(size: 12))
                .foregroundStyle(
                    partialTranscript.isEmpty
                        ? Color(nsColor: .tertiaryLabelColor)
                        : Color(nsColor: .labelColor)
                )
                .lineLimit(1)
                .truncationMode(.head)

            Spacer(minLength: 4)

            Button(action: onCancel) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    .frame(width: 20, height: 20)
                    .background(Color(nsColor: .quaternarySystemFill), in: Circle())
            }
            .buttonStyle(.plain)
            .orbitPointingHandCursor()
            .help("\(OrbitL10n.tr("Cancel Recording")) (Esc)")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Color(nsColor: .separatorColor).opacity(0.4))
                .frame(height: 0.5)
        }
    }
}

// MARK: - Stationary 6-State Action Circle + Personal Agent "Processing" Pill

private struct OrbitMacPersonalAgentProcessingPill: View {
    let onStop: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: onStop) {
            HStack(spacing: 6) {
                Circle()
                    .fill(Color(nsColor: .secondaryLabelColor))
                    .frame(width: 6, height: 6)
                Text(OrbitL10n.tr("Processing"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isHovered ? Color(nsColor: .labelColor) : Color(nsColor: .secondaryLabelColor))
            }
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(
                (isHovered ? Color(nsColor: .systemFill) : Color(nsColor: .quaternarySystemFill)),
                in: Capsule()
            )
        }
        .buttonStyle(.plain)
        .orbitPointingHandCursor()
        .onHover { hovering in
            isHovered = hovering
        }
        .help("\(OrbitL10n.tr("Stop Agent")) (Esc Esc)")
    }
}

private struct OrbitMacComposerActionCircleButton: View {
    let state: OrbitMacComposerLogic.ComposerActionButtonState
    let isVoiceRecording: Bool
    let onAction: () -> Void

    var body: some View {
        let isRedStop = state.kind == .stop
        let isQuietVoiceIdle = state.kind == .voice && !isVoiceRecording && !state.isSubmitting
        let isMutedDisabled = !state.isEnabled && !state.isSubmitting

        Button(action: onAction) {
            Group {
                if state.isSubmitting {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.72)
                        .frame(width: 14, height: 14)
                } else {
                    Image(systemName: symbolForState)
                        .font(.system(size: iconFontSize, weight: iconFontWeight))
                        .frame(width: 14, height: 14)
                }
            }
            .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.circle)
        .controlSize(.regular)
        .tint(tintForState(isRedStop: isRedStop, isQuietVoiceIdle: isQuietVoiceIdle))
        .disabled(isMutedDisabled || state.isSubmitting)
        .orbitPointingHandCursor(!(isMutedDisabled || state.isSubmitting))
        .accessibilityLabel(state.accessibilityLabel)
        .help(state.tooltip)
    }

    private var symbolForState: String {
        switch state.kind {
        case .stop, .paProcessing:
            return "stop.fill"
        case .voice:
            return isVoiceRecording ? "stop.fill" : "mic.fill"
        case .steer:
            return "arrow.turn.up.right"
        case .queue:
            return "arrow.up.circle.fill"
        case .send:
            return "arrow.up"
        }
    }

    private var iconFontSize: CGFloat {
        switch state.kind {
        case .stop, .paProcessing:
            return 10
        case .voice:
            return isVoiceRecording ? 10 : 12
        case .send, .queue, .steer:
            return 12
        }
    }

    private var iconFontWeight: Font.Weight {
        switch state.kind {
        case .stop, .paProcessing:
            return .bold
        case .voice:
            return isVoiceRecording ? .bold : .medium
        case .send, .queue, .steer:
            return .semibold
        }
    }

    private func tintForState(isRedStop: Bool, isQuietVoiceIdle: Bool) -> Color? {
        if isRedStop { return .red }
        if isQuietVoiceIdle { return Color(nsColor: .secondaryLabelColor).opacity(0.65) }
        return nil
    }
}

// MARK: - Shared Native Composer Chrome Triggers (Linear Hover Surface + Pointer Affordance)

private struct OrbitMacComposerMenuPill<Content: View>: View {
    @ViewBuilder let content: () -> Content

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered: Bool = false

    var body: some View {
        HStack(spacing: 5) {
            content()
        }
        .padding(.horizontal, 7)
        .frame(height: 26)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isHovered ? palette.subtleFill : Color.clear)
        )
        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isHovered)
        .orbitPointingHandCursor()
        .onHover { isHovered = $0 }
    }
}

private struct OrbitMacComposerAttachIconLabel: View {
    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered: Bool = false

    var body: some View {
        Image(systemName: "plus")
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(isHovered ? palette.fgPrimary : palette.fgMuted)
            .frame(width: 26, height: 26)
            .background(
                Circle().fill(isHovered ? palette.subtleFill : Color.clear)
            )
            .contentShape(Circle())
            .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isHovered)
            .orbitPointingHandCursor()
            .onHover { isHovered = $0 }
    }
}
