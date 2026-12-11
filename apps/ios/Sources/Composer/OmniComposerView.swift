import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

private struct QueueRowAccessibilityActionsModifier: ViewModifier {
    let canMoveUp: Bool
    let canMoveDown: Bool
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onMergeNext: () -> Void

    func body(content: Content) -> some View {
        content
            .modifier(ConditionalAccessibilityAction(isEnabled: canMoveUp, label: OrbitL10n.tr("Move Up"), action: onMoveUp))
            .modifier(ConditionalAccessibilityAction(isEnabled: canMoveDown, label: OrbitL10n.tr("Move Down"), action: onMoveDown))
            .modifier(ConditionalAccessibilityAction(isEnabled: canMoveDown, label: OrbitL10n.tr("Merge with Next"), action: onMergeNext))
    }
}

private struct ConditionalAccessibilityAction: ViewModifier {
    let isEnabled: Bool
    let label: String
    let action: () -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if isEnabled {
            content.accessibilityAction(named: Text(label), action)
        } else {
            content
        }
    }
}

struct OmniComposerView: View {
    private static let controlVisualSize: CGFloat = 32
    private static let controlHitHeight: CGFloat = 44
    private static let rightActionHitSize: CGFloat = 48
    private static let queueRowMinHeight: CGFloat = 36
    private static let queueRowSpacing: CGFloat = 2
    private static let queueTrayVerticalPadding: CGFloat = 5
    private static let queueTrayHorizontalPadding: CGFloat = 6
    private static let queueReorderCoordSpace = "orbitQueueReorderSpace"

    @ObservedObject var store: OrbitIosStore
    let autocompleteHeightLimit: CGFloat
    @ObservedObject private var composer: OrbitComposerState

    @Environment(\.orbitPalette) private var palette
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .body) private var composerBodyPointSize: CGFloat = 15
    @State private var cursorUtf16Offset: Int = 0
    @State private var isPhotosPickerPresented: Bool = false
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var isCameraPickerPresented: Bool = false
    @State private var isFileImporterPresented: Bool = false
    @State private var expandedQueuedPromptId: String?
    @State private var queueRowHeights: [String: CGFloat] = [:]
    @State private var queueContentHeight: CGFloat = 0
    @State private var draggedQueueItemId: String?
    @State private var draggedQueueStartIndex: Int = 0
    @State private var draggedQueueTargetIndex: Int = 0
    @State private var draggedQueueOffsetY: CGFloat = 0
    @State private var settlingQueueItemId: String?
    @State private var settlingQueueOffsetY: CGFloat = 0
    @State private var settleQueueTask: Task<Void, Never>?
    @State private var settleQueueGeneration: UInt64 = 0
    @State private var lastQueueDragEndedAt: Date?
    @GestureState private var isQueueGestureActive: Bool = false
    @State private var isGoalEditorPresented = false
    @State private var isExtraDirsSheetPresented: Bool = false
    @State private var extraDirDraft: String = ""
    @State private var cachedSlashTrigger: SlashTriggerMatch?
    @State private var cachedMentionTrigger: MentionCache?
    @State private var mentionCache: MentionCache?
    @State private var selectedAutocompleteIndex: Int?
    @State private var dismissedTriggerSignature: String?
    @State private var isMounted = false
    @State private var pendingAttachmentImports: Set<UUID> = []
    @State private var attachmentImportTasks: [UUID: Task<Void, Never>] = [:]
    @State private var photoPickerScope: DraftScope?
    @State private var cameraPickerScope: DraftScope?
    @State private var fileImporterScope: DraftScope?
    @StateObject private var voiceController = OrbitVoiceDictationController()

    init(store: OrbitIosStore, autocompleteHeightLimit: CGFloat) {
        self.store = store
        self.autocompleteHeightLimit = autocompleteHeightLimit
        self._composer = ObservedObject(wrappedValue: store.composerState)
    }

    private var hasTrayItems: Bool {
        !composer.attachedContexts.isEmpty || !composer.quotedDiffSnippets.isEmpty
    }

    private var isAgentBusyForRightAction: Bool {
        !store.isActiveAgentPersonalAgent && store.isActiveAgentTurnBusy && store.selectedAgentId != nil
    }

    private var rightAction: OrbitComposerRightAction {
        OrbitComposerRightAction.resolve(
            isVoiceRecording: voiceController.isRecording,
            isAgentBusy: isAgentBusyForRightAction,
            canSend: store.canSubmitComposer
                || (store.selectedHostId != nil && !canSubmitAttachments)
        )
    }

    private var canSubmitAttachments: Bool {
        pendingAttachmentImports.isEmpty && store.canSubmitComposerWithAttachments
    }

    private var attachmentSubmissionWarning: String? {
        store.composerAttachmentWarning ?? (pendingAttachmentImports.isEmpty
            ? nil
            : OrbitL10n.tr("Importing attachments…"))
    }

    private func checkAttachmentSubmission() -> Bool {
        guard canSubmitAttachments else {
            if let warning = attachmentSubmissionWarning {
                store.showToast(warning, isWarning: store.hasFailedAttachments)
            }
            return false
        }
        return true
    }

    private var isComposerModalPresented: Bool {
        isCameraPickerPresented
            || isExtraDirsSheetPresented
            || isGoalEditorPresented
            || isPhotosPickerPresented
            || isFileImporterPresented
    }

    private var effectiveBusyDeliveryBehavior: OrbitComposerDeliveryBehavior {
        OrbitComposerDeliveryBehavior.resolveEffective(
            requested: composer.deliveryBehavior,
            isAwaitingDecision: store.isActiveAgentAwaitingDecision
        )
    }

    private struct DraftScope: Equatable {
        let hostId: String?
        let draftScopeKey: String
        let hostSelectionEpoch: UInt64
        let agentSelectionGeneration: UInt64
    }

    private var currentDraftScope: DraftScope {
        DraftScope(
            hostId: store.selectedHostId,
            draftScopeKey: store.composerDraftScopeKey,
            hostSelectionEpoch: store.hostSelectionEpoch,
            agentSelectionGeneration: store.stageSelectionGeneration
        )
    }

    private var sqliteScopeFingerprint: String {
        "\(store.selectedHostId ?? "")::\(store.selectedAgentId ?? "")::\(store.isCoreReady ? "1" : "0")"
    }

    private var placeholderText: String {
        store.isActiveAgentPersonalAgent
            ? OrbitL10n.tr("Message Personal Agent…")
            : OrbitL10n.tr("Ask anything, @ to mention, / for actions")
    }

    private var normalizedPermissionMode: FfiSessionMode {
        OrbitFormatters.normalizePermissionMode(store.selectedMode)
    }

    // MARK: - Inline `/` Slash & `@` Mention Detection (Cached Outside `body`)

    private struct SlashTriggerMatch: Equatable {
        let rangeLocationUtf16: Int
        let rangeLengthUtf16: Int
        let query: String
        let commands: [FfiSlashCommand]
    }

    private struct MentionCacheKey: Equatable {
        let query: String
        let draftScopeKey: String
        let activeCwd: String
        let workspaceId: String?
        let workspaceFilesCount: Int
        let hasGitReview: Bool

        func sameScope(as other: MentionCacheKey) -> Bool {
            draftScopeKey == other.draftScopeKey
                && activeCwd == other.activeCwd
                && workspaceId == other.workspaceId
        }
    }

    private func mentionKey(query: String) -> MentionCacheKey {
        MentionCacheKey(
            query: query, draftScopeKey: store.composerDraftScopeKey,
            activeCwd: store.activeCwd, workspaceId: store.composerWorkspaceId,
            workspaceFilesCount: store.workspaceFilesList.count,
            hasGitReview: store.gitReview != nil
        )
    }

    private struct MentionCache: Equatable {
        let key: MentionCacheKey
        let candidates: [FfiMentionCandidate]
    }

    private var clampedCursorUtf16: Int {
        min(max(0, cursorUtf16Offset), composer.text.utf16.count)
    }

    private func stringIndex(fromUtf16Offset utf16Offset: Int, in text: String) -> String.Index {
        let clamped = min(max(0, utf16Offset), text.utf16.count)
        var idx = text.utf16.index(text.utf16.startIndex, offsetBy: clamped)
        while idx > text.utf16.startIndex && idx.samePosition(in: text) == nil {
            idx = text.utf16.index(before: idx)
        }
        return idx.samePosition(in: text) ?? text.endIndex
    }

    private func triggerSignature(for trigger: OrbitComposerTrigger) -> String {
        "\(trigger.kind.rawValue):\(trigger.rangeLocationUtf16):\(trigger.rangeLengthUtf16):\(trigger.query)"
    }

    private func currentRawActiveTrigger() -> OrbitComposerTrigger? {
        guard composer.isFocused || store.hasDemoComposerLaunch else { return nil }
        return OrbitComposerLogic.findActiveTrigger(in: composer.text, cursorUtf16Offset: clampedCursorUtf16)
    }

    private func currentActiveMentionKey() -> MentionCacheKey? {
        guard let trigger = currentRawActiveTrigger(), trigger.kind == .mention else { return nil }
        return mentionKey(query: trigger.query)
    }

    private var autocompleteMaxHeight: CGFloat {
        let cap = autocompleteHeightLimit > 0
            ? autocompleteHeightLimit
            : (verticalSizeClass == .compact ? 88 : 116)
        let panelCap = cap - autocompleteTopPadding
        if verticalSizeClass == .compact {
            return min(88, panelCap)
        }
        if composer.text.contains("\n") || composer.text.utf16.count > 85 {
            return min(116, panelCap)
        }
        return min(176, panelCap)
    }

    private var autocompleteTopPadding: CGFloat {
        autocompleteHeightLimit > 0 ? min(OrbitSpacing.sm, autocompleteHeightLimit / 2) : OrbitSpacing.sm
    }

    private var isAutocompleteVisible: Bool {
        cachedSlashTrigger != nil || cachedMentionTrigger != nil
    }

    private var activeAutocompleteCount: Int {
        if let slash = cachedSlashTrigger { return slash.commands.count }
        if let mention = cachedMentionTrigger { return mention.candidates.count }
        return 0
    }

    private func clampSelectedAutocompleteIndex(for count: Int) {
        guard count > 0 else {
            if selectedAutocompleteIndex != nil { selectedAutocompleteIndex = nil }
            return
        }
        if let current = selectedAutocompleteIndex {
            if current >= count {
                selectedAutocompleteIndex = 0
            }
        }
    }

    private func clearAutocompleteState(clearMentionCache: Bool) {
        if cachedSlashTrigger != nil { cachedSlashTrigger = nil }
        if cachedMentionTrigger != nil { cachedMentionTrigger = nil }
        if clearMentionCache && mentionCache != nil { mentionCache = nil }
        if selectedAutocompleteIndex != nil { selectedAutocompleteIndex = nil }
        setAutocompleteActive(false)
    }

    private func refreshAutocompleteCache() {
        guard isMounted else { return }
        guard let trig = currentRawActiveTrigger() else {
            dismissedTriggerSignature = nil
            clearAutocompleteState(clearMentionCache: true)
            return
        }

        let signature = triggerSignature(for: trig)
        if let dismissed = dismissedTriggerSignature {
            if dismissed == signature {
                clearAutocompleteState(clearMentionCache: false)
                return
            }
            dismissedTriggerSignature = nil
        }

        switch trig.kind {
        case .slash:
            if cachedMentionTrigger != nil { cachedMentionTrigger = nil }
            if mentionCache != nil { mentionCache = nil }
            guard trig.query.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }) else {
                if cachedSlashTrigger != nil { cachedSlashTrigger = nil }
                selectedAutocompleteIndex = nil
                setAutocompleteActive(false)
                return
            }
            let commands = store.filterSlashCommands(query: trig.query)
            guard !commands.isEmpty,
                  Range(NSRange(location: trig.rangeLocationUtf16, length: trig.rangeLengthUtf16), in: composer.text) != nil else {
                if cachedSlashTrigger != nil { cachedSlashTrigger = nil }
                selectedAutocompleteIndex = nil
                setAutocompleteActive(false)
                return
            }
            let nextMatch = SlashTriggerMatch(
                rangeLocationUtf16: trig.rangeLocationUtf16,
                rangeLengthUtf16: trig.rangeLengthUtf16,
                query: trig.query,
                commands: commands
            )
            if cachedSlashTrigger?.query != nextMatch.query {
                selectedAutocompleteIndex = nil
            } else {
                clampSelectedAutocompleteIndex(for: commands.count)
            }
            if cachedSlashTrigger != nextMatch {
                cachedSlashTrigger = nextMatch
            }
            setAutocompleteActive(true)

        case .mention:
            if cachedSlashTrigger != nil { cachedSlashTrigger = nil }
            if store.workspaceFilesList.isEmpty {
                store.refreshWorkspaceFiles()
            }
            if store.gitReview == nil {
                store.refreshGitReview()
            }
            let key = mentionKey(query: trig.query)
            let hasValidRange = OrbitTokenReplacementLogic.mentionRange(
                in: composer.text,
                caretUTF16Offset: clampedCursorUtf16
            ) != nil

            // Stale-while-revalidate: retain same-scope results while ranking the next keystroke
            // to avoid destroying and flickering the mention panel on every character.
            if let existing = mentionCache, existing.key.sameScope(as: key) {
                if hasValidRange && !existing.candidates.isEmpty {
                    if cachedMentionTrigger != existing {
                        cachedMentionTrigger = existing
                    }
                    clampSelectedAutocompleteIndex(for: existing.candidates.count)
                    setAutocompleteActive(true)
                } else {
                    if cachedMentionTrigger != nil { cachedMentionTrigger = nil }
                    selectedAutocompleteIndex = nil
                    setAutocompleteActive(false)
                }
                if existing.key == key {
                    return
                }
            } else {
                mentionCache = nil
                if cachedMentionTrigger != nil { cachedMentionTrigger = nil }
                selectedAutocompleteIndex = nil
                setAutocompleteActive(false)
            }

            store.rankMentionCandidatesAsync(query: key.query, limit: 11) { candidates in
                guard isMounted, currentActiveMentionKey() == key else { return }
                let updated = MentionCache(key: key, candidates: candidates)
                mentionCache = updated
                let rangeStillValid = OrbitTokenReplacementLogic.mentionRange(
                    in: composer.text,
                    caretUTF16Offset: clampedCursorUtf16
                ) != nil
                if rangeStillValid && !candidates.isEmpty && dismissedTriggerSignature != signature {
                    cachedMentionTrigger = updated
                    clampSelectedAutocompleteIndex(for: candidates.count)
                    setAutocompleteActive(true)
                } else {
                    cachedMentionTrigger = nil
                    selectedAutocompleteIndex = nil
                    setAutocompleteActive(false)
                }
            }
        }
    }

    private func moveAutocompleteSelection(delta: Int) {
        let count = activeAutocompleteCount
        guard count > 0 else { return }
        if let current = selectedAutocompleteIndex {
            selectedAutocompleteIndex = (current + delta + count) % count
        } else {
            selectedAutocompleteIndex = delta >= 0 ? 0 : (count - 1)
        }
        OrbitHaptics.trigger(.selection)
    }

    private func confirmSelectedAutocomplete() {
        if let slash = cachedSlashTrigger, !slash.commands.isEmpty {
            let idx = selectedAutocompleteIndex.flatMap { slash.commands.indices.contains($0) ? $0 : nil } ?? 0
            executeSlashCommand(slash.commands[idx], trigger: slash)
        } else if let mention = cachedMentionTrigger, !mention.candidates.isEmpty {
            let idx = selectedAutocompleteIndex.flatMap { mention.candidates.indices.contains($0) ? $0 : nil } ?? 0
            OrbitHaptics.trigger(.selection)
            executeMentionSelect(mention.candidates[idx], key: mention.key)
        }
    }

    private func dismissAutocompletePanel() {
        if let trig = currentRawActiveTrigger() {
            dismissedTriggerSignature = triggerSignature(for: trig)
        }
        clearAutocompleteState(clearMentionCache: false)
    }

    private func setAutocompleteActive(_ active: Bool) {
        if composer.isAutocompleteActive != active { composer.isAutocompleteActive = active }
    }

    var body: some View {
        let activeQueuedList = store.activeQueuedPrompts
        let hasQueuedPrompts = !activeQueuedList.isEmpty
        let autocompleteKind: Int = cachedSlashTrigger != nil ? 1 : (cachedMentionTrigger != nil ? 2 : 0)

        VStack(alignment: .leading, spacing: 0) {
            Group {
                if let slashMatch = cachedSlashTrigger {
                    ComposerSlashCommandPanel(
                        commands: slashMatch.commands,
                        maxHeight: autocompleteMaxHeight,
                        selectedIndex: selectedAutocompleteIndex
                    ) { cmd in
                        executeSlashCommand(cmd, trigger: slashMatch)
                    }
                    .padding(.top, autocompleteTopPadding)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                } else if let mentionMatch = cachedMentionTrigger {
                    ComposerMentionPanel(
                        candidates: mentionMatch.candidates,
                        maxHeight: autocompleteMaxHeight,
                        selectedIndex: selectedAutocompleteIndex
                    ) { candidate in
                        executeMentionSelect(candidate, key: mentionMatch.key)
                    }
                    .padding(.top, autocompleteTopPadding)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(
                OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion),
                value: autocompleteKind
            )

            VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
                if !store.isActiveAgentPersonalAgent {
                    ComposerGoalShelfView(store: store, isEditing: $isGoalEditorPresented)
                }

                if hasQueuedPrompts {
                    queuedPromptsTray(activeQueuedList)
                        .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                }

                composerCard
                    .zIndex(1)
                    .photosPicker(
                        isPresented: $isPhotosPickerPresented,
                        selection: $selectedPhotoItems,
                        maxSelectionCount: 8,
                        matching: .images
                    )
                    .onChange(of: selectedPhotoItems) { items in
                        handlePickedPhotos(items)
                    }
            }
            .animation(
                OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion),
                value: hasQueuedPrompts
            )
            .padding(.top, OrbitSpacing.sm)
            .padding(.bottom, OrbitSpacing.sm)
            .background {
                GeometryReader { geo in
                    Color.clear.preference(key: StageComposerHeightKey.self, value: geo.size.height)
                }
            }
        }
        .background {
            Color.clear
                .fileImporter(
                    isPresented: $isFileImporterPresented,
                    allowedContentTypes: [.item],
                    allowsMultipleSelection: true
                ) { result in
                    handleImportedFiles(result)
                }
        }
        .sheet(isPresented: $isExtraDirsSheetPresented) {
            NavigationStack {
                List {
                    Section(OrbitL10n.tr("Add Extra Context Folder")) {
                        HStack {
                            TextField(OrbitL10n.tr("/path/to/extra-repo"), text: $extraDirDraft)
                                .font(OrbitTypography.code(.regular))
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            Button(OrbitL10n.tr("Add")) {
                                let clean = extraDirDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                                if !clean.isEmpty {
                                    store.addExtraDirectory(clean)
                                    extraDirDraft = ""
                                }
                            }
                            .frame(minHeight: OrbitSpacing.hitTarget)
                            .disabled(extraDirDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }

                    Section {
                        if store.activeExtraDirs.isEmpty {
                            Text(OrbitL10n.tr("No extra directories added for this session."))
                                .foregroundStyle(palette.fgMuted)
                        } else {
                            ForEach(store.activeExtraDirs, id: \.self) { dir in
                                HStack(spacing: OrbitSpacing.sm) {
                                    Text(dir)
                                        .font(OrbitTypography.code(.regular))
                                        .lineLimit(2)
                                        .truncationMode(.middle)
                                    Spacer(minLength: 4)
                                    Button(role: .destructive) {
                                        store.removeExtraDirectory(dir)
                                    } label: {
                                        Image(systemName: "trash")
                                            .foregroundStyle(palette.danger)
                                            .frame(
                                                minWidth: OrbitSpacing.hitTarget,
                                                minHeight: OrbitSpacing.hitTarget,
                                                alignment: .trailing
                                            )
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel(OrbitL10n.fmt("Remove %@", dir))
                                }
                                .frame(minHeight: OrbitSpacing.hitTarget)
                                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                    Button(role: .destructive) {
                                        store.removeExtraDirectory(dir)
                                    } label: {
                                        Label(OrbitL10n.tr("Remove"), systemImage: "trash")
                                    }
                                }
                            }
                        }
                    } header: {
                        Text(OrbitL10n.fmt("Active Extra Directories (%d)", store.activeExtraDirs.count))
                            .monospacedDigit()
                    }
                }
                .listStyle(.insetGrouped)
                .navigationTitle(OrbitL10n.tr("Extra Directories"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(OrbitL10n.tr("Done")) { isExtraDirsSheetPresented = false }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(palette.canvas)
            .environment(\.orbitPalette, palette)
            .presentationBackground(palette.canvas)
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
            .onChange(of: currentDraftScope) { _ in
                extraDirDraft = ""
                isExtraDirsSheetPresented = false
            }
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .fullScreenCover(isPresented: $isCameraPickerPresented) {
            CameraPickerView { image in
                handleCapturedPhoto(image, scope: cameraPickerScope)
            }
            .ignoresSafeArea()
        }
        .onChange(of: isComposerModalPresented) { presented in
            store.isComposerModalPresented = presented
        }
        #if DEBUG
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            if let endFrame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect {
                OrbitPerfProbe.shared.record(event: "keyboard_will_change", detail: [
                    "end_y": Double(endFrame.minY),
                    "height": Double(endFrame.height)
                ])
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            OrbitPerfProbe.shared.record(event: "keyboard_will_hide")
        }
        #endif
        .onAppear {
            isMounted = true
            composer.syncDefaultDeliveryBehaviorFromDefaults()
            composer.bindSqliteStore(store)
            composer.activateSqliteDraftScope(
                hostId: store.selectedHostId,
                agentId: store.selectedAgentId,
                store: store
            )
            cursorUtf16Offset = composer.text.utf16.count
            refreshAutocompleteCache()
        }
        .onDisappear {
            isMounted = false
            resetQueueDragState()
            cancelAllAttachmentImports(notifyScopeChange: false)
            clearAutocompleteState(clearMentionCache: true)
            composer.flushSqliteDraftNow(store: store)
            voiceController.invalidate()
            store.isComposerModalPresented = false
        }
        .onChange(of: currentDraftScope) { _ in
            dismissedTriggerSignature = nil
            clearAutocompleteState(clearMentionCache: true)
            voiceController.invalidate()
            cancelAllAttachmentImports(notifyScopeChange: true)
            expandedQueuedPromptId = nil
            resetQueueDragState()
            queueRowHeights.removeAll()
            queueContentHeight = 0
            refreshAutocompleteCache()
        }
        .onChange(of: store.activeQueuedPrompts.map(\.id)) { ids in
            let idSet = Set(ids)
            if let expandedId = expandedQueuedPromptId, !idSet.contains(expandedId) {
                expandedQueuedPromptId = nil
            }
            if !queueRowHeights.isEmpty {
                queueRowHeights = queueRowHeights.filter { idSet.contains($0.key) }
            }
            if let activeId = draggedQueueItemId {
                let liveIdx = ids.firstIndex(of: activeId)
                if liveIdx == nil || ids.count < 2 || liveIdx != draggedQueueStartIndex {
                    resetQueueDragState()
                }
            }
            if ids.isEmpty {
                queueContentHeight = 0
            }
        }
        .onChange(of: isQueueGestureActive) { active in
            // System gesture cancellation (e.g. incoming call, scroll conflict, sheet dismiss)
            // must discard the drag safely rather than committing an unintended reorder.
            if !active && draggedQueueItemId != nil {
                resetQueueDragState()
            }
        }
        .onChange(of: sqliteScopeFingerprint) { _ in
            composer.activateSqliteDraftScope(
                hostId: store.selectedHostId,
                agentId: store.selectedAgentId,
                store: store
            )
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background || phase == .inactive {
                if voiceController.isRecording {
                    voiceController.stopRecording(discard: false)
                }
                resetQueueDragState()
                composer.flushSqliteDraftNow(store: store)
            }
        }
        .onChange(of: composer.text) { newText in
            let utf16Len = newText.utf16.count
            if !composer.isFocused || cursorUtf16Offset > utf16Len {
                cursorUtf16Offset = utf16Len
            }
            promoteTrailingSpaceSlashDirectiveIfNeeded(in: newText)
        }
        .onChange(
            of: "\(composer.text.utf16.count):\(composer.text.hashValue):\(cursorUtf16Offset):\(store.activeCwd):\(store.composerWorkspaceId ?? ""):\(store.workspaceFilesList.count):\(store.gitReview != nil ? 1 : 0)"
        ) { _ in
            refreshAutocompleteCache()
        }
    }

    private func collapseStrippedToken(before: String, after: String) -> (text: String, cursorUtf16: Int) {
        var beforeEnd = before.endIndex
        while beforeEnd > before.startIndex {
            let prev = before.index(before: beforeEnd)
            let ch = before[prev]
            if ch == " " || ch == "\t" {
                beforeEnd = prev
            } else {
                break
            }
        }
        var afterStart = after.startIndex
        while afterStart < after.endIndex {
            let ch = after[afterStart]
            if ch == " " || ch == "\t" {
                afterStart = after.index(after: afterStart)
            } else {
                break
            }
        }
        let cleanBefore = before[..<beforeEnd]
        let cleanAfter = after[afterStart...]
        if cleanBefore.isEmpty {
            return (String(cleanAfter), 0)
        }
        if cleanAfter.isEmpty {
            return (String(cleanBefore), cleanBefore.utf16.count)
        }
        return ("\(cleanBefore) \(cleanAfter)", cleanBefore.utf16.count + 1)
    }

    private func promoteTrailingSpaceSlashDirectiveIfNeeded(in text: String) {
        // Never auto-rewrite and echo back a remote-synced draft typed on another device.
        guard composer.slashDirective == nil, !text.isEmpty, !composer.isActiveDraftFromRemote else { return }
        let safeUtf16 = min(max(0, cursorUtf16Offset), text.utf16.count)
        guard safeUtf16 > 0 else { return }
        let endIdx = stringIndex(fromUtf16Offset: safeUtf16, in: text)
        let before = String(text[..<endIdx])
        guard before.hasSuffix(" ") else { return }

        let withoutTrailingSpace = String(before.dropLast())
        let tokenStart = withoutTrailingSpace.lastIndex(where: { $0.isWhitespace })
            .map { withoutTrailingSpace.index(after: $0) }
            ?? withoutTrailingSpace.startIndex
        // Only promote leading slash directives; mid-sentence `/goal ` stays plain text.
        guard withoutTrailingSpace[..<tokenStart].allSatisfy({ $0.isWhitespace }) else { return }
        let token = String(withoutTrailingSpace[tokenStart...]).lowercased()
        guard token.hasPrefix("/"),
              let directive = OrbitSlashDirective(rawValue: String(token.dropFirst())) else {
            return
        }
        if directive == .compact && (store.isDraftNewSession || store.selectedAgentId == nil) {
            return
        }
        let collapsed = collapseStrippedToken(
            before: String(withoutTrailingSpace[..<tokenStart]),
            after: String(text[endIdx...])
        )
        composer.text = collapsed.text
        cursorUtf16Offset = collapsed.cursorUtf16
        store.applyQuickWorkflow(directive)
    }

    private func executeSlashCommand(_ cmd: FfiSlashCommand, trigger: SlashTriggerMatch) {
        let text = composer.text
        guard let tokenRange = Range(
            NSRange(location: trigger.rangeLocationUtf16, length: trigger.rangeLengthUtf16),
            in: text
        ) else {
            clearAutocompleteState(clearMentionCache: false)
            return
        }
        let collapsed = collapseStrippedToken(
            before: String(text[..<tokenRange.lowerBound]),
            after: String(text[tokenRange.upperBound...])
        )
        composer.text = collapsed.text
        cursorUtf16Offset = collapsed.cursorUtf16
        selectedAutocompleteIndex = nil

        switch cmd.id {
        case "plan":
            let remaining = collapsed.text.trimmingCharacters(in: .whitespacesAndNewlines)
            store.applySessionMode(.plan)
            composer.slashDirective = .plan
            if !remaining.isEmpty {
                composer.text = remaining
                cursorUtf16Offset = remaining.utf16.count
            }
        case "goal":
            let remaining = collapsed.text.trimmingCharacters(in: .whitespacesAndNewlines)
            switch OrbitGoalSlashCommandLogic.classify(rawText: remaining, explicitDirectiveRaw: "goal") {
            case .clear:
                composer.text = ""
                cursorUtf16Offset = 0
                composer.slashDirective = nil
                if let active = store.activeGoalRunForSelectedAgent {
                    store.controlGoal(goalId: active.goalId, action: .cancel)
                } else {
                    store.showToast(OrbitL10n.tr("No active goal on this session"), isWarning: true)
                }
                return
            case .edit:
                composer.text = ""
                cursorUtf16Offset = 0
                composer.slashDirective = nil
                store.requestEditActiveGoal()
                return
            case .inspect, .start, .none:
                composer.slashDirective = .goal
                if !remaining.isEmpty {
                    composer.text = remaining
                    cursorUtf16Offset = remaining.utf16.count
                }
            }
        case "review":
            store.applyQuickWorkflow(.review)
        case "compact":
            if !store.isDraftNewSession && store.selectedAgentId != nil {
                store.applyQuickWorkflow(.compact)
            } else {
                store.hapticWarning()
                store.showToast(OrbitL10n.tr("Start an active session first to compact context"), isWarning: true)
            }
        case "orbit", "orbit-handoff", "orbit-committee", "orbit-advisor":
            if let dir = OrbitSlashDirective(rawValue: cmd.id) {
                store.applyQuickWorkflow(dir)
            }
        case "ask", "supervised":
            store.applySessionMode(.default)
        case "auto":
            store.applySessionMode(.auto)
        case "edits":
            store.applySessionMode(.acceptEdits)
        case "fast":
            if store.currentComposerSupportsFastMode {
                store.setFastMode(!store.fastModeEnabled)
            } else {
                store.hapticWarning()
                store.showToast(OrbitL10n.tr("Fast Mode is not supported by this model"), isWarning: true)
            }
        case "full":
            store.applySessionMode(.fullAccess)
        case "diff":
            store.openGitDiff()
        case "files":
            store.openWorkspaceFiles()
        case "btw":
            let remaining = collapsed.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !remaining.isEmpty {
                composer.text = ""
                cursorUtf16Offset = 0
                store.openSideQuestion(prefillAndSubmit: remaining)
            } else {
                store.openSideQuestion()
            }
            return
        case "terminal":
            store.openTerminal()
        case "new":
            store.startNewSessionDraft()
        case "settings":
            store.presentSheetSafely(.settings)
        default:
            break
        }
        store.requestComposerFocus()
        store.hapticLight()
    }

    private func executeMentionSelect(_ candidate: FfiMentionCandidate, key: MentionCacheKey) {
        let text = composer.text
        guard let currentKey = currentActiveMentionKey(),
              currentKey.sameScope(as: key),
              let cache = mentionCache,
              cache.key.sameScope(as: key),
              cache.candidates.contains(candidate),
              let range = OrbitTokenReplacementLogic.mentionRange(in: text, caretUTF16Offset: clampedCursorUtf16),
              let tokenRange = Range(range, in: text) else { return }
        let beforeAt = String(text[..<tokenRange.lowerBound])
        let afterToken = String(text[tokenRange.upperBound...])
        selectedAutocompleteIndex = nil

        func insertInlineToken(_ token: String, appendTrailingSpace: Bool = true) {
            let needsLeadingSpace = !beforeAt.isEmpty && !(beforeAt.last?.isWhitespace ?? true)
            let needsTrailingSpace = appendTrailingSpace
                && (afterToken.isEmpty || afterToken.first == " " || afterToken.first == "\t")
            let inserted = "\(needsLeadingSpace ? " " : "")\(token)\(needsTrailingSpace ? " " : "")"
            let trimmedAfter = appendTrailingSpace
                ? String(afterToken.drop(while: { $0 == " " || $0 == "\t" }))
                : afterToken
            composer.text = "\(beforeAt)\(inserted)\(trimmedAfter)"
            cursorUtf16Offset = beforeAt.utf16.count + inserted.utf16.count
            store.requestComposerFocus()
        }

        switch candidate.kind {
        case "file":
            let path = candidate.filePath.isEmpty ? candidate.key : candidate.filePath
            let token = path.contains("/")
                ? "@\(path)"
                : (candidate.tokenLabel.isEmpty ? "@\(candidate.title)" : candidate.tokenLabel)
            store.registerInlineMention(token: token, item: .file(path: path))
            insertInlineToken(token)
        case "git_diff":
            store.refreshGitReview()
            let token = candidate.tokenLabel.isEmpty ? "@working-diff" : candidate.tokenLabel
            store.registerInlineMention(token: token, item: .gitDiff(staged: false, label: candidate.title))
            insertInlineToken(token)
        case "staged":
            store.setGitStagedFilter(true)
            let token = candidate.tokenLabel.isEmpty ? "@staged-diff" : candidate.tokenLabel
            store.registerInlineMention(token: token, item: .gitDiff(staged: true, label: candidate.title))
            insertInlineToken(token)
        case "peer", "all", "workspace_peer", "folder", "web", "path_rule", "pr":
            let token = candidate.tokenLabel.isEmpty ? "@\(candidate.title)" : candidate.tokenLabel
            insertInlineToken(token)
        case "folder_hint", "web_hint":
            let token = candidate.tokenLabel.isEmpty ? "@\(candidate.title):" : candidate.tokenLabel
            insertInlineToken(token, appendTrailingSpace: false)
        case "terminal":
            if let snap = store.captureTerminalSnapshotText() {
                let token = candidate.tokenLabel.isEmpty ? "@terminal" : candidate.tokenLabel
                store.registerInlineMention(token: token, item: .terminalOutput(label: candidate.title, content: snap))
                insertInlineToken(token)
            } else {
                let collapsed = collapseStrippedToken(before: beforeAt, after: afterToken)
                composer.text = collapsed.text
                cursorUtf16Offset = collapsed.cursorUtf16
                store.requestComposerFocus()
                store.showToast(OrbitL10n.tr("No active terminal output yet"), isWarning: true)
            }
        default:
            break
        }
    }

    // MARK: - Queued Prompts Tray (Headerless Desktop / HarmonyOS Parity + Inline Drag Reorder)

    private struct QueuedRowBadge: Identifiable {
        let id: String
        let kind: String
        let label: String
        let sfSymbol: String?
    }

    private func queuedPromptsTray(_ queuedList: [QueuedPromptItem]) -> some View {
        let awaitingDecision = store.isActiveAgentAwaitingDecision
        let canSafelyFlush = store.canSafelyFlushActiveQueuedPrompts
        let isPersonalAgent = store.isActiveAgentPersonalAgent
        let maxListHeight: CGFloat = verticalSizeClass == .compact ? 96 : 156
        let fallbackHeight =
            CGFloat(queuedList.count) * Self.queueRowMinHeight
            + CGFloat(max(0, queuedList.count - 1)) * Self.queueRowSpacing
            + Self.queueTrayVerticalPadding * 2
        let measuredOrFallback = queueContentHeight > 1 ? queueContentHeight : fallbackHeight
        let resolvedHeight = min(maxListHeight, measuredOrFallback)
        let isDraggingQueue = draggedQueueItemId != nil
        let canScrollTray = measuredOrFallback > maxListHeight + 1
        let canReorder = queuedList.count > 1

        return ScrollViewReader { trayProxy in
            ScrollView(.vertical, showsIndicators: canScrollTray) {
                VStack(alignment: .leading, spacing: Self.queueRowSpacing) {
                    queuedPromptRows(
                        queuedList,
                        awaitingDecision: awaitingDecision,
                        canSafelyFlush: canSafelyFlush,
                        isPersonalAgent: isPersonalAgent,
                        isDraggingQueue: isDraggingQueue
                    )
                }
                .padding(.horizontal, Self.queueTrayHorizontalPadding)
                .padding(.vertical, Self.queueTrayVerticalPadding)
                .coordinateSpace(name: Self.queueReorderCoordSpace)
                .background {
                    GeometryReader { geo in
                        Color.clear
                            .onAppear { queueContentHeight = geo.size.height }
                            .onChange(of: geo.size.height) { newHeight in
                                if abs(newHeight - queueContentHeight) > 0.5 {
                                    queueContentHeight = newHeight
                                }
                            }
                    }
                }
            }
            .onChange(of: draggedQueueTargetIndex) { targetIdx in
                guard canScrollTray, draggedQueueItemId != nil, queuedList.indices.contains(targetIdx) else { return }
                let targetId = queuedList[targetIdx].id
                OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                    trayProxy.scrollTo(targetId)
                }
            }
        }
        .frame(height: resolvedHeight)
        .scrollDisabled(isDraggingQueue || !canScrollTray)
        .scrollDismissesKeyboard(.never)
        .orbitExcludeFromDrawerSwipe(canReorder)
        .background(palette.elevated)
        .clipShape(RoundedRectangle(cornerRadius: OrbitDockMetrics.compactCardOuterRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: OrbitDockMetrics.compactCardOuterRadius, style: .continuous)
                .strokeBorder(
                    palette.borderDefault,
                    lineWidth: OrbitDockMetrics.cardBorderWidth(isDark: palette.isDark)
                )
        )
        .shadow(
            color: OrbitDockMetrics.cardShadowColor(palette: palette),
            radius: OrbitDockMetrics.cardShadowRadius,
            y: OrbitDockMetrics.cardShadowY
        )
    }

    private func queuedPromptRows(
        _ queuedList: [QueuedPromptItem],
        awaitingDecision: Bool,
        canSafelyFlush: Bool,
        isPersonalAgent: Bool,
        isDraggingQueue: Bool
    ) -> some View {
        let canReorder = queuedList.count > 1
        let draggedHeight: Double = {
            guard let activeId = draggedQueueItemId else { return Double(Self.queueRowMinHeight) }
            return Double(queueRowHeights[activeId] ?? Self.queueRowMinHeight)
        }()

        return ForEach(Array(queuedList.enumerated()), id: \.element.id) { idx, item in
            queuedPromptRow(
                item: item,
                idx: idx,
                totalCount: queuedList.count,
                canReorder: canReorder,
                draggedHeight: draggedHeight,
                awaitingDecision: awaitingDecision,
                canSafelyFlush: canSafelyFlush,
                isPersonalAgent: isPersonalAgent,
                isDraggingQueue: isDraggingQueue
            )
        }
    }

    private func queuedPromptRow(
        item: QueuedPromptItem,
        idx: Int,
        totalCount: Int,
        canReorder: Bool,
        draggedHeight: Double,
        awaitingDecision: Bool,
        canSafelyFlush: Bool,
        isPersonalAgent: Bool,
        isDraggingQueue: Bool
    ) -> some View {
        let isDragged = draggedQueueItemId == item.id
        let isSettling = settlingQueueItemId == item.id
        let isExpanded = expandedQueuedPromptId == item.id
        let trimmedPrompt = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let totalImages = queuedImageTotalCount(for: item)
        let otherBadges = queuedOtherBadges(for: item)
        let rowOffsetY = resolvedQueueRowOffsetY(
            index: idx,
            isDragged: isDragged,
            isSettling: isSettling,
            isDraggingQueue: isDraggingQueue,
            draggedHeight: draggedHeight
        )
        let isElevated = isDragged || isSettling
        let liftedFill: Color = isElevated
            ? (palette.isDark ? palette.recessed : palette.elevated)
            : .clear
        let liftedShadow: Color = isElevated
            ? (palette.isDark ? Color.black.opacity(0.36) : palette.fgPrimary.opacity(0.12))
            : .clear

        return HStack(alignment: isExpanded ? .top : .center, spacing: 6) {
            queuedPromptLeadingHandle(item: item, canReorder: canReorder, isDragged: isElevated)
            queuedPromptContentArea(
                item: item,
                canReorder: canReorder,
                isExpanded: isExpanded,
                trimmedPrompt: trimmedPrompt,
                totalImages: totalImages,
                otherBadges: otherBadges
            )
            queuedPromptTrailingActions(
                item: item,
                awaitingDecision: awaitingDecision,
                canSafelyFlush: canSafelyFlush,
                isPersonalAgent: isPersonalAgent,
                isDraggingQueue: isDraggingQueue
            )
            .layoutPriority(2)
        }
        .id(item.id)
        .padding(.leading, canReorder ? 0 : 6)
        .padding(.trailing, 2)
        .frame(minHeight: Self.queueRowMinHeight)
        .background {
            GeometryReader { geo in
                Color.clear
                    .onAppear { queueRowHeights[item.id] = geo.size.height }
                    .onChange(of: geo.size.height) { newHeight in
                        if abs((queueRowHeights[item.id] ?? 0) - newHeight) > 0.5 {
                            queueRowHeights[item.id] = newHeight
                        }
                    }
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(liftedFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(isElevated ? palette.borderDefault : Color.clear, lineWidth: 0.75)
        )
        .shadow(color: liftedShadow, radius: isElevated ? 10 : 0, y: isElevated ? 4 : 0)
        .scaleEffect(isDragged && !reduceMotion ? 1.015 : 1.0)
        .offset(y: rowOffsetY)
        .zIndex(isDragged ? 10 : (isSettling ? 5 : 0))
        .modifier(
            QueueRowAccessibilityActionsModifier(
                canMoveUp: idx > 0,
                canMoveDown: idx + 1 < totalCount,
                onMoveUp: { store.moveQueuedPrompt(fromIndex: idx, toIndex: idx - 1) },
                onMoveDown: { store.moveQueuedPrompt(fromIndex: idx, toIndex: idx + 1) },
                onMergeNext: { store.mergeQueuedPromptWithNext(item) }
            )
        )
    }

    private func resolvedQueueRowOffsetY(
        index: Int,
        isDragged: Bool,
        isSettling: Bool,
        isDraggingQueue: Bool,
        draggedHeight: Double
    ) -> CGFloat {
        if isDragged { return draggedQueueOffsetY }
        if isSettling { return settlingQueueOffsetY }
        guard isDraggingQueue else { return 0 }
        return CGFloat(
            OrbitQueueReorderLogic.neighborOffsetY(
                forIndex: index,
                fromIndex: draggedQueueStartIndex,
                targetIndex: draggedQueueTargetIndex,
                draggedRowHeight: draggedHeight,
                rowSpacing: Double(Self.queueRowSpacing)
            )
        )
    }

    @ViewBuilder
    private func queuedPromptLeadingHandle(
        item: QueuedPromptItem,
        canReorder: Bool,
        isDragged: Bool
    ) -> some View {
        if canReorder {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isDragged ? palette.fgPrimary : palette.fgMuted)
                .frame(width: 34, height: Self.queueRowMinHeight)
                .contentShape(Rectangle())
                .highPriorityGesture(
                    DragGesture(minimumDistance: 3, coordinateSpace: .named(Self.queueReorderCoordSpace))
                        .updating($isQueueGestureActive) { _, state, _ in
                            state = true
                        }
                        .onChanged { value in
                            updateQueueDrag(
                                itemId: item.id,
                                rawTranslationY: value.translation.height
                            )
                        }
                        .onEnded { _ in
                            finishQueueDrag()
                        }
                )
                .accessibilityHidden(true)
        } else {
            Image(systemName: "arrow.turn.down.right")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(palette.fgFaint)
                .frame(width: 18, height: Self.queueRowMinHeight)
                .accessibilityHidden(true)
        }
    }

    private func queuedPromptContentArea(
        item: QueuedPromptItem,
        canReorder: Bool,
        isExpanded: Bool,
        trimmedPrompt: String,
        totalImages: Int,
        otherBadges: [QueuedRowBadge]
    ) -> some View {
        let visibleOtherBadges = Array(otherBadges.prefix(2))
        let hiddenOtherCount = max(0, otherBadges.count - visibleOtherBadges.count)
        let hasPromptText = !trimmedPrompt.isEmpty

        return HStack(alignment: isExpanded ? .top : .center, spacing: 6) {
            if totalImages > 0 {
                queuedImageThumbsStrip(for: item)
                    .padding(.top, isExpanded ? 1 : 0)
            }

            ForEach(visibleOtherBadges) { badge in
                queuedPromptBadgePill(badge, hasPromptText: hasPromptText)
            }

            if hiddenOtherCount > 0 {
                Text("+\(hiddenOtherCount)")
                    .font(OrbitTypography.code(.medium))
                    .monospacedDigit()
                    .foregroundStyle(palette.fgMuted)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(palette.recessed, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    .fixedSize()
            }

            if hasPromptText {
                Text(trimmedPrompt)
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(isExpanded ? 20 : 1)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: isExpanded)
                    .frame(minWidth: 36, maxWidth: .infinity, alignment: .leading)
            } else if otherBadges.isEmpty && totalImages > 0 {
                Text(
                    totalImages == 1
                        ? OrbitL10n.tr("composer.imageCountOne")
                        : OrbitL10n.fmtKey("composer.imageCountMany", defaultValue: "%d images", totalImages)
                )
                .font(OrbitTypography.meta(.regular))
                .foregroundStyle(palette.fgSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(minWidth: 36, maxWidth: .infinity, alignment: .leading)
            } else if otherBadges.isEmpty {
                Text(item.summaryPreview)
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(minWidth: 36, maxWidth: .infinity, alignment: .leading)
            } else {
                Spacer(minLength: 0)
            }
        }
        .padding(.vertical, isExpanded ? 9 : 0)
        .frame(minHeight: Self.queueRowMinHeight, alignment: isExpanded ? .topLeading : .leading)
        .contentShape(Rectangle())
        .onTapGesture {
            guard hasPromptText, draggedQueueItemId == nil else { return }
            if let endedAt = lastQueueDragEndedAt, Date().timeIntervalSince(endedAt) < 0.22 {
                return
            }
            withAnimation(reduceMotion ? nil : OrbitMotion.ui) {
                expandedQueuedPromptId = isExpanded ? nil : item.id
            }
            store.hapticSelection()
        }
        .simultaneousGesture(
            LongPressGesture(minimumDuration: OrbitSpacing.longPressDuration)
                .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.queueReorderCoordSpace)))
                .updating($isQueueGestureActive) { value, state, _ in
                    if case .second(true, _) = value {
                        state = true
                    }
                }
                .onChanged { value in
                    guard canReorder else { return }
                    if case let .second(true, drag) = value {
                        updateQueueDrag(
                            itemId: item.id,
                            rawTranslationY: drag?.translation.height ?? 0
                        )
                    }
                }
                .onEnded { value in
                    switch value {
                    case .second(true, _):
                        finishQueueDrag()
                    default:
                        if draggedQueueItemId == item.id {
                            resetQueueDragState()
                        }
                    }
                },
            including: canReorder ? .gesture : .none
        )
        .accessibilityHint(
            hasPromptText
                ? OrbitL10n.tr(isExpanded ? "Collapse queued prompts" : "Expand queued prompts")
                : ""
        )
    }

    @ViewBuilder
    private func queuedPromptBadgePill(_ badge: QueuedRowBadge, hasPromptText: Bool) -> some View {
        if badge.kind == "slash" {
            HStack(spacing: 3) {
                if let symbol = badge.sfSymbol {
                    Image(systemName: symbol)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(palette.primary)
                        .accessibilityHidden(true)
                }
                Text(badge.label)
                    .font(OrbitTypography.code(.medium))
                    .foregroundStyle(palette.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: 96, alignment: .leading)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                palette.primary.opacity(palette.isDark ? 0.18 : 0.10),
                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
            )
            .layoutPriority(0.5)
        } else {
            HStack(spacing: 3) {
                if let symbol = badge.sfSymbol {
                    Image(systemName: symbol)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                        .accessibilityHidden(true)
                }
                Text(badge.label)
                    .font(OrbitTypography.code(.regular))
                    .foregroundStyle(palette.fgSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: hasPromptText ? 88 : 160, alignment: .leading)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(palette.recessed, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .layoutPriority(0.5)
        }
    }

    private func queuedPromptTrailingActions(
        item: QueuedPromptItem,
        awaitingDecision: Bool,
        canSafelyFlush: Bool,
        isPersonalAgent: Bool,
        isDraggingQueue: Bool
    ) -> some View {
        HStack(spacing: 2) {
            if !isPersonalAgent {
                if awaitingDecision {
                    Text(OrbitL10n.tr("Waiting"))
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.fgMuted)
                        .padding(.horizontal, 6)
                        .fixedSize()
                } else if !canSafelyFlush {
                    Text(OrbitL10n.tr("Queued"))
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.fgMuted)
                        .padding(.horizontal, 6)
                        .fixedSize()
                } else {
                    let isSteerAction = store.isActiveAgentTurnBusy
                    Button {
                        guard store.checkComposerAttachments(item.attachedContexts) else { return }
                        if expandedQueuedPromptId == item.id {
                            expandedQueuedPromptId = nil
                        }
                        store.steerOrSendQueuedPrompt(item)
                    } label: {
                        Text(isSteerAction ? OrbitL10n.tr("Steer") : OrbitL10n.tr("Send"))
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.fgSecondary)
                            .padding(.horizontal, 6)
                            .frame(minHeight: Self.queueRowMinHeight)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .accessibilityLabel(isSteerAction ? OrbitL10n.tr("Steer") : OrbitL10n.tr("Send"))
                }
            }

            Button {
                if expandedQueuedPromptId == item.id {
                    expandedQueuedPromptId = nil
                }
                store.editQueuedPrompt(item)
                composer.requestFocus()
            } label: {
                Text(OrbitL10n.tr("Edit"))
                    .font(OrbitTypography.meta(.medium))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.horizontal, 6)
                    .frame(minHeight: Self.queueRowMinHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .accessibilityLabel(OrbitL10n.tr("Edit Queued Prompt"))

            Button {
                if expandedQueuedPromptId == item.id {
                    expandedQueuedPromptId = nil
                }
                store.removeQueuedPrompt(item)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 28, height: Self.queueRowMinHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(OrbitL10n.tr("Remove Queued Prompt"))
        }
        .opacity(isDraggingQueue ? 0.45 : 1.0)
        .allowsHitTesting(!isDraggingQueue)
        .animation(reduceMotion ? nil : OrbitMotion.ui, value: isDraggingQueue)
    }

    private func updateQueueDrag(itemId: String, rawTranslationY: CGFloat) {
        let queuedList = store.activeQueuedPrompts
        guard queuedList.count > 1 else {
            resetQueueDragState()
            return
        }
        if draggedQueueItemId == nil {
            guard let liveIdx = queuedList.firstIndex(where: { $0.id == itemId }) else { return }
            settleQueueTask?.cancel()
            settleQueueTask = nil
            settleQueueGeneration &+= 1
            if expandedQueuedPromptId != nil {
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) {
                    expandedQueuedPromptId = nil
                }
            }
            settlingQueueItemId = nil
            settlingQueueOffsetY = 0
            draggedQueueItemId = itemId
            draggedQueueStartIndex = liveIdx
            draggedQueueTargetIndex = liveIdx
            draggedQueueOffsetY = 0
            store.hapticMedium()
        }
        guard draggedQueueItemId == itemId else { return }

        let heights = queuedList.map { Double(queueRowHeights[$0.id] ?? Self.queueRowMinHeight) }
        let clamped = OrbitQueueReorderLogic.clampedTranslationY(
            fromIndex: draggedQueueStartIndex,
            rawTranslationY: Double(rawTranslationY),
            rowHeights: heights,
            rowSpacing: Double(Self.queueRowSpacing),
            fallbackRowHeight: Double(Self.queueRowMinHeight)
        )
        let nextTarget = OrbitQueueReorderLogic.targetIndex(
            fromIndex: draggedQueueStartIndex,
            translationY: clamped,
            rowHeights: heights,
            rowSpacing: Double(Self.queueRowSpacing),
            fallbackRowHeight: Double(Self.queueRowMinHeight)
        )
        draggedQueueOffsetY = CGFloat(clamped)
        if nextTarget != draggedQueueTargetIndex {
            if reduceMotion {
                draggedQueueTargetIndex = nextTarget
            } else {
                withAnimation(OrbitMotion.ui) {
                    draggedQueueTargetIndex = nextTarget
                }
            }
            store.hapticSelection()
        }
    }

    private func finishQueueDrag() {
        guard let activeId = draggedQueueItemId else { return }
        let queuedList = store.activeQueuedPrompts
        let startIdx = draggedQueueStartIndex
        let finalIdx = draggedQueueTargetIndex
        let currentOffset = draggedQueueOffsetY
        let heights = queuedList.map { Double(queueRowHeights[$0.id] ?? Self.queueRowMinHeight) }
        lastQueueDragEndedAt = Date()

        let didMove =
            startIdx != finalIdx
            && queuedList.indices.contains(startIdx)
            && queuedList.indices.contains(finalIdx)
            && queuedList[startIdx].id == activeId

        let residual: CGFloat
        if didMove {
            let slotDelta = CGFloat(
                OrbitQueueReorderLogic.slotDeltaY(
                    fromIndex: startIdx,
                    targetIndex: finalIdx,
                    rowHeights: heights,
                    rowSpacing: Double(Self.queueRowSpacing),
                    fallbackRowHeight: Double(Self.queueRowMinHeight)
                )
            )
            residual = currentOffset - slotDelta
        } else {
            residual = currentOffset
        }

        let shouldAnimateSettle = !reduceMotion && abs(residual) > 0.5
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            if didMove {
                store.moveQueuedPrompt(fromIndex: startIdx, toIndex: finalIdx, playHaptic: false)
            }
            draggedQueueItemId = nil
            draggedQueueStartIndex = 0
            draggedQueueTargetIndex = 0
            draggedQueueOffsetY = 0
            settlingQueueItemId = shouldAnimateSettle ? activeId : nil
            settlingQueueOffsetY = shouldAnimateSettle ? residual : 0
        }

        settleQueueTask?.cancel()
        settleQueueTask = nil
        settleQueueGeneration &+= 1
        let mySettleGen = settleQueueGeneration

        if shouldAnimateSettle {
            settleQueueTask = Task { @MainActor in
                await Task.yield()
                guard !Task.isCancelled, settleQueueGeneration == mySettleGen,
                      settlingQueueItemId == activeId else { return }
                withAnimation(OrbitMotion.ui) {
                    settlingQueueOffsetY = 0
                }
                do {
                    try await Task.sleep(nanoseconds: 280_000_000)
                } catch {
                    return
                }
                guard !Task.isCancelled, settleQueueGeneration == mySettleGen,
                      settlingQueueItemId == activeId, abs(settlingQueueOffsetY) <= 0.5 else { return }
                settlingQueueItemId = nil
                settleQueueTask = nil
            }
        }
        if didMove {
            store.hapticLight()
        }
    }

    private func resetQueueDragState() {
        settleQueueTask?.cancel()
        settleQueueTask = nil
        settleQueueGeneration &+= 1
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            draggedQueueItemId = nil
            draggedQueueStartIndex = 0
            draggedQueueTargetIndex = 0
            draggedQueueOffsetY = 0
            settlingQueueItemId = nil
            settlingQueueOffsetY = 0
        }
    }

    private func queuedImageTotalCount(for item: QueuedPromptItem) -> Int {
        let localImages = item.attachedContexts.reduce(into: 0) { count, ctx in
            if case .stagedImage = ctx { count += 1 }
        }
        let serverImages = item.badges.reduce(into: 0) { count, badge in
            if badge.kind == "image" { count += 1 }
        }
        return max(localImages, serverImages)
    }

    private func queuedOtherBadges(for item: QueuedPromptItem) -> [QueuedRowBadge] {
        var result: [QueuedRowBadge] = []
        let serverNonImages = item.badges.filter { $0.kind != "image" }
        if !serverNonImages.isEmpty {
            if let directive = item.slashDirective,
               !serverNonImages.contains(where: { $0.kind == "slash" }) {
                result.append(QueuedRowBadge(
                    id: "slash:\(directive.badgeLabel)",
                    kind: "slash",
                    label: directive.badgeLabel,
                    sfSymbol: nil
                ))
            }
            for (idx, badge) in serverNonImages.enumerated() {
                result.append(QueuedRowBadge(
                    id: "b:\(idx):\(badge.kind):\(badge.label)",
                    kind: badge.kind,
                    label: badge.label,
                    sfSymbol: queuedBadgeSymbol(for: badge.kind)
                ))
            }
            return result
        }

        if let directive = item.slashDirective {
            result.append(QueuedRowBadge(
                id: "slash:\(directive.badgeLabel)",
                kind: "slash",
                label: directive.badgeLabel,
                sfSymbol: nil
            ))
        }
        for ctx in item.attachedContexts {
            if case .stagedImage = ctx { continue }
            result.append(QueuedRowBadge(
                id: "ctx:\(ctx.id)",
                kind: "context",
                label: ctx.chipLabel,
                sfSymbol: ctx.icon
            ))
        }
        for quote in item.quotedDiffSnippets {
            result.append(QueuedRowBadge(
                id: "q:\(quote.id)",
                kind: "quote",
                label: quote.chipLabel,
                sfSymbol: "doc.text"
            ))
        }
        return result
    }

    private func queuedBadgeSymbol(for kind: String) -> String? {
        switch kind {
        case "skill":
            return "sparkles"
        case "command":
            return "terminal"
        case "folder":
            return "folder"
        case "pr":
            return "arrow.triangle.branch"
        case "web":
            return "globe"
        case "file", "diff", "quote":
            return "doc.text"
        default:
            return nil
        }
    }

    @ViewBuilder
    private func queuedImageThumbsStrip(for item: QueuedPromptItem) -> some View {
        let localImagePreviews: [(id: String, data: Data?)] = item.attachedContexts.compactMap { ctx in
            if case let .stagedImage(id, _, _, previewData, _, _) = ctx {
                return (id: id, data: previewData)
            }
            return nil
        }
        let serverImageBadges = item.badges.filter { $0.kind == "image" }
        let totalImages = max(localImagePreviews.count, serverImageBadges.count)
        if totalImages > 0 {
            let maxThumbs = 3
            let visibleCount = min(totalImages, maxThumbs)
            let overflowCount = max(0, totalImages - maxThumbs)
            HStack(spacing: 3) {
                ForEach(0..<visibleCount, id: \.self) { idx in
                    let localPreview: (id: String, data: Data?)? = idx < localImagePreviews.count ? localImagePreviews[idx] : nil
                    let isLastWithOverflow = idx == visibleCount - 1 && overflowCount > 0
                    ZStack {
                        if let localPreview, let previewData = localPreview.data {
                            ComposerDataImageThumbnailView(
                                cacheKey: "q::\(localPreview.id)::\(previewData.count)",
                                data: previewData,
                                placeholderIconSize: 10,
                                placeholderFill: palette.recessed
                            )
                        } else {
                            Image(systemName: "photo")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                        }
                        if isLastWithOverflow {
                            Color.black.opacity(0.55)
                            Text("+\(overflowCount)")
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(Color.white)
                        }
                    }
                    .frame(width: 20, height: 20)
                    .background(palette.recessed)
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(palette.borderDefault, lineWidth: 0.5)
                    )
                }
            }
            .fixedSize()
        }
    }

    // MARK: - Main Composer Pill

    private var composerCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            Group {
                if voiceController.isRecording {
                    OrbitVoiceRecordingStrip(controller: voiceController) {
                        store.hapticLight()
                        voiceController.stopRecording(discard: true)
                    }
                    .transition(.orbitDisclosure(reduceMotion: reduceMotion, fadeWhenReduced: true))
                }
            }
            .animation(
                OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion),
                value: voiceController.isRecording
            )

            if hasTrayItems {
                attachmentsTray
            }

            if let warning = attachmentSubmissionWarning {
                HStack(spacing: OrbitSpacing.xs) {
                    if store.hasFailedAttachments {
                        Image(systemName: "exclamationmark.circle")
                            .accessibilityHidden(true)
                    }
                    if !store.hasFailedAttachments || !pendingAttachmentImports.isEmpty {
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityHidden(true)
                    }
                    Text(warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(OrbitTypography.meta(.regular))
                .foregroundStyle(store.hasFailedAttachments ? palette.warning : palette.fgMuted)
                .padding(.horizontal, OrbitSpacing.lg)
                .padding(.top, OrbitSpacing.sm)
            }

            if let directive = composer.slashDirective {
                HStack(spacing: OrbitSpacing.xs) {
                    Button {
                        composer.slashDirective = nil
                        store.hapticLight()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: directive.icon)
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(palette.primary)
                                .accessibilityHidden(true)
                            Text("/\(directive.rawValue)")
                                .font(OrbitTypography.meta(.semibold))
                                .foregroundStyle(palette.fgPrimary)
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                                .accessibilityHidden(true)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(palette.subtleFill, in: Capsule())
                        .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.5))
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(OrbitL10n.fmt("Clear /%@ directive", directive.rawValue))

                    Spacer(minLength: 0)
                }
                .padding(.horizontal, OrbitSpacing.lg)
                .padding(.top, hasTrayItems ? 0 : OrbitSpacing.xs)
            }

            // Auto-expanding 1..6 line native TextView
            ZStack(alignment: .topLeading) {
                if composer.text.isEmpty {
                    Text(placeholderText)
                        .font(
                            .system(
                                size: min(composerBodyPointSize, ComposerTextView.maxScaledBodyPointSize),
                                weight: .regular
                            )
                        )
                        .foregroundStyle(palette.fgMuted.opacity(0.88))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.top, 2)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }

                ComposerTextView(
                    text: $composer.text,
                    cursorOffset: $cursorUtf16Offset,
                    focusNonce: composer.focusNonce,
                    blurNonce: composer.blurNonce,
                    firstLineHeadIndent: 0,
                    textColor: UIColor(palette.fgPrimary),
                    tintColor: UIColor(palette.primary),
                    maxLines: isAutocompleteVisible ? 4 : 6,
                    customMaxHeight: verticalSizeClass == .compact ? 64 : nil,
                    cursorIsUtf16: true,
                    isAutocompleteActive: isAutocompleteVisible,
                    enterToSend: composer.enterToSend,
                    onBackspaceAtStart: {
                        guard composer.slashDirective != nil else { return false }
                        composer.slashDirective = nil
                        store.hapticLight()
                        return true
                    },
                    onFocusChanged: { focused in
                        composer.isFocused = focused
                        DispatchQueue.main.async {
                            if !composer.isFocused && !store.hasDemoComposerLaunch {
                                dismissedTriggerSignature = nil
                                clearAutocompleteState(clearMentionCache: true)
                            } else if !composer.text.isEmpty {
                                refreshAutocompleteCache()
                            }
                        }
                    },
                    onPasteImage: { image in
                        handleCapturedPhoto(image)
                    },
                    onLargeTextPaste: { pastedText in
                        let data = Data(pastedText.utf8)
                        store.attachFile(
                            filename: "pasted-snippet.txt",
                            mimeType: "text/plain",
                            data: data,
                            isImageHint: false
                        )
                        store.showToast(OrbitL10n.tr("Attached large paste as snippet"))
                    },
                    onAutocompleteMoveUp: {
                        moveAutocompleteSelection(delta: -1)
                    },
                    onAutocompleteMoveDown: {
                        moveAutocompleteSelection(delta: 1)
                    },
                    onAutocompleteConfirm: {
                        confirmSelectedAutocomplete()
                    },
                    onAutocompleteDismiss: {
                        dismissAutocompletePanel()
                    },
                    onSubmit: {
                        handleKeyboardSubmit()
                    }
                )
            }
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(.top, (hasTrayItems || composer.slashDirective != nil) ? OrbitSpacing.xs : OrbitSpacing.md)
            .padding(.bottom, 2)

            // Bottom Control Bar — unified 32pt visual controls inside 44–48pt touch targets (H-22, H-27, H-31)
            HStack(alignment: .center, spacing: 0) {
                // [+] Native Attachment Menu (Photos / Camera / Files)
                if store.selectedHostId == nil && !store.hasDemoStageOverlay {
                    Button {
                        store.hapticLight()
                        store.presentSheetSafely(.qrPair)
                    } label: {
                        plusButtonLabel
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(OrbitL10n.tr("Pair a Host to Attach Photos or Files"))
                } else {
                    Menu {
                        Section(OrbitL10n.tr("Attach")) {
                            Button {
                                store.hapticLight()
                                photoPickerScope = currentDraftScope
                                isPhotosPickerPresented = true
                            } label: {
                                Label(OrbitL10n.tr("Photos"), systemImage: "photo.on.rectangle")
                            }

                            Button {
                                store.hapticLight()
                                if UIImagePickerController.isSourceTypeAvailable(.camera) {
                                    cameraPickerScope = currentDraftScope
                                    isCameraPickerPresented = true
                                } else {
                                    store.showToast(OrbitL10n.tr("Camera is unavailable on this device"), isWarning: true)
                                }
                            } label: {
                                Label(OrbitL10n.tr("Camera"), systemImage: "camera")
                            }

                            Button {
                                store.hapticLight()
                                fileImporterScope = currentDraftScope
                                isFileImporterPresented = true
                            } label: {
                                Label(OrbitL10n.tr("Files"), systemImage: "folder")
                            }
                        }

                        if !store.isActiveAgentPersonalAgent {
                            Section(OrbitL10n.tr("Workspace Context")) {
                                Button {
                                    store.hapticLight()
                                    isExtraDirsSheetPresented = true
                                } label: {
                                    Label(
                                        store.activeExtraDirs.isEmpty
                                            ? OrbitL10n.tr("Extra Directories")
                                            : OrbitL10n.fmt("Extra Directories (%d)", store.activeExtraDirs.count),
                                        systemImage: "folder.badge.plus"
                                    )
                                }
                            }
                        }
                    } label: {
                        plusButtonLabel
                    }
                    .menuOrder(.fixed)
                    .accessibilityLabel(OrbitL10n.tr("Attach Photos, Camera, or Files"))
                }

                // [Agent Icon + Model + Effort ⌄] anchored native Popover (stationary, never jumps on busy)
                ComposerModelTriggerButton(
                    provider: store.selectedProvider,
                    modelDisplayName: store.composerModelDisplayName,
                    effortDisplayLabel: store.composerEffortDisplayLabel,
                    isPresented: $store.isModelPickerPresented,
                    onTap: {
                        UIApplication.shared.sendAction(
                            #selector(UIResponder.resignFirstResponder),
                            to: nil,
                            from: nil,
                            for: nil
                        )
                        composer.requestBlur()
                        store.hapticLight()
                        store.isModelPickerPresented.toggle()
                    },
                    popoverContent: {
                        ModelPickerPopoverView(store: store)
                            .environment(\.orbitPalette, palette)
                    }
                )
                .accessibilityIdentifier("orbit.composer.modelButton")

                Spacer(minLength: OrbitSpacing.xs)

                // [Fast Mode ⚡] toggle — strictly gated on `supportsFastMode` (hidden for Gemini/Antigravity, H-27)
                if !store.isActiveAgentPersonalAgent && store.currentComposerSupportsFastMode {
                    Button {
                        store.hapticLight()
                        store.setFastMode(!store.fastModeEnabled)
                    } label: {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(store.fastModeEnabled ? palette.warning : palette.fgSecondary)
                            .frame(width: Self.controlVisualSize, height: Self.controlVisualSize)
                            .background(
                                store.fastModeEnabled ? palette.warning.opacity(0.14) : Color.clear,
                                in: Circle()
                            )
                            .frame(width: OrbitSpacing.hitTarget, height: Self.controlHitHeight)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(store.fastModeEnabled ? OrbitL10n.tr("Fast mode on") : OrbitL10n.tr("Fast mode off"))
                    .accessibilityAddTraits(store.fastModeEnabled ? .isSelected : [])
                }

                // Native Access Permissions Menu (Parity-7; Context occupancy lives in header ••• Menu)
                if !store.isActiveAgentPersonalAgent {
                    Menu {
                        Section(OrbitL10n.tr("Access Permissions")) {
                            permissionMenuOption(
                                mode: .default,
                                title: OrbitL10n.tr("Always Ask"),
                                subtitle: OrbitL10n.tr("Require approval before file edits and commands"),
                                systemImage: "shield"
                            )
                            permissionMenuOption(
                                mode: .auto,
                                title: OrbitL10n.tr("Auto (Guardian)"),
                                subtitle: OrbitL10n.tr("Auto-approve safe actions using your Guardian policy"),
                                systemImage: "checkmark.shield.fill"
                            )
                            permissionMenuOption(
                                mode: .acceptEdits,
                                title: OrbitL10n.tr("Accept Edits"),
                                subtitle: OrbitL10n.tr("Auto-approve file edits, ask before commands"),
                                systemImage: "checkmark.shield"
                            )
                            permissionMenuOption(
                                mode: .plan,
                                title: OrbitL10n.tr("Plan Mode"),
                                subtitle: OrbitL10n.tr("Draft and review a plan before making edits"),
                                systemImage: "list.bullet.clipboard"
                            )
                            permissionMenuOption(
                                mode: .fullAccess,
                                title: OrbitL10n.tr("Full Access"),
                                subtitle: OrbitL10n.tr("Edit files and run commands without prompts"),
                                systemImage: "shield.slash"
                            )
                        }
                    } label: {
                        Image(systemName: OrbitFormatters.sessionModeIcon(normalizedPermissionMode))
                            .font(OrbitTypography.iconSmall)
                            .foregroundStyle(
                                normalizedPermissionMode == .fullAccess ? palette.warning : palette.fgSecondary
                            )
                            .frame(width: Self.controlVisualSize, height: Self.controlVisualSize)
                            .frame(width: OrbitSpacing.hitTarget, height: Self.controlHitHeight)
                            .contentShape(Rectangle())
                    }
                    .menuOrder(.fixed)
                    .accessibilityLabel(
                        OrbitL10n.fmt("Access Permissions: %@", OrbitFormatters.sessionModeLabel(normalizedPermissionMode))
                    )
                } else if store.isActiveAgentTurnBusy {
                    HStack(spacing: 4) {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(palette.fgMuted)
                                .frame(width: 5, height: 5)
                                .accessibilityHidden(true)
                            Text(OrbitL10n.tr("Working…"))
                                .font(OrbitTypography.meta(.medium))
                        }
                        .foregroundStyle(palette.fgMuted)
                        .padding(.leading, 8)
                        .padding(.trailing, 4)
                        .accessibilityElement(children: .combine)

                        Button {
                            store.interruptActiveAgent()
                        } label: {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 8.5, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)
                                .frame(width: 24, height: 24)
                                .background(palette.subtleFill, in: Circle())
                                .frame(width: OrbitSpacing.hitTarget, height: Self.controlHitHeight)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(OrbitL10n.tr("Stop Generation"))
                    }
                    .frame(minHeight: Self.controlHitHeight)
                }

                // Single-Slot Stationary Circular Right Action (H-22):
                // Strictly ONE 32x32pt circle inside a 48x48pt touch target.
                singleSlotRightActionButton
            }
            .padding(.leading, 4)
            .padding(.trailing, 2)
            .padding(.bottom, 2)
        }
        .background(palette.elevated)
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(
                    palette.borderDefault,
                    lineWidth: OrbitDockMetrics.cardBorderWidth(isDark: palette.isDark)
                )
        )
        .shadow(
            color: OrbitDockMetrics.cardShadowColor(palette: palette),
            radius: OrbitDockMetrics.cardShadowRadius,
            y: OrbitDockMetrics.cardShadowY
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("orbit.composer.card")
    }

    // MARK: - Single-Slot Right Action Circle + 300ms Long-Press Delivery & Stop Menu (H-22)

    @ViewBuilder
    private var singleSlotRightActionButton: some View {
        switch rightAction {
        case .voiceStop:
            Button {
                store.hapticMedium()
                voiceController.stopRecording(discard: false)
            } label: {
                ZStack {
                    Circle()
                        .fill(palette.isDark ? Color(hex: "#DC2626") : palette.danger)
                        .frame(width: Self.controlVisualSize, height: Self.controlVisualSize)
                    RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                        .fill(Color.white)
                        .frame(width: 10, height: 10)
                }
                .frame(width: Self.rightActionHitSize, height: Self.rightActionHitSize)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(OrbitL10n.tr("Stop Recording"))
            .accessibilityIdentifier("orbit.composer.primaryAction")

        case .stop:
            Button {
                store.interruptActiveAgent()
            } label: {
                ZStack {
                    Circle()
                        .fill(palette.subtleFill)
                        .frame(width: Self.controlVisualSize, height: Self.controlVisualSize)
                    RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                        .fill(palette.danger)
                        .frame(width: 11, height: 11)
                }
                .frame(width: Self.rightActionHitSize, height: Self.rightActionHitSize)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(OrbitL10n.tr("Stop Generation"))
            .accessibilityIdentifier("orbit.composer.primaryAction")

        case .sendBusy:
            let behavior = effectiveBusyDeliveryBehavior
            let isSteer = behavior == .steer
            let awaitingDecision = store.isActiveAgentAwaitingDecision
            let label = isSteer ? OrbitL10n.tr("Steer Active Turn") : OrbitL10n.tr("Queue Prompt")
            let deliverySectionHeader: String = {
                if let warning = attachmentSubmissionWarning {
                    return warning
                }
                if awaitingDecision {
                    return OrbitL10n.tr("Pending approval — follow-ups queue safely")
                }
                return OrbitL10n.tr("Delivery Mode")
            }()
            Menu {
                Section(deliverySectionHeader) {
                    Toggle(
                        isOn: Binding(
                            get: { behavior == .queue },
                            set: { _ in selectDeliveryBehavior(.queue) }
                        )
                    ) {
                        Text(OrbitL10n.tr("Queue"))
                        Text(OrbitL10n.tr("Send automatically after current turn finishes"))
                        Image(systemName: "arrow.up.to.line")
                    }
                    .disabled(!canSubmitAttachments)

                    if !awaitingDecision {
                        Toggle(
                            isOn: Binding(
                                get: { behavior == .steer },
                                set: { _ in selectDeliveryBehavior(.steer) }
                            )
                        ) {
                            Text(OrbitL10n.tr("Steer"))
                            Text(OrbitL10n.tr("Guide the active run without interrupting"))
                            Image(systemName: "arrow.right")
                        }
                        .disabled(!canSubmitAttachments)
                    }
                }

                Section {
                    Button(role: .destructive) {
                        store.interruptActiveAgent()
                    } label: {
                        Text(OrbitL10n.tr("Stop generation"))
                        Text(OrbitL10n.tr("Stop the active run and keep your draft"))
                        Image(systemName: "stop.circle")
                    }
                }
            } label: {
                ZStack {
                    Circle()
                        .fill(palette.primary)
                        .frame(width: Self.controlVisualSize, height: Self.controlVisualSize)
                        .overlay(
                            Circle()
                                .strokeBorder(
                                    isSteer ? palette.accentSky : Color.clear,
                                    lineWidth: isSteer ? 1.75 : 0
                                )
                        )

                    Image(systemName: "arrow.up")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(palette.onPrimary)

                    if isSteer {
                        Circle()
                            .fill(palette.accentSky)
                            .frame(width: 7, height: 7)
                            .overlay(
                                Circle()
                                    .strokeBorder(palette.elevated, lineWidth: 1.5)
                            )
                            .offset(x: 11, y: -11)
                    }
                }
                .opacity(canSubmitAttachments ? 1 : 0.45)
                .frame(width: Self.rightActionHitSize, height: Self.rightActionHitSize)
                .contentShape(Rectangle())
            } primaryAction: {
                submitBusyDraft(behavior)
            }
            .menuOrder(.fixed)
            .accessibilityLabel(label)
            .accessibilityHint(attachmentSubmissionWarning ?? OrbitL10n.tr("Hold to choose Queue, Steer, or Stop"))
            .accessibilityIdentifier("orbit.composer.primaryAction")

        case .sendIdle:
            Button {
                guard checkAttachmentSubmission() else { return }
                store.submitComposer()
                composer.clearSqliteDraftNow(store: store)
            } label: {
                ZStack {
                    Circle()
                        .fill(palette.primary)
                        .frame(width: Self.controlVisualSize, height: Self.controlVisualSize)
                    Image(systemName: "arrow.up")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(palette.onPrimary)
                }
                .frame(width: Self.rightActionHitSize, height: Self.rightActionHitSize)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(canSubmitAttachments ? 1 : 0.45)
            .accessibilityLabel(OrbitL10n.tr("Send Prompt"))
            .accessibilityHint(attachmentSubmissionWarning ?? "")
            .accessibilityIdentifier("orbit.composer.primaryAction")

        case .voiceIdle:
            let requiresHostPairing = store.selectedHostId == nil && !store.hasDemoStageOverlay && !store.isDemoChatMode
            Button {
                if requiresHostPairing {
                    store.presentSheetSafely(.qrPair)
                } else {
                    composer.requestBlur()
                    store.hapticLight()
                    let scope = currentDraftScope
                    voiceController.toggleRecording(
                        currentDraft: composer.text,
                        draftScopeKey: scope.draftScopeKey,
                        currentScopeKey: { [weak store = store] in store?.composerDraftScopeKey },
                        onTranscriptChanged: { updated in
                            guard currentDraftScope == scope else { return }
                            composer.text = updated
                        },
                        onPermissionDenied: { msg in
                            guard currentDraftScope == scope else { return }
                            store.showToast(msg, isWarning: true)
                        }
                    )
                }
            } label: {
                ZStack {
                    Circle()
                        .fill(palette.subtleFill)
                        .frame(width: Self.controlVisualSize, height: Self.controlVisualSize)
                    Image(systemName: "mic.fill")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                }
                .frame(width: Self.rightActionHitSize, height: Self.rightActionHitSize)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(
                requiresHostPairing
                    ? OrbitL10n.tr("Pair a Host for Voice Input")
                    : OrbitL10n.tr("Voice Input")
            )
            .accessibilityIdentifier("orbit.composer.primaryAction")
        }
    }

    private func permissionMenuOption(
        mode: FfiSessionMode,
        title: String,
        subtitle: String,
        systemImage: String
    ) -> some View {
        Toggle(
            isOn: Binding(
                get: { normalizedPermissionMode == mode },
                set: { _ in
                    store.hapticLight()
                    store.applySessionMode(mode)
                }
            )
        ) {
            Text(title)
            Text(subtitle)
            Image(systemName: systemImage)
        }
    }

    private func submitBusyDraft(_ behavior: OrbitComposerDeliveryBehavior) {
        guard checkAttachmentSubmission(), store.canSubmitComposer else { return }
        store.submitComposerWithDeliveryBehavior(behavior)
    }

    private func handleKeyboardSubmit() {
        switch rightAction {
        case .sendBusy:
            submitBusyDraft(effectiveBusyDeliveryBehavior)
        case .sendIdle:
            guard checkAttachmentSubmission(), store.canSubmitComposer else { return }
            store.submitComposer()
            composer.clearSqliteDraftNow(store: store)
        case .voiceStop, .stop, .voiceIdle:
            break
        }
    }

    private func selectDeliveryBehavior(_ behavior: OrbitComposerDeliveryBehavior) {
        guard checkAttachmentSubmission(), store.canSubmitComposer else { return }
        store.setDefaultSendBehavior(behavior)
        store.submitComposerWithDeliveryBehavior(behavior)
    }

    private var plusButtonLabel: some View {
        Image(systemName: "plus")
            .font(OrbitTypography.icon)
            .foregroundStyle(palette.fgSecondary)
            .frame(width: Self.controlVisualSize, height: Self.controlVisualSize)
            .frame(width: OrbitSpacing.hitTarget, height: Self.controlHitHeight)
            .contentShape(Rectangle())
    }

    // MARK: - Attachment Pickers Processing

    private func cancelAllAttachmentImports(notifyScopeChange: Bool) {
        let hadPending = !pendingAttachmentImports.isEmpty || !attachmentImportTasks.isEmpty
        for task in attachmentImportTasks.values {
            task.cancel()
        }
        attachmentImportTasks.removeAll()
        pendingAttachmentImports.removeAll()
        if notifyScopeChange && hadPending {
            showAttachmentScopeWarning()
        }
    }

    private func beginAttachmentImport(in scope: DraftScope) -> UUID? {
        guard scope == currentDraftScope else {
            showAttachmentScopeWarning()
            return nil
        }
        let id = UUID()
        pendingAttachmentImports.insert(id)
        return id
    }

    private func finishAttachmentImport(_ id: UUID) {
        pendingAttachmentImports.remove(id)
        attachmentImportTasks.removeValue(forKey: id)
    }

    private func isCurrentAttachmentImport(_ id: UUID, in scope: DraftScope) -> Bool {
        guard !Task.isCancelled, pendingAttachmentImports.contains(id) else { return false }
        guard scope == currentDraftScope else {
            finishAttachmentImport(id)
            showAttachmentScopeWarning()
            return false
        }
        return true
    }

    private func showAttachmentScopeWarning() {
        store.showToast(OrbitL10n.tr("Conversation changed before attachments could be imported."), isWarning: true)
    }

    private func handlePickedPhotos(_ items: [PhotosPickerItem]) {
        guard !items.isEmpty else { return }
        let scope = photoPickerScope ?? currentDraftScope
        selectedPhotoItems = []
        guard let id = beginAttachmentImport(in: scope) else { return }

        let task = Task { @MainActor in
            defer { finishAttachmentImport(id) }
            let timestamp = Int(Date().timeIntervalSince1970)
            for (index, item) in items.enumerated() {
                guard isCurrentAttachmentImport(id, in: scope) else { return }
                do {
                    guard let data = try await item.loadTransferable(type: Data.self), !data.isEmpty else {
                        if isCurrentAttachmentImport(id, in: scope) {
                            store.showToast(OrbitL10n.tr("Could not load the selected photo."), isWarning: true)
                        }
                        continue
                    }
                    guard isCurrentAttachmentImport(id, in: scope) else { return }
                    let normalized = await Task.detached(priority: .userInitiated) {
                        OrbitAttachmentNormalizer.normalizeImageDataTyped(data)
                    }.value
                    guard isCurrentAttachmentImport(id, in: scope) else { return }
                    guard let normalized else {
                        store.showToast(OrbitL10n.tr("Unsupported image format"), isWarning: true)
                        continue
                    }
                    let suffix = items.count > 1 ? "-\(index + 1)" : ""
                    store.attachImage(
                        filename: "photo-\(timestamp)\(suffix).\(normalized.fileExtension)",
                        uploadData: normalized.uploadData,
                        previewData: normalized.previewData,
                        expectedHostId: scope.hostId,
                        expectedDraftScopeKey: scope.draftScopeKey
                    )
                } catch is CancellationError {
                    return
                } catch {
                    guard isCurrentAttachmentImport(id, in: scope) else { return }
                    store.showToast(OrbitL10n.fmt("Could not load photo: %@", error.localizedDescription), isWarning: true)
                }
            }
        }
        attachmentImportTasks[id] = task
    }

    private func handleCapturedPhoto(_ image: UIImage, scope pickerScope: DraftScope? = nil) {
        let scope = pickerScope ?? currentDraftScope
        guard let id = beginAttachmentImport(in: scope) else { return }
        let timestamp = Int(Date().timeIntervalSince1970)
        let task = Task { @MainActor in
            defer { finishAttachmentImport(id) }
            let normalized = await Task.detached(priority: .userInitiated) {
                OrbitAttachmentNormalizer.normalizeImageTyped(image)
            }.value
            guard isCurrentAttachmentImport(id, in: scope) else { return }
            guard let normalized else {
                store.showToast(OrbitL10n.tr("Failed to process photo"), isWarning: true)
                return
            }
            store.attachImage(
                filename: "camera-\(timestamp).\(normalized.fileExtension)",
                uploadData: normalized.uploadData,
                previewData: normalized.previewData,
                expectedHostId: scope.hostId,
                expectedDraftScopeKey: scope.draftScopeKey
            )
        }
        attachmentImportTasks[id] = task
    }

    private func handleImportedFiles(_ result: Result<[URL], Error>) {
        let urls: [URL]
        switch result {
        case let .failure(error):
            store.showToast(OrbitL10n.fmt("File import failed: %@", error.localizedDescription), isWarning: true)
            return
        case let .success(files):
            urls = files
        }
        let scope = fileImporterScope ?? currentDraftScope
        guard !urls.isEmpty, let id = beginAttachmentImport(in: scope) else { return }
        let task = Task { @MainActor in
            defer { finishAttachmentImport(id) }
            for url in urls {
                guard isCurrentAttachmentImport(id, in: scope) else { return }
                let filename = url.lastPathComponent.isEmpty ? "file.bin" : url.lastPathComponent
                let utType = UTType(filenameExtension: url.pathExtension)
                let isImage = utType?.conforms(to: .image) ?? false
                do {
                    let file = try await Task.detached(priority: .userInitiated) {
                        let data = try Self.readBoundedAttachment(at: url)
                        let image = isImage ? OrbitAttachmentNormalizer.normalizeImageDataTyped(data) : nil
                        return (data: data, image: image)
                    }.value
                    guard isCurrentAttachmentImport(id, in: scope) else { return }
                    if let image = file.image {
                        let base = (filename as NSString).deletingPathExtension
                        store.attachImage(
                            filename: base.isEmpty ? "image.\(image.fileExtension)" : "\(base).\(image.fileExtension)",
                            uploadData: image.uploadData,
                            previewData: image.previewData,
                            expectedHostId: scope.hostId,
                            expectedDraftScopeKey: scope.draftScopeKey
                        )
                    } else {
                        store.attachFile(
                            filename: filename,
                            mimeType: utType?.preferredMIMEType,
                            data: file.data,
                            isImageHint: false
                        )
                    }
                } catch is CancellationError {
                    return
                } catch FileImportError.tooLarge {
                    guard isCurrentAttachmentImport(id, in: scope) else { return }
                    store.showToast(OrbitL10n.fmt("%@ exceeds the 25 MiB limit", filename), isWarning: true)
                } catch {
                    guard isCurrentAttachmentImport(id, in: scope) else { return }
                    store.showToast(OrbitL10n.fmt("Could not read %@: %@", filename, error.localizedDescription), isWarning: true)
                }
            }
        }
        attachmentImportTasks[id] = task
    }

    private enum FileImportError: Error {
        case tooLarge
    }

    private nonisolated static func readBoundedAttachment(at url: URL) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped { url.stopAccessingSecurityScopedResource() }
        }

        let maxBytes = OrbitComposerLogic.maxAttachmentBytes
        let fileSize = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize
        if let fileSize, fileSize > maxBytes { throw FileImportError.tooLarge }

        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var data = Data()
        // The file can grow after the metadata check. Read at most one byte beyond the limit.
        while let chunk = try handle.read(upToCount: min(1024 * 1024, maxBytes - data.count + 1)),
              !chunk.isEmpty {
            guard chunk.count <= maxBytes - data.count else { throw FileImportError.tooLarge }
            data.append(chunk)
        }
        return data
    }

    // MARK: - Removable Context Chips Tray
    // Backed by native `UIScrollView` (`ScrollView(.horizontal)`) so `DrawerEdgePanBridge`
    // in `AdaptiveWorkspaceShell` arbitrates horizontal scroll vs drawer swipes via
    // `OrbitDrawerGestureArbitration` (locking when scrolled past 0.5pt or on mid-gesture reversal).

    private var attachmentsTray: some View {
        let hasStagedImage = composer.attachedContexts.contains { ctx in
            if case .stagedImage = ctx { return true }
            return false
        }
        let trayRowHeight: CGFloat = hasStagedImage ? 66 : OrbitSpacing.hitTarget

        return ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: OrbitSpacing.xs) {
                ForEach(composer.attachedContexts) { ctx in
                    let uploadState = store.composerUploadStates[ctx.id]
                    let failedMsg: String? = {
                        if case let .failed(msg)? = uploadState { return msg }
                        return nil
                    }()
                    switch ctx {
                    case let .stagedImage(imageId, filename, _, previewData, _, isUploading):
                        imageThumbnailChip(
                            cacheKey: "att::\(imageId)::\(previewData.count)",
                            filename: filename,
                            previewData: previewData,
                            isUploading: isUploading,
                            failedError: failedMsg,
                            onRetry: {
                                store.retryAttachmentUpload(contextId: ctx.id)
                            },
                            onRemove: {
                                store.removeContextItem(ctx)
                            }
                        )
                    case let .stagedFile(_, filename, _, sizeBytes, isUploading):
                        let isFailed = failedMsg != nil
                        removableChip(
                            icon: isFailed ? "exclamationmark.triangle" : ctx.icon,
                            label: filename,
                            detail: isFailed ? OrbitL10n.tr("Retry") : OrbitAttachmentNormalizer.formatByteCount(sizeBytes),
                            trailingIcon: isFailed ? "arrow.clockwise" : "xmark",
                            accessibilityLabelText: isFailed
                                ? OrbitL10n.fmt("Retry uploading %@", filename)
                                : OrbitL10n.fmt("Remove %@", filename),
                            isAccent: isFailed,
                            isLoading: isUploading
                        ) {
                            if isFailed {
                                store.retryAttachmentUpload(contextId: ctx.id)
                            } else {
                                store.removeContextItem(ctx)
                            }
                        }
                        .accessibilityAction(named: OrbitL10n.tr("Remove")) {
                            store.removeContextItem(ctx)
                        }
                        .contextMenu {
                            if isFailed {
                                Button(OrbitL10n.tr("Retry Upload")) {
                                    store.retryAttachmentUpload(contextId: ctx.id)
                                }
                            }
                            Button(OrbitL10n.tr("Remove"), role: .destructive) {
                                store.removeContextItem(ctx)
                            }
                        }
                    case let .inlineFile(_, filename, _, lineCount, _):
                        removableChip(
                            icon: ctx.icon,
                            label: filename,
                            detail: "\(lineCount)L",
                            isAccent: false
                        ) {
                            store.removeContextItem(ctx)
                        }
                    default:
                        removableChip(
                            icon: ctx.icon,
                            label: ctx.chipLabel,
                            isAccent: false
                        ) {
                            store.removeContextItem(ctx)
                        }
                    }
                }

                ForEach(composer.quotedDiffSnippets) { snippet in
                    removableChip(
                        icon: "text.quote",
                        label: snippet.chipLabel,
                        isAccent: false
                    ) {
                        store.removeQuotedSnippet(snippet)
                    }
                }
            }
            .frame(height: trayRowHeight)
            .padding(.horizontal, OrbitSpacing.md)
            .padding(.vertical, 4)
        }
        .orbitSoftScrollEdgeEffect()
    }

    private func imageThumbnailChip(
        cacheKey: String,
        filename: String,
        previewData: Data,
        isUploading: Bool,
        failedError: String? = nil,
        onRetry: (() -> Void)? = nil,
        onRemove: @escaping () -> Void
    ) -> some View {
        ZStack(alignment: .bottomLeading) {
            ComposerDataImageThumbnailView(
                cacheKey: cacheKey,
                data: previewData,
                placeholderIconSize: 16,
                placeholderFill: palette.subtleFill
            )
            .frame(width: 56, height: 56)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                if isUploading {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.black.opacity(0.36))
                        ProgressView()
                            .tint(.white)
                            .controlSize(.small)
                    }
                } else if failedError != nil {
                    Button {
                        onRetry?()
                    } label: {
                        ZStack {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(palette.danger.opacity(0.55))
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 16, weight: .bold))
                                .foregroundStyle(.white)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(OrbitL10n.fmt("Retry uploading %@", filename))
                    .accessibilityAction(named: OrbitL10n.tr("Remove"), onRemove)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(palette.hairline, lineWidth: 0.5)
            )
        }
        .frame(width: 68, height: 68, alignment: .bottomLeading)
        .overlay(alignment: .topTrailing) {
            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, Color.black.opacity(0.72))
                    .frame(width: 20, height: 20)
                    // Keep remove hit target centered over the outer top-right corner so it never covers
                    // the thumbnail's center `(28, 40)` retry icon on failed uploads.
                    .frame(width: 30, height: 30, alignment: .center)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .offset(x: 4, y: -4)
            .accessibilityLabel(OrbitL10n.fmt("Remove %@", filename))
        }
        .contextMenu {
            if failedError != nil, let onRetry {
                Button(OrbitL10n.tr("Retry Upload"), action: onRetry)
            }
            Button(OrbitL10n.tr("Remove"), role: .destructive, action: onRemove)
        }
    }

    private func removableChip(
        icon: String,
        label: String,
        detail: String? = nil,
        trailingIcon: String = "xmark",
        accessibilityLabelText: String? = nil,
        isAccent: Bool,
        isLoading: Bool = false,
        onRemove: @escaping () -> Void
    ) -> some View {
        Button(action: onRemove) {
            HStack(spacing: OrbitSpacing.xs) {
                if isLoading {
                    ProgressView()
                        .controlSize(.mini)
                        .accessibilityHidden(true)
                } else {
                    Image(systemName: icon)
                        .font(OrbitTypography.iconMicro)
                        .accessibilityHidden(true)
                }
                Text(label)
                    .font(OrbitTypography.code(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let detail {
                    Text(detail)
                        .font(OrbitTypography.meta(.regular))
                        .monospacedDigit()
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                }
                Image(systemName: trailingIcon)
                    .font(OrbitTypography.iconMicro)
                    .opacity(0.75)
                    .accessibilityHidden(true)
            }
            .foregroundStyle(isAccent ? palette.primary : palette.fgSecondary)
            .padding(.horizontal, OrbitSpacing.sm + 2)
            .padding(.vertical, 6)
            .background(isAccent ? palette.primary.opacity(0.12) : palette.subtleFill)
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(isAccent ? palette.primary.opacity(0.3) : palette.hairline, lineWidth: 0.5)
            )
            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabelText ?? OrbitL10n.fmt("Remove %@", label))
    }
}

private struct ComposerModelTriggerLabel: View, Equatable {
    let provider: FfiProviderKind
    let modelDisplayName: String
    let effortDisplayLabel: String?
    let palette: OrbitPalette

    @ScaledMetric(relativeTo: .subheadline) private var labelPointSize: CGFloat = 13.5

    static func == (lhs: ComposerModelTriggerLabel, rhs: ComposerModelTriggerLabel) -> Bool {
        lhs.provider == rhs.provider
            && lhs.modelDisplayName == rhs.modelDisplayName
            && lhs.effortDisplayLabel == rhs.effortDisplayLabel
            && lhs.palette == rhs.palette
    }

    var body: some View {
        let fontSize = min(labelPointSize, 18)
        HStack(spacing: 6) {
            OrbitProviderIcon(provider: provider, size: 16)

            Text(modelDisplayName)
                .font(.system(size: fontSize, weight: .regular))
                .monospacedDigit()
                .foregroundStyle(palette.fgPrimary.opacity(0.88))
                .lineLimit(1)
                .truncationMode(.tail)

            if let effortDisplayLabel {
                Text(effortDisplayLabel)
                    .font(.system(size: fontSize, weight: .regular))
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }

            Image(systemName: "chevron.down")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(palette.fgMuted)
                .accessibilityHidden(true)
        }
        .padding(.leading, 2)
        .padding(.trailing, OrbitSpacing.sm)
        .frame(minHeight: OrbitSpacing.hitTarget)
        .contentShape(Rectangle())
    }
}

private struct ComposerModelTriggerButton<PopoverContent: View>: View {
    let provider: FfiProviderKind
    let modelDisplayName: String
    let effortDisplayLabel: String?
    @Binding var isPresented: Bool
    let onTap: () -> Void
    @ViewBuilder let popoverContent: () -> PopoverContent

    @Environment(\.orbitPalette) private var palette
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private var accessibilitySelectionValue: String {
        var parts = [OrbitFormatters.providerLabel(provider), modelDisplayName]
        if let effortDisplayLabel, !effortDisplayLabel.isEmpty {
            parts.append(effortDisplayLabel)
        }
        return parts.joined(separator: ", ")
    }

    private var isCompactSheetPresentation: Bool {
        horizontalSizeClass == .compact
    }

    var body: some View {
        let popoverPresented = Binding<Bool>(
            get: { isPresented && !isCompactSheetPresentation },
            set: { next in
                if !isCompactSheetPresentation { isPresented = next }
            }
        )
        let sheetPresented = Binding<Bool>(
            get: { isPresented && isCompactSheetPresentation },
            set: { next in
                if isCompactSheetPresentation { isPresented = next }
            }
        )

        Button(action: onTap) {
            ComposerModelTriggerLabel(
                provider: provider,
                modelDisplayName: modelDisplayName,
                effortDisplayLabel: effortDisplayLabel,
                palette: palette
            )
            .equatable()
        }
        .buttonStyle(.plain)
        .layoutPriority(1)
        .accessibilityLabel(OrbitL10n.tr("Select Provider, Model, and Reasoning Effort"))
        .accessibilityValue(accessibilitySelectionValue)
        .popover(
            isPresented: popoverPresented,
            attachmentAnchor: .rect(.bounds),
            arrowEdge: .bottom
        ) {
            popoverContent()
        }
        .sheet(isPresented: sheetPresented) {
            popoverContent()
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .presentationBackground(palette.canvas)
                .environment(\.orbitPalette, palette)
        }
    }
}

// MARK: - Off-Main-Thread Cached Thumbnail Decoder for Composer & Queue Previews

@MainActor
private final class OrbitComposerThumbnailCache {
    static let shared = OrbitComposerThumbnailCache()

    private let memoryCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 48
        cache.totalCostLimit = 16 * 1024 * 1024
        return cache
    }()

    private var inflightTasks: [String: Task<UIImage?, Never>] = [:]
    private var memoryWarningObserver: NSObjectProtocol?

    private init() {
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.memoryCache.removeAllObjects()
            }
        }
    }

    func cachedImage(forKey key: String) -> UIImage? {
        memoryCache.object(forKey: key as NSString)
    }

    func decodeIfNeeded(key: String, data: Data) async -> UIImage? {
        let nsKey = key as NSString
        if let hit = memoryCache.object(forKey: nsKey) {
            return hit
        }
        if let existing = inflightTasks[key] {
            return await existing.value
        }
        let task = Task<UIImage?, Never> {
            await Task.detached(priority: .userInitiated) {
                UIImage(data: data)
            }.value
        }
        inflightTasks[key] = task
        let decoded = await task.value
        inflightTasks.removeValue(forKey: key)
        if let decoded {
            let cost: Int = {
                if let cg = decoded.cgImage {
                    return max(1, cg.bytesPerRow * cg.height)
                }
                return max(1, Int(decoded.size.width * decoded.size.height * 4))
            }()
            memoryCache.setObject(decoded, forKey: nsKey, cost: cost)
        }
        return decoded
    }
}

private struct ComposerDataImageThumbnailView: View {
    let cacheKey: String
    let data: Data
    let placeholderIconSize: CGFloat
    let placeholderFill: Color

    @Environment(\.orbitPalette) private var palette
    @State private var decodedImage: UIImage?

    @MainActor
    init(
        cacheKey: String,
        data: Data,
        placeholderIconSize: CGFloat,
        placeholderFill: Color
    ) {
        self.cacheKey = cacheKey
        self.data = data
        self.placeholderIconSize = placeholderIconSize
        self.placeholderFill = placeholderFill
        self._decodedImage = State(initialValue: OrbitComposerThumbnailCache.shared.cachedImage(forKey: cacheKey))
    }

    var body: some View {
        Group {
            if let decodedImage {
                Image(uiImage: decodedImage)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "photo")
                    .font(.system(size: placeholderIconSize, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(placeholderFill)
            }
        }
        .task(id: cacheKey) {
            if let hit = OrbitComposerThumbnailCache.shared.cachedImage(forKey: cacheKey) {
                if decodedImage !== hit {
                    decodedImage = hit
                }
                return
            }
            let image = await OrbitComposerThumbnailCache.shared.decodeIfNeeded(key: cacheKey, data: data)
            guard !Task.isCancelled else { return }
            decodedImage = image
        }
    }
}
