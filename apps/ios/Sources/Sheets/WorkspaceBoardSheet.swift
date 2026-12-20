import Combine
import SwiftUI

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

    @Environment(\.orbitPalette) var palette
    @Environment(\.accessibilityReduceMotion) var reduceMotion

    enum BoardEditorTab: String, CaseIterable, Identifiable {
        case markdown
        case preview

        var id: String { rawValue }
    }

    @FocusState var isBoardEditorFocused: Bool
    @FocusState var isGoalFieldFocused: Bool

    @State var isEditingGoal = false
    @State var goalDraft = ""
    @State var isEditingRawBoard = false
    @State var boardEditorTab: BoardEditorTab = .markdown
    @State var rawBoardDraft = ""
    @State var editOriginalContent = ""
    @State var editBaseRevision: UInt64 = 0
    @State var editingScope: BoardScope?
    @State var showDiscardDraftConfirm = false
    @State var isSavingBoard = false
    @State var saveGeneration: UInt64 = 0
    @State var saveErrorMessage: String? = nil
    @State var isRenameWorkspacePresented = false
    @State var renameWorkspaceDraft = ""
    @State var renameWorkspaceHostId = ""
    @State var renameWorkspaceId = ""

    // Async off-main-actor board/event fallback & Markdown render caches (I22-04)
    @State var fallbackBoard: FfiWorkspaceBoardSnapshot? = nil
    @State var fallbackEvents: [FfiWorkspaceEvent] = []
    @State var cachedEventsKey: BoardEventsSyncKey? = nil
    @State var cachedConflictEvents: [FfiWorkspaceEvent] = []
    @State var cachedTouchedFiles: [String] = []
    @State var parsedBoardCache: ParsedBoardRenderCache? = nil
    @State var editPreviewCache: BoardEditPreviewRenderCache? = nil
    @State var lastFallbackRefreshUptime: TimeInterval = -.infinity

    // CAS Conflict Recovery State (H-43)
    @State var casConflictRevision: UInt64 = 0
    @State var casConflictRemoteContent: String = ""
    @State var casConflictBoardSnapshot: FfiWorkspaceBoardSnapshot? = nil
    @State var showCasConflictBanner = false
    @State var showRemoteComparison = false
    @State var showLegacyOverwriteConfirm = false
    @State var showConflictOverwriteConfirm = false

    @State var isTimelineExpanded = false

    var currentHostId: String {
        let trimmed = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmed, !trimmed.isEmpty {
            return trimmed
        }
        return store.selectedHostId ?? ""
    }

    var boardScope: BoardScope {
        BoardScope(hostId: currentHostId, workspaceId: workspaceId)
    }

    var targetHostDetail: FfiHostDetail? {
        guard !currentHostId.isEmpty else { return nil }
        return store.detail(forHostId: currentHostId)
    }

    var compactHostLabel: String? {
        guard store.hosts.count > 1, !currentHostId.isEmpty else { return nil }
        if let host = store.hosts.first(where: { $0.hostId == currentHostId }) {
            return OrbitFormatters.compactHostLabel(for: host, in: store.hosts)
        }
        return OrbitFormatters.compactHostLabel(hostId: currentHostId, displayName: "", in: store.hosts)
    }

    var boardCasSupported: Bool {
        store.hosts.first(where: { $0.hostId == currentHostId })?.boardCasSupported == true
    }

    var workspace: FfiWorkspaceSummary? {
        targetHostDetail?.workspaces.first(where: { $0.workspaceId == workspaceId })
    }

    var peers: [FfiAgentCard] {
        (targetHostDetail?.agents ?? []).filter { ag in
            ag.workspaceId == workspaceId
                && ag.archivedAtRfc3339 == nil
                && !(ag.parentAgentId != nil && ag.parentHostId == nil)
        }
    }

    /// Pure in-memory read (never invokes synchronous UniFFI or mutates caches during `body`, I22-04).
    var liveDetailBoard: FfiWorkspaceBoardSnapshot? {
        targetHostDetail?.workspaceBoards[workspaceId]
    }

    /// Pure in-memory read (never invokes `scheduleWorkspaceEventsRefresh` during `body`, I22-04).
    var liveDetailEvents: [FfiWorkspaceEvent]? {
        targetHostDetail?.workspaceEvents[workspaceId]
    }

    var board: FfiWorkspaceBoardSnapshot? {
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

    var hasSavedUnsavedDraft: Bool {
        OrbitBoardDraftStore.shared.draft(hostId: currentHostId, workspaceId: workspaceId) != nil
    }

    var isBoardDraftDirty: Bool {
        rawBoardDraft != editOriginalContent
    }

    var events: [FfiWorkspaceEvent] {
        liveDetailEvents ?? fallbackEvents
    }

    var areAllPeersIdle: Bool {
        OrbitIosStore.areWorkspacePeersIdle(
            agents: targetHostDetail?.agents ?? [],
            workspaceId: workspaceId
        )
    }

    var eventsSyncKey: BoardEventsSyncKey {
        let detail = liveDetailEvents
        return BoardEventsSyncKey(
            hostId: currentHostId,
            workspaceId: workspaceId,
            detailCount: detail?.count ?? -1,
            detailFirstSeq: detail?.first?.seq ?? 0,
            detailLastSeq: detail?.last?.seq ?? 0,
            fallbackCount: fallbackEvents.count,
            fallbackFirstSeq: fallbackEvents.first?.seq ?? 0,
            fallbackLastSeq: fallbackEvents.last?.seq ?? 0,
            allPeersIdle: areAllPeersIdle
        )
    }

    var conflictEvents: [FfiWorkspaceEvent] {
        if cachedEventsKey == eventsSyncKey {
            return cachedConflictEvents
        }
        return WorkspaceBoardParser.computeConflictEvents(events, allPeersIdle: areAllPeersIdle)
    }

    var touchedFiles: [String] {
        if cachedEventsKey == eventsSyncKey {
            return cachedTouchedFiles
        }
        return WorkspaceBoardParser.computeTouchedFiles(events)
    }

    var currentBoardParseKey: BoardParseKey {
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

    var editPreviewTaskKey: BoardEditPreviewKey {
        let active = isEditingRawBoard && boardEditorTab == .preview
        return BoardEditPreviewKey(
            active: active,
            contentHash: active ? rawBoardDraft.hashValue : 0,
            contentByteCount: active ? rawBoardDraft.utf8.count : 0
        )
    }

    func recomputeDerivedEventSnapshots() {
        let key = eventsSyncKey
        guard cachedEventsKey != key else { return }
        let snapshot = events
        cachedConflictEvents = WorkspaceBoardParser.computeConflictEvents(snapshot, allPeersIdle: key.allPeersIdle)
        cachedTouchedFiles = WorkspaceBoardParser.computeTouchedFiles(snapshot)
        cachedEventsKey = key
    }

    func loadFallbackBoardAndEvents(force: Bool = false) async {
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
                WorkspaceBoardParser.parseBoardContentOffMain(content: content, key: key)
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
                editPreviewCache = BoardEditPreviewRenderCache(key: key, rawContent: draft, blocks: [])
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
            editPreviewCache = BoardEditPreviewRenderCache(key: key, rawContent: draft, blocks: blocks)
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
        VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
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
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            ForEach(Array(conflicts.prefix(5))) { ev in
                HStack(alignment: .center, spacing: OrbitSpacing.sm) {
                    Circle()
                        .fill(palette.warning)
                        .frame(width: 5, height: 5)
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
                            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(OrbitL10n.tr("Mark resolved"))
                }
            }
        }
        .padding(.horizontal, OrbitSpacing.md)
        .padding(.vertical, OrbitSpacing.sm)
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
                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget, alignment: .trailing)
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
}
