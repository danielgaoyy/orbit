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
    @State var isEditorFocused: Bool = false
    @State var cursorRequest: OrbitComposerCursorRequest?
    @State var autocompleteState = OrbitMacComposerAutocompleteState()
    @State var voiceController = OrbitMacVoiceDictationController()
    @State var localFocusNonce: Int = 0
    @State var isDropTargeted: Bool = false
    @State var historyCursor: Int? = nil
    @State var savedDraftBeforeHistory: String? = nil
    @State var lastEscapeTapUptime: TimeInterval = 0
    @State var pendingClipboardUploads: [OrbitComposerPendingClipboardUpload] = []
    @State private var lastShelfScopeKey: String = ""

    init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        focusNonce: Int
    ) {
        self.store = store
        self.preferences = preferences
        self.focusNonce = focusNonce
    }

    var body: some View {
        let _ = OrbitLocalizationState.shared.revision
        let activeScope = store.activeScope
        let activeStageStore = store.activeStageStore
        // Prefer `activeStageStore.agentCard` (structurally deduplicated against 30Hz `latestSeq` /
        // `updatedAtRfc3339` noise) so Composer never subscribes to the entire `store.fleet.hostDetailsById`
        // dictionary during active streaming or unrelated sibling-session updates.
        let activeAgent: FfiAgentCard? = {
            guard !store.isDraftNewSession else { return nil }
            if let stageCard = activeStageStore?.agentCard,
               stageCard.agentId == activeScope?.agentId {
                return stageCard
            }
            return store.activeAgent
        }()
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

        let activeMode = OrbitMacComposerLogic.normalizePermissionMode(activeAgent?.mode ?? store.draftMode)
        let effectiveProvider = activeAgent?.provider ?? store.draftProvider
        let queuedPrompts = activeAgent?.queuedPrompts ?? []
        let hasDockGoalRun = !store.isDraftNewSession && store.cachedActiveSessionHasDockGoal
        let hasContextTrayContent = !richAttachments.isEmpty
            || !pendingClipboardUploads.isEmpty
            || !inlineMentionRecords.isEmpty
        let shelfScopeKey = store.isDraftNewSession
            ? "__draft__"
            : (activeScope?.storageKey ?? "__none__")
        let isSameShelfScope = (shelfScopeKey == lastShelfScopeKey)

        VStack(alignment: .leading, spacing: 0) {
            // MARK: Top Shelves Above Floating Liquid Glass Composer Pill (740pt Column)
            // Isolated wrapper observes ONLY `autocompleteState.isVisible` so opening `/` or `@`
            // cleanly hides shelves behind the popup with zero layout shift and zero typing overhead.
            OrbitMacComposerAutocompleteAwareShelves(autocompleteState: autocompleteState) {
                VStack(alignment: .leading, spacing: 0) {
                    if store.isDraftNewSession {
                        OrbitMacComposerHeroHeaderView(store: store, preferences: preferences)
                            .padding(.bottom, 8)
                    }

                    if !store.isDraftNewSession, let stageStore = activeStageStore {
                        OrbitMacComposerPlanShelfView(
                            store: store,
                            preferences: preferences,
                            stageStore: stageStore,
                            bottomSpacing: 8
                        )
                        .id(stageStore.scope.storageKey)
                    }

                    if !store.isDraftNewSession, let scope = activeScope, hasDockGoalRun {
                        OrbitMacComposerGoalShelfView(
                            store: store,
                            preferences: preferences,
                            hostId: scope.hostId,
                            agentId: scope.agentId,
                            bottomSpacing: 8
                        )
                        .id("\(scope.hostId)::\(scope.agentId)")
                    }

                    if !store.isDraftNewSession, let scope = activeScope, let stageStore = activeStageStore {
                        OrbitMacComposerActiveWorkShelfView(
                            store: store,
                            preferences: preferences,
                            stageStore: stageStore,
                            hostId: scope.hostId,
                            agentId: scope.agentId,
                            bottomSpacing: 8
                        )
                        .id(stageStore.scope.storageKey)
                    }

                    if !store.isDraftNewSession, let scope = activeScope, !queuedPrompts.isEmpty {
                        OrbitMacComposerQueueStripView(
                            store: store,
                            preferences: preferences,
                            hostId: scope.hostId,
                            agentId: scope.agentId,
                            queuedPrompts: queuedPrompts,
                            animateEntrance: isSameShelfScope
                        )
                        .padding(.bottom, 8)
                        .id("\(scope.hostId)::\(scope.agentId)")
                    }
                }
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

                // Live Native Voice Recording Strip — leaf view observes 30Hz `audioLevel` /
                // `elapsedMs` / `partialTranscript` directly so the full composer bar stays static.
                if voiceController.isRecording {
                    OrbitMacVoiceRecordingStripView(
                        voiceController: voiceController,
                        onCancel: {
                            voiceController.cancelRecording()
                        }
                    )
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                }

                // Composer Bottom Toolbar (Codex Desktop Layout: Left = [+] + Permissions/PA | Right = Model+Effort + Context Ring + Voice + Action Circle)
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

                        if isPersonalAgentSession {
                            // Avoid duplicate Stop controls when PA is foreground-running with an
                            // empty composer (`!hasPayload`): the Action Circle itself renders the
                            // Stop control (`.paProcessing`), so only show the Processing stop pill
                            // when the user has typed a queued follow-up payload.
                            if isForegroundRunning && hasPayload && !voiceController.isRecording && activeScope != nil {
                                OrbitMacPersonalAgentProcessingPill {
                                    store.stopActiveAgent()
                                }
                            }
                        } else {
                            permissionModeMenu(activeMode: activeMode, effectiveProvider: effectiveProvider)
                        }
                    }

                    Spacer(minLength: 8)

                    HStack(spacing: 6) {
                        HStack(spacing: 2) {
                            // Native macOS cascading Model (Level-1 name only) -> Thinking Effort (Level-2 submenu)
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
                            .layoutPriority(-1)

                            // Codex-style Context Window Occupancy Ring + Breakdown Popover (active sessions only)
                            if !store.isDraftNewSession, let activeScope {
                                OrbitMacContextOccupancyRingButton(
                                    store: store,
                                    hostId: activeScope.hostId,
                                    agentId: activeScope.agentId,
                                    model: activeAgent?.model,
                                    latestSeq: activeAgent?.latestSeq ?? 0,
                                    isForegroundRunning: isForegroundRunning
                                )
                            }
                        }

                        // Stop-Speaking button while TTS playback is active. The microphone lives strictly
                        // inside the stationary Action Circle when the Composer is empty and idle.
                        if voiceController.isSpeaking {
                            OrbitMacGhostActionButton(cornerRadius: 13, horizontalPadding: 0, minSize: CGSize(width: 26, height: 26)) {
                                voiceController.stopSpeaking()
                            } label: { isHovered in
                                Image(systemName: "speaker.slash.fill")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(isHovered ? palette.fgPrimary : palette.fgMuted)
                            }
                            .help(OrbitL10n.tr("Stop Speech Playback"))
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
                            if #available(macOS 26.0, *) {
                                return palette.isDark ? Color.white.opacity(0.18) : Color.black.opacity(0.12)
                            }
                            return palette.focusRing
                        }
                        return Color.clear
                    }()
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(borderColor, lineWidth: isPlan ? 1.0 : (isEditorFocused ? 0.75 : 0.5))
                        .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isEditorFocused)
                        .allowsHitTesting(false)
                }
            }
            .overlay {
                if isDropTargeted {
                    ZStack {
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .fill(palette.primary.opacity(0.08))
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .strokeBorder(palette.primary.opacity(0.8), lineWidth: 1.5)
                        HStack(spacing: 6) {
                            Image(systemName: "tray.and.arrow.down.fill")
                                .font(.system(size: 12, weight: .semibold))
                            Text(OrbitL10n.tr("Drop files to attach"))
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundStyle(palette.primary)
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
        // Never apply an outer layout `.animation` across both top shelves and the bottom-pinned
        // Composer pill: AppKit's bottom-anchored `NSHostingView` expands upward synchronously on
        // intrinsic-size change, so animating the outer `VStack` pushes the Composer pill up and
        // slides it back down while detaching its focus border from the Liquid Glass pill.
        // Instead, keep the Composer pill 100% stationary at the bottom and let individual shelves
        // (e.g. `OrbitMacComposerQueueStripView`) run their own non-layout-shifting entrance motion.
        .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isDropTargeted)
        .onChange(of: shelfScopeKey, initial: true) { _, nextScope in
            lastShelfScopeKey = nextScope
        }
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
            if effectiveProvider == .pi {
                Section {
                    Text(OrbitMacComposerLogic.piModeLimitedHint)
                }
            }
        } label: {
            OrbitMacComposerMenuPill {
                Image(systemName: OrbitMacComposerLogic.permissionModeSymbol(normalizedActive))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.fgSecondary)
                Text(OrbitMacComposerLogic.permissionModeLabel(normalizedActive))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.fgSecondary)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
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

    private func submitNow(steerOverride: Bool?) {
        let directive = store.activeComposerSlashDirective
        historyCursor = nil
        savedDraftBeforeHistory = nil
        _ = store.beginComposerSubmission(directive: directive, steerOverride: steerOverride)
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

/// Isolated shelf wrapper that observes ONLY `autocompleteState.isVisible` so opening `/` or `@`
/// fades out top Composer shelves (`PlanShelf`, `GoalShelf`, `QueueStrip`, `HeroHeader`) behind
/// the floating completion menu with zero layout jump and zero per-keystroke invalidation.
private struct OrbitMacComposerAutocompleteAwareShelves<Content: View>: View {
    @Bindable var autocompleteState: OrbitMacComposerAutocompleteState
    @ViewBuilder let content: () -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let isHiddenBehindAutocomplete = autocompleteState.isVisible
        content()
            .opacity(isHiddenBehindAutocomplete ? 0 : 1)
            .allowsHitTesting(!isHiddenBehindAutocomplete)
            .accessibilityHidden(isHiddenBehindAutocomplete)
            .animation(
                OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion),
                value: isHiddenBehindAutocomplete
            )
    }
}
