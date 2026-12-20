import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct OmniComposerView: View {
    static let controlVisualSize: CGFloat = 32
    static let controlHitHeight: CGFloat = 44
    static let rightActionHitSize: CGFloat = 48
    static let queueRowMinHeight: CGFloat = OrbitSpacing.hitTarget
    static let queueRowSpacing: CGFloat = 2
    static let queueTrayVerticalPadding: CGFloat = 5
    static let queueTrayHorizontalPadding: CGFloat = 6
    static let queueReorderCoordSpace = "orbitQueueReorderSpace"

    struct DraftScope: Equatable {
        let hostId: String?
        let draftScopeKey: String
        let hostSelectionEpoch: UInt64
        let agentSelectionGeneration: UInt64
    }

    struct SlashTriggerMatch: Equatable {
        let rangeLocationUtf16: Int
        let rangeLengthUtf16: Int
        let query: String
        let commands: [FfiSlashCommand]
    }

    struct MentionCacheKey: Equatable {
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

    struct MentionCache: Equatable {
        let key: MentionCacheKey
        let candidates: [FfiMentionCandidate]
    }

    @ObservedObject var store: OrbitIosStore
    let autocompleteHeightLimit: CGFloat
    @ObservedObject var composer: OrbitComposerState

    @Environment(\.orbitPalette) var palette
    @Environment(\.verticalSizeClass) var verticalSizeClass
    @Environment(\.scenePhase) var scenePhase
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @ScaledMetric(relativeTo: .body) var composerBodyPointSize: CGFloat = 15
    @State var cursorUtf16Offset: Int = 0
    @State var isPhotosPickerPresented: Bool = false
    @State var selectedPhotoItems: [PhotosPickerItem] = []
    @State var isCameraPickerPresented: Bool = false
    @State var isFileImporterPresented: Bool = false
    @State var expandedQueuedPromptId: String?
    @State var queueRowHeights: [String: CGFloat] = [:]
    @State var queueContentHeight: CGFloat = 0
    @State var draggedQueueItemId: String?
    @State var draggedQueueStartIndex: Int = 0
    @State var draggedQueueTargetIndex: Int = 0
    @State var draggedQueueOffsetY: CGFloat = 0
    @State var settlingQueueItemId: String?
    @State var settlingQueueOffsetY: CGFloat = 0
    @State var settleQueueTask: Task<Void, Never>?
    @State var settleQueueGeneration: UInt64 = 0
    @State var lastQueueDragEndedAt: Date?
    @GestureState var isQueueGestureActive: Bool = false
    @State var isGoalEditorPresented = false
    @State var isExtraDirsSheetPresented: Bool = false
    @State var extraDirDraft: String = ""
    @State var cachedSlashTrigger: SlashTriggerMatch?
    @State var cachedMentionTrigger: MentionCache?
    @State var mentionCache: MentionCache?
    @State var selectedAutocompleteIndex: Int?
    @State var dismissedTriggerSignature: String?
    @State var isMounted = false
    @State var pendingAttachmentImports: Set<UUID> = []
    @State var attachmentImportTasks: [UUID: Task<Void, Never>] = [:]
    @State var photoPickerScope: DraftScope?
    @State var cameraPickerScope: DraftScope?
    @State var fileImporterScope: DraftScope?
    @StateObject var voiceController = OrbitVoiceDictationController()

    init(store: OrbitIosStore, autocompleteHeightLimit: CGFloat) {
        self.store = store
        self.autocompleteHeightLimit = autocompleteHeightLimit
        self._composer = ObservedObject(wrappedValue: store.composerState)
    }

    var hasTrayItems: Bool {
        !composer.attachedContexts.isEmpty || !composer.quotedDiffSnippets.isEmpty
    }

    var isAgentBusyForRightAction: Bool {
        store.isActiveAgentTurnBusy && !(store.selectedAgentId ?? "").isEmpty
    }

    var rightAction: OrbitComposerRightAction {
        OrbitComposerRightAction.resolve(
            isVoiceRecording: voiceController.isRecording,
            isAgentBusy: isAgentBusyForRightAction,
            canSend: store.canSubmitComposer
                || (store.selectedHostId != nil && !canSubmitAttachments)
        )
    }

    var canSubmitAttachments: Bool {
        pendingAttachmentImports.isEmpty && store.canSubmitComposerWithAttachments
    }

    var attachmentSubmissionWarning: String? {
        store.composerAttachmentWarning ?? (pendingAttachmentImports.isEmpty
            ? nil
            : OrbitL10n.tr("Importing attachments…"))
    }

    func checkAttachmentSubmission() -> Bool {
        guard canSubmitAttachments else {
            if let warning = attachmentSubmissionWarning {
                store.showToast(warning, isWarning: store.hasFailedAttachments)
            }
            return false
        }
        return true
    }

    var isComposerModalPresented: Bool {
        isCameraPickerPresented
            || isExtraDirsSheetPresented
            || isGoalEditorPresented
            || isPhotosPickerPresented
            || isFileImporterPresented
    }

    var effectiveBusyDeliveryBehavior: OrbitComposerDeliveryBehavior {
        composer.effectiveDeliveryBehavior(
            isAwaitingDecision: store.isActiveAgentAwaitingDecision
        )
    }

    var currentDraftScope: DraftScope {
        DraftScope(
            hostId: store.selectedHostId,
            draftScopeKey: store.composerDraftScopeKey,
            hostSelectionEpoch: store.hostSelectionEpoch,
            agentSelectionGeneration: store.stageSelectionGeneration
        )
    }

    var sqliteScopeFingerprint: String {
        "\(store.composerDraftScopeKey)::\(store.isCoreReady ? "1" : "0")"
    }

    var placeholderText: String {
        store.isActiveAgentPersonalAgent
            ? OrbitL10n.tr("Message Personal Agent…")
            : OrbitL10n.tr("Ask anything, @ to mention, / for actions")
    }

    var normalizedPermissionMode: FfiSessionMode {
        OrbitFormatters.normalizePermissionMode(store.selectedMode)
    }

    var body: some View {
        let activeQueuedList = store.activeQueuedPrompts
        let hasQueuedPrompts = !activeQueuedList.isEmpty
        let autocompleteKind: Int = cachedSlashTrigger != nil ? 1 : (cachedMentionTrigger != nil ? 2 : 0)

        VStack(alignment: .leading, spacing: 0) {
            Group {
                if autocompleteMaxHeight > 0, let slashMatch = cachedSlashTrigger {
                    ComposerSlashCommandPanel(
                        commands: slashMatch.commands,
                        maxHeight: autocompleteMaxHeight,
                        selectedIndex: selectedAutocompleteIndex
                    ) { cmd in
                        executeSlashCommand(cmd, trigger: slashMatch)
                    }
                    .padding(.top, autocompleteTopPadding)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                } else if autocompleteMaxHeight > 0, let mentionMatch = cachedMentionTrigger {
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
                    .onChange(of: selectedPhotoItems) { _, items in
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
            extraDirsSheet
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .fullScreenCover(isPresented: $isCameraPickerPresented) {
            CameraPickerView { image in
                handleCapturedPhoto(image, scope: cameraPickerScope)
            }
            .ignoresSafeArea()
        }
        .onChange(of: isComposerModalPresented) { _, presented in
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
                draftWorkspaceId: store.draftWorkspaceId,
                draftCwd: store.activeCwd,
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
        .onChange(of: currentDraftScope) {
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
        .onChange(of: store.activeQueuedPrompts.map(\.id)) { _, ids in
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
        .onChange(of: isQueueGestureActive) { _, active in
            // System gesture cancellation (e.g. incoming call, scroll conflict, sheet dismiss)
            // must discard the drag safely rather than committing an unintended reorder.
            if !active && draggedQueueItemId != nil {
                resetQueueDragState()
            }
        }
        .onChange(of: sqliteScopeFingerprint) {
            composer.activateSqliteDraftScope(
                hostId: store.selectedHostId,
                agentId: store.selectedAgentId,
                draftWorkspaceId: store.draftWorkspaceId,
                draftCwd: store.activeCwd,
                store: store
            )
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background || phase == .inactive {
                if voiceController.isRecording {
                    voiceController.stopRecording(discard: false)
                }
                resetQueueDragState()
                composer.flushSqliteDraftNow(store: store)
            }
        }
        .onChange(of: composer.text) { _, newText in
            let utf16Len = newText.utf16.count
            if !composer.isFocused || cursorUtf16Offset > utf16Len {
                cursorUtf16Offset = utf16Len
            }
            promoteTrailingSpaceSlashDirectiveIfNeeded(in: newText)
        }
        .onChange(
            of: "\(composer.text.utf16.count):\(composer.text.hashValue):\(cursorUtf16Offset):\(store.activeCwd):\(store.composerWorkspaceId ?? ""):\(store.workspaceFilesList.count):\(store.gitReview != nil ? 1 : 0)"
        ) {
            refreshAutocompleteCache()
        }
    }

    private var extraDirsSheet: some View {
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
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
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
        .onChange(of: currentDraftScope) {
            extraDirDraft = ""
            isExtraDirsSheetPresented = false
        }
    }
}
