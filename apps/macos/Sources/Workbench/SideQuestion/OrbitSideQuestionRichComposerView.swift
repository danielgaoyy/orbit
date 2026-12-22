import AppKit
import Foundation
import OrbitAppleCore
import OrbitAppleLogic
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Unified `/btw` Side Question Composer (Reuses Canonical `OrbitMacComposerPillShell` + `OrbitMacComposerTextViewBridge`)

struct OrbitSideQuestionRichComposerView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let palette: OrbitPalette
    let hostId: String
    let scopeMatchesActiveHost: Bool
    let validCwd: String?
    let storageKey: String
    let recentSessionFiles: [FfiSessionTouchedFile]
    let isBusy: Bool
    let focusNonce: Int
    var behindEvents: UInt64 = 0
    var hasMessages: Bool = false
    var isRefreshingSnapshot: Bool = false
    let onSubmit: (String) -> Void
    let onStop: () -> Void
    var onSyncContext: (() -> Void)? = nil
    var onPromote: ((Bool) -> Void)? = nil
    var onNewThread: (() -> Void)? = nil
    var onResetThread: (() -> Void)? = nil

    @State private var draftStore: OrbitMacScopedComposerDraftStore
    @State private var hydratedStorageKey: String
    @State private var draftPersistTask: Task<Void, Never>? = nil
    @State private var isEditorFocused: Bool = false
    @State private var isDropTargeted: Bool = false
    @State private var isWorkspacePickerOpen: Bool = false
    @State private var workspaceSearchQuery: String = ""
    @State private var localFocusNonce: Int = 0
    @State private var cursorRequest: OrbitComposerCursorRequest? = nil
    @State private var autocompleteState = OrbitMacComposerAutocompleteState()

    init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        palette: OrbitPalette,
        hostId: String,
        scopeMatchesActiveHost: Bool,
        validCwd: String?,
        storageKey: String,
        recentSessionFiles: [FfiSessionTouchedFile],
        isBusy: Bool,
        focusNonce: Int,
        behindEvents: UInt64 = 0,
        hasMessages: Bool = false,
        isRefreshingSnapshot: Bool = false,
        onSubmit: @escaping (String) -> Void,
        onStop: @escaping () -> Void,
        onSyncContext: (() -> Void)? = nil,
        onPromote: ((Bool) -> Void)? = nil,
        onNewThread: (() -> Void)? = nil,
        onResetThread: (() -> Void)? = nil
    ) {
        self.store = store
        self.preferences = preferences
        self.palette = palette
        self.hostId = hostId
        self.scopeMatchesActiveHost = scopeMatchesActiveHost
        self.validCwd = validCwd
        self.storageKey = storageKey
        self.recentSessionFiles = recentSessionFiles
        self.isBusy = isBusy
        self.focusNonce = focusNonce
        self.behindEvents = behindEvents
        self.hasMessages = hasMessages
        self.isRefreshingSnapshot = isRefreshingSnapshot
        self.onSubmit = onSubmit
        self.onStop = onStop
        self.onSyncContext = onSyncContext
        self.onPromote = onPromote
        self.onNewThread = onNewThread
        self.onResetThread = onResetThread
        let initialDraft = store.workbench.sideQuestionDraftByThreadKey[storageKey] ?? ""
        self._draftStore = State(
            initialValue: OrbitMacScopedComposerDraftStore(scopeKey: storageKey, initialText: initialDraft)
        )
        self._hydratedStorageKey = State(initialValue: storageKey)
    }

    private var combinedQuotes: [String] {
        var out: [String] = []
        if let legacy = store.workbench.pendingSideQuestionContextByThreadKey[storageKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !legacy.isEmpty
        {
            out.append(legacy)
        }
        for q in store.workbench.sideQuestionPendingQuotesByThreadKey[storageKey] ?? [] {
            let clean = q.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty && !out.contains(clean) {
                out.append(clean)
            }
        }
        return out
    }

    private var pendingAttachments: [OrbitSideQuestionAttachmentDraft] {
        store.workbench.sideQuestionPendingAttachmentsByThreadKey[storageKey] ?? []
    }

    private var activeOverride: OrbitSideQuestionModelOverride? {
        store.workbench.sideQuestionModelOverrideByThreadKey[storageKey]
    }

    private var availableCatalogs: [FfiProviderModelCatalog] {
        if !hostId.isEmpty,
           let hostCatalogs = store.fleet.hostDetailsById[hostId]?.providerCatalogs,
           !hostCatalogs.isEmpty
        {
            return hostCatalogs
        }
        if scopeMatchesActiveHost {
            if let activeHostCatalogs = store.fleet.activeHostDetail?.providerCatalogs, !activeHostCatalogs.isEmpty {
                return activeHostCatalogs
            }
            if !store.activeProviderCatalogs.isEmpty {
                return store.activeProviderCatalogs
            }
        }
        let standard: [FfiProviderKind] = [.claudeCode, .codex, .geminiCli, .antigravity]
        return standard.map { fallbackProviderCatalog(provider: $0) }
    }

    private var overrideProviderKind: FfiProviderKind? {
        guard let override = activeOverride, !override.isInherit,
              let slug = override.provider?.trimmingCharacters(in: .whitespacesAndNewlines),
              !slug.isEmpty else {
            return nil
        }
        return OrbitStageFailoverLogic.parseProviderKind(from: slug)
    }

    private var overridePillLabel: String {
        guard let override = activeOverride, !override.isInherit else {
            return OrbitL10n.tr("Inherit session")
        }
        let prov = override.provider.map { OrbitStageFailoverLogic.displayProviderLabel(for: $0) } ?? ""
        if let model = override.model, !model.isEmpty {
            return prov.isEmpty ? model : "\(prov) · \(model)"
        }
        return prov.isEmpty ? OrbitL10n.tr("Inherit session") : prov
    }

    var body: some View {
        let quotes = combinedQuotes
        let attachments = pendingAttachments
        let hasPayload = draftStore.hasNonWhitespaceText || !attachments.isEmpty
        let actionState = OrbitMacComposerLogic.resolveActionButtonState(
            hasPayload: hasPayload,
            isForegroundRunning: isBusy,
            isAwaitingPermission: false,
            isPersonalAgentSession: false,
            isSubmitting: false,
            activeTurnSendBehavior: .queue,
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
            EmptyView()
        } contextTray: {
            if !quotes.isEmpty || !attachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(quotes.enumerated()), id: \.offset) { _, snippet in
                            HStack(spacing: 5) {
                                Image(systemName: "text.quote")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(palette.fgMuted)
                                Text(snippet.replacingOccurrences(of: "\n", with: " "))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(palette.fgSecondary)
                                    .lineLimit(1)
                                    .frame(maxWidth: 160, alignment: .leading)
                                Button {
                                    removeQuote(snippet)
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

                        ForEach(attachments) { item in
                            let isImg = (item.mimeType ?? "").lowercased().hasPrefix("image/")
                            HStack(spacing: 5) {
                                Image(systemName: item.isWorkspaceFile ? "doc.text" : (isImg ? "photo" : "paperclip"))
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(palette.fgMuted)
                                Text(item.displayName)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(palette.fgPrimary)
                                    .lineLimit(1)
                                    .frame(maxWidth: 150, alignment: .leading)
                                Button {
                                    removeAttachment(id: item.id)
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
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 2)
            }
        } editorRow: {
            OrbitMacScopedComposerEditorHost(
                draftStore: draftStore,
                placeholderText: OrbitL10n.tr("Ask /btw without interrupting the active turn…"),
                readingFontSize: preferences.density.readingFontSize,
                contentFontFamily: preferences.fontFamilies.contentFontFamily,
                sendOnEnter: preferences.sendOnEnter,
                focusNonce: focusNonce &+ localFocusNonce,
                cursorRequest: cursorRequest,
                onTextEdited: {
                    draftStore.clearHistoryNavigation()
                    autocompleteState.clearDismissal()
                    scheduleDraftPersist(draftStore.text, forKey: storageKey)
                },
                onClearDismissal: {
                    autocompleteState.clearDismissal()
                },
                onActiveTokenChanged: { nextToken in
                    handleActiveTokenChanged(nextToken)
                },
                onEnterAction: { flags in
                    handleEnterKey(flags: flags)
                },
                onNavigationKey: handleAutocompleteNavigationKey,
                onEscapeKey: {
                    if autocompleteState.isVisible {
                        autocompleteState.dismissCurrent()
                        return true
                    }
                    return returnFocusToMainStageComposer()
                },
                onHistoryNavigate: handleHistoryNavigate,
                onDropFiles: attachLocalURLs,
                onDragTargetedChanged: { targeted in
                    if isDropTargeted != targeted {
                        isDropTargeted = targeted
                    }
                },
                onPasteImage: { pngData, filename in
                    attachInlineImageBytes(pngData: pngData, filename: filename)
                },
                onPasteTiffImage: { tiffData, filename in
                    if let rep = NSBitmapImageRep(data: tiffData),
                       let pngData = rep.representation(using: .png, properties: [:])
                    {
                        attachInlineImageBytes(pngData: pngData, filename: filename)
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
                        presentLocalAttachmentPicker()
                    } label: {
                        Label(OrbitL10n.tr("Attach Local File or Image…"), systemImage: "paperclip")
                    }

                    if let validCwd, !validCwd.isEmpty {
                        Button {
                            insertAtTrigger()
                        } label: {
                            Label(OrbitL10n.tr("Mention File (@)"), systemImage: "at")
                        }
                    }

                    Button {
                        pasteClipboardImage()
                    } label: {
                        Label(OrbitL10n.tr("Paste Clipboard Image"), systemImage: "photo.on.rectangle")
                    }

                    if let validCwd, !validCwd.isEmpty {
                        Button {
                            store.requestWorkspaceFiles(hostId: hostId, cwd: validCwd)
                            workspaceSearchQuery = ""
                            isWorkspacePickerOpen = true
                        } label: {
                            Label(OrbitL10n.tr("Attach Workspace File…"), systemImage: "folder.badge.plus")
                        }
                    }
                }

                if !recentSessionFiles.isEmpty {
                    Section(OrbitL10n.tr("Recent Session Files")) {
                        ForEach(recentSessionFiles, id: \.path) { touched in
                            Button {
                                attachWorkspaceFile(path: touched.path)
                            } label: {
                                Label(OrbitPathLogic.basename(touched.path), systemImage: "doc.text")
                            }
                        }
                    }
                }
            } label: {
                OrbitMacComposerAttachIconLabel()
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(OrbitL10n.tr("Attach file, image, or workspace context"))
            .popover(isPresented: $isWorkspacePickerOpen, arrowEdge: .top) {
                workspaceFilePickerPopover
            }

            Menu {
                Button {
                    store.workbench.sideQuestionModelOverrideByThreadKey.removeValue(forKey: storageKey)
                } label: {
                    HStack {
                        Text(OrbitL10n.tr("Inherit session"))
                        if activeOverride == nil || activeOverride?.isInherit == true {
                            Image(systemName: "checkmark")
                        }
                    }
                }

                Divider()

                ForEach(availableCatalogs, id: \.provider) { catalog in
                    let provSlug = OrbitStageFailoverLogic.wireProviderSlug(for: catalog.provider)
                    let provTitle = OrbitMacComposerLogic.providerDisplayName(catalog.provider)
                    Menu(provTitle) {
                        Button {
                            store.workbench.sideQuestionModelOverrideByThreadKey[storageKey] =
                                OrbitSideQuestionModelOverride(provider: provSlug, model: nil)
                        } label: {
                            Text(OrbitL10n.tr("Provider Default"))
                        }
                        if !catalog.models.isEmpty {
                            Divider()
                            ForEach(catalog.models, id: \.id) { spec in
                                Button {
                                    store.workbench.sideQuestionModelOverrideByThreadKey[storageKey] =
                                        OrbitSideQuestionModelOverride(provider: provSlug, model: spec.id)
                                } label: {
                                    Text(spec.label.isEmpty ? spec.id : spec.label)
                                }
                            }
                        }
                    }
                }
            } label: {
                OrbitMacComposerMenuPill {
                    if let kind = overrideProviderKind {
                        OrbitProviderIcon(provider: kind, size: 13)
                    } else {
                        Image(systemName: "cpu")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                    }
                    Text(overridePillLabel)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(
                            (activeOverride == nil || activeOverride?.isInherit == true)
                                ? palette.fgSecondary
                                : palette.fgPrimary
                        )
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                }
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(maxWidth: 210, alignment: .leading)
            .help(OrbitL10n.tr("Override provider or model for this /btw thread"))

            if onSyncContext != nil || onPromote != nil || onNewThread != nil || onResetThread != nil {
                Menu {
                    if let onSyncContext {
                        Button {
                            onSyncContext()
                        } label: {
                            let label = behindEvents > 0
                                ? OrbitL10n.fmt("Sync Latest Main Context (%llu new)", behindEvents)
                                : OrbitL10n.tr("Sync Latest Main Context")
                            Label(label, systemImage: "arrow.triangle.2.circlepath")
                        }
                        .disabled(isRefreshingSnapshot || isBusy || hostId.isEmpty)
                    }

                    if let onPromote, hasMessages {
                        Section(OrbitL10n.tr("Promote")) {
                            Button {
                                onPromote(false)
                            } label: {
                                Label(OrbitL10n.tr("Promote in Same Directory"), systemImage: "folder")
                            }
                            Button {
                                onPromote(true)
                            } label: {
                                Label(OrbitL10n.tr("Promote to New Git Worktree"), systemImage: "arrow.triangle.branch")
                            }
                        }
                    }

                    if let onNewThread {
                        Button {
                            onNewThread()
                        } label: {
                            Label(OrbitL10n.tr("New /btw Tab"), systemImage: "plus.bubble")
                        }
                    }

                    if let onResetThread {
                        Divider()
                        Button(role: .destructive) {
                            onResetThread()
                        } label: {
                            Label(OrbitL10n.tr("Reset Thread"), systemImage: "trash")
                        }
                        .disabled(!hasMessages || isBusy)
                    }
                } label: {
                    ZStack(alignment: .topTrailing) {
                        OrbitMacComposerMenuPill {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                        }
                        if behindEvents > 0 {
                            Circle()
                                .fill(palette.warning)
                                .frame(width: 5, height: 5)
                                .offset(x: -3, y: 4)
                        }
                    }
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(OrbitL10n.tr("Side Question Options"))
            }
        } toolbarRight: {
            OrbitMacComposerActionCircleButton(
                state: actionState,
                isVoiceRecording: false,
                onAction: {
                    if actionState.kind == .stop || actionState.kind == .paProcessing {
                        onStop()
                    } else {
                        submitNow()
                    }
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
        .onAppear {
            hydrateDraftIfNeeded(for: storageKey)
        }
        .onChange(of: storageKey) { oldKey, nextKey in
            flushDraftToStore(text: draftStore.text, forKey: oldKey)
            hydratedStorageKey = nextKey
            let persisted = store.workbench.sideQuestionDraftByThreadKey[nextKey] ?? ""
            draftStore.switchScope(to: nextKey, persistedRestore: persisted)
            autocompleteState.reset()
        }
        .onDisappear {
            draftPersistTask?.cancel()
            draftPersistTask = nil
            flushDraftToStore(text: draftStore.text, forKey: hydratedStorageKey)
        }
    }

    // MARK: - Autocomplete (`@` Workspace File Mentions)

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
        scheduleDraftPersist(updated, forKey: storageKey)
        localFocusNonce &+= 1
    }

    private func handleActiveTokenChanged(_ nextToken: OrbitComposerActiveToken?) {
        let effectiveToken = (nextToken?.trigger == .at) ? nextToken : nil
        let tokenChanged = autocompleteState.activeToken != effectiveToken
        autocompleteState.setActiveToken(effectiveToken)
        guard let effectiveToken else { return }
        if !tokenChanged && !autocompleteState.items.isEmpty {
            return
        }
        if let validCwd, !validCwd.isEmpty {
            store.requestWorkspaceFiles(hostId: hostId, cwd: validCwd)
        }
        let scopedFiles = store.workspaceFiles(hostId: hostId, cwd: validCwd)
        var hasher = Hasher()
        hasher.combine(scopedFiles.count)
        hasher.combine(scopedFiles.first)
        hasher.combine(scopedFiles.last)
        let filesVersion = UInt64(bitPattern: Int64(hasher.finalize()))
        autocompleteState.recomputeItems(
            for: effectiveToken,
            slashCommands: [],
            slashCommandsVersion: 0,
            workspaceFiles: scopedFiles,
            workspaceFilesVersion: filesVersion,
            sidebarSnapshotVersion: store.fleet.sidebarSnapshotVersion,
            agentHandlesProvider: { [] },
            isDraftSession: false,
            richContext: nil
        )
    }

    private func handleAutocompleteNavigationKey(_ keyCode: UInt16) -> Bool {
        guard let token = autocompleteState.activeToken, !autocompleteState.items.isEmpty else {
            return false
        }
        switch keyCode {
        case 126:
            autocompleteState.moveSelection(delta: -1)
            return true
        case 125:
            autocompleteState.moveSelection(delta: 1)
            return true
        case 48, 36, 76:
            let idx = autocompleteState.clampedSelectedIndex
            acceptCompletion(autocompleteState.items[idx], replacing: token)
            return true
        case 53:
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
        scheduleDraftPersist(applied.text, forKey: storageKey)
        if !item.keepsMenuOpenOnSelect {
            autocompleteState.reset()
        }
    }

    // MARK: - Draft Persistence

    private func hydrateDraftIfNeeded(for key: String) {
        hydratedStorageKey = key
        let persisted = store.workbench.sideQuestionDraftByThreadKey[key] ?? ""
        if draftStore.text != persisted {
            draftStore.text = persisted
        }
    }

    private func scheduleDraftPersist(_ text: String, forKey key: String) {
        draftPersistTask?.cancel()
        draftPersistTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 180_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            flushDraftToStore(text: text, forKey: key)
        }
    }

    private func flushDraftToStore(text: String, forKey key: String) {
        guard !key.isEmpty else { return }
        if text.isEmpty {
            if store.workbench.sideQuestionDraftByThreadKey[key] != nil {
                store.workbench.sideQuestionDraftByThreadKey.removeValue(forKey: key)
            }
        } else if store.workbench.sideQuestionDraftByThreadKey[key] != text {
            store.workbench.sideQuestionDraftByThreadKey[key] = text
        }
    }

    // MARK: - Workspace File Picker Popover

    @ViewBuilder
    private var workspaceFilePickerPopover: some View {
        let allFiles = store.workspaceFiles(hostId: hostId, cwd: validCwd)
        let phase = store.workspaceFilesPhase(hostId: hostId, cwd: validCwd)
        let query = workspaceSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered: [String] = {
            if query.isEmpty {
                return Array(allFiles.prefix(40))
            }
            return Array(allFiles.filter { $0.lowercased().contains(query) }.prefix(40))
        }()

        VStack(alignment: .leading, spacing: 8) {
            OrbitInspectorFilterBar(
                placeholder: OrbitL10n.tr("Filter workspace files…"),
                text: $workspaceSearchQuery,
                palette: palette
            )

            if filtered.isEmpty {
                Text(
                    phase == .loading
                        ? OrbitL10n.tr("Loading workspace files…")
                        : OrbitL10n.tr("No matching workspace files")
                )
                .font(.system(size: 11))
                .foregroundStyle(palette.fgMuted)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(filtered, id: \.self) { path in
                            Button {
                                attachWorkspaceFile(path: path)
                                isWorkspacePickerOpen = false
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: OrbitFileTreeModel.sfSymbolName(forFilename: OrbitPathLogic.basename(path)))
                                        .font(.system(size: 11))
                                        .foregroundStyle(palette.fgMuted)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(OrbitPathLogic.basename(path))
                                            .font(.system(size: 13, weight: .medium))
                                            .foregroundStyle(palette.fgPrimary)
                                            .lineLimit(1)
                                        Text(path)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(palette.fgFaint)
                                            .lineLimit(1)
                                            .truncationMode(.head)
                                    }
                                    Spacer()
                                }
                                .padding(.horizontal, 6)
                                .padding(.vertical, 4)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 220)
            }
        }
        .padding(10)
        .frame(width: 280)
        .background(palette.drawer)
    }

    // MARK: - Keyboard & Submit Handlers

    private func handleEnterKey(flags: NSEvent.ModifierFlags) -> Bool {
        let action = OrbitMacComposerLogic.resolveEnterAction(
            isReturnKey: true,
            metaKey: flags.contains(.command),
            ctrlKey: flags.contains(.control),
            shiftKey: flags.contains(.shift),
            altKey: flags.contains(.option),
            sendOnEnter: preferences.sendOnEnter,
            isTurnBusy: isBusy,
            activeTurnSendBehavior: .queue,
            isAwaitingPermission: false
        )
        guard action.submit else { return false }
        submitNow()
        return true
    }

    private func submitNow() {
        let trimmed = draftStore.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !pendingAttachments.isEmpty else { return }
        draftPersistTask?.cancel()
        draftPersistTask = nil
        autocompleteState.reset()
        draftStore.recordSubmittedPrompt(trimmed)
        flushDraftToStore(text: "", forKey: storageKey)
        onSubmit(trimmed)
    }

    private func returnFocusToMainStageComposer() -> Bool {
        guard !isBusy, draftStore.text.isEmpty, pendingAttachments.isEmpty else {
            return false
        }
        if let controller = (NSApp.keyWindow?.windowController as? MainWorkspaceWindowController)
            ?? (NSApp.mainWindow?.windowController as? MainWorkspaceWindowController)
        {
            controller.focusComposer()
            return true
        }
        return false
    }

    private func handleHistoryNavigate(_ delta: Int) -> Bool {
        guard !autocompleteState.isVisible else { return false }
        guard let nextText = draftStore.navigateHistory(delta: delta) else { return false }
        requestCursorMove(to: (nextText as NSString).length)
        scheduleDraftPersist(nextText, forKey: storageKey)
        return true
    }

    // MARK: - Quotes & Attachments

    private func removeQuote(_ snippet: String) {
        if let legacy = store.workbench.pendingSideQuestionContextByThreadKey[storageKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           legacy == snippet
        {
            store.workbench.pendingSideQuestionContextByThreadKey.removeValue(forKey: storageKey)
        }
        if var list = store.workbench.sideQuestionPendingQuotesByThreadKey[storageKey] {
            list.removeAll { $0.trimmingCharacters(in: .whitespacesAndNewlines) == snippet }
            if list.isEmpty {
                store.workbench.sideQuestionPendingQuotesByThreadKey.removeValue(forKey: storageKey)
            } else {
                store.workbench.sideQuestionPendingQuotesByThreadKey[storageKey] = list
            }
        }
    }

    private func removeAttachment(id: String) {
        guard var list = store.workbench.sideQuestionPendingAttachmentsByThreadKey[storageKey] else { return }
        list.removeAll { $0.id == id }
        if list.isEmpty {
            store.workbench.sideQuestionPendingAttachmentsByThreadKey.removeValue(forKey: storageKey)
        } else {
            store.workbench.sideQuestionPendingAttachmentsByThreadKey[storageKey] = list
        }
    }

    private func attachInlineImageBytes(pngData: Data, filename: String) {
        guard !pngData.isEmpty else { return }
        guard pngData.count <= OrbitMacComposerParityLogic.maxAttachmentUploadBytes else {
            store.showToast(OrbitL10n.tr("Attachment exceeds 50 MB upload limit"), style: .warning)
            return
        }
        var list = store.workbench.sideQuestionPendingAttachmentsByThreadKey[storageKey] ?? []
        let cleanName = filename.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "clipboard-\(Int(Date().timeIntervalSince1970)).png"
            : filename
        list.append(
            OrbitSideQuestionAttachmentDraft(
                displayName: cleanName,
                path: nil,
                mimeType: "image/png",
                isWorkspaceFile: false,
                inlineBytes: pngData
            )
        )
        store.workbench.sideQuestionPendingAttachmentsByThreadKey[storageKey] = list
    }

    private func pasteClipboardImage() {
        if let png = OrbitClipboardAndDropExtractor.extractClipboardPngData(), !png.isEmpty {
            attachInlineImageBytes(pngData: png, filename: "clipboard-\(Int(Date().timeIntervalSince1970)).png")
            return
        }
        store.showToast(OrbitL10n.tr("No image found on clipboard"), style: .info)
    }

    private func attachWorkspaceFile(path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var list = store.workbench.sideQuestionPendingAttachmentsByThreadKey[storageKey] ?? []
        guard !list.contains(where: { $0.path == trimmed && $0.isWorkspaceFile }) else { return }
        let ext = (trimmed as NSString).pathExtension
        let mime = ext.isEmpty ? nil : UTType(filenameExtension: ext)?.preferredMIMEType
        list.append(
            OrbitSideQuestionAttachmentDraft(
                displayName: OrbitPathLogic.basename(trimmed),
                path: trimmed,
                mimeType: mime,
                isWorkspaceFile: true
            )
        )
        store.workbench.sideQuestionPendingAttachmentsByThreadKey[storageKey] = list
    }

    private func attachLocalURLs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        var list = store.workbench.sideQuestionPendingAttachmentsByThreadKey[storageKey] ?? []
        for url in urls where url.isFileURL {
            let path = url.path
            guard !path.isEmpty, !list.contains(where: { $0.path == path && !$0.isWorkspaceFile }) else { continue }
            let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType
            list.append(
                OrbitSideQuestionAttachmentDraft(
                    displayName: url.lastPathComponent,
                    path: path,
                    mimeType: mime,
                    isWorkspaceFile: false
                )
            )
        }
        store.workbench.sideQuestionPendingAttachmentsByThreadKey[storageKey] = list
    }

    private func presentLocalAttachmentPicker() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.prompt = OrbitL10n.tr("Attach")
        let handleSelection: @MainActor (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, !panel.urls.isEmpty else { return }
            attachLocalURLs(panel.urls)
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

    private func handleDropProviders(_ providers: [NSItemProvider]) -> Bool {
        OrbitClipboardAndDropExtractor.extractDroppedItems(
            from: providers,
            allowInlineImages: true,
            onFileURLs: { urls in
                attachLocalURLs(urls)
            },
            onPngImage: { pngBytes, filename in
                attachInlineImageBytes(pngData: pngBytes, filename: filename)
            }
        )
    }
}
