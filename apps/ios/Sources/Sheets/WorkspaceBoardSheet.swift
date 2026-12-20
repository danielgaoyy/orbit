import Combine
import SwiftUI

// MARK: - Persistent Scoped Board Draft Store (H-43)

struct OrbitBoardDraft: Equatable {
    let content: String
    let baseRevision: UInt64
}

/// Persists unsaved `{ content, baseRevision }` drafts strictly scoped by `(hostId, workspaceId)`
/// across sheet dismiss/reopen and inspector tab switches so remote edits made while away still
/// trigger optimistic CAS conflict detection instead of silent clobbering (H-43).
@MainActor
final class OrbitBoardDraftStore {
    static let shared = OrbitBoardDraftStore()
    private var drafts: [String: OrbitBoardDraft] = [:]
    private var memoryWarningObserver: NSObjectProtocol?

    private init() {
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pruneOnMemoryWarning()
            }
        }
    }

    deinit {
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
    }

    private func key(hostId: String, workspaceId: String) -> String {
        "\(hostId)::\(workspaceId)"
    }

    func draft(hostId: String, workspaceId: String) -> OrbitBoardDraft? {
        guard !hostId.isEmpty, !workspaceId.isEmpty else { return nil }
        return drafts[key(hostId: hostId, workspaceId: workspaceId)]
    }

    func save(hostId: String, workspaceId: String, content: String, baseRevision: UInt64) {
        guard !hostId.isEmpty, !workspaceId.isEmpty else { return }
        if drafts.count >= 64 {
            drafts.removeAll()
        }
        drafts[key(hostId: hostId, workspaceId: workspaceId)] = OrbitBoardDraft(
            content: content,
            baseRevision: baseRevision
        )
    }

    func clear(hostId: String, workspaceId: String) {
        guard !hostId.isEmpty, !workspaceId.isEmpty else { return }
        drafts.removeValue(forKey: key(hostId: hostId, workspaceId: workspaceId))
    }

    func purgeHost(_ hostId: String) {
        guard !hostId.isEmpty else { return }
        let prefix = "\(hostId)::"
        drafts = drafts.filter { !$0.key.hasPrefix(prefix) }
    }

    func pruneOnMemoryWarning() {
        if drafts.count > 8 {
            drafts.removeAll()
        }
    }

    static func mergeConflictDraft(remoteContent: String, localDraft: String) -> String {
        if remoteContent == localDraft {
            return remoteContent
        }
        return "<<<<<<< Local Draft\n\(localDraft)\n=======\n\(remoteContent)\n>>>>>>> Remote BOARD.md"
    }
}

// MARK: - Mission Overview & Shared Blackboard (`BOARD.md`) Sheet & Panel (H-43, H-47, H-59)

struct WorkspaceBoardSheet: View {
    @ObservedObject var store: OrbitIosStore
    let workspaceId: String
    var hostId: String? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.orbitPalette) private var palette

    private var resolvedHostId: String? {
        let trimmed = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed?.isEmpty == false) ? trimmed : store.selectedHostId
    }

    var body: some View {
        NavigationStack {
            WorkspaceBoardPanel(
                store: store,
                workspaceId: workspaceId,
                hostId: resolvedHostId,
                onSelectPeer: { agentId in
                    dismiss()
                    if let hid = resolvedHostId {
                        store.selectAgent(hostId: hid, agentId: agentId)
                    } else {
                        store.selectAgent(agentId)
                    }
                },
                onOpenFile: { path in
                    guard let hid = resolvedHostId,
                          let wsCwd = store.detail(forHostId: hid)?.workspaces.first(where: { $0.workspaceId == workspaceId })?.cwd,
                          !wsCwd.isEmpty else {
                        return
                    }
                    dismiss()
                    store.openWorkspaceFiles(initialPath: path, hostId: hid, rootCwd: wsCwd)
                }
            )
            .navigationTitle(OrbitL10n.tr("Mission Overview"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(OrbitL10n.tr("Done")) { dismiss() }
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.primary)
                }
            }
        }
    }
}

struct WorkspaceBoardPanel: View {
    @ObservedObject var store: OrbitIosStore
    let workspaceId: String
    var hostId: String? = nil
    var onSelectPeer: ((String) -> Void)? = nil
    var onOpenFile: ((String) -> Void)? = nil

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum BoardEditorTab: String, CaseIterable, Identifiable {
        case markdown
        case preview

        var id: String { rawValue }
    }

    @FocusState private var isBoardEditorFocused: Bool
    @FocusState private var isGoalFieldFocused: Bool

    @State private var isEditingGoal = false
    @State private var goalDraft = ""
    @State private var isEditingRawBoard = false
    @State private var boardEditorTab: BoardEditorTab = .markdown
    @State private var rawBoardDraft = ""
    @State private var editOriginalContent = ""
    @State private var editBaseRevision: UInt64 = 0
    @State private var editingScope: BoardScope?
    @State private var showDiscardDraftConfirm = false
    @State private var isSavingBoard = false
    @State private var saveGeneration: UInt64 = 0
    @State private var saveErrorMessage: String? = nil
    @State private var isRenameWorkspacePresented = false
    @State private var renameWorkspaceDraft = ""
    @State private var renameWorkspaceHostId = ""
    @State private var renameWorkspaceId = ""

    // Async off-main-actor board/event fallback & Markdown render caches (I22-04)
    @State private var fallbackBoard: FfiWorkspaceBoardSnapshot? = nil
    @State private var fallbackEvents: [FfiWorkspaceEvent] = []
    @State private var cachedEventsKey: EventsSyncKey? = nil
    @State private var cachedConflictEvents: [FfiWorkspaceEvent] = []
    @State private var cachedTouchedFiles: [String] = []
    @State private var parsedBoardCache: ParsedBoardRenderCache? = nil
    @State private var editPreviewCache: EditPreviewRenderCache? = nil
    @State private var lastFallbackRefreshUptime: TimeInterval = -.infinity

    // CAS Conflict Recovery State (H-43)
    @State private var casConflictRevision: UInt64 = 0
    @State private var casConflictRemoteContent: String = ""
    @State private var casConflictBoardSnapshot: FfiWorkspaceBoardSnapshot? = nil
    @State private var showCasConflictBanner = false
    @State private var showRemoteComparison = false
    @State private var showLegacyOverwriteConfirm = false
    @State private var showConflictOverwriteConfirm = false

    @State private var isTimelineExpanded = false

    private var currentHostId: String {
        let trimmed = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmed, !trimmed.isEmpty {
            return trimmed
        }
        return store.selectedHostId ?? ""
    }

    private struct BoardScope: Equatable, Hashable, Sendable {
        let hostId: String
        let workspaceId: String
    }

    private struct EventsSyncKey: Equatable, Hashable {
        let hostId: String
        let workspaceId: String
        let detailCount: Int
        let detailFirstSeq: UInt64
        let detailLastSeq: UInt64
        let fallbackCount: Int
        let fallbackFirstSeq: UInt64
        let fallbackLastSeq: UInt64
    }

    private struct BoardParseKey: Equatable, Hashable, Sendable {
        let hostId: String
        let workspaceId: String
        let hasBoard: Bool
        let revision: UInt64
        let contentHash: Int
        let contentByteCount: Int
    }

    private struct EditPreviewKey: Equatable, Hashable, Sendable {
        let active: Bool
        let contentHash: Int
        let contentByteCount: Int
    }

    private struct ParsedBoardSection: Identifiable, Equatable, Sendable {
        let id: String
        let title: String
        let displayTitle: String
        let body: String
        let blocks: [FfiRichBlock]
    }

    private struct ParsedBoardRenderCache: Equatable, Sendable {
        let cacheKey: BoardParseKey
        let rawContent: String
        let sections: [ParsedBoardSection]
        let fallbackRaw: String
        let fallbackBlocks: [FfiRichBlock]
    }

    private struct EditPreviewRenderCache: Equatable, Sendable {
        let key: EditPreviewKey
        let rawContent: String
        let blocks: [FfiRichBlock]
    }

    private var boardScope: BoardScope {
        BoardScope(hostId: currentHostId, workspaceId: workspaceId)
    }

    private var targetHostDetail: FfiHostDetail? {
        guard !currentHostId.isEmpty else { return nil }
        return store.detail(forHostId: currentHostId)
    }

    private var compactHostLabel: String? {
        guard store.hosts.count > 1, !currentHostId.isEmpty else { return nil }
        if let host = store.hosts.first(where: { $0.hostId == currentHostId }) {
            return OrbitFormatters.compactHostLabel(for: host, in: store.hosts)
        }
        return OrbitFormatters.compactHostLabel(hostId: currentHostId, displayName: "", in: store.hosts)
    }

    private var boardCasSupported: Bool {
        store.hosts.first(where: { $0.hostId == currentHostId })?.boardCasSupported == true
    }

    private var workspace: FfiWorkspaceSummary? {
        targetHostDetail?.workspaces.first(where: { $0.workspaceId == workspaceId })
    }

    private var peers: [FfiAgentCard] {
        (targetHostDetail?.agents ?? []).filter { ag in
            ag.workspaceId == workspaceId
                && ag.archivedAtRfc3339 == nil
                && !(ag.parentAgentId != nil && ag.parentHostId == nil)
        }
    }

    /// Pure in-memory read (never invokes synchronous UniFFI or mutates caches during `body`, I22-04).
    private var liveDetailBoard: FfiWorkspaceBoardSnapshot? {
        targetHostDetail?.workspaceBoards[workspaceId]
    }

    /// Pure in-memory read (never invokes `scheduleWorkspaceEventsRefresh` during `body`, I22-04).
    private var liveDetailEvents: [FfiWorkspaceEvent]? {
        targetHostDetail?.workspaceEvents[workspaceId]
    }

    private var board: FfiWorkspaceBoardSnapshot? {
        switch (liveDetailBoard, fallbackBoard) {
        case let (live?, fallback?):
            return fallback.revision > live.revision ? fallback : live
        case let (live?, nil):
            return live
        case let (nil, fallback?):
            return fallback
        case (nil, nil):
            return nil
        }
    }

    private var hasSavedUnsavedDraft: Bool {
        OrbitBoardDraftStore.shared.draft(hostId: currentHostId, workspaceId: workspaceId) != nil
    }

    private var isBoardDraftDirty: Bool {
        rawBoardDraft != editOriginalContent
    }

    private var events: [FfiWorkspaceEvent] {
        liveDetailEvents ?? fallbackEvents
    }

    private var eventsSyncKey: EventsSyncKey {
        let detail = liveDetailEvents
        return EventsSyncKey(
            hostId: currentHostId,
            workspaceId: workspaceId,
            detailCount: detail?.count ?? -1,
            detailFirstSeq: detail?.first?.seq ?? 0,
            detailLastSeq: detail?.last?.seq ?? 0,
            fallbackCount: fallbackEvents.count,
            fallbackFirstSeq: fallbackEvents.first?.seq ?? 0,
            fallbackLastSeq: fallbackEvents.last?.seq ?? 0
        )
    }

    private var conflictEvents: [FfiWorkspaceEvent] {
        if cachedEventsKey == eventsSyncKey {
            return cachedConflictEvents
        }
        return Self.computeConflictEvents(events, allPeersIdle: areAllPeersIdle)
    }

    private var areAllPeersIdle: Bool {
        OrbitIosStore.areWorkspacePeersIdle(
            agents: targetHostDetail?.agents ?? [],
            workspaceId: workspaceId
        )
    }

    private var touchedFiles: [String] {
        if cachedEventsKey == eventsSyncKey {
            return cachedTouchedFiles
        }
        return Self.computeTouchedFiles(events)
    }

    private var currentBoardParseKey: BoardParseKey {
        let content = board?.content ?? ""
        return BoardParseKey(
            hostId: currentHostId,
            workspaceId: workspaceId,
            hasBoard: board != nil,
            revision: board?.revision ?? 0,
            contentHash: content.hashValue,
            contentByteCount: content.utf8.count
        )
    }

    private var editPreviewTaskKey: EditPreviewKey {
        let active = isEditingRawBoard && boardEditorTab == .preview
        return EditPreviewKey(
            active: active,
            contentHash: active ? rawBoardDraft.hashValue : 0,
            contentByteCount: active ? rawBoardDraft.utf8.count : 0
        )
    }

    private static func computeConflictEvents(
        _ source: [FfiWorkspaceEvent],
        allPeersIdle: Bool = false
    ) -> [FfiWorkspaceEvent] {
        OrbitIosStore.activeWorkspaceConflicts(from: source, allPeersIdle: allPeersIdle)
    }

    private static func computeTouchedFiles(_ source: [FfiWorkspaceEvent]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for ev in source.reversed() where ev.kind == .fileEdited {
            if let fp = ev.filePath?.trimmingCharacters(in: .whitespacesAndNewlines),
               !fp.isEmpty,
               seen.insert(fp).inserted {
                result.append(fp)
            }
        }
        return result
    }

    private func recomputeDerivedEventSnapshots() {
        let key = eventsSyncKey
        guard cachedEventsKey != key else { return }
        let snapshot = events
        cachedConflictEvents = Self.computeConflictEvents(snapshot, allPeersIdle: areAllPeersIdle)
        cachedTouchedFiles = Self.computeTouchedFiles(snapshot)
        cachedEventsKey = key
    }

    private nonisolated static func parseBoardContentOffMain(
        content: String,
        key: BoardParseKey
    ) -> ParsedBoardRenderCache {
        let trimmedRaw = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRaw.isEmpty else {
            return ParsedBoardRenderCache(
                cacheKey: key,
                rawContent: content,
                sections: [],
                fallbackRaw: "",
                fallbackBlocks: []
            )
        }

        let lines = content.components(separatedBy: .newlines)
        var rawSections: [(heading: String, lines: [String])] = []
        var currentHeading: String? = nil
        var currentLines: [String] = []

        for line in lines {
            if line.hasPrefix("## ") {
                if let h = currentHeading {
                    rawSections.append((h, currentLines))
                }
                currentHeading = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                currentLines = []
            } else if currentHeading != nil {
                currentLines.append(line)
            }
        }
        if let h = currentHeading {
            rawSections.append((h, currentLines))
        }

        var parsed: [ParsedBoardSection] = []
        parsed.reserveCapacity(rawSections.count)
        for (idx, sec) in rawSections.enumerated() {
            if Task.isCancelled { break }
            let cleaned = sec.lines
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if cleaned.isEmpty || isBoilerplateSectionBody(cleaned) {
                continue
            }
            let blocks = parseMarkdownPreview(markdown: cleaned, streaming: false)
            parsed.append(
                ParsedBoardSection(
                    id: "\(idx)::\(sec.heading)",
                    title: sec.heading,
                    displayTitle: OrbitBoardLogic.englishSectionTitle(sec.heading),
                    body: cleaned,
                    blocks: blocks
                )
            )
        }

        if parsed.isEmpty && !Task.isCancelled {
            let fallbackBlocks = parseMarkdownPreview(markdown: trimmedRaw, streaming: false)
            return ParsedBoardRenderCache(
                cacheKey: key,
                rawContent: content,
                sections: [],
                fallbackRaw: trimmedRaw,
                fallbackBlocks: fallbackBlocks
            )
        }

        return ParsedBoardRenderCache(
            cacheKey: key,
            rawContent: content,
            sections: parsed,
            fallbackRaw: trimmedRaw,
            fallbackBlocks: []
        )
    }

    private nonisolated static func stripHtmlComments(_ text: String) -> String {
        guard text.contains("<!--") else { return text }
        var out = ""
        out.reserveCapacity(text.count)
        var cursor = text.startIndex
        while cursor < text.endIndex {
            guard let open = text.range(of: "<!--", range: cursor..<text.endIndex) else {
                out.append(contentsOf: text[cursor..<text.endIndex])
                break
            }
            out.append(contentsOf: text[cursor..<open.lowerBound])
            if let close = text.range(of: "-->", range: open.upperBound..<text.endIndex) {
                cursor = close.upperBound
            } else {
                out.append(contentsOf: text[open.lowerBound..<text.endIndex])
                break
            }
        }
        return out
    }

    private nonisolated static func isBoilerplateSectionBody(_ text: String) -> Bool {
        let stripped = stripHtmlComments(text).trimmingCharacters(in: .whitespacesAndNewlines)
        if stripped.isEmpty { return true }
        let lower = stripped.lowercased()
        return lower == "_none yet._"
            || lower == "none yet."
            || lower == "- tbd"
            || lower == "tbd"
            || lower == "(none)"
    }

    private func loadFallbackBoardAndEvents(force: Bool = false) async {
        let scopeAtStart = boardScope
        guard !scopeAtStart.hostId.isEmpty, !scopeAtStart.workspaceId.isEmpty else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if !force && now - lastFallbackRefreshUptime < 0.8 {
            return
        }
        lastFallbackRefreshUptime = now

        let wid = scopeAtStart.workspaceId
        let outcome = await store.runScopedCoreRpc(hostId: scopeAtStart.hostId) { core, hid in
            let snap = core.workspaceBoard(hostId: hid, workspaceId: wid)
            let evs = core.workspaceEvents(hostId: hid, workspaceId: wid)
            return (snap, evs)
        }
        guard !Task.isCancelled, boardScope == scopeAtStart else { return }
        if case let .success((snap, evs)) = outcome {
            if let snap {
                if let existing = fallbackBoard, existing.revision > snap.revision {
                    // Keep fresher in-memory snapshot from a just-completed CAS write/conflict.
                } else if fallbackBoard != snap {
                    fallbackBoard = snap
                }
            }
            if fallbackEvents != evs {
                fallbackEvents = evs
            }
            recomputeDerivedEventSnapshots()
        }
    }

    var body: some View {
        let activeConflicts = conflictEvents
        let activeTouchedFiles = touchedFiles
        let activeEvents = events
        let activeBoard = board

        ScrollViewReader { scrollProxy in
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: OrbitSpacing.lg) {
                    headerCard(board: activeBoard)
                    missionGoalCard

                    if !activeConflicts.isEmpty {
                        conflictsCard(conflicts: activeConflicts)
                    }

                    peersRosterCard
                    collaborationNotesCard(board: activeBoard, scrollProxy: scrollProxy)
                        .id("board-editor-anchor")

                    if !activeTouchedFiles.isEmpty {
                        touchedFilesCard(files: activeTouchedFiles)
                    }

                    activityTimelineCard(events: activeEvents)
                }
                .padding(.horizontal, OrbitSpacing.lg)
                .padding(.vertical, OrbitSpacing.md)
            }
            .scrollDismissesKeyboard(.interactively)
            .refreshable {
                OrbitHaptics.trigger(.selection)
                store.fetchWorkspaceBoardAndEvents(workspaceId, hostId: currentHostId)
                await loadFallbackBoardAndEvents(force: true)
            }
        }
        .background(palette.groupedCanvas.ignoresSafeArea())
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button(OrbitL10n.tr("Done")) {
                    isBoardEditorFocused = false
                    isGoalFieldFocused = false
                }
                .font(OrbitTypography.subhead(.semibold))
                .foregroundStyle(palette.primary)
            }
        }
        .onAppear {
            goalDraft = workspace?.missionGoal ?? ""
            recomputeDerivedEventSnapshots()
            restorePersistedDraftIfNeeded()
        }
        .onDisappear {
            isBoardEditorFocused = false
            isGoalFieldFocused = false
            persistCurrentDraftIfEditing()
            saveGeneration &+= 1
        }
        .task(id: boardScope) {
            store.fetchWorkspaceBoardAndEvents(workspaceId, hostId: currentHostId)
            await loadFallbackBoardAndEvents(force: true)
        }
        .task(id: currentBoardParseKey) {
            let key = currentBoardParseKey
            guard key.hasBoard, let content = board?.content else {
                if parsedBoardCache != nil { parsedBoardCache = nil }
                return
            }
            if let existing = parsedBoardCache,
               existing.cacheKey == key,
               existing.rawContent == content {
                return
            }
            let parseTask = Task.detached(priority: .userInitiated) {
                Self.parseBoardContentOffMain(content: content, key: key)
            }
            let result = await withTaskCancellationHandler {
                await parseTask.value
            } onCancel: {
                parseTask.cancel()
            }
            guard !Task.isCancelled, currentBoardParseKey == key else { return }
            parsedBoardCache = result
        }
        .task(id: editPreviewTaskKey) {
            let key = editPreviewTaskKey
            guard key.active else { return }
            let draft = rawBoardDraft
            if let existing = editPreviewCache,
               existing.key == key,
               existing.rawContent == draft {
                return
            }
            let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                editPreviewCache = EditPreviewRenderCache(key: key, rawContent: draft, blocks: [])
                return
            }
            let parseTask = Task.detached(priority: .userInitiated) {
                parseMarkdownPreview(markdown: trimmed, streaming: false)
            }
            let blocks = await withTaskCancellationHandler {
                await parseTask.value
            } onCancel: {
                parseTask.cancel()
            }
            guard !Task.isCancelled, editPreviewTaskKey == key else { return }
            editPreviewCache = EditPreviewRenderCache(key: key, rawContent: draft, blocks: blocks)
        }
        .onReceive(store.hostChangedSubject) { changedHostId in
            guard changedHostId == currentHostId else { return }
            if liveDetailBoard == nil || liveDetailEvents == nil {
                Task { await loadFallbackBoardAndEvents(force: false) }
            }
        }
        .onChange(of: eventsSyncKey) {
            recomputeDerivedEventSnapshots()
        }
        .onChange(of: boardEditorTab) { _, nextTab in
            if nextTab == .preview {
                isBoardEditorFocused = false
            }
        }
        .onChange(of: boardScope) {
            // Persist the draft in the workspace it was opened from before rebinding the editor.
            persistCurrentDraftIfEditing()
            isBoardEditorFocused = false
            isGoalFieldFocused = false
            saveGeneration &+= 1
            isSavingBoard = false
            isEditingRawBoard = false
            boardEditorTab = .markdown
            editingScope = nil
            isEditingGoal = false
            goalDraft = workspace?.missionGoal ?? ""
            fallbackBoard = nil
            fallbackEvents = []
            cachedEventsKey = nil
            cachedConflictEvents = []
            cachedTouchedFiles = []
            parsedBoardCache = nil
            editPreviewCache = nil
            casConflictBoardSnapshot = nil
            lastFallbackRefreshUptime = -.infinity
            showDiscardDraftConfirm = false
            showLegacyOverwriteConfirm = false
            showConflictOverwriteConfirm = false
            showCasConflictBanner = false
            showRemoteComparison = false
            saveErrorMessage = nil
            recomputeDerivedEventSnapshots()
            restorePersistedDraftIfNeeded()
        }
        .onChange(of: board?.revision) {
            if !isEditingRawBoard {
                let latest = board?.content ?? ""
                rawBoardDraft = latest
                editOriginalContent = latest
            }
        }
        .confirmationDialog(
            OrbitL10n.tr("Discard unsaved board changes?"),
            isPresented: $showDiscardDraftConfirm,
            titleVisibility: .visible
        ) {
            Button(OrbitL10n.tr("Discard Changes"), role: .destructive) {
                cancelEditingAndClearDraft()
            }
            Button(OrbitL10n.tr("Keep Editing"), role: .cancel) {}
        } message: {
            Text(OrbitL10n.tr("Your unsaved edits to BOARD.md will be lost."))
        }
        .confirmationDialog(
            OrbitL10n.tr("Overwrite BOARD.md without conflict check?"),
            isPresented: $showLegacyOverwriteConfirm,
            titleVisibility: .visible
        ) {
            Button(OrbitL10n.tr("Force Overwrite"), role: .destructive) {
                Task { await submitBoardSave(forceOverwrite: true) }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {}
        } message: {
            Text(OrbitL10n.tr("This host daemon does not support optimistic CAS versioning. Saving will overwrite any recent changes made by peers."))
        }
        .confirmationDialog(
            OrbitL10n.tr("Overwrite newer remote BOARD.md?"),
            isPresented: $showConflictOverwriteConfirm,
            titleVisibility: .visible
        ) {
            Button(OrbitL10n.tr("Force Overwrite"), role: .destructive) {
                Task { await submitBoardSave(forceOverwrite: true) }
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {}
        } message: {
            Text(OrbitL10n.fmt("Remote BOARD.md is at v%llu while your draft started from v%llu. Overwriting will replace remote changes.", casConflictRevision, editBaseRevision))
        }
        .alert(OrbitL10n.tr("Rename Workspace"), isPresented: $isRenameWorkspacePresented) {
            TextField(OrbitL10n.tr("Title"), text: $renameWorkspaceDraft)
            Button(OrbitL10n.tr("Save")) {
                commitLocalWorkspaceRename()
            }
            Button(OrbitL10n.tr("Cancel"), role: .cancel) {}
        } message: {
            Text(OrbitL10n.tr("Enter a new display name."))
        }
    }

    private func commitLocalWorkspaceRename() {
        let title = renameWorkspaceDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let hid = renameWorkspaceHostId
        let wid = renameWorkspaceId
        guard !title.isEmpty, !hid.isEmpty, !wid.isEmpty else { return }
        Task { @MainActor in
            let outcome = await store.renameWorkspaceConfirmed(
                hostId: hid,
                workspaceId: wid,
                title: title
            )
            switch outcome {
            case .success:
                OrbitHaptics.trigger(.success)
                store.reloadHostDetail(hid)
                store.showToast(OrbitL10n.fmt("Renamed workspace to %@", title))
            case .stale:
                break
            case let .failure(message):
                OrbitHaptics.trigger(.warning)
                store.showToast(message, isWarning: true)
            }
        }
    }

    // MARK: - 1. Header Stats Card

    private func headerCard(board: FfiWorkspaceBoardSnapshot?) -> some View {
        let peerCount = peers.count
        let peerLabel = peerCount == 1
            ? OrbitL10n.fmt("%d peer", peerCount)
            : OrbitL10n.fmt("%d peers", peerCount)
        return VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack(alignment: .center, spacing: OrbitSpacing.sm) {
                Image(systemName: "square.stack.3d.up.fill")
                    .font(OrbitTypography.icon)
                    .foregroundStyle(palette.accentViolet)
                    .accessibilityHidden(true)

                Text(workspace?.title ?? OrbitL10n.tr("Mission Workspace"))
                    .font(OrbitTypography.title)
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(2)

                Spacer(minLength: OrbitSpacing.xs)

                if let ws = workspace, !currentHostId.isEmpty {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        renameWorkspaceHostId = currentHostId
                        renameWorkspaceId = ws.workspaceId
                        renameWorkspaceDraft = ws.title
                        isRenameWorkspacePresented = true
                    } label: {
                        Image(systemName: "pencil")
                            .font(OrbitTypography.iconSmall)
                            .foregroundStyle(palette.fgSecondary)
                            .frame(width: 30, height: 30)
                            .background(palette.subtleFill, in: Circle())
                            .orbitHitTarget()
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(OrbitL10n.tr("Rename Workspace"))
                }
            }

            OrbitFlowLayout(spacing: OrbitSpacing.sm, rowSpacing: OrbitSpacing.xs, alignment: .leading) {
                if let hostLabel = compactHostLabel {
                    statChip(icon: "desktopcomputer", text: hostLabel, middleTruncate: true)
                        .accessibilityLabel(OrbitL10n.fmt("Host: %@", hostLabel))
                }
                statChip(icon: "person.2", text: peerLabel)
                statChip(icon: "doc.richtext", text: "v\(board?.revision ?? workspace?.boardRevision ?? 0)")
                if let branch = workspace?.gitBranch, !branch.isEmpty {
                    statChip(icon: "arrow.triangle.branch", text: branch, middleTruncate: true)
                }
            }
        }
        .padding(OrbitSpacing.md)
        .orbitGroupedInsetCard(cornerRadius: 14)
    }

    private func statChip(icon: String, text: String, middleTruncate: Bool = false) -> some View {
        HStack(spacing: OrbitSpacing.xs) {
            Image(systemName: icon)
                .font(OrbitTypography.iconMicro)
                .accessibilityHidden(true)
            Text(text)
                .font(OrbitTypography.meta(.medium))
                .monospacedDigit()
                .lineLimit(1)
                .truncationMode(middleTruncate ? .middle : .tail)
        }
        .foregroundStyle(palette.fgSecondary)
        .padding(.horizontal, OrbitSpacing.sm)
        .padding(.vertical, OrbitSpacing.xs)
        .background(palette.subtleFill, in: Capsule())
    }

    // MARK: - 2. Editable Mission Goal Card

    private var missionGoalCard: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            HStack {
                Label(OrbitL10n.tr("Mission Goal"), systemImage: "target")
                    .font(OrbitTypography.meta(.semibold))
                    .foregroundStyle(palette.fgMuted)
                Spacer()
                Button {
                    OrbitHaptics.trigger(.selection)
                    if isEditingGoal {
                        isGoalFieldFocused = false
                        store.updateWorkspaceGoal(workspaceId: workspaceId, goal: goalDraft, hostId: currentHostId)
                        isEditingGoal = false
                    } else {
                        goalDraft = workspace?.missionGoal ?? ""
                        isEditingGoal = true
                        Task { @MainActor in
                            isGoalFieldFocused = true
                        }
                    }
                } label: {
                    Text(isEditingGoal ? OrbitL10n.tr("Save") : OrbitL10n.tr("Edit"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.primary)
                        .padding(.horizontal, OrbitSpacing.xs)
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            if isEditingGoal {
                TextField(OrbitL10n.tr("Define the shared mission objective…"), text: $goalDraft, axis: .vertical)
                    .focused($isGoalFieldFocused)
                    .lineLimit(2...5)
                    .font(OrbitTypography.subhead(.regular))
                    .foregroundStyle(palette.fgPrimary)
                    .padding(OrbitSpacing.sm + 2)
                    .background(palette.subtleFill)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else {
                let goalText = workspace?.missionGoal?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                Text(goalText.isEmpty ? OrbitL10n.tr("No mission goal set yet. Tap Edit to align all workspace peers.") : goalText)
                    .orbitSubheadStyle()
                    .foregroundStyle(goalText.isEmpty ? palette.fgMuted : palette.fgPrimary)
            }
        }
        .padding(.horizontal, OrbitSpacing.md)
        .padding(.top, OrbitSpacing.xs)
        .padding(.bottom, OrbitSpacing.md)
        .orbitGroupedInsetCard(cornerRadius: 14)
    }

    // MARK: - 3. Conflict Radar Card

    private func conflictsCard(conflicts: [FfiWorkspaceEvent]) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack(spacing: OrbitSpacing.xs + 2) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(OrbitTypography.iconSmall)
                    .foregroundStyle(palette.warning)
                    .accessibilityHidden(true)
                Text(OrbitL10n.fmt("File Conflict Radar (%d)", conflicts.count))
                    .font(OrbitTypography.subhead(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(palette.warning)
                Spacer(minLength: OrbitSpacing.xs)
                Button {
                    store.resolveWorkspaceConflict(workspaceId: workspaceId, hostId: currentHostId)
                } label: {
                    Text(conflicts.count > 1 ? OrbitL10n.tr("Resolve all") : OrbitL10n.tr("Mark resolved"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.warning)
                        .padding(.horizontal, OrbitSpacing.sm)
                        .padding(.vertical, OrbitSpacing.xs)
                        .background(palette.warning.opacity(palette.isDark ? 0.18 : 0.14))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }

            ForEach(Array(conflicts.prefix(5))) { ev in
                HStack(alignment: .top, spacing: OrbitSpacing.sm) {
                    Circle()
                        .fill(palette.warning)
                        .frame(width: 5, height: 5)
                        .padding(.top, 6)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(ev.summary)
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.fgPrimary)
                        if let fp = ev.filePath, !fp.isEmpty {
                            Text(OrbitFormatters.shortFileLabel(fp, rootCwd: workspace?.cwd ?? store.activeCwd))
                                .font(OrbitTypography.code(.regular))
                                .foregroundStyle(palette.fgMuted)
                        }
                    }
                    Spacer(minLength: 0)
                    Button {
                        store.resolveWorkspaceConflict(
                            workspaceId: workspaceId,
                            filePath: ev.filePath,
                            hostId: currentHostId
                        )
                    } label: {
                        Image(systemName: "checkmark")
                            .font(OrbitTypography.iconMicro)
                            .foregroundStyle(palette.warning)
                            .frame(width: 28, height: 28)
                            .background(palette.warning.opacity(palette.isDark ? 0.16 : 0.12))
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(OrbitL10n.tr("Mark resolved"))
                }
            }
        }
        .padding(OrbitSpacing.md)
        .background(palette.warning.opacity(palette.isDark ? 0.12 : 0.08))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(palette.warning.opacity(0.35), lineWidth: 0.5)
        )
    }

    // MARK: - 4. Participating Sessions Roster

    private var peersRosterCard: some View {
        let roster = peers
        return VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            HStack {
                Text(OrbitL10n.fmt("Participating Sessions (%d)", roster.count))
                    .font(OrbitTypography.meta(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(palette.fgMuted)
                Spacer()
                Button {
                    OrbitHaptics.trigger(.selection)
                    store.presentSheetSafely(.spawnPeer(workspaceId: workspaceId, hostId: currentHostId))
                } label: {
                    HStack(spacing: OrbitSpacing.xs) {
                        Image(systemName: "plus")
                            .font(OrbitTypography.iconMicro)
                            .accessibilityHidden(true)
                        Text(OrbitL10n.tr("Add Peer"))
                            .font(OrbitTypography.meta(.semibold))
                    }
                    .foregroundStyle(palette.primary)
                    .padding(.horizontal, OrbitSpacing.xs)
                    .frame(minHeight: OrbitSpacing.hitTarget, alignment: .trailing)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            if roster.isEmpty {
                Text(OrbitL10n.tr("No active sessions in this workspace yet."))
                    .font(OrbitTypography.subhead(.regular))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.bottom, OrbitSpacing.xs)
            } else {
                let peerAvatars = OrbitSubagentAvatarRoster.assign(seeds: roster.map(\.agentId))
                VStack(spacing: 0) {
                    ForEach(Array(roster.enumerated()), id: \.element.agentId) { idx, peer in
                        if idx > 0 {
                            OrbitHairline().padding(.leading, 40)
                        }
                        let isSelected = store.selectedHostId == currentHostId && store.selectedAgentId == peer.agentId && !store.isDraftNewSession
                        let peerDotColor: Color? = {
                            if peer.isAwaitingPermission { return palette.warning }
                            if peer.isForegroundRunning { return palette.direct }
                            return nil
                        }()
                        Button {
                            OrbitHaptics.trigger(.selection)
                            if let onSelectPeer {
                                onSelectPeer(peer.agentId)
                            } else if !currentHostId.isEmpty {
                                store.selectAgent(hostId: currentHostId, agentId: peer.agentId)
                            } else {
                                store.selectAgent(peer.agentId)
                            }
                        } label: {
                            HStack(spacing: OrbitSpacing.sm + 2) {
                                CachedSubagentAvatarView(
                                    seed: peer.agentId,
                                    size: 28,
                                    assetOverride: peerAvatars[peer.agentId],
                                    statusDotColor: peerDotColor
                                )

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: OrbitSpacing.xs + 2) {
                                        Text(OrbitFormatters.semanticAgentTabLabel(
                                            handle: peer.handle,
                                            title: peer.title,
                                            taskSummary: peer.taskSummary,
                                            agentId: peer.agentId
                                        ))
                                        .font(OrbitTypography.subhead(.semibold))
                                        .foregroundStyle(palette.fgPrimary)
                                        .lineLimit(1)

                                        if isSelected {
                                            Text(OrbitL10n.tr("Current"))
                                                .font(OrbitTypography.meta(.semibold))
                                                .foregroundStyle(palette.accentViolet)
                                                .padding(.horizontal, OrbitSpacing.xs + 2)
                                                .padding(.vertical, 1)
                                                .background(palette.accentViolet.opacity(0.14), in: Capsule())
                                        }
                                    }

                                    Text(peer.taskSummary ?? peer.statusLabel)
                                        .font(OrbitTypography.meta(.regular))
                                        .foregroundStyle(palette.fgMuted)
                                        .lineLimit(1)
                                }

                                Spacer(minLength: OrbitSpacing.xs)

                                Image(systemName: "chevron.right")
                                    .font(OrbitTypography.iconMicro)
                                    .foregroundStyle(palette.fgMuted)
                                    .accessibilityHidden(true)
                            }
                            .padding(.vertical, OrbitSpacing.sm)
                            .frame(minHeight: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }
            }
        }
        .padding(.horizontal, OrbitSpacing.md)
        .padding(.top, OrbitSpacing.xs)
        .padding(.bottom, OrbitSpacing.sm)
        .orbitGroupedInsetCard(cornerRadius: 14)
    }

    // MARK: - 5. Optimistic CAS Collaboration Board (`BOARD.md`, H-43)

    private func collaborationNotesCard(
        board: FfiWorkspaceBoardSnapshot?,
        scrollProxy: ScrollViewProxy
    ) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack(spacing: OrbitSpacing.xs) {
                Label(OrbitL10n.tr("Collaboration Board (BOARD.md)"), systemImage: "doc.richtext")
                    .font(OrbitTypography.meta(.semibold))
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(1)

                Spacer(minLength: OrbitSpacing.xs)

                if isEditingRawBoard {
                    Button {
                        if isBoardDraftDirty {
                            showDiscardDraftConfirm = true
                        } else {
                            cancelEditingAndClearDraft()
                        }
                    } label: {
                        Text(OrbitL10n.tr("Cancel"))
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.fgMuted)
                            .padding(.horizontal, OrbitSpacing.xs)
                            .frame(minHeight: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isSavingBoard)

                    if boardCasSupported {
                        Button {
                            isBoardEditorFocused = false
                            Task { await submitBoardSave(forceOverwrite: false) }
                        } label: {
                            HStack(spacing: OrbitSpacing.xs) {
                                if isSavingBoard {
                                    OrbitSpinnerRingView(color: palette.primary, size: 11)
                                }
                                Text(OrbitL10n.tr("Save"))
                                    .font(OrbitTypography.meta(.semibold))
                            }
                            .foregroundStyle(isSavingBoard ? palette.fgMuted : palette.primary)
                            .padding(.horizontal, OrbitSpacing.xs)
                            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget, alignment: .trailing)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(isSavingBoard)
                    } else {
                        Button {
                            isBoardEditorFocused = false
                            showLegacyOverwriteConfirm = true
                        } label: {
                            HStack(spacing: OrbitSpacing.xs) {
                                if isSavingBoard {
                                    OrbitSpinnerRingView(color: palette.warning, size: 11)
                                }
                                Text(OrbitL10n.tr("Overwrite"))
                                    .font(OrbitTypography.meta(.semibold))
                            }
                            .foregroundStyle(palette.warning)
                            .padding(.horizontal, OrbitSpacing.xs)
                            .frame(minHeight: OrbitSpacing.hitTarget, alignment: .trailing)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(isSavingBoard)
                    }
                } else {
                    if hasSavedUnsavedDraft {
                        Text(OrbitL10n.tr("Draft"))
                            .font(OrbitTypography.meta(.semibold))
                            .foregroundStyle(palette.warning)
                            .padding(.horizontal, OrbitSpacing.xs + 2)
                            .padding(.vertical, 2)
                            .background(palette.warning.opacity(0.14), in: Capsule())
                    }

                    Button {
                        beginEditing(scrollProxy: scrollProxy)
                    } label: {
                        Text(hasSavedUnsavedDraft ? OrbitL10n.tr("Resume Draft") : OrbitL10n.tr("Edit Markdown"))
                            .font(OrbitTypography.meta(.semibold))
                            .foregroundStyle(board == nil ? palette.fgMuted : palette.primary)
                            .padding(.horizontal, OrbitSpacing.xs)
                            .frame(minHeight: OrbitSpacing.hitTarget, alignment: .trailing)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(board == nil)
                }
            }

            // Legacy daemon warning banner when `boardCasSupported == false` (H-43)
            if isEditingRawBoard && !boardCasSupported {
                VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                    HStack(spacing: OrbitSpacing.xs + 2) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(OrbitTypography.iconMicro)
                            .foregroundStyle(palette.warning)
                            .accessibilityHidden(true)
                        Text(OrbitL10n.tr("Daemon upgrade recommended for safe editing"))
                            .font(OrbitTypography.meta(.semibold))
                            .foregroundStyle(palette.warning)
                    }
                    Text(OrbitL10n.tr("This host does not support optimistic CAS revision checks. Upgrade orbit daemon or confirm Force Overwrite to save."))
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgSecondary)
                }
                .padding(OrbitSpacing.sm)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.warning.opacity(palette.isDark ? 0.14 : 0.09))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            // Optimistic CAS Conflict Recovery Banner (H-43)
            if isEditingRawBoard && showCasConflictBanner {
                casConflictBannerView
            }

            if let err = saveErrorMessage, !err.isEmpty {
                HStack(spacing: OrbitSpacing.xs + 2) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(OrbitTypography.iconMicro)
                        .foregroundStyle(palette.danger)
                        .accessibilityHidden(true)
                    Text(err)
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.danger)
                    Spacer(minLength: OrbitSpacing.xs)
                    Button {
                        saveErrorMessage = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(OrbitTypography.iconMicro)
                            .foregroundStyle(palette.fgMuted)
                            .orbitHitTarget()
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(OrbitL10n.tr("Dismiss Error"))
                }
                .padding(.leading, OrbitSpacing.sm)
                .background(palette.danger.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            if isEditingRawBoard {
                VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
                    HStack {
                        Text(OrbitL10n.fmt("Editing from base v%llu", editBaseRevision))
                            .font(OrbitTypography.code(.regular))
                            .monospacedDigit()
                            .foregroundStyle(palette.fgMuted)
                        Spacer()
                        if let liveRev = board?.revision, liveRev > editBaseRevision {
                            Text(OrbitL10n.fmt("Remote: v%llu", liveRev))
                                .font(OrbitTypography.code(.medium))
                                .monospacedDigit()
                                .foregroundStyle(palette.warning)
                        }
                    }

                    Picker(OrbitL10n.tr("Editor Mode"), selection: $boardEditorTab) {
                        Text(OrbitL10n.tr("Markdown")).tag(BoardEditorTab.markdown)
                        Text(OrbitL10n.tr("Preview")).tag(BoardEditorTab.preview)
                    }
                    .pickerStyle(.segmented)

                    if boardEditorTab == .markdown {
                        TextEditor(text: $rawBoardDraft)
                            .focused($isBoardEditorFocused)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled(true)
                            .font(OrbitTypography.code(.regular))
                            .foregroundStyle(palette.fgPrimary)
                            .scrollContentBackground(.hidden)
                            .frame(minHeight: 220)
                            .padding(OrbitSpacing.sm + 2)
                            .background(palette.code)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(palette.hairline, lineWidth: 0.5)
                            )
                            .disabled(isSavingBoard)
                            .onChange(of: rawBoardDraft) {
                                persistCurrentDraftIfEditing()
                            }
                    } else {
                        let trimmedDraft = rawBoardDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                            if trimmedDraft.isEmpty {
                                Text(OrbitL10n.tr("Nothing to preview yet."))
                                    .font(OrbitTypography.subhead(.regular))
                                    .foregroundStyle(palette.fgMuted)
                            } else if let preview = editPreviewCache, preview.key == editPreviewTaskKey {
                                if preview.blocks.isEmpty {
                                    Text(OrbitL10n.tr("Nothing to preview yet."))
                                        .font(OrbitTypography.subhead(.regular))
                                        .foregroundStyle(palette.fgMuted)
                                } else {
                                    RichMarkdownView(
                                        blocks: preview.blocks,
                                        fallbackText: trimmedDraft,
                                        workspaceCwd: workspace?.cwd,
                                        rowKey: "board-preview::\(currentHostId)::\(workspaceId)",
                                        blockVersion: "\(preview.key.contentHash):\(preview.key.contentByteCount)"
                                    )
                                }
                            } else {
                                HStack(spacing: OrbitSpacing.sm) {
                                    OrbitSpinnerRingView(color: palette.fgMuted, size: 12)
                                    Text(OrbitL10n.tr("Waiting for the board document…"))
                                        .font(OrbitTypography.meta(.regular))
                                        .foregroundStyle(palette.fgMuted)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 220, alignment: .topLeading)
                        .padding(OrbitSpacing.md)
                        .background(palette.code)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(palette.hairline, lineWidth: 0.5)
                        )
                    }
                }
            } else if let board {
                let rawTrimmed = board.content.trimmingCharacters(in: .whitespacesAndNewlines)
                if rawTrimmed.isEmpty {
                    Text(OrbitL10n.tr("No shared notes recorded yet. Agents and users can post decisions, contracts, and findings here."))
                        .font(OrbitTypography.subhead(.regular))
                        .foregroundStyle(palette.fgMuted)
                } else if let cache = parsedBoardCache,
                          cache.cacheKey.hostId == currentHostId,
                          cache.cacheKey.workspaceId == workspaceId {
                    if cache.sections.isEmpty {
                        RichMarkdownView(
                            blocks: cache.fallbackBlocks,
                            fallbackText: cache.fallbackRaw,
                            workspaceCwd: workspace?.cwd,
                            rowKey: "board-raw::\(currentHostId)::\(workspaceId)",
                            blockVersion: "\(cache.cacheKey.revision):\(cache.cacheKey.contentHash)"
                        )
                    } else {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(cache.sections.enumerated()), id: \.element.id) { idx, sec in
                                if idx > 0 {
                                    OrbitHairline()
                                        .padding(.vertical, OrbitSpacing.md)
                                }
                                VStack(alignment: .leading, spacing: OrbitSpacing.xs + 2) {
                                    Text(sec.displayTitle)
                                        .font(OrbitTypography.subhead(.semibold))
                                        .foregroundStyle(palette.fgPrimary)

                                    RichMarkdownView(
                                        blocks: sec.blocks,
                                        fallbackText: sec.body,
                                        workspaceCwd: workspace?.cwd,
                                        rowKey: "board-sec::\(currentHostId)::\(workspaceId)::\(sec.id)",
                                        blockVersion: "\(cache.cacheKey.revision):\(cache.cacheKey.contentHash)"
                                    )
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                } else {
                    HStack(spacing: OrbitSpacing.sm) {
                        OrbitSpinnerRingView(color: palette.fgMuted, size: 12)
                        Text(OrbitL10n.tr("Waiting for the board document…"))
                            .font(OrbitTypography.subhead(.regular))
                            .foregroundStyle(palette.fgMuted)
                    }
                    .padding(.vertical, OrbitSpacing.xs)
                }
            } else {
                HStack(spacing: OrbitSpacing.sm) {
                    Text(OrbitL10n.tr("Waiting for the board document…"))
                        .font(OrbitTypography.subhead(.regular))
                        .foregroundStyle(palette.fgMuted)
                    Spacer()
                    Button {
                        store.fetchWorkspaceBoardAndEvents(workspaceId, hostId: currentHostId)
                        Task { await loadFallbackBoardAndEvents(force: true) }
                    } label: {
                        Text(OrbitL10n.tr("Retry"))
                            .font(OrbitTypography.meta(.semibold))
                            .foregroundStyle(palette.primary)
                            .padding(.horizontal, OrbitSpacing.xs)
                            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget, alignment: .trailing)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, OrbitSpacing.md)
        .padding(.top, OrbitSpacing.xs)
        .padding(.bottom, OrbitSpacing.md)
        .orbitGroupedInsetCard(cornerRadius: 14)
    }

    private var casConflictBannerView: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            HStack(spacing: OrbitSpacing.xs + 2) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(OrbitTypography.iconSmall)
                    .foregroundStyle(palette.danger)
                    .accessibilityHidden(true)
                Text(OrbitL10n.tr("Board Edit Conflict"))
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.danger)
                Spacer(minLength: OrbitSpacing.xs)
                Button {
                    OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                        showRemoteComparison.toggle()
                    }
                } label: {
                    Text(showRemoteComparison ? OrbitL10n.tr("Hide Remote") : OrbitL10n.tr("Compare Remote"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.primary)
                        .lineLimit(1)
                        .padding(.horizontal, OrbitSpacing.xs)
                        .frame(minHeight: OrbitSpacing.hitTarget, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            Text(
                OrbitL10n.fmt(
                    "BOARD.md was updated to v%llu while you edited v%llu. Merge both versions, reload remote, or force overwrite.",
                    casConflictRevision,
                    editBaseRevision
                )
            )
            .font(OrbitTypography.meta(.regular))
            .monospacedDigit()
            .foregroundStyle(palette.fgPrimary)

            if showRemoteComparison {
                VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                    Text(OrbitL10n.fmt("Remote BOARD.md (v%llu)", casConflictRevision))
                        .font(OrbitTypography.meta(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(palette.fgSecondary)
                    ScrollView(.vertical, showsIndicators: true) {
                        Text(casConflictRemoteContent.isEmpty ? OrbitL10n.tr("(empty)") : casConflictRemoteContent)
                            .font(OrbitTypography.code(.regular))
                            .foregroundStyle(palette.fgPrimary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(maxHeight: 140)
                    .padding(OrbitSpacing.sm)
                    .background(palette.elevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .padding(.top, OrbitSpacing.xs)
            }

            OrbitFlowLayout(spacing: OrbitSpacing.xs, rowSpacing: 0, alignment: .leading) {
                Button {
                    resolveConflictByMerging()
                } label: {
                    Text(OrbitL10n.tr("Reload & Merge"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, OrbitSpacing.md)
                        .frame(minHeight: 34)
                        .background(palette.elevated, in: Capsule())
                        .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.5))
                        .frame(minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    resolveConflictByLoadingRemote()
                } label: {
                    Text(OrbitL10n.tr("Load Remote"))
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, OrbitSpacing.md)
                        .frame(minHeight: 34)
                        .background(palette.elevated, in: Capsule())
                        .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.5))
                        .frame(minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    showConflictOverwriteConfirm = true
                } label: {
                    Text(OrbitL10n.tr("Overwrite"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.onPrimary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, OrbitSpacing.md)
                        .frame(minHeight: 34)
                        .background(palette.danger, in: Capsule())
                        .frame(minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isSavingBoard)
            }
        }
        .padding(.horizontal, OrbitSpacing.md)
        .padding(.vertical, OrbitSpacing.xs)
        .background(palette.danger.opacity(palette.isDark ? 0.14 : 0.08))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.danger.opacity(0.35), lineWidth: 0.75)
        )
    }

    // MARK: - 6. Deduplicated Touched Files

    private func touchedFilesCard(files: [String]) -> some View {
        let resolvedRootCwd: String? = {
            if let cwd = workspace?.cwd, !cwd.isEmpty {
                return cwd
            }
            if !currentHostId.isEmpty && currentHostId == store.selectedHostId, !store.activeCwd.isEmpty {
                return store.activeCwd
            }
            return nil
        }()
        let displayRootCwd = resolvedRootCwd ?? ""
        return VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            Text(OrbitL10n.fmt("Touched Files (%d)", files.count))
                .font(OrbitTypography.meta(.semibold))
                .monospacedDigit()
                .foregroundStyle(palette.fgMuted)
                .padding(.bottom, OrbitSpacing.xs)

            VStack(spacing: 0) {
                ForEach(Array(files.prefix(15).enumerated()), id: \.element) { idx, path in
                    if idx > 0 {
                        OrbitHairline().padding(.leading, 26)
                    }
                    let rel = displayRootCwd.isEmpty
                        ? path
                        : OrbitFormatters.shortFileLabel(path, rootCwd: displayRootCwd)
                    Button {
                        guard let rootCwd = resolvedRootCwd else { return }
                        let resolvedPath = OrbitPathLogic.resolveWorkspaceFilePath(path, rootCwd: rootCwd)
                        OrbitHaptics.trigger(.selection)
                        if let onOpenFile {
                            onOpenFile(resolvedPath)
                        } else {
                            store.openWorkspaceFiles(
                                initialPath: resolvedPath,
                                hostId: currentHostId.isEmpty ? nil : currentHostId,
                                rootCwd: rootCwd
                            )
                        }
                    } label: {
                        HStack(spacing: OrbitSpacing.sm) {
                            Image(systemName: OrbitFormatters.semanticFileIcon(for: OrbitPathLogic.basename(path)))
                                .font(OrbitTypography.iconSmall)
                                .foregroundStyle(palette.fgMuted)
                                .frame(width: 18)
                                .accessibilityHidden(true)

                            Text(rel)
                                .font(OrbitTypography.code(.regular))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)
                                .truncationMode(.middle)

                            Spacer(minLength: OrbitSpacing.xs)

                            Image(systemName: "chevron.right")
                                .font(OrbitTypography.iconMicro)
                                .foregroundStyle(palette.fgMuted)
                                .accessibilityHidden(true)
                        }
                        .padding(.vertical, OrbitSpacing.sm)
                        .frame(minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                        .opacity(resolvedRootCwd == nil ? 0.5 : 1.0)
                    }
                    .buttonStyle(.plain)
                    .disabled(resolvedRootCwd == nil)
                }
            }
        }
        .padding(.horizontal, OrbitSpacing.md)
        .padding(.top, OrbitSpacing.md)
        .padding(.bottom, OrbitSpacing.xs)
        .orbitGroupedInsetCard(cornerRadius: 14)
    }

    // MARK: - 7. Collapsible Activity Timeline

    private func activityTimelineCard(events: [FfiWorkspaceEvent]) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            Button {
                OrbitHaptics.trigger(.selection)
                OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                    isTimelineExpanded.toggle()
                }
            } label: {
                HStack {
                    Text(OrbitL10n.fmt("Activity Timeline (%d)", events.count))
                        .font(OrbitTypography.meta(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(palette.fgMuted)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(OrbitTypography.iconMicro)
                        .foregroundStyle(palette.fgMuted)
                        .rotationEffect(.degrees(isTimelineExpanded ? 90 : 0))
                        .accessibilityHidden(true)
                }
                .padding(.vertical, OrbitSpacing.xs)
                .frame(minHeight: OrbitSpacing.hitTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(isTimelineExpanded ? OrbitL10n.tr("Expanded") : OrbitL10n.tr("Collapsed"))

            if isTimelineExpanded {
                if events.isEmpty {
                    Text(OrbitL10n.tr("No workspace events recorded yet."))
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .padding(.bottom, OrbitSpacing.sm)
                } else {
                    VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
                        ForEach(Array(events.reversed().prefix(30))) { ev in
                            HStack(alignment: .top, spacing: OrbitSpacing.sm) {
                                Image(systemName: eventIcon(ev.kind))
                                    .font(OrbitTypography.iconMicro)
                                    .foregroundStyle(
                                        ev.kind == .conflictWarning
                                            ? palette.warning
                                            : (ev.kind == .conflictResolved ? palette.direct : palette.fgMuted)
                                    )
                                    .frame(width: 16)
                                    .padding(.top, 2)
                                    .accessibilityHidden(true)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(ev.summary)
                                        .font(OrbitTypography.meta(.regular))
                                        .foregroundStyle(palette.fgPrimary)
                                    Text(OrbitFormatters.relativeTimeFromRfc3339(ev.createdAtRfc3339))
                                        .font(OrbitTypography.meta(.regular))
                                        .foregroundStyle(palette.fgMuted)
                                }
                                Spacer(minLength: 0)
                            }
                        }
                    }
                    .padding(.top, OrbitSpacing.xs)
                    .padding(.bottom, OrbitSpacing.sm)
                }
            }
        }
        .padding(.horizontal, OrbitSpacing.md)
        .padding(.vertical, OrbitSpacing.xs)
        .orbitGroupedInsetCard(cornerRadius: 14)
    }

    private func eventIcon(_ kind: FfiWorkspaceEventKind) -> String {
        switch kind {
        case .peerJoined: return "person.badge.plus"
        case .peerFinished: return "checkmark.circle"
        case .boardUpdated: return "doc.richtext"
        case .peerMessage: return "bubble.left.and.bubble.right"
        case .fileEdited: return "pencil"
        case .conflictWarning: return "exclamationmark.triangle.fill"
        case .conflictResolved: return "checkmark.circle.fill"
        case .workspaceMerged: return "arrow.triangle.merge"
        }
    }

    // MARK: - Board CAS Edit & Conflict Actions (H-43, H-47)

    private func restorePersistedDraftIfNeeded() {
        let liveContent = board?.content ?? ""
        if let saved = OrbitBoardDraftStore.shared.draft(hostId: currentHostId, workspaceId: workspaceId) {
            rawBoardDraft = saved.content
            editBaseRevision = saved.baseRevision
            editOriginalContent = liveContent
        } else {
            rawBoardDraft = liveContent
            editBaseRevision = board?.revision ?? 0
            editOriginalContent = liveContent
        }
    }

    private func persistCurrentDraftIfEditing() {
        guard isEditingRawBoard, let editingScope else { return }
        // Avoid persisting phantom drafts when the user only peeks at raw Markdown without editing (I22-08).
        if rawBoardDraft == editOriginalContent {
            OrbitBoardDraftStore.shared.clear(
                hostId: editingScope.hostId,
                workspaceId: editingScope.workspaceId
            )
            return
        }
        OrbitBoardDraftStore.shared.save(
            hostId: editingScope.hostId,
            workspaceId: editingScope.workspaceId,
            content: rawBoardDraft,
            baseRevision: editBaseRevision
        )
    }

    private func beginEditing(scrollProxy: ScrollViewProxy) {
        let target = boardScope
        guard !target.hostId.isEmpty, let board else { return }
        OrbitHaptics.trigger(.selection)
        editingScope = target
        editOriginalContent = board.content
        if let saved = OrbitBoardDraftStore.shared.draft(hostId: target.hostId, workspaceId: target.workspaceId) {
            rawBoardDraft = saved.content
            editBaseRevision = saved.baseRevision
        } else {
            rawBoardDraft = board.content
            editBaseRevision = board.revision
        }
        boardEditorTab = .markdown
        editPreviewCache = nil
        saveErrorMessage = nil
        showCasConflictBanner = false
        showRemoteComparison = false
        isEditingRawBoard = true
        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
            scrollProxy.scrollTo("board-editor-anchor", anchor: .top)
        }
        Task { @MainActor in
            if isEditingRawBoard && boardEditorTab == .markdown {
                isBoardEditorFocused = true
            }
        }
    }

    private func cancelEditingAndClearDraft() {
        OrbitHaptics.trigger(.selection)
        isBoardEditorFocused = false
        if let editingScope {
            OrbitBoardDraftStore.shared.clear(hostId: editingScope.hostId, workspaceId: editingScope.workspaceId)
        }
        isEditingRawBoard = false
        boardEditorTab = .markdown
        editPreviewCache = nil
        editingScope = nil
        showDiscardDraftConfirm = false
        showCasConflictBanner = false
        showRemoteComparison = false
        casConflictBoardSnapshot = nil
        saveErrorMessage = nil
        let latest = board?.content ?? ""
        rawBoardDraft = latest
        editOriginalContent = latest
    }

    private func resolveConflictByMerging() {
        OrbitHaptics.trigger(.selection)
        let merged = OrbitBoardDraftStore.mergeConflictDraft(
            remoteContent: casConflictRemoteContent,
            localDraft: rawBoardDraft
        )
        rawBoardDraft = merged
        editBaseRevision = casConflictRevision
        editOriginalContent = casConflictRemoteContent
        if let snap = casConflictBoardSnapshot {
            fallbackBoard = snap
        }
        persistCurrentDraftIfEditing()
        showCasConflictBanner = false
        showRemoteComparison = false
        boardEditorTab = .markdown
        store.fetchWorkspaceBoardAndEvents(workspaceId, hostId: currentHostId)
    }

    private func resolveConflictByLoadingRemote() {
        OrbitHaptics.trigger(.selection)
        rawBoardDraft = casConflictRemoteContent
        editBaseRevision = casConflictRevision
        editOriginalContent = casConflictRemoteContent
        if let snap = casConflictBoardSnapshot {
            fallbackBoard = snap
        }
        persistCurrentDraftIfEditing()
        showCasConflictBanner = false
        showRemoteComparison = false
        store.fetchWorkspaceBoardAndEvents(workspaceId, hostId: currentHostId)
    }

    private func submitBoardSave(forceOverwrite: Bool) async {
        guard isEditingRawBoard, !isSavingBoard, let target = editingScope, target == boardScope,
              let scope = store.captureHostScope(hostId: target.hostId) else {
            return
        }
        if !forceOverwrite && !boardCasSupported {
            showLegacyOverwriteConfirm = true
            return
        }

        saveGeneration &+= 1
        let expectedGen = saveGeneration
        let targetHost = scope.hostId
        let draftToSave = rawBoardDraft
        let expectedRev: UInt64? = forceOverwrite ? nil : editBaseRevision

        isSavingBoard = true
        saveErrorMessage = nil

        // ALWAYS reset spinner in `defer` so transient failures or host switches can NEVER deadlock UI (H-43)
        defer {
            if expectedGen == saveGeneration {
                isSavingBoard = false
            }
        }

        let outcome = await store.updateWorkspaceBoardCas(
            hostId: targetHost,
            workspaceId: target.workspaceId,
            content: draftToSave,
            section: nil,
            expectedRevision: expectedRev,
            updatedBy: "user"
        )

        guard expectedGen == saveGeneration, store.isScopeCurrent(scope), target == boardScope else {
            return
        }

        switch outcome {
        case .stale:
            return
        case let .failure(err):
            saveErrorMessage = err
            OrbitHaptics.trigger(.warning)
        case let .success(res):
            if res.conflict {
                casConflictRevision = res.board.revision
                casConflictRemoteContent = res.board.content
                casConflictBoardSnapshot = res.board
                fallbackBoard = res.board
                showCasConflictBanner = true
                OrbitHaptics.trigger(.warning)
                return
            }
            if res.ok {
                OrbitBoardDraftStore.shared.clear(hostId: targetHost, workspaceId: target.workspaceId)
                fallbackBoard = res.board
                isBoardEditorFocused = false
                isEditingRawBoard = false
                boardEditorTab = .markdown
                editPreviewCache = nil
                editingScope = nil
                showCasConflictBanner = false
                showRemoteComparison = false
                casConflictBoardSnapshot = nil
                saveErrorMessage = nil
                rawBoardDraft = res.board.content
                editOriginalContent = res.board.content
                OrbitHaptics.trigger(.success)
                store.showToast(OrbitL10n.fmt("Board saved (v%llu)", res.board.revision))
                store.fetchWorkspaceBoardAndEvents(target.workspaceId, hostId: targetHost)
            } else {
                saveErrorMessage = OrbitL10n.tr("Could not save BOARD.md. Please try again.")
                OrbitHaptics.trigger(.warning)
            }
        }
    }
}
