import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct OmniComposerView: View {
    private static let controlVisualSize: CGFloat = 32
    private static let controlHitHeight: CGFloat = 44
    private static let rightActionHitSize: CGFloat = 48

    @ObservedObject var store: OrbitIosStore
    let autocompleteHeightLimit: CGFloat
    @ObservedObject private var composer: OrbitComposerState

    @Environment(\.orbitPalette) private var palette
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var cursorOffset: Int = 0
    @State private var isPhotosPickerPresented: Bool = false
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var isCameraPickerPresented: Bool = false
    @State private var isFileImporterPresented: Bool = false
    @State private var isPermissionPickerPresented: Bool = false
    @State private var isSendBehaviorMenuPresented: Bool = false
    @GestureState private var isSendBusyPressing: Bool = false
    @State private var deliveryMenuFocusScope: DraftScope?
    @State private var isQueueExpanded = false
    @State private var isGoalEditorPresented = false
    @State private var isExtraDirsSheetPresented: Bool = false
    @State private var extraDirDraft: String = ""
    @State private var cachedSlashCommands: [FfiSlashCommand] = []
    @State private var mentionCache: MentionCache?
    @State private var isMounted = false
    @State private var pendingAttachmentImports: Set<UUID> = []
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
        isCameraPickerPresented || isExtraDirsSheetPresented || isGoalEditorPresented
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

    // MARK: - Inline `/` Slash & `@` Mention Detection

    private struct SlashTriggerMatch {
        let tokenRange: Range<String.Index>
        let query: String
        let commands: [FfiSlashCommand]
    }

    private struct MentionCacheKey: Equatable {
        let query: String
        let draftScopeKey: String
        let activeCwd: String
        let workspaceId: String?
    }

    private func mentionKey(query: String) -> MentionCacheKey {
        MentionCacheKey(
            query: query, draftScopeKey: store.composerDraftScopeKey,
            activeCwd: store.activeCwd, workspaceId: store.composerWorkspaceId
        )
    }

    private struct MentionCache {
        let key: MentionCacheKey
        let candidates: [FfiMentionCandidate]
    }

    private var clampedCursorUtf16: Int {
        let text = composer.text
        let safeOffset = min(max(0, cursorOffset), text.count)
        let idx = text.index(text.startIndex, offsetBy: safeOffset)
        return text.utf16.distance(from: text.utf16.startIndex, to: idx)
    }

    private var rawActiveTrigger: OrbitComposerTrigger? {
        OrbitComposerLogic.findActiveTrigger(in: composer.text, cursorUtf16Offset: clampedCursorUtf16)
    }

    private var autocompleteMaxHeight: CGFloat {
        let cap = autocompleteHeightLimit > 0
            ? autocompleteHeightLimit
            : (verticalSizeClass == .compact ? 88 : 116)
        let panelCap = cap - autocompleteTopPadding
        if verticalSizeClass == .compact {
            return min(88, panelCap)
        }
        if composer.text.contains("\n") || composer.text.count > 85 {
            return min(116, panelCap)
        }
        return min(176, panelCap)
    }

    private var autocompleteTopPadding: CGFloat {
        autocompleteHeightLimit > 0 ? min(OrbitSpacing.sm, autocompleteHeightLimit / 2) : OrbitSpacing.sm
    }

    private var isAutocompleteVisible: Bool {
        activeSlashTrigger != nil || activeMentionTrigger != nil
    }

    private var activeSlashTrigger: SlashTriggerMatch? {
        guard (composer.isFocused || store.hasDemoComposerLaunch),
              let trig = rawActiveTrigger, trig.kind == .slash,
              !cachedSlashCommands.isEmpty,
              let range = Range(NSRange(location: trig.rangeLocationUtf16, length: trig.rangeLengthUtf16), in: composer.text) else {
            return nil
        }
        return SlashTriggerMatch(tokenRange: range, query: trig.query, commands: cachedSlashCommands)
    }

    private var activeMentionKey: MentionCacheKey? {
        guard (composer.isFocused || store.hasDemoComposerLaunch),
              let trigger = rawActiveTrigger, trigger.kind == .mention else {
            return nil
        }
        return mentionKey(query: trigger.query)
    }

    private var activeMentionTrigger: MentionCache? {
        guard let cache = mentionCache, cache.key == activeMentionKey, !cache.candidates.isEmpty,
              OrbitTokenReplacementLogic.mentionRange(in: composer.text, caretUTF16Offset: clampedCursorUtf16) != nil else {
            return nil
        }
        return cache
    }

    private func refreshAutocompleteCache() {
        guard isMounted else { return }
        defer { setAutocompleteActive(isAutocompleteVisible) }
        guard composer.isFocused || store.hasDemoComposerLaunch else {
            if !cachedSlashCommands.isEmpty { cachedSlashCommands = [] }
            mentionCache = nil
            return
        }
        guard let trig = rawActiveTrigger else {
            if !cachedSlashCommands.isEmpty { cachedSlashCommands = [] }
            mentionCache = nil
            return
        }
        switch trig.kind {
        case .slash:
            mentionCache = nil
            guard trig.query.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }) else {
                cachedSlashCommands = []
                return
            }
            cachedSlashCommands = store.filterSlashCommands(query: trig.query)
        case .mention:
            cachedSlashCommands = []
            if store.workspaceFilesList.isEmpty {
                store.refreshWorkspaceFiles()
            }
            if store.gitReview == nil {
                store.refreshGitReview()
            }
            let key = mentionKey(query: trig.query)
            if mentionCache?.key != key { mentionCache = nil }
            store.rankMentionCandidatesAsync(query: key.query, limit: 11) { candidates in
                guard isMounted, activeMentionKey == key else { return }
                mentionCache = MentionCache(key: key, candidates: candidates)
                setAutocompleteActive(isAutocompleteVisible)
            }
        }
    }

    private func setAutocompleteActive(_ active: Bool) {
        if composer.isAutocompleteActive != active { composer.isAutocompleteActive = active }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let slashMatch = activeSlashTrigger {
                ComposerSlashCommandPanel(commands: slashMatch.commands, maxHeight: autocompleteMaxHeight) { cmd in
                    executeSlashCommand(cmd, trigger: slashMatch)
                }
                .padding(.top, autocompleteTopPadding)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if let mentionMatch = activeMentionTrigger {
                ComposerMentionPanel(candidates: mentionMatch.candidates, maxHeight: autocompleteMaxHeight) { candidate in
                    executeMentionSelect(candidate, key: mentionMatch.key)
                }
                .padding(.top, autocompleteTopPadding)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
                if !store.isActiveAgentPersonalAgent {
                    ComposerGoalShelfView(store: store, isEditing: $isGoalEditorPresented)
                }

                if !store.activeQueuedPrompts.isEmpty {
                    queuedPromptsTray
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                composerCard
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
            AnyView(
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
                                .disabled(extraDirDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            }
                        }

                        Section(OrbitL10n.fmt("Active Extra Directories (%d)", store.activeExtraDirs.count)) {
                            if store.activeExtraDirs.isEmpty {
                                Text(OrbitL10n.tr("No extra directories added for this session."))
                                    .foregroundStyle(palette.fgMuted)
                            } else {
                                ForEach(store.activeExtraDirs, id: \.self) { dir in
                                    HStack {
                                        Text(dir)
                                            .font(OrbitTypography.code(.regular))
                                            .lineLimit(2)
                                        Spacer()
                                        Button(role: .destructive) {
                                            store.removeExtraDirectory(dir)
                                        } label: {
                                            Image(systemName: "trash")
                                                .foregroundStyle(palette.danger)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                        }
                    }
                    .navigationTitle(OrbitL10n.tr("Extra Directories"))
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button(OrbitL10n.tr("Done")) { isExtraDirsSheetPresented = false }
                        }
                    }
                }
                .environment(\.orbitPalette, palette)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
            )
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .fullScreenCover(isPresented: $isCameraPickerPresented) {
            AnyView(
                CameraPickerView { image in
                    handleCapturedPhoto(image, scope: cameraPickerScope)
                }
                .ignoresSafeArea()
            )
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
            cursorOffset = composer.text.count
            refreshAutocompleteCache()
        }
        .onDisappear {
            isMounted = false
            setAutocompleteActive(false)
            composer.flushSqliteDraftNow(store: store)
            voiceController.invalidate()
            deliveryMenuFocusScope = nil
            store.isComposerModalPresented = false
        }
        .onChange(of: currentDraftScope) { _ in
            setAutocompleteActive(false)
            voiceController.invalidate()
            if !pendingAttachmentImports.isEmpty {
                pendingAttachmentImports.removeAll()
                showAttachmentScopeWarning()
            }
            mentionCache = nil
            isQueueExpanded = false
            deliveryMenuFocusScope = nil
            isSendBehaviorMenuPresented = false
            refreshAutocompleteCache()
        }
        .onChange(of: store.activeQueuedPrompts.isEmpty) { isEmpty in
            if isEmpty { isQueueExpanded = false }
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
                composer.flushSqliteDraftNow(store: store)
            }
        }
        .onChange(of: composer.text) { newText in
            if !composer.isFocused || cursorOffset > newText.count {
                cursorOffset = newText.count
            }
            promoteTrailingSpaceSlashDirectiveIfNeeded(in: newText)
            refreshAutocompleteCache()
        }
        .onChange(of: store.activeCwd) { _ in
            refreshAutocompleteCache()
        }
        .onChange(of: store.composerWorkspaceId) { _ in
            refreshAutocompleteCache()
        }
        .onChange(of: cursorOffset) { _ in
            refreshAutocompleteCache()
        }
    }

    private func collapseStrippedToken(before: String, after: String) -> (text: String, cursor: Int) {
        let cleanBefore = before.replacingOccurrences(of: "[ \\t]+$", with: "", options: .regularExpression)
        let cleanAfter = after.replacingOccurrences(of: "^[ \\t]+", with: "", options: .regularExpression)
        if cleanBefore.isEmpty {
            return (cleanAfter, 0)
        }
        if cleanAfter.isEmpty {
            return (cleanBefore, cleanBefore.count)
        }
        return ("\(cleanBefore) \(cleanAfter)", cleanBefore.count + 1)
    }

    private func promoteTrailingSpaceSlashDirectiveIfNeeded(in text: String) {
        guard composer.slashDirective == nil, !text.isEmpty else { return }
        let safeOffset = min(max(0, cursorOffset), text.count)
        guard safeOffset > 0 else { return }
        let endIdx = text.index(text.startIndex, offsetBy: safeOffset)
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
        cursorOffset = collapsed.cursor
        store.applyQuickWorkflow(directive)
    }

    private func executeSlashCommand(_ cmd: FfiSlashCommand, trigger: SlashTriggerMatch) {
        let text = composer.text
        let collapsed = collapseStrippedToken(
            before: String(text[..<trigger.tokenRange.lowerBound]),
            after: String(text[trigger.tokenRange.upperBound...])
        )
        composer.text = collapsed.text
        cursorOffset = collapsed.cursor

        switch cmd.id {
        case "plan":
            let remaining = collapsed.text.trimmingCharacters(in: .whitespacesAndNewlines)
            store.applySessionMode(.plan)
            composer.slashDirective = .plan
            if !remaining.isEmpty {
                composer.text = remaining
                cursorOffset = remaining.count
            }
        case "review":
            store.applyQuickWorkflow(.review)
        case "verify":
            store.applyQuickWorkflow(.verify)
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
                cursorOffset = 0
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
        guard let cache = mentionCache, cache.key == key, activeMentionKey == key,
              cache.candidates.contains(candidate),
              let range = OrbitTokenReplacementLogic.mentionRange(in: text, caretUTF16Offset: clampedCursorUtf16),
              let tokenRange = Range(range, in: text) else { return }
        let beforeAt = String(text[..<tokenRange.lowerBound])
        let afterToken = String(text[tokenRange.upperBound...])

        func insertInlineToken(_ token: String) {
            let needsLeadingSpace = !beforeAt.isEmpty && !(beforeAt.last?.isWhitespace ?? true)
            let needsTrailingSpace = afterToken.isEmpty || afterToken.first == " " || afterToken.first == "\t"
            let inserted = "\(needsLeadingSpace ? " " : "")\(token)\(needsTrailingSpace ? " " : "")"
            let trimmedAfter = String(afterToken.drop(while: { $0 == " " || $0 == "\t" }))
            composer.text = "\(beforeAt)\(inserted)\(trimmedAfter)"
            cursorOffset = beforeAt.count + inserted.count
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
        case "peer", "all", "workspace_peer":
            let token = candidate.tokenLabel.isEmpty ? "@\(candidate.title)" : candidate.tokenLabel
            insertInlineToken(token)
        case "terminal":
            if let snap = store.captureTerminalSnapshotText() {
                let token = candidate.tokenLabel.isEmpty ? "@terminal" : candidate.tokenLabel
                store.registerInlineMention(token: token, item: .terminalOutput(label: candidate.title, content: snap))
                insertInlineToken(token)
            } else {
                let collapsed = collapseStrippedToken(before: beforeAt, after: afterToken)
                composer.text = collapsed.text
                cursorOffset = collapsed.cursor
                store.requestComposerFocus()
                store.showToast(OrbitL10n.tr("No active terminal output yet"))
            }
        default:
            break
        }
    }

    // MARK: - Queued Prompts Tray (H-30: Flat Desktop Actions + Safe Flush Gate)

    private var queuedPromptsTray: some View {
        let queuedList = store.activeQueuedPrompts
        let awaitingDecision = store.isActiveAgentAwaitingDecision
        let canSafelyFlush = store.canSafelyFlushActiveQueuedPrompts
        let isPersonalAgent = store.isActiveAgentPersonalAgent
        let maxListHeight: CGFloat = verticalSizeClass == .compact ? 88 : 148

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: OrbitSpacing.sm) {
                Button {
                    withAnimation(reduceMotion ? nil : OrbitMotion.ui) {
                        isQueueExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: OrbitSpacing.xs) {
                        Image(systemName: isQueueExpanded ? "chevron.down" : "chevron.right")
                            .font(OrbitTypography.iconMicro)
                        Text("\(OrbitL10n.tr("Queued")) (\(queuedList.count))")
                            .font(OrbitTypography.meta(.semibold))
                            .fixedSize()
                        if !isQueueExpanded, let first = queuedList.first {
                            Text(first.summaryPreview)
                                .font(OrbitTypography.meta(.regular))
                                .lineLimit(1)
                        }
                    }
                    .foregroundStyle(palette.fgMuted)
                    .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(OrbitL10n.tr(isQueueExpanded ? "Collapse queued prompts" : "Expand queued prompts"))

                if isQueueExpanded && queuedList.count > 1 && !isPersonalAgent && canSafelyFlush {
                    Button {
                        store.flushAllQueuedPrompts()
                    } label: {
                        Text(OrbitL10n.tr("Flush All"))
                            .font(OrbitTypography.meta(.semibold))
                            .foregroundStyle(palette.danger)
                            .frame(minHeight: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(OrbitL10n.tr("Flush All Queued Prompts"))
                }
            }
            .padding(.horizontal, OrbitSpacing.md)

            if isQueueExpanded {
                OrbitHairline()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        queuedPromptRows(queuedList, awaitingDecision: awaitingDecision, canSafelyFlush: canSafelyFlush)
                    }
                }
                .frame(maxHeight: min(maxListHeight, CGFloat(queuedList.count) * (OrbitSpacing.hitTarget + 1) - 1))
                .scrollDismissesKeyboard(.never)
            }
        }
        .background(palette.elevated)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.75)
        )
        .shadow(
            color: palette.isDark
                ? Color.black.opacity(0.18)
                : Color(hex: "#14161D").opacity(0.043),
            radius: 8,
            y: 2
        )
    }

    private func queuedPromptRows(
        _ queuedList: [QueuedPromptItem], awaitingDecision: Bool, canSafelyFlush: Bool
    ) -> some View {
        ForEach(Array(queuedList.enumerated()), id: \.element.id) { idx, item in
            if idx > 0 {
                OrbitHairline()
            }
            HStack(spacing: OrbitSpacing.xs) {
                Image(systemName: queuedList.count > 1 ? "line.3.horizontal" : "arrow.turn.down.right")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(queuedList.count > 1 ? palette.fgMuted : palette.fgFaint)

                queuedImageThumbsStrip(for: item)

                if let directive = item.slashDirective {
                    Text(directive.badgeLabel)
                        .font(OrbitTypography.code(.medium))
                        .foregroundStyle(palette.primary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        .fixedSize()
                } else if let slashBadge = item.badges.first(where: { $0.kind == "slash" }) {
                    Text(slashBadge.label)
                        .font(OrbitTypography.code(.medium))
                        .foregroundStyle(palette.primary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        .fixedSize()
                }

                Text(item.summaryPreview)
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(minWidth: 36, maxWidth: .infinity, alignment: .leading)

                let nonImageAttachments = queuedNonImageAttachmentCount(for: item)
                if nonImageAttachments > 0 && !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text("+\(nonImageAttachments)")
                        .font(OrbitTypography.code(.medium))
                        .foregroundStyle(palette.fgMuted)
                        .padding(.horizontal, OrbitSpacing.xs + 2)
                        .padding(.vertical, 1.5)
                        .background(palette.recessed, in: Capsule())
                        .fixedSize()
                }

                if queuedList.count > 1 {
                    Menu {
                        if idx > 0 {
                            Button {
                                store.reorderQueuedPrompts(fromIndex: idx, toOffset: idx - 1)
                            } label: {
                                Label(OrbitL10n.tr("Move Up"), systemImage: "arrow.up")
                            }
                        }
                        if idx + 1 < queuedList.count {
                            Button {
                                store.reorderQueuedPrompts(fromIndex: idx, toOffset: idx + 2)
                            } label: {
                                Label(OrbitL10n.tr("Move Down"), systemImage: "arrow.down")
                            }
                            Button {
                                store.mergeQueuedPromptWithNext(item)
                            } label: {
                                Label(OrbitL10n.tr("Merge with Next"), systemImage: "arrow.triangle.merge")
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: 28, height: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(OrbitL10n.tr("Queue Options"))
                }

                // Flat Desktop-parity right-side actions: Steer/Send + Edit + Remove
                if !store.isActiveAgentPersonalAgent {
                    if awaitingDecision {
                        Text(OrbitL10n.tr("Waiting"))
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.fgMuted)
                            .padding(.horizontal, OrbitSpacing.xs + 2)
                            .fixedSize()
                    } else if !canSafelyFlush {
                        Text(OrbitL10n.tr("Queued"))
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.fgMuted)
                            .padding(.horizontal, OrbitSpacing.xs + 2)
                            .fixedSize()
                    } else {
                        let isSteerAction = store.isActiveAgentTurnBusy
                        Button {
                            guard store.checkComposerAttachments(item.attachedContexts) else { return }
                            store.steerOrSendQueuedPrompt(item)
                        } label: {
                            Text(isSteerAction ? OrbitL10n.tr("Steer") : OrbitL10n.tr("Send"))
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.fgSecondary)
                                .padding(.horizontal, OrbitSpacing.xs + 2)
                                .frame(minWidth: 38, minHeight: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(isSteerAction ? OrbitL10n.tr("Steer") : OrbitL10n.tr("Send"))
                    }
                }

                Button {
                    store.editQueuedPrompt(item)
                    composer.requestFocus()
                } label: {
                    Text(OrbitL10n.tr("Edit"))
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.fgMuted)
                        .padding(.horizontal, OrbitSpacing.xs + 2)
                        .frame(minWidth: 36, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(OrbitL10n.tr("Edit Queued Prompt"))

                Button {
                    store.removeQueuedPrompt(item)
                } label: {
                    Image(systemName: "xmark")
                        .font(OrbitTypography.iconMicro)
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 36, height: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(OrbitL10n.tr("Remove Queued Prompt"))
            }
            .padding(.leading, OrbitSpacing.md)
            .padding(.trailing, OrbitSpacing.xs)
            .frame(minHeight: OrbitSpacing.hitTarget)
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

    private func queuedNonImageAttachmentCount(for item: QueuedPromptItem) -> Int {
        let nonImageContexts = item.attachedContexts.filter { ctx in
            if case .stagedImage = ctx { return false }
            return true
        }.count
        let localCount = nonImageContexts + item.quotedDiffSnippets.count
        let badgeCount = item.badges.filter { $0.kind != "image" && $0.kind != "slash" }.count
        return max(localCount, badgeCount)
    }

    // MARK: - Main Composer Pill

    private var composerCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            if voiceController.isRecording {
                OrbitVoiceRecordingStrip(controller: voiceController) {
                    store.hapticLight()
                    voiceController.stopRecording(discard: true)
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            }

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
                            Text("/\(directive.rawValue)")
                                .font(OrbitTypography.meta(.semibold))
                                .foregroundStyle(palette.fgPrimary)
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(palette.subtleFill, in: Capsule())
                        .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.5))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(OrbitL10n.fmt("Clear /%@ directive", directive.rawValue))

                    Spacer(minLength: 0)
                }
                .padding(.horizontal, OrbitSpacing.lg)
                .padding(.top, hasTrayItems ? OrbitSpacing.xs : OrbitSpacing.md)
                .padding(.bottom, 2)
            }

            // Auto-expanding 1..6 line native TextView
            ZStack(alignment: .topLeading) {
                if composer.text.isEmpty {
                    Text(placeholderText)
                        .font(OrbitTypography.body(.regular))
                        .foregroundStyle(palette.fgMuted.opacity(0.58))
                        .lineLimit(1)
                        .padding(.top, 2)
                        .allowsHitTesting(false)
                }

                ComposerTextView(
                    text: $composer.text,
                    cursorOffset: $cursorOffset,
                    focusNonce: composer.focusNonce,
                    blurNonce: composer.blurNonce,
                    firstLineHeadIndent: 0,
                    textColor: UIColor(palette.fgPrimary),
                    tintColor: UIColor(palette.primary),
                    maxLines: isAutocompleteVisible ? 4 : 6,
                    customMaxHeight: verticalSizeClass == .compact ? 64 : nil,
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
                                if !cachedSlashCommands.isEmpty { cachedSlashCommands = [] }
                                mentionCache = nil
                                setAutocompleteActive(false)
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
                    }
                )
            }
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(.top, (hasTrayItems || composer.slashDirective != nil) ? OrbitSpacing.xs : OrbitSpacing.md)
            .padding(.bottom, 2)

            // Bottom Control Bar — unified 32pt visual controls inside 44–48pt touch targets (H-22, H-27, H-29, H-31)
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
                                store.showToast(OrbitL10n.tr("Camera is unavailable on this device"))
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

                        Divider()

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
                            .frame(width: 38, height: Self.controlHitHeight)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(store.fastModeEnabled ? OrbitL10n.tr("Fast mode on") : OrbitL10n.tr("Fast mode off"))
                }

                // [Context Occupancy Ring + % Pill] (H-29, hidden on new drafts & Personal Agent)
                ContextOccupancyPillView(store: store)

                if !store.isActiveAgentPersonalAgent {
                    Button {
                        composer.requestBlur()
                        store.hapticLight()
                        isPermissionPickerPresented.toggle()
                    } label: {
                        Image(systemName: OrbitFormatters.sessionModeIcon(normalizedPermissionMode))
                            .font(OrbitTypography.iconSmall)
                            .foregroundStyle(
                                normalizedPermissionMode == .fullAccess ? palette.warning : palette.fgSecondary
                            )
                            .frame(width: Self.controlVisualSize, height: Self.controlVisualSize)
                            .frame(width: 38, height: Self.controlHitHeight)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(OrbitL10n.fmt("Access Permissions: %@", OrbitFormatters.sessionModeLabel(normalizedPermissionMode)))
                    .orbitCompactPopover(
                        isPresented: $isPermissionPickerPresented,
                        arrowEdge: .bottom,
                        palette: palette
                    ) {
                        VStack(alignment: .leading, spacing: 6) {
                            OrbitPopoverSectionHeader(title: OrbitL10n.tr("Access Permissions"))

                            VStack(alignment: .leading, spacing: 2) {
                                OrbitPopoverOptionRow(
                                    title: OrbitL10n.tr("Always Ask"),
                                    subtitle: OrbitL10n.tr("Require approval before file edits and commands"),
                                    systemImage: "shield",
                                    isSelected: normalizedPermissionMode == .default
                                ) {
                                    store.applySessionMode(.default)
                                    isPermissionPickerPresented = false
                                }

                                OrbitPopoverOptionRow(
                                    title: OrbitL10n.tr("Accept Edits"),
                                    subtitle: OrbitL10n.tr("Auto-approve file edits, ask before commands"),
                                    systemImage: "checkmark.shield",
                                    isSelected: normalizedPermissionMode == .acceptEdits
                                ) {
                                    store.applySessionMode(.acceptEdits)
                                    isPermissionPickerPresented = false
                                }

                                OrbitPopoverOptionRow(
                                    title: OrbitL10n.tr("Plan Mode"),
                                    subtitle: OrbitL10n.tr("Draft and review a plan before making edits"),
                                    systemImage: "list.bullet.clipboard",
                                    isSelected: normalizedPermissionMode == .plan
                                ) {
                                    store.applySessionMode(.plan)
                                    isPermissionPickerPresented = false
                                }

                                OrbitPopoverOptionRow(
                                    title: OrbitL10n.tr("Full Access"),
                                    subtitle: OrbitL10n.tr("Edit files and run commands without prompts"),
                                    systemImage: "shield.slash",
                                    isSelected: normalizedPermissionMode == .fullAccess
                                ) {
                                    store.applySessionMode(.fullAccess)
                                    isPermissionPickerPresented = false
                                }
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 10)
                        .frame(width: 296)
                    }
                } else if store.isActiveAgentTurnBusy {
                    HStack(spacing: 4) {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(palette.fgMuted)
                                .frame(width: 5, height: 5)
                            Text(OrbitL10n.tr("Working…"))
                                .font(OrbitTypography.meta(.medium))
                        }
                        .foregroundStyle(palette.fgMuted)
                        .padding(.leading, 8)
                        .padding(.trailing, 4)

                        Button {
                            store.interruptActiveAgent()
                        } label: {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 8.5, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)
                                .frame(width: 24, height: 24)
                                .background(palette.subtleFill, in: Circle())
                                .frame(width: 36, height: Self.controlHitHeight)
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
                .strokeBorder(palette.borderDefault, lineWidth: palette.isDark ? 0.75 : 0.5)
        )
        .shadow(
            color: palette.isDark
                ? Color.black.opacity(0.20)
                : Color(hex: "#14161D").opacity(0.043),
            radius: 10,
            y: 2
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
                        .fill(palette.danger)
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
            let label = isSteer ? OrbitL10n.tr("Steer Active Turn") : OrbitL10n.tr("Send Prompt")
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
            .scaleEffect(isSendBusyPressing ? 0.94 : 1)
            .animation(reduceMotion ? nil : OrbitMotion.fast, value: isSendBusyPressing)
            .frame(width: Self.rightActionHitSize, height: Self.rightActionHitSize)
            .contentShape(Rectangle())
            .gesture(
                LongPressGesture(minimumDuration: 0.3, maximumDistance: 18)
                    .updating($isSendBusyPressing) { current, state, _ in
                        state = current
                    }
                    .exclusively(before: TapGesture())
                    .onEnded { gesture in
                        switch gesture {
                        case .first(true):
                            presentDeliveryMenu()
                        case .second:
                            submitBusyDraft(behavior)
                        case .first(false):
                            break
                        }
                    }
            )
            .accessibilityRepresentation {
                Button(label) { submitBusyDraft(behavior) }
                    .accessibilityHint(OrbitL10n.tr("Hold to choose Queue, Steer, or Stop"))
                    .accessibilityAction(named: OrbitL10n.tr("Delivery Options")) {
                        presentDeliveryMenu()
                    }
                    .accessibilityIdentifier("orbit.composer.primaryAction")
            }
            .orbitCompactPopover(
                isPresented: $isSendBehaviorMenuPresented,
                arrowEdge: .bottom,
                palette: palette
            ) {
                sendBehaviorPopoverContent
                    .onDisappear(perform: deliveryMenuDidDismiss)
            }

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
            .disabled(!canSubmitAttachments)
            .opacity(canSubmitAttachments ? 1 : 0.45)
            .accessibilityLabel(OrbitL10n.tr("Send Prompt"))
            .accessibilityIdentifier("orbit.composer.primaryAction")

        case .voiceIdle:
            Button {
                if store.selectedHostId == nil && !store.hasDemoStageOverlay && !store.isDemoChatMode {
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
            .accessibilityLabel(OrbitL10n.tr("Voice Input"))
            .accessibilityIdentifier("orbit.composer.primaryAction")
        }
    }

    private func submitBusyDraft(_ behavior: OrbitComposerDeliveryBehavior) {
        guard !isSendBehaviorMenuPresented, checkAttachmentSubmission(), store.canSubmitComposer else { return }
        store.submitComposerWithDeliveryBehavior(behavior)
    }

    private func presentDeliveryMenu() {
        guard !isSendBehaviorMenuPresented else { return }
        deliveryMenuFocusScope = composer.isFocused ? currentDraftScope : nil
        if composer.isFocused { composer.requestBlur() }
        store.hapticMedium()
        isSendBehaviorMenuPresented = true
    }

    private func deliveryMenuDidDismiss() {
        let restoreFocus = deliveryMenuFocusScope == currentDraftScope
        deliveryMenuFocusScope = nil
        isSendBehaviorMenuPresented = false
        if restoreFocus { composer.requestFocus() }
    }

    private func selectDeliveryBehavior(_ behavior: OrbitComposerDeliveryBehavior) {
        guard checkAttachmentSubmission(), store.canSubmitComposer else { return }
        deliveryMenuFocusScope = nil
        store.setDefaultSendBehavior(behavior)
        isSendBehaviorMenuPresented = false
        store.submitComposerWithDeliveryBehavior(behavior)
    }

    private var sendBehaviorPopoverContent: some View {
        let awaitingDecision = store.isActiveAgentAwaitingDecision
        let activeBehavior = effectiveBusyDeliveryBehavior

        return VStack(alignment: .leading, spacing: 6) {
            OrbitPopoverSectionHeader(
                title: awaitingDecision ? OrbitL10n.tr("Queued") : OrbitL10n.tr("Delivery Mode")
            )

            VStack(alignment: .leading, spacing: 2) {
                OrbitPopoverOptionRow(
                    title: OrbitL10n.tr("Queue"),
                    subtitle: OrbitL10n.tr("Send automatically after current turn finishes"),
                    systemImage: "arrow.up.to.line",
                    iconColor: palette.fgPrimary,
                    isSelected: activeBehavior == .queue
                ) {
                    selectDeliveryBehavior(.queue)
                }
                .disabled(!canSubmitAttachments)
                .opacity(canSubmitAttachments ? 1 : 0.45)

                if !awaitingDecision {
                    OrbitPopoverOptionRow(
                        title: OrbitL10n.tr("Steer"),
                        subtitle: OrbitL10n.tr("Guide the active run without interrupting"),
                        systemImage: "arrow.right",
                        iconColor: palette.accentSky,
                        isSelected: activeBehavior == .steer
                    ) {
                        selectDeliveryBehavior(.steer)
                    }
                    .disabled(!canSubmitAttachments)
                    .opacity(canSubmitAttachments ? 1 : 0.45)
                } else {
                    Text(OrbitL10n.tr("Pending approval — follow-ups queue safely"))
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                }
            }

            if let warning = attachmentSubmissionWarning {
                Text(warning)
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(store.hasFailedAttachments ? palette.warning : palette.fgMuted)
                    .padding(.horizontal, 10)
            }

            OrbitHairline()
                .padding(.horizontal, 6)

            Button {
                deliveryMenuFocusScope = nil
                isSendBehaviorMenuPresented = false
                store.interruptActiveAgent()
            } label: {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "stop.circle")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(palette.danger)
                        .frame(width: 16, alignment: .center)
                        .padding(.top, 2)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(OrbitL10n.tr("Stop generation"))
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(palette.danger)
                            .lineLimit(1)

                        Text(OrbitL10n.tr("Stop the active run and keep your draft"))
                            .font(.system(size: 11.5, weight: .regular))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(2)
                    }
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(minHeight: 46)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
        .frame(width: 288)
    }

    private var plusButtonLabel: some View {
        Image(systemName: "plus")
            .font(OrbitTypography.icon)
            .foregroundStyle(palette.fgSecondary)
            .frame(width: Self.controlVisualSize, height: Self.controlVisualSize)
            .frame(width: 40, height: Self.controlHitHeight)
            .contentShape(Rectangle())
    }

    // MARK: - Attachment Pickers Processing

    private func beginAttachmentImport(in scope: DraftScope) -> UUID? {
        guard scope == currentDraftScope else {
            showAttachmentScopeWarning()
            return nil
        }
        let id = UUID()
        pendingAttachmentImports.insert(id)
        return id
    }

    private func isCurrentAttachmentImport(_ id: UUID, in scope: DraftScope) -> Bool {
        guard pendingAttachmentImports.contains(id) else { return false }
        guard scope == currentDraftScope else {
            pendingAttachmentImports.remove(id)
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

        Task { @MainActor in
            defer { pendingAttachmentImports.remove(id) }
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
                        OrbitAttachmentNormalizer.normalizeImageData(data)
                    }.value
                    guard isCurrentAttachmentImport(id, in: scope) else { return }
                    guard let normalized else {
                        store.showToast(OrbitL10n.tr("Unsupported image format"), isWarning: true)
                        continue
                    }
                    let suffix = items.count > 1 ? "-\(index + 1)" : ""
                    store.attachImage(
                        filename: "photo-\(timestamp)\(suffix).jpg",
                        uploadData: normalized.uploadData,
                        previewData: normalized.previewData,
                        expectedHostId: scope.hostId,
                        expectedDraftScopeKey: scope.draftScopeKey
                    )
                } catch {
                    guard isCurrentAttachmentImport(id, in: scope) else { return }
                    store.showToast(OrbitL10n.fmt("Could not load photo: %@", error.localizedDescription), isWarning: true)
                }
            }
        }
    }

    private func handleCapturedPhoto(_ image: UIImage, scope pickerScope: DraftScope? = nil) {
        let scope = pickerScope ?? currentDraftScope
        guard let id = beginAttachmentImport(in: scope) else { return }
        let filename = "camera-\(Int(Date().timeIntervalSince1970)).jpg"
        Task { @MainActor in
            defer { pendingAttachmentImports.remove(id) }
            let normalized = await Task.detached(priority: .userInitiated) {
                OrbitAttachmentNormalizer.normalizeImage(image)
            }.value
            guard isCurrentAttachmentImport(id, in: scope) else { return }
            guard let normalized else {
                store.showToast(OrbitL10n.tr("Failed to process photo"), isWarning: true)
                return
            }
            store.attachImage(
                filename: filename,
                uploadData: normalized.uploadData,
                previewData: normalized.previewData,
                expectedHostId: scope.hostId,
                expectedDraftScopeKey: scope.draftScopeKey
            )
        }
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
        Task { @MainActor in
            defer { pendingAttachmentImports.remove(id) }
            for url in urls {
                guard isCurrentAttachmentImport(id, in: scope) else { return }
                let filename = url.lastPathComponent.isEmpty ? "file.bin" : url.lastPathComponent
                let utType = UTType(filenameExtension: url.pathExtension)
                let isImage = utType?.conforms(to: .image) ?? false
                do {
                    let file = try await Task.detached(priority: .userInitiated) {
                        let data = try Self.readBoundedAttachment(at: url)
                        let image = isImage ? OrbitAttachmentNormalizer.normalizeImageData(data) : nil
                        return (data: data, image: image)
                    }.value
                    guard isCurrentAttachmentImport(id, in: scope) else { return }
                    if let image = file.image {
                        let base = (filename as NSString).deletingPathExtension
                        store.attachImage(
                            filename: base.isEmpty ? "image.jpg" : "\(base).jpg",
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
                } catch FileImportError.tooLarge {
                    guard isCurrentAttachmentImport(id, in: scope) else { return }
                    store.showToast(OrbitL10n.fmt("%@ exceeds the 25 MiB limit", filename), isWarning: true)
                } catch {
                    guard isCurrentAttachmentImport(id, in: scope) else { return }
                    store.showToast(OrbitL10n.fmt("Could not read %@: %@", filename, error.localizedDescription), isWarning: true)
                }
            }
        }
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

    private var attachmentsTray: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: OrbitSpacing.xs) {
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
                        removableChip(
                            icon: failedMsg != nil ? "exclamationmark.triangle" : ctx.icon,
                            label: filename,
                            detail: failedMsg != nil ? OrbitL10n.tr("Retry") : OrbitAttachmentNormalizer.formatByteCount(sizeBytes),
                            isAccent: failedMsg != nil,
                            isLoading: isUploading
                        ) {
                            if failedMsg != nil {
                                store.retryAttachmentUpload(contextId: ctx.id)
                            } else {
                                store.removeContextItem(ctx)
                            }
                        }
                        .contextMenu {
                            if failedMsg != nil {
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
            .padding(.horizontal, OrbitSpacing.md)
            .padding(.top, OrbitSpacing.sm + 2)
            .padding(.bottom, 2)
        }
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
        ZStack(alignment: .topTrailing) {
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
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(palette.hairline, lineWidth: 0.5)
            )

            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, Color.black.opacity(0.68))
                    .padding(4)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(OrbitL10n.fmt("Remove %@", filename))
        }
    }

    private func removableChip(
        icon: String,
        label: String,
        detail: String? = nil,
        isAccent: Bool,
        isLoading: Bool = false,
        onRemove: @escaping () -> Void
    ) -> some View {
        Button(action: onRemove) {
            HStack(spacing: OrbitSpacing.xs) {
                if isLoading {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: icon)
                        .font(OrbitTypography.iconMicro)
                }
                Text(label)
                    .font(OrbitTypography.code(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let detail {
                    Text(detail)
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                }
                Image(systemName: "xmark")
                    .font(OrbitTypography.iconMicro)
                    .opacity(0.75)
            }
            .foregroundStyle(isAccent ? palette.primary : palette.fgSecondary)
            .padding(.horizontal, OrbitSpacing.sm + 2)
            .padding(.vertical, 5)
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
        .accessibilityLabel(OrbitL10n.fmt("Remove %@", label))
    }
}

private struct ComposerModelTriggerLabel: View, Equatable {
    let provider: FfiProviderKind
    let modelDisplayName: String
    let effortDisplayLabel: String?
    let palette: OrbitPalette

    var body: some View {
        HStack(spacing: 6) {
            OrbitProviderIcon(provider: provider, size: 16)

            Text(modelDisplayName)
                .font(.system(size: 13.5, weight: .regular))
                .foregroundStyle(palette.fgPrimary.opacity(0.88))
                .lineLimit(1)

            if let effortDisplayLabel {
                Text(effortDisplayLabel)
                    .font(.system(size: 13.5, weight: .regular))
                    .foregroundStyle(palette.fgPrimary.opacity(0.48))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }

            Image(systemName: "chevron.down")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(palette.fgPrimary.opacity(0.45))
        }
        .padding(.leading, 2)
        .padding(.trailing, OrbitSpacing.sm)
        .frame(height: 32)
        .frame(minHeight: 44)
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

    var body: some View {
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
        .popover(
            isPresented: $isPresented,
            attachmentAnchor: .rect(.bounds),
            arrowEdge: .bottom
        ) {
            popoverContent()
                .presentationCompactAdaptation(.popover)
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
